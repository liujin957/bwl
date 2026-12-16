# bwl lib/cmd-install.sh —— 安装快照与卸载恢复
# 归属：队长。供 module/customize.sh（安装时）与 module/uninstall.sh（卸载时）调用。
#
# 设计：
#   - 安装时（customize.sh）：把当时的 10 个可写层文件复制到 $BWL_DATA/install-backup/，
#     写 manifest.tsv（# path|copy|sha256|inode|user|group|mode|selinux|size|ts）。
#     这是"安装那一刻"的独立快照，不是运行中的 backups/orig。
#   - 卸载时（uninstall.sh）：先停守护，再把 install-backup 里的原件按"原地写"回写到系统：
#     cat 副本 > 目标（不换 inode，不改属主/权限/标签），逐文件校验 sha256；
#     invalid 只读层与 rompreset 永不回写。
#   - 只写 $BWL_DATA/**（自己的数据目录）；系统层文件只做原地内容回写。
#   - 离线测试：BWL_FIXTURES 非空时层路径映射到 $BWL_FIXTURES/<fixture>，不碰真实 /data。
#
# 环境：
#   BWL_MODULE       模块目录（默认 /data/adb/modules/bwl）
#   BWL_DATA         数据目录（默认 /data/adb/bwl）
#   BWL_FIXTURES     离线模式 fixture 目录（空 = 真机）
#   BWL_INSTALL_DIR  安装快照目录（默认 $BWL_DATA/install-backup）

BWL_INSTALL_LAYERS='doze optstatus allowprohibit oplusdoze startnotify startup'

bwl_install_log() {
  _il_lvl=${1:-INFO}
  [ "$#" -gt 0 ] && shift
  mkdir -p "$BWL_DATA/log" 2>/dev/null
  printf '%s %s install %s\n' "$(date +%s 2>/dev/null)" "$_il_lvl" "$*" >>"$BWL_DATA/log/bwl.log" 2>/dev/null
  return 0
}

# 层 → 路径（每行一个）。离线模式映射到 fixtures。
bwl_install_layer_paths() {
  if [ -n "${BWL_FIXTURES:-}" ]; then
    case "$1" in
      doze) printf '%s\n' "$BWL_FIXTURES/01-deviceidle.xml" ;;
      optstatus) printf '%s\n' "$BWL_FIXTURES/03-power_consum_opt_status.xml" ;;
      allowprohibit) printf '%s\n' "$BWL_FIXTURES/04-allow_prohibit_app.xml" ;;
      oplusdoze) printf '%s\n' "$BWL_FIXTURES/05-doze_wl_local.xml" ;;
      startnotify) printf '%s\n' "$BWL_FIXTURES/06-not_restrict.xml" "$BWL_FIXTURES/07-startinfo_white.xml" "$BWL_FIXTURES/08-notify_whitelist.xml" ;;
      startup) printf '%s\n' "$BWL_FIXTURES/09-startup_manager.xml" "$BWL_FIXTURES/10-sys_elsa_config_list.xml" ;;
      *) return 1 ;;
    esac
    return 0
  fi
  case "$1" in
    doze) printf '%s\n' /data/system/deviceidle.xml ;;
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
    *) return 1 ;;
  esac
}

# 所有要快照的文件（10 个，不含 invalid 只读层、不含 rompreset）
bwl_install_targets() {
  _it_id=
  for _it_id in $BWL_INSTALL_LAYERS; do
    bwl_install_layer_paths "$_it_id" || return 1
  done
  return 0
}

# 目标路径是否属于 10 个可写层（卸载恢复的白名单，防止被篡改的 manifest 指向别处）
bwl_install_in_whitelist() {
  _iw_want=${1:-}
  [ -n "$_iw_want" ] || return 1
  _iw_f=
  bwl_install_targets >"${BWL_DATA:-/data/adb/bwl}/queue/.install-wl.$$" 2>/dev/null || return 1
  while IFS= read -r _iw_f; do
    [ -n "$_iw_f" ] || continue
    if [ "$_iw_f" = "$_iw_want" ]; then
      rm -f "${BWL_DATA:-/data/adb/bwl}/queue/.install-wl.$$" 2>/dev/null
      return 0
    fi
  done <"${BWL_DATA:-/data/adb/bwl}/queue/.install-wl.$$"
  rm -f "${BWL_DATA:-/data/adb/bwl}/queue/.install-wl.$$" 2>/dev/null
  return 1
}

# 安装快照：写 $BWL_INSTALL_DIR（默认 $BWL_DATA/install-backup）。
# 已存在完整 manifest 时不覆盖（保留第一次安装时的原始状态）。成功打印快照目录。
bwl_install_snapshot() {
  _is_dir=${BWL_INSTALL_DIR:-${BWL_DATA:-/data/adb/bwl}/install-backup}
  _is_man="$_is_dir/manifest.tsv"
  if [ -f "$_is_man" ]; then
    bwl_install_log INFO "安装快照已存在，保留：$_is_dir"
    printf '%s\n' "$_is_dir"
    return 0
  fi
  . "${BWL_MODULE:-/data/adb/modules/bwl}/lib/inplace.sh" 2>/dev/null || true
  if ! command -v _bwl_sha256 >/dev/null 2>&1; then
    bwl_install_log ERROR "inplace.sh 不可用，安装快照失败"
    return 1
  fi
  umask 077
  mkdir -p "${BWL_DATA:-/data/adb/bwl}/queue" 2>/dev/null
  _is_tmp="${_is_dir}.partial"
  rm -rf "$_is_tmp" 2>/dev/null
  mkdir -p "$_is_tmp" 2>/dev/null || { bwl_install_log ERROR "无法建 $_is_tmp"; return 1; }
  _is_ts=$(date +%s 2>/dev/null)
  case "$_is_ts" in ''|*[!0-9]*) _is_ts=0 ;; esac
  printf '# path|copy|sha256|inode|user|group|mode|selinux|size|ts\n' >"$_is_tmp/manifest.tsv" 2>/dev/null || {
    bwl_install_log ERROR "无法写 manifest"; rm -rf "$_is_tmp"; return 1; }
  printf 'BWL_DATA=%s\n' "${BWL_DATA:-/data/adb/bwl}" >"$_is_tmp/meta.env" 2>/dev/null
  _is_n=0
  _is_bad=0
  _is_tf="${BWL_DATA:-/data/adb/bwl}/queue/.install-targets.$$"
  bwl_install_targets >"$_is_tf" 2>/dev/null
  while IFS= read -r _is_f; do
    [ -n "$_is_f" ] || continue
    if [ ! -f "$_is_f" ]; then
      bwl_install_log WARN "快照跳过（不存在）：$_is_f"
      continue
    fi
    _is_rel="files/${_is_f#/}"
    # 离线模式：fixture 路径是绝对路径（/tmp/...），用 files/ 保存去掉前导 / 的副本名
    _is_dst="$_is_tmp/$_is_rel"
    mkdir -p "${_is_dst%/*}" 2>/dev/null
    if ! ( umask 077; cat "$_is_f" >"$_is_dst" ) 2>/dev/null; then
      bwl_install_log ERROR "快照复制失败：$_is_f"; _is_bad=$((_is_bad + 1)); continue
    fi
    _is_sha=$(_bwl_sha256 "$_is_f" 2>/dev/null) || { _is_bad=$((_is_bad + 1)); continue; }
    _is_sha2=$(_bwl_sha256 "$_is_dst" 2>/dev/null) || { _is_bad=$((_is_bad + 1)); continue; }
    if [ "$_is_sha" != "$_is_sha2" ]; then
      bwl_install_log ERROR "快照校验失败：$_is_f"; _is_bad=$((_is_bad + 1)); continue
    fi
    _is_meta=$(_bwl_meta "$_is_f" 2>/dev/null) || _is_meta="-"
    printf '%s|%s|%s|%s|%s\n' "$_is_f" "$_is_rel" "$_is_sha" "$_is_meta" "$_is_ts" >>"$_is_tmp/manifest.tsv" 2>/dev/null
    _is_n=$((_is_n + 1))
  done <"$_is_tf"
  rm -f "$_is_tf" 2>/dev/null
  if [ "$_is_n" -eq 0 ]; then
    bwl_install_log ERROR "安装快照没有任何条目，放弃"
    rm -rf "$_is_tmp" 2>/dev/null
    return 1
  fi
  rm -rf "$_is_dir" 2>/dev/null
  mv "$_is_tmp" "$_is_dir" 2>/dev/null || { bwl_install_log ERROR "无法落盘 $_is_dir"; return 1; }
  sync 2>/dev/null
  bwl_install_log INFO "安装快照完成：$_is_n 个文件 → $_is_dir (bad=$_is_bad)"
  printf '%s\n' "$_is_dir"
  [ "$_is_bad" -eq 0 ] || return 1
  return 0
}

# 卸载恢复：把 install-backup 的原件按"原地写"回写。
# 输出统计行 "restore-install: restored=N failed=M skipped=K"；全成功返回 0。
bwl_uninstall_restore() {
  _ur_dir=${BWL_INSTALL_DIR:-${BWL_DATA:-/data/adb/bwl}/install-backup}
  _ur_man="$_ur_dir/manifest.tsv"
  _ur_log="${BWL_DATA:-/data/adb/bwl}/log/uninstall-restore.log"
  mkdir -p "${BWL_DATA:-/data/adb/bwl}/log" 2>/dev/null
  if [ ! -f "$_ur_man" ]; then
    printf 'restore-install: no install snapshot (%s); skipped\n' "$_ur_man" | tee -a "$_ur_log" 2>/dev/null
    return 0
  fi
  . "${BWL_MODULE:-/data/adb/modules/bwl}/lib/inplace.sh" 2>/dev/null || true
  if ! command -v _bwl_sha256 >/dev/null 2>&1; then
    printf 'restore-install: inplace.sh unavailable; cannot restore\n' | tee -a "$_ur_log" 2>/dev/null
    return 1
  fi
  umask 077
  mkdir -p "${BWL_DATA:-/data/adb/bwl}/queue" 2>/dev/null
  _ur_ok=0; _ur_bad=0; _ur_skip=0
  while IFS= read -r _ur_line || [ -n "$_ur_line" ]; do
    case "$_ur_line" in ''|'#'*) continue ;; esac
    _ur_path=${_ur_line%%"|"*}
    _ur_rest=${_ur_line#*"|"}
    _ur_rel=${_ur_rest%%"|"*}
    _ur_rest2=${_ur_rest#*"|"}
    _ur_sha=${_ur_rest2%%"|"*}
    [ -n "$_ur_path" ] || continue
    if ! bwl_install_in_whitelist "$_ur_path"; then
      _ur_skip=$((_ur_skip + 1)); printf 'SKIP %s (不在可写层白名单)\n' "$_ur_path" >>"$_ur_log"; continue
    fi
    if [ ! -f "$_ur_dir/$_ur_rel" ]; then
      _ur_bad=$((_ur_bad + 1)); printf 'FAIL %s (快照副本缺失 %s)\n' "$_ur_path" "$_ur_rel" >>"$_ur_log"; continue
    fi
    _ur_got=$(_bwl_sha256 "$_ur_dir/$_ur_rel" 2>/dev/null) || _ur_got=
    if [ "$_ur_got" != "$_ur_sha" ]; then
      _ur_bad=$((_ur_bad + 1)); printf 'FAIL %s (快照副本 sha 不符)\n' "$_ur_path" >>"$_ur_log"; continue
    fi
    if [ ! -f "$_ur_path" ]; then
      _ur_bad=$((_ur_bad + 1)); printf 'FAIL %s (目标不存在)\n' "$_ur_path" >>"$_ur_log"; continue
    fi
    _ur_before=$(_bwl_sha256 "$_ur_path" 2>/dev/null) || _ur_before=-
    if ( cat "$_ur_dir/$_ur_rel" >"$_ur_path" ) 2>/dev/null; then
      sync 2>/dev/null
      _ur_after=$(_bwl_sha256 "$_ur_path" 2>/dev/null) || _ur_after=
      if [ "$_ur_after" = "$_ur_sha" ]; then
        _ur_ok=$((_ur_ok + 1))
        printf 'RESTORED %s (%s -> %s)\n' "$_ur_path" "$_ur_before" "$_ur_after" >>"$_ur_log"
      else
        _ur_bad=$((_ur_bad + 1)); printf 'FAIL %s (回写后 sha 不符)\n' "$_ur_path" >>"$_ur_log"
      fi
    else
      _ur_bad=$((_ur_bad + 1)); printf 'FAIL %s (原地写失败)\n' "$_ur_path" >>"$_ur_log"
    fi
  done <"$_ur_man"
  printf 'restore-install: restored=%s failed=%s skipped=%s\n' "$_ur_ok" "$_ur_bad" "$_ur_skip" | tee -a "$_ur_log" 2>/dev/null
  if [ "$_ur_bad" -eq 0 ] && [ "$_ur_ok" -gt 0 ]; then
    # 恢复成功：把快照改名为已恢复，避免下次重装复用旧基线
    _ur_done="${_ur_dir%/}.restored-$(date +%s 2>/dev/null)"
    mv "$_ur_dir" "$_ur_done" 2>/dev/null
    return 0
  fi
  return 1
}
