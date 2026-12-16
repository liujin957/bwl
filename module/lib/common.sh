# bwl/lib/common.sh - shared helpers. Source it, never execute it.
#
# Android toybox sh compatible: no arrays, no [[ ]], no declare, no process
# substitution.
#
# This file owns:
#   * environment defaults (CONTRACT section 2)
#   * bwl_log / bwl_audit - the only writers here, and they write exclusively
#     under $BWL_DATA/log
#   * the eight-layer metadata table and offline/real path resolution
#     (CONTRACT section 3)
#   * bwl_pkg_in_layer - read-only inspection of one package in one layer
#
# No helper in this file ever writes a system file. bwl_log / bwl_audit /
# bwl_meta_stash are no-ops when BWL_READONLY=1 or BWL_DRY_RUN=1.

: "${BWL_MODULE:=/data/adb/modules/bwl}"
: "${BWL_DATA:=/data/adb/bwl}"
: "${BWL_FIXTURES:=}"
: "${BWL_CHANNEL:=auto}"
: "${BWL_DRY_RUN:=0}"
: "${BWL_NOW:=}"
: "${BWL_READONLY:=0}"
BWL_VERSION="0.4.0"

BWL_LAYER_IDS="doze invalid optstatus allowprohibit oplusdoze startnotify startup rompreset"

# ---------------------------------------------------------------- helpers ---

bwl_now() {
  if [ -n "$BWL_NOW" ]; then
    printf '%s\n' "$BWL_NOW"
  else
    date +%s
  fi
}

bwl_err() {
  printf 'bwl: %s\n' "$*" >&2
}

bwl_is_offline() {
  [ -n "$BWL_FIXTURES" ]
}

bwl_pkg_valid() {
  case "$1" in
    ''|*[!A-Za-z0-9_.]*) return 1 ;;
  esac
  return 0
}

# bwl_pkg_re <pkg> -> pkg with dots escaped, safe inside a BRE/ERE
bwl_pkg_re() {
  printf '%s' "$1" | sed 's/\./\\./g'
}

# ---------------------------------------------------------- log / audit ---

# bwl_log <LEVEL> <msg> -> append to $BWL_DATA/log/bwl.log
bwl_log() {
  [ "$BWL_READONLY" = "1" ] && return 0
  [ "$BWL_DRY_RUN" = "1" ] && return 0
  _bl_level=$1
  shift
  _bl_dir="$BWL_DATA/log"
  [ -d "$_bl_dir" ] || mkdir -p "$_bl_dir" 2>/dev/null || return 0
  printf '%s %s %s\n' "$(bwl_now)" "$_bl_level" "$*" >>"$_bl_dir/bwl.log" 2>/dev/null
  return 0
}

# bwl_meta <file> -> inode|user|group|mode|label (read-only)
bwl_meta() {
  _bm_file=$1
  _bm_st=$(stat -c '%i|%U|%G|%a' "$_bm_file" 2>/dev/null)
  case "$_bm_st" in
    *'|'*'|'*'|'*) ;;
    *) _bm_st=$(stat -c '%i|%u|%g|%a' "$_bm_file" 2>/dev/null) ;;
  esac
  case "$_bm_st" in
    *'|'*'|'*'|'*) ;;
    *) _bm_st="?|?|?|?" ;;
  esac
  _bm_lab=$(ls -Zd "$_bm_file" 2>/dev/null | awk 'NR==1{print $1}')
  case "$_bm_lab" in
    *:*) ;;
    *) _bm_lab=$(stat -c '%C' "$_bm_file" 2>/dev/null) ;;
  esac
  case "$_bm_lab" in
    *:*) ;;
    *) _bm_lab="-" ;;
  esac
  printf '%s|%s\n' "$_bm_st" "$_bm_lab"
}

# bwl_meta_stash <file> - remember pre-write metadata so bwl_audit can report
# before/after values. Stored under $BWL_DATA/log only.
bwl_meta_stash() {
  [ "$BWL_READONLY" = "1" ] && return 0
  [ "$BWL_DRY_RUN" = "1" ] && return 0
  _bs_file=$1
  _bs_dir="$BWL_DATA/log"
  [ -d "$_bs_dir" ] || mkdir -p "$_bs_dir" 2>/dev/null || return 1
  printf '%s|%s\n' "$_bs_file" "$(bwl_meta "$_bs_file")" >>"$_bs_dir/meta-before.tsv" 2>/dev/null
}

# bwl_audit <file> <cmd> <sha_before> <sha_after>
# Appends one record to $BWL_DATA/log/write-audit.log:
#   ts|file|cmd|sha_before|sha_after|meta_before|meta_after
# meta_* = inode|user|group|mode|label; meta_before comes from
# bwl_meta_stash ("-" when the writer did not stash it).
bwl_audit() {
  [ "$BWL_READONLY" = "1" ] && return 0
  [ "$BWL_DRY_RUN" = "1" ] && return 0
  _ba_file=$1
  _ba_cmd=$2
  _ba_sb=$3
  _ba_sa=$4
  _ba_dir="$BWL_DATA/log"
  [ -d "$_ba_dir" ] || mkdir -p "$_ba_dir" 2>/dev/null || return 1
  _ba_stash="$_ba_dir/meta-before.tsv"
  _ba_before="-"
  if [ -f "$_ba_stash" ]; then
    _ba_hit=$(grep -F -e "$_ba_file|" "$_ba_stash" 2>/dev/null | tail -n 1)
    if [ -n "$_ba_hit" ]; then
      _ba_before=$(printf '%s\n' "$_ba_hit" | awk -F'|' '{print $2"|"$3"|"$4"|"$5"|"$6}')
      _ba_tmp="$_ba_dir/.meta-before.$$"
      if grep -v -F -e "$_ba_file|" "$_ba_stash" >"$_ba_tmp" 2>/dev/null; then
        mv -f "$_ba_tmp" "$_ba_stash" 2>/dev/null || rm -f "$_ba_tmp" 2>/dev/null
      else
        rm -f "$_ba_tmp" 2>/dev/null
      fi
    fi
  fi
  _ba_after=$(bwl_meta "$_ba_file")
  printf '%s|%s|%s|%s|%s|%s|%s\n' "$(bwl_now)" "$_ba_file" "$_ba_cmd" "$_ba_sb" "$_ba_sa" \
    "$_ba_before" "$_ba_after" >>"$_ba_dir/write-audit.log" 2>/dev/null
}

# ------------------------------------------------------------ layer table ---

bwl_layer_ids() {
  printf '%s\n' $BWL_LAYER_IDS
}

# 1 = the layer is never written by bwl
bwl_layer_readonly() {
  case "$1" in
    rompreset) printf '1\n' ;;
    doze|invalid|optstatus|allowprohibit|oplusdoze|startnotify|startup) printf '0\n' ;;
    *) printf '1\n' ;;
  esac
}

# bwl_layer_real <id> -> real device paths, one per line
bwl_layer_real() {
  case "$1" in
    doze) printf '%s\n' /data/system/deviceidle.xml ;;
    invalid) printf '%s\n' /data/system/doze_wl_invalid.xml ;;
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
    rompreset) printf '%s\n' /system_ext/oplus/sys_deviceidle_whitelist.xml ;;
    *) return 1 ;;
  esac
}

# bwl_layer_fixture <id> -> fixture file names, one per line
bwl_layer_fixture() {
  case "$1" in
    doze) printf '%s\n' 01-deviceidle.xml ;;
    invalid) printf '%s\n' 02-doze_wl_invalid.xml ;;
    optstatus) printf '%s\n' 03-power_consum_opt_status.xml ;;
    allowprohibit) printf '%s\n' 04-allow_prohibit_app.xml ;;
    oplusdoze) printf '%s\n' 05-doze_wl_local.xml ;;
    startnotify) printf '%s\n' 06-not_restrict.xml 07-startinfo_white.xml 08-notify_whitelist.xml ;;
    startup) printf '%s\n' 09-startup_manager.xml 10-sys_elsa_config_list.xml ;;
    rompreset) printf '%s\n' 11-sys_deviceidle_whitelist.xml ;;
    *) return 1 ;;
  esac
}

# bwl_layer_path <id> -> the path(s) actually inspected: real paths, or
# $BWL_FIXTURES/<fixture> in offline mode. One per line.
bwl_layer_path() {
  bwl_layer_real "$1" >/dev/null 2>&1 || return 1
  if [ -n "$BWL_FIXTURES" ]; then
    for _blp_fx in $(bwl_layer_fixture "$1"); do
      printf '%s/%s\n' "${BWL_FIXTURES%/}" "$_blp_fx"
    done
  else
    bwl_layer_real "$1"
  fi
}

# bwl_real_to_actual <real path> -> path to inspect now (offline: fixture).
# Returns 1 when the path is not one of the eight layers.
bwl_real_to_actual() {
  _br_path=$1
  if [ -z "$BWL_FIXTURES" ]; then
    printf '%s\n' "$_br_path"
    return 0
  fi
  case "$_br_path" in
    /data/system/deviceidle.xml) _br_fx=01-deviceidle.xml ;;
    /data/system/doze_wl_invalid.xml) _br_fx=02-doze_wl_invalid.xml ;;
    /data/oplus/os/battery/power_consum_opt_status.xml) _br_fx=03-power_consum_opt_status.xml ;;
    /data/oplus/os/battery/allow_prohibit_app.xml) _br_fx=04-allow_prohibit_app.xml ;;
    /data/oplus/os/battery/doze_wl_local.xml) _br_fx=05-doze_wl_local.xml ;;
    /data/oplus/os/battery/not_restrict.xml) _br_fx=06-not_restrict.xml ;;
    /data/oplus/os/battery/startinfo_white.xml) _br_fx=07-startinfo_white.xml ;;
    /data/oplus/os/battery/notify_whitelist.xml) _br_fx=08-notify_whitelist.xml ;;
    /data/oplus/os/startup/startup_manager.xml) _br_fx=09-startup_manager.xml ;;
    /data/oplus/os/bpm/sys_elsa_config_list.xml) _br_fx=10-sys_elsa_config_list.xml ;;
    /system_ext/oplus/sys_deviceidle_whitelist.xml) _br_fx=11-sys_deviceidle_whitelist.xml ;;
    *) return 1 ;;
  esac
  printf '%s/%s\n' "${BWL_FIXTURES%/}" "$_br_fx"
}

# bwl_layer_info <id> -> id|readOnly|writeMode|semantics
bwl_layer_info() {
  case "$1" in
    doze) printf '%s\n' 'doze|0|dumpsys-or-inplace|AOSP doze exemption; on = listed' ;;
    invalid) printf '%s\n' 'invalid|0|inplace|Oplus invalid list; listed = off' ;;
    optstatus) printf '%s\n' 'optstatus|0|inplace|legacy: 1 = unrestricted, other = optimised (CONTRACT rev: on=5, off=1; use bwl_layer_state)' ;;
    allowprohibit) printf '%s\n' 'allowprohibit|0|inplace|on = in allow and not in prohibit' ;;
    oplusdoze) printf '%s\n' 'oplusdoze|0|inplace|Oplus local doze table; on = listed' ;;
    startnotify) printf '%s\n' 'startnotify|0|inplace|3 files; on = present in all three' ;;
    startup) printf '%s\n' 'startup|0|inplace-remove-only|on = no restriction entry in either file' ;;
    rompreset) printf '%s\n' 'rompreset|1|never|ROM preset, read-only reference' ;;
    *) return 1 ;;
  esac
}

# _bwl_layer_ok <id> -> BWL_RC=1 when every file of the layer is readable
_bwl_layer_ok() {
  BWL_RC=1
  _bo_ifs=$IFS
  IFS='
'
  for _bo_f in $(bwl_layer_path "$1"); do
    [ -r "$_bo_f" ] || BWL_RC=0
  done
  IFS=$_bo_ifs
}

# ------------------------------------------------------- layer inspection ---

# _bwl_restricted <file> <pkg> <pkg_regex> - true when the file holds a
# restriction element (tag name containing black/prevent/restrict/forbid/
# deny/prohibit) naming the package as an attribute value or as element text.
_bwl_restricted() {
  tr '<' '\n' <"$1" 2>/dev/null |
    grep -i -E '^/?[a-z0-9_.-]*(black|prevent|restrict|forbid|deny|prohibit)[a-z0-9_.-]*' |
    grep -q -E -e "=\"$3\"" -e "=\"$3#" -e "#$3\"" -e ">$3\$" -e ">$3#"
}

# bwl_pkg_in_layer <id> <pkg> -> on | off | na   (read-only)
#   on  = the layer lets the package run freely
#   off = the layer restricts it
#   na  = cannot tell: unknown layer, invalid package, unreadable file, or
#         the layer carries no entry for the package at all
#
# DEPRECATED for optstatus (and invalid): this function keeps the historical
# semantics (optstatus v == 1 -> on, other -> off; invalid listed -> off).
# CONTRACT section 3 (2026-12-14) revised optstatus to on = BWL_OPTSTATUS_ON
# (default 5), off = BWL_OPTSTATUS_OFF (default 1). Callers must use
# bwl_layer_state (read.sh) for optstatus / invalid; the old behavior is kept
# here only for historical compatibility and the signature stays unchanged.
bwl_pkg_in_layer() {
  _pl_id=$1
  _pl_pkg=$2
  case "$_pl_id" in
    doze|invalid|optstatus|allowprohibit|oplusdoze|startnotify|startup|rompreset) ;;
    *) printf 'na\n'; return 0 ;;
  esac
  if ! bwl_pkg_valid "$_pl_pkg"; then
    printf 'na\n'
    return 0
  fi
  _bwl_layer_ok "$_pl_id"
  if [ "$BWL_RC" != 1 ]; then
    printf 'na\n'
    return 0
  fi
  _pl_re=$(bwl_pkg_re "$_pl_pkg")
  _pl_state=off
  _pl_all=1
  _pl_any=0
  _pl_ifs=$IFS
  IFS='
'
  for _pl_f in $(bwl_layer_path "$_pl_id"); do
    case "$_pl_id" in
      doze)
        if grep -q -F "n=\"$_pl_pkg\"" "$_pl_f" 2>/dev/null; then
          _pl_state=on
        else
          _pl_state=off
        fi ;;
      invalid)
        if grep -q -F "<wl>$_pl_pkg</wl>" "$_pl_f" 2>/dev/null; then
          _pl_state=off
        else
          _pl_doze=$(bwl_pkg_in_layer doze "$_pl_pkg")
          if [ "$_pl_doze" = on ]; then
            _pl_state=on
          else
            _pl_state=na
          fi
        fi ;;
      oplusdoze)
        if grep -q -F "<wl>$_pl_pkg</wl>" "$_pl_f" 2>/dev/null; then
          _pl_state=on
        else
          _pl_state=off
        fi ;;
      rompreset)
        if grep -q -F "<wl>$_pl_pkg</wl>" "$_pl_f" 2>/dev/null; then
          _pl_state=on
        else
          _pl_state=na
        fi ;;
      optstatus)
        _pl_v=$(tr '<' '\n' <"$_pl_f" 2>/dev/null |
          sed -n "s/^${_pl_re}>\([^<]*\).*/\1/p" | head -n 1)
        if [ -z "$_pl_v" ]; then
          _pl_state=na
        elif [ "$_pl_v" = 1 ]; then
          _pl_state=on
        else
          _pl_state=off
        fi ;;
      allowprohibit)
        if grep -q -F "<allow>$_pl_pkg</allow>" "$_pl_f" 2>/dev/null &&
          ! grep -q -F "<prohibit>$_pl_pkg</prohibit>" "$_pl_f" 2>/dev/null; then
          _pl_state=on
        else
          _pl_state=off
        fi ;;
      startnotify)
        if ! grep -q -F "att=\"$_pl_pkg\"" "$_pl_f" 2>/dev/null; then
          _pl_all=0
        fi ;;
      startup)
        if _bwl_restricted "$_pl_f" "$_pl_pkg" "$_pl_re"; then
          _pl_any=1
        fi ;;
    esac
  done
  IFS=$_pl_ifs
  case "$_pl_id" in
    startnotify)
      if [ "$_pl_all" = 1 ]; then _pl_state=on; else _pl_state=off; fi ;;
    startup)
      if [ "$_pl_any" = 1 ]; then _pl_state=off; else _pl_state=on; fi ;;
  esac
  printf '%s\n' "$_pl_state"
}

# --------------------------------------------------------------- channel ---

bwl_have_dumpsys() {
  [ -n "$BWL_FIXTURES" ] && return 1
  command -v dumpsys >/dev/null 2>&1
}

# bwl_channel -> the configured channel, or the resolved one for "auto"
bwl_channel() {
  case "$BWL_CHANNEL" in
    dumpsys|file) printf '%s\n' "$BWL_CHANNEL" ;;
    auto)
      if bwl_have_dumpsys; then
        printf 'dumpsys\n'
      else
        printf 'file\n'
      fi ;;
    *) printf 'auto\n' ;;
  esac
}
