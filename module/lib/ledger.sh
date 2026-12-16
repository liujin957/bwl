# bwl lib/ledger.sh —— 写入账本（engine-write 拥有）
#
# 必须先 source lib/inplace.sh（复用 _bwl_err / _bwl_log / _bwl_dry_run / _bwl_now /
# _bwl_sha256 / _bwl_data_ready）。不依赖 awk/sed，只用 shell 内建 + sort。
#
# 账本：$BWL_DATA/ledger.tsv，制表符分隔，首行 '#' 表头，空字段统一写成 '-'：
#   ts<TAB>file<TAB>sha_before<TAB>sha_after<TAB>status
# 约定：sha_after 是操作结束后该文件的真实 sha256（失败回滚则等于 sha_before）。
#
#   ledger_append <file> <sha_before> <sha_after> <status>   追加一条（写）
#   ledger_last <file>                                        打印该文件最后一条记录（只读）；无记录返回 1
#   ledger_verify_all                                         只读：每个文件用最后一条记录的 sha_after 比对现状；
#                                                             打印 OK / MISMATCH / MISSING / SKIP 与汇总，
#                                                             有 MISMATCH / MISSING / UNREADABLE 时返回 1
#
# BWL_DATA 未设置 → 全部返回非 0（不回落、不读真实 /data）；BWL_DRY_RUN=1 → ledger_append 零落盘。
# ledger_last / ledger_verify_all 只读，不创建、不修改任何文件。

ledger_append() {
  local file=${1:-} b=${2:-} a=${3:-} st=${4:-} ts led
  [ -n "${BWL_DATA:-}" ] || { _bwl_err "BWL_DATA 未设置：拒绝写账本"; return 1; }
  if [ -z "$file" ]; then
    _bwl_err "ledger_append 缺少 file"; return 1
  fi
  case "$file$b$a$st" in
    *"$_BWL_TAB"*|*"$_BWL_NL"*)
      _bwl_err "账本字段含制表符或换行：$file"; return 1 ;;
  esac
  [ -n "$b" ] || b=-
  [ -n "$a" ] || a=-
  [ -n "$st" ] || st=-
  if _bwl_dry_run; then return 0; fi
  _bwl_data_ready || return 1
  ts=$(_bwl_now) || return 1
  led="$BWL_DATA/ledger.tsv"
  if [ ! -s "$led" ]; then
    if ! printf '#ts\tfile\tsha_before\tsha_after\tstatus\n' > "$led"; then
      _bwl_err "无法创建账本：$led"; return 1
    fi
  fi
  if ! printf '%s\t%s\t%s\t%s\t%s\n' "$ts" "$file" "$b" "$a" "$st" >> "$led"; then
    _bwl_err "账本追加失败：$led"; return 1
  fi
  sync
  return 0
}

ledger_last() {
  local want=${1:-} line last= f
  [ -n "${BWL_DATA:-}" ] || { _bwl_err "BWL_DATA 未设置：拒绝读账本"; return 1; }
  [ -n "$want" ] || return 1
  [ -f "$BWL_DATA/ledger.tsv" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    f=${line#*"$_BWL_TAB"}; f=${f%%"$_BWL_TAB"*}
    if [ "$f" = "$want" ]; then last=$line; fi
  done < "$BWL_DATA/ledger.tsv"
  [ -n "$last" ] || return 1
  printf '%s\n' "$last"
}

ledger_verify_all() {
  local led files f last exp got line
  local total=0 okc=0 bad=0 skip=0
  [ -n "${BWL_DATA:-}" ] || { _bwl_err "BWL_DATA 未设置：拒绝读账本"; return 1; }
  led="$BWL_DATA/ledger.tsv"
  if [ ! -f "$led" ]; then
    printf 'ledger_verify_all: total=0 ok=0 bad=0 skip=0 (no ledger)\n'
    return 0
  fi
  files=$(
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        ''|'#'*) continue ;;
      esac
      f=${line#*"$_BWL_TAB"}; f=${f%%"$_BWL_TAB"*}
      printf '%s\n' "$f"
    done < "$led" | sort -u
  )
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    total=$((total + 1))
    if ! last=$(ledger_last "$f"); then
      skip=$((skip + 1)); printf 'SKIP %s\n' "$f"; continue
    fi
    exp=${last#*"$_BWL_TAB"}
    exp=${exp#*"$_BWL_TAB"}
    exp=${exp#*"$_BWL_TAB"}
    exp=${exp%%"$_BWL_TAB"*}
    if [ "$exp" = - ]; then
      skip=$((skip + 1)); printf 'SKIP %s\n' "$f"; continue
    fi
    if [ ! -f "$f" ]; then
      bad=$((bad + 1)); printf 'MISSING %s expected=%s\n' "$f" "$exp"; continue
    fi
    if ! got=$(_bwl_sha256 "$f"); then
      bad=$((bad + 1)); printf 'UNREADABLE %s\n' "$f"; continue
    fi
    if [ "$got" = "$exp" ]; then
      okc=$((okc + 1)); printf 'OK %s\n' "$f"
    else
      bad=$((bad + 1)); printf 'MISMATCH %s expected=%s actual=%s\n' "$f" "$exp" "$got"
    fi
  done <<EOF
$files
EOF
  printf 'ledger_verify_all: total=%s ok=%s bad=%s skip=%s\n' "$total" "$okc" "$bad" "$skip"
  [ "$bad" -eq 0 ]
}
