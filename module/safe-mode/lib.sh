#!/system/bin/sh
# bwl safe-mode/lib.sh
# 归属：persist。safe-mode 置位时：service.sh 全部停写（不快照、不修复、不启动守护），
# 事件处理器与低频兜底也一律不写系统状态。
# 判定来源（任一存在即置位）：
#   1) $BWL_DATA/state/safe-mode   —— 数据目录里的开关（跨模块升级保留）
#   2) $BWL_MODULE/safe-mode/ON    —— 模块目录里的硬开关（数据目录异常时也能用）
#   3) $BWL_MODULE/disable         —— KernelSU 标准禁用标记
# 本文件只定义函数，不做任何写操作；写操作只在 on.sh / off.sh 里。

bwl_safe_mode_flag() {
  printf '%s\n' "${BWL_DATA:-/data/adb/bwl}/state/safe-mode"
}

bwl_safe_mode_reason() {
  _sm_f=$(bwl_safe_mode_flag)
  if [ -f "$_sm_f" ]; then
    head -n 1 "$_sm_f" 2>/dev/null
    return 0
  fi
  if [ -e "${BWL_MODULE:-/data/adb/modules/bwl}/safe-mode/ON" ]; then
    printf 'module/safe-mode/ON\n'
    return 0
  fi
  if [ -e "${BWL_MODULE:-/data/adb/modules/bwl}/disable" ]; then
    printf 'module disable\n'
    return 0
  fi
  return 1
}

bwl_safe_mode_active() {
  bwl_safe_mode_reason >/dev/null 2>&1
}

bwl_safe_mode_set() {
  _sm_f=$(bwl_safe_mode_flag)
  case "${1:-}" in
    1)
      mkdir -p "${_sm_f%/*}" 2>/dev/null
      printf '%s\n' "${2:-manual}" >"$_sm_f" 2>/dev/null || return 1
      return 0
      ;;
    0)
      rm -f "$_sm_f" 2>/dev/null
      return 0
      ;;
    *)
      return 2
      ;;
  esac
}
