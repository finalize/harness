#!/usr/bin/env bash
# plugin/hooks/require-codex-review.sh（Stop フック）のテスト。
# 偽のセッション記録（JSONL）を作って、フックに Stop の入力を渡す。モデルも Codex も呼ばない。
# Edit などのファイルのパスは、記録に書くだけで、実際には作らない。
# Bash の変更は、使い捨ての git のリポジトリのファイルの更新時刻を、記録の時刻に合わせて置いて見る（待たない）。
unset CDPATH
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$here/lib.sh"
hook="${REVIEW_HOOK:-$here/../plugin/hooks/require-codex-review.sh}"

tmp=$(new_tmp)
trap 'rm -rf "$tmp"' EXIT
# scratchpad は一時の置き場の外に置く（一時の置き場の除外と、scratchpad の除外を別々に試すため）
scratch="/work/scratchpad"

# --- 記録の行を作る部品。$tr に1行ずつ足す ---
tr=""
n=0
at="" # 次に足す行の時刻（空なら、時刻の無い行になる）
cwd="/work/app"
agent="" # サブエージェントの記録の行なら、その名前
new_transcript() { tr="$tmp/$1.jsonl"; : >"$tr"; at="" cwd="/work/app"; }
line() { # line <JSON> — 時刻と現在地と、誰の記録かの印を付けて足す
  jq -nc --argjson l "$1" --arg at "$at" --arg cwd "$cwd" --arg agent "$agent" \
    '$l + {cwd:$cwd,isSidechain:($agent != "")} + (if $agent == "" then {} else {agentId:$agent} end) + (if $at == "" then {} else {timestamp:$at} end)' >>"$tr"
}
tool() { # tool <名前> <input の JSON> — 呼び出しの id を $id に残す
  n=$((n + 1))
  id="toolu_$n"
  line "$(jq -nc --arg n "$1" --argjson i "$2" --arg id "$id" \
    '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",id:$id,name:$n,input:$i}]}}')"
}
edit() { tool Edit "$(jq -nc --arg p "$1" '{file_path:$p,old_string:"a",new_string:"b"}')"; }
write() { tool Write "$(jq -nc --arg p "$1" '{file_path:$p,content:"x"}')"; }
bash_call() { tool Bash "$(jq -nc --arg c "$1" '{command:$c}')"; }
failed() { # failed <id> — その呼び出しが失敗した結果を足す
  line "$(jq -nc --arg id "$1" \
    '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:$id,is_error:true,content:"Error"}]}}')"
}
ended() { # ended <id> — その呼び出しが終わった結果を足す
  line "$(jq -nc --arg id "$1" \
    '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:$id,content:"ok"}]}}')"
}
says() { line "$(jq -nc --arg t "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$t}]}}')"; }
user_text() { jq -nc --arg t "$1" '{type:"user",message:{role:"user",content:$t}}' >>"$tr"; }
tool_result() {
  jq -nc --arg t "$1" \
    '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:"x",content:$t}]}}' >>"$tr"
}
ask="/Users/me/.claude/skills/ask-codex/scripts/ask.sh -t review -C /work/app - < /tmp/brief.md"

# run [足す入力の JSON] — フックを流し、出力を $out、終了コードを $code に入れる
run() {
  local more='{}'
  [ $# -eq 0 ] || more=$1
  out=$(jq -nc --arg t "$tr" --arg s "$scratch" --argjson more "$more" \
    '{hook_event_name:"Stop",session_id:"s",transcript_path:$t,cwd:"/work/app",scratchpad_dir:$s,stop_hook_active:false,background_tasks:[]} + $more' |
    "$hook")
  code=$?
}
decision() { printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null; }
reason() { printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null; }
# blocks <説明> [足す入力] / passes <説明> [足す入力] — 今の記録で流す。止めるかどうかは出力の JSON で伝え、終了コードはいつも 0
blocks() { local what=$1; shift; run "$@"; check "$what" "0 block" "$code $(decision)"; }
passes() { local what=$1; shift; run "$@"; check "$what" "0 " "$code $out"; }

# === 止める ===

new_transcript edit-no-review
edit /work/app/src/cart.ts
blocks "コードを変えて、Codex に一度も頼んでいなければ止める"
has "止めた理由に、変えたファイルが出る" "/work/app/src/cart.ts" "$(reason)"
has "止めた理由に、止めずに終えてよい場合が書いてある（2回目は止めないので、Claude が選べる）" "typo" "$(reason)"
ended "$id"
blocks "成功した結果が記録に載っても、変更に数える"

new_transcript review-then-edit
edit /work/app/src/cart.ts
bash_call "$ask"
edit /work/app/src/price.ts
blocks "Codex に頼んだ後にコードを変えていれば止める"
lacks "依頼より前に変えたファイルは、理由に出さない" "cart.ts" "$(reason)"
has "止めた理由は、1つの作業で2回目を頼ませない（Codex の利用枠がすぐ無くなる）" "もう頼んでいれば、頼み直さない" "$(reason)"

new_transcript two-reviews
edit /work/app/src/a.ts
bash_call "$ask"
edit /work/app/src/b.ts
bash_call "$ask"
passes "依頼が2回あれば、最後の依頼を基準にする（その後に変更が無ければ止めない）"
edit /work/app/src/c.ts
run
check "最後の依頼の後に変えれば止める" "block" "$(decision)"
lacks "最初と最後の依頼の間の変更は、理由に出さない" "b.ts" "$(reason)"

new_transcript code-then-doc
edit /work/app/src/a.ts
edit /work/app/README.md
blocks "コードの後に文書を変えても、コードの変更は消えない"
has "理由にコードのファイルが出る" "/work/app/src/a.ts" "$(reason)"

new_transcript write-tool
write /work/app/src/new.ts
blocks "Write で作ったファイルも、変えたファイルに数える"

new_transcript notebook
tool NotebookEdit '{"notebook_path":"/work/app/analysis.ipynb","new_source":"x"}'
blocks "NotebookEdit（notebook_path）も、変えたファイルに数える"

new_transcript multiedit
tool MultiEdit '{"file_path":"/work/app/a.py","edits":[]}'
blocks "MultiEdit も、変えたファイルに数える"

new_transcript other-bash
edit /work/app/src/cart.ts
bash_call "git diff --stat"
blocks "ask.sh でない Bash は、依頼に数えない"

new_transcript cat-ask
edit /work/app/src/cart.ts
bash_call "cat /Users/me/.claude/skills/ask-codex/scripts/ask.sh"
blocks "ask.sh を cat で読んだだけなら、依頼に数えない（コマンドの最初の語で見る）"

new_transcript other-ask
edit /work/app/src/cart.ts
bash_call "/work/other/scripts/ask.sh"
blocks "ask-codex のものでない ask.sh は、依頼に数えない"

new_transcript description-only
edit /work/app/src/cart.ts
tool Bash '{"command":"git diff","description":"ask-codex/scripts/ask.sh に渡す差分を作る"}'
blocks "Bash の説明文に ask.sh とあっても、依頼に数えない（command だけを見る）"

new_transcript ask-in-text
edit /work/app/src/cart.ts
user_text "終わったら $ask で見てもらって"
tool_result "使い方: ask-codex/scripts/ask.sh -t review"
blocks "利用者の文やツールの結果に ask.sh の文字があっても、依頼に数えない（Claude が動かしたかで見る）"

new_transcript failed-ask
edit /work/app/src/cart.ts
bash_call "$ask"
failed "$id"
blocks "依頼が失敗していれば（拒否・異常終了）、依頼に数えない"

new_transcript user-side-tool-use
edit /work/app/src/cart.ts
jq -nc --arg c "$ask" '{type:"user",message:{role:"user",content:[{type:"tool_use",id:"u1",name:"Bash",input:{command:$c}}]}}' >>"$tr"
blocks "assistant 以外の行の tool_use は、依頼に数えない"

new_transcript spaced-json
printf '{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "s1", "name": "Edit", "input": {"file_path": "/work/app/a.ts"}}]}}\n' >>"$tr"
blocks "空白を含む形で書かれた JSON の行も読む"

new_transcript many-content
jq -nc '{type:"assistant",message:{content:[{type:"text",text:"直す"},{type:"tool_use",id:"m1",name:"Edit",input:{file_path:"/work/app/a.ts"}}]}}' >>"$tr"
blocks "1つの行の2つ目以降のツール呼び出しも見る"

new_transcript empty-scratch
edit /work/app/src/a.ts
blocks "scratchpad_dir が空でも、コードの変更は除外しない" '{"scratchpad_dir":""}'
blocks "scratchpad_dir が無くても、コードの変更は除外しない" '{"scratchpad_dir":null}'

new_transcript scratch-sibling
write /work/scratchpad-other/plan.sh
blocks "scratchpad と名前が前方一致するだけの別の場所は、除外しない"

new_transcript code-like-names
edit /work/app/README.md.ts
edit /work/app/docs.md/build.py
edit /work/app/CMakeLists.txt
edit /work/app/src/file.lock.ts
run
for f in README.md.ts docs.md/build.py CMakeLists.txt file.lock.ts; do
  has "名前の途中が文書やロックファイルに似ているだけのコードは数える [$f]" "$f" "$(reason)"
done

new_transcript same-file
edit /work/app/src/a.ts
edit /work/app/src/a.ts
write /work/app/src/b,c.py
run
check "同じファイルを何度変えても、理由には1回だけ出す" "1" "$(reason | grep -o 'src/a.ts' | wc -l | tr -d ' ')"
has "カンマを含むファイル名も、そのまま出す" "/work/app/src/b,c.py" "$(reason)"

new_transcript six-files
for f in 1 2 3 4 5 6; do edit "/work/app/src/f$f.ts"; done
run
has "5件を超えたら、残りの件数を出す" "ほか 1 件" "$(reason)"
lacks "6件目は出さない" "f6.ts" "$(reason)"

# 記録は非同期に書かれるので、最後の行が書きかけで途切れていることがある
new_transcript truncated-line
edit /work/app/src/cart.ts
printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"ls' >>"$tr"
blocks "途中で切れた行が混じっていても、読める行で判定する"

# === 止めない ===

new_transcript edit-then-review
edit /work/app/src/cart.ts
bash_call "$ask"
passes "コードを変えた後に Codex に頼んでいれば止めない"
ended "$id"
passes "依頼が成功した結果が記録に載っても、依頼に数える"

new_transcript ask-forms
edit /work/app/src/a.ts
bash_call "export PATH=/opt/node/bin:\$PATH; FOO=1 /Users/me/.claude/skills/ask-codex/scripts/ask.sh -C /work/app - < /tmp/b.md"
passes "export の後や、変数=値 を前に付けた依頼も数える"

new_transcript ask-cd
edit /work/app/src/a.ts
bash_call "cd /Users/me/.claude/skills/ask-codex/scripts && ./ask.sh -t review -C /work/app - < /tmp/b.md"
passes "scripts に cd してから ./ask.sh と呼んだ依頼も数える"

new_transcript ask-bash
edit /work/app/src/a.ts
bash_call "bash ./ask-codex/scripts/ask.sh < brief.md"
passes "bash で起動した依頼も、引数が違っても数える"

new_transcript failed-edit
edit /work/app/src/cart.ts
failed "$id"
passes "失敗した Edit（置き換え先が見つからない等）は、変更に数えない"

new_transcript docs-only
edit /work/app/README.md
edit /work/app/docs/GUIDE.MD
write /work/app/docs/guide.mdx
write /work/app/docs/guide.rst
write /work/app/docs/guide.asciidoc
write /work/app/docs/notes.txt
passes "文書（.md・.MD・.mdx・.rst・.asciidoc・.txt）だけの変更では止めない"

new_transcript locks-only
for f in yarn.lock bun.lockb pnpm-lock.yaml go.sum gradle.lockfile packages.lock.json .terraform.lock.hcl; do edit "/work/app/$f"; done
passes "依存のロックファイルだけの変更では止めない"

new_transcript scratch-only
write "$scratch/plan.sh"
write /private/tmp/claude-501/x/try.py
write /tmp/a.py
write /var/folders/x/a.py
write /private/var/folders/x/a.py
passes "scratchpad と一時の置き場（/tmp・/var/folders）のファイルだけなら止めない"

new_transcript scratch-slash
write "$scratch/plan.sh"
passes "scratchpad_dir の末尾に / があっても、その下を除外する" "{\"scratchpad_dir\":\"$scratch/\"}"

new_transcript tmpdir
write /work/mytmp/a.py
TMPDIR=/work/mytmp/ passes "TMPDIR の下のファイルも除外する"
TMPDIR='' blocks "TMPDIR が空でも、何でも一時の置き場とはみなさない"

new_transcript read-only
tool Read '{"file_path":"/work/app/src/cart.ts"}'
bash_call "ls"
passes "読んだだけ（Read・Bash）なら止めない"

new_transcript already-continued
edit /work/app/src/cart.ts
passes "stop_hook_active が true（このフックで一度止めた後）なら止めない" '{"stop_hook_active":true}'

tr="$tmp/does-not-exist.jsonl"
passes "記録が無ければ止めない"

new_transcript broken-input
edit /work/app/src/cart.ts
out=$(printf '{"transcript_path":"%s",' "$tr" | "$hook")
code=$?
check "Stop の入力が途中で切れていたら止めない" "" "$out"
check "そのときも 0 で終わる" "0" "$code"
out=$(printf '{"transcript_path":"%s","stop_hook_active":false} 余計な文字' "$tr" | "$hook")
check "Stop の入力の後ろに余計なものが付いていたら、読めた部分で判定せず止めない" "" "$out"

new_transcript no-jq
edit /work/app/src/cart.ts
input=$(jq -nc --arg t "$tr" '{transcript_path:$t,stop_hook_active:false}')
out=$(printf '%s' "$input" | PATH=/bin /bin/bash "$hook")
code=$?
check "jq が無ければ止めない" "" "$out"
check "jq が無くても 0 で終わる" "0" "$code"

# === 省くと書いたとき ===

new_transcript skip-line
edit /work/app/src/config.ts
says "上限を 2 にした。
レビューを省く: 設定値だけの変更"
user_text "ありがとう。次の話だけど"
says "はい"
passes "「レビューを省く: 理由」と書いた変更では、次のターンでも止めない"
edit /work/app/src/cart.ts
blocks "省くと書いた後に変えれば、また止める"
lacks "省くと書いた変更は、理由に出さない" "config.ts" "$(reason)"

new_transcript skip-as-told
edit /work/app/src/config.ts
run
told=$(reason | sed -n 's/.*「\(レビューを省く[^」]*\)」.*/\1/p')
says "$told"
passes "止めた理由に書いてある形をそのまま書けば、通る（案内と照らす形がずれない）"

new_transcript skip-timed
at=2026-01-02T03:00:00.000Z; edit /work/app/src/config.ts
at=2026-01-02T03:01:00.000Z; says "レビューを省く: 設定値だけの変更"
passes "本物の記録のように時刻が付いていても、省くと読む"
at=2026-01-02T03:02:00.000Z; edit /work/app/src/cart.ts
blocks "省くと書いた時刻より後の変更では止める"
lacks "省くと書いた時刻より前の変更は、理由に出さない" "config.ts" "$(reason)"

for form in "**レビューを省く:** 指摘を直しただけ" "**レビューを省く**：指摘を直しただけ" "- レビューを省く: 指摘を直しただけ" "レビューを省く：　指摘を直しただけ"; do
  new_transcript skip-form
  edit /work/app/src/cart.ts
  says "直した。
$form"
  passes "飾りや全角のコロンが付いていても、省くと読む [$form]"
done

new_transcript skip-mention
edit /work/app/src/cart.ts
says "直した。レビューを省く: と書けば止まらない仕組みだが、今回は頼む"
blocks "文の途中に出てきただけなら、省くとは読まない"

for form in "レビューを省く:" "**レビューを省く:**" "レビューを省く:
理由は次の行" "> レビューを省く: typo" "レビューを省くかは確認中です。"; do
  new_transcript skip-not
  edit /work/app/src/cart.ts
  says "$form"
  blocks "理由が無い・引用・宣言でない文なら、省くとは読まない [$form]"
done

for form in "-レビューを省く: typo" "\`\`\`diff
 レビューを省く: typo
\`\`\`" "書き方は次のとおり。
\`\`\`
レビューを省く: <理由>
\`\`\`
以上"; do
  new_transcript skip-quoted
  edit /work/app/src/cart.ts
  says "$form"
  blocks "差分や見本の中に出てきただけなら、省くとは読まない [$form]"
done
new_transcript skip-after-sample
edit /work/app/src/cart.ts
says "\`\`\`
npm test
\`\`\`
レビューを省く: 設定値だけの変更
\`\`\`
ok
\`\`\`"
passes "見本と見本の間に書いた宣言は、省くと読む"

new_transcript skip-by-others
edit /work/app/src/cart.ts
user_text "レビューを省く: いつもの"
tool_result "レビューを省く: 例"
blocks "利用者の文やツールの結果に同じ形があっても、省くとは読まない（Claude が書いたかで見る）"

new_transcript no-answer
edit /work/app/src/cart.ts
says "テストが終わるのを待つ"
user_text "どう？"
says "通った"
blocks "省くとも書かず、頼みもしなければ、次のターンの終わりにまた止める（途中で一度止まっただけで、忘れない）"

new_transcript lagging-text
edit /work/app/src/config.ts
passes "最後の文がまだ記録に載っていなくても、Stop の入力の側で読んで止めない" \
  '{"last_assistant_message":"直した。\nレビューを省く: 設定値だけの変更"}'
blocks "Stop の入力に最後の文があるだけでは、止めるのをやめない" '{"last_assistant_message":"直した。レビューを省く: と書けば終われる"}'

# === サブエージェント ===

# sub <名前> — ここから先の行を、サブエージェントの記録に足す。main で元に戻す
sub() { main_tr=$tr agent=$1; mkdir -p "${tr%.jsonl}/subagents"; tr="${tr%.jsonl}/subagents/agent-$1.jsonl"; }
main() { tr=$main_tr agent=""; }

new_transcript sub-edit
at=2026-01-02T03:00:00.000Z; tool Agent '{"prompt":"直して"}'
sub a1; at=2026-01-02T03:00:10.000Z; edit /work/app/src/cart.ts; main
blocks "サブエージェントが変えたファイルも数える"
has "サブエージェントが変えたファイルが理由に出る" "/work/app/src/cart.ts" "$(reason)"
at=2026-01-02T03:01:00.000Z; bash_call "$ask"
passes "サブエージェントが変えた後に、本体が頼んでいれば止めない"
sub a1; at=2026-01-02T03:02:00.000Z; edit /work/app/src/price.ts; main
blocks "本体が頼んだ後に、サブエージェントが変えれば止める（別の記録とも時刻の順で比べる）"
lacks "頼む前にサブエージェントが変えたファイルは、理由に出さない" "cart.ts" "$(reason)"
sub a1; at=2026-01-02T03:03:00.000Z; bash_call "$ask"; main
passes "サブエージェントが自分の変更を頼んでも、依頼に数える"

new_transcript sub-asks-own
at=2026-01-02T03:00:00.000Z; edit /work/app/src/cart.ts
for a in a1 a2; do sub "$a"; at=2026-01-02T03:01:00.000Z; edit "/work/app/src/$a.ts"; main; done
sub a1; at=2026-01-02T03:02:00.000Z; bash_call "$ask"; main
run
for f in cart a2; do has "サブエージェントが頼んでも、ほかの記録の変更は消えない [$f]" "$f.ts" "$(reason)"; done
lacks "頼んだサブエージェントの変更は、理由に出さない" "a1.ts" "$(reason)"

new_transcript two-subs
at=2026-01-02T03:00:00.000Z; tool Agent '{"prompt":"直して"}'
printf '{"type":"assistant","message":' >>"$tr"
for f in cart price stock; do
  sub "$f"; at=2026-01-02T03:00:10.000Z; edit "/work/app/src/$f.ts"; printf '{"type":"assistant","message":' >>"$tr"; main
done
run
for f in cart price stock; do
  has "サブエージェントが何人いても、記録の最後が書きかけでも、全員の変更を数える [$f]" "$f.ts" "$(reason)"
done

new_transcript sub-skip
at=2026-01-02T03:00:00.000Z; edit /work/app/src/cart.ts
sub a1; at=2026-01-02T03:01:00.000Z; edit /work/app/src/label.ts; says "レビューを省く: コメントだけの変更"; main
blocks "サブエージェントが省くと書いても、本体の変更までは省けない"
lacks "サブエージェントは、自分の変更なら省ける" "label.ts" "$(reason)"

new_transcript running
edit /work/app/src/cart.ts
tasks() { jq -nc '{background_tasks:($ARGS.positional | map({id:"b",type:.,status:"running"}))}' --args "$@"; }
for kind in subagent workflow; do
  passes "$kind が動いている間は、作業の途中なので止めない" "$(tasks "$kind")"
done
passes "ほかの作業と並んで動いていても、サブエージェントに気づく" "$(tasks shell subagent)"
# 開発サーバーや見張り、待機中の仲間を残したままの会話で、ずっと止まらなくなるのを避ける
for kind in shell monitor teammate; do
  blocks "$kind だけなら止める" "$(tasks "$kind")"
done

# === Bash で変えたファイル ===

# フックは一時の置き場の変更を数えないので、ここだけは一時の置き場でなく、リポジトリの中の無視された場所に作る
mkdir -p "$here/../.test-tmp"
work=$(cd "$(mktemp -d "$here/../.test-tmp/hook.XXXXXX")" && pwd -P)
trap 'rm -rf "$tmp" "$work"' EXIT
# 手元の git の設定（コミットの署名、無視の一覧など）に左右されないようにする
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

utc() { TZ=UTC touch -t "20260102${1//:/}" "$2"; } # utc <時:分.秒> <ファイル> — 更新時刻を 2026-01-02 のその時刻（小数の無い秒）にする
new_repo() { # new_repo <名前> — 02:00 にコミットした src/a.ts と README.md のあるリポジトリを作り、場所を $repo に入れる
  repo="$work/$1"
  mkdir -p "$repo/src"
  git init -q "$repo"
  printf 'export const a = 1;\n' >"$repo/src/a.ts"
  printf '# readme\n' >"$repo/README.md"
  printf 'dist/\n' >"$repo/.gitignore"
  utc 02:00.00 "$repo/src/a.ts"; utc 02:00.00 "$repo/README.md"; utc 02:00.00 "$repo/.gitignore"
  commit 02:00:00
}
commit() { # commit <時:分:秒> [作者の日時] — その時刻に、いまの変更を全部コミットする
  git -C "$repo" add -A
  GIT_AUTHOR_DATE="2026-01-02T${2:-$1}Z" GIT_COMMITTER_DATE="2026-01-02T$1Z" \
    git -C "$repo" -c user.name=t -c user.email=t@example.invalid -c core.hooksPath=/dev/null commit -qm "$1"
}
ran() { # ran <始まり> <終わり> <コマンド> — その間（どちらも .500 秒）に動いて終わった Bash を記録に足す
  at="2026-01-02T$1.500Z"; bash_call "$3"
  at="2026-01-02T$2.500Z"; ended "$id"
}
changed() { printf 'export const a = 2;\n' >"$repo/$1"; utc "$2" "$repo/$1"; } # changed <ファイル> <時:分.秒>

case "$work/" in
  /tmp/* | /private/tmp/* | /var/folders/* | /private/var/folders/* | "${TMPDIR:-/nonexistent}"*)
    echo "  飛ばす: リポジトリが一時の置き場にある（Bash の変更のテストは、一時の置き場の外でだけ流せる）"
    finish
    exit
    ;;
esac

new_repo sed; new_transcript bash-edit; cwd=$repo
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.01
blocks "Bash が動いている間に変わったファイルを数える"
has "Bash で変えたファイルが理由に出る" "$repo/src/a.ts" "$(reason)"
at=2026-01-02T03:01:00.000Z; bash_call "$ask"
passes "Bash で変えた後に頼んでいれば止めない"

new_repo later; new_transcript bash-later; cwd=$repo
ran 03:00:00 03:00:02 "git status"
ran 03:01:00 03:01:02 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:01.01
blocks "2回目以降の Bash で変えたファイルも数える"

# 同じ秒の中の前後も、取り違えない（更新時刻は 03:00:02.000）
new_repo edge
for w in "02.000 02.900 block 始まった瞬間" "01.100 02.000 block 終わった瞬間" "02.001 02.900 - 始まる直前" "01.100 01.999 - 終わった直後"; do
  read -r from to want when <<<"$w"
  new_transcript edge; cwd=$repo
  at="2026-01-02T03:00:${from}Z"; bash_call "npm test"; at="2026-01-02T03:00:${to}Z"; ended "$id"
  changed src/a.ts 03:00.02
  if [ "$want" = block ]; then blocks "${when}の変更は数える"; else passes "${when}の変更は数えない"; fi
done

new_repo same-ms; new_transcript same-ms; cwd=$repo
at=2026-01-02T03:00:00.000Z; bash_call "./fix.sh"; at=2026-01-02T03:00:01.106Z; ended "$id"
changed src/a.ts 03:00.01; touch -d 2026-01-02T03:00:01.1069Z "$repo/src/a.ts"
blocks "終わったのと同じミリ秒の変更も数える（記録はミリ秒まで、更新時刻はもっと細かい）"

new_repo docs-then-bash; new_transcript doc-and-bash; cwd=$repo
at=2026-01-02T03:00:00.000Z; edit "$repo/README.md"
ran 03:00:10 03:00:12 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.11
blocks "Edit で変えたのが文書だけなら、Bash の分も見る"

new_repo failed; new_transcript bash-failed; cwd=$repo
at=2026-01-02T03:00:00.000Z; bash_call "sed -i '' 's/1/2/' src/a.ts && npm test"
at=2026-01-02T03:00:09.000Z; failed "$id"
changed src/a.ts 03:00.01
blocks "書き換えた後のテストが落ちて Bash が失敗しても、変わったファイルは数える"

new_repo committed; new_transcript bash-committed; cwd=$repo
ran 03:00:00 03:00:02 "python3 fix.py"
changed src/a.ts 03:00.01
ran 03:00:10 03:00:12 "git commit -am fix"
commit 03:00:11
blocks "Bash で変えて、頼まずにコミットまで済ませていれば止める"
ran 03:00:20 03:00:22 "git commit -am docs"
changed README.md 03:00.21
commit 03:00:21
blocks "その後にほかのコミットを重ねても、前のコミットの変更を数える"

new_repo quick; new_transcript bash-quick; cwd=$repo
ran 03:00:00 03:00:01 "sed -i '' 's/1/2/' src/a.ts && git commit -am fix"
changed src/a.ts 03:00.01
commit 03:00:01
touch -d 2026-01-02T03:00:01.400Z "$repo/src/a.ts" # コミットの日時は秒まで。更新時刻は小数まである
blocks "変えたのと同じ秒にコミットしていても数える"

repo="$work/fresh"; mkdir -p "$repo/src"; git init -q "$repo"; new_transcript bash-fresh; cwd=$repo
ran 03:00:00 03:00:02 "npm create app . && git add -A"
changed src/a.ts 03:00.01
git -C "$repo" add -A
blocks "最初のコミットの前の、ステージしただけのファイルも数える"

new_repo untracked; new_transcript bash-new-file; cwd=$repo
ran 03:00:00 03:00:02 "mkdir -p src/new && cat > 'src/new/b c.ts' <<'EOF'"
mkdir -p "$repo/src/new"
changed "src/new/b c.ts" 03:00.01
changed "src/new/日本語.ts" 03:00.01
changed "src/new/引用符\".ts" 03:00.01
changed "-n.ts" 03:00.01
changed "@1767322801" 03:00.01
run
for f in "src/new/b c.ts" "src/new/日本語.ts" "src/new/引用符\".ts" "/-n.ts" "@1767322801"; do
  has "新しく作った、変わった名前のファイルも数える [$f]" "$f" "$(reason)"
done

new_repo running; new_transcript bash-no-result; cwd=$repo
at=2026-01-02T03:00:00.000Z; bash_call "./fix.sh"
changed src/a.ts 03:00.05
blocks "終わりがまだ記録に載っていない Bash は、いままで動いていたとみなす"
changed src/a.ts 03:11.00
passes "それでも、Bash が動ける長さ（10分）より後の変更は数えない"

new_repo by-user; new_transcript bash-outside; cwd=$repo
ran 03:00:00 03:00:02 "npm test"
changed src/a.ts 03:00.30
passes "Bash が動いていない間に変わったファイルは数えない（利用者が自分で直した分）"
ran 03:01:00 03:01:02 "npm test"
passes "その後に Bash を動かしても、前の更新は数えない"

new_repo before-ask; new_transcript bash-then-ask; cwd=$repo
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.01
at=2026-01-02T03:01:00.000Z; bash_call "$ask"
ran 03:02:00 03:02:02 "git commit -am fix && git push"
commit 03:02:01
passes "頼んだ後にコミットと push をしただけなら止めない"

new_repo across; new_transcript bash-across-ask; cwd=$repo
at=2026-01-02T03:00:00.000Z; bash_call "./slow-fix.sh"; slow=$id
at=2026-01-02T03:00:10.000Z; bash_call "$ask"; ended "$id"
at=2026-01-02T03:00:30.000Z; ended "$slow"
changed src/a.ts 03:00.05
passes "頼む前から動いていた Bash が、頼む前に変えた分は数えない"
changed src/a.ts 03:00.20
blocks "頼む前から動いていた Bash が、頼んだ後に変えた分は数える"

new_repo ask-failed; new_transcript bash-ask-failed; cwd=$repo
at=2026-01-02T03:00:00.000Z; bash_call "sed -i '' 's/1/2/' src/a.ts; $ask"
changed src/a.ts 03:00.01
at=2026-01-02T03:00:05.000Z; failed "$id"
blocks "変えてから頼むまでを1つの Bash で行い、依頼が失敗していれば、変更だけを数える"
at=2026-01-02T03:00:10.000Z; bash_call "sed -i '' 's/2/3/' src/a.ts; $ask"
changed src/a.ts 03:00.11
at=2026-01-02T03:00:15.000Z; ended "$id"
passes "変えてから頼むまでを1つの Bash で行い、依頼が成功していれば止めない"

# git が書き戻しただけのファイルは、最後のコミットより後の更新時刻になる
new_repo pulled; new_transcript bash-pull; cwd=$repo
ran 03:00:00 03:00:01 "git status"
changed src/a.ts 02:30.00
commit 03:00:30
ran 03:01:00 03:01:03 "git pull --ff-only"
utc 03:01.02 "$repo/src/a.ts"
passes "git pull や checkout で、コミット済みの中身に書き戻されただけのファイルは数えない"

# rebase は、作者の日時を元のまま、コミットの日時を新しくして、ファイルも書き直す
new_repo rebased; new_transcript bash-rebase; cwd=$repo
ran 03:01:00 03:01:05 "git pull"
changed src/a.ts 03:01.02
commit 03:01:03 02:30:00
passes "rebase で積み直されただけのファイルは数えない（レビューの後の rebase で止めない）"
new_transcript bash-amend-ask-rebase; cwd=$repo
ran 02:40:00 02:40:01 "git commit --amend --no-edit"
at=2026-01-02T02:50:00.000Z; bash_call "$ask"
ran 03:01:00 03:01:05 "git pull --rebase"
passes "頼む前に --amend を使っていても、頼んだ後の rebase では止めない"

new_repo amended; new_transcript bash-amend; cwd=$repo
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.01
ran 03:00:10 03:00:12 "git commit -a --amend --no-edit"
commit 03:00:11 02:00:00
blocks "--amend は作者の日時を引き継ぐが、変えてから足し込んだファイルは数える"

new_repo quiet; new_transcript bash-not-code; cwd=$repo
ran 03:00:00 03:00:05 "npm install && npm run build && sed -i '' 's/a/b/' README.md"
mkdir -p "$repo/dist"
for f in README.md package-lock.json pnpm-lock.yaml Cargo.lock dist/out.js; do changed "$f" 03:00.01; done
passes "文書、依存のロックファイル、git が無視するファイルだけなら止めない"

# 別の作業ツリー。コマンドに場所が出てくるものだけを見る
new_repo nested; new_transcript nested-repo; cwd=$repo
ran 03:00:00 03:00:02 "git clone https://example.invalid/x.git"
git init -q "$repo/x"
git -C "$repo/x" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
utc 03:00.01 "$repo/x"
passes "中に置いた別のリポジトリは、変えたファイルに数えない"

new_repo other; other=$repo
changed src/a.ts 03:00.01
new_repo here
new_transcript elsewhere-unnamed; cwd=$repo
ran 03:00:00 03:00:02 "npm test"
passes "コマンドに出てこない別の作業ツリーの変更は数えない（ほかのセッションの作業）"
for cmd in "sed -i '' 's/1/2/' $other/src/a.ts" "sed -i '' 's/1/2/' ../other/src/a.ts" "cd ../other && sed -i '' 's/1/2/' src/a.ts" "git -C ../other apply fix.patch" "python3 fix.py --root=$other"; do
  new_transcript elsewhere; cwd=$repo
  ran 03:00:00 03:00:02 "$cmd"
  blocks "コマンドに場所が出てくる別の作業ツリーの変更は数える [$(printf '%s' "$cmd" | sed "s#$work#…#")]"
done

for cmd in "cd other && sed -i '' 's/1/2/' src/a.ts" "sed -i '' 's/1/2/' other/src/a.ts"; do
  new_transcript elsewhere-relative; cwd=$work
  ran 03:00:00 03:00:02 "$cmd"
  blocks "./ や / で始まらない場所でも、別の作業ツリーとして見る [$cmd]"
done
new_transcript elsewhere-time; cwd=$repo
ran 03:00:00 03:00:02 "npm test"
ran 03:01:00 03:01:02 "git -C ../other status"
passes "別の作業ツリーは、そこで Bash が動いていた時間だけを見る"

git -C "$other" worktree add -q --detach "$work/linked" HEAD
repo="$work/linked"; new_transcript linked-worktree; cwd=$repo
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.01
blocks "git worktree で作った作業ツリーでも数える"
new_transcript elsewhere-home; cwd=/usr/share
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' ~/other/src/a.ts"
HOME=$work blocks "ホームからの書き方（チルダ）の場所も、別の作業ツリーとして見る"

new_repo dotfiles; new_transcript home-repo; cwd=/usr/share
ran 03:00:00 03:00:02 "cd ~ && ./setup.sh"
changed new.ts 03:00.01
HOME=$repo passes "ホームそのものが git のリポジトリなら、未追跡のファイルは見ない（数えるだけで時間切れになる）"
changed src/a.ts 03:00.01
HOME=$repo blocks "ホームそのものが git のリポジトリでも、追跡しているファイルの変更は数える"

# 一時の置き場には、展開した他人のリポジトリがあり得る。git が動いた場所を書き残す偽物を挟んで見る
mkdir -p "$tmp/spy"
printf '#!/bin/sh\npwd -P >>"%s"\nexec "%s" "$@"\n' "$tmp/git-ran-in" "$(command -v git)" >"$tmp/spy/git"
chmod +x "$tmp/spy/git"
git init -q "$tmp/theirs"
printf 'a\n' >"$tmp/theirs/a.ts"; utc 03:00.01 "$tmp/theirs/a.ts"
new_repo here2; ln -s "$tmp/theirs" "$repo/link"
for cmd in "ls $tmp/theirs/a.ts" "ls ./link/a.ts"; do
  new_transcript theirs; cwd=$repo
  ran 03:00:00 03:00:02 "$cmd"
  : >"$tmp/git-ran-in"
  PATH="$tmp/spy:$PATH" passes "一時の置き場のリポジトリの変更は数えない [${cmd#ls "$tmp"}]"
  check "一時の置き場のリポジトリでは、git を動かさない [${cmd#ls "$tmp"}]" "$repo" "$(sort -u "$tmp/git-ran-in")"
done

# リポジトリの設定に書かれたコマンドが、フックから動かないこと
ran_by_hook() { [ -e "$tmp/ran-by-hook" ] && echo yes || echo no; }
cat >"$tmp/fake-gpg" <<EOF
#!/bin/sh
touch "$tmp/ran-by-hook"
cat >/dev/null
echo '[GNUPG:] SIG_CREATED ' >&2
printf -- '-----BEGIN PGP SIGNATURE-----\n\nx\n-----END PGP SIGNATURE-----\n'
EOF
chmod +x "$tmp/fake-gpg"
new_repo signed; new_transcript config-commands; cwd=$repo
ran 03:00:00 03:00:02 "git commit -am fix"
changed src/a.ts 03:00.01
git -C "$repo" config gpg.program "$tmp/fake-gpg"
git -C "$repo" config commit.gpgSign true
commit 03:00:01
git -C "$repo" config log.showSignature true
git -C "$repo" config core.fsmonitor "touch '$tmp/ran-by-hook'; false"
rm -f "$tmp/ran-by-hook"
blocks "設定にコマンドが書いてあるリポジトリでも、変更は数える"
check "署名の検証や fsmonitor のコマンドは動かさない" "no" "$(ran_by_hook)"

for key in clean process; do
  new_repo "filter-$key"; new_transcript "filter-$key"; cwd=$repo
  for i in 1 2 3; do
    printf '*.%s filter=x=%s\n' "$i" "$i" >>"$repo/.gitattributes"
    cp "$repo/src/a.ts" "$repo/f.$i" # 大きさが変わると、git は中身を比べず、filter も動かさない
  done
  commit 02:30:00
  git -C "$repo" config include.path included
  git -C "$repo" config extensions.worktreeConfig true
  i=0
  for where in "--local" "--worktree" "--file=$repo/.git/included"; do
    i=$((i + 1))
    git -C "$repo" config "$where" "filter.x=$i.required" true
    git -C "$repo" config "$where" "filter.x=$i.$key" "touch '$tmp/ran-by-hook'; cat"
  done
  ran 03:00:00 03:00:02 "./fix.sh"
  for i in 1 2 3; do changed "f.$i" 03:00.01; done
  rm -f "$tmp/ran-by-hook"
  run
  for i in 1 2 3; do has "filter の付いたファイルの変更も数える [$key $i]" "f.$i" "$(reason)"; done
  check "リポジトリの設定（取り込んだファイルと、作業ツリーごとの設定も）にある filter のコマンドは動かさない [$key]" "no" "$(ran_by_hook)"
done

# git-lfs のように、利用者の設定にある filter を外すと、書き戻しただけのファイルが変更に見える
new_repo own-filter; new_transcript own-filter; cwd=$repo
printf '*.ts filter=upper\n' >"$repo/.gitattributes"; commit 02:30:00
printf '[filter "upper"]\n\tclean = tr A-Z a-z\n' >"$tmp/gitconfig"
ran 03:00:00 03:00:02 "git checkout -- src/a.ts"
printf 'EXPORT CONST A = 1;\n' >"$repo/src/a.ts"; utc 03:00.01 "$repo/src/a.ts"
GIT_CONFIG_GLOBAL="$tmp/gitconfig" passes "利用者の設定にある filter は、そのまま使って比べる"

# git は大きなリポジトリで遅い。時間切れ（hooks.json の timeout）になると、止めるはずのものまで通る
mkdir -p "$tmp/bin"
printf '#!/bin/sh\ntouch "%s"\n' "$tmp/ran-by-hook" >"$tmp/bin/git"
chmod +x "$tmp/bin/git"
new_transcript edit-and-bash; cwd=$repo
ran 03:00:00 03:00:02 "npm test"
edit "$repo/src/a.ts"
PATH="$tmp/bin:$PATH" blocks "Edit で変えたファイルがあれば、それだけで止める"
check "そのときは git を動かさない" "no" "$(ran_by_hook)"

# 記録の場所に改行があっても、終わらなくならない
new_transcript newline-cwd; cwd="$repo"$'\n'"work"
ran 03:00:00 03:00:02 "ls"
edit /work/app/src/cart.ts
blocks "現在地に改行があっても、ほかの変更は数える"

# 長い会話。引数で渡すと上限（macOS は 1MB）を超える量の場所が、コマンドに出てくる
new_repo long; new_transcript long-session; cwd=$repo
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.01
at=2026-01-02T03:05:00.000Z
bash_call "cat $(seq -f "/work/app/a-rather-long-directory-name-to-fill-the-argument-limit/%06g.ts" 1 9000 | tr '\n' ' ')"
jq -c '.message.content[0].id = "copy"' <<<"$(tail -1 "$tr")" >"$tmp/copy.jsonl"
cat "$tmp/copy.jsonl" "$tmp/copy.jsonl" >>"$tr"
blocks "コマンドに場所が大量に出てくる長い会話でも、変わったファイルを数える"

new_repo base64; new_transcript bash-base64; cwd=$repo
ran 03:00:00 03:00:02 "base64 -d > logo.png <<< $(printf 'abcdefg/%.0s' $(seq 1 20000)) && sed -i '' 's/1/2/' src/a.ts"
changed src/a.ts 03:00.01
SECONDS=0
blocks "長い base64 を含むコマンドでも、変わったファイルを数える"
check "そのときも、時間切れ（10秒）にならない" "yes" "$([ "$SECONDS" -lt 10 ] && echo yes || echo "$SECONDS 秒")"

new_repo codegen; new_transcript bash-codegen; cwd=$repo
ran 03:00:00 03:00:02 "npm run codegen"
mkdir "$repo/gen"
(cd "$repo/gen" && seq -f "a-rather-long-generated-file-name-to-fill-the-argument-limit-%05g.ts" 1 9000 | TZ=UTC xargs touch -t 202601020300.01)
run
has "一度に大量のファイルを作っても、数えて止める" "ほか 8995 件" "$(reason)"

# 数百MBになる会話がある。全部読むと時間切れになり、黙って効かなくなる
filler() { yes '{"type":"attachment"}' | head -c "$1"; echo; } # filler <バイト数> — 判定に関わらない行
new_transcript huge
edit /work/app/src/old.ts
filler 45000000 >>"$tr"
blocks "本体の記録は、最後の 50MB を読む"
filler 10000000 >>"$tr"
passes "それより前は読まない（前のターンの変更は、そのターンの終わりに見ている）"
ln -s "$tr" "$tmp/linked.jsonl"; tr="$tmp/linked.jsonl"
passes "記録がリンクでも、実体の大きさで見て、それより前は読まない"
edit /work/app/src/new.ts
blocks "大きな記録でも、最後の方の変更は数える"
rm "$tmp/linked.jsonl" "$tmp/huge.jsonl"

new_transcript huge-after-ask
at=2026-01-02T03:00:00.000Z; tool Agent '{"prompt":"直して"}'
sub a1; at=2026-01-02T03:00:10.000Z; edit /work/app/src/cart.ts; main
at=2026-01-02T03:01:00.000Z; bash_call "$ask"
filler 54000000 >>"$tr"
at=2026-01-02T03:02:00.000Z; tool Read '{"file_path":"/work/app/src/cart.ts"}'
passes "本体の依頼が読む範囲から外れても、その前のサブエージェントの変更で、止め直さない"
sub a1; at=2026-01-02T03:03:00.000Z; edit /work/app/src/price.ts; main
blocks "読む範囲に入ってからのサブエージェントの変更は数える"
rm -r "$tr" "${tr%.jsonl}"

# サブエージェントの記録は、555本のうち100本が 5MB を超えていた（2026-12-22 に手元で数えた）
new_transcript huge-subs
at=2026-01-02T03:00:00.000Z; tool Agent '{"prompt":"直して"}'
sub old; at=2026-01-02T03:00:10.000Z; edit /work/app/src/cart.ts; filler 7000000 >>"$tr"; utc 03:00.10 "$tr"; main
blocks "サブエージェントの大きな記録の、頭の方の変更も数える"
sub new; filler 53000000 >"$tr"; main
passes "サブエージェントの記録は、新しいものから合わせて 50MB だけを読む"
utc 03:00.05 "${tr%.jsonl}/subagents/agent-new.jsonl"
blocks "50MB を超えていても、新しい方の記録の変更は数える"
rm -r "${tr%.jsonl}"
sub long; filler 52530000 >"$tr"; at=2026-01-02T03:00:20.000Z; edit /work/app/src/last.ts; main
blocks "50MB を少し超えたサブエージェントの記録でも、最後の変更を数える"
rm -r "${tr%.jsonl}"

new_repo by-sub; new_transcript bash-in-sub
at=2026-01-02T03:00:00.000Z; tool Agent '{"prompt":"直して"}'
sub b1; cwd=$repo; ran 03:00:10 03:00:12 "sed -i '' 's/1/2/' src/a.ts"; main
changed src/a.ts 03:00.11
blocks "サブエージェントが Bash で変えたファイルも数える"

new_transcript no-git; cwd=/usr/share
ran 03:00:00 03:00:02 "sed -i '' 's/1/2/' /usr/share/a.ts"
passes "git の外なら止めない"

finish
