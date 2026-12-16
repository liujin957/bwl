# bwl lib/inplace.sh —— 保持 inode 的原地写入内核（engine-write 拥有）
#
# 铁律：目标文件只允许 cat "$buf" > "$file"（O_TRUNC，同 inode）写入；
#       不 mv/cp 覆盖目标、不 chown/chmod/chcon、不 sed -i。失败必须回滚到写前内容并返回非 0。
# 依赖（toybox 均有）：sha256sum stat sync mktemp cp mkdir rm cat date ls tr dirname
# 环境：
#   BWL_DATA     必须由调用方显式设置且可写；未设置 / = / 或 /data / 不可写 → 拒绝一切写并返回非 0，
#                绝不回落到真实 /data。
#   BWL_NOW      可注入时间戳（纯数字），默认 date +%s；用作备份 id。
#   BWL_DRY_RUN  =1 时零落盘：inplace_backup 打印 dry-run；inplace_write / inplace_restore 不动文件；均返回 0。
#
# 公开函数（CONTRACT §4）：
#   inplace_backup  <file>                    备份到 $BWL_DATA/backups/<ts>/ 并写 manifest.tsv，stdout 打印备份 id
#   inplace_write   <file> <newcontent_file>  原地写 + sync（失败自动回滚）
#   inplace_verify  <file> <expected_sha256>  0 一致 / 1 不一致（只读）
#   inplace_restore <backup_id> <file>        原地回写备份内容 + verify
#
# manifest.tsv（'|' 分隔，首行 '#' 表头）：
#   path|copy|sha256|inode|user|group|mode|selinux|size|ts
#   copy 相对备份目录，固定为 files/<去掉前导 / 的原路径>。
#   同一 <ts> 下同一路径内容不同则顺延到 <ts>.1 … <ts>.99；内容相同则复用已有备份。

_BWL_TAB=$(printf '\t')
_BWL_NL='
'

_bwl_err() { printf 'bwl: %s\n' "$*" >&2; }

_bwl_log() {
  if command -v bwl_log >/dev/null 2>&1; then bwl_log "$1" "$2"; fi
}

_bwl_dry_run() { [ "${BWL_DRY_RUN:-0}" = 1 ]; }

_bwl_now() {
  local t=${BWL_NOW:-}
  if [ -z "$t" ]; then t=$(date +%s 2>/dev/null) || t=; fi
  case "$t" in
    ''|*[!0-9]*) _bwl_err "时间戳非法：$t"; return 1 ;;
  esac
  printf '%s' "$t"
}

_bwl_sha256() {
  local s
  [ -f "$1" ] || return 1
  s=$(sha256sum < "$1" 2>/dev/null) || return 1
  s=${s%% *}
  [ "${#s}" -eq 64 ] || return 1
  printf '%s' "$s"
}

# SELinux 标签：优先 ls -Z（toybox / GNU 都支持）；stat -c %C 只作兜底，
# 且只接受形如 user:role:type[:level] 的结果（不支持时 ls -Z / stat 给 '?'，记为 -）。
_bwl_selinux() {
  local l
  l=$(ls -Zd -- "$1" 2>/dev/null) || l=
  l=${l%% *}
  case "$l" in
    *:*) : ;;
    *) l= ;;
  esac
  if [ -z "$l" ]; then
    l=$(stat -c '%C' "$1" 2>/dev/null) || l=
    case "$l" in
      *:*) : ;;
      *) l= ;;
    esac
  fi
  [ -n "$l" ] || l=-
  printf '%s' "$l"
}

# 打印 inode|user|group|mode|selinux|size
_bwl_meta() {
  local m
  m=$(stat -c '%i|%U|%G|%a' "$1" 2>/dev/null) || return 1
  printf '%s|%s|%s' "$m" "$(_bwl_selinux "$1")" "$(stat -c %s "$1" 2>/dev/null)"
}

# 写入门禁：BWL_DATA 必须显式设置、可创建、可写（真实探测一次写入），否则返回非 0
_bwl_data_ready() {
  local d=${BWL_DATA:-}
  case "$d" in
    '') _bwl_err "BWL_DATA 未设置：拒绝写入（不回落到 /data）"; return 1 ;;
    /|/data) _bwl_err "BWL_DATA=$d 不安全：拒绝写入"; return 1 ;;
  esac
  if [ ! -d "$d" ]; then
    mkdir -p -- "$d" 2>/dev/null || { _bwl_err "BWL_DATA=$d 无法创建"; return 1; }
  fi
  mkdir -p -- "$d/backups" "$d/queue" 2>/dev/null || { _bwl_err "BWL_DATA=$d 子目录无法创建"; return 1; }
  if ! ( : > "$d/queue/.bwl-probe" ) 2>/dev/null; then
    _bwl_err "BWL_DATA=$d 不可写"; return 1
  fi
  rm -f -- "$d/queue/.bwl-probe" 2>/dev/null
  return 0
}

_bwl_check_target() {
  case "${1:-}" in
    '') _bwl_err "空路径"; return 1 ;;
    *"/../"*|*/..|../*) _bwl_err "路径含 ..：$1"; return 1 ;;
  esac
  case "$1" in
    /system/*|/system_ext/*|/proc/*|/sys/*|/dev/*)
      _bwl_err "只读区域，禁止写入：$1"; return 1 ;;
  esac
  [ -f "$1" ] || { _bwl_err "不是普通文件：$1"; return 1; }
  [ -r "$1" ] || { _bwl_err "不可读：$1"; return 1; }
  return 0
}

# 打印 manifest 中 path 匹配的最后一行
_bwl_manifest_line() {
  local line last= head
  [ -f "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    head=${line%%"|"*}
    if [ "$head" = "$2" ]; then last=$line; fi
  done < "$1"
  [ -n "$last" ] || return 1
  printf '%s\n' "$last"
}

# 底层原地写：先存写前内容到 $BWL_DATA/queue，写入后核对 sha256 与 inode，任何失败都原地回滚
_bwl_write_inplace() {
  local file=$1 buf=$2 work sha_orig sha_new ino_before ino_after sha_now
  [ -f "$file" ] || { _bwl_err "不是普通文件：$file"; return 1; }
  if [ ! -f "$buf" ] || [ ! -r "$buf" ]; then
    _bwl_err "内容缓冲不可用：$buf"; return 1
  fi
  if [ "$(stat -c %i "$buf" 2>/dev/null)" = "$(stat -c %i "$file" 2>/dev/null)" ]; then
    _bwl_err "内容缓冲与目标是同一 inode：$buf"; return 1
  fi
  work=$(mktemp -d "$BWL_DATA/queue/inplace.XXXXXX" 2>/dev/null) || {
    _bwl_err "无法在 $BWL_DATA/queue 建临时目录"; return 1
  }
  if ! ( cat "$file" > "$work/orig" ) 2>/dev/null; then
    rm -rf -- "$work"; _bwl_err "无法保存写前内容：$file"; return 1
  fi
  sha_orig=$(_bwl_sha256 "$work/orig") || { rm -rf -- "$work"; _bwl_err "写前 sha256 失败：$file"; return 1; }
  sha_new=$(_bwl_sha256 "$buf") || { rm -rf -- "$work"; _bwl_err "缓冲 sha256 失败：$buf"; return 1; }
  ino_before=$(stat -c %i "$file" 2>/dev/null)
  if ( cat "$buf" > "$file" ) 2>/dev/null; then
    sync
    sha_now=$(_bwl_sha256 "$file")
    ino_after=$(stat -c %i "$file" 2>/dev/null)
    if [ "$sha_now" = "$sha_new" ] && [ "$ino_after" = "$ino_before" ]; then
      rm -rf -- "$work"
      return 0
    fi
    _bwl_err "原地写校验失败（sha256 或 inode 不符）：$file"
  else
    _bwl_err "原地写失败：$file"
  fi
  if ( cat "$work/orig" > "$file" ) 2>/dev/null; then
    sync
    if [ "$(_bwl_sha256 "$file")" = "$sha_orig" ]; then
      rm -rf -- "$work"
      _bwl_log WARN "已回滚：$file"
      return 1
    fi
  fi
  rm -rf -- "$work"
  _bwl_err "回滚失败，文件可能处于中间状态：$file"
  return 2
}

inplace_backup() {
  local file=${1:-} base id dir man rel dest sha meta n line old
  _bwl_check_target "$file" || return 1
  if _bwl_dry_run; then printf 'dry-run\n'; return 0; fi
  _bwl_data_ready || return 1
  base=$(_bwl_now) || return 1
  sha=$(_bwl_sha256 "$file") || { _bwl_err "无法计算 sha256：$file"; return 1; }
  meta=$(_bwl_meta "$file") || { _bwl_err "无法读取元数据：$file"; return 1; }
  id=$base
  n=0
  while :; do
    dir="$BWL_DATA/backups/$id"
    man="$dir/manifest.tsv"
    [ -d "$dir" ] || break
    if line=$(_bwl_manifest_line "$man" "$file" 2>/dev/null); then
      rel=${line#*"|"}; rel=${rel%%"|"*}
      old=${line#*"|"*"|"}; old=${old%%"|"*}
      if [ "$old" = "$sha" ] && [ -f "$dir/$rel" ] && [ "$(_bwl_sha256 "$dir/$rel")" = "$sha" ]; then
        printf '%s\n' "$id"
        return 0
      fi
      n=$((n + 1))
      if [ "$n" -gt 99 ]; then
        _bwl_err "备份 id 冲突过多：$base"; return 1
      fi
      id="$base.$n"
      continue
    fi
    break
  done
  rel="files/${file#/}"
  dest="$dir/$rel"
  mkdir -p "$dir/$(dirname "$rel")" 2>/dev/null || {
    _bwl_err "无法创建备份目录：$dir"; return 1
  }
  if ! ( umask 077; cp -- "$file" "$dest" ) 2>/dev/null; then
    _bwl_err "备份失败：$file"; return 1
  fi
  if [ "$(_bwl_sha256 "$dest")" != "$sha" ]; then
    rm -f -- "$dest"
    _bwl_err "备份校验失败：$file"; return 1
  fi
  if [ ! -s "$man" ]; then
    if ! printf '# path|copy|sha256|inode|user|group|mode|selinux|size|ts\n' > "$man"; then
      _bwl_err "无法写 manifest：$man"; return 1
    fi
  fi
  if ! printf '%s|%s|%s|%s|%s\n' "$file" "$rel" "$sha" "$meta" "$base" >> "$man"; then
    _bwl_err "无法追加 manifest：$man"; return 1
  fi
  sync
  printf '%s\n' "$id"
}

inplace_write() {
  local file=${1:-} buf=${2:-}
  _bwl_check_target "$file" || return 1
  if [ -z "$buf" ] || [ ! -f "$buf" ] || [ ! -r "$buf" ]; then
    _bwl_err "新内容文件不可用：$buf"; return 1
  fi
  if _bwl_dry_run; then
    _bwl_log INFO "dry-run：跳过原地写 $file"
    return 0
  fi
  _bwl_data_ready || return 1
  _bwl_write_inplace "$file" "$buf"
}

inplace_verify() {
  local file=${1:-} exp=${2:-} got
  [ -n "$file" ] && [ -n "$exp" ] || return 1
  got=$(_bwl_sha256 "$file") || return 1
  exp=$(printf '%s' "$exp" | tr 'A-Z' 'a-z')
  [ "$got" = "$exp" ]
}

inplace_restore() {
  local id=${1:-} file=${2:-} man line rel sha
  case "$id" in
    ''|*/*|*..*) _bwl_err "非法备份 id：$id"; return 1 ;;
  esac
  _bwl_check_target "$file" || return 1
  if _bwl_dry_run; then
    _bwl_log INFO "dry-run：跳过回写 $file"
    return 0
  fi
  _bwl_data_ready || return 1
  man="$BWL_DATA/backups/$id/manifest.tsv"
  line=$(_bwl_manifest_line "$man" "$file") || {
    _bwl_err "备份 $id 中没有 $file 的记录"; return 1
  }
  rel=${line#*"|"}; rel=${rel%%"|"*}
  sha=${line#*"|"*"|"}; sha=${sha%%"|"*}
  case "$rel" in
    files/*) ;;
    *) _bwl_err "manifest 副本路径非法：$rel"; return 1 ;;
  esac
  [ -f "$BWL_DATA/backups/$id/$rel" ] || { _bwl_err "备份副本缺失：$id/$rel"; return 1; }
  if [ "$(_bwl_sha256 "$BWL_DATA/backups/$id/$rel")" != "$sha" ]; then
    _bwl_err "备份副本损坏：$id/$rel"; return 1
  fi
  _bwl_write_inplace "$file" "$BWL_DATA/backups/$id/$rel" || return 1
  inplace_verify "$file" "$sha" || { _bwl_err "回写校验失败：$file"; return 1; }
  return 0
}
