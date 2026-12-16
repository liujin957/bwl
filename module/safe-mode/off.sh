#!/system/bin/sh
# bwl safe-mode/off.sh —— 解除 safe-mode（只清数据目录里的开关）。
# 模块目录里的硬开关 safe-mode/ON 与 KernelSU 的 disable 需自行删除/取消。
# 解除后不会自动恢复写入：重启后 service.sh 会重新挂守护，或手动 bwl watch start。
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

bwl_safe_mode_set 0 || {
  printf 'safe-mode: failed to clear flag\n' >&2
  exit 1
}

if command -v bwl_log >/dev/null 2>&1; then
  bwl_log INFO "safe-mode OFF"
fi

if bwl_safe_mode_active; then
  printf 'safe-mode: still ON (%s)\n' "$(bwl_safe_mode_reason 2>/dev/null)"
  exit 1
fi

printf 'safe-mode: OFF\n'
exit 0
