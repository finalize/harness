#!/usr/bin/env bash
# install.sh のテスト。偽の HOME の中に、リポジトリの写しを置いて流す。本物の ~/.claude・~/.codex には触らない。
# shellcheck disable=SC2088  # テストの説明文に ~ を文字として書いている
unset CDPATH
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/lib.sh
. "$here/lib.sh"
src="$here/.."

tmp=$(new_tmp)
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

# fresh <名前> [リポジトリを置く HOME からの場所] — 偽の HOME（~/.claude と ~/.codex あり）と、リポジトリの写しを作る
fresh() {
  H="$tmp/$1"
  R="$H/${2:-src/harness}"
  mkdir -p "$H/.claude" "$H/.codex" "$R"
  cp -R "$src/install.sh" "$src/instructions" "$src/plugin" "$R/"
}
# install [リポジトリ] — 偽の HOME で流す。標準出力を $out、標準エラーを $err、終了コードを $code に入れる
install() {
  out=$(env -u CLAUDE_CONFIG_DIR -u CODEX_HOME HOME="$H" "${1:-$R}/install.sh" 2>"$tmp/err")
  code=$?
  err=$(cat "$tmp/err")
}
md() { cat "$H/.claude/CLAUDE.md"; }
import_lines() { grep -c '^@.*/instructions/claude\.md$' "$H/.claude/CLAUDE.md"; }
plugin_dirs() { jq -r '.env.CLAUDE_CODE_PLUGIN_DIRS' "$H/.claude/settings.json"; }
settings_json() { # settings_json <JSON> — 今の HOME の settings.json に書く
  printf '%s\n' "$1" >"$H/.claude/settings.json"
}
line='@~/src/harness/instructions/claude.md'

# === CLAUDE.md ===

fresh new
install
check "何も無い HOME でも 0 で終わる" "0" "$code"
check "CLAUDE.md を作り、HOME の下のリポジトリは ~ の形で読み込む（文書にある形）" "$line" "$(md)"

fresh no-claude-dir
rm -rf "$H/.claude"
install
check "~/.claude が無ければ作る" "0" "$code"
check "そこに CLAUDE.md を作る" "$line" "$(md)"
check "そこに settings.json を作る" "$R/plugin" "$(plugin_dirs)"

fresh keep
printf '# この機械だけの決まり\n\n  字下げした行\n行末に空白2つ  \na\\b\n- 手元の話\n' >"$H/.claude/CLAUDE.md"
expected=$(printf '%s\n\n# この機械だけの決まり\n\n  字下げした行\n行末に空白2つ  \na\\b\n- 手元の話' "$line")
install
check "読み込む行を先頭に足し、もとの中身（見出し・空行・字下げ・行末の空白・\\）はそのまま残す" "$expected" "$(md)"

fresh twice
printf -- '- 手元の話\n' >"$H/.claude/CLAUDE.md"
settings_json '{"model":"opus"}'
install
before=$(cat "$H/.claude/CLAUDE.md" "$H/.claude/settings.json")
install
check "2回目も 0 で終わる" "0" "$code"
check "2回流しても、CLAUDE.md と settings.json は1回目と同じ" "$before" "$(cat "$H/.claude/CLAUDE.md" "$H/.claude/settings.json")"
rm "$H/.codex/AGENTS.md"
install
check "設定が済んでいても、最後の Codex の分まで進む" "$R/instructions/common.md" "$(readlink "$H/.codex/AGENTS.md")"

fresh no-newline
printf '%s\n- 最後の行（改行なし）' "$line" >"$H/.claude/CLAUDE.md"
before=$(od -c "$H/.claude/CLAUDE.md")
install
check "読み込む行がすでにあれば、改行の無い最後の行も含めて、ファイルを変えない" "$before" "$(od -c "$H/.claude/CLAUDE.md")"

fresh no-newline-add
printf -- '- 最後の行（改行なし）' >"$H/.claude/CLAUDE.md"
install
has "足すときも、改行の無い最後の行を残す" "- 最後の行（改行なし）" "$(md)"

fresh moved
mkdir -p "$H/other/instructions"
: >"$H/other/instructions/claude.md"
printf '@~/old/harness/instructions/claude.md\n@~/other/instructions/claude.md\n@./rel/instructions/claude.md\n@~/.config/other.md\n- 手元の話\n' >"$H/.claude/CLAUDE.md"
install
lacks "移す前の、行き先の無い行は消す" "@~/old/harness" "$(md)"
has "新しい行がある" "$line" "$(md)"
has "行き先がある、別のリポジトリの読み込みの行は残す" "@~/other/instructions/claude.md" "$(md)"
has "相対パスの行は、何を基準にしたか分からないので残す" "@./rel/instructions/claude.md" "$(md)"
has "ほかの読み込みの行は残す" "@~/.config/other.md" "$(md)"

fresh duplicate
printf '%s\n- 間\n%s\n' "$line" "$line" >"$H/.claude/CLAUDE.md"
install
check "同じ行が2つあれば1つにする" "1" "$(import_lines)"
check "最初の行を残す" "$line" "$(head -1 "$H/.claude/CLAUDE.md")"

fresh alias
printf '@%s/instructions/claude.md\n- 手元の話\n' "$R" >"$H/.claude/CLAUDE.md"
install
check "同じファイルを絶対パスで読んでいる行は、~ の形の1行にまとめる" "1" "$(import_lines)"
has "残るのは ~ の形" "$line" "$(md)"

fresh mention
printf -- '- 例: %s を使う\n' "$line" >"$H/.claude/CLAUDE.md"
install
check "文の中に同じ文字があるだけなら、読み込む行に数えず足す" "$line" "$(head -1 "$H/.claude/CLAUDE.md")"
has "文はそのまま残す" "- 例: $line を使う" "$(md)"

fresh md-link
mkdir -p "$H/dotfiles"
printf -- '- 手元の話\n' >"$H/dotfiles/CLAUDE.md"
ln -s "$H/dotfiles/CLAUDE.md" "$H/.claude/CLAUDE.md"
install
check "CLAUDE.md が symlink なら、symlink のまま" "$H/dotfiles/CLAUDE.md" "$(readlink "$H/.claude/CLAUDE.md")"
check "symlink の先に足す" "$line" "$(head -1 "$H/dotfiles/CLAUDE.md")"

fresh readonly
printf -- '- 手元の話\n' >"$H/.claude/CLAUDE.md"
chmod 444 "$H/.claude/CLAUDE.md"
install
check "CLAUDE.md に書けなければ、0 以外で止まる" "1" "$code"
has "書けなかったことを知らせる" "書けない" "$err"
lacks "書けなかったのに ok とは言わない" "ok " "$out"

fresh outside
mkdir -p "$tmp/elsewhere"
cp -R "$R" "$tmp/elsewhere/harness"
install "$tmp/elsewhere/harness"
check "HOME の外のリポジトリは絶対パスで読み込む" "@$tmp/elsewhere/harness/instructions/claude.md" "$(md)"
check "plugin/ も、流したクローンを指す" "$tmp/elsewhere/harness/plugin" "$(plugin_dirs)"
check "AGENTS.md も、流したクローンを指す" "$tmp/elsewhere/harness/instructions/common.md" "$(readlink "$H/.codex/AGENTS.md")"

fresh renamed projects/renamed
install
check "クローンの名前と場所が違っても、その場所を読み込む" "@~/projects/renamed/instructions/claude.md" "$(md)"

fresh home-slash
out=$(env -u CLAUDE_CONFIG_DIR -u CODEX_HOME HOME="$H/" "$R/install.sh" 2>&1)
check "HOME の末尾に / があっても ~ の形で書く" "$line" "$(md)"

fresh cdpath
out=$(cd "$H/src" && env -u CLAUDE_CONFIG_DIR -u CODEX_HOME CDPATH="$H/src" HOME="$H" bash harness/install.sh 2>&1)
check "CDPATH が設定されていても、リポジトリの場所を取り違えない" "$line" "$(md)"

fresh config-dir
mkdir -p "$H/other-claude"
out=$(env -u CODEX_HOME HOME="$H" CLAUDE_CONFIG_DIR="$H/other-claude" "$R/install.sh" 2>&1)
check "CLAUDE_CONFIG_DIR があれば、そこの CLAUDE.md に足す" "$line" "$(cat "$H/other-claude/CLAUDE.md")"
check "settings.json も、そこに書く" "$R/plugin" "$(jq -r '.env.CLAUDE_CODE_PLUGIN_DIRS' "$H/other-claude/settings.json")"
check "既定の場所には書かない" "no" "$([ -e "$H/.claude/CLAUDE.md" ] || [ -e "$H/.claude/settings.json" ] && echo yes || echo no)"

# === settings.json（プラグインを読ませる）===

fresh settings-new
install
check "settings.json が無ければ作り、plugin/ を読ませる" "$R/plugin" "$(plugin_dirs)"

fresh settings-keep
mkdir -p "$H/mods/a" "$H/mods/b"
settings_json "$(jq -n --arg v "$H/mods/a:$H/mods/b" '{model:"opus",permissions:{allow:["Bash(ls)"]},hooks:{Stop:[{hooks:[{type:"command",command:"x"}]}]},n:9007199254740993,env:{FOO:"1",CLAUDE_CODE_PLUGIN_DIRS:$v}}')"
before=$(jq -S 'del(.env.CLAUDE_CODE_PLUGIN_DIRS)' "$H/.claude/settings.json")
install
check "すでに読ませているプラグインを順に残し、後ろに : で足す" "$H/mods/a:$H/mods/b:$R/plugin" "$(plugin_dirs)"
check "CLAUDE_CODE_PLUGIN_DIRS のほかは、そのまま残す" "$before" "$(jq -S 'del(.env.CLAUDE_CODE_PLUGIN_DIRS)' "$H/.claude/settings.json")"

fresh settings-middle
mkdir -p "$H/a" "$H/b"
settings_json "$(jq -n --arg v "$H/a:$R/plugin:$H/b" '{env:{CLAUDE_CODE_PLUGIN_DIRS:$v}}')"
install
check "すでに入っていれば、順番も数も変えない" "$H/a:$R/plugin:$H/b" "$(plugin_dirs)"

fresh settings-moved
mkdir -p "$H/other/plugin"
settings_json "$(jq -n --arg v "$H/old/harness/plugin:$H/other/plugin:$H/gone/activity-band:rel/plugin" '{env:{CLAUDE_CODE_PLUGIN_DIRS:$v}}')"
install
check "移す前の、行き先の無い plugin だけを外す（行き先のある plugin、名前の違うもの、相対パスは残す）" \
  "$H/other/plugin:$H/gone/activity-band:rel/plugin:$R/plugin" "$(plugin_dirs)"

fresh settings-alias
settings_json "$(jq -n '{env:{CLAUDE_CODE_PLUGIN_DIRS:"~/src/harness/plugin/"}}')"
install
check "同じ plugin/ が ~ の形や末尾の / 付きで入っていれば、足さない" "~/src/harness/plugin/" "$(plugin_dirs)"

fresh settings-twice-ours
settings_json "$(jq -n --arg v "$R/plugin:~/src/harness/plugin" '{env:{CLAUDE_CODE_PLUGIN_DIRS:$v}}')"
install
check "同じ plugin/ が2回入っていれば、最初の1つにする" "$R/plugin" "$(plugin_dirs)"

fresh settings-empty-elements
mkdir -p "$H/a"
settings_json "$(jq -n --arg v ":$H/a::" '{env:{CLAUDE_CODE_PLUGIN_DIRS:$v}}')"
install
check "空の要素は落とす（相対パスは読まれないので意味が無い）" "$H/a:$R/plugin" "$(plugin_dirs)"

for c in 'broken:{"model": "opus",' 'two-values:{"a":1}
{"b":2}' 'array:[]' 'env-string:{"env":"x"}' 'value-array:{"env":{"CLAUDE_CODE_PLUGIN_DIRS":[]}}'; do
  name=${c%%:*}
  body=${c#*:}
  fresh "settings-$name"
  printf '%s\n' "$body" >"$H/.claude/settings.json"
  install
  check "settings.json が読めない・形が違う（${name}）なら、書き換えない" "$body" "$(cat "$H/.claude/settings.json")"
  has "読めなかったことを、標準エラーで知らせる（${name}）" "skip    settings.json" "$err"
  check "settings.json を飛ばしても、Codex の分は進める（${name}）" "$R/instructions/common.md" "$(readlink "$H/.codex/AGENTS.md")"
done

fresh settings-link
mkdir -p "$H/dotfiles"
printf '{}\n' >"$H/dotfiles/settings.json"
ln -s "$H/dotfiles/settings.json" "$H/.claude/settings.json"
install
check "settings.json が symlink なら、symlink のまま先の中身を書き換える" "$H/dotfiles/settings.json" "$(readlink "$H/.claude/settings.json")"
check "symlink の先に書いている" "$R/plugin" "$(jq -r '.env.CLAUDE_CODE_PLUGIN_DIRS' "$H/dotfiles/settings.json")"

fresh colon a:b/harness
install
has "リポジトリのパスに : があれば、CLAUDE_CODE_PLUGIN_DIRS に書かずに知らせる" "skip    CLAUDE_CODE_PLUGIN_DIRS" "$err"
check "settings.json を作らない" "no" "$([ -e "$H/.claude/settings.json" ] && echo yes || echo no)"
install
check "2回流しても、settings.json は増えない" "no" "$([ -e "$H/.claude/settings.json" ] && echo yes || echo no)"

# === Codex ===

fresh codex
install
check "~/.codex があれば、AGENTS.md を共通の指示に張る" "$R/instructions/common.md" "$(readlink "$H/.codex/AGENTS.md")"

fresh codex-real
printf '手で書いた指示\n' >"$H/.codex/AGENTS.md"
install
check "AGENTS.md が実ファイルなら触らない" "手で書いた指示" "$(cat "$H/.codex/AGENTS.md")"
has "触らなかったことを、標準エラーで知らせる" "skip    AGENTS.md" "$err"

fresh codex-empty
: >"$H/.codex/AGENTS.md"
install
check "空の実ファイルでも触らない" "file" "$([ -L "$H/.codex/AGENTS.md" ] && echo link || echo file)"

fresh codex-old-link
ln -s "$H/old/harness/instructions/common.md" "$H/.codex/AGENTS.md"
install
check "行き先の無い古い symlink は張り直す" "$R/instructions/common.md" "$(readlink "$H/.codex/AGENTS.md")"

fresh codex-live-link
mkdir -p "$H/old/instructions"
printf '古い指示\n' >"$H/old/instructions/common.md"
ln -s "$H/old/instructions/common.md" "$H/.codex/AGENTS.md"
install
check "行き先のある別の symlink も張り直す" "$R/instructions/common.md" "$(readlink "$H/.codex/AGENTS.md")"
check "古い行き先の中身は変えない" "古い指示" "$(cat "$H/old/instructions/common.md")"

fresh codex-home
rm -rf "$H/.codex"
mkdir -p "$H/other-codex"
out=$(env -u CLAUDE_CONFIG_DIR HOME="$H" CODEX_HOME="$H/other-codex" "$R/install.sh" 2>&1)
check "CODEX_HOME があれば、そこに張る" "$R/instructions/common.md" "$(readlink "$H/other-codex/AGENTS.md")"
check "既定の場所には作らない" "no" "$([ -e "$H/.codex" ] && echo yes || echo no)"

fresh no-codex
rm -rf "$H/.codex"
install
check "~/.codex が無ければ作らない（Codex を入れていない）" "no" "$([ -e "$H/.codex" ] && echo yes || echo no)"

finish
