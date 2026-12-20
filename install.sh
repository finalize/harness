#!/usr/bin/env bash
# このクローンを、Claude Code と Codex に配線する。何度流しても同じ結果になる。
#   CLAUDE.md      instructions/claude.md を読み込む行を、ちょうど1行にする。ほかの行には触らない
#   settings.json  env.CLAUDE_CODE_PLUGIN_DIRS に plugin/ を足す。ほかの設定には触らない
#   AGENTS.md      Codex が入っているとき（~/.codex があるとき）、instructions/common.md に張る。実ファイルには触らない
# リポジトリを別の場所へ移したときも、移した先で流す。移す前の場所を指して切れた行と symlink を外す。
# 外すのは、絶対パスか ~/ で書かれ、行き先が無いものだけ。相対パスの行は、何を基準にしたか分からないので触らない。
set -euo pipefail
unset CDPATH # cd が移った先を標準出力に出し、下の repo に混ざる

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
home="$(cd "$HOME" 2>/dev/null && pwd -P || printf '%s' "$HOME")"
claude_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
codex_home="${CODEX_HOME:-$HOME/.codex}"

work=$(mktemp -d "${TMPDIR:-/tmp}/harness-install.XXXXXX")
trap 'rm -rf "$work"' EXIT

# 絶対パスか ~/ で始まるパスなら、HOME から始まる絶対パスにして返す。相対パスなら失敗を返す
absolute() {
  # shellcheck disable=SC2088  # 文字としての ~ を見分けたい（CLAUDE.md や設定には ~ のまま書かれている）
  case "$1" in
    "~/"*) printf '%s\n' "$HOME/${1#\~/}" ;;
    /*) printf '%s\n' "$1" ;;
    *) return 1 ;;
  esac
}

# 同じファイルを指すか（symlink と末尾の / を解いて比べる）。行き先が無ければ違うとする
same_file() {
  [ -e "$1" ] && [ -e "$2" ] || return 1
  [ "$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")" = "$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")" ]
}

# 書く。cat で上書きするので、symlink は symlink のまま先の中身が変わる。書けなければ止める
put() { # put <書き出したファイル> <行き先>
  if ! cat "$1" >"$2"; then
    echo "  error   $2 に書けない。中身が途中で切れていないか確かめる" >&2
    exit 1
  fi
}

mkdir -p "$claude_dir"

# --- CLAUDE.md ---------------------------------------------------------------
# HOME の下なら ~/ の形で書く（文書が示している形。絶対パスの形は文書に例が無い）
target="$repo/instructions/claude.md"
case "$repo" in
  "$home"/*) line="@~${repo#"$home"}/instructions/claude.md" ;;
  *) line="@$target" ;;
esac
md="$claude_dir/CLAUDE.md"
echo "→ $md"

changed=""
seen=""
: >"$work/md"
if [ -e "$md" ]; then
  while IFS= read -r l || [ -n "$l" ]; do
    case "$l" in
      @*/instructions/claude.md)
        if [ "$l" = "$line" ]; then
          if [ -n "$seen" ]; then
            echo "  remove  $l — 同じ行が2つある"
            changed=1
            continue
          fi
          seen=1
        elif p=$(absolute "${l#@}"); then
          if same_file "$p" "$target"; then
            echo "  remove  $l — 同じファイルを別の書き方で読んでいる"
            changed=1
            continue
          elif [ ! -e "$p" ]; then
            echo "  remove  $l — 行き先が無い（リポジトリを移す前の行）"
            changed=1
            continue
          fi
        fi
        ;;
    esac
    printf '%s\n' "$l" >>"$work/md"
  done <"$md"
else
  changed=1
fi

if [ -z "$seen" ]; then
  if [ -s "$work/md" ]; then
    { printf '%s\n\n' "$line"; cat "$work/md"; } >"$work/md.new"
  else
    printf '%s\n' "$line" >"$work/md.new"
  fi
  mv "$work/md.new" "$work/md"
  changed=1
fi
# 変えるところが無ければ書かない（最後の行に改行が無いファイルに、改行を足さないため）
if [ -n "$changed" ]; then
  put "$work/md" "$md"
  echo "  write   $line"
else
  echo "  ok      $line"
fi

# --- settings.json -----------------------------------------------------------
# プラグインはマーケットプレイスに出さず、フォルダを指して読ませる（--plugin-dir と同じ読み方）。
# 値は PATH と同じく : で区切る。空の要素は落とす（相対パスは読まれないので、空の要素に意味は無い）
settings="$claude_dir/settings.json"
plugin="$repo/plugin"
echo "→ $settings"
valid=$(
  [ -e "$settings" ] || { echo yes; exit 0; }
  # env がオブジェクトでなければ、.env.CLAUDE_CODE_PLUGIN_DIRS で jq がエラーになり、no になる
  jq -s -r '
    if length == 1 and (.[0] | type) == "object"
       and ((.[0].env.CLAUDE_CODE_PLUGIN_DIRS // "") | type) == "string"
    then "yes" else "no" end' "$settings" 2>/dev/null || echo no
)
case "$plugin" in
  *:*)
    echo "  skip    CLAUDE_CODE_PLUGIN_DIRS — リポジトリのパスに : がある。: は区切りなので書けない。: の無い場所へ移して流し直す" >&2
    valid=skip
    ;;
esac
if [ "$valid" = no ]; then
  echo "  skip    settings.json — 1つの JSON オブジェクトとして読めないか、env か CLAUDE_CODE_PLUGIN_DIRS の型が違う。直してから流し直す（それまでプラグインは読まれない）" >&2
elif [ "$valid" = yes ]; then
  if [ -e "$settings" ]; then cp "$settings" "$work/settings"; else echo '{}' >"$work/settings"; fi
  old=$(jq -r '.env.CLAUDE_CODE_PLUGIN_DIRS // ""' "$work/settings")
  new=""
  found=""
  set -f
  saved_ifs=$IFS
  IFS=:
  for d in $old; do
    [ -n "$d" ] || continue
    if p=$(absolute "$d"); then
      # 末尾の / や ~ の形の違いは、same_file と basename が吸収する
      if same_file "$p" "$plugin"; then
        if [ -n "$found" ]; then
          echo "  remove  $d — 同じ plugin/ が2回ある"
          continue
        fi
        found=1
      elif [ "$(basename "$p")" = plugin ] && [ ! -e "$p" ]; then
        echo "  remove  $d — 行き先が無い（リポジトリを移す前の場所）"
        continue
      fi
    fi
    new="${new:+$new:}$d"
  done
  IFS=$saved_ifs
  set +f
  [ -n "$found" ] || new="${new:+$new:}$plugin"

  if [ "$new" = "$old" ] && [ -e "$settings" ]; then
    echo "  ok      CLAUDE_CODE_PLUGIN_DIRS"
  else
    jq --arg v "$new" '.env.CLAUDE_CODE_PLUGIN_DIRS = $v' "$work/settings" >"$work/settings.new"
    put "$work/settings.new" "$settings"
    echo "  write   CLAUDE_CODE_PLUGIN_DIRS=$new"
  fi
fi

# --- Codex -------------------------------------------------------------------
if [ -d "$codex_home" ]; then
  agents="$codex_home/AGENTS.md"
  echo "→ $agents"
  if [ -e "$agents" ] && [ ! -L "$agents" ]; then
    echo "  skip    AGENTS.md — 実ファイルがある。要る中身を instructions/ に移し、消してから流し直す" >&2
  else
    ln -sfn "$repo/instructions/common.md" "$agents"
    echo "  link    AGENTS.md → instructions/common.md"
  fi
fi

echo "新しいセッションから効く。"
