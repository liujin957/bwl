#!/system/bin/sh
# bwl uninstall.sh —— KernelSU 卸载模块时执行（post-fs-data 阶段，system_server 启动前）。
# 动作顺序：
#   1) 停守护（inotifyd / 低频 / worker）
#   2) 按安装时快照 $BWL_DATA/install-backup 原地恢复 10 个可写层文件（不改属主/权限/标签，
#      不写 invalid 只读层、不写 rompreset 只读层）并逐文件校验 sha256
#   3) 删模块目录
#   4) 数据目录默认保留（含 backups 与已恢复的快照标记）；--purge 才删除
#
# 退出码：0 = 恢复成功或无需恢复且模块目录已删；1 = 恢复有失败（模块目录仍会被删除，
#         快照保留在 $BWL_DATA/install-backup，可按 log/uninstall-restore.log 手工处理）。
#
# 用法：
#   sh /data/adb/modules/bwl/uninstall.sh [--purge|--keep-backups|--no-restore]
# 环境：
#   BWL_UNINSTALL_RESTORE=0 或存在 $BWL_DATA/state/uninstall-no-restore → 跳过恢复（只删模块）
#   BWL_DATA / BWL_MODULE 可覆盖（离线测试用）

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/bwl
BWL_MODULE=${BWL_MODULE:-$MODDIR}
BWL_DATA=${BWL_DATA:-/data/adb/bwl}
export BWL_MODULE BWL_DATA

BWL_PURGE=0
BWL_NO_RESTORE=0
for _u_a in "$@"; do
  case "$_u_a" in
    --purge) BWL_PURGE=1 ;;
    --keep-backups) BWL_PURGE=0 ;;
    --no-restore) BWL_NO_RESTORE=1 ;;
    -h|--help)
      printf 'usage: uninstall.sh [--purge|--keep-backups] [--no-restore]\n'
      exit 0
      ;;
  esac
done

U_LOG="$BWL_DATA/log/bwl.log"
mkdir -p "$BWL_DATA/log" 2>/dev/null

u_log() {
  printf '%s %s uninstall %s\n' "$(date +%s 2>/dev/null)" "${1:-INFO}" "$*" \
    >>"$U_LOG" 2>/dev/null
  return 0
}

# 只允许删"目录名就是 bwl，或目录里 module.prop 写着 id=bwl"的目录，且必须是
# 至少两级的绝对路径（真机是 /data/adb/modules/bwl 与 /data/adb/bwl；离线测试用 <tmp>/…）。
u_path_ok() {
  _po_t=${1%/}
  case "$_po_t" in
    ''|/|/data|/data/adb|/data/adb/modules|/system|/system_ext) return 1 ;;
    /*/*) : ;;
    *) return 1 ;;
  esac
  [ -d "$_po_t" ] || return 1
  if [ "${_po_t##*/}" = bwl ]; then
    return 0
  fi
  if [ -f "$_po_t/module.prop" ] && head -n 1 "$_po_t/module.prop" 2>/dev/null | grep -q '^id=bwl$'; then
    return 0
  fi
  return 1
}

# ---- 1. 停守护 ----

mkdir -p "$BWL_DATA/queue" "$BWL_DATA/state" 2>/dev/null

if [ -f "$BWL_MODULE/lib/cmd-watch.sh" ]; then
  . "$BWL_MODULE/lib/cmd-watch.sh" 2>/dev/null
fi

if command -v bwl_watch_stop >/dev/null 2>&1; then
  bwl_watch_stop 1 >/dev/null 2>&1
  u_log INFO "watcher stopped via cmd-watch.sh"
else
  # 兜底：按 pid 文件停（只杀 cmdline 带自己标记的进程）
  for _u_pair in watch-inotifyd.pid:inotifyd watch-lowfreq.pid:service.sh; do
    _u_f=${_u_pair%%:*}
    _u_tok=${_u_pair##*:}
    _u_p=$(cat "$BWL_DATA/state/$_u_f" 2>/dev/null)
    case "$_u_p" in ''|*[!0-9]*|0) continue ;; esac
    if kill -0 "$_u_p" 2>/dev/null; then
      if tr '\0' ' ' <"/proc/$_u_p/cmdline" 2>/dev/null | grep -q "$_u_tok"; then
        kill "$_u_p" 2>/dev/null
        u_log INFO "killed $_u_f pid $_u_p"
      fi
    fi
    rm -f "$BWL_DATA/state/$_u_f" 2>/dev/null
  done
  rm -rf "$BWL_DATA/queue/lock" "$BWL_DATA/queue/lock.stale."* \
         "$BWL_DATA/queue/dirty" "$BWL_DATA/queue/rearm" 2>/dev/null
  : >"$BWL_DATA/queue/stop" 2>/dev/null
  u_log INFO "watcher stopped via pid files"
fi

# ---- 2. 安装快照恢复（自动） ----

u_restore_rc=0
if [ "$BWL_NO_RESTORE" = "1" ] || [ "${BWL_UNINSTALL_RESTORE:-1}" = "0" ] || [ -f "$BWL_DATA/state/uninstall-no-restore" ]; then
  u_log WARN "install-snapshot restore skipped by request"
  printf 'bwl uninstall: restore skipped (requested)\n'
elif [ -f "$BWL_MODULE/lib/cmd-install.sh" ]; then
  . "$BWL_MODULE/lib/cmd-install.sh" 2>/dev/null
  if command -v bwl_uninstall_restore >/dev/null 2>&1; then
    u_log INFO "restoring install snapshot from $BWL_DATA/install-backup"
    bwl_uninstall_restore
    u_restore_rc=$?
    if [ "$u_restore_rc" -eq 0 ]; then
      u_log INFO "install snapshot restored"
    else
      u_log ERROR "install snapshot restore had failures (rc=$u_restore_rc); snapshot kept at $BWL_DATA/install-backup"
      mkdir -p "$BWL_DATA/state" 2>/dev/null
      printf '%s\n' "restore failed at $(date '+%F %T' 2>/dev/null); see $BWL_DATA/log/uninstall-restore.log; snapshot at $BWL_DATA/install-backup" >"$BWL_DATA/state/restore-failed" 2>/dev/null
      printf 'bwl uninstall: WARNING install-snapshot restore had failures; see %s/log/uninstall-restore.log (snapshot kept at %s/install-backup)\n' "$BWL_DATA" "$BWL_DATA"
    fi
  else
    u_log WARN "cmd-install.sh has no bwl_uninstall_restore"
  fi
else
  u_log WARN "lib/cmd-install.sh missing; cannot restore install snapshot"
fi

# ---- 3. 删模块目录 ----

u_rc=0
if u_path_ok "$BWL_MODULE"; then
  rm -rf "${BWL_MODULE%/}" 2>/dev/null || {
    u_log ERROR "rm -rf failed: $BWL_MODULE"
    u_rc=1
  }
  u_log INFO "removed module dir $BWL_MODULE"
else
  u_log ERROR "refuse to remove unexpected module path: $BWL_MODULE"
  u_rc=1
fi

# ---- 4. 数据目录：默认保留 backups / install-backup ----

if [ "$BWL_PURGE" = "1" ]; then
  if [ "$u_restore_rc" -ne 0 ]; then
    u_log WARN "restore failed; refusing --purge to keep install snapshot"
    printf 'bwl uninstalled; restore had failures, so %s was kept (not purged)\n' "$BWL_DATA"
  elif u_path_ok "$BWL_DATA"; then
    rm -rf "${BWL_DATA%/}" 2>/dev/null || {
      u_log ERROR "rm -rf failed: $BWL_DATA"
      u_rc=1
    }
    if [ -d "$BWL_DATA" ]; then
      printf 'bwl uninstalled; backups NOT purged (%s)\n' "$BWL_DATA"
    else
      printf 'bwl uninstalled; backups purged\n'
    fi
  else
    u_log ERROR "refuse to purge unexpected data path: $BWL_DATA"
    u_rc=1
  fi
else
  u_log INFO "kept $BWL_DATA (backups, install snapshot record; use --purge or BWL_PURGE=1 to delete)"
  printf 'bwl uninstalled; backups kept at %s/backups\n' "$BWL_DATA"
fi

if [ "$u_restore_rc" -ne 0 ]; then
  u_rc=1
fi
exit $u_rc
