#!/system/bin/sh
# bwl post-fs-data.sh
# 归属：persist。只做一件事：建 $BWL_DATA 目录结构。
# 约束：不做任何系统写（不改 SELinux 状态、不改系统文件属主/权限、不改系统属性、不碰 /sys /proc /dev）。
#       只写自己的数据目录 /data/adb/bwl/**。

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/bwl
BWL_MODULE=${BWL_MODULE:-$MODDIR}
BWL_DATA=${BWL_DATA:-/data/adb/bwl}
export BWL_MODULE BWL_DATA

umask 077

mkdir -p "$BWL_DATA/backups/orig" \
         "$BWL_DATA/state" \
         "$BWL_DATA/log" \
         "$BWL_DATA/queue" 2>/dev/null

# 默认配置（仅在缺失时创建；只写自己的目录）。
# BWL_LOWFREQ=1 才会启用 P1 熄屏低频兜底（默认关闭）。
if [ ! -f "$BWL_DATA/state/config.env" ]; then
  printf 'BWL_LOWFREQ=0\n' >"$BWL_DATA/state/config.env" 2>/dev/null
fi

exit 0
