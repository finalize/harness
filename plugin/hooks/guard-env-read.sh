#!/bin/bash
# .env 系ファイルの値がエージェントの出力に出るのを止める（テンプレートは許可する）。
# - Read / Grep: 対象ファイルなら deny
# - Bash: 値を出力する明らかなパターンだけ deny。使うだけのコマンドは通す。
#   判断に迷うものは auto mode の soft_deny ルール（dotfiles の claude/settings.json の autoMode）に任せる。
#
# 対象: .env と .env.<何か>（.env.local / .env.production など）
# 許可: 末尾が .sample / .example / .template のもの
# 対象外: .envrc など、.env で始まるが別名のファイル
#
# 注意: 文字列ベースの事故防止であり、セキュリティ境界ではない。
# 別名へのコピー経由や変数展開による意図的な回避は防げない。
set -uo pipefail

input=$(cat)
tool=$(jq -r '.tool_name // ""' <<<"$input" 2>/dev/null)

# .env 系かつテンプレートでないファイル名なら真
is_secret_env() {
  local name="${1##*/}"
  [[ "$name" =~ ^\.env(\..+|\*.*)?$ ]] || return 1
  [[ "$name" =~ \.(sample|example|template)$ ]] && return 1
  return 0
}

# 文字列に .env 系のファイル名トークン（テンプレート以外）が含まれていれば真。
# 直前が英数字・. _ - のものは除外する（process.env.FOO は対象外、app/.env は対象）。
# パイプの後ろに grep -q を置かない。見つけた時点で先に終わり、pipefail で「無い」になる
has_secret() {
  local found
  found=$(grep -oE '(^|[^A-Za-z0-9_.-])\.env[A-Za-z0-9_.*-]*' <<<"$1" \
    | sed -E 's/^[^.]//' \
    | while IFS= read -r t; do is_secret_env "$t" && echo "$t"; done)
  [ -n "$found" ]
}

# 出力リダイレクトの書き込み先を取り除く（echo X >> .env のような書き込みは読み取りではない）
strip_write_targets() {
  sed -E 's/[0-9]*>>?[[:space:]]*[^[:space:]]+//g' <<<"$1"
}

# セグメントの先頭コマンド名（sudo や VAR=val の前置きを除く）
first_word() {
  local s
  s=$(sed -E 's/^[[:space:](){}$]+//; s/^((do|then|else|elif|if|while|until|!)[[:space:]]+)+//; s/^(sudo|command|time|nohup|exec)[[:space:]]+//; s/^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)+//' <<<"$1")
  s="${s%%[[:space:]]*}"
  echo "${s##*/}"
}

# grep 系: -q / -c / -l / -L（件数・有無・ファイル名だけ）以外は行を出力する
grep_prints() {
  local quiet=qclL
  [ "$2" = rg ] && quiet=qcl
  [[ "$1" =~ [[:space:]]--(quiet|silent|count|files-with-matches|files-without-match)([[:space:]=]|$) ]] && return 1
  [[ "$1" =~ [[:space:]]-[A-Za-z]*[$quiet][A-Za-z]*([[:space:]]|$) ]] && return 1
  return 0
}

# awk: = で区切って print $1 だけ（キー名だけ）なら出力しないとみなす
awk_prints() {
  [[ "$1" =~ [[:space:]]-F[[:space:]]*[\'\"]?= ]] || return 0
  [[ "$1" =~ print[[:space:]]*\$1 ]] || return 0
  [[ "$1" =~ \$0|\$[2-9]|print[[:space:]]*[\;}] ]] && return 0
  return 1
}

# cut: = で区切って -f1（キー名だけ）なら出力しないとみなす
cut_prints() {
  [[ "$1" =~ [[:space:]]-d[[:space:]]*[\'\"]?= ]] || return 0
  [[ "$1" =~ -f[[:space:]]*1([[:space:]]|$) ]] && return 1
  return 0
}

# 引用符の中の区切り文字を空白にする（grep -E 'A|B' を2つのコマンドに割らない）
hide_quoted_separators() {
  perl -0pe 's/(\x27[^\x27]*\x27|"[^"]*")/(my $q = $1) =~ tr{;|&\n}{ }; $q/ge'
}

# 環境変数を出力するセグメントなら真（source した後に続くと値が出る）
is_dump() {
  local s w
  s=$(sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$1")
  w=$(first_word "$s")
  case "$w" in
    printenv) return 0 ;;
    env) [ "$s" = "env" ] && return 0 ;;
    set) [ "$s" = "set" ] || [[ "$s" =~ ^set[[:space:]]+-[A-Za-z]*x ]] && return 0 ;;
    export) [[ "$s" =~ ^export[[:space:]]+-p ]] && return 0 ;;
    declare|typeset) [[ "$s" =~ [[:space:]]-[A-Za-z]*[px] ]] && return 0 ;;
    echo|printf) [[ "$s" == *'$'* ]] && return 0 ;;
    bash|sh|zsh) [[ "$s" =~ [[:space:]]-[A-Za-z]*x ]] && return 0 ;;
    python|python3|node|ruby|perl|bun|deno)
      [[ "$s" =~ process\.env|os\.environ|os\.getenv|ENV\[ ]] && return 0 ;;
  esac
  return 1
}

# Bash コマンドが .env 系ファイルの値を出力するなら、理由（コマンド名）を出して真
bash_prints_secret() {
  local cmd="$1" seg s w fed printer="" sourced=0 dump=0
  has_secret "$cmd" || return 1

  while IFS= read -r seg; do
    is_dump "$seg" && dump=1
    # < .env のように中身を流し込むものは source と同様に扱う
    fed=$(grep -oE '<[[:space:]]*[^[:space:]<]+' <<<"$seg" | sed -E 's/^<[[:space:]]*//' \
      | while IFS= read -r t; do is_secret_env "$t" && echo x; done)
    [ -n "$fed" ] && sourced=1

    s=$(strip_write_targets "$seg")
    has_secret "$s" || continue
    w=$(first_word "$s")
    case "$w" in
      source|.) sourced=1 ;;
      cat|head|tail|less|more|bat|nl|tac|strings|xxd|od|hexdump|base64|diff|sort|uniq|column|paste|fold|rev|tr)
        printer="$w" ;;
      grep|egrep|fgrep|rg|ugrep|ag) grep_prints "$s" "$w" && printer="$w" ;;
      sed) [[ "$s" =~ [[:space:]]-i ]] || printer="$w" ;;
      awk|gawk|mawk) awk_prints "$s" && printer="$w" ;;
      cut) cut_prints "$s" && printer="$w" ;;
      echo|printf) printer="$w" ;;
      python|python3|node|ruby|perl|bun|deno)
        [[ "$s" =~ [[:space:]]-(c|e|p)([[:space:]]|$) ]] && printer="$w" ;;
      git) [[ "$s" =~ [[:space:]](diff|show|log|grep)([[:space:]]|$) ]] && printer="git" ;;
      docker|docker-compose) [[ "$s" =~ [[:space:]]config([[:space:]]|$) ]] && printer="$w" ;;
    esac
  done < <(hide_quoted_separators <<<"$cmd" | tr ';|&' '\n')

  if [ -n "$printer" ]; then
    echo "$printer"
  elif [ "$sourced" -eq 1 ] && [ "$dump" -eq 1 ]; then
    echo "source 後の環境変数の出力"
  else
    return 1
  fi
}

deny() {
  jq -n --arg r "$1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: $r
    }
  }'
  exit 0
}

read_reason=".env 系ファイルは秘密情報を含むため読み取りを禁止しています。変数名が必要なら .env.sample / .env.example / .env.template を参照してください。"

case "$tool" in
  Read)
    is_secret_env "$(jq -r '.tool_input.file_path // ""' <<<"$input")" && deny "$read_reason"
    ;;
  Grep)
    is_secret_env "$(jq -r '.tool_input.path // ""' <<<"$input")" && deny "$read_reason"
    glob=$(jq -r '.tool_input.glob // ""' <<<"$input")
    while IFS= read -r part; do
      is_secret_env "$part" && deny "$read_reason"
    done < <(tr '{},/' '\n' <<<"$glob")
    ;;
  Bash)
    if how=$(bash_prints_secret "$(jq -r '.tool_input.command // ""' <<<"$input")"); then
      deny "このコマンドは .env 系ファイルの値を出力します（${how}）。値を出さない方法に切り替えてください: source や --env-file で読み込んで実行する、grep -q / grep -c / cut -d= -f1 でキーの有無や名前だけ確認する、変数名は .env.sample / .env.example を参照する。"
    fi
    ;;
  "")
    # jq が入力を解釈できなかった場合は、.env 系のファイル名が含まれていれば止める
    has_secret "$input" && deny "$read_reason"
    ;;
esac

exit 0
