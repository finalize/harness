#!/usr/bin/env bash
# new-mac/ のテスト。偽の HOME で流す。本物の ~/.claude には触らない。brew は呼ばない。
unset CDPATH
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$here/lib.sh"
root=$(cd "$here/.." && pwd -P)
base="$root/new-mac/settings.json"

tmp=$(new_tmp)
trap 'rm -rf "$tmp"' EXIT

fresh() { H="$tmp/$1"; S="$H/.claude/settings.json"; mkdir -p "$H"; }
run() {
  err=$(env -u CLAUDE_CONFIG_DIR HOME="$H" "$root/new-mac/settings.sh" 2>&1 >/dev/null)
  code=$?
}
existing() { mkdir -p "$H/.claude"; printf '%s' "$1" >"$S"; }

fresh empty
run
check "何も無い HOME でも 0 で終わる" 0 "$code"
check "何も無ければ、いつもの設定がそのまま入る" "$(jq -S . "$base")" "$(jq -S . "$S")"
before=$(cat "$S")
run
check "2回流しても同じ" "$before" "$(cat "$S")"

fresh keep
existing '{"model":"sonnet","env":{"A":"1"},"voice":{"mode":"toggle"},"permissions":{"allow":["Bash(ls)"]},"hooks":{"Stop":[]}}'
run
check "すでに選んだモデルは変えない" sonnet "$(jq -r .model "$S")"
check "この機械だけの env とフックは残す" '{"env":{"A":"1"},"hooks":{"Stop":[]}}' "$(jq -c '{env,hooks}' "$S")"
check "まとまりの中でも、ある項目は変えず、無い項目だけ足す" '{"enabled":true,"mode":"toggle"}' "$(jq -cS .voice "$S")"
check "許可の一覧は混ぜない（減らした許可が、戻ってこない）" '["Bash(ls)"]' "$(jq -c .permissions.allow "$S")"
check "拒否の一覧が無ければ足す" "$(jq -c .permissions.deny "$base")" "$(jq -c .permissions.deny "$S")"

for bad in '{"model":' '[]' '' '{"a":1}{"b":2}'; do
  fresh "bad-${#bad}"
  existing "$bad"
  run
  check "読めない settings.json（[$bad]）なら 1 で終わる" 1 "$code"
  has "読めない settings.json（[$bad]）なら、理由を言う" "読めない" "$err"
  check "読めない settings.json（[$bad]）を、書き換えない" "$bad" "$(cat "$S")"
done

check "途中のファイルを残さない" "" "$(find "$tmp" -name "settings.json.new")"

fresh link
mkdir -p "$H/.claude" "$H/dotfiles"
echo '{}' >"$H/dotfiles/settings.json"
ln -s "$H/dotfiles/settings.json" "$S"
run
check "symlink なら、symlink のまま先に書く" "$H/dotfiles/settings.json $(jq -r .language "$base")" "$(readlink "$S") $(jq -r .language "$H/dotfiles/settings.json")"

fresh config-dir
CLAUDE_CONFIG_DIR="$H/other" HOME="$H" "$root/new-mac/settings.sh" >/dev/null
check "CLAUDE_CONFIG_DIR があれば、そこに書く" yes "$([ -s "$H/other/settings.json" ] && [ ! -e "$S" ] && echo yes)"

# 公開リポジトリなので、機械や案件ごとの値を持ち込まない
check "いつもの設定に、機械や案件ごとの項目を入れない（env、フック、環境の説明、確認を飛ばす設定）" "" \
  "$(jq -r '[(keys[] | select(IN("env", "hooks", "statusLine") or startswith("skip"))), (.autoMode | keys[] | select(. != "soft_deny"))] | join(" ")' "$base")"
check "いつもの設定に、ホームの中の場所を書かない" "" "$(grep -n '/Users/' "$base" "$root/new-mac/Brewfile")"

finish
