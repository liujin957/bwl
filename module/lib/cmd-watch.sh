#!/system/bin/sh
# bwl lib/cmd-watch.sh
# 归属：persist。提供 cmd_watch（start/stop/status）与 cmd_profile（list/show）。
# bin/bwl 按存在与否 source 本文件；service.sh 也 source 它复用守护逻辑。
#
# 硬约束：
#   - 纯 toybox sh：不用 bash 数组 / [[ ]] / declare / 进程替换，不做流式原地编辑；
#   - 无轮询、无唤醒锁：事件驱动（inotifyd），debounce 800ms，worker 空闲即退出；
#   - safe-mode 置位时全部停写（start 拒绝、apply 跳过、status 不回写）；
#   - 绝不改 SELinux 状态、不改系统文件属主/权限、不改系统属性、不碰 /sys /proc /dev；
#   - 本文件只写 $BWL_DATA/**（state/ queue/ log/），绝不写任何系统路径；
#   - 不定义、不重定义 common.sh 的任何函数（bwl_log / bwl_audit / bwl_layer_path /
#     bwl_pkg_in_layer / bwl_meta_stash 等），只用它们；新函数一律 bwl_watch_ / bwl_profile_ 前缀。
#
# 本文件只定义函数与常量，source 时无任何副作用。

BWL_WATCH_DEBOUNCE="0.8"
BWL_WATCH_MAX_ROUNDS=600
BWL_WATCH_REARM_MAX=5
BWL_WATCH_REARM_WINDOW=600

# ---------- 依赖（common.sh / safe-mode） ----------

if ! command -v bwl_log >/dev/null 2>&1; then
  if [ -f "${BWL_MODULE:-/data/adb/modules/bwl}/lib/common.sh" ]; then
    . "${BWL_MODULE:-/data/adb/modules/bwl}/lib/common.sh"
  fi
fi

if ! command -v bwl_safe_mode_active >/dev/null 2>&1; then
  if [ -f "${BWL_MODULE:-/data/adb/modules/bwl}/safe-mode/lib.sh" ]; then
    . "${BWL_MODULE:-/data/adb/modules/bwl}/safe-mode/lib.sh"
  fi
fi
if ! command -v bwl_safe_mode_active >/dev/null 2>&1; then
  bwl_safe_mode_active() {
    [ -f "${BWL_DATA:-/data/adb/bwl}/state/safe-mode" ] && return 0
    [ -e "${BWL_MODULE:-/data/adb/modules/bwl}/safe-mode/ON" ] && return 0
    [ -e "${BWL_MODULE:-/data/adb/modules/bwl}/disable" ] && return 0
    return 1
  }
  bwl_safe_mode_reason() { printf 'safe-mode\n'; }
fi

# 日志：优先 common.sh 的 bwl_log；它不在时退到同格式的私有追加（仍只写 $BWL_DATA/log）。
bwl_watch_log() {
  if command -v bwl_log >/dev/null 2>&1; then
    bwl_log "$@"
    return 0
  fi
  [ "${BWL_READONLY:-0}" = "1" ] && return 0
  [ "${BWL_DRY_RUN:-0}" = "1" ] && return 0
  _wl_lvl=${1:-INFO}
  [ "$#" -gt 0 ] && shift
  _wl_d="${BWL_DATA:-/data/adb/bwl}"
  mkdir -p "$_wl_d/log" 2>/dev/null
  printf '%s %s %s\n' "$(date +%s 2>/dev/null)" "$_wl_lvl" "$*" >>"$_wl_d/log/bwl.log" 2>/dev/null
  return 0
}

# ---------- 小工具 ----------

bwl_watch_now() {
  case "${BWL_NOW:-}" in
    ''|*[!0-9]*) date +%s 2>/dev/null || printf '0\n' ;;
    *) printf '%s\n' "$BWL_NOW" ;;
  esac
}

# 0.8 这样的小数秒在个别 busybox 上不支持：失败就退到 1 秒。
bwl_watch_sleep() {
  sleep "$1" 2>/dev/null || sleep 1
}

bwl_watch_data() { printf '%s\n' "${BWL_DATA:-/data/adb/bwl}"; }
bwl_watch_module() { printf '%s\n' "${BWL_MODULE:-/data/adb/modules/bwl}"; }
bwl_watch_queue() { printf '%s\n' "${BWL_DATA:-/data/adb/bwl}/queue"; }
bwl_watch_dir() { printf '%s\n' "${BWL_WATCH_DIR:-/data/oplus/os/battery}"; }
bwl_watch_file() { printf '%s\n' "${BWL_WATCH_FILE:-/data/system/deviceidle.xml}"; }
bwl_watch_self() { printf '%s/service.sh\n' "$(bwl_watch_module)"; }

bwl_watch_ro() {
  [ "${BWL_READONLY:-0}" = "1" ] && return 0
  [ "${BWL_DRY_RUN:-0}" = "1" ] && return 0
  return 1
}

# 只认 BWL_LOWFREQ / BWL_LOWFREQ_INTERVAL 两行，不 source 任意内容。
bwl_watch_load_config() {
  _lc_f="$(bwl_watch_data)/state/config.env"
  [ -f "$_lc_f" ] || return 0
  while read -r _lc_l; do
    case "$_lc_l" in
      BWL_LOWFREQ=*)
        _lc_v=${_lc_l#BWL_LOWFREQ=}
        case "$_lc_v" in 0|1) BWL_LOWFREQ=$_lc_v ;; esac
        ;;
      BWL_LOWFREQ_INTERVAL=*)
        _lc_v=${_lc_l#BWL_LOWFREQ_INTERVAL=}
        case "$_lc_v" in ''|*[!0-9]*) ;; *) BWL_LOWFREQ_INTERVAL=$_lc_v ;; esac
        ;;
    esac
  done <"$_lc_f"
  return 0
}

# 解析 bwl 可执行文件；找不到返回 1（调用方跳过并记日志）。
bwl_watch_bin() {
  if [ -n "${BWL_BIN:-}" ] && [ -x "$BWL_BIN" ]; then
    printf '%s\n' "$BWL_BIN"
    return 0
  fi
  _bb_m="$(bwl_watch_module)/bin/bwl"
  if [ -x "$_bb_m" ]; then
    printf '%s\n' "$_bb_m"
    return 0
  fi
  _bb_p=$(command -v bwl 2>/dev/null)
  if [ -n "$_bb_p" ]; then
    printf '%s\n' "$_bb_p"
    return 0
  fi
  return 1
}

# 只认这些文件的事件；目录里其它文件（如 .tmp）不触发 apply。
# 真机文件名 + 离线 fixture 文件名（01-…10-）都认，方便在副本上验证事件链路。
bwl_watch_interesting_file() {
  case "${1##*/}" in
    power_consum_opt_status.xml|allow_prohibit_app.xml|doze_wl_local.xml) return 0 ;;
    not_restrict.xml|startinfo_white.xml|notify_whitelist.xml) return 0 ;;
    deviceidle.xml|doze_wl_invalid.xml) return 0 ;;
    01-deviceidle.xml|02-doze_wl_invalid.xml|03-power_consum_opt_status.xml) return 0 ;;
    04-allow_prohibit_app.xml|05-doze_wl_local.xml|06-not_restrict.xml) return 0 ;;
    07-startinfo_white.xml|08-notify_whitelist.xml|09-startup_manager.xml) return 0 ;;
    10-sys_elsa_config_list.xml) return 0 ;;
  esac
  return 1
}

# pid 是否活着，且 cmdline 里含期望标记（只杀自己起的进程）。
bwl_watch_pid_alive() {
  _pa_p=${1:-0}
  _pa_tok=${2:-}
  case "$_pa_p" in ''|*[!0-9]*|0) return 1 ;; esac
  kill -0 "$_pa_p" 2>/dev/null || return 1
  if [ -n "$_pa_tok" ] && [ -r "/proc/$_pa_p/cmdline" ]; then
    tr '\0' ' ' <"/proc/$_pa_p/cmdline" 2>/dev/null | grep -q "$_pa_tok" || return 1
  fi
  return 0
}

bwl_watch_kill_pid() {
  _kp_p=${1:-0}
  _kp_tok=${2:-}
  case "$_kp_p" in ''|*[!0-9]*|0) return 1 ;; esac
  if bwl_watch_pid_alive "$_kp_p" "$_kp_tok"; then
    kill "$_kp_p" 2>/dev/null
    bwl_watch_sleep 0.3
    if bwl_watch_pid_alive "$_kp_p" "$_kp_tok"; then
      kill -9 "$_kp_p" 2>/dev/null
    fi
    return 0
  fi
  return 1
}

# ---------- watcher.json（严格三键，read.sh 的 bwl_watcher_state 可直接读） ----------

bwl_watch_state_file() { printf '%s/state/watcher.json\n' "$(bwl_watch_data)"; }

bwl_watch_state_write() {
  bwl_watch_ro && return 0
  _sw_r=$1
  _sw_m=$2
  _sw_p=${3:-0}
  case "$_sw_p" in ''|*[!0-9]*) _sw_p=0 ;; esac
  case "$_sw_m" in none|inotify|lowfreq) ;; *) _sw_m=none ;; esac
  case "$_sw_r" in true|false) ;; *) _sw_r=false ;; esac
  _sw_f="$(bwl_watch_state_file)"
  mkdir -p "${_sw_f%/*}" 2>/dev/null
  printf '{"running": %s, "mode": "%s", "pid": %s}\n' "$_sw_r" "$_sw_m" "$_sw_p" \
    >"$_sw_f.tmp" 2>/dev/null || return 1
  mv -f "$_sw_f.tmp" "$_sw_f" 2>/dev/null
}

# 打印 "running mode pid"
bwl_watch_state_read() {
  _sr_f="$(bwl_watch_state_file)"
  _sr_r=false
  _sr_m=none
  _sr_p=0
  if [ -f "$_sr_f" ]; then
    _sr_t=$(tr ',' '\n' <"$_sr_f" 2>/dev/null)
    _sr_v=$(printf '%s\n' "$_sr_t" | grep '"running"' | tr -d '[:space:]"{}' | sed -n 's/^running://p' | head -n 1)
    case "$_sr_v" in true|false) _sr_r=$_sr_v ;; esac
    _sr_v=$(printf '%s\n' "$_sr_t" | grep '"mode"' | tr -d '[:space:]"{}' | sed -n 's/^mode://p' | head -n 1)
    case "$_sr_v" in none|inotify|lowfreq) _sr_m=$_sr_v ;; esac
    _sr_v=$(printf '%s\n' "$_sr_t" | grep '"pid"' | tr -d '[:space:]"{}' | sed -n 's/^pid://p' | head -n 1)
    case "$_sr_v" in ''|*[!0-9]*) _sr_p=0 ;; *) _sr_p=$_sr_v ;; esac
  fi
  printf '%s %s %s\n' "$_sr_r" "$_sr_m" "$_sr_p"
}

# 读状态并核对进程是否真的活着；返回值仍是 "running mode pid"
bwl_watch_refresh() {
  _rf_out=$(bwl_watch_state_read)
  _rf_r=$(printf '%s\n' "$_rf_out" | awk '{print $1}')
  _rf_m=$(printf '%s\n' "$_rf_out" | awk '{print $2}')
  _rf_p=$(printf '%s\n' "$_rf_out" | awk '{print $3}')
  if [ "$_rf_r" = true ]; then
    case "$_rf_m" in
      inotify) bwl_watch_pid_alive "$_rf_p" inotifyd || { _rf_r=false; _rf_m=none; _rf_p=0; } ;;
      lowfreq) bwl_watch_pid_alive "$_rf_p" service.sh || { _rf_r=false; _rf_m=none; _rf_p=0; } ;;
      *) _rf_r=false; _rf_m=none; _rf_p=0 ;;
    esac
  else
    _rf_m=none
    _rf_p=0
  fi
  printf '%s %s %s\n' "$_rf_r" "$_rf_m" "$_rf_p"
}

bwl_watch_print_state() {
  printf '{"running": %s, "mode": "%s", "pid": %s}\n' "$1" "$2" "$3"
}

# ---------- apply（只纠正漂移包；bwl 不存在则跳过并记日志） ----------

# 守护调用 apply 时必须能写：显式 BWL_READONLY=0（common.sh 的写函数在该变量为 1 时是 no-op）。
bwl_apply_once() {
  _ao_r=${1:-event}
  if bwl_safe_mode_active; then
    bwl_watch_log INFO "safe-mode ON; skip apply ($_ao_r)"
    return 0
  fi
  if [ -f "$(bwl_watch_queue)/stop" ]; then
    bwl_watch_log INFO "watcher stopped; skip apply ($_ao_r)"
    return 0
  fi
  _ao_bin=$(bwl_watch_bin)
  if [ -z "$_ao_bin" ]; then
    bwl_watch_log WARN "bwl not found; skip apply ($_ao_r)"
    return 0
  fi
  bwl_watch_log INFO "apply ($_ao_r) via $_ao_bin"
  BWL_READONLY=0 "$_ao_bin" apply >>"$(bwl_watch_data)/log/bwl.log" 2>&1
  _ao_rc=$?
  bwl_watch_log INFO "apply ($_ao_r) rc=$_ao_rc"
  return 0
}

# ---------- inotifyd 事件 → debounce → apply ----------

# toybox inotifyd 实际调用：PROG EVENTS FILE [DIRFILE]（BWL_ROLE=event）。
#   $1=EVENTS  $2=被监听路径（目录 watch 时是目录，文件 watch 时是文件）
#   $3=目录内文件名（仅目录 watch 有；文件 watch 没有 $3，被改文件即 $2）
# 本函数只做三件事：过滤事件、置 dirty、必要时起一个 worker；立刻返回，不阻塞 inotifyd。
# EVENTS 可能是 toybox 字母（c/w/n/D/M/u/o/x...）或事件名（modify,close_write,...）；
# 逐字符/逐 token 严格校验，非法事件直接忽略（不置 dirty、不 rearm）。
# 只有 watch 本身丢失的事件才置 rearm：字母 D/M/u/o/x；名字 delete_self/move_self/
# ignored/unmount/overflow。正常 c/w/n 只置 dirty。
bwl_watch_event_main() {
  _ev_ev=${1:-}
  _ev_path=${2:-}
  _ev_fn=${3:-}
  _ev_q="$(bwl_watch_queue)"
  [ -d "$_ev_q" ] || mkdir -p "$_ev_q" 2>/dev/null
  [ -f "$_ev_q/stop" ] && return 0
  [ -n "$_ev_ev" ] || return 0

  _ev_rearm=0
  if [ -z "$_ev_ev" ]; then
    return 0
  fi
  # 文件 watch（无 $3）：用被监听文件的 basename 做文件名过滤
  if [ -z "$_ev_fn" ]; then
    _ev_fn="${_ev_path##*/}"
  fi

  # 先按 toybox 字母事件校验：只允许 help 里列出的字母
  case "$_ev_ev" in
    *[!cewDMuoxmydn]*)
      # 不是纯字母事件，按事件名列表校验
      case "$_ev_ev" in
        ,*|*,|*,,*) return 0 ;;
      esac
      _ev_ok=1
      _ev_ifs=$IFS
      IFS=','
      for _ev_tok in $_ev_ev; do
        case "$_ev_tok" in
          attrib|close_write|create|delete|delete_self|modify|move|move_self|moved_from|moved_to|unmount|overflow|ignored) : ;;
          *) _ev_ok=0; break ;;
        esac
        case "$_ev_tok" in
          delete_self|move_self|ignored|unmount|overflow) _ev_rearm=1 ;;
        esac
      done
      IFS=$_ev_ifs
      [ "$_ev_ok" = 1 ] || return 0
      ;;
    *)
      case "$_ev_ev" in
        *[DMuox]*) _ev_rearm=1 ;;
      esac
      ;;
  esac

  # watch 丢失（原子替换 / 被删 / 队列溢出 / unwatchable）→ 请求重新挂载
  [ "$_ev_rearm" = 1 ] && : >"$_ev_q/rearm" 2>/dev/null

  if [ -n "$_ev_fn" ] && ! bwl_watch_interesting_file "$_ev_fn"; then
    return 0
  fi

  : >"$_ev_q/dirty" 2>/dev/null || return 0

  _ev_new=0
  if mkdir "$_ev_q/lock" 2>/dev/null; then
    _ev_new=1
  else
    # 已有锁：worker 还活着就交给它；worker 已死就接管（mv 抢锁，避免两个 handler 同时接管）
    _ev_lp=$(cat "$_ev_q/lock/pid" 2>/dev/null)
    case "$_ev_lp" in ''|*[!0-9]*) _ev_lp=0 ;; esac
    if [ "$_ev_lp" = 0 ] || ! kill -0 "$_ev_lp" 2>/dev/null; then
      if mv "$_ev_q/lock" "$_ev_q/lock.stale.$$" 2>/dev/null; then
        rm -rf "$_ev_q/lock.stale.$$" 2>/dev/null
        mkdir "$_ev_q/lock" 2>/dev/null && _ev_new=1
      fi
    fi
  fi
  [ "$_ev_new" = 1 ] || return 0

  BWL_ROLE=worker BWL_MODULE="$(bwl_watch_module)" BWL_DATA="$(bwl_watch_data)" \
    BWL_FIXTURES="${BWL_FIXTURES:-}" \
    sh "$(bwl_watch_self)" </dev/null >/dev/null 2>&1 &
  _ev_wp=$!
  printf '%s\n' "$_ev_wp" >"$_ev_q/lock/pid" 2>/dev/null
  return 0
}

# worker：sleep 800ms → 有 dirty 才 apply → 空闲即退出（不常驻、不持唤醒锁）。
bwl_watch_worker_main() {
  _wk_q="$(bwl_watch_queue)"
  _wk_i=0
  while [ "$_wk_i" -lt "$BWL_WATCH_MAX_ROUNDS" ]; do
    _wk_i=$((_wk_i + 1))
    bwl_watch_sleep "$BWL_WATCH_DEBOUNCE"
    [ -f "$_wk_q/stop" ] && break
    if [ -f "$_wk_q/dirty" ]; then
      rm -f "$_wk_q/dirty" 2>/dev/null
      bwl_apply_once "inotify"
    fi
    if [ -f "$_wk_q/rearm" ]; then
      rm -f "$_wk_q/rearm" 2>/dev/null
      bwl_watch_rearm
    fi
    if [ -f "$_wk_q/dirty" ] || [ -f "$_wk_q/rearm" ]; then
      continue
    fi
    # 空闲：先放锁，再复查，解锁瞬间来的事件不会丢
    _wk_lp=$(cat "$_wk_q/lock/pid" 2>/dev/null)
    if [ "$_wk_lp" = "$$" ]; then
      rm -rf "$_wk_q/lock" 2>/dev/null
    fi
    if [ -f "$_wk_q/dirty" ] || [ -f "$_wk_q/rearm" ]; then
      if mkdir "$_wk_q/lock" 2>/dev/null; then
        printf '%s\n' "$$" >"$_wk_q/lock/pid" 2>/dev/null
        continue
      fi
    fi
    return 0
  done
  bwl_watch_log WARN "worker exit (stopped or round cap); releasing lock"
  _wk_lp=$(cat "$_wk_q/lock/pid" 2>/dev/null)
  if [ "$_wk_lp" = "$$" ]; then
    rm -rf "$_wk_q/lock" 2>/dev/null
  fi
  return 0
}

# ---------- 起停 ----------

# 只起 inotifyd；成功时把 pid 写进 state/watch-inotifyd.pid 并回显 pid。
# 掩码按 toybox 事件名 → busybox 字母 → 不带掩码 依次尝试：
# 语法不被接受时 inotifyd 会立刻退出，这里每次都核对进程是否真的活着。
bwl_watch_spawn_inotifyd() {
  _si_d="$(bwl_watch_data)"
  _si_self="$(bwl_watch_self)"
  if [ ! -f "$_si_self" ]; then
    bwl_watch_log ERROR "handler $_si_self missing; watcher not started"
    return 1
  fi
  if ! command -v inotifyd >/dev/null 2>&1; then
    bwl_watch_log WARN "inotifyd not found; watcher disabled (no polling fallback unless BWL_LOWFREQ=1)"
    return 1
  fi
  _si_have=0
  for _si_t in "$(bwl_watch_dir)" "$(bwl_watch_file)"; do
    if [ -e "$_si_t" ]; then
      _si_have=1
    else
      bwl_watch_log WARN "watch target missing: $_si_t"
    fi
  done
  if [ "$_si_have" = 0 ]; then
    bwl_watch_log ERROR "no watch target exists; watcher not started"
    return 1
  fi

  for _si_v in letters names none; do
    _si_args=""
    for _si_t in "$(bwl_watch_dir)" "$(bwl_watch_file)"; do
      [ -e "$_si_t" ] || continue
      case "$_si_v" in
        names)
          _si_args="$_si_args $_si_t:modify,close_write,moved_from,moved_to,create,delete,delete_self,move_self"
          ;;
        letters)
          _si_args="$_si_args $_si_t:mcwdny"
          ;;
        *)
          _si_args="$_si_args $_si_t"
          ;;
      esac
    done
    BWL_ROLE=event BWL_MODULE="$(bwl_watch_module)" BWL_DATA="$_si_d" \
      BWL_FIXTURES="${BWL_FIXTURES:-}" \
      inotifyd "$_si_self" $_si_args </dev/null >/dev/null 2>&1 &
    _si_pid=$!
    bwl_watch_sleep 0.3
    if bwl_watch_pid_alive "$_si_pid" inotifyd; then
      mkdir -p "$_si_d/state" 2>/dev/null
      printf '%s\n' "$_si_pid" >"$_si_d/state/watch-inotifyd.pid" 2>/dev/null
      [ "$_si_v" = names ] || bwl_watch_log INFO "inotifyd mask variant: $_si_v"
      printf '%s\n' "$_si_pid"
      return 0
    fi
    bwl_watch_log WARN "inotifyd rejected mask variant $_si_v (pid $_si_pid exited)"
  done
  bwl_watch_log ERROR "inotifyd failed to start; watcher not running"
  return 1
}

bwl_watch_start_lowfreq() {
  _sl_d="$(bwl_watch_data)"
  BWL_ROLE=lowfreq BWL_MODULE="$(bwl_watch_module)" BWL_DATA="$_sl_d" \
    BWL_FIXTURES="${BWL_FIXTURES:-}" \
    sh "$(bwl_watch_self)" </dev/null >/dev/null 2>&1 &
  _sl_pid=$!
  printf '%s\n' "$_sl_pid" >"$_sl_d/state/watch-lowfreq.pid" 2>/dev/null
  printf '%s\n' "$_sl_pid"
  return 0
}

bwl_watch_start_daemon() {
  _sd_d="$(bwl_watch_data)"
  mkdir -p "$_sd_d/state" "$_sd_d/queue" "$_sd_d/log" 2>/dev/null
  rm -rf "$_sd_d/queue/lock" "$_sd_d/queue/lock.stale."* "$_sd_d/queue/dirty" \
         "$_sd_d/queue/rearm" "$_sd_d/queue/stop" 2>/dev/null

  # 离线模式且没有显式指定监听目标：没有真机路径可监听，直接不启动。
  if [ -n "${BWL_FIXTURES:-}" ] && [ -z "${BWL_WATCH_DIR:-}" ] && [ -z "${BWL_WATCH_FILE:-}" ]; then
    bwl_watch_log WARN "offline mode (BWL_FIXTURES set) and no BWL_WATCH_DIR/FILE; watcher disabled"
    bwl_watch_state_write false none 0
    return 0
  fi

  _sd_pid=$(bwl_watch_spawn_inotifyd)
  _sd_mode=inotify
  if [ -z "$_sd_pid" ]; then
    _sd_mode=none
    _sd_pid=0
  fi

  _sd_lp=0
  if [ "${BWL_LOWFREQ:-0}" = "1" ]; then
    _sd_lp=$(bwl_watch_start_lowfreq)
    bwl_watch_log INFO "P1 lowfreq fallback ON (pid $_sd_lp, interval ${BWL_LOWFREQ_INTERVAL:-1800}s)"
  fi

  if [ "$_sd_mode" = inotify ]; then
    bwl_watch_state_write true inotify "$_sd_pid"
    bwl_watch_log INFO "watcher started: inotifyd pid $_sd_pid on $(bwl_watch_dir) $(bwl_watch_file)"
    return 0
  fi
  if [ "$_sd_lp" != 0 ]; then
    bwl_watch_state_write true lowfreq "$_sd_lp"
    bwl_watch_log WARN "watcher started in lowfreq-only mode (pid $_sd_lp)"
    return 0
  fi
  bwl_watch_state_write false none 0
  return 1
}

# watch 丢失后重新挂：窗口内限次（默认 600s 内最多 5 次），避免死循环也避免被正常原子替换耗尽。
bwl_watch_rearm() {
  _rm_d="$(bwl_watch_data)"
  _rm_now=$(bwl_watch_now)
  _rm_ts=$(cat "$_rm_d/state/watch-rearm.ts" 2>/dev/null)
  _rm_n=$(cat "$_rm_d/state/watch-rearm.count" 2>/dev/null)
  case "$_rm_ts" in ''|*[!0-9]*) _rm_ts=0 ;; esac
  case "$_rm_n" in ''|*[!0-9]*) _rm_n=0 ;; esac
  if [ $((_rm_now - _rm_ts)) -gt "$BWL_WATCH_REARM_WINDOW" ] || [ $((_rm_now - _rm_ts)) -lt 0 ]; then
    _rm_n=0
  fi
  if [ "$_rm_n" -ge "$BWL_WATCH_REARM_MAX" ]; then
    bwl_watch_log ERROR "watch lost $_rm_n times within ${BWL_WATCH_REARM_WINDOW}s; giving up re-arm, watcher stopped"
    bwl_watch_stop 1
    return 1
  fi
  _rm_n=$((_rm_n + 1))
  printf '%s\n' "$_rm_n" >"$_rm_d/state/watch-rearm.count" 2>/dev/null
  printf '%s\n' "$_rm_now" >"$_rm_d/state/watch-rearm.ts" 2>/dev/null

  _rm_p=$(cat "$_rm_d/state/watch-inotifyd.pid" 2>/dev/null)
  bwl_watch_kill_pid "$_rm_p" inotifyd
  rm -f "$_rm_d/state/watch-inotifyd.pid" 2>/dev/null

  _rm_pid=$(bwl_watch_spawn_inotifyd)
  if [ -z "$_rm_pid" ]; then
    bwl_watch_log ERROR "re-arm failed; watcher not running"
    bwl_watch_state_write false none 0
    return 1
  fi
  bwl_watch_state_write true inotify "$_rm_pid"
  bwl_watch_log WARN "watch lost; re-armed inotifyd pid $_rm_pid (count $_rm_n)"
  return 0
}

# [quiet] 停 inotifyd、低频兜底与 worker，清队列，写状态。
bwl_watch_stop() {
  _st_q=${1:-0}
  _st_d="$(bwl_watch_data)"
  mkdir -p "$_st_d/queue" "$_st_d/state" 2>/dev/null
  # stop 哨兵必须先落盘，再杀进程：避免 in-flight worker 在 kill 期间继续 apply
  : >"$_st_d/queue/stop" 2>/dev/null
  _st_out=$(bwl_watch_refresh)
  _st_m=$(printf '%s\n' "$_st_out" | awk '{print $2}')
  _st_p=$(printf '%s\n' "$_st_out" | awk '{print $3}')
  case "$_st_m" in
    inotify)
      bwl_watch_kill_pid "$_st_p" inotifyd && bwl_watch_log INFO "stopped inotifyd pid $_st_p"
      ;;
    lowfreq)
      bwl_watch_kill_pid "$_st_p" service.sh && bwl_watch_log INFO "stopped lowfreq pid $_st_p"
      ;;
  esac
  bwl_watch_kill_pid "$(cat "$_st_d/state/watch-inotifyd.pid" 2>/dev/null)" inotifyd
  bwl_watch_kill_pid "$(cat "$_st_d/state/watch-lowfreq.pid" 2>/dev/null)" service.sh
  rm -f "$_st_d/state/watch-inotifyd.pid" "$_st_d/state/watch-lowfreq.pid" 2>/dev/null
  rm -rf "$_st_d/queue/lock" "$_st_d/queue/lock.stale."* "$_st_d/queue/dirty" \
         "$_st_d/queue/rearm" 2>/dev/null
  bwl_watch_state_write false none 0
  if [ "$_st_q" != "1" ]; then
    printf 'watcher stopped\n'
  fi
  return 0
}

# safe-mode/on.sh 用的别名
bwl_watch_cmd_stop() { bwl_watch_stop "$@"; }

# ---------- P1 熄屏低频兜底（默认关闭，仅 BWL_LOWFREQ=1 显式开启） ----------

bwl_screen_off() {
  _so=$(dumpsys power 2>/dev/null | grep -m1 -E 'mWakefulness=|Display Power')
  case "$_so" in
    *Asleep*|*Dozing*|*OFF*|*off*) return 0 ;;
  esac
  return 1
}

bwl_watch_lowfreq_main() {
  _lf_i="${BWL_LOWFREQ_INTERVAL:-1800}"
  case "$_lf_i" in ''|*[!0-9]*) _lf_i=1800 ;; esac
  if [ "$_lf_i" -lt 60 ]; then
    _lf_i=60
  fi
  bwl_watch_log INFO "lowfreq loop started (interval ${_lf_i}s)"
  while :; do
    sleep "$_lf_i"
    if [ -f "$(bwl_watch_queue)/stop" ]; then
      bwl_watch_log INFO "watcher stopped; lowfreq loop exit"
      return 0
    fi
    if bwl_safe_mode_active; then
      bwl_watch_log INFO "safe-mode ON; lowfreq loop exit"
      return 0
    fi
    if bwl_screen_off; then
      # apply 自身先做只读校验，只有漂移才写
      bwl_apply_once "lowfreq"
    else
      bwl_watch_log INFO "screen on; lowfreq skip"
    fi
  done
}

# ---------- cmd_watch ----------

bwl_watch_usage() {
  printf 'usage: bwl watch <start|stop|status> [--dry-run]\n'
  return 0
}

bwl_watch_cmd_status() {
  _ct_dry=${1:-0}
  _ct_out=$(bwl_watch_refresh)
  _ct_cur=$(bwl_watch_state_read)
  _ct_r=$(printf '%s\n' "$_ct_out" | awk '{print $1}')
  _ct_m=$(printf '%s\n' "$_ct_out" | awk '{print $2}')
  _ct_p=$(printf '%s\n' "$_ct_out" | awk '{print $3}')
  _ct_f="$(bwl_watch_state_file)"
  if [ "$_ct_dry" != 1 ] && ! bwl_watch_ro; then
    if [ ! -f "$_ct_f" ] || [ "$_ct_out" != "$_ct_cur" ]; then
      if ! bwl_safe_mode_active; then
        bwl_watch_state_write "$_ct_r" "$_ct_m" "$_ct_p"
      fi
    fi
  fi
  bwl_watch_print_state "$_ct_r" "$_ct_m" "$_ct_p"
  return 0
}

bwl_watch_cmd_start() {
  _cs_dry=${1:-0}
  if bwl_safe_mode_active; then
    printf 'watch: safe-mode ON (%s); refusing to start\n' "$(bwl_safe_mode_reason 2>/dev/null)" >&2
    bwl_watch_log WARN "watch start refused: safe-mode ON"
    return 1
  fi
  _cs_out=$(bwl_watch_refresh)
  case "$_cs_out" in
    true*)
      printf 'watch: already running (%s)\n' "$_cs_out"
      bwl_watch_print_state $_cs_out
      return 0
      ;;
  esac
  if [ "$_cs_dry" = 1 ]; then
    printf 'watch: dry-run, would start inotifyd on %s %s\n' "$(bwl_watch_dir)" "$(bwl_watch_file)"
    return 0
  fi
  bwl_watch_start_daemon
  _cs_rc=$?
  bwl_watch_cmd_status 1
  return $_cs_rc
}

bwl_watch_cmd_stop_run() {
  _cx_dry=${1:-0}
  if [ "$_cx_dry" = 1 ]; then
    printf 'watch: dry-run, would stop watcher (%s)\n' "$(bwl_watch_refresh)"
    return 0
  fi
  bwl_watch_stop 1
  bwl_watch_cmd_status 1
  return 0
}

cmd_watch() {
  _cw_act=""
  _cw_dry=0
  for _cw_a in "$@"; do
    case "$_cw_a" in
      --dry-run) _cw_dry=1 ;;
      -h|--help) bwl_watch_usage; return 0 ;;
      watch) : ;; # 兼容分发器把子命令名也传进来的情况
      *)
        if [ -z "$_cw_act" ]; then
          _cw_act=$_cw_a
        fi
        ;;
    esac
  done
  if [ "${BWL_DRY_RUN:-0}" = "1" ]; then
    _cw_dry=1
  fi
  bwl_watch_load_config
  case "$_cw_act" in
    start) bwl_watch_cmd_start "$_cw_dry" ;;
    stop) bwl_watch_cmd_stop_run "$_cw_dry" ;;
    status|'') bwl_watch_cmd_status "$_cw_dry" ;;
    *) bwl_watch_usage; return 2 ;;
  esac
}

# ---------- cmd_profile（只读：docs/profiles.md 或 state/profiles.json） ----------

bwl_profile_usage() {
  printf 'usage: bwl profile <list|show NAME> [--dry-run]\n'
  return 0
}

bwl_profile_source() {
  for _psf in "${BWL_PROFILES:-}" \
              "$(bwl_watch_data)/state/profiles.json" \
              "$(bwl_watch_module)/docs/profiles.json" \
              "$(bwl_watch_module)/docs/profiles.md" \
              "$(bwl_watch_module)/../docs/profiles.md" \
              "${BWL_REPO:-}/docs/profiles.md"; do
    if [ -n "$_psf" ] && [ -f "$_psf" ]; then
      printf '%s\n' "$_psf"
      return 0
    fi
  done
  return 1
}

bwl_profile_list() {
  _pl_src=$(bwl_profile_source)
  if [ -z "$_pl_src" ]; then
    printf 'profile: no source (state/profiles.json, docs/profiles.md)\n' >&2
    return 1
  fi
  _pl_n=""
  case "$_pl_src" in
    *.json)
      _pl_n=$(grep -o '"name"[[:space:]]*:[[:space:]]*"[^"]*"' "$_pl_src" 2>/dev/null | sed 's/.*"\([^"]*\)"$/\1/')
      if [ -z "$_pl_n" ]; then
        _pl_n=$(grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' "$_pl_src" 2>/dev/null | sed 's/.*"\([^"]*\)"$/\1/')
      fi
      ;;
    *)
      _pl_n=$(sed -n 's/^##[[:space:]]\{1,\}\([^#].*\)$/\1/p' "$_pl_src" 2>/dev/null | sed 's/[[:space:]]*$//')
      ;;
  esac
  if [ -z "$_pl_n" ]; then
    printf 'profile: no profiles found in %s\n' "$_pl_src" >&2
    return 1
  fi
  printf '%s\n' "$_pl_n"
  return 0
}

bwl_profile_show() {
  _ps_name=$1
  _ps_src=$(bwl_profile_source)
  if [ -z "$_ps_src" ]; then
    printf 'profile: no source (state/profiles.json, docs/profiles.md)\n' >&2
    return 1
  fi
  _ps_out=""
  case "$_ps_src" in
    *.json)
      _ps_out=$(awk -v want="$_ps_name" '
        BEGIN { on=0; depth=0 }
        !on {
          if ($0 ~ "\"name\"[[:space:]]*:[[:space:]]*\"" want "\"" || $0 ~ "\"" want "\"[[:space:]]*:") { on=1 }
        }
        on {
          print
          n=gsub(/\{/,"{"); depth+=n
          n=gsub(/\}/,"}"); depth-=n
          if (depth<=0) exit
        }' "$_ps_src" 2>/dev/null)
      if [ -z "$_ps_out" ]; then
        _ps_out=$(grep -n "$_ps_name" "$_ps_src" 2>/dev/null)
      fi
      ;;
    *)
      _ps_out=$(awk -v want="$_ps_name" '
        {
          line=$0
          if (substr(line,1,2)=="##" && substr(line,1,3)!="###") {
            h=line
            sub(/^##[[:space:]]+/,"",h)
            sub(/[[:space:]]+$/,"",h)
            if (h==want) { on=1; print; next }
            if (on) exit
          }
          if (on) print
        }' "$_ps_src" 2>/dev/null)
      ;;
  esac
  if [ -z "$_ps_out" ]; then
    printf 'profile: %s not found in %s\n' "$_ps_name" "$_ps_src" >&2
    return 1
  fi
  printf '%s\n' "$_ps_out"
  return 0
}

cmd_profile() {
  _cp_act=${1:-list}
  if [ "$#" -gt 0 ]; then
    shift
  fi
  if [ "$_cp_act" = profile ]; then
    # 兼容分发器把子命令名也传进来的情况
    _cp_act=${1:-list}
    if [ "$#" -gt 0 ]; then
      shift
    fi
  fi
  _cp_name=""
  for _cp_a in "$@"; do
    case "$_cp_a" in
      --dry-run) : ;;
      -h|--help) bwl_profile_usage; return 0 ;;
      *)
        if [ -z "$_cp_name" ]; then
          _cp_name=$_cp_a
        fi
        ;;
    esac
  done
  case "$_cp_act" in
    list) bwl_profile_list ;;
    show)
      if [ -z "$_cp_name" ]; then
        bwl_profile_usage
        return 2
      fi
      bwl_profile_show "$_cp_name"
      ;;
    *) bwl_profile_usage; return 2 ;;
  esac
}
