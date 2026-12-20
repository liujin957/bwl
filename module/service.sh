#!/system/bin/sh
# bwl service.sh
# 归属：persist。开机流程：等 boot_completed → 原始快照 → 完整性自检 → inotifyd 只读监听 → 有一次开机收敛。
#
# 硬约束（违反即任务失败）：
#   - 不改 SELinux 状态、不加载策略；不改系统文件的属主与权限；
#   - 不改系统属性、不写 settings；不碰 /sys /proc /dev /build.prop / /data/misc/adb；
#   - 不对系统文件做原地编辑替换、mv 覆盖、cp 覆盖、touch 新建；修复只用 `cat buf > file` 原地写；
#   - 无轮询（除开机等 boot_completed）、无唤醒锁；
#   - safe-mode 置位时全部停写。
# 只写：/data/adb/bwl/** 与 /data/adb/modules/bwl/**。
#
# 角色（由环境变量 BWL_ROLE 决定）：
#   空/main  开机主流程
#   event    inotifyd 事件回调（`PROG <WATCHED_PATH> <EVENTS> [FILENAME]`），debounce 后调 bwl apply
#   worker   debounce worker（空闲即退出，不常驻）
#   lowfreq  P1 熄屏低频兜底（默认关闭，仅 BWL_LOWFREQ=1 显式开启）

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=/data/adb/modules/bwl
BWL_MODULE=${BWL_MODULE:-$MODDIR}
BWL_DATA=${BWL_DATA:-/data/adb/bwl}
export BWL_MODULE BWL_DATA

BWL_ROLE=${BWL_ROLE:-main}
BWL_SVC_LOG="$BWL_DATA/log/bwl.log"

# ---------- 日志（只写自己的目录） ----------

bwl_svc_log() {
  _sl_lvl=${1:-INFO}
  [ "$#" -gt 0 ] && shift
  mkdir -p "$BWL_DATA/log" 2>/dev/null
  printf '%s %s service[%s] %s\n' \
    "$(date +%s 2>/dev/null)" "$_sl_lvl" "$BWL_ROLE" "$*" \
    >>"$BWL_SVC_LOG" 2>/dev/null
  return 0
}

# ---------- 加载库（common.sh 归 engine-read；cmd-watch.sh / safe-mode 归 persist） ----------

if [ -f "$BWL_MODULE/lib/common.sh" ]; then
  . "$BWL_MODULE/lib/common.sh"
fi
if [ -f "$BWL_MODULE/lib/cmd-watch.sh" ]; then
  . "$BWL_MODULE/lib/cmd-watch.sh"
fi
if [ -f "$BWL_MODULE/safe-mode/lib.sh" ]; then
  . "$BWL_MODULE/safe-mode/lib.sh"
fi

if ! command -v bwl_safe_mode_active >/dev/null 2>&1; then
  bwl_safe_mode_active() {
    [ -f "$BWL_DATA/state/safe-mode" ] && return 0
    [ -e "$BWL_MODULE/safe-mode/ON" ] && return 0
    [ -e "$BWL_MODULE/disable" ] && return 0
    return 1
  }
  bwl_safe_mode_reason() { printf 'safe-mode\n'; }
fi

# 角色分发前先读配置：lowfreq 分支要用 BWL_LOWFREQ_INTERVAL。
if command -v bwl_watch_load_config >/dev/null 2>&1; then
  bwl_watch_load_config
fi

# ================= 事件 / worker / 低频 角色 =================

case "$BWL_ROLE" in
  event)
    if command -v bwl_watch_event_main >/dev/null 2>&1; then
      bwl_watch_event_main "$@"
      exit $?
    fi
    exit 0
    ;;
  worker)
    if command -v bwl_watch_worker_main >/dev/null 2>&1; then
      bwl_watch_worker_main
      exit $?
    fi
    exit 0
    ;;
  lowfreq)
    if command -v bwl_watch_lowfreq_main >/dev/null 2>&1; then
      bwl_watch_lowfreq_main
      exit $?
    fi
    exit 0
    ;;
esac

# ================= 主流程 =================

# ---- 只读小工具 ----

bwl_svc_sha() {
  _sh_s=$(sha256sum <"$1" 2>/dev/null) || return 1
  _sh_s=${_sh_s%% *}
  [ "${#_sh_s}" -eq 64 ] || return 1
  printf '%s\n' "$_sh_s"
}

# inode|user|group|mode|selinux|size（只读；格式与 lib/inplace.sh 的 _bwl_meta 一致）
bwl_svc_meta() {
  _mt_st=$(stat -c '%i|%U|%G|%a' "$1" 2>/dev/null)
  case "$_mt_st" in
    *'|'*'|'*'|'*) ;;
    *) _mt_st=$(stat -c '%i|%u|%g|%a' "$1" 2>/dev/null) ;;
  esac
  _mt_lab=$(ls -Zd "$1" 2>/dev/null | awk 'NR==1{print $1}')
  case "$_mt_lab" in
    *:*) ;;
    *) _mt_lab=$(stat -c '%C' "$1" 2>/dev/null) ;;
  esac
  case "$_mt_lab" in
    *:*) ;;
    *) _mt_lab="-" ;;
  esac
  _mt_sz=$(stat -c '%s' "$1" 2>/dev/null)
  printf '%s|%s|%s\n' "$_mt_st" "$_mt_lab" "$_mt_sz"
}

# 半写判定（只读）：
#   空文件 → 半写；或文件尾不是根元素的闭合标签 `</root>` → 半写。
#   不做尖括号计数：多行属性与注释会让 < / > 数量天然不等（fixture 10 即如此）。
bwl_svc_halfwritten() {
  _hw_f=$1
  [ -f "$_hw_f" ] || return 1
  [ -s "$_hw_f" ] || return 0
  _hw_head=$(head -c 400 "$_hw_f" 2>/dev/null | tr '\n' ' ')
  _hw_root=$(printf '%s' "$_hw_head" | sed -n 's/^<?xml[^>]*>[[:space:]]*<\([A-Za-z_][A-Za-z0-9_.:-]*\).*/\1/p' | head -n 1)
  if [ -z "$_hw_root" ]; then
    # 没有 XML 声明：取第一个元素名（注释 <!-- 不会匹配，'!' 不在首字符集合里）
    _hw_root=$(printf '%s' "$_hw_head" | sed -n 's/^[[:space:]]*<\([A-Za-z_][A-Za-z0-9_.:-]*\).*/\1/p' | head -n 1)
  fi
  _hw_tail=$(tail -c 200 "$_hw_f" 2>/dev/null | tr -d '[:space:]')
  case "$_hw_tail" in
    *'>') : ;;
    *) return 0 ;;
  esac
  if [ -n "$_hw_root" ]; then
    case "$_hw_tail" in
      *"</$_hw_root>") return 1 ;;
      *) return 0 ;;
    esac
  fi
  return 1
}

# invalid 层（CONTRACT §3：只读诊断，本工具永不写）：
# 02-doze_wl_invalid.xml（离线副本）与 /data/system/doze_wl_invalid.xml（真机）永不进入修复/原地回写。
bwl_svc_invalid_path() {
  case "${1:-}" in
    /data/system/doze_wl_invalid.xml) return 0 ;;
  esac
  case "${1:-}" in
    */02-doze_wl_invalid.xml|02-doze_wl_invalid.xml) return 0 ;;
  esac
  return 1
}

# ---- 目标文件清单（只读；rompreset 永不写，不进快照；invalid 只读诊断，不进 targets） ----

bwl_svc_targets() {
  if command -v bwl_layer_path >/dev/null 2>&1; then
    for _t_id in doze optstatus allowprohibit oplusdoze startnotify startup; do
      bwl_layer_path "$_t_id" 2>/dev/null
    done
    return 0
  fi
  if [ -n "${BWL_FIXTURES:-}" ]; then
    for _t_f in 01-deviceidle.xml 03-power_consum_opt_status.xml \
                04-allow_prohibit_app.xml 05-doze_wl_local.xml 06-not_restrict.xml \
                07-startinfo_white.xml 08-notify_whitelist.xml 09-startup_manager.xml \
                10-sys_elsa_config_list.xml; do
      printf '%s/%s\n' "${BWL_FIXTURES%/}" "$_t_f"
    done
    return 0
  fi
  printf '%s\n' \
    /data/system/deviceidle.xml \
    /data/oplus/os/battery/power_consum_opt_status.xml \
    /data/oplus/os/battery/allow_prohibit_app.xml \
    /data/oplus/os/battery/doze_wl_local.xml \
    /data/oplus/os/battery/not_restrict.xml \
    /data/oplus/os/battery/startinfo_white.xml \
    /data/oplus/os/battery/notify_whitelist.xml \
    /data/oplus/os/startup/startup_manager.xml \
    /data/oplus/os/bpm/sys_elsa_config_list.xml
}

# ---- (a) 首次安装原始快照：只读复制 + manifest ----
# manifest 格式与 lib/inplace.sh 完全一致（read.sh 的 bwl_touched_state / cmd-restore 都认）：
#   # path|copy|sha256|inode|user|group|mode|selinux|size|ts
#   <path>|files/<去掉前导 / 的路径>|<sha256>|<inode|user|group|mode|selinux|size>|<ts>

bwl_svc_snapshot_orig() {
  _so_dir="$BWL_DATA/backups/orig"
  if [ -f "$_so_dir/manifest.tsv" ]; then
    return 0
  fi
  if [ "${BWL_DRY_RUN:-0}" = "1" ]; then
    bwl_svc_log INFO "dry-run: would create backups/orig snapshot"
    return 0
  fi
  bwl_svc_log INFO "creating original snapshot in backups/orig"
  _so_tmp="$BWL_DATA/backups/orig.partial"
  rm -rf "$_so_tmp" 2>/dev/null
  mkdir -p "$_so_tmp" 2>/dev/null || {
    bwl_svc_log ERROR "cannot mkdir $_so_tmp"
    return 1
  }
  _so_ts=$(date +%s 2>/dev/null)
  case "$_so_ts" in ''|*[!0-9]*) _so_ts=0 ;; esac
  printf '# path|copy|sha256|inode|user|group|mode|selinux|size|ts\n' >"$_so_tmp/manifest.tsv" 2>/dev/null || {
    bwl_svc_log ERROR "cannot write manifest in $_so_tmp"
    rm -rf "$_so_tmp" 2>/dev/null
    return 1
  }
  _so_n=0
  bwl_svc_targets >"$BWL_DATA/queue/.snap.$$" 2>/dev/null
  while read -r _so_f; do
    [ -n "$_so_f" ] || continue
    if [ ! -f "$_so_f" ]; then
      bwl_svc_log WARN "snapshot skip (missing): $_so_f"
      continue
    fi
    _so_rel="files/${_so_f#/}"
    _so_dst="$_so_tmp/$_so_rel"
    mkdir -p "${_so_dst%/*}" 2>/dev/null
    if ! ( umask 077; cat "$_so_f" >"$_so_dst" ) 2>/dev/null; then
      bwl_svc_log ERROR "snapshot copy failed: $_so_f"
      rm -f "$_so_dst" 2>/dev/null
      continue
    fi
    _so_sha=$(bwl_svc_sha "$_so_f")
    _so_sha2=$(bwl_svc_sha "$_so_dst")
    if [ -z "$_so_sha" ] || [ "$_so_sha" != "$_so_sha2" ]; then
      bwl_svc_log ERROR "snapshot verify failed: $_so_f"
      rm -f "$_so_dst" 2>/dev/null
      continue
    fi
    _so_meta=$(bwl_svc_meta "$_so_f")
    printf '%s|%s|%s|%s|%s\n' "$_so_f" "$_so_rel" "$_so_sha" "$_so_meta" "$_so_ts" \
      >>"$_so_tmp/manifest.tsv" 2>/dev/null
    _so_n=$((_so_n + 1))
  done <"$BWL_DATA/queue/.snap.$$"
  rm -f "$BWL_DATA/queue/.snap.$$" 2>/dev/null

  if [ "$_so_n" -eq 0 ]; then
    bwl_svc_log ERROR "snapshot produced no entries; backups/orig not created"
    rm -rf "$_so_tmp" 2>/dev/null
    return 1
  fi
  rm -rf "$_so_dir" 2>/dev/null
  mv "$_so_tmp" "$_so_dir" 2>/dev/null || {
    bwl_svc_log ERROR "cannot finalize backups/orig"
    return 1
  }
  sync 2>/dev/null
  bwl_svc_log INFO "original snapshot ready: $_so_n files"
  return 0
}

# ---- (b) 完整性自检：发现半写文件，用最近备份原地修复 ----

# 找该文件的可用备份：backups/<ts>/ 按时间倒序，orig 兜底；副本本身必须结构完整。
# 输出 "<id> <copy_path>"，找不到返回 1。
bwl_svc_find_backup() {
  _fb_f=$1
  _fb_ids=$(ls -1 "$BWL_DATA/backups" 2>/dev/null | sort -rn 2>/dev/null)
  for _fb_id in $_fb_ids orig; do
    case "$_fb_id" in
      ''|orig.partial|broken-*) continue ;;
    esac
    _fb_man="$BWL_DATA/backups/$_fb_id/manifest.tsv"
    [ -f "$_fb_man" ] || continue
    _fb_line=$(grep -F -e "$_fb_f|" "$_fb_man" 2>/dev/null | grep -v '^#' | tail -n 1)
    [ -n "$_fb_line" ] || continue
    # mksh R59（Android /system/bin/sh）把参数展开里未加引号的竖线当管道结束符：
    # 不裁剪前缀、或整串变空，只有给竖线加引号才正确（dash 下两种写法都对，属于假绿）。
    # 必须写成 ${_fb_line#*"|"} / ${_fb_rel%%"|"*}（# = 去掉最短前缀，%% = 去掉最长后缀，语义不变）。
    _fb_rel=${_fb_line#*"|"}
    _fb_rel=${_fb_rel%%"|"*}
    case "$_fb_rel" in
      files/*) ;;
      *) continue ;;
    esac
    _fb_copy="$BWL_DATA/backups/$_fb_id/$_fb_rel"
    [ -f "$_fb_copy" ] || continue
    if bwl_svc_halfwritten "$_fb_copy"; then
      continue
    fi
    printf '%s %s\n' "$_fb_id" "$_fb_copy"
    return 0
  done
  return 1
}

bwl_svc_repair() {
  _rp_f=$1
  if bwl_svc_invalid_path "$_rp_f"; then
    bwl_svc_log WARN "refuse to repair invalid layer (read-only diagnostic, never rewritten): $_rp_f"
    return 1
  fi
  if [ "${BWL_DRY_RUN:-0}" = "1" ]; then
    bwl_svc_log INFO "dry-run: would repair $_rp_f from latest backup"
    return 0
  fi
  _rp_hit=$(bwl_svc_find_backup "$_rp_f")
  if [ -z "$_rp_hit" ]; then
    bwl_svc_log ERROR "half-written file $_rp_f but no usable backup; left untouched"
    return 1
  fi
  _rp_id=${_rp_hit%% *}
  _rp_copy=${_rp_hit#* }

  # 留存现场（只写自己的目录）
  _rp_keep="$BWL_DATA/backups/broken-$(date +%s 2>/dev/null)"
  mkdir -p "$_rp_keep" 2>/dev/null
  ( umask 077; cat "$_rp_f" >"$_rp_keep/${_rp_f##*/}" ) 2>/dev/null

  _rp_before=$(bwl_svc_sha "$_rp_f")
  _rp_want=$(bwl_svc_sha "$_rp_copy")
  if command -v bwl_meta_stash >/dev/null 2>&1; then
    bwl_meta_stash "$_rp_f"
  fi

  # 优先用 lib/inplace.sh 的原地回写（engine-write 拥有）；它不在时退到同样的 cat > 原地写。
  _rp_ok=1
  if command -v inplace_restore >/dev/null 2>&1; then
    if inplace_restore "$_rp_id" "$_rp_f" >/dev/null 2>&1; then
      _rp_ok=0
    else
      bwl_svc_log WARN "inplace_restore $_rp_id failed; falling back to in-place write"
    fi
  fi
  if [ "$_rp_ok" != 0 ]; then
    if ( cat "$_rp_copy" >"$_rp_f" ) 2>/dev/null; then
      sync 2>/dev/null
      _rp_ok=0
    else
      bwl_svc_log ERROR "in-place repair write failed: $_rp_f"
      return 1
    fi
  fi

  _rp_got=$(bwl_svc_sha "$_rp_f")
  if [ -n "$_rp_want" ] && [ "$_rp_want" != "$_rp_got" ]; then
    bwl_svc_log ERROR "repair verify mismatch for $_rp_f (want $_rp_want got $_rp_got)"
    return 1
  fi
  bwl_svc_log WARN "repaired half-written $_rp_f from backup $_rp_id (sha $_rp_before -> $_rp_got)"
  if command -v bwl_audit >/dev/null 2>&1; then
    bwl_audit "$_rp_f" "repair-from-backup:$_rp_id" "$_rp_before" "$_rp_got"
  fi
  return 0
}

bwl_svc_integrity_check() {
  _ic_bad=0
  _ic_n=0
  _ic_fix=0
  bwl_svc_targets >"$BWL_DATA/queue/.targets.$$" 2>/dev/null
  while read -r _ic_f; do
    [ -n "$_ic_f" ] || continue
    if bwl_svc_invalid_path "$_ic_f"; then
      bwl_svc_log INFO "skip read-only invalid layer: $_ic_f"
      continue
    fi
    _ic_n=$((_ic_n + 1))
    if [ ! -e "$_ic_f" ]; then
      bwl_svc_log ERROR "target missing: $_ic_f (not recreating: no new system file)"
      continue
    fi
    if bwl_svc_halfwritten "$_ic_f"; then
      _ic_bad=$((_ic_bad + 1))
      bwl_svc_log WARN "half-written file detected: $_ic_f"
      if bwl_svc_repair "$_ic_f"; then
        _ic_fix=$((_ic_fix + 1))
      fi
    fi
  done <"$BWL_DATA/queue/.targets.$$"
  rm -f "$BWL_DATA/queue/.targets.$$" 2>/dev/null
  bwl_svc_log INFO "integrity check done: $_ic_n targets, $_ic_bad half-written, $_ic_fix repaired"
  return 0
}

# ---- 开机等 boot_completed（唯一的等待循环，有上限，不是运行期轮询） ----

bwl_svc_wait_boot() {
  [ "${BWL_SKIP_BOOT_WAIT:-0}" = "1" ] && return 0
  if ! command -v getprop >/dev/null 2>&1; then
    return 0
  fi
  _wb_i=0
  while [ "$_wb_i" -lt 120 ]; do
    _wb_v=$(getprop sys.boot_completed 2>/dev/null)
    [ "$_wb_v" = "1" ] && return 0
    _wb_i=$((_wb_i + 1))
    sleep 5
  done
  bwl_svc_log WARN "boot_completed not seen after 600s; continuing anyway"
  return 0
}

# ---- 主流程 ----

umask 077
mkdir -p "$BWL_DATA/backups" "$BWL_DATA/state" "$BWL_DATA/log" "$BWL_DATA/queue" 2>/dev/null
bwl_svc_log INFO "service start (module=$BWL_MODULE data=$BWL_DATA)"

bwl_svc_wait_boot

# (d) safe-mode 置位：全部停写，不快照、不修复、不起守护。
if bwl_safe_mode_active; then
  bwl_svc_log WARN "safe-mode ON ($(bwl_safe_mode_reason 2>/dev/null)); all writes disabled, watcher not started"
  exit 0
fi

# (a) 原始快照
bwl_svc_snapshot_orig

# (b) 完整性自检 + 原地修复
bwl_svc_integrity_check

# (c) inotifyd 只读监听 + debounce 800ms → bwl apply
if command -v bwl_watch_start_daemon >/dev/null 2>&1; then
  bwl_watch_start_daemon
  _svc_rc=$?
  bwl_svc_log INFO "watcher start rc=$_svc_rc"
else
  bwl_svc_log ERROR "lib/cmd-watch.sh missing; watcher not started"
fi

# (d) 开机后一次收敛：覆盖 watcher 启动前系统已经改写的漂移。
# 处理整包目标（desired.json）和逐层目标（desired-layers.tsv）；两者都无时不做任何事。
if { [ -f "$BWL_DATA/state/desired.json" ] || [ -f "$BWL_DATA/state/desired-layers.tsv" ]; } && command -v bwl_apply_once >/dev/null 2>&1; then
  bwl_apply_once "boot"
fi

bwl_svc_log INFO "service done"
exit 0
