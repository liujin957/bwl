#!/system/bin/sh
# bwl safe-mode/status.sh —— 只读查询。置位返回 0，未置位返回 1。
# 从 $0 推导模块根目录：本脚本在 <module>/safe-mode/ 下，直接取父目录。
case "$0" in
  */safe-mode/*.sh) MODDIR=${0%/safe-mode/*} ;;
  *) MODDIR=${0%/*} ;;
esac
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/bwl
BWL_MODULE=${BWL_MODULE:-$MODDIR}
BWL_DATA=${BWL_DATA:-/data/adb/bwl}
export BWL_MODULE BWL_DATA

. "$BWL_MODULE/safe-mode/lib.sh" 2>/dev/null || {
  printf 'safe-mode: lib.sh missing\n' >&2
  exit 2
}

if bwl_safe_mode_active; then
  printf 'safe-mode: ON (%s)\n' "$(bwl_safe_mode_reason 2>/dev/null)"
  exit 0
fi

printf 'safe-mode: OFF\n'
exit 1
