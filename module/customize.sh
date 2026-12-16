#!/system/bin/sh
# bwl customize.sh —— KernelSU 安装时钩子
# 做的事（只写自己的数据目录，不改任何系统文件）：
#   1) 给模块脚本设可执行位；
#   2) 在 $BWL_DATA/install-backup 打一份「安装时」八层快照（10 个可写层文件，
#      不含 invalid 只读层与 rompreset 只读层）；
#   3) 卸载时 module/uninstall.sh 会用这份快照自动恢复。
# 快照失败则中止安装（宁可不装，也不装一个卸载时无法恢复的模块）。

MODDIR=${MODPATH:-${0%/*}}
[ -n "$MODDIR" ] || MODDIR=/data/adb/modules/bwl
BWL_MODULE=$MODDIR
BWL_DATA=${BWL_DATA:-/data/adb/bwl}
BWL_INSTALL_DIR=${BWL_INSTALL_DIR:-$BWL_DATA/install-backup}
export BWL_MODULE BWL_DATA BWL_INSTALL_DIR

bwl_ui() {
  if command -v ui_print >/dev/null 2>&1; then ui_print "$*"; else printf '%s\n' "$*"; fi
}
bwl_abort() {
  if command -v abort >/dev/null 2>&1; then abort "! $*"; fi
  printf 'bwl install: %s\n' "$*" >&2
  exit 1
}

# 1) 模块内脚本可执行位（只动模块目录里的文件）
chmod 0755 "$MODDIR/bin/bwl" "$MODDIR/bin/bwl-rs" "$MODDIR/bin/bwl-sh" "$MODDIR/service.sh" "$MODDIR/post-fs-data.sh" \
  "$MODDIR/uninstall.sh" "$MODDIR/customize.sh" "$MODDIR/lib"/*.sh \
  "$MODDIR/safe-mode"/*.sh 2>/dev/null

# 2) 安装时快照
if [ ! -f "$MODDIR/lib/cmd-install.sh" ]; then
  bwl_abort "lib/cmd-install.sh 缺失，无法打安装快照"
fi
. "$MODDIR/lib/cmd-install.sh" || bwl_abort "无法加载 lib/cmd-install.sh"
mkdir -p "$BWL_DATA" 2>/dev/null
if ! bwl_install_snapshot >/dev/null 2>&1; then
  bwl_abort "安装快照失败（$BWL_INSTALL_DIR）——未安装，避免卸载时无法恢复"
fi
if [ ! -f "$BWL_INSTALL_DIR/manifest.tsv" ]; then
  bwl_abort "安装快照未生成（$BWL_INSTALL_DIR/manifest.tsv）"
fi
_snap_n=$(grep -c -v '^#' "$BWL_INSTALL_DIR/manifest.tsv" 2>/dev/null)
bwl_ui "- bwl 安装快照已建立：$BWL_DATA/install-backup（$_snap_n 个文件）"
bwl_ui "- 卸载本模块时会自动按此快照恢复八层白名单文件"

# 3) 提示（不改系统状态）
if [ -f "$BWL_DATA/state/desired.json" ] || [ -f "$BWL_DATA/state/desired-layers.tsv" ]; then
  bwl_ui "- 注意：检测到旧的 desired 状态（整包或逐层目标），模块保留了你之前的期望状态"
fi
if [ -f "$BWL_DATA/state/safe-mode" ]; then
  bwl_ui "- 注意：safe-mode 处于置位状态（$BWL_DATA/state/safe-mode），重装后仍会停写；需要写入请先 bwl safe-mode off 或执行 safe-mode/off.sh"
fi
exit 0
