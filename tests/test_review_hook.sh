#!/usr/bin/env bash
# plugin/hooks/require-codex-review.sh（Stop フック）のテスト。
# 偽のセッション記録（JSONL）を作って、フックに Stop の入力を渡す。モデルも Codex も呼ばない。
# 記録の中のファイルのパスは、記録に書くだけで、実際には作らない。
unset CDPATH
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$here/lib.sh"
hook="$here/../plugin/hooks/require-codex-review.sh"

tmp=$(new_tmp)
trap 'rm -rf "$tmp"' EXIT
# scratchpad は一時の置き場の外に置く（一時の置き場の除外と、scratchpad の除外を別々に試すため）
scratch="/work/scratchpad"

# --- 記録の行を作る部品。$tr に1行ずつ足す ---
tr=""
n=0
new_transcript() { tr="$tmp/$1.jsonl"; : >"$tr"; }
tool() { # tool <名前> <input の JSON> — 呼び出しの id を $id に残す
  n=$((n + 1))
  id="toolu_$n"
  jq -nc --arg n "$1" --argjson i "$2" --arg id "$id" \
    '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",id:$id,name:$n,input:$i}]}}' >>"$tr"
}
edit() { tool Edit "$(jq -nc --arg p "$1" '{file_path:$p,old_string:"a",new_string:"b"}')"; }
write() { tool Write "$(jq -nc --arg p "$1" '{file_path:$p,content:"x"}')"; }
bash_call() { tool Bash "$(jq -nc --arg c "$1" '{command:$c}')"; }
failed() { # failed <id> — その呼び出しが失敗した結果を足す
  jq -nc --arg id "$1" \
    '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:$id,is_error:true,content:"Error"}]}}' >>"$tr"
}
user_text() { jq -nc --arg t "$1" '{type:"user",message:{role:"user",content:$t}}' >>"$tr"; }
tool_result() {
  jq -nc --arg t "$1" \
    '{type:"user",message:{role:"user",content:[{type:"tool_result",tool_use_id:"x",content:$t}]}}' >>"$tr"
}
ask="/Users/me/.claude/skills/ask-codex/scripts/ask.sh -t review -C /work/app - < /tmp/brief.md"

# run [stop_hook_active] [scratchpad_dir] — フックを流し、出力を $out、終了コードを $code に入れる
run() {
  local active="${1:-false}" s="${2-$scratch}"
  out=$(jq -nc --arg t "$tr" --arg s "$s" --argjson a "$active" \
    '{hook_event_name:"Stop",session_id:"s",transcript_path:$t,cwd:"/work/app",scratchpad_dir:$s,stop_hook_active:$a}' |
    "$hook")
  code=$?
}
decision() { printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null; }
reason() { printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null; }
# blocks <説明> / passes <説明> — 今の記録で流して、止める／止めないを見る
blocks() { run; check "$1" "block" "$(decision)"; }
passes() { run; check "$1" "" "$(decision)"; }

# === 止める ===

new_transcript edit-no-review
edit /work/app/src/cart.ts
blocks "コードを変えて、Codex に一度も頼んでいなければ止める"
has "止めた理由に、変えたファイルが出る" "/work/app/src/cart.ts" "$(reason)"
has "止めた理由に、止めずに終えてよい場合が書いてある（2回目は止めないので、Claude が選べる）" "typo" "$(reason)"
check "止めるときも 0 で終わる（止めるかどうかは出力の JSON で伝える）" "0" "$code"

new_transcript review-then-edit
edit /work/app/src/cart.ts
bash_call "$ask"
edit /work/app/src/price.ts
blocks "Codex に頼んだ後にコードを変えていれば止める"
lacks "依頼より前に変えたファイルは、理由に出さない" "cart.ts" "$(reason)"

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
run false ""
check "scratchpad_dir が空でも、コードの変更は除外しない" "block" "$(decision)"

new_transcript scratch-sibling
write /work/scratchpad-other/plan.sh
blocks "scratchpad と名前が前方一致するだけの別の場所は、除外しない"

new_transcript code-like-names
edit /work/app/README.md.ts
edit /work/app/docs.md/build.py
edit /work/app/CMakeLists.txt
run
check "拡張子が途中にあるだけのコードと CMakeLists.txt は、文書に数えない" "block" "$(decision)"
has "README.md.ts が出る" "README.md.ts" "$(reason)"
has "CMakeLists.txt が出る" "CMakeLists.txt" "$(reason)"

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
check "止めないときは 0 で終わる" "0" "$code"
check "止めないときは何も出さない" "" "$out"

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

new_transcript scratch-only
write "$scratch/plan.sh"
write /private/tmp/claude-501/x/try.py
write /tmp/a.py
write /var/folders/x/a.py
write /private/var/folders/x/a.py
passes "scratchpad と一時の置き場（/tmp・/var/folders）のファイルだけなら止めない"

new_transcript scratch-slash
write "$scratch/plan.sh"
run false "$scratch/"
check "scratchpad_dir の末尾に / があっても、その下を除外する" "" "$(decision)"

new_transcript tmpdir
write /work/mytmp/a.py
out=$(jq -nc --arg t "$tr" '{transcript_path:$t,stop_hook_active:false}' | TMPDIR=/work/mytmp/ "$hook")
check "TMPDIR の下のファイルも除外する" "" "$(decision)"

new_transcript read-only
tool Read '{"file_path":"/work/app/src/cart.ts"}'
bash_call "ls"
passes "読んだだけ（Read・Bash）なら止めない"

new_transcript already-continued
edit /work/app/src/cart.ts
run true
check "stop_hook_active が true（このフックで一度止めた後）なら止めない" "" "$(decision)"
check "そのときも 0 で終わる" "0" "$code"

tr="$tmp/does-not-exist.jsonl"
run
check "記録が無ければ止めない" "" "$(decision)"
check "記録が無くても 0 で終わる" "0" "$code"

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

finish
