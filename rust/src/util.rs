// Shared helpers for the Rust CLI.  Pure std; no external crates.
use crate::sha256;
use std::collections::{HashMap, HashSet};
use std::env;
use std::ffi::CString;
use std::fs;
use std::io::Write;
use std::os::raw::{c_char, c_void};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

pub const VERSION: &str = "0.4.3";
pub const LAYER_IDS: [&str; 8] = ["doze","invalid","optstatus","allowprohibit","oplusdoze","startnotify","startup","rompreset"];

extern "C" {
    fn lgetxattr(path: *const c_char, name: *const c_char, value: *mut c_void, size: usize) -> isize;
}

#[derive(Debug, Clone)]
pub enum Json {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}
impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self { Json::Obj(m) => m.iter().find(|(k,_)| k == key).map(|(_,v)| v), _ => None }
    }
    pub fn as_str(&self) -> Option<&str> { match self { Json::Str(s) => Some(s), _ => None } }
    pub fn as_bool(&self) -> Option<bool> { match self { Json::Bool(b) => Some(*b), _ => None } }
    pub fn as_u64(&self) -> Option<u64> { match self { Json::Num(n) => Some(*n as u64), _ => None } }
    pub fn as_arr(&self) -> Option<&Vec<Json>> { match self { Json::Arr(a) => Some(a), _ => None } }
    pub fn as_obj(&self) -> Option<&Vec<(String, Json)>> { match self { Json::Obj(o) => Some(o), _ => None } }
    pub fn get_str(&self, key: &str) -> Option<String> { self.get(key).and_then(|v| v.as_str()).map(|s| s.to_string()) }
}

struct Parser<'a> { b: &'a [u8], i: usize }
impl<'a> Parser<'a> {
    fn ws(&mut self) { while self.i < self.b.len() && matches!(self.b[self.i], b' '|b'\t'|b'\r'|b'\n') { self.i += 1; } }
    fn parse(&mut self) -> Option<Json> {
        self.ws();
        if self.i >= self.b.len() { return None; }
        let c = self.b[self.i];
        match c {
            b'{' => self.obj(), b'[' => self.arr(), b'"' => self.str().map(Json::Str),
            b't' => { if self.b[self.i..].starts_with(b"true") { self.i += 4; Some(Json::Bool(true)) } else { None } }
            b'f' => { if self.b[self.i..].starts_with(b"false") { self.i += 5; Some(Json::Bool(false)) } else { None } }
            b'n' => { if self.b[self.i..].starts_with(b"null") { self.i += 4; Some(Json::Null) } else { None } }
            b'-'|b'0'..=b'9' => self.num(),
            _ => None,
        }
    }
    fn str(&mut self) -> Option<String> {
        if self.i >= self.b.len() || self.b[self.i] != b'"' { return None; }
        self.i += 1;
        let mut out = String::new();
        while self.i < self.b.len() {
            let c = self.b[self.i];
            self.i += 1;
            if c == b'"' { return Some(out); }
            if c == b'\\' {
                if self.i >= self.b.len() { return None; }
                let e = self.b[self.i]; self.i += 1;
                match e {
                    b'"' => out.push('"'), b'\\' => out.push('\\'), b'/' => out.push('/'),
                    b'b' => out.push('\u{8}'), b'f' => out.push('\u{c}'), b'n' => out.push('\n'),
                    b'r' => out.push('\r'), b't' => out.push('\t'),
                    b'u' => {
                        if self.i + 4 > self.b.len() { return None; }
                        let h = std::str::from_utf8(&self.b[self.i..self.i+4]).ok()?;
                        let v = u32::from_str_radix(h, 16).ok()?;
                        self.i += 4;
                        out.push(char::from_u32(v)?);
                    }
                    _ => return None,
                }
            } else { out.push(c as char); }
        }
        None
    }
    fn num(&mut self) -> Option<Json> {
        let st = self.i;
        while self.i < self.b.len() && matches!(self.b[self.i], b'-'|b'+'|b'.'|b'e'|b'E'|b'0'..=b'9') { self.i += 1; }
        let s = std::str::from_utf8(&self.b[st..self.i]).ok()?;
        s.parse::<f64>().ok().map(Json::Num)
    }
    fn arr(&mut self) -> Option<Json> {
        self.i += 1; let mut v = Vec::new(); self.ws();
        if self.i < self.b.len() && self.b[self.i] == b']' { self.i += 1; return Some(Json::Arr(v)); }
        loop {
            v.push(self.parse()?); self.ws();
            if self.i >= self.b.len() { return None; }
            match self.b[self.i] { b',' => { self.i += 1; }, b']' => { self.i += 1; return Some(Json::Arr(v)); }, _ => return None }
        }
    }
    fn obj(&mut self) -> Option<Json> {
        self.i += 1; let mut v = Vec::new(); self.ws();
        if self.i < self.b.len() && self.b[self.i] == b'}' { self.i += 1; return Some(Json::Obj(v)); }
        loop {
            self.ws();
            let k = self.str()?; self.ws();
            if self.i >= self.b.len() || self.b[self.i] != b':' { return None; }
            self.i += 1; let val = self.parse()?; v.push((k, val)); self.ws();
            if self.i >= self.b.len() { return None; }
            match self.b[self.i] { b',' => { self.i += 1; }, b'}' => { self.i += 1; return Some(Json::Obj(v)); }, _ => return None }
        }
    }
}
pub fn parse_json(s: &str) -> Option<Json> { Parser { b: s.as_bytes(), i: 0 }.parse() }
pub fn read_json(path: &str) -> Option<Json> { fs::read(path).ok().and_then(|b| parse_json(&String::from_utf8_lossy(&b))) }

pub fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len()+8);
    for c in s.chars() {
        match c {
            '\\' => out.push_str("\\\\"), '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"), '\r' => out.push_str("\\r"), '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

pub fn env_nonempty(k: &str) -> Option<String> { env::var(k).ok().filter(|s| !s.is_empty()) }
pub fn fixtures() -> String { env_nonempty("BWL_FIXTURES").unwrap_or_default() }
pub fn module_dir() -> String {
    if let Some(v) = env_nonempty("BWL_MODULE") { return v; }
    if let Ok(exe) = env::current_exe() {
        if let Some(bin) = exe.parent() {
            if bin.file_name().and_then(|s| s.to_str()) == Some("bin") {
                if let Some(root) = bin.parent() { return root.to_string_lossy().into_owned(); }
            }
        }
    }
    "/data/adb/modules/bwl".to_string()
}
pub fn data_dir() -> String { env_nonempty("BWL_DATA").unwrap_or_else(|| "/data/adb/bwl".to_string()) }
pub fn dry_run() -> bool { env_nonempty("BWL_DRY_RUN").map(|v| v == "1").unwrap_or(false) }
pub fn now() -> Result<u64, String> {
    if let Some(v) = env_nonempty("BWL_NOW") { return v.parse::<u64>().map_err(|_| format!("时间戳非法：{}", v)); }
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).map_err(|e| e.to_string())
}
pub fn pkg_valid(s: &str) -> bool { !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.') }

pub fn layer_real(id: &str) -> Vec<String> {
    let v: Vec<&str> = match id {
        "doze" => vec!["/data/system/deviceidle.xml"],
        "invalid" => vec!["/data/system/doze_wl_invalid.xml"],
        "optstatus" => vec!["/data/oplus/os/battery/power_consum_opt_status.xml"],
        "allowprohibit" => vec!["/data/oplus/os/battery/allow_prohibit_app.xml"],
        "oplusdoze" => vec!["/data/oplus/os/battery/doze_wl_local.xml"],
        "startnotify" => vec!["/data/oplus/os/battery/not_restrict.xml","/data/oplus/os/battery/startinfo_white.xml","/data/oplus/os/battery/notify_whitelist.xml"],
        "startup" => vec!["/data/oplus/os/startup/startup_manager.xml","/data/oplus/os/bpm/sys_elsa_config_list.xml"],
        "rompreset" => vec!["/system_ext/oplus/sys_deviceidle_whitelist.xml"],
        _ => vec![],
    };
    v.into_iter().map(|s| s.to_string()).collect()
}
pub fn layer_fixture(id: &str) -> Vec<String> {
    let v: Vec<&str> = match id {
        "doze" => vec!["01-deviceidle.xml"], "invalid" => vec!["02-doze_wl_invalid.xml"],
        "optstatus" => vec!["03-power_consum_opt_status.xml"], "allowprohibit" => vec!["04-allow_prohibit_app.xml"],
        "oplusdoze" => vec!["05-doze_wl_local.xml"],
        "startnotify" => vec!["06-not_restrict.xml","07-startinfo_white.xml","08-notify_whitelist.xml"],
        "startup" => vec!["09-startup_manager.xml","10-sys_elsa_config_list.xml"],
        "rompreset" => vec!["11-sys_deviceidle_whitelist.xml"], _ => vec![],
    };
    v.into_iter().map(|s| s.to_string()).collect()
}
pub fn layer_path(id: &str) -> Vec<String> {
    let f = fixtures();
    if f.is_empty() { layer_real(id) } else { layer_fixture(id).into_iter().map(|x| format!("{}/{}", f.trim_end_matches('/'), x)).collect() }
}
pub fn layer_readonly(id: &str) -> bool { matches!(id, "invalid" | "rompreset") }
pub fn layer_ok(id: &str) -> bool {
    let files = layer_path(id); !files.is_empty() && files.iter().all(|f| fs::File::open(f).is_ok())
}
pub fn fixture_by_basename(base: &str) -> Option<String> {
    for id in LAYER_IDS { for f in layer_fixture(id) { if f == base { return Some(format!("{}/{}", fixtures().trim_end_matches('/'), f)); } } }
    None
}
pub fn actual_path(p: &str) -> Option<String> {
    let f = fixtures();
    if f.is_empty() { return Some(p.to_string()); }
    let base = Path::new(p).file_name().and_then(|s| s.to_str())?;
    if let Some(a) = fixture_by_basename(base) { return Some(a); }
    if p.starts_with(&f) { return Some(p.to_string()); }
    None
}
pub fn read_string(path: &str) -> Result<String, String> {
    fs::read(path).map(|b| String::from_utf8_lossy(&b).into_owned()).map_err(|e| format!("{}: {}", path, e))
}
pub fn read_bytes(path: &str) -> Result<Vec<u8>, String> { fs::read(path).map_err(|e| format!("{}: {}", path, e)) }
pub fn sha256_hex(data: &[u8]) -> String { sha256::hex(data) }
pub fn sha256_file(path: &str) -> Result<String, String> {
    fs::read(path).map(|b| sha256::hex(&b)).map_err(|e| format!("{}: {}", path, e))
}
pub fn which(cmd: &str) -> Option<String> {
    if let Ok(path) = env::var("PATH") { for d in env::split_paths(&path) { let p = d.join(cmd); if p.is_file() { return Some(p.to_string_lossy().into_owned()); } } }
    None
}
pub fn channel() -> String {
    match env_nonempty("BWL_CHANNEL").unwrap_or_else(|| "auto".to_string()).as_str() {
        "dumpsys" => "dumpsys".to_string(), "file" => "file".to_string(),
        _ => if fixtures().is_empty() && which("dumpsys").is_some() { "dumpsys".to_string() } else { "file".to_string() },
    }
}

pub struct Meta { pub inode: u64, pub user: String, pub group: String, pub mode: String, pub label: String, pub size: u64 }
impl Meta {
    pub fn short(&self) -> String { format!("{}|{}|{}|{}|{}", self.inode, self.user, self.group, self.mode, self.label) }
    pub fn full(&self) -> String { format!("{}|{}|{}|{}|{}|{}", self.inode, self.user, self.group, self.mode, self.label, self.size) }
    pub fn baseline(&self) -> String { format!("{}|{}|{}|{}", self.user, self.group, self.mode, self.label) }
}
fn passwd_map() -> &'static HashMap<u32, String> {
    static M: OnceLock<HashMap<u32, String>> = OnceLock::new();
    M.get_or_init(|| {
        let mut m = HashMap::new();
        for a in [0u32, 1000, 2000, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014, 1015, 1016, 1017, 1018, 1019, 1020, 1021, 1022, 1023, 1024] {
            m.insert(a, match a { 0 => "root".to_string(), 1000 => "system".to_string(), 2000 => "shell".to_string(), _ => a.to_string() });
        }
        for p in ["/system/etc/passwd", "/etc/passwd"] {
            if let Ok(s) = fs::read_to_string(p) {
                for line in s.lines() {
                    let f: Vec<&str> = line.split(':').collect();
                    if f.len() >= 3 { if let Ok(u) = f[2].parse::<u32>() { if f[0].chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') { m.insert(u, f[0].to_string()); } } }
                }
            }
        }
        m
    })
}
fn group_map() -> &'static HashMap<u32, String> {
    static M: OnceLock<HashMap<u32, String>> = OnceLock::new();
    M.get_or_init(|| {
        let mut m = HashMap::new();
        m.insert(0, "root".to_string()); m.insert(1000, "system".to_string()); m.insert(2000, "shell".to_string());
        for p in ["/system/etc/group", "/etc/group"] {
            if let Ok(s) = fs::read_to_string(p) {
                for line in s.lines() { let f: Vec<&str> = line.split(':').collect(); if f.len() >= 3 { if let Ok(g) = f[2].parse::<u32>() { if f[0].chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') { m.insert(g, f[0].to_string()); } } } }
            }
        }
        m
    })
}
pub fn selinux_label(path: &str) -> String {
    if let Ok(cpath) = CString::new(path) {
        if let Ok(cname) = CString::new("security.selinux") {
            let mut buf = [0u8; 1024];
            let n = unsafe { lgetxattr(cpath.as_ptr(), cname.as_ptr(), buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n > 0 {
                let len = buf[..n as usize].iter().position(|&b| b == 0).unwrap_or(n as usize);
                let s = String::from_utf8_lossy(&buf[..len]).to_string();
                if s.contains(':') { return s; }
            }
        }
    }
    "-".to_string()
}
pub fn meta(path: &str) -> Result<Meta, String> {
    let md = fs::metadata(path).map_err(|e| format!("{}: {}", path, e))?;
    let uid = md.uid(); let gid = md.gid();
    let user = passwd_map().get(&uid).cloned().unwrap_or_else(|| uid.to_string());
    let group = group_map().get(&gid).cloned().unwrap_or_else(|| gid.to_string());
    Ok(Meta { inode: md.ino(), user, group, mode: format!("{:o}", md.mode() & 0o777), label: selinux_label(path), size: md.len() })
}
pub fn meta_short(path: &str) -> Result<String, String> { meta(path).map(|m| m.short()) }
pub fn meta_full(path: &str) -> Result<String, String> { meta(path).map(|m| m.full()) }

// Compare baseline owner/group/mode/label only (inode intentionally ignored).
pub fn touched_state() -> (bool, String) {
    let man = format!("{}/backups/orig/manifest.tsv", data_dir());
    let text = match fs::read_to_string(&man) { Ok(t) => t, Err(_) => return (true, format!("no orig manifest ({}); assuming touched", man)) };
    let mut rows = 0usize; let mut touched = false; let mut notes = Vec::new();
    let required: Vec<String> = ["doze","optstatus","allowprohibit","oplusdoze","startnotify","startup"]
        .iter().flat_map(|id| layer_path(id)).collect();
    let mut covered: Vec<String> = Vec::new();
    let mut header = true; let mut idx_p=1usize; let mut idx_u=3usize; let mut idx_g=4usize; let mut idx_m=5usize; let mut idx_l=6usize; let mut idx_i=7usize;
    for (ln, raw) in text.lines().enumerate() {
        if raw.trim().is_empty() { continue; }
        let line = raw.replace('\t', "|").replace('\r', " ");
        let fields: Vec<String> = line.split('|').map(|s| s.trim().to_string()).collect();
        if fields.is_empty() { continue; }
        let first = fields[0].clone();
        if header {
            let c0 = first.trim_start_matches('#').trim();
            if matches!(c0, "path"|"file"|"filepath") {
                header = false;
                for (k, f) in fields.iter().enumerate() {
                    let c = f.trim_start_matches('#').trim();
                    match c { "path"|"file"|"filepath" => idx_p=k+1, "user"|"owner" => idx_u=k+1, "group" => idx_g=k+1, "mode"|"perm"|"permission" => idx_m=k+1, "label"|"context"|"selinux" => idx_l=k+1, "inode"|"ino" => idx_i=k+1, _ => {} }
                }
                continue;
            }
        }
        if first.starts_with('#') { continue; }
        header = false;
        fn fld(f: &[String], i: usize) -> String { f.get(i-1).cloned().unwrap_or_default() }
        let p = fld(&fields, idx_p); let u = fld(&fields, idx_u); let g = fld(&fields, idx_g); let m = fld(&fields, idx_m); let l = fld(&fields, idx_l); let ino = fld(&fields, idx_i);
        if p.is_empty() { continue; }
        if p == "/data/system/doze_wl_invalid.xml" || p.ends_with("/02-doze_wl_invalid.xml") { continue; }
        rows += 1;
        let bad = if !p.starts_with('/') { Some("bad path") }
            else if !(m.len() == 3 || m.len() == 4) || !m.chars().all(|c| ('0'..='7').contains(&c)) { Some("bad mode") }
            else if ino.is_empty() || !ino.chars().all(|c| c.is_ascii_digit()) { Some("bad inode") }
            else if !(l == "-" || l.contains(':')) { Some("bad label") }
            else if u.is_empty() || g.is_empty() { Some("missing owner") }
            else { None };
        if let Some(why) = bad { touched = true; if notes.len() < 8 { notes.push(format!("line{}: {};", ln+1, why)); } continue; }
        let act = actual_path(&p);
        let act = match act { Some(a) => a, None => { touched = true; if notes.len() < 8 { notes.push(format!("{}: not a bwl layer path;", p)); } continue; } };
        if !covered.iter().any(|x| x == &act) { covered.push(act.clone()); }
        let md = match fs::metadata(&act) { Ok(m) => m, Err(_) => { touched = true; if notes.len() < 8 { notes.push(format!("{}: missing;", p)); } continue; } };
        let cur = format!("{}|{}|{}|{}", passwd_map().get(&md.uid()).cloned().unwrap_or_else(|| md.uid().to_string()), group_map().get(&md.gid()).cloned().unwrap_or_else(|| md.gid().to_string()), format!("{:o}", md.mode() & 0o777), selinux_label(&act));
        let want = format!("{}|{}|{}|{}", u, g, m, l);
        if cur != want { touched = true; if notes.len() < 8 { notes.push(format!("{}: want {} got {};", p, want, cur)); } }
    }
    if rows == 0 { touched = true; notes.push("orig manifest has no data rows;".to_string()); }
    let missing: Vec<String> = required.iter().filter(|p| !covered.iter().any(|c| c == *p)).map(|p| Path::new(p).file_name().and_then(|x| x.to_str()).unwrap_or(p.as_str()).to_string()).collect();
    if !missing.is_empty() {
        touched = true;
        if notes.len() < 8 { notes.push(format!("orig manifest 未覆盖可写层文件: {};", missing.join(" "))); }
    }
    (touched, notes.join(" "))
}

pub fn desired_pairs() -> Vec<(String, String)> {
    let path = format!("{}/state/desired.json", data_dir());
    let root = match read_json(&path) { Some(v) => v, None => return Vec::new() };
    let mut out: Vec<(String,String)> = Vec::new();
    let mut add = |p: String, v: String| {
        if pkg_valid(&p) && matches!(v.as_str(), "on"|"off"|"unset") && !out.iter().any(|(x,_)| x == &p) { out.push((p, v)); }
    };
    if let Some(pk) = root.get("packages") {
        match pk {
            Json::Obj(m) => for (k,v) in m {
                if let Some(s) = v.as_str() { add(k.clone(), s.to_string()); }
                else if let Some(s) = v.get("desired").and_then(|x| x.as_str()) { add(k.clone(), s.to_string()); }
            },
            Json::Arr(a) => for it in a {
                let p = it.get("pkg").and_then(|x| x.as_str()).or_else(|| it.get("package").and_then(|x| x.as_str())).unwrap_or("");
                let v = it.get("desired").and_then(|x| x.as_str()).unwrap_or("");
                add(p.to_string(), v.to_string());
            },
            _ => {}
        }
    } else if let Json::Obj(m) = &root {
        for (k,v) in m { if let Some(s) = v.as_str() { if k.contains('.') { add(k.clone(), s.to_string()); } } }
    }
    out
}

pub fn desired_layer_pairs() -> Vec<(String, String, String)> {
    let path = format!("{}/state/desired-layers.tsv", data_dir());
    let text = match fs::read_to_string(&path) { Ok(t) => t, Err(_) => return Vec::new() };
    let mut out: Vec<(String, String, String)> = Vec::new();
    for raw in text.lines() {
        let line = raw.trim_end_matches('\r');
        if line.trim().is_empty() || line.starts_with('#') { continue; }
        let parts: Vec<&str> = line.split('\t').collect();
        if parts.len() < 3 { continue; }
        let p = parts[0].trim(); let l = parts[1].trim(); let d = parts[2].trim();
        if !pkg_valid(p) || !matches!(l, "doze"|"optstatus"|"allowprohibit"|"oplusdoze"|"startnotify"|"startup") || !matches!(d, "on"|"off") { continue; }
        if !out.iter().any(|(x, y, _)| x == p && y == l) { out.push((p.to_string(), l.to_string(), d.to_string())); }
    }
    out
}

pub fn installed_packages() -> Vec<(String, u64)> {
    // Match shell bwl: only the device packages.list is authoritative.  Tests may
    // override explicitly with BWL_PACKAGES_LIST, but fixtures never change it.
    let paths = match env::var("BWL_PACKAGES_LIST") {
        Ok(p) if !p.is_empty() => vec![p],
        _ => vec!["/data/system/packages.list".to_string()],
    };
    let mut out = Vec::new();
    for p in paths {
        if !Path::new(&p).is_file() { continue; }
        if let Ok(s) = fs::read_to_string(&p) {
            for line in s.lines() {
                let mut it = line.split_whitespace();
                if let (Some(pkg), Some(uid)) = (it.next(), it.next()) {
                    if let Ok(u) = uid.parse::<u64>() { if pkg_valid(pkg) && !out.iter().any(|(x,_)| x == pkg) { out.push((pkg.to_string(), u)); } }
                }
            }
        }
    }
    out
}

pub fn layer_state(id: &str, pkg: &str) -> String {
    if !layer_ok(id) { return "na".to_string(); }
    let files = layer_path(id); let contents: Vec<String> = files.iter().filter_map(|f| fs::read_to_string(f).ok()).collect();
    match id {
        "doze" => if contents.iter().any(|c| c.contains(&format!("n=\"{}\"", pkg))) { "on".to_string() } else { "off".to_string() },
        "invalid" => if contents.iter().any(|c| c.contains(&format!("<wl>{}</wl>", pkg))) { "off".to_string() } else { "on".to_string() },
        "optstatus" => {
            let open = format!("<{}>", pkg); let close = format!("</{}>", pkg);
            for c in &contents { if let Some(a) = c.find(&open) { let rest = &c[a+open.len()..]; if let Some(b) = rest.find(&close) { let v = rest[..b].trim(); let on = env_nonempty("BWL_OPTSTATUS_ON").unwrap_or_else(|| "5".to_string()); let off = env_nonempty("BWL_OPTSTATUS_OFF").unwrap_or_else(|| "1".to_string()); return if v == on { "on".to_string() } else if v == off { "off".to_string() } else { "na".to_string() }; } } }
            "na".to_string()
        }
        "allowprohibit" => if contents.iter().any(|c| c.contains(&format!("<allow>{}</allow>", pkg))) && !contents.iter().any(|c| c.contains(&format!("<prohibit>{}</prohibit>", pkg))) { "on".to_string() } else { "off".to_string() },
        "oplusdoze" => if contents.iter().any(|c| c.contains(&format!("<wl>{}</wl>", pkg))) { "on".to_string() } else { "off".to_string() },
        "startnotify" => {
            let ok = contents.len() == 3;
            if !ok { return "na".to_string(); }
            let needle = format!("att=\"{}\"", pkg);
            if contents.iter().all(|c| c.contains(&needle)) { "on".to_string() } else { "off".to_string() }
        }
        "startup" => {
            let restricted = contents.iter().any(|c| restricted_xml(c, pkg));
            if restricted { "off".to_string() } else { "on".to_string() }
        }
        "rompreset" => if contents.iter().any(|c| c.contains(&format!("<wl>{}</wl>", pkg))) { "on".to_string() } else { "na".to_string() },
        _ => "na".to_string(),
    }
}
fn restricted_xml(content: &str, pkg: &str) -> bool {
    let mut pos = 0usize;
    while let Some(a) = content[pos..].find('<') {
        let st = pos + a;
        let rest = &content[st..];
        if rest.starts_with("</") || rest.starts_with("<?") || rest.starts_with("<!") { pos = st + 1; continue; }
        let end = match rest.find('>') { Some(e) => st + e, None => break };
        let tag = &content[st+1..end];
        let name = tag.split_whitespace().next().unwrap_or("").split('/').next().unwrap_or("");
        let lname = name.to_ascii_lowercase();
        if ["black","prevent","restrict","forbid","deny","prohibit"].iter().any(|k| lname.contains(k)) {
            if tag.contains(&format!("\"{}\"", pkg)) || tag.contains(&format!("\"{}#", pkg)) || tag.contains(&format!("#{}\"", pkg)) { return true; }
            // Text content: <blackguardActivity>some.Class</blackguardActivity>
            let text_start = end + 1;
            let text_end = content[text_start..].find('<').map(|x| text_start + x).unwrap_or(content.len());
            let text = content[text_start..text_end].trim();
            if !text.is_empty() {
                for tok in text.split('#') {
                    if tok.trim() == pkg { return true; }
                }
            }
        }
        pos = end + 1;
    }
    false
}

pub fn log_line(level: &str, msg: &str) -> Result<(), String> {
    if dry_run() { return Ok(()); }
    let dir = format!("{}/log", data_dir()); fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let ts = now().unwrap_or(0);
    let mut f = fs::OpenOptions::new().create(true).append(true).open(format!("{}/bwl.log", dir)).map_err(|e| e.to_string())?;
    writeln!(f, "{} {} {}", ts, level, msg).map_err(|e| e.to_string())?;
    Ok(())
}

// Write a file in place, preserving inode.  Returns Ok(()) or Err(message). On mismatch it tries to restore orig.
pub fn write_inplace(path: &str, new: &[u8]) -> Result<(), String> {
    let old = fs::read(path).map_err(|e| format!("读文件失败 {}: {}", path, e))?;
    let before = fs::metadata(path).map_err(|e| e.to_string())?;
    let inode = before.ino();
    let fd = fs::OpenOptions::new().write(true).truncate(true).open(path).map_err(|e| format!("打开失败 {}: {}", path, e))?;
    let mut w = std::io::BufWriter::new(fd);
    w.write_all(new).and_then(|_| w.flush()).map_err(|e| format!("写入失败 {}: {}", path, e))?;
    let _ = w.get_ref().sync_all();
    drop(w);
    let new_sha = sha256_hex(new); let got = sha256_file(path)?;
    let after = fs::metadata(path).map_err(|e| e.to_string())?;
    if got == new_sha && after.ino() == inode { return Ok(()); }
    // best-effort rollback
    let _ = fs::write(path, &old);
    Err(format!("原地写校验失败（sha256 或 inode 不符）：{}", path))
}
