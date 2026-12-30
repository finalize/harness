#!/usr/bin/env bash
# plugin/hooks/ の guard-env-read.sh・guard-force-push.sh・verify-gate.sh と、hooks.json の配線のテスト。
# フックに入力の JSON を渡して、返事だけを見る。コマンドは実行しない。verify-gate は偽の HOME と使い捨ての git で流す。
# shellcheck disable=SC2016 # 判定させるコマンドの文字列。シェルに展開させない
unset CDPATH
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$here/lib.sh"
hooks="${GUARD_HOOKS:-$here/../plugin/hooks}"

tmp=$(new_tmp)
trap 'rm -rf "$tmp"' EXIT

decision() { jq -r '.hookSpecificOutput.permissionDecision // .decision // "通す"' 2>/dev/null | grep . || echo 通す; }
bash_input() { jq -nc --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; }

# === guard-env-read.sh ===
env_bash() { bash_input "$1" | "$hooks/guard-env-read.sh" | decision; }
env_read() { jq -nc --arg p "$1" '{tool_name:"Read",tool_input:{file_path:$p}}' | "$hooks/guard-env-read.sh" | decision; }
env_grep() { jq -nc --arg p "$1" --arg g "$2" '{tool_name:"Grep",tool_input:{path:$p,glob:$g}}' | "$hooks/guard-env-read.sh" | decision; }

while IFS='|' read -r want path; do
  check "env: Read で ${path} を開くのは、${want}" "$want" "$(env_read "$path")"
done <<'TABLE'
deny|/work/app/.env
deny|/work/app/.env.local
deny|/work/app/.env.production
通す|/work/app/.env.example
通す|/work/app/.env.local.sample
通す|/work/app/.env.template
通す|/work/app/.envrc
通す|/work/app/src/env.ts
TABLE

check "env: Grep で .env を探すのは止める" deny "$(env_grep /work/app/.env "")"
check "env: Grep の glob が .env* なら止める" deny "$(env_grep /work/app '**/.env*')"
check "env: Grep の glob に見本が混ざっていても、実物があれば止める" deny "$(env_grep /work/app '**/{.env,.env.example}')"
check "env: Grep の glob が .envrc なら通す" 通す "$(env_grep /work/app '**/.envrc')"
check "env: Grep の glob が見本だけなら通す" 通す "$(env_grep /work/app '**/.env.example')"

while IFS='~' read -r want cmd; do
  check "env: ${cmd} は、${want}" "$want" "$(env_bash "$cmd")"
done <<'TABLE'
deny~cat .env
deny~cd app && head -3 .env.local
deny~grep API_KEY .env
deny~awk -F= '{print $2}' .env
deny~base64 < .env; cat .env
deny~git diff .env
deny~source .env && echo $API_KEY
deny~set -a; . ./.env; printenv
deny~while read -r l; do echo "$l"; done < .env
deny~cat .env.*
deny~cat .env*
deny~grep -E 'API_KEY|TOKEN' .env
deny~sed -n '1p;3p' .env
deny~awk '{print $1}' .env
deny~cut -f1 .env
deny~rg -L API_KEY .env
deny~git grep API_KEY -- .env
deny~tr -d x < .env
deny~node --env-file=.env -p 'process.env.API_KEY'
通す~cat .env.example
通す~grep -q API_KEY .env
通す~cut -d= -f1 .env
通す~cut -d '=' -f1 .env
通す~awk -F '=' '{print $1}' .env
通す~grep -L API_KEY .env
通す~ls .env*
通す~awk -F= '{print $1}' .env
通す~echo A=1 >> .env
通す~source .env && pnpm test
通す~ls -la .env
通す~node -e 'console.log(process.env.HOME)'
TABLE

passed=0
for _ in $(seq 1 20); do
  [ "$(env_bash 'cat .env; cat .env.local; cat .env.production')" = deny ] || passed=$((passed + 1))
done
check "env: .env が何度も出てくるコマンドを、20回のうち1度も通さない（前は9割ほど通していた）" 0 "$passed"

check "env: 入力が JSON として読めず、.env の名前があれば止める" deny "$(printf 'cat .env' | "$hooks/guard-env-read.sh" | decision)"

# === guard-force-push.sh ===
push() { bash_input "$1" | "$hooks/guard-force-push.sh" | decision; }
while IFS='~' read -r want cmd; do
  check "push: ${cmd} は、${want}" "$want" "$(push "$cmd")"
done <<'TABLE'
ask~git push --force
ask~git push -f origin main
ask~cd app && git push origin main --force
ask~git push -uf origin main
ask~/usr/bin/git push --force
ask~(git push -f)
通す~git push origin main
通す~git push --force-with-lease
通す~git push --force-with-lease=main --force-if-includes
通す~rm -f tmp && git push
通す~tail -f app.log
通す~git clean -f
通す~git push --follow-tags
通す~git push -u origin fix-form
TABLE
check "push: 改行で続けたコマンドも見る" ask "$(push 'git status
git push -f')"
check "push: 行を継いだ先の --force も見る" ask "$(push 'git push origin main \
  --force')"
check "push: 安全な指定に、素の --force が混ざっていれば聞く" ask "$(push 'git push --force-with-lease --force')"

# === verify-gate.sh ===
H="$tmp/home" app="$tmp/app"
mkdir -p "$H" "$app"
git -C "$app" init -q
gate() { # gate <セッション> <会話で流したコマンド> [現在地]
  jq -nc --arg c "$2" '{type:"assistant",message:{content:[{type:"tool_use",name:"Bash",input:{command:$c}}]}}' >"$tmp/$1.jsonl"
  jq -nc --arg s "$1" --arg t "$tmp/$1.jsonl" --arg d "${3:-$app}" '{session_id:$s,transcript_path:$t,cwd:$d}' |
    HOME="$H" "$hooks/verify-gate.sh" | decision
}
echo '# メモ' >"$app/README.md"
check "verify: 文書だけの変更なら通す" 通す "$(gate docs 'ls')"
mkdir "$app/src"
echo 'let a = 1' >"$app/src/a.ts"
check "verify: コードを変えて何も確かめていなければ、止める（新しいフォルダの中も見る）" block "$(gate none 'ls')"
check "verify: 同じセッションでは、二度は止めない" 通す "$(gate none 'ls')"
check "verify: 別のセッションなら、また止める" block "$(gate other 'ls')"
check "verify: テストを流していれば通す" 通す "$(gate tested 'pnpm test')"
jp="$tmp/jp"
git init -q "$jp"
echo 'let a = 1' >"$jp/注文.ts"
check "verify: 日本語の名前のコードでも止める" block "$(gate jp 'ls' "$jp")"
sh="$tmp/sh"
git init -q "$sh"
echo 'ls' >"$sh/run.sh"
check "verify: シェルスクリプトの変更でも止める" block "$(gate sh 'ls' "$sh")"
state="$H/.claude/hooks/state"
touch -t 202001010000 "$state/other-hook" "$state/verify-old"
gate sweep 'ls' >/dev/null
check "verify: 古い自分の印だけを消し、ほかのフックの記録は消さない" "other-hook" "$(cd "$state" && for f in other-hook verify-old; do [ ! -e "$f" ] || echo "$f"; done)"
mkdir "$tmp/plain"
check "verify: git の外なら通す" 通す "$(gate outside 'ls' "$tmp/plain")"

# === hooks.json の配線。書き忘れると、フックは黙って効かない ===
wired() { # wired <出来事> <ツール> — そのツールで動くフックの名前
  jq -r --arg e "$1" --arg t "$2" '.hooks[$e][] | select((.matcher // "") as $m | $m == "" or ($t | test("^(" + $m + ")$"))) | .hooks[].command' "$hooks/hooks.json" |
    sed 's|.*/hooks/||; s|"$||' | sort | tr '\n' ' '
}
check "配線: Bash の前に、強制 push と .env の両方を見る" "guard-env-read.sh guard-force-push.sh " "$(wired PreToolUse Bash)"
check "配線: Read の前に .env を見る" "guard-env-read.sh " "$(wired PreToolUse Read)"
check "配線: Grep の前に .env を見る" "guard-env-read.sh " "$(wired PreToolUse Grep)"
check "配線: 終わる前に、検証とレビューの両方を見る" "require-codex-review.sh verify-gate.sh " "$(wired Stop "")"
missing=$(jq -r '.hooks[][].hooks[].command' "$hooks/hooks.json" | sed 's|.*/hooks/||; s|"$||' | while read -r f; do [ -x "$hooks/$f" ] || echo "$f"; done)
check "配線: 指しているスクリプトが全部あり、実行できる" "" "$missing"

finish
