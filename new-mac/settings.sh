#!/usr/bin/env bash
# 新しい Mac の ~/.claude/settings.json に、いつもの設定（隣の settings.json）を足す。すでにある項目は変えない。
set -euo pipefail
unset CDPATH

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
claude_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
settings="$claude_dir/settings.json"

mkdir -p "$claude_dir"
[ -e "$settings" ] || echo '{}' >"$settings"
merged=$(jq -s 'if length == 2 then .[0] * .[1] else error("not an object") end' "$here/settings.json" "$settings" 2>/dev/null) || {
  echo "$settings を、1つの JSON オブジェクトとして読めない。何も変えていない。直してから流し直す" >&2
  exit 1
}
printf '%s\n' "$merged" >"$settings.new" # 書き切れないなら、元を触る前に止まる
cat "$settings.new" >"$settings"
rm "$settings.new"
echo "足した: $settings"
