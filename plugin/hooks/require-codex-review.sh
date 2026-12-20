#!/usr/bin/env bash
# Stop フック: コードを変えたのに、そのあと Codex にレビューを頼まずに終えようとしたら、一度だけ止める。
# 決まりの元は instructions/claude.md の「Codex によるレビュー」。
#
# 止めるのは1ターンに1回まで（stop_hook_active が true なら通す）。省いてよい変更かどうかは機械で決められないので、
# 2回目は Claude の判断に任せる。
#
# 見るのは、セッション記録（transcript_path の JSONL）に残る、Claude が呼んで失敗しなかったツールだけ。
#   変更: Edit・Write・MultiEdit・NotebookEdit のファイル。文書（.md など）と一時の置き場は数えない
#   依頼: Bash で ask-codex の ask.sh を動かしたもの（コマンドの最初の語で見る。cat で読んだだけなら数えない）
#   最後の依頼より後の変更だけを数える。失敗したツール（tool_result の is_error が true）は、変更にも依頼にも数えない
# すり抜けるもの: Bash で書き換えたファイル、サブエージェントの変更（記録が別のファイル）。
# 記録は非同期に書かれる（文書の記述）。直前の依頼がまだ載っておらず、一度余計に止まることがある。
# 壊れた入力や jq が無いときは止めない（このフックのせいで作業が止まらないように）。
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0

input=$(cat)
printf '%s' "$input" | jq -e 'type == "object"' >/dev/null 2>&1 || exit 0
field() { printf '%s' "$input" | jq -r "$1"; }

[ "$(field '.stop_hook_active // false')" = "true" ] && exit 0
transcript=$(field '.transcript_path // empty | tostring')
scratch=$(field '.scratchpad_dir // empty | tostring')
[ -n "$transcript" ] && [ -r "$transcript" ] || exit 0

# 1行ずつ JSON として読み、読めない行（書きかけの最後の行など）は飛ばす。
# grep は大きな記録を jq に全部渡さないための前ふるい。ツールの行が1つも無ければ grep が 1 で終わり、止めずに抜ける
files=$(grep -F -e '"tool_use"' -e '"is_error":true' "$transcript" | jq -R -n -c --arg scratch "$scratch" '
  def is_doc:
    (split("/") | last) as $base
    | $base != "CMakeLists.txt"
      and ($base | test("\\.(md|mdx|markdown|txt|rst|adoc|asciidoc)$"; "i"));
  def under($d): ($d | rtrimstr("/")) as $d | $d != "" and startswith($d + "/");
  def is_tmp:
    . as $p
    | any(("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", $scratch, ($ENV.TMPDIR // ""));
          . as $d | $p | under($d));
  # コマンドを ; && || | 改行で区切り、どれかの最初の語が ask-codex の ask.sh なら依頼に数える。
  # 頭の「変数=値」と bash などの起動役は飛ばす。cd で scripts に入ってから ./ask.sh と呼ぶ形も拾う
  def is_review:
    . as $cmd
    | any(splits("&&|\\|\\||[;|\n]")
          | sub("^\\s*([A-Za-z_][A-Za-z0-9_]*=\\S*\\s+)*"; "")
          | sub("^((bash|sh|zsh|exec|env|nohup|time)\\s+)+"; "")
          | (capture("^[\"'"'"']?(?<w>[^\\s\"'"'"']+)") // {w: ""}) | .w;
          test("(^|/)ask-codex/scripts/ask\\.sh$")
          or (test("(^|/)ask\\.sh$") and ($cmd | contains("ask-codex"))));
  # 読みながら小さな出来事（依頼・変更・失敗）に変え、それだけを溜める（大きな記録の行を全部抱えると遅い）
  [ inputs | fromjson? | objects
    | if .type? == "assistant" then
        .message.content[]? | objects | select(.type? == "tool_use")
        | ((.id // "") | tostring) as $id
        | if .name == "Bash" then
            # 正規表現は重いので、ask.sh の文字を含むコマンドにだけかける
            ((.input.command // "") | tostring) as $cmd
            | if ($cmd | contains("ask.sh")) and ($cmd | is_review) then {k: "review", id: $id} else empty end
          elif (.name | IN("Edit", "Write", "MultiEdit", "NotebookEdit")) then
            {k: "edit", id: $id, p: ((.input.file_path // .input.notebook_path // "") | tostring)}
          else empty end
      elif .type? == "user" then
        .message.content[]? | objects
        | select(.type? == "tool_result" and .is_error == true) | {k: "failed", id: (.tool_use_id | tostring)}
      else empty end ] as $all
  | ([ $all[] | select(.k == "failed") | {(.id): true} ] | add // {}) as $failed
  | [ $all[] | select(.k != "failed" and ($failed[.id] | not)) ] as $events
  | ([ $events | to_entries[] | select(.value.k == "review") | .key ] | last) as $last
  | (if $last == null then $events else $events[($last + 1):] end)
  | [ .[] | select(.k == "edit") | .p | select(. != "" and (is_doc | not) and (is_tmp | not)) ]
  | reduce .[] as $p ({seen: {}, out: []}; if .seen[$p] then . else .seen[$p] = true | .out += [$p] end)
  | .out
') || exit 0

[ "$files" != "[]" ] || exit 0

jq -n --argjson f "$files" '
  ($f | length) as $n
  | (($f[0:5] | join(", ")) + (if $n > 5 then " ほか \($n - 5) 件" else "" end)) as $shown
  | {
      decision: "block",
      reason: ("コードを変えたが、そのあと Codex にレビューを頼んでいない（変えたファイル: \($shown)）。"
        + "報告の前に ask-codex スキルで差分のレビューを頼む（数分かかるので run_in_background で）。"
        + "typo・コメント・設定値だけの変更か、レビューの指摘を直しただけなら、そう一言書いて終えてよい（このフックは続けて二度は止めない）。")
    }'
