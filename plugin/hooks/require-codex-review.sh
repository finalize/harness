#!/usr/bin/env bash
# Stop フック: コードを変えたのに、そのあと Codex にレビューを頼まずに終えようとしたら止める。
# 決まりの元は instructions/claude.md の「Codex によるレビュー」。
#
# 省いてよい変更かどうかは機械で決められないので、Claude の判断に任せる。
#   Claude が行の頭に「レビューを省く: <理由>」と書いたら、そこまでの変更では、もう止めない
#   書かずに終えたら（作業の途中で利用者に聞くときなど）、次に終えるときにまた止める
#   同じターンの中では、二度は止めない（stop_hook_active が true なら通す）
#   サブエージェントかワークフローが動いている間は、作業の途中なので止めない（終わると、また Stop が来る）
#
# 見るのは、セッション記録（transcript_path の JSONL と、サブエージェントの記録）に残る、Claude が呼んだツール。
#   変更: Edit・Write・MultiEdit・NotebookEdit のファイル。失敗したもの（tool_result の is_error が true）は数えない
#         それが無いときだけ、Bash の分を見る。Bash は、何を変えたかが記録に残らない。動いていた間に更新された
#         git のファイルを、変えたものとみなす。見るのは、Bash の現在地と、コマンドに場所が出てくる作業ツリーだけ
#         （ほかのセッションの作業を数えない）
#   依頼: Bash で ask-codex の ask.sh を動かしたもの（コマンドの最初の語で見る。cat で読んだだけなら数えない）
#   サブエージェントの依頼と「省く」は、そのサブエージェントの変更にだけ効く
#   文書（.md など）、依存のロックファイル、一時の置き場は数えない
# すり抜けるもの:
#   Bash で、git の外のファイルを変えた、消しただけ・移しただけ、古い更新時刻のまま写した（cp -p など）、
#   裏に回した後で変えた、依頼と同じコマンドの中で依頼の後に変えた、マージのコミットの中で直した、
#   コミットしてから別のブランチに戻った、空白や改行を含む場所を変えた、ホームを丸ごと git で持っていて新しく作った。
#   本体の記録の、最後の 50MB より前の変更。大きなリポジトリで git が終わらず、時間切れ（hooks.json の timeout）になったとき。
#   裏で頼んだレビューが、枠切れなどで後から失敗した（失敗の知らせは Claude に届く）。
# 余計に止まるもの:
#   Bash が動いている間に、ほかの人やコミットのフック（整形など）が同じ作業ツリーを変えた。git stash pop で書き戻した。
#   直前の依頼が、まだ記録に載っていない（記録は非同期に書かれる。文書の記述）。
# 壊れた入力や jq が無いときは止めない（このフックのせいで作業が止まらないように）。
set -uo pipefail
export LC_ALL=C # 大きな記録の grep と sort を速くする。jq は、これに関わらず UTF-8 で読む

command -v jq >/dev/null 2>&1 || exit 0
tab=$'\t'

# shellcheck disable=SC2016 # jq の変数。シェルに展開させない
jq_defs='
  def skips_review: # 差分や見本（``` の中）に出てきただけのものは、数えない
    gsub("(?s)```.*?```"; "") | test("(^|\n)[ \\t]*([*-] +)?[*_]*レビューを省く[*_]*[:：][^\n]*[^\\s*_]");
  def is_doc:
    (split("/") | last) as $base
    | $base != "CMakeLists.txt"
      and ($base | test("\\.(md|mdx|markdown|txt|rst|adoc|asciidoc)$"; "i"));
  def is_lock:
    split("/") | last
    | test("\\.(lock|lockb|lockfile)$")
      or IN("package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "packages.lock.json",
            "go.sum", "Package.resolved", ".terraform.lock.hcl");
  def is_tmp:
    . as $p
    | any(("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", $ENV.SCRATCH, $ENV.TMPDIR) // "" | rtrimstr("/");
          . as $d | $d != "" and ($p + "/" | startswith($d + "/")));
'

# 最後の文は、記録にまだ載っていないことがある（文書の記述）ので、入力の側でも見る
input=$(jq -r "$jq_defs"'
  select(type == "object" and .stop_hook_active != true)
  | select(any(.background_tasks[]?; .type | IN("subagent", "workflow")) | not)
  | select((.last_assistant_message // "") | tostring | skips_review | not)
  | (.transcript_path // ""), (.scratchpad_dir // "") | tostring
' 2>/dev/null) || exit 0
{ IFS= read -r transcript && IFS= read -r SCRATCH; } <<<"$input"
export SCRATCH
[ -n "$transcript" ] && [ -r "$transcript" ] || exit 0

# 記録は数百MBになることがある。時間切れにならないよう、本体は最後の 50MB、サブエージェントは新しい順に、合わせて 50MB になるまで読む
last_50mb() { # BSD の tail -c は1文字ずつ読むので、50MB に2秒かかる
  local skip
  skip=$(($(/usr/bin/stat -L -f %z "$1" 2>/dev/null || echo 0) / 1048576 - 50))
  dd if="$1" bs=1048576 skip=$((skip > 0 ? skip : 0)) 2>/dev/null
  echo # 書きかけの最後の行を、次の記録の1行目とつなげない
}
records() {
  last_50mb "$transcript"
  find "${transcript%.jsonl}/subagents" -type f -name '*.jsonl' -print0 2>/dev/null |
    xargs -0 /usr/bin/stat -f '%m %z %N' 2>/dev/null | sort -rn | awk 'total < 52428800; { total += $2 }' | cut -d ' ' -f 3- |
    while IFS= read -r f; do last_50mb "$f"; done
  return 0
}

# 記録から、まだ頼んでも省いてもいない変更を、1行に1つずつ取り出す。
#   edit <ファイル> / run <始まり> <終わり> <場所>（Bash が動いていた時間と、見る場所） / amend（Bash で --amend を使った）
# 1行ずつ JSON として読み、読めない行（書きかけの最後の行など）は飛ばす。grep は、大きな記録を jq に全部渡さないための前ふるい
found=$(records | grep -F -e '"tool_use"' -e '"tool_result"' -e 'レビューを省く' |
  jq -R -n -r "$jq_defs"'
  # 文字列を、渡した区切りのどれでも分ける。長い文字列に scan や splits をかけると、長さの2乗で遅くなる（jq 1.7.1）
  def pieces(seps): reduce seps as $sep ([.]; map(split($sep)[]) | map(select(. != "")));
  # コマンドを ; && || | 改行で区切り、どれかの最初の語が ask-codex の ask.sh なら依頼に数える。
  # 頭の「変数=値」と bash などの起動役は飛ばす。cd で scripts に入ってから ./ask.sh と呼ぶ形も拾う
  def is_review:
    . as $cmd
    | contains("ask.sh") and any(pieces("&&", "|", ";", "\n")[]
        | sub("^\\s*([A-Za-z_][A-Za-z0-9_]*=\\S*\\s+)*"; "")
        | sub("^((bash|sh|zsh|exec|env|nohup|time)\\s+)+"; "")
        | (capture("^[\"\u0027]?(?<w>[^\\s\"\u0027]+)") // {w: ""}) | .w;
        test("(^|/)ask-codex/scripts/ask\\.sh$")
        or (test("(^|/)ask\\.sh$") and ($cmd | contains("ask-codex"))));
  # Bash の現在地と、コマンドに出てくる場所（/ を含む語と、cd と -C の行き先）。あるかどうかは後で見る
  def places($cwd):
    pieces(" ", "\n", "\t", "\"", "\u0027", "=", "(", ")", "`", ";", "|", "&", "<", ">", "$", "*", "?") as $words
    | [ $cwd, ($words | range(length) as $i | .[$i] | select(contains("/") or ($i > 0 and ($words[$i - 1] | IN("cd", "-C"))))) ]
    | map(if . == "~" or startswith("~/") then ($ENV.HOME // "") + .[1:] elif startswith("/") then . else $cwd + "/" + . end)
    # 長すぎるもの（base64 など）は場所ではない（macOS のパスは 1024 バイトまで）。親をたどるだけで何十秒もかかる
    | unique[] | select(startswith("/") and length < 1024);
  # 時刻を秒にする（小数も残す。同じ秒の中の前後を取り違えない）
  def seconds: (capture("^(?<s>[^.]+)(?<f>\\.[0-9]+)?Z$") | (.s + "Z" | fromdateiso8601) + ("0" + (.f // "") | tonumber))? // null;
  # 読みながら小さな出来事に変え、それだけを溜める（大きな記録の行を全部抱えると遅い）
  (first(inputs | fromjson? | objects) // {}) as $first
  | [ $first, (inputs | fromjson? | objects)
    | ((.timestamp // "") | tostring) as $t
    | ((.cwd // "") | tostring) as $cwd
    | (if .isSidechain == true then "\(.agentId)" else "" end) as $agent
    # 本体を途中から読んでいれば、それより前のサブエージェントの変更は、頼んだ後かどうかが分からない
    | select($agent == "" or $t >= ($first.timestamp // ""))
    | if .type? == "assistant" then
        .message.content[]? | objects
        | if .type? == "text" then
            select((.text // "") | tostring | skips_review) | {k: "skip", $agent, $t}
          elif .type? == "tool_use" then
            {id: ((.id // "") | tostring), $agent, $t}
            + if .name == "Bash" then ((.input.command // "") | tostring) as $cmd | {k: "bash", $cwd, $cmd, review: ($cmd | is_review)}
              elif (.name | IN("Edit", "Write", "MultiEdit", "NotebookEdit")) then
                {k: "edit", path: ((.input.file_path // .input.notebook_path // "") | tostring)}
              else empty end
          else empty end
      elif .type? == "user" then
        .message.content[]? | objects
        | select(.type? == "tool_result") | {k: "end", id: (.tool_use_id | tostring), $t, failed: (.is_error == true)}
      else empty end ]
  # 本体とサブエージェントの記録を、時刻の順に並べる。時刻の無い行どうしは、書かれた順のまま
  | sort_by(.t) as $all
  | (reduce ($all[] | select(.k == "end")) as $e ({}; .[$e.id] = $e)) as $ends
  | reduce ($all[] | select(.k != "end") | .end = $ends[.id // ""] | .from = (.t | seconds)) as $c ([];
      if $c.k == "skip" or ($c.review and ($c.end.failed | not)) then
        # 頼む前に始まって、後まで動いていた Bash は、頼んだ後の分だけを残す
        map(if $c.agent == "" or $c.agent == .agent then select(.to > $c.from) | .from = $c.from else . end)
      elif $c.k == "bash" then
        # 終わりが載っていなければ、いままで動いていたとみなす。Bash は長くても10分で切られる（文書の上限）
        . + [$c | .to = ((.end.t // "" | seconds) // ([now, .from + 600] | min))]
      elif $c.end.failed then . else . + [$c] end)
  | ( .[] | select(.k == "edit") | ["edit", .path] ),
    ( .[] | select(.k == "bash" and .from != null)
      | (select(.cmd | contains("--amend")) | ["amend"]), (. as $run | .cwd as $cwd | .cmd | places($cwd) | ["run", $run.from, $run.to, .]) )
  | @tsv
') || exit 0

# 索引を書かせず、足りないものを取りに行かせず、リポジトリの設定にあるコマンド（fsmonitor、署名の検証、filter）も動かさない
quiet_git() {
  GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1 git -c core.fsmonitor=false -c log.showSignature=false "$@" 2>/dev/null
}

# 名前に = があると -c では渡せないので、環境変数で渡す
empty_filters_of_this_repo() {
  local key n=0
  while IFS= read -r key; do
    export "GIT_CONFIG_KEY_$n=$key" "GIT_CONFIG_VALUE_$n="
    n=$((n + 1))
  done < <(git config --show-scope --name-only --get-regexp '^filter\.' 2>/dev/null | sed -n -E "s/^(local|worktree)$tab//p")
  export GIT_CONFIG_COUNT=$n
}

# Bash が動いている間に更新された、git のファイルを、絶対パスで出す
changed_by_bash() {
  local runs roots since stamp home root untracked names
  runs=$(printf '%s\n' "$found" | sed -n "s/^run$tab//p")
  [ -n "$runs" ] || return 0
  since=$(printf '%s\n' "$runs" | sort -n | sed -n '1s/[.[:blank:]].*//p')
  # コミットの日時は、rebase で新しくならない作者の日時で見る。ただし --amend も作者の日時を引き継ぐので、使っていれば外す
  stamp=%at
  if grep -qx amend <<<"$found"; then stamp=%ct; fi
  # 場所と、それがある作業ツリーの根（実体のパス）。一時の置き場のものは外す。
  # 展開した他人のリポジトリで git を動かすと、その設定に書かれたコマンドが動くことがある
  roots=$(printf '%s\n' "$runs" | cut -f 3 | sort -u | {
    last="" real=""
    while IFS= read -r place; do
      d=$place
      while [ -n "$d" ] && [ ! -e "$d/.git" ]; do d=${d%/*}; done
      [ -n "$d" ] || continue
      if [ "$d" != "$last" ]; then last=$d real=$(cd "$d" 2>/dev/null && pwd -P); fi
      printf '%s\t%s\n' "$place" "$real"
    done
  } | jq -R -r "$jq_defs"'select(split("\t")[1] | . != "" and (is_tmp | not))')
  home=$(cd "${HOME:-/}" 2>/dev/null && pwd -P)
  printf '%s\n' "$roots" | cut -f 2 | sort -u | while IFS= read -r root; do
    cd "$root" 2>/dev/null || continue
    empty_filters_of_this_repo
    # ホームを丸ごと git で持っていると、未追跡のファイルを数えるだけで時間切れになる
    untracked=-uall
    [ "$root" != "$home" ] || untracked=-uno
    # コミットした分は、頭に / を付けた日時の行の後に、ファイルが並ぶ（ファイルの名前は / で始まらない）
    names=$(
      quiet_git status --porcelain -z --no-renames --ignore-submodules=all $untracked | tr '\0' '\n' | cut -b 4-
      quiet_git log -z --since="@$since" --no-merges --format="/$stamp" --name-only | tr '\0' '\n'
    )
    ROOT=$root SINCE=$since awk -F '\t' '
      BEGIN { n = 0 }
      FILENAME == ARGV[1] { if ($2 == ENVIRON["ROOT"]) here[$1]; next }
      FILENAME == ARGV[2] { if (($3 in here) && !seen[$1, $2]++) { from[n] = $1; to[n++] = $2 } next }
      FILENAME == ARGV[3] { time[$2] = $1; next }
      /^\// { committed = substr($0, 2); next }
      # コミットの後に更新されていれば、git pull や checkout が同じ中身を書き戻しただけ
      ($0 in time) && time[$0] >= ENVIRON["SINCE"] + 0 && (committed == "" || int(time[$0]) <= committed + 0) {
        for (i = 0; i < n; i++) if (from[i] <= time[$0] && time[$0] <= to[i]) { print ENVIRON["ROOT"] "/" $0; break }
      }
    ' <(printf '%s\n' "$roots") <(printf '%s\n' "$runs") \
      <(printf '%s\n' "$names" | grep -v -e '^$' -e '^/' -e '/$' | sort -u | tr '\n' '\0' |
        xargs -0 /usr/bin/stat -f '%.3Fm%t%N' -- 2>/dev/null) \
      <(printf '%s\n' "$names")
  done
}

# 標準入力のファイル（1行に1つ）から、数えるものを残し、あれば、止める JSON を出す
block() {
  awk '!seen[$0]++' | jq -R -n "$jq_defs"'
    [ inputs | select(. != "" and (is_doc | not) and (is_lock | not) and (is_tmp | not)) ] as $f
    | ($f | length) as $n | select($n > 0)
    | (($f[0:5] | join(", ")) + (if $n > 5 then " ほか \($n - 5) 件" else "" end)) as $shown
    | {
        decision: "block",
        reason: ("コードを変えたが、そのあと Codex にレビューを頼んでいない（変えたファイル: \($shown)）。"
          + "報告の前に ask-codex スキルで差分のレビューを頼む（数分かかるので run_in_background で）。"
          + "頼むのは1つの作業につき1回まで。この作業でもう頼んでいれば、頼み直さない。"
          + "そのときと、Bash で変えた分も含めて、どれも typo・コメント・設定値だけの変更か、利用者やほかのセッションが変えたファイルのときは、"
          + "行の頭に「レビューを省く: <理由>」と書いて終えてよい（ここまでの変更では、もう止めない）。"
          + "作業の途中で止まるだけなら、そのまま終えてよい（次に終えるときに、また確かめる）。")
      }'
}

# Edit などで変えたファイルがあれば、それだけで止める。git は大きなリポジトリで遅いので、要るときだけ見る
out=$(printf '%s\n' "$found" | sed -n "s/^edit$tab//p" | block)
[ -n "$out" ] || out=$(changed_by_bash | block)
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
