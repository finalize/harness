#!/bin/bash
# git push --force / -f を確認ダイアログに落とす。
# --force-with-lease / --force-if-includes は安全側なので素通しする。
#
# 注意: PreToolUse フックは matcher でツール名（Bash）しか絞れない。
# hooks.json 側にコマンド条件を書く手段は無いので、「git push かどうか」の
# 判定は必ずこのスクリプトの中で行うこと。ここを省くと tail -f / rm -f /
# docker compose -f など -f を含む全コマンドが確認ダイアログになる。
set -uo pipefail

input=$(cat)
cmd=$(jq -r '.tool_input.command // ""' <<<"$input" 2>/dev/null)
# jq が入力を解釈できなかった場合は素通しさせず、生の入力を検査対象にする
[ -z "$cmd" ] && cmd="$input"

# && || ; | 改行 で区切り、git と push が同じセグメントにあるものだけを検査する。
# （rm -f tmp && git push のような連結で誤検知しないため）
while IFS= read -r seg; do
  grep -qE '(^|[[:space:](/])git([[:space:]]|$)' <<<"$seg" || continue
  grep -qE '(^|[[:space:]])push([[:space:]]|$)' <<<"$seg" || continue

  # 安全な variant を先に取り除いてから素の --force / -f を探す
  stripped=$(sed -E 's/--force-with-lease(=[^[:space:]]*)?//g; s/--force-if-includes//g' <<<"$seg")
  grep -qE '(^|[[:space:]])(--force|-[A-Za-z]*f[A-Za-z]*)([[:space:])=]|$)' <<<"$stripped" || continue

  jq -n '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "ask",
      permissionDecisionReason: "強制 push です。リモートの他人のコミットを消す可能性があります。意図的なら承認してください（--force-with-lease で代替できないか検討を）。"
    }
  }'
  break
done < <(perl -0pe 's/\\\n/ /g' <<<"$cmd" | tr ';|&' '\n')

exit 0
