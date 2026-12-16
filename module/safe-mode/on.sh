#!/system/bin/sh
# bwl safe-mode/on.sh —— 置位 safe-mode 并立刻停掉守护（之后一切系统写全部停止）。
# 用法：sh /data/adb/modules/bwl/safe-mode/on.sh [原因]
# 从 $0 推导模块根目录：本脚本在 <module>/safe-mode/ 下，直接取父目录。
case "$0" in
  */safe-mode/*.sh) MODDIR=${0%/safe-mode/*} ;;
  *) MODDIR=${0%/*} ;;
esac
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/bwl
BWL_MODULE=${BWL_MODULE:-$MODDIR}
BWL_DATA=${BWL_DATA:-/data/adb/bwl}
export BWL_MODULE BWL_DATA

. "$BWL_MODULE/safe-mode/lib.sh" 2>/dev/null
if [ -f "$BWL_MODULE/lib/cmd-watch.sh" ]; then
  . "$BWL_MODULE/lib/cmd-watch.sh"
fi

bwl_safe_mode_set 1 "${1:-manual}" || {
  printf 'safe-mode: failed to set flag\n' >&2
  exit 1
}

if command -v bwl_watch_cmd_stop >/dev/null 2>&1; then
  bwl_watch_cmd_stop 0 >/dev/null 2>&1
fi

if command -v bwl_log >/dev/null 2>&1; then
  bwl_log WARN "safe-mode ON (${1:-manual}); all writes disabled"
fi

printf 'safe-mode: ON (%s)\n' "$(bwl_safe_mode_reason 2>/dev/null)"
exit 0
