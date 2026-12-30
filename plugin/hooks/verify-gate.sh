#!/bin/bash
# Stop hook: ソースを変更したのに検証を一度も走らせていない場合、停止をブロックして検証を促す。
# 無限ループを避けるため、同一セッションでは一度しか発火しない。
set -uo pipefail

input=$(cat)
session_id=$(jq -r '.session_id // ""' <<<"$input" | tr -cd 'A-Za-z0-9_-')
transcript=$(jq -r '.transcript_path // ""' <<<"$input")
cwd=$(jq -r '.cwd // ""' <<<"$input")

state_dir="$HOME/.claude/hooks/state"
mkdir -p "$state_dir"
find "$state_dir" -type f -name 'verify-*' -mtime +7 -delete 2>/dev/null

# 1. 同一セッションで発火済みなら何もしない
flag="$state_dir/verify-${session_id:-unknown}"
[ -f "$flag" ] && exit 0

# 2. git リポジトリの中でなければ対象外
[ -n "$cwd" ] && cd "$cwd" 2>/dev/null || exit 0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0

# 3. 未コミットのソース変更がなければ対象外（ドキュメントのみの変更は素通し）
# -uall: 未追跡ディレクトリを "?? src/" と集約させず、中のファイルまで列挙する
changed=$(git -c core.fsmonitor=false -c core.quotePath=false status --porcelain -uall 2>/dev/null \
  | cut -c4- \
  | grep -iE '\.(ts|tsx|js|jsx|mjs|cjs|go|py|rb|php|java|kt|swift|rs|c|cc|cpp|h|hpp|scala|sql|sh|dart)$' \
  | head -1)
[ -z "$changed" ] && exit 0

# 4. この会話で検証コマンドを走らせていれば素通し
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
  if grep -qE '"command"[[:space:]]*:[[:space:]]*"[^"]*(test|lint|tsc|vitest|jest|playwright|typecheck|build|make check)' "$transcript"; then
    exit 0
  fi
fi

# 5. 未検証。1回だけブロックする
touch "$flag"
jq -n '{
  decision: "block",
  reason: "ソースファイルを変更しましたが、この会話でテスト・型チェック・lint のいずれも実行されていません。該当する検証コマンドを実行して結果を確認してください。実行できない場合（テストが未整備、環境が無い等）は、その理由を明示したうえで報告を続けてください。"
}'
