use crate::util;
use std::env;
use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::collections::BTreeMap;
use std::path::Path;
use std::process::{Command, Stdio};

const WRITE_LAYERS: [&str; 6] = ["allowprohibit", "oplusdoze", "doze", "optstatus", "startnotify", "startup"];
const NL: u8 = 10;

fn nl(mut s: String) -> String { s.push(char::from(NL)); s }
fn err(msg: &str) { eprintln!("bwl: {}", msg); }

fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() { return Some(0); }
    if needle.len() > hay.len() { return None; }
    hay.windows(needle.len()).position(|w| w == needle)
}
fn contains_bytes(hay: &[u8], needle: &[u8]) -> bool { find_bytes(hay, needle).is_some() }
fn replace_all_bytes(hay: &[u8], from: &[u8], to: &[u8]) -> Vec<u8> {
    if from.is_empty() { return hay.to_vec(); }
    let mut out = Vec::with_capacity(hay.len());
    let mut i = 0usize;
    while i < hay.len() {
        if i + from.len() <= hay.len() && &hay[i..i + from.len()] == from {
            out.extend_from_slice(to);
            i += from.len();
        } else {
            out.push(hay[i]);
            i += 1;
        }
    }
    out
}
fn replace_first_per_line(hay: &[u8], from: &[u8], to: &[u8]) -> Vec<u8> {
    if from.is_empty() { return hay.to_vec(); }
    let mut out = Vec::new();
    let mut start = 0usize;
    loop {
        let end = match find_bytes(&hay[start..], &[NL]) { Some(x) => start + x, None => hay.len() };
        let seg = &hay[start..end];
        if let Some(p) = find_bytes(seg, from) {
            out.extend_from_slice(&seg[..p]);
            out.extend_from_slice(to);
            out.extend_from_slice(&seg[p + from.len()..]);
        } else {
            out.extend_from_slice(seg);
        }
        if end < hay.len() { out.push(NL); start = end + 1; } else { break; }
    }
    out
}
fn split_lines(data: &[u8]) -> Vec<&[u8]> {
    let mut v = Vec::new();
    let mut start = 0usize;
    for (i, b) in data.iter().enumerate() {
        if *b == NL { v.push(&data[start..i]); start = i + 1; }
    }
    if start < data.len() { v.push(&data[start..]); }
    v
}
fn lines_to_grep(lines: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::new();
    for l in lines { out.extend_from_slice(l); out.push(NL); }
    out
}
fn is_space_byte(b: u8) -> bool { matches!(b, 32u8 | 9u8..=13u8) }
fn trim_ws(s: &[u8]) -> &[u8] {
    let mut a = 0usize;
    let mut b = s.len();
    while a < b && is_space_byte(s[a]) { a += 1; }
    while b > a && is_space_byte(s[b - 1]) { b -= 1; }
    &s[a..b]
}
fn is_shell_num(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) && !(s.starts_with("0") && s.len() > 1)
}

fn delta_check(out: &[u8], delta: &[String]) -> bool {
    for line in delta {
        if let Some(s) = line.strip_prefix("+ ") {
            if !contains_bytes(out, s.as_bytes()) { return false; }
        } else if let Some(s) = line.strip_prefix("- ") {
            if contains_bytes(out, s.as_bytes()) { return false; }
        }
    }
    true
}
fn line_matches_doze(line: &[u8], pkg: &str) -> bool {
    let t = trim_ws(line);
    let prefix = format!(r#"<wl n="{}""#, pkg);
    let p = prefix.as_bytes();
    if !t.starts_with(p) { return false; }
    let mut i = p.len();
    while i < t.len() && is_space_byte(t[i]) { i += 1; }
    &t[i..] == b"/>".as_ref()
}

fn gen_allowprohibit(pkg: &str, input: &[u8], dir: &str, prohibit: bool) -> Result<(Vec<u8>, Vec<String>), String> {
    let allow = format!("<allow>{}</allow>", pkg);
    let prohib = format!("<prohibit>{}</prohibit>", pkg);
    let mut out = input.to_vec();
    let mut delta: Vec<String> = Vec::new();
    if dir == "on" {
        if contains_bytes(input, prohib.as_bytes()) {
            out = replace_all_bytes(&out, prohib.as_bytes(), b"");
            delta.push(format!("- {}", prohib));
        }
        if !contains_bytes(input, allow.as_bytes()) {
            let ins = format!("{}</gs>", allow);
            out = replace_all_bytes(&out, b"</gs>", ins.as_bytes());
            delta.push(format!("+ {}", allow));
        }
    } else {
        if contains_bytes(input, allow.as_bytes()) {
            out = replace_all_bytes(&out, allow.as_bytes(), b"");
            delta.push(format!("- {}", allow));
        }
        if prohibit && !contains_bytes(input, prohib.as_bytes()) {
            let ins = format!("{}</gs>", prohib);
            out = replace_all_bytes(&out, b"</gs>", ins.as_bytes());
            delta.push(format!("+ {}", prohib));
        }
    }
    Ok((out, delta))
}

fn gen_oplusdoze(pkg: &str, input: &[u8], dir: &str) -> Result<(Vec<u8>, Vec<String>), String> {
    let wl = format!("<wl>{}</wl>", pkg);
    let mut out = input.to_vec();
    let mut delta: Vec<String> = Vec::new();
    if dir == "on" {
        if !contains_bytes(input, wl.as_bytes()) {
            let ins = format!("{}</gs>", wl);
            out = replace_all_bytes(&out, b"</gs>", ins.as_bytes());
            delta.push(format!("+ {}", wl));
        }
    } else if contains_bytes(input, wl.as_bytes()) {
        out = replace_all_bytes(&out, wl.as_bytes(), b"");
        delta.push(format!("- {}", wl));
    }
    Ok((out, delta))
}

fn gen_doze(pkg: &str, input: &[u8], dir: &str) -> Result<(Vec<u8>, Vec<String>), String> {
    let lines = split_lines(input);
    let has = lines.iter().any(|l| line_matches_doze(l, pkg));
    if dir == "on" {
        if has { return Ok((input.to_vec(), vec![])); }
        let mut out: Vec<u8> = Vec::new();
        for line in &lines {
            if contains_bytes(line, b"</config>") {
                out.extend_from_slice(format!(r#"<wl n="{}" />"#, pkg).as_bytes());
                out.push(NL);
            }
            out.extend_from_slice(line);
            out.push(NL);
        }
        Ok((out, vec![format!(r#"+ <wl n="{}" />"#, pkg)]))
    } else {
        if !has { return Ok((input.to_vec(), vec![])); }
        let kept: Vec<&[u8]> = lines.into_iter().filter(|l| !line_matches_doze(l, pkg)).collect();
        Ok((lines_to_grep(&kept), vec![format!(r#"- <wl n="{}" />"#, pkg)]))
    }
}

fn opt_value(input: &[u8], pkg: &str) -> Option<Vec<u8>> {
    let open = format!("<{}>", pkg);
    let close = format!("</{}>", pkg);
    let ob = open.as_bytes();
    let cb = close.as_bytes();
    for line in split_lines(input) {
        let mut found: Option<Vec<u8>> = None;
        let mut i = 0usize;
        while i + ob.len() <= line.len() {
            if &line[i..i + ob.len()] == ob {
                let vs = i + ob.len();
                let mut j = vs;
                while j < line.len() && line[j] != 60u8 { j += 1; }
                if j + cb.len() <= line.len() && &line[j..j + cb.len()] == cb {
                    found = Some(line[vs..j].to_vec());
                }
            }
            i += 1;
        }
        if found.is_some() { return found; }
    }
    None
}

fn gen_optstatus(pkg: &str, input: &[u8], dir: &str) -> Result<(Vec<u8>, Vec<String>), String> {
    let target_s = if dir == "on" {
        util::env_nonempty("BWL_OPTSTATUS_ON").unwrap_or_else(|| "5".to_string())
    } else {
        util::env_nonempty("BWL_OPTSTATUS_OFF").unwrap_or_else(|| "1".to_string())
    };
    if !is_shell_num(&target_s) { return Err(format!("optstatus 目标值非法：{}", target_s)); }
    let target: u64 = target_s.parse::<u64>().map_err(|_| format!("optstatus 目标值非法：{}", target_s))?;
    let old_b = opt_value(input, pkg);
    let old = match old_b { Some(v) => String::from_utf8_lossy(&v).into_owned(), None => String::new() };
    if old.is_empty() {
        if contains_bytes(input, format!("<{}>", pkg).as_bytes()) {
            return Err(format!("optstatus 条目无法解析：{}", pkg));
        }
        if dir == "off" {
            return Ok((input.to_vec(), vec!["# optstatus 无条目：off 不新建".to_string()]));
        }
        let nv = (target & !3u64) | 1u64;
        let from = "</pkgStatus>";
        let to = format!("<{}>{}</{}></pkgStatus>", pkg, nv, pkg);
        let out = replace_first_per_line(input, from.as_bytes(), to.as_bytes());
        return Ok((out, vec![format!("+ <{}>{}</{}>", pkg, nv, pkg)]));
    }
    if !is_shell_num(&old) { return Err(format!("optstatus 现值非法：{}={}", pkg, old)); }
    let old_num: u64 = old.parse::<u64>().map_err(|_| format!("optstatus 现值非法：{}={}", pkg, old))?;
    let nv = (target & !3u64) | (old_num & 3u64);
    let nvs = nv.to_string();
    if nvs == old { return Ok((input.to_vec(), vec![])); }
    let from = format!("<{}>{}</{}>", pkg, old, pkg);
    let to = format!("<{}>{}</{}>", pkg, nvs, pkg);
    let out = replace_first_per_line(input, from.as_bytes(), to.as_bytes());
    Ok((out, vec![format!("- {}", from), format!("+ {}", to)]))
}

fn sn_prefix(pkg: &str) -> Vec<u8> { format!(r#"<p att="{}""#, pkg).into_bytes() }
fn sn_match_at(line: &[u8], start: usize, prefix: &[u8]) -> Option<usize> {
    let rest = &line[start..];
    if !rest.starts_with(prefix) { return None; }
    let mut i = prefix.len();
    while i < rest.len() && is_space_byte(rest[i]) { i += 1; }
    if i + 1 < rest.len() && rest[i] == 47u8 && rest[i + 1] == 62u8 { Some(start + i + 2) } else { None }
}
fn sn_has_line(line: &[u8], prefix: &[u8]) -> bool {
    let mut i = 0usize;
    while i < line.len() {
        if sn_match_at(line, i, prefix).is_some() { return true; }
        i += 1;
    }
    false
}
fn sn_has(input: &[u8], pkg: &str) -> bool {
    let prefix = sn_prefix(pkg);
    split_lines(input).iter().any(|l| sn_has_line(l, &prefix))
}
fn sn_remove_all(input: &[u8], pkg: &str) -> Vec<u8> {
    let prefix = sn_prefix(pkg);
    let mut out: Vec<u8> = Vec::new();
    let mut start = 0usize;
    loop {
        let end = match find_bytes(&input[start..], &[NL]) { Some(x) => start + x, None => input.len() };
        let line = &input[start..end];
        let mut i = 0usize;
        let mut last = 0usize;
        while i < line.len() {
            if let Some(me) = sn_match_at(line, i, &prefix) {
                out.extend_from_slice(&line[last..i]);
                i = me;
                last = i;
            } else { i += 1; }
        }
        out.extend_from_slice(&line[last..]);
        if end < input.len() { out.push(NL); start = end + 1; } else { break; }
    }
    out
}

fn gen_startnotify(pkg: &str, input: &[u8], dir: &str) -> Result<(Vec<u8>, Vec<String>), String> {
    let has = sn_has(input, pkg);
    if dir == "on" {
        if has { return Ok((input.to_vec(), vec![])); }
        let ins = format!(r#"<p att="{}" /></gs>"#, pkg);
        let out = replace_all_bytes(input, b"</gs>", ins.as_bytes());
        Ok((out, vec![format!(r#"+ <p att="{}" />"#, pkg)]))
    } else if has {
        let out = sn_remove_all(input, pkg);
        Ok((out, vec![format!(r#"- <p att="{}" />"#, pkg)]))
    } else {
        Ok((input.to_vec(), vec![]))
    }
}

fn startup_line_matches(line: &[u8], pkg: &str) -> bool {
    let mut s = 0usize;
    while s < line.len() && is_space_byte(line[s]) { s += 1; }
    let rest = &line[s..];
    let lit: &[u8] = b"<prevent";
    if !rest.starts_with(lit) { return false; }
    if rest.len() <= lit.len() || !is_space_byte(rest[lit.len()]) { return false; }
    let after = &rest[lit.len()..];
    let pbytes = pkg.as_bytes();
    let mut i = 0usize;
    while i + 3 <= after.len() {
        if &after[i..i + 3] == b"pkg" {
            let mut j = i + 3;
            while j < after.len() && is_space_byte(after[j]) { j += 1; }
            if j < after.len() && after[j] == 61u8 {
                j += 1;
                while j < after.len() && is_space_byte(after[j]) { j += 1; }
                if j < after.len() && after[j] == 34u8 {
                    let vs = j + 1;
                    let ve = vs + pbytes.len();
                    if ve < after.len() && &after[vs..ve] == pbytes && after[ve] == 34u8 { return true; }
                }
            }
        }
        i += 1;
    }
    false
}
fn gen_startup(pkg: &str, input: &[u8]) -> Result<(Vec<u8>, Vec<String>), String> {
    let mut kept: Vec<&[u8]> = Vec::new();
    let mut matched = false;
    for line in split_lines(input) {
        if startup_line_matches(line, pkg) { matched = true; } else { kept.push(line); }
    }
    if !matched { return Ok((input.to_vec(), vec![])); }
    let out = lines_to_grep(&kept);
    if out.is_empty() { return Err(format!("startup 移除后内容为空，拒绝：{}", pkg)); }
    Ok((out, vec![format!(r#"~ startup prevent pkg="{}""#, pkg), format!(r#"i 移除整行 <prevent … pkg="{}" …>"#, pkg)]))
}

fn gen_layer_pkg(layer: &str, pkg: &str, input: &[u8], dir: &str, prohibit: bool) -> Result<(Vec<u8>, Vec<String>), String> {
    match layer {
        "allowprohibit" => gen_allowprohibit(pkg, input, dir, prohibit),
        "oplusdoze" => gen_oplusdoze(pkg, input, dir),
        "doze" => gen_doze(pkg, input, dir),
        "optstatus" => gen_optstatus(pkg, input, dir),
        "startnotify" => gen_startnotify(pkg, input, dir),
        "startup" => gen_startup(pkg, input),
        _ => Err(format!("未知层：{}", layer)),
    }
}
fn fold_layer(tag: &str, layer: &str, input: &[u8], pkgs: &[String], dir: &str, prohibit: bool) -> Result<(Vec<u8>, Vec<String>, Vec<(String, Vec<String>)>, bool), String> {
    let mut cur = input.to_vec();
    let mut layer_delta: Vec<String> = Vec::new();
    let mut changed: Vec<(String, Vec<String>)> = Vec::new();
    let mut any = false;
    for pkg in pkgs {
        let (out, dl) = gen_layer_pkg(layer, pkg, &cur, dir, prohibit)?;
        if !delta_check(&out, &dl) { return Err(format!("{} 差异自检失败：{}", tag, pkg)); }
        if out == cur {
            for l in &dl { if l.starts_with("#") { layer_delta.push(l.clone()); } }
        } else {
            cur = out;
            any = true;
            layer_delta.extend(dl.iter().cloned());
            changed.push((pkg.clone(), dl));
        }
    }
    Ok((cur, layer_delta, changed, any))
}
struct FilePlan { layer: String, file: String, sha_before: String, sha_after: String, new_bytes: Vec<u8>, delta: Vec<String> }
struct SkipEntry { layer: String, file: String, note: String, comments: Vec<String> }
struct BuildResult { plans: Vec<FilePlan>, skips: Vec<SkipEntry>, dumpsys: Vec<(String, String)>, gates: Vec<String>, pending_logs: Vec<String> }
enum PlanItem { Plan(FilePlan), Skip(SkipEntry) }

fn plan_entry(layer: &str, file: &str, input: &[u8], out: Vec<u8>, delta: Vec<String>, force: bool, note: String) -> PlanItem {
    if force {
        let sha_before = util::sha256_hex(input);
        let sha_after = util::sha256_hex(&out);
        PlanItem::Plan(FilePlan { layer: layer.to_string(), file: file.to_string(), sha_before, sha_after, new_bytes: out, delta })
    } else {
        let comments: Vec<String> = delta.iter().filter(|l| l.starts_with("#")).cloned().collect();
        PlanItem::Skip(SkipEntry { layer: layer.to_string(), file: file.to_string(), note, comments })
    }
}
fn push_item(res: &mut BuildResult, item: PlanItem) {
    match item { PlanItem::Plan(p) => res.plans.push(p), PlanItem::Skip(s) => res.skips.push(s) }
}
fn read_layer_file(layer: &str, file: &str) -> Result<Vec<u8>, String> {
    if !Path::new(file).is_file() { return Err(format!("层文件不可读：{} {}", layer, file)); }
    fs::read(file).map_err(|_| format!("层文件不可读：{} {}", layer, file))
}
fn dumpsys_enabled() -> bool { util::channel() == "dumpsys" && util::which("dumpsys").is_some() }
fn startup_allowed(allow_flag: bool) -> bool {
    allow_flag || env::var("BWL_ALLOW_STARTUP_WRITE").ok().as_deref() == Some("1")
}

fn plan_single(layer: &str, file: &str, pkgs: &[String], dir: &str, prohibit: bool, res: &mut BuildResult) -> Result<(), String> {
    let bytes = read_layer_file(layer, file)?;
    let (out, delta, changed_pkgs, any_changed) = fold_layer(layer, layer, &bytes, pkgs, dir, prohibit)?;
    let item = plan_entry(layer, file, &bytes, out, delta, any_changed, String::new());
    if layer == "doze" && any_changed && dumpsys_enabled() {
        for (pkg, dl) in changed_pkgs {
            if dl.iter().any(|l| l.starts_with("+ ")) {
                res.dumpsys.push(("+".to_string(), pkg));
            } else if dl.iter().any(|l| l.starts_with("- ")) {
                res.dumpsys.push(("-".to_string(), pkg));
            }
        }
    }
    push_item(res, item);
    Ok(())
}

fn plan_startnotify(files: &[String], pkgs: &[String], dir: &str, _dry: bool, res: &mut BuildResult) -> Result<(), String> {
    let mut pairbuf: Option<Vec<u8>> = None;
    let mut pairsrc: Option<String> = None;
    let mut pairdelta: Option<Vec<String>> = None;
    let mut pairsrc_sb: Option<String> = None;
    for (idx, file) in files.iter().enumerate() {
        let bytes = read_layer_file("startnotify", file)?;
        let sha_before = util::sha256_hex(&bytes);
        let base = Path::new(file).file_name().and_then(|s| s.to_str()).unwrap_or(file.as_str()).to_string();
        let role = if base.contains("startinfo_white") { "pair" } else if base.contains("not_restrict") { "src" } else { "own" };
        if role == "src" || (role == "pair" && pairbuf.is_none()) {
            let tag = format!("startnotify.{}", idx + 1);
            let (out, delta, _, any_changed) = fold_layer(&tag, "startnotify", &bytes, pkgs, dir, false)?;
            pairbuf = Some(out.clone());
            pairsrc = Some(file.clone());
            pairdelta = Some(delta.clone());
            pairsrc_sb = Some(sha_before.clone());
            let item = plan_entry("startnotify", file, &bytes, out, delta, any_changed, String::new());
            push_item(res, item);
            continue;
        }
        if role == "pair" {
            let pb = pairbuf.as_ref().unwrap();
            let src = pairsrc.as_ref().unwrap();
            let srcbase = Path::new(src).file_name().and_then(|s| s.to_str()).unwrap_or(src.as_str());
            let mut need = false;
            for pkg in pkgs {
                let has = sn_has(&bytes, pkg);
                if dir == "on" && !has { need = true; }
                if dir == "off" && has { need = true; }
            }
            let mismatch = pairsrc_sb.as_ref().map(|sb| sb != &sha_before).unwrap_or(false);
            let mut pd: Vec<String> = Vec::new();
            if mismatch {
                let warn = format!("startnotify: {} 与 {} 写入前已不一致，只同步目标包条目", base, srcbase);
                res.pending_logs.push(warn);
                pd.push(format!("i 写入前 {} 与 {} 已不一致：只同步目标包条目，其余差异不动", base, srcbase));
            }
            if !need {
                push_item(res, PlanItem::Skip(SkipEntry { layer: "startnotify".to_string(), file: file.clone(), note: String::new(), comments: vec![] }));
                continue;
            }
            if mismatch {
                // 写入前已不一致：只按本文件现状折叠目标包，保留其它差异
                let tag = format!("startnotify.{}.pair", idx + 1);
                let (out, mut delta, _, any_changed) = fold_layer(&tag, "startnotify", &bytes, pkgs, dir, false)?;
                pd.append(&mut delta);
                let item = plan_entry("startnotify", file, &bytes, out, pd, any_changed, String::new());
                push_item(res, item);
                continue;
            }
            if let Some(pd0) = pairdelta.as_ref() { pd.extend(pd0.iter().cloned()); }
            pd.push(format!("i 与 {} 写入同一份生成内容", srcbase));
            let item = plan_entry("startnotify", file, &bytes, pb.clone(), pd, true, String::new());
            push_item(res, item);
            continue;
        }
        let tag = format!("startnotify.{}", idx + 1);
        let (out, delta, _, any_changed) = fold_layer(&tag, "startnotify", &bytes, pkgs, dir, false)?;
        let item = plan_entry("startnotify", file, &bytes, out, delta, any_changed, String::new());
        push_item(res, item);
    }
    Ok(())
}

fn plan_startup(files: &[String], pkgs: &[String], dir: &str, allow_startup: bool, res: &mut BuildResult) -> Result<(), String> {
    for (idx, file) in files.iter().enumerate() {
        let bytes = read_layer_file("startup", file)?;
        let base = Path::new(file).file_name().and_then(|s| s.to_str()).unwrap_or(file.as_str()).to_string();
        if dir == "off" {
            res.skips.push(SkipEntry { layer: "startup".to_string(), file: file.clone(), note: "off 不新增任何条目".to_string(), comments: vec![] });
            continue;
        }
        if !base.contains("elsa") {
            res.skips.push(SkipEntry { layer: "startup".to_string(), file: file.clone(), note: "放行型条目永不移除（on 也不动）".to_string(), comments: vec![] });
            continue;
        }
        let lines = split_lines(&bytes);
        let mut c = 0usize;
        for pkg in pkgs {
            if lines.iter().any(|l| startup_line_matches(l, pkg)) { c += 1; }
        }
        if c == 0 {
            res.skips.push(SkipEntry { layer: "startup".to_string(), file: file.clone(), note: "无该包的 <prevent> 条目".to_string(), comments: vec![] });
            continue;
        }
        if !startup_allowed(allow_startup) {
            res.skips.push(SkipEntry { layer: "startup".to_string(), file: file.clone(), note: format!("门控关闭（BWL_ALLOW_STARTUP_WRITE=0）：本可移除 {} 个 <prevent> 条目", c), comments: vec![] });
            res.gates.push(format!("startup 层有 {} 个 <prevent> 条目可移除，但 BWL_ALLOW_STARTUP_WRITE=0，未写入（{}）", c, base));
            continue;
        }
        let tag = format!("startup.{}", idx + 1);
        let (out, delta, _, any_changed) = fold_layer(&tag, "startup", &bytes, pkgs, "on", false)?;
        let item = plan_entry("startup", file, &bytes, out, delta, any_changed, String::new());
        push_item(res, item);
    }
    Ok(())
}

fn build_plan(default_dir: &str, pkgs: &[String], layer_dirs: Option<&[(String, String)]>, prohibit: bool, allow_startup: bool, dry: bool) -> Result<BuildResult, String> {
    let mut res = BuildResult { plans: vec![], skips: vec![], dumpsys: vec![], gates: vec![], pending_logs: vec![] };
    for layer in WRITE_LAYERS.iter() {
        let layer: &str = layer;
        let dir: String;
        if let Some(dirs) = layer_dirs {
            match dirs.iter().find(|(l, _)| l == layer) {
                Some((_, d)) => dir = d.clone(),
                None => continue,
            }
        } else {
            dir = default_dir.to_string();
        }
        let files = util::layer_path(layer);
        if files.is_empty() { return Err(format!("未知层：{}", layer)); }
        match layer {
            "startnotify" => plan_startnotify(&files, pkgs, &dir, dry, &mut res)?,
            "startup" => plan_startup(&files, pkgs, &dir, allow_startup, &mut res)?,
            _ => plan_single(layer, &files[0], pkgs, &dir, prohibit, &mut res)?,
        }
    }
    Ok(res)
}

fn print_dry(act: &str, b: &BuildResult) {
    for p in &b.plans {
        println!("PLAN {} {} {} {}", p.layer, p.file, p.sha_before, p.sha_after);
        for d in &p.delta { println!("  {}", d); }
    }
    for (op, pkg) in &b.dumpsys { println!("PLAN dumpsys {}{}", op, pkg); }
    for s in &b.skips {
        println!("SKIP {} {}", s.layer, s.file);
        if !s.note.is_empty() { println!("  i {}", s.note); }
        for c in &s.comments { println!("  {}", c); }
    }
    println!("DRY-RUN {}: {} file(s) would change; nothing written", act, b.plans.len());
}
fn append_bytes(path: &str, data: &[u8]) -> Result<(), String> {
    let mut f = fs::OpenOptions::new().create(true).append(true).open(path).map_err(|e| format!("无法写入 {}：{}", path, e))?;
    f.write_all(data).map_err(|e| format!("无法写入 {}：{}", path, e))?;
    f.flush().map_err(|e| e.to_string())?;
    let _ = f.sync_all();
    Ok(())
}
fn write_file_sync(path: &str, data: &[u8]) -> Result<(), String> {
    let mut f = fs::OpenOptions::new().create(true).write(true).truncate(true).open(path).map_err(|e| format!("无法写入 {}：{}", path, e))?;
    f.write_all(data).map_err(|e| format!("无法写入 {}：{}", path, e))?;
    f.flush().map_err(|e| e.to_string())?;
    let _ = f.sync_all();
    Ok(())
}
fn manifest_last_line(man: &str, file: &str) -> Option<String> {
    let text = fs::read_to_string(man).ok()?;
    let mut last: Option<String> = None;
    for line in text.lines() {
        if line.is_empty() || line.starts_with('#') { continue; }
        let first = line.split('|').next().unwrap_or("");
        if first == file { last = Some(line.to_string()); }
    }
    last
}
fn backup_file(file: &str) -> Result<String, String> {
    let sha = util::sha256_file(file)?;
    let m = util::meta(file)?;
    let base = util::now()?.to_string();
    let data = util::data_dir();
    let mut id = base.clone();
    let mut n = 0usize;
    loop {
        let dir = format!("{}/backups/{}", data, id);
        if !Path::new(&dir).is_dir() { break; }
        let man = format!("{}/manifest.tsv", dir);
        if let Some(line) = manifest_last_line(&man, file) {
            let f: Vec<&str> = line.split('|').collect();
            let rel = f.get(1).copied().unwrap_or("");
            let old = f.get(2).copied().unwrap_or("");
            let dest = format!("{}/{}", dir, rel);
            let same_copy = Path::new(&dest).is_file() && util::sha256_file(&dest).map(|s| s == sha).unwrap_or(false);
            if old == sha && same_copy { return Ok(id); }
            n += 1;
            if n > 99 { return Err(format!("备份 id 冲突过多：{}", base)); }
            id = format!("{}.{}", base, n);
            continue;
        }
        break;
    }
    let rel = format!("files/{}", file.trim_start_matches('/'));
    let dir = format!("{}/backups/{}", data, id);
    let dest = format!("{}/{}", dir, rel);
    if let Some(parent) = Path::new(&dest).parent() {
        fs::create_dir_all(parent).map_err(|e| format!("无法创建备份目录：{}：{}", parent.display(), e))?;
    }
    let bytes = fs::read(file).map_err(|e| format!("备份读取失败：{}：{}", file, e))?;
    fs::write(&dest, &bytes).map_err(|e| format!("备份失败：{}：{}", file, e))?;
    let _ = fs::set_permissions(&dest, fs::Permissions::from_mode(0o600));
    if util::sha256_file(&dest)? != sha {
        let _ = fs::remove_file(&dest);
        return Err(format!("备份校验失败：{}", file));
    }
    let man = format!("{}/manifest.tsv", dir);
    let need_header = fs::metadata(&man).map(|x| x.len() == 0).unwrap_or(true);
    if need_header {
        append_bytes(&man, nl("# path|copy|sha256|inode|user|group|mode|selinux|size|ts".to_string()).as_bytes())?;
    }
    let line = nl(format!("{}|{}|{}|{}|{}|{}|{}|{}|{}|{}", file, rel, sha, m.inode, m.user, m.group, m.mode, m.label, m.size, base));
    append_bytes(&man, line.as_bytes())?;
    Ok(id)
}
fn restore_file(id: &str, file: &str) -> Result<(), String> {
    if id.is_empty() || id.contains('/') || id.contains("..") { return Err(format!("非法备份 id：{}", id)); }
    let man = format!("{}/backups/{}/manifest.tsv", util::data_dir(), id);
    let line = manifest_last_line(&man, file).ok_or_else(|| format!("备份 {} 中没有 {} 的记录", id, file))?;
    let f: Vec<&str> = line.split('|').collect();
    let rel = f.get(1).copied().unwrap_or("");
    let sha = f.get(2).copied().unwrap_or("");
    if !rel.starts_with("files/") { return Err(format!("manifest 副本路径非法：{}", rel)); }
    let src = format!("{}/backups/{}/{}", util::data_dir(), id, rel);
    if !Path::new(&src).is_file() { return Err(format!("备份副本缺失：{}", src)); }
    if util::sha256_file(&src)? != sha { return Err(format!("备份副本损坏：{}", src)); }
    let bytes = fs::read(&src).map_err(|e| e.to_string())?;
    util::write_inplace(file, &bytes)?;
    if util::sha256_file(file)? != sha { return Err(format!("回写校验失败：{}", file)); }
    Ok(())
}

fn has_tab_nl(s: &str) -> bool { s.bytes().any(|b| b == 9u8 || b == 10u8) }
fn ledger_append(file: &str, b: &str, a: &str, st: &str) -> Result<(), String> {
    let data = util::data_dir();
    if data.is_empty() { return Err("BWL_DATA 未设置：拒绝写账本".to_string()); }
    if file.is_empty() { return Err("ledger_append 缺少 file".to_string()); }
    let bdef = if b.is_empty() { "-" } else { b };
    let adef = if a.is_empty() { "-" } else { a };
    let stdef = if st.is_empty() { "-" } else { st };
    if has_tab_nl(file) || has_tab_nl(bdef) || has_tab_nl(adef) || has_tab_nl(stdef) {
        return Err(format!("账本字段含制表符或换行：{}", file));
    }
    fs::create_dir_all(&data).map_err(|e| e.to_string())?;
    let led = format!("{}/ledger.tsv", data);
    let need_header = !Path::new(&led).exists() || fs::metadata(&led).map(|m| m.len() == 0).unwrap_or(false);
    if need_header {
        append_bytes(&led, nl("#ts\tfile\tsha_before\tsha_after\tstatus".to_string()).as_bytes()).map_err(|e| format!("无法创建账本：{}：{}", led, e))?;
    }
    let ts = util::now()?;
    let line = nl(format!("{}\t{}\t{}\t{}\t{}", ts, file, bdef, adef, stdef));
    append_bytes(&led, line.as_bytes()).map_err(|e| format!("账本追加失败：{}：{}", led, e))?;
    Ok(())
}
fn ledger_verify_all() -> bool {
    let led = format!("{}/ledger.tsv", util::data_dir());
    let text = match fs::read_to_string(&led) { Ok(t) => t, Err(_) => return true };
    let mut last: Vec<(String, String)> = Vec::new();
    for line in text.lines() {
        if line.is_empty() || line.starts_with('#') { continue; }
        let f: Vec<&str> = line.split('\t').collect();
        if f.len() < 2 { continue; }
        let file = f[1].to_string();
        let exp = if f.len() > 3 { f[3].to_string() } else { "-".to_string() };
        if let Some(pos) = last.iter().position(|(x, _)| x == &file) { last[pos].1 = exp; } else { last.push((file, exp)); }
    }
    let mut bad = false;
    for (file, exp) in &last {
        if exp == "-" { continue; }
        if !Path::new(file).is_file() { bad = true; continue; }
        match util::sha256_file(file) {
            Ok(now) => { if &now != exp { bad = true; } }
            Err(_) => { bad = true; }
        }
    }
    !bad
}
fn stash_meta(file: &str) {
    let dir = format!("{}/log", util::data_dir());
    if fs::create_dir_all(&dir).is_err() { return; }
    let m = match util::meta(file) { Ok(m) => m, Err(_) => return };
    let line = nl(format!("{}|{}|{}|{}|{}|{}", file, m.inode, m.user, m.group, m.mode, m.label));
    let _ = append_bytes(&format!("{}/meta-before.tsv", dir), line.as_bytes());
}
fn audit_append(file: &str, cmd: &str, sb: &str, sa: &str, dry: bool) -> Result<(), String> {
    if dry { return Ok(()); }
    let dir = format!("{}/log", util::data_dir());
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let stash = format!("{}/meta-before.tsv", dir);
    let mut before = "-".to_string();
    if let Ok(text) = fs::read_to_string(&stash) {
        let prefix = format!("{}|", file);
        let lines: Vec<&str> = text.lines().collect();
        if let Some(hit) = lines.iter().rev().find(|l| l.contains(&prefix)) {
            let f: Vec<&str> = hit.split('|').collect();
            let get = |i: usize| f.get(i).copied().unwrap_or("");
            before = format!("{}|{}|{}|{}|{}", get(1), get(2), get(3), get(4), get(5));
            let remaining: Vec<&str> = lines.iter().cloned().filter(|l| !l.contains(&prefix)).collect();
            if !remaining.is_empty() {
                let mut text2 = remaining.join("\n");
                text2.push('\n');
                let _ = write_file_sync(&stash, text2.as_bytes());
            }
        }
    }
    let after = util::meta(file).map(|m| m.short()).unwrap_or_else(|_| "-".to_string());
    let ts = util::now()?;
    let line = nl(format!("{}|{}|{}|{}|{}|{}|{}", ts, file, cmd, sb, sa, before, after));
    append_bytes(&format!("{}/write-audit.log", dir), line.as_bytes())
}
fn log_msg(level: &str, msg: &str, dry: bool) {
    if dry { return; }
    let dir = format!("{}/log", util::data_dir());
    if fs::create_dir_all(&dir).is_err() { return; }
    let ts = util::now().unwrap_or(0);
    let line = nl(format!("{} {} {}", ts, level, msg));
    let _ = append_bytes(&format!("{}/bwl.log", dir), line.as_bytes());
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DesiredMode { Keep, Update, Layer }
fn commit_desired(mode: DesiredMode, pkgs: &[String], dir: &str, layer_dirs: Option<&[(String, String)]>) -> Result<(), String> {
    match mode {
        DesiredMode::Keep => Ok(()),
        DesiredMode::Layer => desired_layer_update(pkgs, layer_dirs.unwrap_or(&[])),
        DesiredMode::Update => desired_update(pkgs, dir),
    }
}
fn write_layer_targets(map: &BTreeMap<(String, String), String>) -> Result<(), String> {
    let state = format!("{}/state", util::data_dir());
    fs::create_dir_all(&state).map_err(|e| format!("无法创建 {}：{}", state, e))?;
    let mut content = String::new();
    for ((p, l), d) in map {
        content.push_str(p); content.push('\t'); content.push_str(l); content.push('\t'); content.push_str(d); content.push('\n');
    }
    write_file_sync(&format!("{}/desired-layers.tsv", state), content.as_bytes())
}
fn desired_layer_map() -> BTreeMap<(String, String), String> {
    let mut map: BTreeMap<(String, String), String> = BTreeMap::new();
    for (p, l, d) in util::desired_layer_pairs() { map.insert((p, l), d); }
    map
}
fn desired_layer_clear(pkgs: &[String]) -> Result<(), String> {
    if util::desired_layer_pairs().is_empty() { return Ok(()); }
    let mut map = desired_layer_map();
    map.retain(|(p, _), _| !pkgs.iter().any(|x| x == p));
    write_layer_targets(&map)
}
fn desired_layer_record(pkgs: &[String], dirs: &[(String, String)]) -> Result<(), String> {
    let mut map = desired_layer_map();
    let mut specs: Vec<(&str, &str)> = Vec::new();
    for (l, d) in dirs {
        if !matches!(l.as_str(), "doze"|"optstatus"|"allowprohibit"|"oplusdoze"|"startnotify"|"startup") { continue; }
        if !matches!(d.as_str(), "on"|"off") { continue; }
        if l == "startup" && d == "off" { continue; }
        specs.push((l.as_str(), d.as_str()));
    }
    for p in pkgs {
        for (l, _) in &specs { map.remove(&(p.clone(), l.to_string())); }
        for (l, d) in &specs { map.insert((p.clone(), l.to_string()), d.to_string()); }
    }
    write_layer_targets(&map)
}
fn desired_layer_update(pkgs: &[String], dirs: &[(String, String)]) -> Result<(), String> {
    desired_remove(pkgs)?;
    desired_layer_record(pkgs, dirs)
}
fn desired_update(pkgs: &[String], dir: &str) -> Result<(), String> {
    let state = format!("{}/state", util::data_dir());
    fs::create_dir_all(&state).map_err(|e| format!("无法创建 {}：{}", state, e))?;
    let path = format!("{}/desired.json", state);
    let pairs = util::desired_pairs();
    let mut content = String::from("{\"packages\":{");
    let mut first = true;
    for (p, v) in &pairs {
        if pkgs.iter().any(|x| x == p) { continue; }
        if !first { content.push(','); }
        first = false;
        content.push('"'); content.push_str(&util::json_escape(p)); content.push('"');
        content.push(':');
        content.push('"'); content.push_str(&util::json_escape(v)); content.push('"');
    }
    for p in pkgs {
        if !first { content.push(','); }
        first = false;
        content.push('"'); content.push_str(&util::json_escape(p)); content.push('"');
        content.push(':');
        content.push('"'); content.push_str(&util::json_escape(dir)); content.push('"');
    }
    content.push_str("}}\n");
    write_file_sync(&path, content.as_bytes())?;
    desired_layer_clear(pkgs)
}
fn desired_remove(pkgs: &[String]) -> Result<(), String> {
    let state = format!("{}/state", util::data_dir());
    let path = format!("{}/desired.json", state);
    if !Path::new(&path).is_file() { return Ok(()); }
    fs::create_dir_all(&state).map_err(|e| format!("无法创建 {}：{}", state, e))?;
    let pairs = util::desired_pairs();
    let mut content = String::from("{\"packages\":{");
    let mut first = true;
    for (p, v) in &pairs {
        if pkgs.iter().any(|x| x == p) { continue; }
        if !first { content.push(','); }
        first = false;
        content.push('"'); content.push_str(&util::json_escape(p)); content.push('"');
        content.push(':');
        content.push('"'); content.push_str(&util::json_escape(v)); content.push('"');
    }
    content.push_str("}}\n");
    write_file_sync(&path, content.as_bytes())
}
fn desired_pkgs() -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for (p, v) in util::desired_pairs() {
        if (v == "on" || v == "off") && util::pkg_valid(&p) && !out.contains(&p) { out.push(p); }
    }
    out
}
fn safe_reason() -> Option<String> {
    let base = util::data_dir();
    if !base.is_empty() {
        let p = format!("{}/state/safe-mode", base);
        if Path::new(&p).is_file() {
            if let Ok(s) = fs::read_to_string(&p) {
                let first = s.lines().next().unwrap_or("");
                if !first.is_empty() { return Some(first.to_string()); }
            }
            return Some("state/safe-mode".to_string());
        }
    }
    let m = util::module_dir();
    if Path::new(&format!("{}/safe-mode/ON", m)).exists() { return Some("module/safe-mode/ON".to_string()); }
    if Path::new(&format!("{}/disable", m)).exists() { return Some("module/disable".to_string()); }
    None
}
fn safe_guard(act: &str, dry: bool) -> Option<i32> {
    let r = safe_reason()?;
    if dry {
        println!("NOTE {}: safe-mode 置位（{}）：dry-run 只打印提示，不写入", act, r);
        Some(0)
    } else {
        eprintln!("bwl: {}: safe-mode 置位（{}），拒绝写入", act, r);
        Some(1)
    }
}
fn gate(act: &str) -> bool {
    let man = format!("{}/backups/orig/manifest.tsv", util::data_dir());
    if !Path::new(&man).is_file() {
        eprintln!("bwl: {}: 写前基线门禁拒绝（零写入）：没有 backups/orig/manifest.tsv 基线；先执行 bwl backup --orig，或重启让 service.sh 建基线", act);
        return false;
    }
    let (touched, note) = util::touched_state();
    if touched {
        eprintln!("bwl: {}: 写前基线门禁拒绝（零写入）：backups/orig/manifest.tsv 与现状不一致（{}）；先看 bwl doctor，必要时 bwl restore / bwl revert-all", act, note);
        return false;
    }
    if !ledger_verify_all() {
        eprintln!("bwl: WARN {}: ledger 与现状不一致（不阻断写入；可看 bwl doctor）", act);
    }
    true
}

struct BackupRec { file: String, id: String }
struct WrittenRec { file: String, sha_before: String }
fn dumpsys_run(op: &str, pkg: &str) -> bool {
    let arg = format!("{}{}", op, pkg);
    Command::new("dumpsys")
        .args(["deviceidle", "whitelist", &arg])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}
fn rollback_files(backups: &[BackupRec], written: &[WrittenRec], dsdone: &[(String, String)], label: &str) -> bool {
    let mut rc = true;
    for (op, pkg) in dsdone {
        let inv = if op == "+" { "-" } else { "+" };
        if !dumpsys_run(inv, pkg) {
            eprintln!("bwl: dumpsys 回滚失败：{}{}", inv, pkg);
            rc = false;
        }
    }
    for b in backups {
        let cur = util::sha256_file(&b.file).unwrap_or_else(|_| "-".to_string());
        match restore_file(&b.id, &b.file) {
            Ok(_) => {
                println!("ROLLBACK {} ok", b.file);
                let sb = written.iter().rev().find(|w| w.file == b.file).map(|w| w.sha_before.clone());
                if let Some(sb) = sb {
                    if !sb.is_empty() {
                        if let Err(e) = ledger_append(&b.file, &cur, &sb, "rollback") {
                            eprintln!("bwl: 回滚记账失败（文件已恢复）：{}（{}）", b.file, e);
                        }
                        let _ = audit_append(&b.file, &format!("{}:rollback", label), &cur, &sb, false);
                    }
                }
            }
            Err(e) => {
                eprintln!("bwl: 回滚失败：{}（备份 id {}）：{}", b.file, b.id, e);
                rc = false;
            }
        }
    }
    rc
}

fn profile_file() -> Option<String> {
    if let Some(v) = util::env_nonempty("BWL_PROFILES") {
        if Path::new(&v).is_file() { return Some(v); }
    }
    let p2 = format!("{}/state/profiles.json", util::data_dir());
    if Path::new(&p2).is_file() { return Some(p2); }
    let p3 = format!("{}/docs/profiles.json", util::module_dir());
    if Path::new(&p3).is_file() { return Some(p3); }
    None
}
fn profile_name_valid(name: &str) -> bool {
    !name.is_empty() && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}
fn line_has_profile_name(line: &[u8], name: &[u8]) -> bool {
    let pat: &[u8] = br#""name""#;
    let mut i = 0usize;
    while i + pat.len() <= line.len() {
        if &line[i..i + pat.len()] == pat {
            let mut j = i + pat.len();
            while j < line.len() && is_space_byte(line[j]) { j += 1; }
            if j < line.len() && line[j] == b':' {
                j += 1;
                while j < line.len() && is_space_byte(line[j]) { j += 1; }
                if j < line.len() && line[j] == b'"' {
                    j += 1;
                    let e = j + name.len();
                    if e < line.len() && &line[j..e] == name && line[e] == b'"' { return true; }
                }
            }
        }
        i += 1;
    }
    false
}
fn extract_packages_content(line: &[u8]) -> Option<Vec<u8>> {
    let pat: &[u8] = br#""packages""#;
    let mut positions: Vec<usize> = Vec::new();
    let mut i = 0usize;
    while i + pat.len() <= line.len() {
        if &line[i..i + pat.len()] == pat { positions.push(i); }
        i += 1;
    }
    for pos in positions.iter().rev() {
        let mut j = pos + pat.len();
        while j < line.len() && is_space_byte(line[j]) { j += 1; }
        if j >= line.len() || line[j] != b':' { continue; }
        j += 1;
        while j < line.len() && is_space_byte(line[j]) { j += 1; }
        if j >= line.len() || line[j] != b'[' { continue; }
        j += 1;
        let start = j;
        while j < line.len() && line[j] != b']' { j += 1; }
        if j < line.len() && line[j] == b']' { return Some(line[start..j].to_vec()); }
    }
    None
}
fn extract_profile_pkg(seg: &[u8]) -> Option<Vec<u8>> {
    let mut i = seg.len();
    while i > 0 {
        i -= 1;
        if seg[i] != b'"' { continue; }
        let mut j = i + 1;
        while j < seg.len() && (seg[j].is_ascii_alphanumeric() || seg[j] == b'_' || seg[j] == b'.') { j += 1; }
        if j < seg.len() && seg[j] == b'"' { return Some(seg[i + 1..j].to_vec()); }
    }
    None
}
fn profile_packages(name: &str) -> Option<Vec<String>> {
    if !profile_name_valid(name) { return None; }
    let f = profile_file()?;
    let data = fs::read(&f).ok()?;
    let name_b = name.as_bytes();
    let mut target: Option<&[u8]> = None;
    for line in split_lines(&data) {
        if line_has_profile_name(line, name_b) { target = Some(line); break; }
    }
    let line = target?;
    let content = extract_packages_content(line)?;
    let mut pkgs: Vec<String> = Vec::new();
    for seg in content.split(|&b| b == b',') {
        if let Some(cap) = extract_profile_pkg(seg) {
            if !cap.is_empty() {
                let p = String::from_utf8_lossy(&cap).into_owned();
                if util::pkg_valid(&p) { pkgs.push(p); }
            }
        }
    }
    if pkgs.is_empty() { None } else { Some(pkgs) }
}
fn args_without_cmd(args: &[String]) -> Vec<&String> {
    let ci = args.iter().position(|a| !a.starts_with('-'));
    let mut v: Vec<&String> = Vec::new();
    for (i, a) in args.iter().enumerate() { if Some(i) != ci { v.push(a); } }
    v
}
fn readonly_block() -> bool {
    if env::var("BWL_READONLY").ok().as_deref() == Some("1") {
        err("BWL_READONLY=1：写命令拒绝执行");
        return true;
    }
    false
}
fn wait_doze_dsync(done: &[(String, String)]) {
    if done.is_empty() { return; }
    let has_fixtures = env::var("BWL_FIXTURES").ok().map(|v| !v.is_empty()).unwrap_or(false);
    let wait_env = env::var("BWL_DUMPSYS_WAIT_SECS").ok().filter(|v| !v.is_empty());
    if has_fixtures && wait_env.is_none() { return; }
    let secs: u64 = wait_env.as_deref().unwrap_or("10").parse::<u64>().unwrap_or(10);
    if secs == 0 { return; }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(secs);
    loop {
        let all = done.iter().all(|(op, pkg)| {
            let want = if op == "+" { "on" } else { "off" };
            util::layer_state("doze", pkg) == want
        });
        if all { return; }
        if std::time::Instant::now() >= deadline { break; }
        std::thread::sleep(std::time::Duration::from_millis(250));
    }
    log_msg("WARN", &format!("doze: dumpsys 已执行但 deviceidle.xml 未在 {}s 内反映目标状态（继续；系统稍后落盘）", secs), false);
}

fn run_write(act: &str, default_dir: &str, dry: bool, prohibit: bool, pkgs: &[String], layer_dirs: Option<&[(String, String)]>, allow_startup: bool, mode: DesiredMode) -> i32 {
    if let Some(rc) = safe_guard(act, dry) { return rc; }
    let builder = match build_plan(default_dir, pkgs, layer_dirs, prohibit, allow_startup, dry) {
        Ok(b) => b,
        Err(e) => { err(&e); return 1; }
    };
    let label = format!("{}:{}", act, pkgs.join(","));
    if dry {
        print_dry(act, &builder);
        return 0;
    }
    for g in &builder.gates { eprintln!("bwl: {}: {}", act, g); }
    if !gate(act) { return 1; }
    for l in &builder.pending_logs { log_msg("WARN", l, false); }
    if builder.plans.is_empty() {
        if let Err(e) = commit_desired(mode, pkgs, default_dir, layer_dirs) {
            eprintln!("bwl: {}: {}", act, e);
            return 1;
        }
        println!("OK {}: 0 file(s) written (already in target state)", act);
        return 0;
    }
    let mut backups: Vec<BackupRec> = Vec::new();
    for p in &builder.plans {
        match backup_file(&p.file) {
            Ok(id) => backups.push(BackupRec { file: p.file.clone(), id }),
            Err(e) => {
                eprintln!("bwl: 备份失败：{}（{}）", p.file, e);
                if !rollback_files(&backups, &[], &[], &label) {
                    eprintln!("bwl: 回滚未完全成功，请人工核对");
                }
                return 1;
            }
        }
    }
    let mut written: Vec<WrittenRec> = Vec::new();
    let mut dsdone: Vec<(String, String)> = Vec::new();
    let mut fail = false;
    let mut doze_ds_ok = false;
    for p in &builder.plans {
        let mut skip_write = false;
        if p.layer == "doze" && !builder.dumpsys.is_empty() {
            let mut dsok = true;
            let mut dsnew: Vec<(String, String)> = Vec::new();
            for (op, pkg) in &builder.dumpsys {
                if dumpsys_run(op, pkg) {
                    println!("WROTE dumpsys {}{}", op, pkg);
                    dsnew.push((op.clone(), pkg.clone()));
                } else { dsok = false; }
            }
            if dsok {
                dsdone.extend(dsnew);
                doze_ds_ok = true;
                skip_write = true;
            } else {
                let mut inv_fail = false;
                for (op, pkg) in &dsnew {
                    let inv = if op == "+" { "-" } else { "+" };
                    if !dumpsys_run(inv, pkg) {
                        eprintln!("bwl: dumpsys 部分失败逆操作失败：{}{}", inv, pkg);
                        inv_fail = true;
                    }
                }
                if inv_fail { fail = true; break; }
                log_msg("WARN", "doze: dumpsys 通道部分/全部失败，已逆操作成功项，兜底原地写", dry);
            }
        }
        if skip_write { continue; }
        stash_meta(&p.file);
        if let Err(e) = util::write_inplace(&p.file, &p.new_bytes) {
            eprintln!("bwl: 原地写失败：{} {}（{}）", p.layer, p.file, e);
            written.push(WrittenRec { file: p.file.clone(), sha_before: p.sha_before.clone() });
            fail = true;
            break;
        }
        written.push(WrittenRec { file: p.file.clone(), sha_before: p.sha_before.clone() });
        println!("WROTE {} {} {} {}", p.layer, p.file, p.sha_before, p.sha_after);
        log_msg("INFO", &format!("{} {} {} {} {}", act, p.layer, p.file, p.sha_before, p.sha_after), dry);
    }
    if !fail && !dsdone.is_empty() {
        wait_doze_dsync(&dsdone);
    }
    if !fail {
        for p in &builder.plans {
            if p.layer == "doze" && doze_ds_ok { continue; }
            let ok = util::sha256_file(&p.file).map(|s| s == p.sha_after).unwrap_or(false);
            if !ok {
                eprintln!("bwl: 校验失败：{} {}", p.layer, p.file);
                fail = true;
                break;
            }
            if let Err(e) = ledger_append(&p.file, &p.sha_before, &p.sha_after, "ok") {
                eprintln!("bwl: 账本写入失败：{}（{}）", p.file, e);
                fail = true;
                break;
            }
            if let Err(e) = audit_append(&p.file, &label, &p.sha_before, &p.sha_after, dry) {
                eprintln!("bwl: 审计写入失败：{}（{}）", p.file, e);
                fail = true;
                break;
            }
        }
    }
    if fail {
        if rollback_files(&backups, &written, &dsdone, &label) {
            eprintln!("bwl: {}: 已回滚全部目标，未保留任何改动", act);
        } else {
            eprintln!("bwl: 回滚未完全成功，请人工核对");
        }
        return 1;
    }
    if let Err(e) = commit_desired(mode, pkgs, default_dir, layer_dirs) {
        eprintln!("bwl: 更新 desired.json 失败，回滚全部目标（{}）", e);
        if !rollback_files(&backups, &written, &dsdone, &label) {
            eprintln!("bwl: 回滚未完全成功，请人工核对");
        }
        return 1;
    }
    println!("OK {}: {} file(s) written", act, builder.plans.len());
    0
}

fn usage_toggle(act: &str) {
    eprintln!("usage: bwl {} [--dry-run] <pkg>...", act);
    eprintln!("  --dry-run      只打印计划与差异，零落盘");
    eprintln!("  --no-prohibit  仅 off / freeze：移出 <allow> 但不写入 <prohibit>（off 不持久）");
}
fn usage_apply() { eprintln!("usage: bwl apply [--dry-run]"); }
fn usage_layer() {
    eprintln!("usage: bwl layer <pkg> <layer>=<on|off> [<layer>=<on|off> ...] [--dry-run] [--allow-startup]");
    eprintln!("  可写层：allowprohibit oplusdoze doze optstatus startnotify startup");
}
fn cmd_toggle(act: &str, args: &[String]) -> i32 {
    if readonly_block() { return 1; }
    let dir = match act {
        "on" | "unfreeze" => "on",
        "off" | "freeze" => "off",
        _ => { err(&format!("未知命令：{}", act)); return 2; }
    };
    let mut dry = util::dry_run();
    let mut prohibit = true;
    let mut pkgs: Vec<String> = Vec::new();
    for a in args_without_cmd(args) {
        match a.as_str() {
            "--dry-run" => dry = true,
            "--no-prohibit" => {
                if dir != "off" { err("--no-prohibit 只能用于 off / freeze"); return 2; }
                prohibit = false;
            }
            "--force-stop" => {
                err("--force-stop 未实现：禁止杀进程与禁用应用，freeze 只关各层白名单");
                return 2;
            }
            "-h" | "--help" => { usage_toggle(act); return 0; }
            s if s.starts_with('-') => {
                err(&format!("未知选项：{}", s));
                usage_toggle(act);
                return 2;
            }
            _ => {
                if let Some(exp) = profile_packages(a) {
                    for p in exp {
                        if util::pkg_valid(&p) { pkgs.push(p); } else {
                            err(&format!("profile {} 含非法包名：{}", a, p));
                            return 2;
                        }
                    }
                } else if util::pkg_valid(a) {
                    pkgs.push(a.clone());
                } else {
                    err(&format!("非法包名：{}", a));
                    return 2;
                }
            }
        }
    }
    if pkgs.is_empty() {
        match act {
            "freeze" | "unfreeze" => {
                pkgs = desired_pkgs();
                if pkgs.is_empty() {
                    err(&format!("{}: 没有指定包，state/desired.json 里也没有可用的包", act));
                    return 1;
                }
            }
            _ => { usage_toggle(act); return 2; }
        }
    }
    run_write(act, dir, dry, prohibit, &pkgs, None, false, DesiredMode::Update)
}
pub fn cmd_on(args: &[String]) -> i32 { cmd_toggle("on", args) }
pub fn cmd_off(args: &[String]) -> i32 { cmd_toggle("off", args) }
pub fn cmd_freeze(args: &[String]) -> i32 { cmd_toggle("freeze", args) }
pub fn cmd_unfreeze(args: &[String]) -> i32 { cmd_toggle("unfreeze", args) }

pub fn cmd_layer(args: &[String]) -> i32 {
    if readonly_block() { return 1; }
    let mut dry = util::dry_run();
    let mut allow_startup = false;
    let mut pkg: Option<String> = None;
    let mut specs: Vec<String> = Vec::new();
    for a in args_without_cmd(args) {
        match a.as_str() {
            "--dry-run" => dry = true,
            "--allow-startup" => allow_startup = true,
            "-h" | "--help" => { usage_layer(); return 0; }
            s if s.starts_with('-') => {
                err(&format!("layer: 未知选项：{}", s));
                usage_layer();
                return 2;
            }
            _ => {
                if pkg.is_none() { pkg = Some(a.clone()); } else { specs.push(a.clone()); }
            }
        }
    }
    let pkg = match pkg {
        Some(p) if !specs.is_empty() && util::pkg_valid(&p) => p,
        _ => { usage_layer(); return 2; }
    };
    let mut dirs: Vec<(String, String)> = Vec::new();
    for s in &specs {
        let eq = match s.find('=') {
            Some(i) => i,
            None => { err(&format!("layer: 参数应为 layer=on 或 layer=off：{}", s)); return 2; }
        };
        let l = &s[..eq];
        let d = &s[eq + 1..];
        if !WRITE_LAYERS.iter().any(|x| *x == l) {
            err(&format!("layer: 不可写或不支持的层：{}", l));
            return 2;
        }
        if d != "on" && d != "off" {
            err(&format!("layer: 方向必须是 on/off：{}", s));
            return 2;
        }
        dirs.push((l.to_string(), d.to_string()));
    }
    run_write("layer", "on", dry, true, &[pkg], Some(&dirs), allow_startup, DesiredMode::Layer)
}

pub fn cmd_apply(args: &[String]) -> i32 {
    if readonly_block() { return 1; }
    let mut dry = util::dry_run();
    for a in args_without_cmd(args) {
        match a.as_str() {
            "--dry-run" => dry = true,
            "-h" | "--help" => { usage_apply(); return 0; }
            _ => {
                err(&format!("apply 不接受包名（按 state/desired.json 收敛）：{}", a));
                usage_apply();
                return 2;
            }
        }
    }
    if let Some(rc) = safe_guard("apply", dry) { return rc; }
    let pairs: Vec<(String, String)> = util::desired_pairs().into_iter().filter(|(p, d)| util::pkg_valid(p) && (d == "on" || d == "off")).collect();
    let layer_pairs = util::desired_layer_pairs();
    if pairs.is_empty() && layer_pairs.is_empty() {
        println!("NOTE apply: state/desired.json 无可用条目，无需收敛");
        return 0;
    }
    let mut on_list: Vec<String> = Vec::new();
    let mut off_list: Vec<String> = Vec::new();
    let mut layer_groups: Vec<(String, Vec<(String, String)>)> = Vec::new();
    let mut nd = 0usize;
    for (pkg, des) in &pairs {
        let mut dl = String::new();
        for layer in WRITE_LAYERS.iter() {
            let st = util::layer_state(layer, pkg);
            match *layer {
                "startup" => {
                    if des != "on" { continue; }
                    if st == "on" { continue; }
                    if env::var("BWL_ALLOW_STARTUP_WRITE").ok().as_deref() != Some("1") {
                        println!("WARN apply: {} startup={} 未纠正（BWL_ALLOW_STARTUP_WRITE=0）", pkg, st);
                        continue;
                    }
                }
                "optstatus" => {
                    if st == *des { continue; }
                    if des == "off" && st == "na" { continue; }
                }
                _ => { if st == *des { continue; } }
            }
            dl.push_str(&format!(" {}={}", layer, st));
        }
        if !dl.is_empty() {
            println!("DRIFT {} desired={}{}", pkg, des, dl);
            if des == "on" { on_list.push(pkg.clone()); } else { off_list.push(pkg.clone()); }
            nd += 1;
        }
    }
    let mut layer_targets: Vec<(String, Vec<(String, String)>)> = Vec::new();
    for (pkg, layer, dir) in &layer_pairs {
        if pairs.iter().any(|(p, _)| p == pkg) { continue; }
        let mut found = false;
        for (gp, vals) in layer_targets.iter_mut() {
            if gp == pkg { vals.push((layer.clone(), dir.clone())); found = true; break; }
        }
        if !found { layer_targets.push((pkg.clone(), vec![(layer.clone(), dir.clone())])); }
    }
    for (pkg, targets) in &layer_targets {
        let mut specs: Vec<(String, String)> = Vec::new();
        let mut dl = String::new();
        for (layer, dir) in targets {
            let st = util::layer_state(layer, pkg);
            match layer.as_str() {
                "startup" => {
                    if dir != "on" { continue; }
                    if st == "on" { continue; }
                    if env::var("BWL_ALLOW_STARTUP_WRITE").ok().as_deref() != Some("1") {
                        println!("WARN apply: {} startup={} 未纠正（BWL_ALLOW_STARTUP_WRITE=0）", pkg, st);
                        continue;
                    }
                }
                "optstatus" => {
                    if st == *dir { continue; }
                    if dir == "off" && st == "na" { continue; }
                }
                _ => { if st == *dir { continue; } }
            }
            specs.push((layer.clone(), dir.clone()));
            if !dl.is_empty() { dl.push(' '); }
            dl.push_str(&format!("{}={}", layer, dir));
        }
        if specs.is_empty() { continue; }
        println!("DRIFT {} layers={}", pkg, dl);
        layer_groups.push((pkg.clone(), specs));
        nd += 1;
    }
    println!("APPLY {} package(s) drifted", nd);
    if nd == 0 {
        if !dry {
            if !gate("apply") { return 1; }
        }
        println!("OK apply: 0 package(s) drifted; nothing to do");
        return 0;
    }
    let mut rc = 0;
    if !on_list.is_empty() {
        if run_write("apply", "on", dry, true, &on_list, None, false, DesiredMode::Update) != 0 { rc = 1; }
    }
    if rc == 0 && !off_list.is_empty() {
        if run_write("apply", "off", dry, true, &off_list, None, false, DesiredMode::Update) != 0 { rc = 1; }
    }
    if rc == 0 && !layer_groups.is_empty() {
        for (pkg, specs) in &layer_groups {
            if run_write("apply", "on", dry, true, &[pkg.clone()], Some(specs), false, DesiredMode::Keep) != 0 { rc = 1; break; }
        }
    }
    if rc != 0 { return 1; }
    if dry {
        println!("DRY-RUN apply: {} package(s) drifted; nothing written", nd);
    } else {
        println!("OK apply: {} package(s) converged", nd);
    }
    0
}
