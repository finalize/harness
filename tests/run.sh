#!/usr/bin/env bash
# テストと lint を全部流す。
# 使い方: tests/run.sh [名前...]   例: tests/run.sh install   （名前は test_<名前>.sh の <名前>）
#   偽の HOME と偽のセッション記録で流す。本物の ~/.claude・~/.codex には触らない。モデルも呼ばない。
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/.." && pwd)

if [ $# -gt 0 ]; then
  list=""
  for n in "$@"; do list="$list $here/test_$n.sh"; done
else
  list=$(ls "$here"/test_*.sh)
fi

failed=""
for t in $list; do
  echo "== $(basename "$t")"
  if [ ! -f "$t" ]; then
    echo "  無い: $t"
    failed="$failed $(basename "$t")"
    continue
  fi
  if ! /bin/bash "$t"; then failed="$failed $(basename "$t")"; fi
done

# 名前を指定したときは lint を飛ばす
if [ $# -eq 0 ]; then
  echo "== lint"
  scripts=$(cd "$root" && git ls-files --cached --others --exclude-standard -- '*.sh')
  if command -v shellcheck >/dev/null; then
    # shellcheck disable=SC2086
    if ! (cd "$root" && shellcheck -x $scripts); then failed="$failed shellcheck"; fi
  else
    echo "  飛ばす: shellcheck が無い"
  fi
  for s in $scripts; do
    if [ ! -x "$root/$s" ] && [ "$s" != tests/lib.sh ]; then
      echo "  実行できない（chmod +x を忘れている）: $s"
      failed="$failed exec-bit"
    fi
  done
  for j in $(cd "$root" && git ls-files --cached --others --exclude-standard -- '*.json'); do
    if ! jq -e . "$root/$j" >/dev/null 2>&1; then
      echo "  JSON として読めない: $j"
      failed="$failed json"
    fi
  done
  # プラグインの形は Claude Code 自身に見てもらう（CI には claude が無いので、手元だけ）
  if command -v claude >/dev/null; then
    if ! claude plugin validate "$root/plugin" >/dev/null 2>&1; then
      claude plugin validate "$root/plugin"
      failed="$failed plugin-validate"
    fi
  else
    echo "  飛ばす: claude が無い（plugin validate）"
  fi
fi

if [ -n "$failed" ]; then
  echo "失敗:$failed"
  exit 1
fi
echo "全部通った"
