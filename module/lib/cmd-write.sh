# bwl lib/cmd-write.sh —— 开关命令：cmd_on / cmd_off / cmd_apply / cmd_freeze / cmd_unfreeze（engine-write 拥有）
#
# 覆盖 6 个可写层（CONTRACT §3 裁决版），落盘顺序固定：
#   allowprohibit → oplusdoze → doze → optstatus → startnotify → startup
#   （doze 必须在前两层之后：reconfirmWhiteList 会按 <allow> / doze_wl_local.xml 把包加回 doze）
# invalid 与 rompreset 永不写；startup 永不新增条目。
#
# 各层终态：
#   allowprohibit  on  = 在 <allow> 且不在 <prohibit>；off = 移出 <allow> 并写入 <prohibit>（--no-prohibit 可关）
#   oplusdoze      on  = 含 <wl>pkg</wl>（文本写法）；off = 移除
#   doze           on  = 含 <wl n="pkg" />；off = 移除；真机优先 dumpsys deviceidle whitelist +/-pkg，离线原地写
#   optstatus      on  = ${BWL_OPTSTATUS_ON:-5}；off = ${BWL_OPTSTATUS_OFF:-1}；保留已有条目的低 2 位（v & 3），
#                  无条目时低 2 位取 1；off 不为无条目的包新建条目
#   startnotify    on  = not_restrict / startinfo_white / notify_whitelist 三个文件都含 <p att="pkg" />；off = 三个都移除；
#                  not_restrict 与 startinfo_white 写入前一致时共用同一份生成内容；预先不一致时只改目标包并保留其它差异
#   startup        on  = 只移除 sys_elsa_config_list.xml 中 pkg="PKG" 的 <prevent …> 整行；startup_manager.xml 永不动；
#                  off = 不新增任何条目。写入由 BWL_ALLOW_STARTUP_WRITE=1 门控（默认 0，真机与离线都适用）
# 匹配一律整包名精确（字面量）：含 # 的复合值、其它包的同前缀条目一律不动。
#
# 命令（参数即 CLI 参数）：
#   cmd_on / cmd_off <pkg>...                      置为放行 / 冻结，并更新 state/desired.json
#   cmd_apply                                      按 state/desired.json 收敛，只纠正漂移包
#   cmd_freeze [pkg...] / cmd_unfreeze [pkg...]    不带包名时作用于 desired.json 里的全部包；
#                                                  freeze 只关各层白名单，不动进程与组件状态
#   全部支持 --dry-run（只打印计划与差异，零落盘，连备份都不建）；off / freeze 支持 --no-prohibit。
#
# 流程（CONTRACT §6）：
#   1) 生成每层候选内容（纯计算；--dry-run 到此为止）
#   2) 写前基线门禁：只读 bwl_doctor；不通过 → 零写入拒绝，并按「无基线 / 基线不一致」给不同提示
#   3) inplace_backup 全部目标文件（stdout 是备份 id，不是路径）
#   4) 按固定层序落盘；doze 在真机且通道为 dumpsys 时先 dumpsys deviceidle whitelist +/-pkg，
#      全部成功则不再写 deviceidle.xml，失败兜底原地写
#   5) 逐文件 inplace_verify + ledger_append + bwl_audit
#   6) 只读 bwl_doctor；不一致 → inplace_restore 全部目标并返回非 0
#   7) 更新 $BWL_DATA/state/desired.json
#   任一步失败 → inplace_restore 全部已备份目标并返回非 0。
#
# 返回码：0 成功 / 1 失败（已回滚或零写入）/ 2 用法或参数非法。
# 铁律：目标文件只经 inplace_write（cat "$buf" > "$file"，同 inode）写入；不改属主、权限与标签，
#       不做覆盖式移动或复制，不新建系统文件。
# 不定义也不重定义 common.sh / read.sh 的任何函数；本文件私有函数统一 _cw_ 前缀。
# 依赖缺失时自动 source 同目录的 inplace.sh / ledger.sh（bin/bwl 不负责加载它们）。
# mksh 注意：参数展开里的 | 一律写成 "\"|\""；本文件用 '|' 作分隔符的地方只走 IFS read 或 awk -F'|'。

_CW_LAYERS='allowprohibit oplusdoze doze optstatus startnotify startup'

_cw_err() { printf 'bwl: %s\n' "$*" >&2; }
_cw_have() { command -v "$1" >/dev/null 2>&1; }
_cw_here() {
  _cw_d=${0%/*}
  [ "$_cw_d" = "$0" ] && _cw_d=.
  printf '%s' "$_cw_d"
}
_cw_log() { if _cw_have bwl_log; then bwl_log "$1" "$2"; fi; }

if ! _cw_have inplace_write; then
  for _cw_p in "${BWL_MODULE:-/data/adb/modules/bwl}/lib/inplace.sh" \
               "$(_cw_here)/inplace.sh" "$(_cw_here)/../lib/inplace.sh"; do
    if [ -f "$_cw_p" ] && . "$_cw_p" 2>/dev/null; then break; fi
  done
  unset _cw_p
fi
if ! _cw_have ledger_append; then
  for _cw_p in "${BWL_MODULE:-/data/adb/modules/bwl}/lib/ledger.sh" \
               "$(_cw_here)/ledger.sh" "$(_cw_here)/../lib/ledger.sh"; do
    if [ -f "$_cw_p" ] && . "$_cw_p" 2>/dev/null; then break; fi
  done
  unset _cw_p
fi

_cw_usage() {
  case "${1:-}" in
    apply)
      printf 'usage: bwl apply [--dry-run]\n'
      printf '  按 state/desired.json 与 state/desired-layers.tsv 收敛，只纠正漂移包\n' ;;
    freeze|unfreeze)
      printf 'usage: bwl %s [--dry-run] [pkg...]\n' "$1"
      printf '  不带包名时作用于 state/desired.json 里的全部包\n' ;;
    *)
      printf 'usage: bwl %s [--dry-run] <pkg>...\n' "${1:-on}" ;;
  esac
  printf '  层（固定落盘顺序）：allowprohibit → oplusdoze → doze → optstatus → startnotify → startup\n'
  printf '  --dry-run      只打印计划与差异，零落盘\n'
  printf '  --no-prohibit  仅 off / freeze：移出 <allow> 但不写入 <prohibit>（off 不持久）\n'
  printf '  freeze 只关各层白名单，不动进程与组件状态\n'
}

_cw_is_num() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    0?*) return 1 ;;
  esac
  return 0
}

# _cw_put [sed -e ...]：把表达式应用到 $_CW_IN，写到 $_CW_OUT；无表达式时原样复制
_cw_put() {
  if [ "$#" -eq 0 ]; then
    cat "$_CW_IN" >"$_CW_OUT" || return 1
  else
    sed "$@" "$_CW_IN" >"$_CW_OUT" || return 1
  fi
}

# _cw_delta_check <out> <delta>：'+' 行的字面量必须出现在输出，'-' 行的必须消失，'~' 行的正则必须不匹配；
# 其余前缀（'i' 说明、'#' 备注）只用于展示
_cw_delta_check() {
  while IFS= read -r _cw_dc_l; do
    case "$_cw_dc_l" in
      '+ '*) _cw_dc_s=${_cw_dc_l#+ }; grep -q -F -e "$_cw_dc_s" "$1" || return 1 ;;
      '- '*) _cw_dc_s=${_cw_dc_l#- }; grep -q -F -e "$_cw_dc_s" "$1" && return 1 ;;
      '~ '*) _cw_dc_s=${_cw_dc_l#~ }; grep -q -E -e "$_cw_dc_s" "$1" && return 1 ;;
    esac
  done <"$2"
  return 0
}

# _cw_gen_allowprohibit <pkg> <in> <out> <delta> <on|off> <prohibit 0|1>
_cw_gen_allowprohibit() {
  _cw_pkg=$1; _CW_IN=$2; _CW_OUT=$3; _cw_dl=$4; _cw_mode=$5; _cw_ph=$6
  _cw_re=$(bwl_pkg_re "$_cw_pkg")
  set --
  if [ "$_cw_mode" = on ]; then
    if grep -q -F -e "<prohibit>$_cw_pkg</prohibit>" "$_CW_IN"; then
      set -- "$@" -e "s|<prohibit>${_cw_re}</prohibit>||g"
      printf '%s\n' "- <prohibit>$_cw_pkg</prohibit>" >>"$_cw_dl"
    fi
    if ! grep -q -F -e "<allow>$_cw_pkg</allow>" "$_CW_IN"; then
      set -- "$@" -e "s|</gs>|<allow>${_cw_re}</allow></gs>|"
      printf '%s\n' "+ <allow>$_cw_pkg</allow>" >>"$_cw_dl"
    fi
  else
    if grep -q -F -e "<allow>$_cw_pkg</allow>" "$_CW_IN"; then
      set -- "$@" -e "s|<allow>${_cw_re}</allow>||g"
      printf '%s\n' "- <allow>$_cw_pkg</allow>" >>"$_cw_dl"
    fi
    if [ "$_cw_ph" = 1 ] && ! grep -q -F -e "<prohibit>$_cw_pkg</prohibit>" "$_CW_IN"; then
      set -- "$@" -e "s|</gs>|<prohibit>${_cw_re}</prohibit></gs>|"
      printf '%s\n' "+ <prohibit>$_cw_pkg</prohibit>" >>"$_cw_dl"
    fi
  fi
  _cw_put "$@"
}

# _cw_gen_oplusdoze <pkg> <in> <out> <delta> <on|off>
_cw_gen_oplusdoze() {
  _cw_pkg=$1; _CW_IN=$2; _CW_OUT=$3; _cw_dl=$4; _cw_mode=$5
  _cw_re=$(bwl_pkg_re "$_cw_pkg")
  set --
  if [ "$_cw_mode" = on ]; then
    if ! grep -q -F -e "<wl>$_cw_pkg</wl>" "$_CW_IN"; then
      set -- "$@" -e "s|</gs>|<wl>${_cw_re}</wl></gs>|"
      printf '%s\n' "+ <wl>$_cw_pkg</wl>" >>"$_cw_dl"
    fi
  else
    if grep -q -F -e "<wl>$_cw_pkg</wl>" "$_CW_IN"; then
      set -- "$@" -e "s|<wl>${_cw_re}</wl>||g"
      printf '%s\n' "- <wl>$_cw_pkg</wl>" >>"$_cw_dl"
    fi
  fi
  _cw_put "$@"
}

# _cw_gen_doze <pkg> <in> <out> <delta> <on|off>
_cw_gen_doze() {
  _cw_pkg=$1; _CW_IN=$2; _CW_OUT=$3; _cw_dl=$4; _cw_mode=$5
  _cw_re=$(bwl_pkg_re "$_cw_pkg")
  _cw_pat="^[[:space:]]*<wl n=\"${_cw_re}\"[[:space:]]*/>[[:space:]]*$"
  if [ "$_cw_mode" = on ]; then
    if grep -q -E -e "$_cw_pat" "$_CW_IN"; then
      _cw_put || return 1
    else
      awk -v ins="<wl n=\"$_cw_pkg\" />" '/<\/config>/ { print ins } { print }' "$_CW_IN" >"$_CW_OUT" || return 1
      printf '%s\n' "+ <wl n=\"$_cw_pkg\" />" >>"$_cw_dl"
    fi
  else
    if grep -q -E -e "$_cw_pat" "$_CW_IN"; then
      grep -v -E -e "$_cw_pat" "$_CW_IN" >"$_CW_OUT" || return 1
      printf '%s\n' "- <wl n=\"$_cw_pkg\" />" >>"$_cw_dl"
    else
      _cw_put || return 1
    fi
  fi
  return 0
}

# _cw_opt_value <pkg> <file> -> 原始值；无条目输出空
_cw_opt_value() {
  _cw_ov_re=$(bwl_pkg_re "$1")
  sed -n "s|.*<${_cw_ov_re}>\\([^<]*\\)</${_cw_ov_re}>.*|\\1|p" "$2" | head -n 1
}

# _cw_opt_new <old|""> <target> -> 新值（保留低 2 位；无条目时低 2 位取 1）
_cw_opt_new() {
  _cw_on_l=1
  if [ -n "$1" ]; then _cw_on_l=$(( $1 & 3 )); fi
  printf '%s' $(( ($2 & ~3) | _cw_on_l ))
}

# _cw_gen_optstatus <pkg> <in> <out> <delta> <on|off>
_cw_gen_optstatus() {
  _cw_pkg=$1; _CW_IN=$2; _CW_OUT=$3; _cw_dl=$4; _cw_mode=$5
  _cw_re=$(bwl_pkg_re "$_cw_pkg")
  if [ "$_cw_mode" = on ]; then _cw_t=${BWL_OPTSTATUS_ON:-5}; else _cw_t=${BWL_OPTSTATUS_OFF:-1}; fi
  if ! _cw_is_num "$_cw_t"; then _cw_err "optstatus 目标值非法：$_cw_t"; return 1; fi
  _cw_v=$(_cw_opt_value "$_cw_pkg" "$_CW_IN")
  if [ -z "$_cw_v" ]; then
    if grep -q -F -e "<$_cw_pkg>" "$_CW_IN"; then
      _cw_err "optstatus 条目无法解析：$_cw_pkg"; return 1
    fi
    if [ "$_cw_mode" = off ]; then
      _cw_put || return 1
      printf '%s\n' '# optstatus 无条目：off 不新建' >>"$_cw_dl"
      return 0
    fi
    _cw_nv=$(_cw_opt_new "" "$_cw_t")
    _cw_put -e "s|</pkgStatus>|<${_cw_re}>${_cw_nv}</${_cw_re}></pkgStatus>|" || return 1
    printf '%s\n' "+ <$_cw_pkg>$_cw_nv</$_cw_pkg>" >>"$_cw_dl"
    return 0
  fi
  if ! _cw_is_num "$_cw_v"; then _cw_err "optstatus 现值非法：$_cw_pkg=$_cw_v"; return 1; fi
  _cw_nv=$(_cw_opt_new "$_cw_v" "$_cw_t")
  if [ "$_cw_nv" = "$_cw_v" ]; then
    _cw_put || return 1
    return 0
  fi
  _cw_put -e "s|<${_cw_re}>${_cw_v}</${_cw_re}>|<${_cw_re}>${_cw_nv}</${_cw_re}>|" || return 1
  printf '%s\n' "- <$_cw_pkg>$_cw_v</$_cw_pkg>" >>"$_cw_dl"
  printf '%s\n' "+ <$_cw_pkg>$_cw_nv</$_cw_pkg>" >>"$_cw_dl"
  return 0
}

# startnotify 条目 <p att="pkg" /> 的正则（整包名精确）与存在性判断
_cw_sn_pat() { printf '%s' "<p att=\"$(bwl_pkg_re "$1")\"[[:space:]]*/>"; }
_cw_sn_has() { grep -q -E -e "$(_cw_sn_pat "$2")" "$1"; }

# _cw_gen_startnotify <pkg> <in> <out> <delta> <on|off>
_cw_gen_startnotify() {
  _cw_pkg=$1; _CW_IN=$2; _CW_OUT=$3; _cw_dl=$4; _cw_mode=$5
  _cw_re=$(bwl_pkg_re "$_cw_pkg")
  _cw_pat="<p att=\"${_cw_re}\"[[:space:]]*/>"
  if [ "$_cw_mode" = on ]; then
    if grep -q -E -e "$_cw_pat" "$_CW_IN"; then
      _cw_put || return 1
    else
      _cw_put -e "s|</gs>|<p att=\"${_cw_re}\" /></gs>|" || return 1
      printf '%s\n' "+ <p att=\"$_cw_pkg\" />" >>"$_cw_dl"
    fi
  else
    if grep -q -E -e "$_cw_pat" "$_CW_IN"; then
      _cw_put -e "s|${_cw_pat}||g" || return 1
      printf '%s\n' "- <p att=\"$_cw_pkg\" />" >>"$_cw_dl"
    else
      _cw_put || return 1
    fi
  fi
  return 0
}

# startup 限制条目：<prevent … pkg="PKG" …> 所在整行（整包名精确；含 # 的复合值不匹配）
_cw_sp_pat() {
  printf '%s' "^[[:space:]]*<prevent[[:space:]].*pkg[[:space:]]*=[[:space:]]*\"$(bwl_pkg_re "$1")\""
}
_cw_sp_has() { grep -q -E -e "$(_cw_sp_pat "$2")" "$1"; }

# _cw_gen_startup <pkg> <in> <out> <delta> <mode>（只用于 on：整行移除）
_cw_gen_startup() {
  _cw_pkg=$1; _CW_IN=$2; _CW_OUT=$3; _cw_dl=$4
  _cw_pat=$(_cw_sp_pat "$_cw_pkg")
  if grep -q -E -e "$_cw_pat" "$_CW_IN"; then
    grep -v -E -e "$_cw_pat" "$_CW_IN" >"$_CW_OUT"
    if [ ! -s "$_CW_OUT" ]; then _cw_err "startup 移除后内容为空，拒绝：$_cw_pkg"; return 1; fi
    printf '%s\n' "~ $_cw_pat" >>"$_cw_dl"
    printf '%s\n' "i 移除整行 <prevent … pkg=\"$_cw_pkg\" …>" >>"$_cw_dl"
  else
    _cw_put || return 1
  fi
  return 0
}

# _cw_fold <tag> <gen> <src> <delta> <mode> <ph>：把各包的改动依次折叠进一份缓冲；结果路径放在 $_cw_fold_out
_cw_fold() {
  _cw_f_tag=$1; _cw_f_gen=$2; _cw_f_cur=$3; _cw_f_delta=$4; _cw_f_mode=$5; _cw_f_ph=$6
  for _cw_pkg in $_cw_pkgs; do
    _cw_f_out="$_cw_w/$_cw_f_tag.$_cw_pkg.buf"
    _cw_f_dl="$_cw_w/$_cw_f_tag.$_cw_pkg.delta"
    : >"$_cw_f_dl"
    "$_cw_f_gen" "$_cw_pkg" "$_cw_f_cur" "$_cw_f_out" "$_cw_f_dl" "$_cw_f_mode" "$_cw_f_ph" || return 1
    if ! _cw_delta_check "$_cw_f_out" "$_cw_f_dl"; then
      _cw_err "$_cw_f_tag 差异自检失败：$_cw_pkg"
      return 1
    fi
    if [ "$(_bwl_sha256 "$_cw_f_out")" = "$(_bwl_sha256 "$_cw_f_cur")" ]; then
      rm -f -- "$_cw_f_out"
      grep '^#' "$_cw_f_dl" >>"$_cw_f_delta" 2>/dev/null || :
      : >"$_cw_f_dl"
    else
      _cw_f_cur=$_cw_f_out
      cat "$_cw_f_dl" >>"$_cw_f_delta"
    fi
  done
  _cw_fold_out=$_cw_f_cur
  return 0
}

# _cw_plan_one <layer> <file> <sha_before> <buf> <delta>：buf 与原文件不同 → 进计划，否则进跳过
_cw_plan_one() {
  _cw_po_layer=$1; _cw_po_file=$2; _cw_po_sb=$3; _cw_po_buf=$4; _cw_po_delta=$5
  if [ "$_cw_po_buf" != "$_cw_po_file" ]; then
    _cw_sa=$(_bwl_sha256 "$_cw_po_buf") || return 1
    printf '%s|%s|%s|%s|%s|%s\n' "$_cw_po_layer" "$_cw_po_file" "$_cw_po_sb" "$_cw_sa" "$_cw_po_buf" "$_cw_po_delta" >>"$_cw_w/plan"
    _cw_n=$((_cw_n + 1))
  else
    printf '%s|%s|\n' "$_cw_po_layer" "$_cw_po_file" >>"$_cw_w/skip"
  fi
  return 0
}

# 单文件层（allowprohibit / oplusdoze / doze / optstatus）
_cw_plan_single() {
  _cw_ps_layer=$1
  _cw_file=$(head -n 1 "$_cw_w/files.$_cw_ps_layer")
  if [ -z "$_cw_file" ] || [ ! -f "$_cw_file" ] || [ ! -r "$_cw_file" ]; then
    _cw_err "层文件不可读：$_cw_ps_layer $_cw_file"
    return 1
  fi
  _cw_sb=$(_bwl_sha256 "$_cw_file") || { _cw_err "sha256 失败：$_cw_file"; return 1; }
  _cw_delta="$_cw_w/delta.$_cw_ps_layer"
  : >"$_cw_delta"
  _cw_fold "$_cw_ps_layer" "_cw_gen_$_cw_ps_layer" "$_cw_file" "$_cw_delta" "$_cw_dir" "$_cw_ph" || return 1
  _cw_plan_one "$_cw_ps_layer" "$_cw_file" "$_cw_sb" "$_cw_fold_out" "$_cw_delta" || return 1
  if [ "$_cw_ps_layer" = doze ] && [ "$_cw_ds" = 1 ] && [ "$_cw_fold_out" != "$_cw_file" ]; then
    for _cw_pkg in $_cw_pkgs; do
      if grep -q -e '^+ ' "$_cw_w/doze.$_cw_pkg.delta" 2>/dev/null; then
        printf '+|%s\n' "$_cw_pkg" >>"$_cw_w/dumpsys"
      elif grep -q -e '^- ' "$_cw_w/doze.$_cw_pkg.delta" 2>/dev/null; then
        printf '-|%s\n' "$_cw_pkg" >>"$_cw_w/dumpsys"
      fi
    done
  fi
  return 0
}

# startnotify：not_restrict 与 startinfo_white 写入前一致时共用同一份生成内容；不一致时各自只改目标包；notify_whitelist 独立生成
_cw_plan_startnotify() {
  _cw_sn_i=0
  _cw_pairbuf=
  _cw_pairsrc=
  _cw_pairdelta=
  _cw_src_sb=
  while IFS= read -r _cw_file; do
    [ -n "$_cw_file" ] || continue
    if [ ! -f "$_cw_file" ] || [ ! -r "$_cw_file" ]; then
      _cw_err "层文件不可读：startnotify $_cw_file"
      return 1
    fi
    _cw_sn_i=$((_cw_sn_i + 1))
    _cw_sb=$(_bwl_sha256 "$_cw_file") || return 1
    _cw_delta="$_cw_w/delta.startnotify.$_cw_sn_i"
    : >"$_cw_delta"
    case "${_cw_file##*/}" in
      *startinfo_white*) _cw_role=pair ;;
      *not_restrict*) _cw_role=src ;;
      *) _cw_role=own ;;
    esac
    if [ "$_cw_role" = src ] || { [ "$_cw_role" = pair ] && [ -z "$_cw_pairbuf" ]; }; then
      _cw_fold "startnotify.$_cw_sn_i" _cw_gen_startnotify "$_cw_file" "$_cw_delta" "$_cw_dir" "$_cw_ph" || return 1
      _cw_pairbuf=$_cw_fold_out
      _cw_pairsrc=$_cw_file
      _cw_pairdelta=$_cw_delta
      _cw_src_sb=$_cw_sb
      _cw_plan_one startnotify "$_cw_file" "$_cw_sb" "$_cw_pairbuf" "$_cw_delta" || return 1
      continue
    fi
    if [ "$_cw_role" = pair ]; then
      if [ "$_cw_sb" != "$_cw_src_sb" ]; then
        printf '%s\n' "i 写入前 ${_cw_file##*/} 与 ${_cw_pairsrc##*/} 已不一致：只同步目标包条目，其余差异不动" >>"$_cw_delta"
        printf '%s\n' "startnotify: ${_cw_file##*/} 与 ${_cw_pairsrc##*/} 写入前已不一致，只同步目标包条目" >>"$_cw_w/warnings"
      fi
      _cw_need=0
      for _cw_pkg in $_cw_pkgs; do
        if _cw_sn_has "$_cw_file" "$_cw_pkg"; then _cw_has=1; else _cw_has=0; fi
        if [ "$_cw_dir" = on ] && [ "$_cw_has" = 0 ]; then _cw_need=1; fi
        if [ "$_cw_dir" = off ] && [ "$_cw_has" = 1 ]; then _cw_need=1; fi
      done
      if [ "$_cw_need" = 1 ]; then
        if [ "$_cw_sb" = "$_cw_src_sb" ]; then
          _cw_buf="$_cw_w/startnotify.$_cw_sn_i.pair.buf"
          if ! cp -- "$_cw_pairbuf" "$_cw_buf"; then
            _cw_err "无法生成同步内容：$_cw_file"
            return 1
          fi
          if [ -n "$_cw_pairdelta" ]; then cat "$_cw_pairdelta" >>"$_cw_delta"; fi
          printf '%s\n' "i 与 ${_cw_pairsrc##*/} 写入同一份生成内容" >>"$_cw_delta"
          _cw_plan_one startnotify "$_cw_file" "$_cw_sb" "$_cw_buf" "$_cw_delta" || return 1
        else
          # 写入前已不一致：只按本文件现状折叠目标包，保留其它差异
          _cw_fold "startnotify.$_cw_sn_i.pair" _cw_gen_startnotify "$_cw_file" "$_cw_delta" "$_cw_dir" "$_cw_ph" || return 1
          _cw_plan_one startnotify "$_cw_file" "$_cw_sb" "$_cw_fold_out" "$_cw_delta" || return 1
        fi
      else
        printf 'startnotify|%s|\n' "$_cw_file" >>"$_cw_w/skip"
      fi
      continue
    fi
    _cw_fold "startnotify.$_cw_sn_i" _cw_gen_startnotify "$_cw_file" "$_cw_delta" "$_cw_dir" "$_cw_ph" || return 1
    _cw_plan_one startnotify "$_cw_file" "$_cw_sb" "$_cw_fold_out" "$_cw_delta" || return 1
  done <"$_cw_w/files.startnotify"
  return 0
}

# startup：on 只移除 elsa 的 <prevent pkg="PKG"> 整行；其余文件永不动；off 不新增；写入受 BWL_ALLOW_STARTUP_WRITE 门控
_cw_plan_startup() {
  _cw_su_i=0
  while IFS= read -r _cw_file; do
    [ -n "$_cw_file" ] || continue
    if [ ! -f "$_cw_file" ] || [ ! -r "$_cw_file" ]; then
      _cw_err "层文件不可读：startup $_cw_file"
      return 1
    fi
    _cw_su_i=$((_cw_su_i + 1))
    _cw_sb=$(_bwl_sha256 "$_cw_file") || return 1
    _cw_delta="$_cw_w/delta.startup.$_cw_su_i"
    : >"$_cw_delta"
    case "${_cw_file##*/}" in
      *elsa*) _cw_role=elsa ;;
      *) _cw_role=keep ;;
    esac
    if [ "$_cw_dir" = off ]; then
      printf 'startup|%s|off 不新增任何条目\n' "$_cw_file" >>"$_cw_w/skip"
      continue
    fi
    if [ "$_cw_role" = keep ]; then
      printf 'startup|%s|放行型条目永不移除（on 也不动）\n' "$_cw_file" >>"$_cw_w/skip"
      continue
    fi
    _cw_c=0
    for _cw_pkg in $_cw_pkgs; do
      if _cw_sp_has "$_cw_file" "$_cw_pkg"; then _cw_c=$((_cw_c + 1)); fi
    done
    if [ "$_cw_c" -eq 0 ]; then
      printf 'startup|%s|无该包的 <prevent> 条目\n' "$_cw_file" >>"$_cw_w/skip"
      continue
    fi
    if [ "${BWL_ALLOW_STARTUP_WRITE:-0}" != 1 ]; then
      printf 'startup|%s|门控关闭（BWL_ALLOW_STARTUP_WRITE=0）：本可移除 %s 个 <prevent> 条目\n' "$_cw_file" "$_cw_c" >>"$_cw_w/skip"
      printf '%s\n' "startup 层有 $_cw_c 个 <prevent> 条目可移除，但 BWL_ALLOW_STARTUP_WRITE=0，未写入（${_cw_file##*/}）" >>"$_cw_w/gate"
      continue
    fi
    _cw_fold "startup.$_cw_su_i" _cw_gen_startup "$_cw_file" "$_cw_delta" on 0 || return 1
    _cw_plan_one startup "$_cw_file" "$_cw_sb" "$_cw_fold_out" "$_cw_delta" || return 1
  done <"$_cw_w/files.startup"
  return 0
}

# _cw_rollback：dumpsys 通道逆操作 + inplace_restore 全部已备份目标；已写过的文件补记账本/审计（尽力而为）
_cw_rollback() {
  _cw_rb_rc=0
  if [ -s "$_cw_work/dsdone" ]; then
    while IFS='|' read -r _cw_op _cw_pkg; do
      case "$_cw_op" in
        +) _cw_inv=- ;;
        *) _cw_inv=+ ;;
      esac
      if ! dumpsys deviceidle whitelist "$_cw_inv$_cw_pkg" >/dev/null 2>&1; then
        _cw_err "dumpsys 回滚失败：$_cw_inv$_cw_pkg"
        _cw_rb_rc=1
      fi
    done <"$_cw_work/dsdone"
  fi
  if [ -s "$_cw_work/backups" ]; then
    while IFS='|' read -r _cw_file _cw_id; do
      _cw_cur=$(_bwl_sha256 "$_cw_file" 2>/dev/null) || _cw_cur=-
      if inplace_restore "$_cw_id" "$_cw_file"; then
        printf 'ROLLBACK %s ok\n' "$_cw_file"
        _cw_sb=
        while IFS='|' read -r _cw_wf _cw_wsb; do
          if [ "$_cw_wf" = "$_cw_file" ]; then _cw_sb=$_cw_wsb; fi
        done <"$_cw_work/written"
        if [ -n "$_cw_sb" ]; then
          ledger_append "$_cw_file" "$_cw_cur" "$_cw_sb" rollback ||
            _cw_err "回滚记账失败（文件已恢复）：$_cw_file"
          bwl_audit "$_cw_file" "$_cw_cmdlabel:rollback" "$_cw_cur" "$_cw_sb" || :
        fi
      else
        _cw_err "回滚失败：$_cw_file（备份 id $_cw_id）"
        _cw_rb_rc=1
      fi
    done <"$_cw_work/backups"
  fi
  return "$_cw_rb_rc"
}

# _cw_desired_update：把本命令的包写进 $BWL_DATA/state/desired.json（保留其它包；值为 on / off）
_cw_desired_update() {
  _cw_du_file="$BWL_DATA/state/desired.json"
  _cw_du_new="$_cw_work/desired.new"
  mkdir -p -- "$BWL_DATA/state" 2>/dev/null || { _cw_err "无法创建 $BWL_DATA/state"; return 1; }
  if _cw_have bwl_desired_pairs; then
    bwl_desired_pairs >"$_cw_work/pairs" 2>/dev/null || : >"$_cw_work/pairs"
  else
    : >"$_cw_work/pairs"
  fi
  : >"$_cw_du_new" || return 1
  printf '{"packages":{' >>"$_cw_du_new" || return 1
  _cw_du_first=1
  while IFS=' ' read -r _cw_du_p _cw_du_s; do
    [ -n "$_cw_du_p" ] || continue
    _cw_du_keep=1
    for _cw_pkg in $_cw_pkgs; do
      if [ "$_cw_pkg" = "$_cw_du_p" ]; then _cw_du_keep=0; fi
    done
    [ "$_cw_du_keep" = 1 ] || continue
    if [ "$_cw_du_first" = 1 ]; then _cw_du_first=0; else printf ',' >>"$_cw_du_new"; fi
    printf '"%s":"%s"' "$_cw_du_p" "$_cw_du_s" >>"$_cw_du_new"
  done <"$_cw_work/pairs"
  for _cw_pkg in $_cw_pkgs; do
    if [ "$_cw_du_first" = 1 ]; then _cw_du_first=0; else printf ',' >>"$_cw_du_new"; fi
    printf '"%s":"%s"' "$_cw_pkg" "$_cw_dir" >>"$_cw_du_new"
  done
  printf '}}\n' >>"$_cw_du_new" || return 1
  cat "$_cw_du_new" >"$_cw_du_file" || return 1
  _cw_desired_layer_clear || return 1
  sync
  return 0
}

# _cw_desired_remove：只移除本次 _cw_pkgs 的整包目标，其它条目保留
_cw_desired_remove() {
  _cw_du_file="$BWL_DATA/state/desired.json"
  [ -f "$_cw_du_file" ] || return 0
  _cw_du_new="$_cw_work/desired.new"
  mkdir -p -- "$BWL_DATA/state" 2>/dev/null || { _cw_err "无法创建 $BWL_DATA/state"; return 1; }
  if _cw_have bwl_desired_pairs; then
    bwl_desired_pairs >"$_cw_work/pairs" 2>/dev/null || : >"$_cw_work/pairs"
  else
    : >"$_cw_work/pairs"
  fi
  : >"$_cw_du_new" || return 1
  printf '{"packages":{' >>"$_cw_du_new" || return 1
  _cw_du_first=1
  while IFS=' ' read -r _cw_du_p _cw_du_s; do
    [ -n "$_cw_du_p" ] || continue
    _cw_du_keep=1
    for _cw_pkg in $_cw_pkgs; do
      if [ "$_cw_pkg" = "$_cw_du_p" ]; then _cw_du_keep=0; fi
    done
    [ "$_cw_du_keep" = 1 ] || continue
    if [ "$_cw_du_first" = 1 ]; then _cw_du_first=0; else printf ',' >>"$_cw_du_new"; fi
    printf '"%s":"%s"' "$_cw_du_p" "$_cw_du_s" >>"$_cw_du_new"
  done <"$_cw_work/pairs"
  printf '}}\n' >>"$_cw_du_new" || return 1
  cat "$_cw_du_new" >"$_cw_du_file" || return 1
  sync
  return 0
}

# _cw_desired_layer_clear：移除本次 _cw_pkgs 在 desired-layers.tsv 的逐层目标
_cw_desired_layer_clear() {
  _cwl_file="$BWL_DATA/state/desired-layers.tsv"
  [ -f "$_cwl_file" ] || return 0
  _cwl_new="$_cw_work/layers.new"
  _cwl_ex="$_cw_work/layers.exclude"
  : >"$_cwl_ex" || return 1
  for _cwl_p in $_cw_pkgs; do
    printf '%s\n' "$_cwl_p" >>"$_cwl_ex" || return 1
  done
  _cwl_tab=$(printf '\t')
  awk -F "$_cwl_tab" 'NR==FNR { skip[$1]=1; next } !($1 in skip) { print }' "$_cwl_ex" "$_cwl_file" >"$_cwl_new" || return 1
  LC_ALL=C sort -u "$_cwl_new" >"$_cw_work/layers.sorted" 2>/dev/null || { _cw_err "无法整理逐层目标"; return 1; }
  cat "$_cw_work/layers.sorted" >"$_cwl_file" || return 1
  return 0
}

# _cw_desired_layer_record：把本次 _CW_LAYER_DIRS 合并进 desired-layers.tsv（保留同包其它层目标）
_cw_desired_layer_record() {
  _cwl_file="$BWL_DATA/state/desired-layers.tsv"
  _cwl_new="$_cw_work/layers.new"
  _cwl_keys="$_cw_work/layers.keys"
  mkdir -p -- "$BWL_DATA/state" 2>/dev/null || { _cw_err "无法创建 $BWL_DATA/state"; return 1; }
  : >"$_cwl_new" || return 1
  : >"$_cwl_keys" || return 1
  for _cwl_p in $_cw_pkgs; do
    for _cwl_s in ${_CW_LAYER_DIRS:-}; do
      _cwl_l=${_cwl_s%%=*}
      _cwl_d=${_cwl_s#*=}
      case "$_cwl_l" in doze|optstatus|allowprohibit|oplusdoze|startnotify|startup) ;; *) continue ;; esac
      case "$_cwl_d" in on|off) ;; *) continue ;; esac
      [ "$_cwl_l" = startup ] && [ "$_cwl_d" = off ] && continue
      printf '%s|%s\n' "$_cwl_p" "$_cwl_l" >>"$_cwl_keys" || return 1
    done
  done
  _cwl_tab=$(printf '\t')
  if [ -f "$_cwl_file" ]; then
    if [ -s "$_cwl_keys" ]; then
      awk -F "$_cwl_tab" 'NR==FNR { skip[$1]=1; next } { k=$1 "|" $2; if (!(k in skip)) print }' "$_cwl_keys" "$_cwl_file" >"$_cwl_new" || return 1
    else
      cat "$_cwl_file" >"$_cwl_new" || return 1
    fi
  fi
  for _cwl_p in $_cw_pkgs; do
    for _cwl_s in ${_CW_LAYER_DIRS:-}; do
      _cwl_l=${_cwl_s%%=*}
      _cwl_d=${_cwl_s#*=}
      case "$_cwl_l" in doze|optstatus|allowprohibit|oplusdoze|startnotify|startup) ;; *) continue ;; esac
      case "$_cwl_d" in on|off) ;; *) continue ;; esac
      [ "$_cwl_l" = startup ] && [ "$_cwl_d" = off ] && continue
      printf '%s\t%s\t%s\n' "$_cwl_p" "$_cwl_l" "$_cwl_d" >>"$_cwl_new" || return 1
    done
  done
  LC_ALL=C sort -u "$_cwl_new" >"$_cw_work/layers.sorted" || return 1
  cat "$_cw_work/layers.sorted" >"$_cwl_file" || return 1
  sync
  return 0
}

_cw_desired_layer_update() {
  _cw_desired_remove || return 1
  _cw_desired_layer_record || return 1
}

_cw_desired_commit() {
  case "${_CW_DESIRED_MODE:-update}" in
    keep) return 0 ;;
    remove) _cw_desired_remove ;;
    layer) _cw_desired_layer_update ;;
    *) _cw_desired_update ;;
  esac
}

# _cw_layer_dir <layer> -> on/off for layer mode; returns 1 when not selected
_cw_layer_dir() {
  _cld_l=$1
  for _cld_s in ${_CW_LAYER_DIRS:-}; do
    case "$_cld_s" in
      "$_cld_l=on") printf 'on\n'; return 0 ;;
      "$_cld_l=off") printf 'off\n'; return 0 ;;
    esac
  done
  return 1
}

# _cw_desired_pkgs -> desired.json 里值为 on / off 的包（去重，空格分隔）
_cw_desired_pkgs() {
  bwl_desired_pairs 2>/dev/null | while IFS=' ' read -r _cw_dp_p _cw_dp_s; do
    case "$_cw_dp_s" in
      on|off) ;;
      *) continue ;;
    esac
    bwl_pkg_valid "$_cw_dp_p" || continue
    printf '%s\n' "$_cw_dp_p"
  done | awk '!seen[$0]++' | tr '\n' ' '
}

_cw_mkwork() {
  _cw_work=
  if [ "$1" = 1 ]; then
    _cw_work=$(mktemp -d "${TMPDIR:-/tmp}/bwl-cw.XXXXXX" 2>/dev/null) || _cw_work=
    if [ -z "$_cw_work" ] && [ -n "${BWL_DATA:-}" ]; then
      _cw_work=$(mktemp -d "$BWL_DATA/queue/cw.XXXXXX" 2>/dev/null) || _cw_work=
    fi
  else
    _bwl_data_ready || return 1
    _cw_work=$(mktemp -d "$BWL_DATA/queue/cw.XXXXXX" 2>/dev/null) || _cw_work=
  fi
  if [ -z "$_cw_work" ]; then
    _cw_err "无法创建临时目录"
    return 1
  fi
  return 0
}
_cw_rmwork() {
  if [ -n "${_cw_work:-}" ]; then rm -rf -- "$_cw_work"; fi
  _cw_work=
}

# _cw_safe_reason：safe-mode 置位来源（任一存在即置位）；未置位返回 1
_cw_safe_reason() {
  if [ -n "${BWL_DATA:-}" ] && [ -f "$BWL_DATA/state/safe-mode" ]; then
    _csr_t=$(head -n 1 "$BWL_DATA/state/safe-mode" 2>/dev/null)
    printf '%s' "${_csr_t:-state/safe-mode}"
    return 0
  fi
  _csr_mod="${BWL_MODULE:-/data/adb/modules/bwl}"
  if [ -e "$_csr_mod/safe-mode/ON" ]; then printf '%s' 'module/safe-mode/ON'; return 0; fi
  if [ -e "$_csr_mod/disable" ]; then printf '%s' 'module/disable'; return 0; fi
  return 1
}

# _cw_safe_guard <act> <dry 0|1>：返回 0 可继续 / 1 拒绝写入 / 2 dry-run 已打印提示
_cw_safe_guard() {
  _csg_r=$(_cw_safe_reason) || return 0
  if [ "$2" = 1 ]; then
    printf 'NOTE %s: safe-mode 置位（%s）：dry-run 只打印提示，不写入\n' "$1" "$_csg_r"
    return 2
  fi
  _cw_err "$1: safe-mode 置位（$_csg_r），拒绝写入"
  return 1
}

# _cw_gate：写前基线门禁（CONTRACT §6 第 0 步，F1 修订）——只看 orig 基线元数据（bwl_touched_state）；
# ledger 不一致 / desired.json 不可解析只警告，不阻断。失败返回 1（零写入）。
_cw_gate() {
  _cg_man="$BWL_DATA/backups/orig/manifest.tsv"
  if [ ! -f "$_cg_man" ]; then
    _cw_err "$_cw_act: 写前基线门禁拒绝（零写入）：没有 backups/orig/manifest.tsv 基线；先执行 bwl backup --orig，或重启让 service.sh 建基线"
    return 1
  fi
  _cg_tch=$(bwl_touched_state 2>/dev/null) || _cg_tch="true|bwl_touched_state 调用失败"
  _cg_flag=${_cg_tch%%"|"*}
  _cg_note=${_cg_tch#*"|"}
  if [ "$_cg_flag" != false ]; then
    _cw_err "$_cw_act: 写前基线门禁拒绝（零写入）：backups/orig/manifest.tsv 与现状不一致（$_cg_note）；先看 bwl doctor，必要时 bwl restore / bwl revert-all"
    return 1
  fi
  if _cw_have ledger_verify_all; then
    if ! ledger_verify_all >/dev/null 2>&1; then
      _cw_err "WARN $_cw_act: ledger 与现状不一致（不阻断写入；可看 bwl doctor）"
    fi
  fi
  return 0
}

# _cw_post_doctor：写后只读 doctor。ledger 检查按「本次写入已记账」判定；
# desired.json 不可解析留给第 7 步重写。其它 FAIL 一律失败。
_cw_post_doctor() {
  if bwl_doctor >"$_cw_w/doctor.post" 2>&1; then return 0; fi
  _cw_pd_bad=0
  while IFS= read -r _cw_pd_l; do
    case "$_cw_pd_l" in
      'FAIL  ledger_verify_all reported a mismatch')
        while IFS='|' read -r _cw_pd_layer _cw_pd_file _cw_pd_sb _cw_pd_sa _cw_pd_buf _cw_pd_delta; do
          [ -n "$_cw_pd_file" ] || continue
          if [ "$_cw_pd_layer" = doze ] && [ "$_cw_doze_ds_ok" = 1 ]; then continue; fi
          _cw_pd_cur=$(_bwl_sha256 "$_cw_pd_file" 2>/dev/null) || { _cw_pd_bad=1; continue; }
          _cw_pd_ll=$(ledger_last "$_cw_pd_file" 2>/dev/null) || { _cw_pd_bad=1; continue; }
          _cw_pd_exp=$(printf '%s\n' "$_cw_pd_ll" | awk -F'\t' '{print $4}')
          if [ "$_cw_pd_exp" != "$_cw_pd_cur" ]; then
            _cw_pd_bad=1
            _cw_err "写后账本核对失败：$_cw_pd_file（ledger=$_cw_pd_exp now=$_cw_pd_cur）"
          fi
        done <"$_cw_w/plan"
        ;;
      'FAIL  state/desired.json has no usable entries') ;;
      'FAIL'*) _cw_pd_bad=1 ;;
    esac
  done <"$_cw_w/doctor.post"
  return "$_cw_pd_bad"
}

# _cw_wait_doze_dsync <dumpsys-list-file>
# dumpsys 通道由 system_server 延迟落盘 deviceidle.xml（真机约 5 秒）。等待目标状态可见，
# 避免写后校验/WebUI 误报漂移；超时只告警，不撤销已经成功的 dumpsys。
_cw_wait_doze_dsync() {
  _cwd_f=$1
  [ -s "$_cwd_f" ] || return 0
  if [ -n "${BWL_FIXTURES:-}" ] && [ -z "${BWL_DUMPSYS_WAIT_SECS:-}" ]; then return 0; fi
  _cwd_s=${BWL_DUMPSYS_WAIT_SECS:-10}
  case "$_cwd_s" in ''|*[!0-9]*) _cwd_s=10 ;; esac
  [ "$_cwd_s" -gt 0 ] || return 0
  _cwd_left=$((_cwd_s * 4))
  while :; do
    _cwd_all=1
    while IFS='|' read -r _cwd_op _cwd_pkg; do
      [ -n "$_cwd_pkg" ] || continue
      case "$_cwd_op" in
        +) _cwd_want=on ;;
        -) _cwd_want=off ;;
        *) continue ;;
      esac
      [ "$(bwl_layer_state doze "$_cwd_pkg")" = "$_cwd_want" ] || _cwd_all=0
    done <"$_cwd_f"
    [ "$_cwd_all" = 1 ] && return 0
    if [ "$_cwd_left" -le 0 ]; then
      _cw_log WARN "doze: dumpsys 已执行但 deviceidle.xml 未在 ${_cwd_s}s 内反映目标状态（继续；系统稍后落盘）"
      return 0
    fi
    _cwd_left=$((_cwd_left - 1))
    sleep 0.25 2>/dev/null || sleep 1
  done
}

# _cw_run <act> <dir on|off> <dry 0|1> <prohibit 0|1> <pkgs>
_cw_run() {
  _cw_act=$1; _cw_dir=$2; _cw_dry=$3; _cw_ph=$4; _cw_pkgs=$5
  _cw_w=$_cw_work
  _cw_default_dir=$_cw_dir
  _cw_cmdlabel="$_cw_act:$(printf '%s' "$_cw_pkgs" | sed 's/^ //; s/ /,/g')"
  _cw_safe_guard "$_cw_act" "$_cw_dry"
  _cw_sg_rc=$?
  if [ "$_cw_sg_rc" = 1 ]; then return 1; fi
  if [ "$_cw_sg_rc" = 2 ]; then return 0; fi
  _cw_ds=0
  if [ "$(bwl_channel)" = dumpsys ] && command -v dumpsys >/dev/null 2>&1; then _cw_ds=1; fi
  _cw_doze_ds_ok=0
  : >"$_cw_w/plan"
  : >"$_cw_w/skip"
  : >"$_cw_w/dumpsys"
  : >"$_cw_w/gate"
  : >"$_cw_w/warnings"

  # 1) 生成候选内容（多包按顺序折叠进同一份缓冲）
  _cw_n=0
  for _cw_layer in $_CW_LAYERS; do
    if [ -n "${_CW_LAYER_DIRS:-}" ]; then
      _cw_dir=$(_cw_layer_dir "$_cw_layer") || continue
    else
      _cw_dir=$_cw_default_dir
    fi
    if ! bwl_layer_path "$_cw_layer" >"$_cw_w/files.$_cw_layer" 2>/dev/null; then
      _cw_err "未知层：$_cw_layer"
      return 1
    fi
    case "$_cw_layer" in
      startnotify) _cw_plan_startnotify || return 1 ;;
      startup) _cw_plan_startup || return 1 ;;
      *) _cw_plan_single "$_cw_layer" || return 1 ;;
    esac
  done
  _cw_dir=$_cw_default_dir

  if [ "$_cw_dry" = 1 ]; then
    while IFS='|' read -r _cw_layer _cw_file _cw_sb _cw_sa _cw_buf _cw_delta; do
      printf 'PLAN %s %s %s %s\n' "$_cw_layer" "$_cw_file" "$_cw_sb" "$_cw_sa"
      if [ -f "$_cw_delta" ]; then
        while IFS= read -r _cw_l; do printf '  %s\n' "$_cw_l"; done <"$_cw_delta"
      fi
    done <"$_cw_w/plan"
    if [ -s "$_cw_w/dumpsys" ]; then
      while IFS='|' read -r _cw_op _cw_pkg; do
        printf 'PLAN dumpsys %s%s\n' "$_cw_op" "$_cw_pkg"
      done <"$_cw_w/dumpsys"
    fi
    while IFS='|' read -r _cw_layer _cw_file _cw_note; do
      printf 'SKIP %s %s\n' "$_cw_layer" "$_cw_file"
      if [ -n "$_cw_note" ]; then printf '  i %s\n' "$_cw_note"; fi
      if [ -f "$_cw_w/delta.$_cw_layer" ]; then
        while IFS= read -r _cw_l; do
          case "$_cw_l" in '#'*) printf '  %s\n' "$_cw_l" ;; esac
        done <"$_cw_w/delta.$_cw_layer"
      fi
    done <"$_cw_w/skip"
    printf 'DRY-RUN %s: %s file(s) would change; nothing written\n' "$_cw_act" "$_cw_n"
    return 0
  fi

  if [ -s "$_cw_w/gate" ]; then
    while IFS= read -r _cw_l; do _cw_err "$_cw_act: $_cw_l"; done <"$_cw_w/gate"
  fi

  # 2) 写前基线门禁（零写入拒绝；no-op 也先过门禁，F3）
  _cw_gate || return 1
  if [ -s "$_cw_w/warnings" ]; then
    while IFS= read -r _cw_warn; do _cw_log WARN "$_cw_warn"; done <"$_cw_w/warnings"
  fi
  if [ "$_cw_n" -eq 0 ]; then
    _cw_desired_commit || return 1
    printf 'OK %s: 0 file(s) written (already in target state)\n' "$_cw_act"
    return 0
  fi

  # 3) 备份全部目标文件
  : >"$_cw_w/backups"
  while IFS='|' read -r _cw_layer _cw_file _cw_sb _cw_sa _cw_buf _cw_delta; do
    _cw_id=$(inplace_backup "$_cw_file" 2>>"$_cw_w/err") || {
      _cw_err "备份失败：$_cw_file"
      _cw_rollback || _cw_err "回滚未完全成功，请人工核对"
      return 1
    }
    printf '%s|%s\n' "$_cw_file" "$_cw_id" >>"$_cw_w/backups"
  done <"$_cw_w/plan"

  # 4) 按固定层序落盘
  : >"$_cw_w/written"
  : >"$_cw_w/dsdone"
  _cw_fail=0
  while IFS='|' read -r _cw_layer _cw_file _cw_sb _cw_sa _cw_buf _cw_delta; do
    _cw_skip=0
    if [ "$_cw_layer" = doze ] && [ -s "$_cw_w/dumpsys" ]; then
      _cw_ok=1
      : >"$_cw_w/dsnew"
      while IFS='|' read -r _cw_op _cw_pkg; do
        if dumpsys deviceidle whitelist "$_cw_op$_cw_pkg" >/dev/null 2>&1; then
          printf '%s|%s\n' "$_cw_op" "$_cw_pkg" >>"$_cw_w/dsnew"
          printf 'WROTE dumpsys %s%s\n' "$_cw_op" "$_cw_pkg"
        else
          _cw_ok=0
        fi
      done <"$_cw_w/dumpsys"
      if [ "$_cw_ok" = 1 ]; then
        cat "$_cw_w/dsnew" >>"$_cw_w/dsdone"
        _cw_doze_ds_ok=1
        _cw_skip=1
      else
        # 部分成功（或全部失败）：先逆操作本次已成功的 dumpsys 项，再兜底原地写（F4）
        while IFS='|' read -r _cw_op _cw_pkg; do
          case "$_cw_op" in +) _cw_inv=- ;; *) _cw_inv=+ ;; esac
          if ! dumpsys deviceidle whitelist "$_cw_inv$_cw_pkg" >/dev/null 2>&1; then
            _cw_err "dumpsys 部分失败逆操作失败：$_cw_inv$_cw_pkg"
            _cw_fail=1
          fi
        done <"$_cw_w/dsnew"
        if [ "$_cw_fail" != 0 ]; then break; fi
        _cw_log WARN "doze: dumpsys 通道部分/全部失败，已逆操作成功项，兜底原地写"
      fi
    fi
    if [ "$_cw_skip" = 0 ]; then
      bwl_meta_stash "$_cw_file"
      if ! inplace_write "$_cw_file" "$_cw_buf"; then
        _cw_err "原地写失败：$_cw_layer $_cw_file"
        printf '%s|%s\n' "$_cw_file" "$_cw_sb" >>"$_cw_w/written"
        _cw_fail=1
        break
      fi
      printf '%s|%s\n' "$_cw_file" "$_cw_sb" >>"$_cw_w/written"
      printf 'WROTE %s %s %s %s\n' "$_cw_layer" "$_cw_file" "$_cw_sb" "$_cw_sa"
      _cw_log INFO "$_cw_act $_cw_layer $_cw_file $_cw_sb $_cw_sa"
    fi
  done <"$_cw_w/plan"

  if [ "$_cw_fail" = 0 ] && [ -s "$_cw_w/dsdone" ]; then
    _cw_wait_doze_dsync "$_cw_w/dsdone"
  fi

  # 5) 逐文件 verify + ledger + audit
  if [ "$_cw_fail" = 0 ]; then
    while IFS='|' read -r _cw_layer _cw_file _cw_sb _cw_sa _cw_buf _cw_delta; do
      if [ "$_cw_layer" = doze ] && [ "$_cw_doze_ds_ok" = 1 ]; then continue; fi
      if ! inplace_verify "$_cw_file" "$_cw_sa"; then
        _cw_err "校验失败：$_cw_layer $_cw_file"
        _cw_fail=1
        break
      fi
      if ! ledger_append "$_cw_file" "$_cw_sb" "$_cw_sa" ok; then
        _cw_err "账本写入失败：$_cw_file"
        _cw_fail=1
        break
      fi
      if ! bwl_audit "$_cw_file" "$_cw_cmdlabel" "$_cw_sb" "$_cw_sa"; then
        _cw_err "审计写入失败：$_cw_file"
        _cw_fail=1
        break
      fi
    done <"$_cw_w/plan"
  fi

  # 6) 只读 doctor（ledger 按本次写入记账判定，F1）
  if [ "$_cw_fail" = 0 ]; then
    if ! _cw_post_doctor; then
      cat "$_cw_w/doctor.post" >&2
      _cw_err "$_cw_act: 写后 doctor 不一致，回滚全部目标"
      _cw_fail=1
    fi
  fi
  if [ "$_cw_fail" != 0 ]; then
    if ! _cw_rollback; then
      _cw_err "回滚未完全成功，请人工核对"
      return 1
    fi
    _cw_err "$_cw_act: 已回滚全部目标，未保留任何改动"
    return 1
  fi

  # 7) desired.json
  if ! _cw_desired_commit; then
    _cw_err "更新 desired.json 失败，回滚全部目标"
    _cw_rollback || _cw_err "回滚未完全成功，请人工核对"
    return 1
  fi
  printf 'OK %s: %s file(s) written\n' "$_cw_act" "$_cw_n"
  return 0
}

# profile → packages 展开：读取 profiles.json 中 name 精确匹配的那条
_cw_profile_file() {
  for _cpf in "${BWL_PROFILES:-}" \
              "${BWL_DATA:-/data/adb/bwl}/state/profiles.json" \
              "${BWL_MODULE:-/data/adb/modules/bwl}/docs/profiles.json"; do
    if [ -n "$_cpf" ] && [ -f "$_cpf" ]; then
      printf '%s\n' "$_cpf"
      return 0
    fi
  done
  return 1
}

_cw_profile_packages() {
  _cg_name=$1
  case "$_cg_name" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  _cg_f=$(_cw_profile_file) || return 1
  _cg_line=$(grep -E "\"name\"[[:space:]]*:[[:space:]]*\"$_cg_name\"" "$_cg_f" 2>/dev/null | head -n 1)
  [ -n "$_cg_line" ] || return 1
  _cg_pk=$(printf '%s\n' "$_cg_line" | sed -n 's/.*"packages"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p')
  [ -n "$_cg_pk" ] || return 1
  printf '%s\n' "$_cg_pk" | tr ',' '\n' | sed -n 's/.*"\([A-Za-z0-9_.]*\)".*/\1/p'
}

_cw_need_check() {
  for _cw_need in bwl_layer_path bwl_pkg_valid bwl_pkg_re bwl_meta_stash bwl_audit bwl_channel \
                  bwl_doctor bwl_desired_pairs bwl_touched_state inplace_backup inplace_write inplace_verify \
                  inplace_restore ledger_append ledger_last _bwl_sha256 _bwl_data_ready; do
    if ! _cw_have "$_cw_need"; then
      _cw_err "依赖缺失：$_cw_need（需要 common.sh / read.sh / inplace.sh / ledger.sh）"
      return 1
    fi
  done
  if [ "${BWL_READONLY:-0}" = 1 ]; then
    _cw_err "BWL_READONLY=1：写命令拒绝执行"
    return 1
  fi
  return 0
}

_cw_main() {
  _cw_act=$1
  shift
  _cw_need_check || return 1
  _CW_LAYER_DIRS=""
  _CW_DESIRED_MODE=update
  case "$_cw_act" in
    on|unfreeze) _cw_dir=on ;;
    off|freeze) _cw_dir=off ;;
    *) _cw_err "未知命令：$_cw_act"; return 2 ;;
  esac
  _cw_dry=0
  _cw_ph=1
  _cw_pkgs=
  if [ "${BWL_DRY_RUN:-0}" = 1 ]; then _cw_dry=1; fi
  for _cw_a in "$@"; do
    case "$_cw_a" in
      --dry-run) _cw_dry=1 ;;
      --no-prohibit)
        if [ "$_cw_dir" != off ]; then
          _cw_err "--no-prohibit 只能用于 off / freeze"
          return 2
        fi
        _cw_ph=0 ;;
      --force-stop)
        _cw_err "--force-stop 未实现：CONSTRAINTS §2 禁止杀进程与禁用应用，freeze 只关各层白名单"
        return 2 ;;
      -h|--help) _cw_usage "$_cw_act"; return 0 ;;
      -*) _cw_err "未知选项：$_cw_a"; _cw_usage "$_cw_act" >&2; return 2 ;;
      *)
        _cw_exp=$(_cw_profile_packages "$_cw_a" 2>/dev/null)
        if [ -n "$_cw_exp" ]; then
          for _cw_p in $_cw_exp; do
            if bwl_pkg_valid "$_cw_p"; then
              _cw_pkgs="$_cw_pkgs $_cw_p"
            else
              _cw_err "profile $_cw_a 含非法包名：$_cw_p"
              return 2
            fi
          done
        elif bwl_pkg_valid "$_cw_a"; then
          _cw_pkgs="$_cw_pkgs $_cw_a"
        else
          _cw_err "非法包名：$_cw_a"
          return 2
        fi ;;
    esac
  done
  if [ -z "$_cw_pkgs" ]; then
    case "$_cw_act" in
      freeze|unfreeze)
        _cw_pkgs=$(_cw_desired_pkgs)
        if [ -z "$_cw_pkgs" ]; then
          _cw_err "$_cw_act: 没有指定包，state/desired.json 里也没有可用的包"
          return 1
        fi ;;
      *) _cw_usage "$_cw_act" >&2; return 2 ;;
    esac
  fi
  _cw_mkwork "$_cw_dry" || return 1
  _cw_run "$_cw_act" "$_cw_dir" "$_cw_dry" "$_cw_ph" "$_cw_pkgs"
  _cw_rc=$?
  _cw_rmwork
  return "$_cw_rc"
}

cmd_on() { _cw_main on "$@"; }
cmd_off() { _cw_main off "$@"; }
cmd_freeze() { _cw_main freeze "$@"; }
cmd_unfreeze() { _cw_main unfreeze "$@"; }

# ---------- cmd_layer：只写指定层（逐层配置 / FCM 模板） ----------
_cw_layer_usage() {
  printf 'usage: bwl layer <pkg> <layer>=<on|off> [<layer>=<on|off> ...] [--dry-run]\n'
  printf '  只写指定层；可写层：allowprohibit oplusdoze doze optstatus startnotify startup\n'
  printf '  保存逐层目标到 state/desired-layers.tsv，bwl apply 会按它收敛\n'
  printf '  --allow-startup  本次命令允许写 startup 层（仅移除 <prevent>，不新增条目）\n'
}

cmd_layer() {
  _cw_need_check || return 1
  _cw_dry=0
  _cw_ph=1
  _cw_allow_startup=0
  _cw_layer_pkg=""
  _cw_layer_specs=""
  for _cw_layer_a in "$@"; do
    case "$_cw_layer_a" in
      --dry-run) _cw_dry=1 ;;
      --allow-startup) _cw_allow_startup=1 ;;
      -h|--help) _cw_layer_usage; return 0 ;;
      -*) _cw_err "layer: 未知选项：$_cw_layer_a"; _cw_layer_usage >&2; return 2 ;;
      *)
        if [ -z "$_cw_layer_pkg" ]; then
          _cw_layer_pkg=$_cw_layer_a
        else
          _cw_layer_specs="$_cw_layer_specs $_cw_layer_a"
        fi ;;
    esac
  done
  if [ "${BWL_DRY_RUN:-0}" = 1 ]; then _cw_dry=1; fi
  if [ -z "$_cw_layer_pkg" ] || [ -z "$_cw_layer_specs" ] || ! bwl_pkg_valid "$_cw_layer_pkg"; then
    _cw_layer_usage >&2
    return 2
  fi
  _cw_layer_norm=""
  for _cw_layer_s in $_cw_layer_specs; do
    case "$_cw_layer_s" in
      *'='*) ;;
      *) _cw_err "layer: 参数应为 layer=on 或 layer=off：$_cw_layer_s"; return 2 ;;
    esac
    _cw_layer_l=${_cw_layer_s%%=*}
    _cw_layer_d=${_cw_layer_s#*=}
    case "$_cw_layer_l" in
      allowprohibit|oplusdoze|doze|optstatus|startnotify|startup) ;;
      *) _cw_err "layer: 不可写或不支持的层：$_cw_layer_l"; return 2 ;;
    esac
    case "$_cw_layer_d" in
      on|off) ;;
      *) _cw_err "layer: 方向必须是 on/off：$_cw_layer_s"; return 2 ;;
    esac
    _cw_layer_norm="$_cw_layer_norm $_cw_layer_l=$_cw_layer_d"
  done
  if [ "$_cw_allow_startup" = 1 ]; then
    BWL_ALLOW_STARTUP_WRITE=1
  fi
  _CW_LAYER_DIRS="${_cw_layer_norm# }"
  _CW_DESIRED_MODE=layer
  _cw_act=layer
  _cw_dir=on
  _cw_mkwork "$_cw_dry" || return 1
  _cw_run layer "$_cw_dir" "$_cw_dry" "$_cw_ph" "$_cw_layer_pkg"
  _cw_rc=$?
  _cw_rmwork
  return "$_cw_rc"
}

# cmd_apply：按 state/desired.json 收敛，只纠正漂移包；不在 desired.json 里的包不动
cmd_apply() {
  _CW_LAYER_DIRS=""
  _CW_DESIRED_MODE=update
  _cw_need_check || return 1
  if ! _cw_have bwl_layer_state; then
    _cw_err "依赖缺失：bwl_layer_state（需要 read.sh）"
    return 1
  fi
  _cw_dry=0
  if [ "${BWL_DRY_RUN:-0}" = 1 ]; then _cw_dry=1; fi
  for _cw_a in "$@"; do
    case "$_cw_a" in
      --dry-run) _cw_dry=1 ;;
      -h|--help) _cw_usage apply; return 0 ;;
      *) _cw_err "apply 不接受包名（按 state/desired.json 收敛）：$_cw_a"; _cw_usage apply >&2; return 2 ;;
    esac
  done
  _cw_safe_guard apply "$_cw_dry"
  _cw_sg_rc=$?
  if [ "$_cw_sg_rc" = 1 ]; then return 1; fi
  if [ "$_cw_sg_rc" = 2 ]; then return 0; fi
  _cw_pairs=$(bwl_desired_pairs 2>/dev/null) || _cw_pairs=
  _cw_lpairs=$(bwl_desired_layer_pairs 2>/dev/null) || _cw_lpairs=
  if [ -z "$_cw_pairs" ] && [ -z "$_cw_lpairs" ]; then
    printf 'NOTE apply: state/desired.json 无可用条目，无需收敛\n'
    return 0
  fi
  _cw_lspecs=""
  _cw_seen=$(mktemp "${TMPDIR:-/tmp}/bwl-apply.XXXXXX" 2>/dev/null) || _cw_seen=/dev/null
  _cw_on_list=
  _cw_off_list=
  _cw_nd=0
  while IFS=' ' read -r _cw_pkg _cw_des; do
    [ -n "$_cw_pkg" ] || continue
    case "$_cw_des" in
      on|off) ;;
      *) continue ;;
    esac
    bwl_pkg_valid "$_cw_pkg" || continue
    if grep -q -F -x -e "$_cw_pkg" "$_cw_seen"; then continue; fi
    printf '%s\n' "$_cw_pkg" >>"$_cw_seen"
    _cw_dl=
    for _cw_layer in $_CW_LAYERS; do
      _cw_st=$(bwl_layer_state "$_cw_layer" "$_cw_pkg")
      case "$_cw_layer" in
        startup)
          [ "$_cw_des" = on ] || continue
          [ "$_cw_st" = on ] && continue
          if [ "${BWL_ALLOW_STARTUP_WRITE:-0}" != 1 ]; then
            printf 'WARN apply: %s startup=%s 未纠正（BWL_ALLOW_STARTUP_WRITE=0）\n' "$_cw_pkg" "$_cw_st"
            continue
          fi ;;
        optstatus)
          [ "$_cw_st" = "$_cw_des" ] && continue
          if [ "$_cw_des" = off ] && [ "$_cw_st" = na ]; then continue; fi ;;
        *)
          [ "$_cw_st" = "$_cw_des" ] && continue ;;
      esac
      _cw_dl="$_cw_dl $_cw_layer=$_cw_st"
    done
    if [ -n "$_cw_dl" ]; then
      printf 'DRIFT %s desired=%s%s\n' "$_cw_pkg" "$_cw_des" "$_cw_dl"
      if [ "$_cw_des" = on ]; then
        _cw_on_list="$_cw_on_list $_cw_pkg"
      else
        _cw_off_list="$_cw_off_list $_cw_pkg"
      fi
      _cw_nd=$((_cw_nd + 1))
    fi
  done <<EOF
$_cw_pairs
EOF
  rm -f -- "$_cw_seen"
  if [ -n "$_cw_lpairs" ]; then
    _cw_lspecs=$(mktemp "${TMPDIR:-/tmp}/bwl-apply-layer.XXXXXX" 2>/dev/null) || { _cw_err "无法创建临时文件"; return 1; }
    _cw_lptmp=$(mktemp "${TMPDIR:-/tmp}/bwl-apply-lp.XXXXXX" 2>/dev/null) || { rm -f "$_cw_lspecs"; _cw_err "无法创建临时文件"; return 1; }
    printf '%s\n' "$_cw_lpairs" | LC_ALL=C sort >"$_cw_lptmp" || { rm -f "$_cw_lspecs" "$_cw_lptmp"; return 1; }
    _cw_lp_cur=""
    _cw_lp_dl=""
    _cw_lp_spec=""
    _cw_lp_has=0
    while IFS=' ' read -r _cw_lp_p _cw_lp_l _cw_lp_d; do
      [ -n "$_cw_lp_p" ] || continue
      if [ "$_cw_lp_p" != "$_cw_lp_cur" ]; then
        if [ -n "$_cw_lp_cur" ] && [ "$_cw_lp_has" = 1 ]; then
          printf 'DRIFT %s layers=%s\n' "$_cw_lp_cur" "${_cw_lp_dl# }"
          printf '%s|%s\n' "$_cw_lp_cur" "${_cw_lp_spec# }" >>"$_cw_lspecs"
          _cw_nd=$((_cw_nd + 1))
        fi
        _cw_lp_cur=$_cw_lp_p
        _cw_lp_dl=""
        _cw_lp_spec=""
        _cw_lp_has=0
      fi
      _cw_st=$(bwl_layer_state "$_cw_lp_l" "$_cw_lp_p")
      case "$_cw_lp_l" in
        startup)
          [ "$_cw_lp_d" = on ] || continue
          [ "$_cw_st" = on ] && continue
          if [ "${BWL_ALLOW_STARTUP_WRITE:-0}" != 1 ]; then
            printf 'WARN apply: %s startup=%s 未纠正（BWL_ALLOW_STARTUP_WRITE=0）\n' "$_cw_lp_p" "$_cw_st"
            continue
          fi ;;
        optstatus)
          [ "$_cw_st" = "$_cw_lp_d" ] && continue
          if [ "$_cw_lp_d" = off ] && [ "$_cw_st" = na ]; then continue; fi ;;
        *)
          [ "$_cw_st" = "$_cw_lp_d" ] && continue ;;
      esac
      _cw_lp_dl="$_cw_lp_dl $_cw_lp_l=$_cw_lp_d"
      _cw_lp_spec="$_cw_lp_spec $_cw_lp_l=$_cw_lp_d"
      _cw_lp_has=1
    done <"$_cw_lptmp"
    if [ -n "$_cw_lp_cur" ] && [ "$_cw_lp_has" = 1 ]; then
      printf 'DRIFT %s layers=%s\n' "$_cw_lp_cur" "${_cw_lp_dl# }"
      printf '%s|%s\n' "$_cw_lp_cur" "${_cw_lp_spec# }" >>"$_cw_lspecs"
      _cw_nd=$((_cw_nd + 1))
    fi
    rm -f -- "$_cw_lptmp"
  fi
  printf 'APPLY %s package(s) drifted\n' "$_cw_nd"
  if [ "$_cw_nd" -eq 0 ]; then
    if [ "$_cw_dry" != 1 ]; then
      _cw_act=apply
      _cw_gate || { if [ -n "$_cw_lspecs" ]; then rm -f -- "$_cw_lspecs"; fi; return 1; }
    fi
    if [ -n "$_cw_lspecs" ]; then rm -f -- "$_cw_lspecs"; fi
    printf 'OK apply: 0 package(s) drifted; nothing to do\n'
    return 0
  fi
  _cw_mkwork "$_cw_dry" || { if [ -n "$_cw_lspecs" ]; then rm -f -- "$_cw_lspecs"; fi; return 1; }
  _cw_rc=0
  if [ -n "$_cw_on_list" ]; then
    _cw_run apply on "$_cw_dry" 1 "$_cw_on_list" || _cw_rc=1
  fi
  if [ "$_cw_rc" = 0 ] && [ -n "$_cw_off_list" ]; then
    _cw_run apply off "$_cw_dry" 1 "$_cw_off_list" || _cw_rc=1
  fi
  if [ "$_cw_rc" = 0 ] && [ -n "$_cw_lspecs" ] && [ -s "$_cw_lspecs" ]; then
    while IFS='|' read -r _cw_lp_p _cw_lp_specs; do
      [ -n "$_cw_lp_p" ] || continue
      _CW_LAYER_DIRS="$_cw_lp_specs"
      _CW_DESIRED_MODE=keep
      _cw_run apply on "$_cw_dry" 1 "$_cw_lp_p" || { _cw_rc=1; break; }
    done <"$_cw_lspecs"
  fi
  _CW_LAYER_DIRS=""
  _CW_DESIRED_MODE=update
  if [ -n "$_cw_lspecs" ]; then rm -f -- "$_cw_lspecs"; fi
  _cw_rmwork
  [ "$_cw_rc" = 0 ] || return 1
  if [ "$_cw_dry" = 1 ]; then
    printf 'DRY-RUN apply: %s package(s) drifted; nothing written\n' "$_cw_nd"
  else
    printf 'OK apply: %s package(s) converged\n' "$_cw_nd"
  fi
  return 0
}
