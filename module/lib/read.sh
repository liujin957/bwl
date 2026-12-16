# bwl/lib/read.sh - read-only surface: bwl_status_json, bwl_doctor, bwl_layers
# plus the cmd_status / cmd_doctor / cmd_layers entry points used by bin/bwl.
#
# Android toybox sh compatible: no arrays, no [[ ]], no declare, no process
# substitution.
#
# Nothing here creates or modifies any file. The public functions bracket
# their work with _bwl_ro_begin/_bwl_ro_end, which force BWL_READONLY=1 so
# that bwl_log / bwl_audit / bwl_meta_stash become no-ops even if a writer
# library is loaded in the same process.
#
# 跨文件请用 bwl_layer_state，不要用 common.sh 的 bwl_pkg_in_layer 判断
# invalid / optstatus：bwl_pkg_in_layer 保持旧语义（已发布，签名不变），
# bwl_layer_state 按 CONTRACT 第 3 节（2026-12-14 修订）给出 invalid
# （列出=off，不在=on）与 optstatus（值 == BWL_OPTSTATUS_ON/OFF）的状态。

_bwl_ro_begin() {
  _bwl_ro_prev=$BWL_READONLY
  BWL_READONLY=1
}

_bwl_ro_end() {
  BWL_READONLY=$_bwl_ro_prev
}

# bwl_json_escape <string> -> JSON string body (no surrounding quotes)
bwl_json_escape() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# bwl_desired_pairs -> "<pkg> <on|off|unset>" lines from state/desired.json.
# Accepted shapes:
#   {"packages":{"com.x":"on"}}
#   {"packages":{"com.x":{"desired":"on"}}}
#   {"packages":[{"pkg":"com.x","desired":"on"}]}
bwl_desired_pairs() {
  _bd_file="$BWL_DATA/state/desired.json"
  [ -f "$_bd_file" ] || return 0
  tr '\n\r\t' '   ' <"$_bd_file" | awk '
    function ispkg(s) { return (s ~ /^[A-Za-z][A-Za-z0-9_.]*$/) && (index(s, ".") > 0) }
    function isval(s) { return (s == "on" || s == "off" || s == "unset") }
    {
      gsub(/[][,:{}"]/, " ")
      n = split($0, t, /[ \t]+/)
      cur = ""
      for (i = 1; i <= n; i++) {
        a = t[i]; b = t[i + 1]; c = t[i + 2]
        if (a == "pkg" && ispkg(b)) { cur = b; continue }
        if (a == "desired" && isval(b)) {
          if (cur != "") { print cur, b; cur = "" }
          continue
        }
        if (ispkg(a) && isval(b)) { print a, b; continue }
        if (ispkg(a) && b == "desired" && isval(c)) { print a, c; continue }
      }
    }'
}


# bwl_desired_layer_pairs -> "<pkg> <layer> <on|off>" lines from
# state/desired-layers.tsv (per-layer persistent targets written by bwl layer).
bwl_desired_layer_pairs() {
  _bdl_file="$BWL_DATA/state/desired-layers.tsv"
  [ -f "$_bdl_file" ] || return 0
  _bdl_tab=$(printf '\t')
  tr -d '\r' <"$_bdl_file" | while IFS="$_bdl_tab" read -r _bdl_p _bdl_l _bdl_d _bdl_rest; do
    [ -n "$_bdl_p" ] || continue
    case "$_bdl_p" in '#'*) continue ;; esac
    bwl_pkg_valid "$_bdl_p" || continue
    case "$_bdl_l" in
      doze|optstatus|allowprohibit|oplusdoze|startnotify|startup) ;;
      *) continue ;;
    esac
    case "$_bdl_d" in on|off) ;; *) continue ;; esac
    printf '%s %s %s\n' "$_bdl_p" "$_bdl_l" "$_bdl_d"
  done
}

# _bwl_desired_layer_json -> JSON object fragment {"pkg":{"layer":"on|off"}}
_bwl_desired_layer_json() {
  bwl_desired_layer_pairs 2>/dev/null | LC_ALL=C sort | awk -F' ' '
    {
      if ($1 != cur) {
        if (cur != "") printf "},";
        printf "\"%s\":{", $1
        cur = $1; first = 1
      }
      if (!first) printf ","
      first = 0
      printf "\"%s\":\"%s\"", $2, $3
    }
    END { if (cur != "") printf "}" }
  '
}

# bwl_touched_state -> "true|<note>" or "false|" (read-only).
# Compares owner/group/mode/SELinux label of every file listed in
# $BWL_DATA/backups/orig/manifest.tsv against the current state. The inode
# column is validated for format but NOT compared: the system itself rewrites
# these files (dumpsys deviceidle whitelist uses AtomicFile -> new inode,
# reboot rewrites several layer files), so an inode change is normal system
# behavior, not tampering. inplace_write still verifies inode preservation
# on every bwl write.
# Anything that cannot be verified counts as touched; a missing or empty
# manifest also counts as touched.
# The invalid layer (read-only diagnostic; the system rewrites the file)
# is skipped in this metadata comparison; its manifest row stays on record.
#
# Manifest columns ("|" or tab separated): an optional header line naming
# the columns is honoured (path/file, user/owner, group, mode/perm,
# label/context/selinux, inode/ino). The header may carry a leading "# "
# (as inplace.sh / cmd-restore.sh / service.sh write it) or no "#".
# Without a header the positional default is
#   path|sha256|user|group|mode|label|inode|ts .
#
# _bwl_fixture_actual <path> -> current offline fixture path for a manifest
# entry, matched by fixture file name. A manifest written by
# "bwl backup --orig" under BWL_FIXTURES records "$BWL_FIXTURES/<fixture>",
# which is not a real layer path. Device mode always returns 1, so real
# paths behave exactly as before.
_bwl_fixture_actual() {
  [ -n "${BWL_FIXTURES:-}" ] || return 1
  _bfa_base=${1##*/}
  for _bfa_id in $BWL_LAYER_IDS; do
    for _bfa_fx in $(bwl_layer_fixture "$_bfa_id"); do
      if [ "$_bfa_base" = "$_bfa_fx" ]; then
        printf '%s/%s\n' "${BWL_FIXTURES%/}" "$_bfa_fx"
        return 0
      fi
    done
  done
  return 1
}

bwl_touched_state() {
  _bt_man="$BWL_DATA/backups/orig/manifest.tsv"
  if [ ! -f "$_bt_man" ]; then
    printf 'true|no orig manifest (%s); assuming touched\n' "$_bt_man"
    return 0
  fi
  tr '\t\r' '| ' <"$_bt_man" | {
    _bt_t=0
    _bt_note=""
    _bt_notes=0
    _bt_hdr=1
    _bt_rows=0
    _bt_n=0
    _bt_P=1
    _bt_U=3
    _bt_G=4
    _bt_M=5
    _bt_L=6
    _bt_I=7
    _bt_tab=$(printf '\t')
    # 门禁覆盖：九个可写层文件都必须在 orig manifest 里有记录（invalid/rompreset 只读，不要求）
    _bt_cov_doze=0
    _bt_cov_opt=0
    _bt_cov_ap=0
    _bt_cov_od=0
    _bt_cov_sn1=0
    _bt_cov_sn2=0
    _bt_cov_sn3=0
    _bt_cov_su1=0
    _bt_cov_su2=0
    _bt_p_doze=$(bwl_layer_path doze 2>/dev/null | sed -n '1p')
    _bt_p_opt=$(bwl_layer_path optstatus 2>/dev/null | sed -n '1p')
    _bt_p_ap=$(bwl_layer_path allowprohibit 2>/dev/null | sed -n '1p')
    _bt_p_od=$(bwl_layer_path oplusdoze 2>/dev/null | sed -n '1p')
    _bt_p_sn1=$(bwl_layer_path startnotify 2>/dev/null | sed -n '1p')
    _bt_p_sn2=$(bwl_layer_path startnotify 2>/dev/null | sed -n '2p')
    _bt_p_sn3=$(bwl_layer_path startnotify 2>/dev/null | sed -n '3p')
    _bt_p_su1=$(bwl_layer_path startup 2>/dev/null | sed -n '1p')
    _bt_p_su2=$(bwl_layer_path startup 2>/dev/null | sed -n '2p')
    while IFS='|' read -r _bt_f1 _bt_f2 _bt_f3 _bt_f4 _bt_f5 _bt_f6 _bt_f7 _bt_f8 _bt_f9 _bt_f10 _bt_f11 _bt_f12 _bt_x; do
      _bt_n=$((_bt_n + 1))
      [ -n "$_bt_f1" ] || continue
      case "$_bt_f1" in
        '#'*) _bt_c1=${_bt_f1#?} ;;
        *) _bt_c1=$_bt_f1 ;;
      esac
      _bt_c1=$(printf '%s' "$_bt_c1" | tr -d ' \t')
      case "$_bt_f1" in '#'*) _bt_hash=1 ;; *) _bt_hash=0 ;; esac
      if [ "$_bt_hdr" = 1 ]; then
        case "$_bt_c1" in
          path|file|filepath)
            _bt_hdr=0
            _bt_i=0
            for _bt_c in "$_bt_c1" "$_bt_f2" "$_bt_f3" "$_bt_f4" "$_bt_f5" "$_bt_f6" "$_bt_f7" "$_bt_f8" "$_bt_f9" "$_bt_f10" "$_bt_f11" "$_bt_f12"; do
              _bt_i=$((_bt_i + 1))
              _bt_c=$(printf '%s' "$_bt_c" | tr -d ' \t')
              case "$_bt_c" in
                path|file|filepath) _bt_P=$_bt_i ;;
                user|owner) _bt_U=$_bt_i ;;
                group) _bt_G=$_bt_i ;;
                mode|perm|permission) _bt_M=$_bt_i ;;
                label|context|selinux) _bt_L=$_bt_i ;;
                inode|ino) _bt_I=$_bt_i ;;
              esac
            done
            continue ;;
        esac
      fi
      [ "$_bt_hash" = 0 ] || continue
      _bt_hdr=0
      _bt_rows=$((_bt_rows + 1))
      eval "_bt_p=\$_bt_f$_bt_P; _bt_u=\$_bt_f$_bt_U; _bt_g=\$_bt_f$_bt_G; _bt_m=\$_bt_f$_bt_M; _bt_l=\$_bt_f$_bt_L; _bt_i=\$_bt_f$_bt_I"
      case "$_bt_p" in
        /data/system/doze_wl_invalid.xml|*/02-doze_wl_invalid.xml) continue ;;
      esac
      _bt_bad=""
      case "$_bt_p" in
        /*) ;;
        *) _bt_bad="bad path" ;;
      esac
      if [ -z "$_bt_bad" ]; then
        case "$_bt_m" in
          [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
          *) _bt_bad="bad mode" ;;
        esac
      fi
      if [ -z "$_bt_bad" ]; then
        case "$_bt_i" in
          ''|*[!0-9]*) _bt_bad="bad inode" ;;
        esac
      fi
      if [ -z "$_bt_bad" ]; then
        case "$_bt_l" in
          *:*) ;;
          -) ;;
          *) _bt_bad="bad label" ;;
        esac
      fi
      if [ -z "$_bt_bad" ]; then
        if [ -z "$_bt_u" ] || [ -z "$_bt_g" ]; then
          _bt_bad="missing owner"
        fi
      fi
      if [ -n "$_bt_bad" ]; then
        _bt_t=1
        if [ "$_bt_notes" -lt 8 ]; then
          _bt_note="$_bt_note line$_bt_n: $_bt_bad;"
          _bt_notes=$((_bt_notes + 1))
        fi
        continue
      fi
      _bt_act=$(bwl_real_to_actual "$_bt_p" 2>/dev/null) || _bt_act=""
      if [ -z "$_bt_act" ]; then
        _bt_act=$(_bwl_fixture_actual "$_bt_p" 2>/dev/null) || _bt_act=""
      fi
      if [ -z "$_bt_act" ]; then
        _bt_t=1
        if [ "$_bt_notes" -lt 8 ]; then
          _bt_note="$_bt_note $_bt_p: not a bwl layer path;"
          _bt_notes=$((_bt_notes + 1))
        fi
        continue
      fi
      if [ ! -e "$_bt_act" ]; then
        _bt_t=1
        if [ "$_bt_notes" -lt 8 ]; then
          _bt_note="$_bt_note $_bt_p: missing;"
          _bt_notes=$((_bt_notes + 1))
        fi
        continue
      fi
      if [ -n "$_bt_p_doze" ] && [ "$_bt_act" = "$_bt_p_doze" ]; then _bt_cov_doze=1; fi
      if [ -n "$_bt_p_opt" ] && [ "$_bt_act" = "$_bt_p_opt" ]; then _bt_cov_opt=1; fi
      if [ -n "$_bt_p_ap" ] && [ "$_bt_act" = "$_bt_p_ap" ]; then _bt_cov_ap=1; fi
      if [ -n "$_bt_p_od" ] && [ "$_bt_act" = "$_bt_p_od" ]; then _bt_cov_od=1; fi
      if [ -n "$_bt_p_sn1" ] && [ "$_bt_act" = "$_bt_p_sn1" ]; then _bt_cov_sn1=1; fi
      if [ -n "$_bt_p_sn2" ] && [ "$_bt_act" = "$_bt_p_sn2" ]; then _bt_cov_sn2=1; fi
      if [ -n "$_bt_p_sn3" ] && [ "$_bt_act" = "$_bt_p_sn3" ]; then _bt_cov_sn3=1; fi
      if [ -n "$_bt_p_su1" ] && [ "$_bt_act" = "$_bt_p_su1" ]; then _bt_cov_su1=1; fi
      if [ -n "$_bt_p_su2" ] && [ "$_bt_act" = "$_bt_p_su2" ]; then _bt_cov_su2=1; fi
      _bt_cur_full=$(bwl_meta "$_bt_act")
      _bt_cur=${_bt_cur_full#*"|"}
      _bt_want="$_bt_u|$_bt_g|$_bt_m|$_bt_l"
      if [ "$_bt_cur" != "$_bt_want" ]; then
        _bt_t=1
        if [ "$_bt_notes" -lt 8 ]; then
          _bt_note="$_bt_note $_bt_p: want $_bt_want got $_bt_cur;"
          _bt_notes=$((_bt_notes + 1))
        fi
      fi
    done
    if [ "$_bt_rows" = 0 ]; then
      _bt_t=1
      _bt_note="$_bt_note orig manifest has no data rows;"
    fi
    _bt_miss=""
    [ "$_bt_cov_doze" = 1 ] || _bt_miss="$_bt_miss 01-deviceidle.xml"
    [ "$_bt_cov_opt" = 1 ] || _bt_miss="$_bt_miss 03-power_consum_opt_status.xml"
    [ "$_bt_cov_ap" = 1 ] || _bt_miss="$_bt_miss 04-allow_prohibit_app.xml"
    [ "$_bt_cov_od" = 1 ] || _bt_miss="$_bt_miss 05-doze_wl_local.xml"
    [ "$_bt_cov_sn1" = 1 ] || _bt_miss="$_bt_miss 06-not_restrict.xml"
    [ "$_bt_cov_sn2" = 1 ] || _bt_miss="$_bt_miss 07-startinfo_white.xml"
    [ "$_bt_cov_sn3" = 1 ] || _bt_miss="$_bt_miss 08-notify_whitelist.xml"
    [ "$_bt_cov_su1" = 1 ] || _bt_miss="$_bt_miss 09-startup_manager.xml"
    [ "$_bt_cov_su2" = 1 ] || _bt_miss="$_bt_miss 10-sys_elsa_config_list.xml"
    if [ -n "$_bt_miss" ]; then
      _bt_t=1
      if [ "$_bt_notes" -lt 8 ]; then
        _bt_note="$_bt_note orig manifest 未覆盖可写层文件:$_bt_miss;"
        _bt_notes=$((_bt_notes + 1))
      fi
    fi
    if [ "$_bt_t" = 1 ]; then
      printf 'true|%s\n' "$_bt_note"
    else
      printf 'false|\n'
    fi
  }
}

# bwl_watcher_state -> "running|mode|pid" (read-only)
bwl_watcher_state() {
  _bw_dir="$BWL_DATA/state"
  _bw_r=false
  _bw_m=none
  _bw_p=0
  if [ -f "$_bw_dir/watcher.json" ]; then
    _bw_flat=$(tr -d '\n\r' <"$_bw_dir/watcher.json")
    _bw_v=$(printf '%s' "$_bw_flat" | sed -n 's/.*"running"[ ]*:[ ]*\([a-z]*\).*/\1/p')
    case "$_bw_v" in true) _bw_r=true ;; esac
    _bw_v=$(printf '%s' "$_bw_flat" | sed -n 's/.*"mode"[ ]*:[ ]*"\([a-z]*\)".*/\1/p')
    case "$_bw_v" in none|inotify|lowfreq) _bw_m=$_bw_v ;; esac
    _bw_v=$(printf '%s' "$_bw_flat" | sed -n 's/.*"pid"[ ]*:[ ]*\([0-9]*\).*/\1/p')
    case "$_bw_v" in ''|*[!0-9]*) ;; *) _bw_p=$_bw_v ;; esac
  elif [ -f "$_bw_dir/watcher.pid" ]; then
    _bw_v=$(tr -d ' \t\n\r' <"$_bw_dir/watcher.pid")
    case "$_bw_v" in ''|*[!0-9]*) ;; *) _bw_p=$_bw_v ;; esac
    if [ "$_bw_p" != 0 ] && [ -d "/proc/$_bw_p" ]; then
      _bw_r=true
    fi
    if [ -f "$_bw_dir/watcher.mode" ]; then
      _bw_v=$(tr -d ' \t\n\r' <"$_bw_dir/watcher.mode")
      case "$_bw_v" in none|inotify|lowfreq) _bw_m=$_bw_v ;; esac
    fi
  fi
  printf '%s|%s|%s\n' "$_bw_r" "$_bw_m" "$_bw_p"
}

# bwl_last_write -> "ts|file|sha256" from the last audit record (read-only)
bwl_last_write() {
  _bl_file="$BWL_DATA/log/write-audit.log"
  _bl_ts=0
  _bl_f=""
  _bl_sha=""
  if [ -f "$_bl_file" ]; then
    _bl_line=$(tail -n 1 "$_bl_file" 2>/dev/null)
    if [ -n "$_bl_line" ]; then
      _bl_ts=$(printf '%s\n' "$_bl_line" | awk -F'|' '{ if ($1 ~ /^[0-9]+$/) print $1 }')
      _bl_f=$(printf '%s\n' "$_bl_line" | awk -F'|' '{ print $2 }')
      _bl_sha=$(printf '%s\n' "$_bl_line" | awk -F'|' '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9a-f][0-9a-f]*$/ && length($i) == 64) { print $i; exit } }')
    fi
  fi
  case "$_bl_ts" in ''|*[!0-9]*) _bl_ts=0 ;; esac
  printf '%s|%s|%s\n' "$_bl_ts" "$_bl_f" "$_bl_sha"
}

# bwl_backups_json -> JSON array of {id, ts, files} (read-only)
bwl_backups_json() {
  _bb_dir="$BWL_DATA/backups"
  _bb_first=1
  printf '['
  if [ -d "$_bb_dir" ]; then
    for _bb_b in "$_bb_dir"/*; do
      [ -d "$_bb_b" ] || continue
      _bb_id=${_bb_b##*/}
      [ "$_bb_id" != orig ] || continue
      _bb_ts=0
      case "$_bb_id" in ''|*[!0-9]*) ;; *) _bb_ts=$_bb_id ;; esac
      if [ -f "$_bb_b/manifest.tsv" ]; then
        _bb_n=$(wc -l <"$_bb_b/manifest.tsv" 2>/dev/null | tr -d ' \t')
      else
        _bb_n=$(ls -1 "$_bb_b" 2>/dev/null | wc -l | tr -d ' \t')
      fi
      case "$_bb_n" in ''|*[!0-9]*) _bb_n=0 ;; esac
      if [ "$_bb_first" = 1 ]; then
        _bb_first=0
      else
        printf ','
      fi
      printf '{"id":"%s","ts":%s,"files":%s}' "$(bwl_json_escape "$_bb_id")" "$_bb_ts" "$_bb_n"
    done
  fi
  printf ']'
}

# ------------------------------------------------- CONTRACT section 3 ---
# 2026-12-14 revision (docs/layers.md reverse-engineering ruling).
# bwl_pkg_in_layer in common.sh keeps the older invalid / optstatus rules and
# its signature must stay as published, so the read-only surface resolves the
# revised states here and falls back to bwl_pkg_in_layer for every other layer.

# _bwl_opt_on / _bwl_opt_off -> expected power_consum_opt_status values
_bwl_opt_on() {
  printf '%s\n' "${BWL_OPTSTATUS_ON:-5}"
}

_bwl_opt_off() {
  printf '%s\n' "${BWL_OPTSTATUS_OFF:-1}"
}

# _bwl_layer_is_ro <id> -> 1 when bwl never writes the layer
_bwl_layer_is_ro() {
  case "$1" in
    invalid|rompreset) printf '1\n' ;;
    *) printf '0\n' ;;
  esac
}

# _bwl_layer_note <id> -> note text used by status --json and layers
_bwl_layer_note() {
  case "$1" in
    invalid)
      printf '%s\n' '只读诊断：本工具不写该文件；命中即被 Hans 判为不在白名单，需在系统设置里手动解除' ;;
    optstatus)
      printf '%s\n' "on 期望 = BWL_OPTSTATUS_ON($(_bwl_opt_on))、off 期望 = BWL_OPTSTATUS_OFF($(_bwl_opt_off))、无条目 = na；值域仅静态分析，未真机确认" ;;
    *)
      bwl_layer_info "$1" | awk -F'|' '{ print $4 }' ;;
  esac
}

# _bwl_invalid_listed <pkg> -> 0 when doze_wl_invalid.xml lists the package
_bwl_invalid_listed() {
  _il_pkg=$1
  bwl_pkg_valid "$_il_pkg" || return 1
  _bwl_layer_ok invalid
  [ "$BWL_RC" = 1 ] || return 1
  _il_f=$(bwl_layer_path invalid | head -n 1)
  grep -q -F "<wl>$_il_pkg</wl>" "$_il_f" 2>/dev/null
}

# _bwl_off_not_persistent <pkg> -> 0 when allowprohibit has the package
# outside both <allow> and <prohibit> (CONTRACT section 3: off must be written
# to <prohibit>; --no-prohibit leaves it non-persistent and doctor reports it)
_bwl_off_not_persistent() {
  _onp_pkg=$1
  bwl_pkg_valid "$_onp_pkg" || return 1
  _bwl_layer_ok allowprohibit
  [ "$BWL_RC" = 1 ] || return 1
  _onp_f=$(bwl_layer_path allowprohibit | head -n 1)
  grep -q -F "<allow>$_onp_pkg</allow>" "$_onp_f" 2>/dev/null && return 1
  grep -q -F "<prohibit>$_onp_pkg</prohibit>" "$_onp_f" 2>/dev/null && return 1
  return 0
}

# _bwl_optstatus_value <pkg> -> raw value; empty when there is no entry
_bwl_optstatus_value() {
  _ov_pkg=$1
  _ov_f=$(bwl_layer_path optstatus | head -n 1)
  _ov_re=$(bwl_pkg_re "$_ov_pkg")
  tr '<' '\n' <"$_ov_f" 2>/dev/null |
    sed -n "s/^${_ov_re}>\([^<]*\).*/\1/p" | head -n 1
}

# _bwl_layer_state <id> <pkg> -> on | off | na   (read-only)
#   invalid   : listed = off, not listed = on (diagnostic only, never written)
#   optstatus : value == BWL_OPTSTATUS_ON  -> on
#               value == BWL_OPTSTATUS_OFF -> off
#               no entry or any other value -> na
#   everything else: bwl_pkg_in_layer (allowprohibit already implements
#   on = in <allow> and not in <prohibit>; off = in <prohibit> or not in <allow>)
_bwl_layer_state() {
  _ls_id=$1
  _ls_pkg=$2
  case "$_ls_id" in
    invalid)
      if ! bwl_pkg_valid "$_ls_pkg"; then
        printf 'na\n'
        return 0
      fi
      _bwl_layer_ok invalid
      if [ "$BWL_RC" != 1 ]; then
        printf 'na\n'
        return 0
      fi
      if _bwl_invalid_listed "$_ls_pkg"; then
        printf 'off\n'
      else
        printf 'on\n'
      fi
      return 0 ;;
    optstatus)
      if ! bwl_pkg_valid "$_ls_pkg"; then
        printf 'na\n'
        return 0
      fi
      _bwl_layer_ok optstatus
      if [ "$BWL_RC" != 1 ]; then
        printf 'na\n'
        return 0
      fi
      _ls_v=$(_bwl_optstatus_value "$_ls_pkg")
      case "$_ls_v" in
        ''|*[!0-9]*)
          printf 'na\n'
          return 0 ;;
      esac
      if [ "$_ls_v" = "$(_bwl_opt_on)" ]; then
        printf 'on\n'
      elif [ "$_ls_v" = "$(_bwl_opt_off)" ]; then
        printf 'off\n'
      else
        printf 'na\n'
      fi
      return 0 ;;
  esac
  bwl_pkg_in_layer "$_ls_id" "$_ls_pkg"
}

# bwl_layer_state <id> <pkg> -> on | off | na   (public, read-only)
# The cross-file entry point for layer state: use this instead of
# bwl_pkg_in_layer for invalid / optstatus.
bwl_layer_state() {
  _bwl_layer_state "$1" "$2"
}

# _bwl_status_pairs [args...] -> "<pkg> <desired>" for every tracked package
_bwl_status_pairs() {
  {
    bwl_desired_pairs
    for _sp_a in "$@"; do
      case "$_sp_a" in
        -*) continue ;;
      esac
      if bwl_pkg_valid "$_sp_a"; then
        printf '%s unset\n' "$_sp_a"
      fi
    done
  } | awk 'NF >= 2 && !seen[$1]++'
}

# _bwl_status_matrix "<pkg> <desired>..." -> rows
#   pkg<TAB>layer<TAB>state<TAB>desired<TAB>layerOk
_bwl_status_matrix() {
  printf '%s\n' "$1" | while read -r _sm_p _sm_d; do
    [ -n "$_sm_p" ] || continue
    for _sm_id in $BWL_LAYER_IDS; do
      _bwl_layer_ok "$_sm_id"
      _sm_ok=$BWL_RC
      _sm_st=$(_bwl_layer_state "$_sm_id" "$_sm_p")
      printf '%s\t%s\t%s\t%s\t%s\n' "$_sm_p" "$_sm_id" "$_sm_st" "$_sm_d" "$_sm_ok"
    done
  done
}

_bwl_status_json() {
  _sj_pairs=$(_bwl_status_pairs "$@")
  _sj_matrix=$(_bwl_status_matrix "$_sj_pairs")
  _sj_now=$(bwl_now)
  case "$_sj_now" in ''|*[!0-9]*) _sj_now=0 ;; esac
  _sj_tch=$(bwl_touched_state)
  _sj_tflag=${_sj_tch%%"|"*}
  _sj_tnote=${_sj_tch#*"|"}
  _sj_chan=$BWL_CHANNEL
  case "$_sj_chan" in auto|dumpsys|file) ;; *) _sj_chan=auto ;; esac
  _sj_dry=false
  [ "$BWL_DRY_RUN" = "1" ] && _sj_dry=true

  _sj_w=$(bwl_watcher_state)
  _sj_wr=${_sj_w%%"|"*}
  _sj_wrest=${_sj_w#*"|"}
  _sj_wm=${_sj_wrest%%"|"*}
  _sj_wp=${_sj_wrest#*"|"}

  _sj_lw=$(bwl_last_write)
  _sj_lts=${_sj_lw%%"|"*}
  _sj_lrest=${_sj_lw#*"|"}
  _sj_lfile=${_sj_lrest%%"|"*}
  _sj_lsha=${_sj_lrest#*"|"}

  printf '{\n'
  printf '  "schema": "bwl.status/1",\n'
  printf '  "version": "%s",\n' "$(bwl_json_escape "$BWL_VERSION")"
  printf '  "generatedAt": %s,\n' "$_sj_now"
  printf '  "dryRun": %s,\n' "$_sj_dry"
  printf '  "channel": "%s",\n' "$_sj_chan"
  printf '  "systemStateTouched": %s,\n' "$_sj_tflag"

  printf '  "layers": [\n'
  _sj_first=1
  for _sj_id in $BWL_LAYER_IDS; do
    if [ "$_sj_first" = 1 ]; then
      _sj_first=0
    else
      printf ',\n'
    fi
    _sj_paths=$(bwl_layer_path "$_sj_id" | tr '\n' ',')
    _sj_paths=${_sj_paths%,}
    if [ "$(_bwl_layer_is_ro "$_sj_id")" = 1 ]; then
      _sj_ro=true
    else
      _sj_ro=false
    fi
    _bwl_layer_ok "$_sj_id"
    if [ "$BWL_RC" = 1 ]; then
      _sj_ok=true
    else
      _sj_ok=false
    fi
    _sj_note=$(_bwl_layer_note "$_sj_id")
    if [ "$_sj_ok" = false ]; then
      _sj_note="$_sj_note; layer files missing or unreadable"
    fi
    if [ -n "$_sj_tnote" ]; then
      _sj_note="$_sj_note; systemStateTouched: $_sj_tnote"
    fi
    _sj_pkgs=$(printf '%s\n' "$_sj_matrix" | awk -F'\t' -v L="$_sj_id" '
      NF >= 3 && $2 == L {
        s = s (s == "" ? "" : ",") "\"" $1 "\":\"" $3 "\""
      }
      END { printf "%s", s }')
    printf '    {"id": "%s", "path": "%s", "readOnly": %s, "ok": %s, "packages": {%s}, "note": "%s"}' \
      "$_sj_id" "$(bwl_json_escape "$_sj_paths")" "$_sj_ro" "$_sj_ok" "$_sj_pkgs" "$(bwl_json_escape "$_sj_note")"
  done
  printf '\n  ],\n'

  printf '  "packages": {'
  _sj_pf=1
  _sj_plist=$(printf '%s\n' "$_sj_matrix" | awk -F'\t' 'NF >= 1 && $1 != "" { print $1 }' | sort -u)
  for _sj_p in $_sj_plist; do
    if [ "$_sj_pf" = 1 ]; then
      _sj_pf=0
    else
      printf ','
    fi
    _sj_rows=$(printf '%s\n' "$_sj_matrix" | awk -F'\t' -v P="$_sj_p" '$1 == P')
    _sj_sum=$(printf '%s\n' "$_sj_rows" | awk -F'\t' '
      {
        des = $4
        if ($2 != "rompreset" && $2 != "invalid" && $5 == 1) {
          if ($3 == "on") on++
          else if ($3 == "off") off++
        }
        lay = lay (lay == "" ? "" : ",") "\"" $2 "\":\"" $3 "\""
        if ($2 != "rompreset" && $2 != "invalid" && ($4 == "on" || $4 == "off") && $3 != $4)
          dr = dr (dr == "" ? "" : ",") "\"" $2 ":want=" $4 ",got=" $3 "\""
      }
      END {
        if (on + off == 0) act = "unknown"
        else if (off == 0) act = "on"
        else if (on == 0) act = "off"
        else act = "partial"
        printf "%s|%s|%s|%s", des, act, dr, lay
      }')
    _sj_des=${_sj_sum%%"|"*}
    _sj_rest=${_sj_sum#*"|"}
    _sj_act=${_sj_rest%%"|"*}
    _sj_rest=${_sj_rest#*"|"}
    _sj_dr=${_sj_rest%%"|"*}
    _sj_lay=${_sj_rest#*"|"}
    printf '\n    "%s": {"desired": "%s", "actual": "%s", "drift": [%s], "layers": {%s}}' \
      "$_sj_p" "$_sj_des" "$_sj_act" "$_sj_dr" "$_sj_lay"
  done
  printf '\n  },\n'

  printf '  "watcher": {"running": %s, "mode": "%s", "pid": %s},\n' "$_sj_wr" "$_sj_wm" "$_sj_wp"
  printf '  "lastWrite": {"ts": %s, "file": "%s", "sha256": "%s"},\n' \
    "$_sj_lts" "$(bwl_json_escape "$_sj_lfile")" "$(bwl_json_escape "$_sj_lsha")"
  printf '  "backups": %s,\n' "$(bwl_backups_json)"

  printf '  "drift": ['
  _sj_dj=$(printf '%s\n' "$_sj_matrix" | awk -F'\t' '
    NF >= 4 && $2 != "rompreset" && $2 != "invalid" && ($4 == "on" || $4 == "off") && $3 != $4 {
      s = s (s == "" ? "" : ",") "{\"pkg\":\"" $1 "\",\"layer\":\"" $2 "\",\"want\":\"" $4 "\",\"got\":\"" $3 "\"}"
    }
    END { printf "%s", s }')
  printf '%s' "$_sj_dj"
  printf '\n  ]\n'
  printf '}\n'
}

_bwl_layers_table() {
  printf 'id\treadOnly\tok\tpaths\tsemantics\n'
  for _ly_id in $BWL_LAYER_IDS; do
    _ly_ro=$(_bwl_layer_is_ro "$_ly_id")
    _bwl_layer_ok "$_ly_id"
    _ly_ok=$BWL_RC
    _ly_paths=$(bwl_layer_path "$_ly_id" | tr '\n' ',')
    _ly_paths=${_ly_paths%,}
    _ly_sem=$(_bwl_layer_note "$_ly_id")
    printf '%s\t%s\t%s\t%s\t%s\n' "$_ly_id" "$_ly_ro" "$_ly_ok" "$_ly_paths" "$_ly_sem"
  done
}

_bwl_doctor_report() {
  _dr_bad=0
  printf 'bwl doctor (read-only)\n'
  if [ -d "$BWL_DATA" ]; then
    printf 'ok    data dir %s\n' "$BWL_DATA"
  else
    printf 'FAIL  data dir missing: %s\n' "$BWL_DATA"
    _dr_bad=1
  fi
  for _dr_id in $BWL_LAYER_IDS; do
    _bwl_layer_ok "$_dr_id"
    if [ "$BWL_RC" = 1 ]; then
      printf 'ok    layer %s\n' "$_dr_id"
    else
      printf 'FAIL  layer %s: file missing or unreadable\n' "$_dr_id"
      _dr_bad=1
    fi
  done
  # invalid is diagnostic only: hint, never a failure, never part of
  # systemStateTouched
  _dr_pairs=$(_bwl_status_pairs "$@")
  for _dr_p in $(printf '%s\n' "$_dr_pairs" | awk 'NF >= 1 && $1 != "" { print $1 }'); do
    if [ "$(_bwl_layer_state invalid "$_dr_p")" = off ]; then
      printf 'hint: invalid-listed %s\n' "$_dr_p"
    fi
  done
  # CONTRACT section 3: off must write <prohibit>; --no-prohibit turns that off
  # but doctor must still report "off not persistent". Reported as warn (not
  # FAIL) so that the post-write doctor in cmd_off --no-prohibit does not roll
  # the write back; the exit code stays 0.
  _dr_offlist=$(printf '%s\n' "$_dr_pairs" | awk 'NF >= 2 && $2 == "off" { print $1 }')
  for _dr_p in $_dr_offlist; do
    if _bwl_off_not_persistent "$_dr_p"; then
      printf 'warn  allowprohibit %s: off 不持久（未写入 <prohibit>）\n' "$_dr_p"
    fi
  done
  _dr_tch=$(bwl_touched_state)
  _dr_flag=${_dr_tch%%"|"*}
  _dr_note=${_dr_tch#*"|"}
  if [ "$_dr_flag" = false ]; then
    printf 'ok    metadata matches backups/orig/manifest.tsv\n'
  else
    printf 'FAIL  systemStateTouched: %s\n' "$_dr_note"
    _dr_bad=1
  fi
  if [ -f "$BWL_DATA/state/desired.json" ] || [ -f "$BWL_DATA/state/desired-layers.tsv" ]; then
    if [ -n "$(bwl_desired_pairs)" ] || [ -n "$(bwl_desired_layer_pairs)" ]; then
      printf 'ok    state/desired.json parsed\n'
    else
      printf 'warn  state/desired targets empty\n'
    fi
  else
    printf 'warn  state/desired.json absent\n'
  fi
  if type ledger_verify_all >/dev/null 2>&1; then
    if ledger_verify_all >/dev/null 2>&1; then
      printf 'ok    ledger consistent\n'
    else
      printf 'FAIL  ledger_verify_all reported a mismatch\n'
      _dr_bad=1
    fi
  else
    printf 'warn  ledger_verify_all not available\n'
  fi
  if [ -r "$BWL_DATA/log/write-audit.log" ]; then
    printf 'ok    write-audit.log readable\n'
  else
    printf 'warn  write-audit.log absent\n'
  fi
  printf 'info  watcher %s\n' "$(bwl_watcher_state)"
  printf 'info  channel %s (resolved %s)\n' "$BWL_CHANNEL" "$(bwl_channel)"
  return "$_dr_bad"
}

# ------------------------------------------------------------ bwl ui JSON ---
# WebUI 用的一次性全量状态（只读）：一次 awk 扫描八层 + ESP + desired + 已安装应用，
# 输出 bwl.ui/1。与 bwl status --json 的语义必须一致（见 CONTRACT §3）。

_bwl_ui_profiles_json() {
  _up_f=""
  for _up_p in "${BWL_PROFILES:-}" "$BWL_DATA/state/profiles.json" "${BWL_MODULE:-/data/adb/modules/bwl}/docs/profiles.json"; do
    if [ -n "$_up_p" ] && [ -f "$_up_p" ]; then _up_f=$_up_p; break; fi
  done
  if [ -z "$_up_f" ]; then printf '[]'; return 0; fi
  _up_first=1
  printf '['
  while IFS= read -r _up_ln; do
    case "$_up_ln" in *'"name"'*) ;; *) continue ;; esac
    case "$_up_ln" in *'"hidden"'*true*) continue ;; esac
    _up_nm=$(printf '%s\n' "$_up_ln" | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$_up_nm" ] || continue
    _up_lb=$(printf '%s\n' "$_up_ln" | sed -n 's/.*"label"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$_up_lb" ] || _up_lb=$_up_nm
    _up_pk=$(printf '%s\n' "$_up_ln" | sed -n 's/.*"packages"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p')
    _up_pj=""
    for _up_tok in $(printf '%s\n' "$_up_pk" | tr ',' ' '); do
      _up_clean=$(printf '%s' "$_up_tok" | sed 's/[^A-Za-z0-9_.]//g')
      bwl_pkg_valid "$_up_clean" || continue
      if [ -z "$_up_pj" ]; then _up_pj="\"$_up_clean\""; else _up_pj="$_up_pj,\"$_up_clean\""; fi
    done
    if [ "$_up_first" = 1 ]; then _up_first=0; else printf ','; fi
    printf '{"name":"%s","label":"%s","packages":[%s]}' \
      "$(bwl_json_escape "$_up_nm")" "$(bwl_json_escape "$_up_lb")" "$_up_pj"
  done <"$_up_f"
  printf ']'
}

_BWL_UI_AWK='
function ispkg(s) { return (s ~ /^[A-Za-z][A-Za-z0-9_.]*$/) && (index(s, ".") > 0) }

function filekind(fn,   b) {
  b = fn
  sub(/.*\//, "", b)
  if (b ~ /sys_deviceidle_whitelist\.xml$/) return "rompreset"
  if (b ~ /deviceidle\.xml$/) return "doze"
  if (b ~ /doze_wl_invalid\.xml$/) return "invalid"
  if (b ~ /power_consum_opt_status\.xml$/) return "optstatus"
  if (b ~ /allow_prohibit_app\.xml$/) return "allowprohibit"
  if (b ~ /doze_wl_local\.xml$/) return "oplusdoze"
  if (b ~ /not_restrict\.xml$/ || b ~ /startinfo_white\.xml$/ || b ~ /notify_whitelist\.xml$/) return "startnotify"
  if (b ~ /startup_manager\.xml$/ || b ~ /sys_elsa_config_list\.xml$/) return "startup"
  if (b ~ /packages\.list$/) return "packages"
  if (b ~ /desired\.json$/) return "desired"
  return ""
}

function addpkg(p) { if (ispkg(p)) allpkg[p] = 1 }

function tokenize(v, tag,   lower, parts, n, i, t) {
  if (v == "") return
  lower = tolower(tag)
  n = split(v, parts, "#")
  for (i = 1; i <= n; i++) {
    t = parts[i]
    if (!ispkg(t)) continue
    addpkg(t)
    if (lower ~ /black|prevent|restrict|forbid|deny|prohibit/) restricted[t] = 1
  }
}

function mattr(k, v, kind, tag,   p, lower) {
  lower = tolower(tag)
  if (kind == "doze" || kind == "invalid" || kind == "oplusdoze" || kind == "rompreset") {
    if (k == "n" || k == "") {
      p = v; sub(/^[ \t]+/, "", p); sub(/[ \t]+$/, "", p)
      if (ispkg(p)) { listed[kind, p] = 1; addpkg(p) }
    }
    return
  }
  if (kind == "allowprohibit") {
    if (k == "" && lower == "allow" && ispkg(v)) { allow[v] = 1; addpkg(v) }
    else if (k == "" && lower == "prohibit" && ispkg(v)) { prohibit[v] = 1; addpkg(v) }
    return
  }
  if (kind == "optstatus") {
    if (k == "" && ispkg(tag) && v ~ /^[0-9]+$/) { optv[tag] = v; addpkg(tag) }
    return
  }
  if (kind == "startnotify") {
    if (k == "att" && ispkg(v)) {
      addpkg(v)
      if (!((snidx, v) in snseen)) { snseen[snidx, v] = 1; sncnt[v]++ }
    }
    return
  }
  if (kind == "startup") {
    if (v != "" && lower ~ /black|prevent|restrict|forbid|deny|prohibit/) tokenize(v, tag)
    return
  }
}

BEGIN { prevfile = ""; kind = ""; snf = 0; snfiles = 0; stfiles = 0 }

{
  if (FILENAME != prevfile) {
    prevfile = FILENAME
    kind = filekind(FILENAME)
    if (kind == "startnotify") { snf++; snidx = snf; snfiles++ }
    if (kind == "startup") stfiles++
  }
  if (kind == "") next
  if (kind == "packages") {
    split($0, a, /[ \t]+/)
    if (ispkg(a[1])) { installed[a[1]] = 1; uidv[a[1]] = a[2]; instn++; addpkg(a[1]) }
    next
  }
  if (kind == "desired") {
    s = $0
    while (match(s, /"[A-Za-z][A-Za-z0-9_.]*"[ \t]*:[ \t]*"(on|off|unset)"/)) {
      tok = substr(s, RSTART, RLENGTH)
      gsub(/"/, "", tok); gsub(/[ \t]/, "", tok)
      n = split(tok, kv, ":")
      if (n == 2 && ispkg(kv[1]) && (kv[2] == "on" || kv[2] == "off" || kv[2] == "unset")) { desired[kv[1]] = kv[2]; addpkg(kv[1]) }
      s = substr(s, RSTART + RLENGTH)
    }
    next
  }
  line = $0
  nseg = split(line, seg, "<")
  for (i = 1; i <= nseg; i++) {
    s = seg[i]
    if (s == "") continue
    c = substr(s, 1, 1)
    if (c == "!" || c == "?" || c == "/") continue
    if (!match(s, /^[A-Za-z_][A-Za-z0-9_.:-]*/)) continue
    tag = substr(s, 1, RLENGTH)
    rest = substr(s, RLENGTH + 1)
    r = rest
    while (match(r, /[A-Za-z0-9_:-]+="[^"]*"/)) {
      tok = substr(r, RSTART, RLENGTH)
      eq = index(tok, "=")
      k = substr(tok, 1, eq - 1)
      v = substr(tok, eq + 2, length(tok) - eq - 2)
      mattr(k, v, kind, tag)
      r = substr(r, RSTART + RLENGTH)
    }
    gt = index(rest, ">")
    if (gt > 0) {
      txt = substr(rest, gt + 1)
      sub(/^[ \t\r\n]+/, "", txt); sub(/[ \t\r\n]+$/, "", txt)
      if (txt != "") mattr("", txt, kind, tag)
    }
  }
}

END {
  onv = ENVIRON["BWL_UI_ON"]; offv = ENVIRON["BWL_UI_OFF"]
  if (onv == "") onv = "5"
  if (offv == "") offv = "1"
  printf "\"packages\":{"
  first = 1
  for (p in allpkg) {
    if (instn > 0 && !(p in installed)) continue
    if (!first) printf ","
    first = 0
    d = listed["doze", p] ? "on" : "off"
    iv = listed["invalid", p] ? "off" : "on"
    ov = (optv[p] == onv) ? "on" : ((optv[p] == offv) ? "off" : "na")
    ap = (allow[p] && !prohibit[p]) ? "on" : "off"
    od = listed["oplusdoze", p] ? "on" : "off"
    sn = "na"
    if (snfiles >= 3) sn = (sncnt[p] >= 3) ? "on" : "off"
    su = restricted[p] ? "off" : "on"
    rp = listed["rompreset", p] ? "on" : "na"
    printf "\"%s\":{\"doze\":\"%s\",\"invalid\":\"%s\",\"optstatus\":\"%s\",\"allowprohibit\":\"%s\",\"oplusdoze\":\"%s\",\"startnotify\":\"%s\",\"startup\":\"%s\",\"rompreset\":\"%s\"}", p, d, iv, ov, ap, od, sn, su, rp
  }
  printf "},\n\"apps\":["
  first = 1
  for (p in installed) {
    if (!first) printf ","
    first = 0
    u = uidv[p]
    if (u !~ /^[0-9]+$/) u = 0
    printf "{\"pkg\":\"%s\",\"uid\":%s}", p, u
  }
  printf "]\n}\n"
}
'

_bwl_ui_doc() {
  _ui_now=$(bwl_now)
  case "$_ui_now" in ''|*[!0-9]*) _ui_now=0 ;; esac
  _ui_tch=$(bwl_touched_state)
  _ui_tflag=${_ui_tch%%"|"*}
  _ui_tnote=${_ui_tch#*"|"}
  _ui_chan=$(bwl_channel)
  case "$_ui_chan" in auto|dumpsys|file) ;; *) _ui_chan=auto ;; esac
  _ui_w=$(bwl_watcher_state)
  _ui_wr=${_ui_w%%"|"*}
  _ui_wrest=${_ui_w#*"|"}
  _ui_wm=${_ui_wrest%%"|"*}
  _ui_wp=${_ui_wrest#*"|"}
  _ui_lw=$(bwl_last_write)
  _ui_lts=${_ui_lw%%"|"*}
  _ui_lrest=${_ui_lw#*"|"}
  _ui_lfile=${_ui_lrest%%"|"*}
  _ui_lsha=${_ui_lrest#*"|"}

  _ui_safe=false
  _ui_sreason=""
  if [ -f "$BWL_DATA/state/safe-mode" ]; then
    _ui_safe=true
    _ui_sreason=$(head -n 1 "$BWL_DATA/state/safe-mode" 2>/dev/null)
  elif [ -e "${BWL_MODULE:-/data/adb/modules/bwl}/safe-mode/ON" ]; then
    _ui_safe=true; _ui_sreason="module/safe-mode/ON"
  elif [ -e "${BWL_MODULE:-/data/adb/modules/bwl}/disable" ]; then
    _ui_safe=true; _ui_sreason="module disable"
  fi

  printf '{\n'
  printf '  "schema": "bwl.ui/1",\n'
  printf '  "version": "%s",\n' "$(bwl_json_escape "$BWL_VERSION")"
  printf '  "generatedAt": %s,\n' "$_ui_now"
  printf '  "channel": "%s",\n' "$_ui_chan"
  printf '  "safeMode": %s, "safeModeReason": "%s",\n' "$_ui_safe" "$(bwl_json_escape "$_ui_sreason")"
  printf '  "touched": %s, "touchedNote": "%s",\n' "$_ui_tflag" "$(bwl_json_escape "$_ui_tnote")"
  printf '  "watcher": {"running": %s, "mode": "%s", "pid": %s},\n' "$_ui_wr" "$_ui_wm" "$_ui_wp"
  printf '  "lastWrite": {"ts": %s, "file": "%s", "sha256": "%s"},\n' \
    "$_ui_lts" "$(bwl_json_escape "$_ui_lfile")" "$(bwl_json_escape "$_ui_lsha")"
  printf '  "backups": %s,\n' "$(bwl_backups_json)"

  printf '  "desired": {'
  _ui_df=1
  if command -v bwl_desired_pairs >/dev/null 2>&1; then
    while IFS=' ' read -r _ui_dp _ui_dv; do
      case "$_ui_dv" in on|off|unset) ;; *) continue ;; esac
      bwl_pkg_valid "$_ui_dp" || continue
      if [ "$_ui_df" = 1 ]; then _ui_df=0; else printf ','; fi
      printf '"%s":"%s"' "$(bwl_json_escape "$_ui_dp")" "$_ui_dv"
    done <<EOF_UI
$(bwl_desired_pairs 2>/dev/null)
EOF_UI
  fi
  printf '},\n'

  printf '  "layerDesired": {%s},\n' "$(_bwl_desired_layer_json)"

  printf '  "profiles": %s,\n' "$(_bwl_ui_profiles_json)"

  printf '  "layers": ['
  _ui_lf=1
  for _ui_id in $BWL_LAYER_IDS; do
    _bwl_layer_ok "$_ui_id"
    if [ "$BWL_RC" = 1 ]; then _ui_ok=true; else _ui_ok=false; fi
    _ui_ro=false
    if [ "$(_bwl_layer_is_ro "$_ui_id")" = 1 ]; then _ui_ro=true; fi
    if [ "$_ui_lf" = 1 ]; then _ui_lf=0; else printf ','; fi
    printf '{"id":"%s","ok":%s,"readOnly":%s}' "$_ui_id" "$_ui_ok" "$_ui_ro"
  done
  printf '],\n'

  set --
  for _ui_id in doze invalid optstatus allowprohibit oplusdoze startnotify startup rompreset; do
    for _ui_f in $(bwl_layer_path "$_ui_id" 2>/dev/null); do
      set -- "$@" "$_ui_f"
    done
  done
  if [ -r /data/system/packages.list ]; then
    set -- "$@" /data/system/packages.list
  fi
  if [ -r "$BWL_DATA/state/desired.json" ]; then
    set -- "$@" "$BWL_DATA/state/desired.json"
  fi
  BWL_UI_ON="$(_bwl_opt_on)" BWL_UI_OFF="$(_bwl_opt_off)" awk "$_BWL_UI_AWK" "$@"
}

# bwl_ui_json -> bwl.ui/1 document on stdout (read-only)
bwl_ui_json() {
  _bwl_ro_begin
  _bwl_ui_doc "$@"
  _bwl_rc=$?
  _bwl_ro_end
  return "$_bwl_rc"
}


# ------------------------------------------------------- public read-only ---

# bwl_status_json [pkg...] -> status document on stdout (read-only)
bwl_status_json() {
  _bwl_ro_begin
  _bwl_status_json "$@"
  _bwl_rc=$?
  _bwl_ro_end
  return "$_bwl_rc"
}

# bwl_layers -> table of the eight layers (read-only)
bwl_layers() {
  _bwl_ro_begin
  _bwl_layers_table "$@"
  _bwl_rc=$?
  _bwl_ro_end
  return "$_bwl_rc"
}

# bwl_doctor -> read-only health report; non-zero when something is off
bwl_doctor() {
  _bwl_ro_begin
  _bwl_doctor_report "$@"
  _bwl_rc=$?
  _bwl_ro_end
  return "$_bwl_rc"
}

# ------------------------------------------------------------ subcommands ---

cmd_status() {
  _cs_json=0
  for _cs_a in "$@"; do
    case "$_cs_a" in
      --json) _cs_json=1 ;;
    esac
  done
  if [ "$_cs_json" = 1 ]; then
    bwl_status_json "$@"
    return $?
  fi
  _bwl_ro_begin
  printf 'bwl status (read-only)\n'
  if [ -n "$BWL_FIXTURES" ]; then
    printf 'mode: offline (%s)\n' "$BWL_FIXTURES"
  else
    printf 'mode: device\n'
  fi
  printf 'data: %s\n' "$BWL_DATA"
  _bwl_layers_table
  _cs_tch=$(bwl_touched_state)
  printf 'systemStateTouched: %s\n' "${_cs_tch%%"|"*}"
  _cs_pairs=$(_bwl_status_pairs "$@")
  _cs_matrix=$(_bwl_status_matrix "$_cs_pairs")
  printf '%s\n' "$_cs_matrix" | awk -F'\t' '
    NF >= 3 {
      if ($1 != last) {
        if (last != "") printf "\n"
        printf "%s desired=%s", $1, $4
        last = $1
      }
      printf " %s=%s", $2, $3
    }
    END { if (last != "") printf "\n" }'
  _bwl_ro_end
  return 0
}

cmd_doctor() {
  bwl_doctor "$@"
}

cmd_layers() {
  bwl_layers "$@"
}

cmd_ui() {
  for _cu_a in "$@"; do
    case "$_cu_a" in
      --json|--dry-run) ;;
      -h|--help) printf 'usage: bwl ui [--json]\n'; return 0 ;;
    esac
  done
  bwl_ui_json "$@"
}
