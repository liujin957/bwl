# bwl lib/cmd-restore.sh —— 备份 / 列表 / 恢复 / 全量回滚（hardening 拥有）
#
# 依赖 lib/inplace.sh（inplace_backup / inplace_restore / _bwl_*）；lib/ledger.sh（ledger_append，可选）。
# 被 source 时若依赖函数缺失，会按 $BWL_MODULE/lib、脚本同目录、../lib 依次尝试自动加载。
#
# 层定义来自 docs/CONTRACT.md 第 3 节：备份/恢复覆盖 7 个可写层共 10 个文件；
# rompreset（/system_ext/oplus/sys_deviceidle_whitelist.xml）只读，永不备份、永不回写。
# 离线模式：BWL_FIXTURES 非空时层路径映射到 $BWL_FIXTURES/<fixture>，绝不触碰真实 /data。
#
# 公开函数：
#   cmd_backup [--orig] [--dry-run]
#       把各层当前内容复制到 $BWL_DATA/backups/<ts>/ 并写 manifest.tsv
#       （sha256 / inode / 属主 / 权限 / SELinux 标签 / 大小 / ts）。
#       --orig 写入 $BWL_DATA/backups/orig（首次安装原始快照），已存在则拒绝覆盖（返回 1）。
#   cmd_list
#       逐行打印  id<TAB>ts<TAB>文件数  （首行 '#' 表头，orig 排最前）。只读。
#   cmd_restore <id> [--force] [--dry-run]
#       按 manifest 逐文件原地回写 + verify；任一文件失败返回 1；非法 id 返回 2。
#   cmd_revert_all [--force] [--dry-run]
#       恢复到 $BWL_DATA/backups/orig；orig 不存在（含 BWL_DATA 不可用）时拒绝并返回 3。
#
# 返回码：0 成功 / 1 失败 / 2 用法或参数非法 / 3 revert_all 找不到 orig。
# BWL_DATA 未设置或不安全 → 一律拒绝，绝不回落到真实 /data；BWL_DRY_RUN=1 → 零落盘。
# 恢复只用 inplace_restore（cat 备份 > 目标，同 inode），不覆盖式复制/移动目标，不改属主、权限与标签。
# 本文件不定义也不重定义 common.sh 的任何函数（bwl_log / bwl_audit / bwl_layer_path /
# bwl_pkg_in_layer / bwl_meta_stash 等）；层路径只在 common.sh 提供 bwl_layer_path 时调用它。
# 需要的新函数一律放在本文件，函数名统一 _cr_ 前缀，不扩 common.sh。

_CR_LAYERS='doze invalid optstatus allowprohibit oplusdoze startnotify startup'

_CR_TAB=$(printf '\t')

_cr_err() { printf 'bwl: %s\n' "$*" >&2; }

# manifest 行 → 路径（第 1 列）。兼容 '|' 与制表符分隔两种写法；表头行由调用方跳过。
_cr_line_path() {
  _cr_lp=${1%%"|"*}
  _cr_lp=${_cr_lp%%"$_CR_TAB"}
  printf '%s' "$_cr_lp"
}

_cr_have() { command -v "$1" >/dev/null 2>&1; }

_cr_here() {
  _cr_d=${0%/*}
  [ "$_cr_d" = "$0" ] && _cr_d=.
  printf '%s' "$_cr_d"
}

if ! _cr_have inplace_restore; then
  for _cr_p in "${BWL_MODULE:-/data/adb/modules/bwl}/lib/inplace.sh" \
               "$(_cr_here)/inplace.sh" "$(_cr_here)/../lib/inplace.sh"; do
    if [ -f "$_cr_p" ] && . "$_cr_p" 2>/dev/null; then break; fi
  done
  unset _cr_p
fi
if ! _cr_have ledger_append; then
  for _cr_p in "${BWL_MODULE:-/data/adb/modules/bwl}/lib/ledger.sh" \
               "$(_cr_here)/ledger.sh" "$(_cr_here)/../lib/ledger.sh"; do
    if [ -f "$_cr_p" ] && . "$_cr_p" 2>/dev/null; then break; fi
  done
  unset _cr_p
fi

_cr_usage() {
  case "${1:-}" in
    backup)
      printf 'usage: bwl backup [--orig] [--dry-run]\n'
      printf '  默认备份到 $BWL_DATA/backups/<ts>/；--orig 写首次安装原始快照 backups/orig（存在则拒绝覆盖）\n' ;;
    list)
      printf 'usage: bwl list\n  逐行打印 id<TAB>ts<TAB>文件数\n' ;;
    restore)
      printf 'usage: bwl restore <id> [--force] [--dry-run]\n  按 manifest 逐文件原地回写 + verify\n' ;;
    revert-all)
      printf 'usage: bwl revert-all [--force] [--dry-run]\n  恢复到 backups/orig；没有 orig 时拒绝并返回 3\n' ;;
    *) printf 'usage: bwl backup|list|restore <id>|revert-all\n' ;;
  esac
}

# 只读层 / 只读区域：永不备份、永不回写
_cr_readonly_path() {
  case "${1:-}" in
    /system/*|/system_ext/*) return 0 ;;
  esac
  case "${1##*/}" in
    sys_deviceidle_whitelist.xml|11-sys_deviceidle_whitelist.xml) return 0 ;;
  esac
  return 1
}

# F2：invalid 层只读诊断。备份可保留只读副本（_cr_snapshot_file 只读源文件），
# 但 restore / revert-all 永不回写它（02-doze_wl_invalid.xml 或真实路径）。
_cr_invalid_path() {
  case "${1:-}" in
    /data/system/doze_wl_invalid.xml|*/02-doze_wl_invalid.xml) return 0 ;;
  esac
  return 1
}

# CONTRACT 第 3 节的静态层 → 路径映射（common.sh 的 bwl_layer_path 不在时的兜底）
_cr_static_layer_files() {
  local id=${1:-} fx=${BWL_FIXTURES:-}
  if [ -n "$fx" ]; then
    case "$id" in
      doze) printf '%s\n' "$fx/01-deviceidle.xml" ;;
      invalid) printf '%s\n' "$fx/02-doze_wl_invalid.xml" ;;
      optstatus) printf '%s\n' "$fx/03-power_consum_opt_status.xml" ;;
      allowprohibit) printf '%s\n' "$fx/04-allow_prohibit_app.xml" ;;
      oplusdoze) printf '%s\n' "$fx/05-doze_wl_local.xml" ;;
      startnotify)
        printf '%s\n' "$fx/06-not_restrict.xml" "$fx/07-startinfo_white.xml" "$fx/08-notify_whitelist.xml" ;;
      startup)
        printf '%s\n' "$fx/09-startup_manager.xml" "$fx/10-sys_elsa_config_list.xml" ;;
      rompreset) printf '%s\n' "$fx/11-sys_deviceidle_whitelist.xml" ;;
      *) return 1 ;;
    esac
    return 0
  fi
  case "$id" in
    doze) printf '%s\n' /data/system/deviceidle.xml ;;
    invalid) printf '%s\n' /data/system/doze_wl_invalid.xml ;;
    optstatus) printf '%s\n' /data/oplus/os/battery/power_consum_opt_status.xml ;;
    allowprohibit) printf '%s\n' /data/oplus/os/battery/allow_prohibit_app.xml ;;
    oplusdoze) printf '%s\n' /data/oplus/os/battery/doze_wl_local.xml ;;
    startnotify)
      printf '%s\n' /data/oplus/os/battery/not_restrict.xml \
        /data/oplus/os/battery/startinfo_white.xml \
        /data/oplus/os/battery/notify_whitelist.xml ;;
    startup)
      printf '%s\n' /data/oplus/os/startup/startup_manager.xml \
        /data/oplus/os/bpm/sys_elsa_config_list.xml ;;
    rompreset) printf '%s\n' /system_ext/oplus/sys_deviceidle_whitelist.xml ;;
    *) return 1 ;;
  esac
  return 0
}

# 层 → 路径（每行一个）；优先用 common.sh 的 bwl_layer_path
_cr_layer_files() {
  local id=${1:-} out=
  if _cr_have bwl_layer_path; then
    out=$(bwl_layer_path "$id" 2>/dev/null) || out=
    if [ -n "$out" ]; then printf '%s\n' "$out"; return 0; fi
  fi
  _cr_static_layer_files "$id"
}

# 全部可写层文件（每行一个，已排除 rompreset）
_cr_targets() {
  local id
  for id in $_CR_LAYERS; do
    _cr_layer_files "$id" || return 1
  done
  return 0
}

# F7：restore 目标白名单——必须是 _cr_targets（bwl_layer_path / 离线映射）中的路径
_cr_in_whitelist() {
  local _cr_wl_want=${1:-} _cr_wl_f
  [ -n "$_cr_wl_want" ] || return 1
  while IFS= read -r _cr_wl_f; do
    [ -n "$_cr_wl_f" ] || continue
    if [ "$_cr_wl_f" = "$_cr_wl_want" ]; then return 0; fi
  done <<EOF
$(_cr_targets 2>/dev/null)
EOF
  return 1
}

_cr_manifest_count() {
  local line n=0
  if [ ! -f "${1:-}" ]; then printf '0'; return 0; fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    n=$((n + 1))
  done < "$1"
  printf '%s' "$n"
}

_cr_manifest_ts() {
  local line _cr_t
  [ -f "${1:-}" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      *'|'*) printf '%s' "${line##*"|"}" ;;
      *"$_CR_TAB"*)
        _cr_t=$line
        while :; do
          case "$_cr_t" in
            *"$_CR_TAB"*) _cr_t=${_cr_t#*"$_CR_TAB"} ;;
            *) break ;;
          esac
        done
        printf '%s' "$_cr_t" ;;
      *) return 1 ;;
    esac
    return 0
  done < "$1"
  return 1
}

# 固定 id 的快照（用于 backups/orig）：格式与 inplace_backup 的 manifest 完全一致
_cr_snapshot_file() {
  local id=${1:-} file=${2:-} ts=${3:-} dir rel dest sha meta man line old
  _bwl_check_target "$file" || return 1
  _bwl_data_ready || return 1
  dir="$BWL_DATA/backups/$id"
  man="$dir/manifest.tsv"
  sha=$(_bwl_sha256 "$file") || { _cr_err "无法计算 sha256：$file"; return 1; }
  meta=$(_bwl_meta "$file") || { _cr_err "无法读取元数据：$file"; return 1; }
  rel="files/${file#/}"
  dest="$dir/$rel"
  if line=$(_bwl_manifest_line "$man" "$file" 2>/dev/null); then
    old=${line#*"|"*"|"}; old=${old%%"|"*}
    if [ "$old" = "$sha" ] && [ -f "$dest" ] && [ "$(_bwl_sha256 "$dest")" = "$sha" ]; then
      return 0
    fi
    _cr_err "备份 $id 中已有 $file 的不同内容记录，拒绝覆盖"; return 1
  fi
  mkdir -p "$dir/$(dirname "$rel")" 2>/dev/null || { _cr_err "无法创建备份目录：$dir"; return 1; }
  if ! ( umask 077; cp -- "$file" "$dest" ) 2>/dev/null; then
    _cr_err "备份失败：$file"; return 1
  fi
  if [ "$(_bwl_sha256 "$dest")" != "$sha" ]; then
    rm -f -- "$dest"
    _cr_err "备份校验失败：$file"; return 1
  fi
  if [ ! -s "$man" ]; then
    if ! printf '# path|copy|sha256|inode|user|group|mode|selinux|size|ts\n' > "$man"; then
      _cr_err "无法写 manifest：$man"; return 1
    fi
  fi
  if ! printf '%s|%s|%s|%s|%s\n' "$file" "$rel" "$sha" "$meta" "$ts" >> "$man"; then
    _cr_err "无法追加 manifest：$man"; return 1
  fi
  sync
  return 0
}

cmd_backup() {
  local orig=0 dry=0 arg ts f id ids= primary= nid=0 n=0 skip=0 bad=0 saved_now targets
  for arg in "$@"; do
    case "$arg" in
      --orig) orig=1 ;;
      --dry-run) dry=1 ;;
      -h|--help) _cr_usage backup; return 0 ;;
      *) _cr_err "backup: 未知参数：$arg"; _cr_usage backup >&2; return 2 ;;
    esac
  done
  [ "${BWL_DRY_RUN:-0}" = 1 ] && dry=1
  [ -n "${BWL_DATA:-}" ] || { _cr_err "BWL_DATA 未设置：拒绝备份"; return 1; }
  targets=$(_cr_targets) || { _cr_err "无法解析层路径"; return 1; }
  [ -n "$targets" ] || { _cr_err "没有可备份的层文件"; return 1; }

  if [ "$dry" -eq 1 ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if _cr_readonly_path "$f"; then printf 'SKIP %s (只读层)\n' "$f"; continue; fi
      if [ ! -f "$f" ]; then printf 'SKIP %s (不存在)\n' "$f"; skip=$((skip + 1)); continue; fi
      printf 'DRY-RUN backup %s\n' "$f"
      n=$((n + 1))
    done <<EOF
$targets
EOF
    printf 'bwl backup: id=dry-run files=%s skip=%s fail=0 (零落盘)\n' "$n" "$skip"
    return 0
  fi

  _bwl_data_ready || return 1
  ts=$(_bwl_now) || return 1

  if [ "$orig" -eq 1 ]; then
    if [ -e "$BWL_DATA/backups/orig/manifest.tsv" ]; then
      _cr_err "orig 快照已存在，拒绝覆盖：$BWL_DATA/backups/orig"
      return 1
    fi
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if _cr_readonly_path "$f"; then printf 'SKIP %s (只读层)\n' "$f"; continue; fi
      if [ ! -f "$f" ]; then printf 'SKIP %s (不存在)\n' "$f"; skip=$((skip + 1)); continue; fi
      if _cr_snapshot_file orig "$f" "$ts"; then
        n=$((n + 1)); printf 'BACKUP orig %s\n' "$f"
      else
        bad=$((bad + 1)); printf 'FAIL %s\n' "$f" >&2
      fi
    done <<EOF
$targets
EOF
    primary=orig
  else
    saved_now=${BWL_NOW-}
    BWL_NOW=$ts
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if _cr_readonly_path "$f"; then printf 'SKIP %s (只读层)\n' "$f"; continue; fi
      if [ ! -f "$f" ]; then printf 'SKIP %s (不存在)\n' "$f"; skip=$((skip + 1)); continue; fi
      id=
      if id=$(inplace_backup "$f") && [ -n "$id" ]; then
        n=$((n + 1)); printf 'BACKUP %s %s\n' "$id" "$f"
        case " $ids" in
          *" $id "*) : ;;
          *) ids="$ids$id "; nid=$((nid + 1)) ;;
        esac
        [ -n "$primary" ] || primary=$id
      else
        bad=$((bad + 1)); printf 'FAIL %s\n' "$f" >&2
      fi
    done <<EOF
$targets
EOF
    # 还原调用方的 BWL_NOW：只赋值（可能为空），不 unset，避免 common.sh 的 bwl_now 在 set -u 下读到未绑定变量
    BWL_NOW=$saved_now
    if [ "$nid" -gt 1 ]; then
      _cr_err "注意：本次备份分散在多个 id（$ids），逐个 bwl restore 即可"
    fi
  fi

  printf 'bwl backup: id=%s files=%s skip=%s fail=%s\n' "${primary:-none}" "$n" "$skip" "$bad"
  if [ "$n" -eq 0 ]; then _cr_err "没有任何文件被备份"; return 1; fi
  [ "$bad" -eq 0 ] || return 1
  return 0
}

# 打印一个备份目录的 id<TAB>ts<TAB>files；无有效 manifest 返回 1
_cr_list_one() {
  local d=${1:-} id man ts n
  [ -d "$d" ] || return 1
  man="$d/manifest.tsv"
  [ -f "$man" ] || return 1
  n=$(_cr_manifest_count "$man")
  [ "$n" -gt 0 ] || return 1
  id=${d##*/}
  case "$id" in ''|*/*|*..*) return 1 ;; esac
  ts=$(_cr_manifest_ts "$man") || ts=0
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  printf '%s\t%s\t%s\n' "$id" "$ts" "$n"
  return 0
}

cmd_list() {
  local base d arg
  for arg in "$@"; do
    case "$arg" in
      --dry-run) : ;;
      -h|--help) _cr_usage list; return 0 ;;
      *) _cr_err "list: 未知参数：$arg"; return 2 ;;
    esac
  done
  [ -n "${BWL_DATA:-}" ] || { _cr_err "BWL_DATA 未设置：无法列备份"; return 1; }
  base="$BWL_DATA/backups"
  if [ ! -d "$base" ]; then printf 'bwl list: 没有备份目录（%s）\n' "$base"; return 0; fi
  printf '#id\tts\tfiles\n'
  _cr_list_one "$base/orig"
  for d in "$base"/*; do
    [ -d "$d" ] || continue
    [ "${d##*/}" = orig ] && continue
    _cr_list_one "$d"
  done
  return 0
}

# 逐文件原地回写一个备份 id 的全部记录
_cr_restore_set() {
  local id=${1:-} force=${2:-0} dry=${3:-0} man line path n=0 ok=0 bad=0 skip=0 ans sb sa
  case "$id" in
    ''|*/*|*..*) _cr_err "非法备份 id：$id"; return 2 ;;
  esac
  man="$BWL_DATA/backups/$id/manifest.tsv"
  [ -f "$man" ] || { _cr_err "备份不存在：$id（$man）"; return 1; }
  n=$(_cr_manifest_count "$man")
  [ "$n" -gt 0 ] || { _cr_err "备份 $id 的 manifest 没有记录"; return 1; }

  if [ "$dry" -eq 1 ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) continue ;; esac
      path=$(_cr_line_path "$line")
      [ -n "$path" ] || continue
      if _cr_readonly_path "$path"; then
        printf 'DRY-RUN skip %s %s (只读层，禁止回写)\n' "$id" "$path"; continue
      fi
      if _cr_invalid_path "$path"; then
        printf 'DRY-RUN skip %s %s (invalid 只读诊断层，永不回写)\n' "$id" "$path"; skip=$((skip + 1)); continue
      fi
      if ! _cr_in_whitelist "$path"; then
        bad=$((bad + 1)); printf 'FAIL %s (不在可写层白名单，禁止回写)\n' "$path" >&2; continue
      fi
      printf 'DRY-RUN restore %s %s\n' "$id" "$path"
    done < "$man"
    printf 'bwl restore: id=%s files=%s skipped=%s (dry-run，未写入)\n' "$id" "$n" "$skip"
    [ "$bad" -eq 0 ] || return 1
    return 0
  fi

  _bwl_data_ready || return 1
  if [ "$force" -ne 1 ]; then
    printf '将从备份 %s 原地回写 %s 个文件，输入 y 确认：' "$id" "$n" >&2
    ans=
    read -r ans || ans=
    case "$ans" in
      y|Y|yes|YES) : ;;
      *) printf '已取消\n' >&2; return 1 ;;
    esac
  fi

  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    path=$(_cr_line_path "$line")
    [ -n "$path" ] || continue
    if _cr_readonly_path "$path"; then
      bad=$((bad + 1)); printf 'FAIL %s (只读层，禁止回写)\n' "$path" >&2; continue
    fi
    if _cr_invalid_path "$path"; then
      skip=$((skip + 1)); printf 'SKIP %s (invalid 只读诊断层，永不回写)\n' "$path"; continue
    fi
    if ! _cr_in_whitelist "$path"; then
      bad=$((bad + 1)); printf 'FAIL %s (不在可写层白名单，禁止回写)\n' "$path" >&2; continue
    fi
    sb=$(_bwl_sha256 "$path" 2>/dev/null) || sb=-
    if inplace_restore "$id" "$path"; then
      ok=$((ok + 1)); printf 'RESTORED %s\n' "$path"
      sa=$(_bwl_sha256 "$path" 2>/dev/null) || sa=-
      if _cr_have ledger_append; then
        ledger_append "$path" "$sb" "$sa" "restore:$id" || _cr_err "账本追加失败：$path"
      fi
    else
      bad=$((bad + 1)); printf 'FAIL %s\n' "$path" >&2
    fi
  done < "$man"

  printf 'bwl restore: id=%s restored=%s failed=%s skipped=%s\n' "$id" "$ok" "$bad" "$skip"
  [ "$bad" -eq 0 ] || return 1
  [ "$ok" -gt 0 ] || { _cr_err "没有文件被恢复"; return 1; }
  return 0
}

cmd_restore() {
  local id=${1:-} force=0 dry=0 arg
  [ -n "$id" ] || { _cr_usage restore >&2; return 2; }
  shift
  for arg in "$@"; do
    case "$arg" in
      --force) force=1 ;;
      --dry-run) dry=1 ;;
      -h|--help) _cr_usage restore; return 0 ;;
      *) _cr_err "restore: 未知参数：$arg"; _cr_usage restore >&2; return 2 ;;
    esac
  done
  [ "${BWL_DRY_RUN:-0}" = 1 ] && dry=1
  [ -n "${BWL_DATA:-}" ] || { _cr_err "BWL_DATA 未设置：拒绝恢复"; return 1; }
  _cr_restore_set "$id" "$force" "$dry"
}

cmd_revert_all() {
  local force=0 dry=0 arg
  for arg in "$@"; do
    case "$arg" in
      --force) force=1 ;;
      --dry-run) dry=1 ;;
      -h|--help) _cr_usage revert-all; return 0 ;;
      *) _cr_err "revert-all: 未知参数：$arg"; _cr_usage revert-all >&2; return 2 ;;
    esac
  done
  [ "${BWL_DRY_RUN:-0}" = 1 ] && dry=1
  if [ -z "${BWL_DATA:-}" ]; then
    _cr_err "BWL_DATA 未设置：找不到 backups/orig，拒绝全量回滚"
    return 3
  fi
  if [ ! -f "$BWL_DATA/backups/orig/manifest.tsv" ]; then
    _cr_err "原始快照不存在：$BWL_DATA/backups/orig/manifest.tsv（先执行 bwl backup --orig）"
    return 3
  fi
  _cr_restore_set orig "$force" "$dry"
}
