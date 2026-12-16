use crate::util::{self, Json};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::io::Write;
use std::path::Path;

fn emit(s: &str) {
    let mut out = std::io::stdout();
    let _ = out.write_all(s.as_bytes());
    let _ = out.flush();
}

fn opt_on() -> String {
    util::env_nonempty("BWL_OPTSTATUS_ON").unwrap_or_else(|| "5".to_string())
}
fn opt_off() -> String {
    util::env_nonempty("BWL_OPTSTATUS_OFF").unwrap_or_else(|| "1".to_string())
}

fn raw_channel() -> String {
    match util::env_nonempty("BWL_CHANNEL")
        .unwrap_or_else(|| "auto".to_string())
        .as_str()
    {
        "dumpsys" => "dumpsys".to_string(),
        "file" => "file".to_string(),
        _ => "auto".to_string(),
    }
}

fn layer_note(id: &str) -> String {
    match id {
        "invalid" => "只读诊断：本工具不写该文件；命中即被 Hans 判为不在白名单，需在系统设置里手动解除".to_string(),
        "optstatus" => format!(
            "on 期望 = BWL_OPTSTATUS_ON({})、off 期望 = BWL_OPTSTATUS_OFF({})、无条目 = na；值域仅静态分析，未真机确认",
            opt_on(),
            opt_off()
        ),
        "doze" => "AOSP doze exemption; on = listed".to_string(),
        "allowprohibit" => "on = in allow and not in prohibit".to_string(),
        "oplusdoze" => "Oplus local doze table; on = listed".to_string(),
        "startnotify" => "3 files; on = present in all three".to_string(),
        "startup" => "on = no restriction entry in either file".to_string(),
        "rompreset" => "ROM preset, read-only reference".to_string(),
        _ => String::new(),
    }
}

// (running, mode, pid) - mirrors bwl_watcher_state in module/lib/read.sh.
fn watcher_state() -> (bool, String, u64) {
    let dir = format!("{}/state", util::data_dir());
    let mut running = false;
    let mut mode = "none".to_string();
    let mut pid: u64 = 0;
    let jf = format!("{}/watcher.json", dir);
    if Path::new(&jf).is_file() {
        if let Some(j) = util::read_json(&jf) {
            if j.get("running").and_then(|v| v.as_bool()) == Some(true) {
                running = true;
            }
            if let Some(m) = j.get_str("mode") {
                if matches!(m.as_str(), "none" | "inotify" | "lowfreq") {
                    mode = m;
                }
            }
            if let Some(p) = j.get("pid").and_then(|v| v.as_u64()) {
                pid = p;
            }
        }
    } else {
        let pf = format!("{}/watcher.pid", dir);
        if Path::new(&pf).is_file() {
            if let Ok(s) = fs::read_to_string(&pf) {
                let t: String = s.chars().filter(|c| !c.is_whitespace()).collect();
                if !t.is_empty() && t.chars().all(|c| c.is_ascii_digit()) {
                    if let Ok(p) = t.parse::<u64>() {
                        pid = p;
                    }
                }
            }
            if pid != 0 && Path::new(&format!("/proc/{}", pid)).is_dir() {
                running = true;
            }
            let mf = format!("{}/watcher.mode", dir);
            if Path::new(&mf).is_file() {
                if let Ok(s) = fs::read_to_string(&mf) {
                    let t: String = s.chars().filter(|c| !c.is_whitespace()).collect();
                    if matches!(t.as_str(), "none" | "inotify" | "lowfreq") {
                        mode = t;
                    }
                }
            }
        }
    }
    (running, mode, pid)
}

// (ts, file, sha256) from the last audit record.
fn last_write() -> (u64, String, String) {
    let mut ts: u64 = 0;
    let mut file = String::new();
    let mut sha = String::new();
    let path = format!("{}/log/write-audit.log", util::data_dir());
    if Path::new(&path).is_file() {
        if let Ok(text) = fs::read_to_string(&path) {
            if let Some(line) = text.lines().last() {
                if !line.is_empty() {
                    let fields: Vec<&str> = line.split('|').collect();
                    if let Some(f1) = fields.first() {
                        if !f1.is_empty() && f1.chars().all(|c| c.is_ascii_digit()) {
                            ts = f1.parse::<u64>().unwrap_or(0);
                        }
                    }
                    if let Some(f2) = fields.get(1) {
                        file = f2.to_string();
                    }
                    for f in &fields {
                        let b = f.as_bytes();
                        if b.len() == 64
                            && b.iter()
                                .all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
                        {
                            sha = f.to_string();
                            break;
                        }
                    }
                }
            }
        }
    }
    (ts, file, sha)
}

// (id, ts, files) for every backups/<id> directory except orig.
fn backups() -> Vec<(String, u64, u64)> {
    let dir = format!("{}/backups", util::data_dir());
    let mut out = Vec::new();
    if let Ok(rd) = fs::read_dir(&dir) {
        let mut names: Vec<String> = Vec::new();
        for e in rd.flatten() {
            if e.path().is_dir() {
                names.push(e.file_name().to_string_lossy().into_owned());
            }
        }
        names.sort();
        for id in names {
            if id == "orig" {
                continue;
            }
            let ts = if !id.is_empty() && id.chars().all(|c| c.is_ascii_digit()) {
                id.parse::<u64>().unwrap_or(0)
            } else {
                0
            };
            let base = format!("{}/{}", dir, id);
            let man = format!("{}/manifest.tsv", base);
            let n = if Path::new(&man).is_file() {
                fs::read(&man)
                    .map(|b| b.iter().filter(|&&c| c == b'\n').count() as u64)
                    .unwrap_or(0)
            } else {
                fs::read_dir(&base)
                    .map(|r| {
                        r.flatten()
                            .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
                            .count() as u64
                    })
                    .unwrap_or(0)
            };
            out.push((id, ts, n));
        }
    }
    out
}

fn positionals<'a>(args: &'a [String], cmd: &str) -> Vec<&'a String> {
    let mut skipped = false;
    let mut out = Vec::new();
    for a in args {
        if !skipped && a == cmd {
            skipped = true;
            continue;
        }
        if a.starts_with('-') {
            continue;
        }
        out.push(a);
    }
    out
}

// "<pkg> <desired>" for every tracked package, first occurrence wins.
fn status_pairs(args: &[String], cmd: &str) -> Vec<(String, String)> {
    let mut out = util::desired_pairs();
    for a in positionals(args, cmd) {
        if util::pkg_valid(a) && !out.iter().any(|(p, _)| p == a) {
            out.push((a.clone(), "unset".to_string()));
        }
    }
    out
}

fn status_json_string(pairs: &[(String, String)], dry_flag: bool) -> String {
    let now = util::now().unwrap_or(0);
    let (touched, tnote) = util::touched_state();
    let dry = util::dry_run() || dry_flag;
    let channel = raw_channel();
    let (wr, wm, wp) = watcher_state();
    let (lts, lfile, lsha) = last_write();
    let bks = backups();

    let mut pkgset: BTreeSet<String> = BTreeSet::new();
    for (p, _) in pairs {
        pkgset.insert(p.clone());
    }

    let mut out = String::new();
    out.push_str("{\n");
    out.push_str("  \"schema\": \"bwl.status/1\",\n");
    out.push_str(&format!("  \"version\": \"{}\",\n", util::VERSION));
    out.push_str(&format!("  \"generatedAt\": {},\n", now));
    out.push_str(&format!("  \"dryRun\": {},\n", dry));
    out.push_str(&format!("  \"channel\": \"{}\",\n", channel));
    out.push_str(&format!("  \"systemStateTouched\": {},\n", touched));

    out.push_str("  \"layers\": [\n");
    for (li, id) in util::LAYER_IDS.iter().enumerate() {
        if li > 0 {
            out.push_str(",\n");
        }
        let paths = util::layer_path(id).join(",");
        let ro = util::layer_readonly(id);
        let ok = util::layer_ok(id);
        let mut note = layer_note(id);
        if !ok {
            note.push_str("; layer files missing or unreadable");
        }
        if !tnote.is_empty() {
            note.push_str(&format!("; systemStateTouched: {}", tnote));
        }
        let mut pk = String::new();
        for (i, (p, _)) in pairs.iter().enumerate() {
            if i > 0 {
                pk.push(',');
            }
            pk.push_str(&format!(
                "\"{}\":\"{}\"",
                util::json_escape(p),
                util::layer_state(id, p)
            ));
        }
        out.push_str(&format!(
            "    {{\"id\": \"{}\", \"path\": \"{}\", \"readOnly\": {}, \"ok\": {}, \"packages\": {{{}}}, \"note\": \"{}\"}}",
            id,
            util::json_escape(&paths),
            ro,
            ok,
            pk,
            util::json_escape(&note)
        ));
    }
    out.push_str("\n  ],\n");

    out.push_str("  \"packages\": {");
    for (pi, pkg) in pkgset.iter().enumerate() {
        if pi > 0 {
            out.push(',');
        }
        let desired = pairs
            .iter()
            .find(|(p, _)| p == pkg)
            .map(|(_, d)| d.clone())
            .unwrap_or_else(|| "unset".to_string());
        let mut layers_s = String::new();
        let mut drift_s: Vec<String> = Vec::new();
        let mut on_count = 0usize;
        let mut off_count = 0usize;
        for id in util::LAYER_IDS.iter().copied() {
            let ok = util::layer_ok(id);
            let st = util::layer_state(id, pkg);
            if !layers_s.is_empty() {
                layers_s.push(',');
            }
            layers_s.push_str(&format!("\"{}\":\"{}\"", id, st));
            if id != "rompreset" && id != "invalid" && ok {
                if st == "on" {
                    on_count += 1;
                } else if st == "off" {
                    off_count += 1;
                }
            }
            if id != "rompreset"
                && id != "invalid"
                && (desired == "on" || desired == "off")
                && st != desired
            {
                drift_s.push(format!("{}:want={},got={}", id, desired, st));
            }
        }
        let actual = if on_count + off_count == 0 {
            "unknown"
        } else if off_count == 0 {
            "on"
        } else if on_count == 0 {
            "off"
        } else {
            "partial"
        };
        let drift_json: Vec<String> = drift_s
            .iter()
            .map(|d| format!("\"{}\"", util::json_escape(d)))
            .collect();
        out.push_str("\n    \"");
        out.push_str(&util::json_escape(pkg));
        out.push_str("\": {\"desired\": \"");
        out.push_str(&desired);
        out.push_str("\", \"actual\": \"");
        out.push_str(actual);
        out.push_str("\", \"drift\": [");
        out.push_str(&drift_json.join(","));
        out.push_str("], \"layers\": {");
        out.push_str(&layers_s);
        out.push_str("}}");
    }
    out.push_str("\n  },\n");

    out.push_str(&format!(
        "  \"watcher\": {{\"running\": {}, \"mode\": \"{}\", \"pid\": {}}},\n",
        wr, wm, wp
    ));
    out.push_str(&format!(
        "  \"lastWrite\": {{\"ts\": {}, \"file\": \"{}\", \"sha256\": \"{}\"}},\n",
        lts,
        util::json_escape(&lfile),
        util::json_escape(&lsha)
    ));
    let mut bj = String::new();
    for (i, (id, ts, n)) in bks.iter().enumerate() {
        if i > 0 {
            bj.push(',');
        }
        bj.push_str(&format!(
            "{{\"id\":\"{}\",\"ts\":{},\"files\":{}}}",
            util::json_escape(id),
            ts,
            n
        ));
    }
    out.push_str(&format!("  \"backups\": [{}],\n", bj));

    out.push_str("  \"drift\": [");
    let mut drifts: Vec<String> = Vec::new();
    for (pkg, desired) in pairs {
        if desired != "on" && desired != "off" {
            continue;
        }
        for id in util::LAYER_IDS.iter().copied() {
            if id == "rompreset" || id == "invalid" {
                continue;
            }
            let st = util::layer_state(id, pkg);
            if st != *desired {
                drifts.push(format!(
                    "{{\"pkg\":\"{}\",\"layer\":\"{}\",\"want\":\"{}\",\"got\":\"{}\"}}",
                    util::json_escape(pkg),
                    id,
                    desired,
                    st
                ));
            }
        }
    }
    out.push_str(&drifts.join(","));
    out.push_str("]\n}\n");
    out
}

fn layers_table() -> String {
    let mut out = String::from("id\treadOnly\tok\tpaths\tsemantics\n");
    for id in util::LAYER_IDS.iter().copied() {
        let ro = if util::layer_readonly(id) { "1" } else { "0" };
        let ok = if util::layer_ok(id) { "1" } else { "0" };
        let paths = util::layer_path(id).join(",");
        out.push_str(&format!(
            "{}\t{}\t{}\t{}\t{}\n",
            id,
            ro,
            ok,
            paths,
            layer_note(id)
        ));
    }
    out
}

fn status_text(pairs: &[(String, String)]) -> String {
    let mut out = String::new();
    out.push_str("bwl status (read-only)\n");
    let fx = util::fixtures();
    if !fx.is_empty() {
        out.push_str(&format!("mode: offline ({})\n", fx));
    } else {
        out.push_str("mode: device\n");
    }
    out.push_str(&format!("data: {}\n", util::data_dir()));
    out.push_str(&layers_table());
    let (touched, _) = util::touched_state();
    out.push_str(&format!("systemStateTouched: {}\n", touched));
    for (p, d) in pairs {
        out.push_str(&format!("{} desired={}", p, d));
        for id in util::LAYER_IDS.iter().copied() {
            out.push_str(&format!(" {}={}", id, util::layer_state(id, p)));
        }
        out.push('\n');
    }
    out
}

fn off_not_persistent(pkg: &str) -> bool {
    if !util::pkg_valid(pkg) {
        return false;
    }
    if !util::layer_ok("allowprohibit") {
        return false;
    }
    let files = util::layer_path("allowprohibit");
    let f = match files.first() {
        Some(x) => x,
        None => return false,
    };
    let content = match fs::read_to_string(f) {
        Ok(c) => c,
        Err(_) => return false,
    };
    if content.contains(&format!("<allow>{}</allow>", pkg)) {
        return false;
    }
    if content.contains(&format!("<prohibit>{}</prohibit>", pkg)) {
        return false;
    }
    true
}

// Read-only equivalent of ledger_verify_all: true when every last record's
// sha_after matches the current file. A missing ledger counts as consistent.
fn ledger_consistent() -> bool {
    let path = format!("{}/ledger.tsv", util::data_dir());
    let text = match fs::read_to_string(&path) {
        Ok(t) => t,
        Err(_) => return true,
    };
    let mut order: Vec<String> = Vec::new();
    let mut last: HashMap<String, String> = HashMap::new();
    for line in text.lines() {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let fields: Vec<&str> = line.split('\t').collect();
        if fields.len() < 2 {
            continue;
        }
        let f = fields[1].to_string();
        if f.is_empty() {
            continue;
        }
        if !last.contains_key(&f) {
            order.push(f.clone());
        }
        let exp = if fields.len() >= 4 {
            fields[3].to_string()
        } else {
            "-".to_string()
        };
        last.insert(f, exp);
    }
    for f in order {
        let exp = match last.get(&f) {
            Some(e) => e.clone(),
            None => continue,
        };
        if exp == "-" {
            continue;
        }
        if !Path::new(&f).is_file() {
            return false;
        }
        match util::sha256_file(&f) {
            Ok(got) => {
                if got != exp {
                    return false;
                }
            }
            Err(_) => return false,
        }
    }
    true
}

fn doctor_report(pairs: &[(String, String)]) -> (String, i32) {
    let mut bad = false;
    let mut out = String::new();
    out.push_str("bwl doctor (read-only)\n");
    let data = util::data_dir();
    if Path::new(&data).is_dir() {
        out.push_str(&format!("ok    data dir {}\n", data));
    } else {
        out.push_str(&format!("FAIL  data dir missing: {}\n", data));
        bad = true;
    }
    for id in util::LAYER_IDS.iter().copied() {
        if util::layer_ok(id) {
            out.push_str(&format!("ok    layer {}\n", id));
        } else {
            out.push_str(&format!("FAIL  layer {}: file missing or unreadable\n", id));
            bad = true;
        }
    }
    for (p, _) in pairs {
        if util::layer_state("invalid", p) == "off" {
            out.push_str(&format!("hint: invalid-listed {}\n", p));
        }
    }
    for (p, d) in pairs {
        if d == "off" && off_not_persistent(p) {
            out.push_str(&format!(
                "warn  allowprohibit {}: off 不持久（未写入 <prohibit>）\n",
                p
            ));
        }
    }
    let (touched, tnote) = util::touched_state();
    if !touched {
        out.push_str("ok    metadata matches backups/orig/manifest.tsv\n");
    } else {
        out.push_str(&format!("FAIL  systemStateTouched: {}\n", tnote));
        bad = true;
    }
    let desired_path = format!("{}/state/desired.json", data);
    let layer_tsv = format!("{}/state/desired-layers.tsv", data);
    if Path::new(&desired_path).is_file() || Path::new(&layer_tsv).is_file() {
        if !util::desired_pairs().is_empty() || !util::desired_layer_pairs().is_empty() {
            out.push_str("ok    state/desired.json parsed\n");
        } else {
            out.push_str("warn  state/desired targets empty\n");
        }
    } else {
        out.push_str("warn  state/desired.json absent\n");
    }
    if ledger_consistent() {
        out.push_str("ok    ledger consistent\n");
    } else {
        out.push_str("FAIL  ledger_verify_all reported a mismatch\n");
        bad = true;
    }
    let audit = format!("{}/log/write-audit.log", data);
    if fs::File::open(&audit).is_ok() {
        out.push_str("ok    write-audit.log readable\n");
    } else {
        out.push_str("warn  write-audit.log absent\n");
    }
    let (wr, wm, wp) = watcher_state();
    out.push_str(&format!(
        "info  watcher {}|{}|{}\n",
        if wr { "true" } else { "false" },
        wm,
        wp
    ));
    let raw = util::env_nonempty("BWL_CHANNEL").unwrap_or_else(|| "auto".to_string());
    out.push_str(&format!(
        "info  channel {} (resolved {})\n",
        raw,
        util::channel()
    ));
    (out, if bad { 1 } else { 0 })
}

// ------------------------------------------------------------- ui bwl.ui/1 ---

fn ui_pkg_valid(s: &str) -> bool {
    let mut it = s.chars();
    match it.next() {
        Some(c) if c.is_ascii_alphabetic() => {}
        _ => return false,
    }
    s.chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.')
        && s.contains('.')
}

fn json_to_string(v: &Json) -> String {
    match v {
        Json::Null => "null".to_string(),
        Json::Bool(b) => {
            if *b {
                "true".to_string()
            } else {
                "false".to_string()
            }
        }
        Json::Num(n) => {
            if n.is_finite() && n.fract() == 0.0 && n.abs() < 9_007_199_254_740_992.0 {
                format!("{}", *n as i64)
            } else {
                format!("{}", n)
            }
        }
        Json::Str(s) => format!("\"{}\"", util::json_escape(s)),
        Json::Arr(a) => format!(
            "[{}]",
            a.iter().map(json_to_string).collect::<Vec<_>>().join(",")
        ),
        Json::Obj(o) => format!(
            "{{{}}}",
            o.iter()
                .map(|(k, val)| format!("\"{}\":{}", util::json_escape(k), json_to_string(val)))
                .collect::<Vec<_>>()
                .join(",")
        ),
    }
}

fn mattr(k: &str, v: &str, kind: &str, tag: &str, out: &mut BTreeSet<String>) {
    match kind {
        "doze" | "invalid" | "oplusdoze" | "rompreset" => {
            if k == "n" || k.is_empty() {
                let p = v.trim_matches(|c| c == ' ' || c == '\t');
                if ui_pkg_valid(p) {
                    out.insert(p.to_string());
                }
            }
        }
        "allowprohibit" => {
            if k.is_empty() {
                let lt = tag.to_ascii_lowercase();
                if (lt == "allow" || lt == "prohibit") && ui_pkg_valid(v) {
                    out.insert(v.to_string());
                }
            }
        }
        "optstatus" => {
            if k.is_empty()
                && ui_pkg_valid(tag)
                && !v.is_empty()
                && v.chars().all(|c| c.is_ascii_digit())
            {
                out.insert(tag.to_string());
            }
        }
        "startnotify" => {
            if k == "att" && ui_pkg_valid(v) {
                out.insert(v.to_string());
            }
        }
        "startup" => {
            let lt = tag.to_ascii_lowercase();
            if !v.is_empty()
                && ["black", "prevent", "restrict", "forbid", "deny", "prohibit"]
                    .iter()
                    .any(|x| lt.contains(x))
            {
                for t in v.split('#') {
                    if ui_pkg_valid(t) {
                        out.insert(t.to_string());
                    }
                }
            }
        }
        _ => {}
    }
}

// One line of a layer XML file: collect package names the way the WebUI awk
// scanner does (tag attributes + element text).
fn scan_xml_line(line: &str, kind: &str, out: &mut BTreeSet<String>) {
    for seg in line.split('<') {
        if seg.is_empty() {
            continue;
        }
        let chars: Vec<char> = seg.chars().collect();
        let c0 = chars[0];
        if c0 == '!' || c0 == '?' || c0 == '/' {
            continue;
        }
        if !(c0.is_ascii_alphabetic() || c0 == '_') {
            continue;
        }
        let mut ti = 1usize;
        while ti < chars.len()
            && (chars[ti].is_ascii_alphanumeric()
                || matches!(chars[ti], '_' | '.' | ':' | '-'))
        {
            ti += 1;
        }
        let tag: String = chars[..ti].iter().collect();
        let rest: String = chars[ti..].iter().collect();
        let rc: Vec<char> = rest.chars().collect();
        let mut i = 0usize;
        while i < rc.len() {
            let c = rc[i];
            if c.is_ascii_alphanumeric() || c == '_' || c == ':' || c == '-' {
                let ks = i;
                let mut j = i;
                while j < rc.len()
                    && (rc[j].is_ascii_alphanumeric()
                        || rc[j] == '_'
                        || rc[j] == ':'
                        || rc[j] == '-')
                {
                    j += 1;
                }
                if j + 1 < rc.len() && rc[j] == '=' && rc[j + 1] == '"' {
                    let mut k2 = j + 2;
                    while k2 < rc.len() && rc[k2] != '"' {
                        k2 += 1;
                    }
                    if k2 < rc.len() {
                        let key: String = rc[ks..j].iter().collect();
                        let val: String = rc[j + 2..k2].iter().collect();
                        mattr(&key, &val, kind, &tag, out);
                        i = k2 + 1;
                        continue;
                    }
                }
                i = j;
            } else {
                i += 1;
            }
        }
        if let Some(gt) = rest.find('>') {
            let txt = rest[gt + 1..]
                .trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
            if !txt.is_empty() {
                mattr("", txt, kind, &tag, out);
            }
        }
    }
}

// util::parse_json decodes strings byte-by-byte (each byte as a Latin-1
// char), so raw UTF-8 labels come back mojibake. Undo that when every char
// fits in one byte; strings that already hold proper Unicode stay untouched.
fn repair_utf8(s: &str) -> String {
    if s.chars().any(|c| (c as u32) > 0xFF) {
        return s.to_string();
    }
    let bytes: Vec<u8> = s.chars().map(|c| c as u32 as u8).collect();
    match String::from_utf8(bytes) {
        Ok(x) => x,
        Err(_) => s.to_string(),
    }
}

fn load_profiles_json() -> Json {
    let mut path: Option<String> = None;
    if let Some(p) = util::env_nonempty("BWL_PROFILES") {
        if Path::new(&p).is_file() {
            path = Some(p);
        }
    }
    if path.is_none() {
        let p = format!("{}/state/profiles.json", util::data_dir());
        if Path::new(&p).is_file() {
            path = Some(p);
        }
    }
    if path.is_none() {
        let p = format!("{}/docs/profiles.json", util::module_dir());
        if Path::new(&p).is_file() {
            path = Some(p);
        }
    }
    let path = match path {
        Some(p) => p,
        None => return Json::Arr(Vec::new()),
    };
    let root = match util::read_json(&path) {
        Some(v) => v,
        None => return Json::Arr(Vec::new()),
    };
    let items: &Vec<Json> = match &root {
        Json::Arr(a) => a,
        Json::Obj(_) => match root.get("profiles").and_then(|v| v.as_arr()) {
            Some(a) => a,
            None => return Json::Arr(Vec::new()),
        },
        _ => return Json::Arr(Vec::new()),
    };
    let mut out: Vec<Json> = Vec::new();
    for item in items {
        if item.as_obj().is_none() {
            continue;
        }
        let name = match item.get("name").and_then(|v| v.as_str()) {
            Some(s) if !s.is_empty() => repair_utf8(s),
            _ => continue,
        };
        if item.get("hidden").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        let label = match item.get("label").and_then(|v| v.as_str()) {
            Some(s) if !s.is_empty() => repair_utf8(s),
            _ => name.clone(),
        };
        let mut pkgs: Vec<Json> = Vec::new();
        if let Some(arr) = item.get("packages").and_then(|v| v.as_arr()) {
            for p in arr {
                if let Some(s) = p.as_str() {
                    let clean: String = s
                        .chars()
                        .filter(|c| {
                            c.is_ascii_alphanumeric() || *c == '_' || *c == '.'
                        })
                        .collect();
                    let clean = repair_utf8(&clean);
                    if util::pkg_valid(&clean) {
                        pkgs.push(Json::Str(clean));
                    }
                }
            }
        }
        out.push(Json::Obj(vec![
            ("name".to_string(), Json::Str(name)),
            ("label".to_string(), Json::Str(label)),
            ("packages".to_string(), Json::Arr(pkgs)),
        ]));
    }
    Json::Arr(out)
}

fn ui_document() -> String {
    let now = util::now().unwrap_or(0);
    let channel = {
        let c = util::channel();
        if matches!(c.as_str(), "auto" | "dumpsys" | "file") {
            c
        } else {
            "auto".to_string()
        }
    };
    let data = util::data_dir();
    let module = util::module_dir();
    let mut safe = false;
    let mut sreason = String::new();
    let sf = format!("{}/state/safe-mode", data);
    if Path::new(&sf).is_file() {
        safe = true;
        sreason = fs::read_to_string(&sf)
            .map(|s| s.lines().next().unwrap_or("").to_string())
            .unwrap_or_default();
    } else if Path::new(&format!("{}/safe-mode/ON", module)).exists() {
        safe = true;
        sreason = "module/safe-mode/ON".to_string();
    } else if Path::new(&format!("{}/disable", module)).exists() {
        safe = true;
        sreason = "module disable".to_string();
    }
    let (touched, tnote) = util::touched_state();
    let (wr, wm, wp) = watcher_state();
    let (lts, lfile, lsha) = last_write();
    let bks = backups();
    let desired_pairs = util::desired_pairs();
    let profiles = load_profiles_json();

    let mut desired_json = String::new();
    for (i, (p, v)) in desired_pairs.iter().enumerate() {
        if i > 0 {
            desired_json.push(',');
        }
        desired_json.push_str(&format!(
            "\"{}\":\"{}\"",
            util::json_escape(p),
            util::json_escape(v)
        ));
    }

    let mut layer_desired_json = String::new();
    {
        let mut lmap: BTreeMap<String, Vec<(String, String)>> = BTreeMap::new();
        for (p, l, d) in util::desired_layer_pairs() { lmap.entry(p).or_default().push((l, d)); }
        let mut fi = true;
        for (p, vals) in &lmap {
            if !fi { layer_desired_json.push(','); }
            fi = false;
            layer_desired_json.push_str(&format!("\"{}\":{{", util::json_escape(p)));
            for (j, (l, d)) in vals.iter().enumerate() {
                if j > 0 { layer_desired_json.push(','); }
                layer_desired_json.push_str(&format!("\"{}\":\"{}\"", l, d));
            }
            layer_desired_json.push('}');
        }
    }

    let mut layers_json = String::new();
    for (i, id) in util::LAYER_IDS.iter().enumerate() {
        if i > 0 {
            layers_json.push(',');
        }
        layers_json.push_str(&format!(
            "{{\"id\":\"{}\",\"ok\":{},\"readOnly\":{}}}",
            id,
            util::layer_ok(id),
            util::layer_readonly(id)
        ));
    }

    let mut backups_json = String::new();
    for (i, (id, ts, n)) in bks.iter().enumerate() {
        if i > 0 {
            backups_json.push(',');
        }
        backups_json.push_str(&format!(
            "{{\"id\":\"{}\",\"ts\":{},\"files\":{}}}",
            util::json_escape(id),
            ts,
            n
        ));
    }

    let installed_all = util::installed_packages();
    let mut installed: Vec<(String, u64)> = Vec::new();
    let mut inst_set: HashSet<String> = HashSet::new();
    for (p, u) in installed_all {
        if ui_pkg_valid(&p) {
            if inst_set.insert(p.clone()) {
                installed.push((p, u));
            }
        }
    }
    let mut all: BTreeSet<String> = BTreeSet::new();
    if inst_set.is_empty() {
        for id in util::LAYER_IDS.iter().copied() {
            for p in util::layer_path(id) {
                if let Ok(content) = fs::read_to_string(&p) {
                    for line in content.lines() {
                        scan_xml_line(line, id, &mut all);
                    }
                }
            }
        }
        for (p, _) in &desired_pairs {
            if ui_pkg_valid(p) {
                all.insert(p.clone());
            }
        }
    } else {
        for p in &inst_set {
            all.insert(p.clone());
        }
    }

    let mut packages_json = String::new();
    for (pi, pkg) in all.iter().enumerate() {
        if pi > 0 {
            packages_json.push(',');
        }
        let mut ls = String::new();
        for (li, id) in util::LAYER_IDS.iter().enumerate() {
            if li > 0 {
                ls.push(',');
            }
            ls.push_str(&format!("\"{}\":\"{}\"", id, util::layer_state(id, pkg)));
        }
        packages_json.push_str(&format!(
            "\"{}\":{{{}}}",
            util::json_escape(pkg),
            ls
        ));
    }

    let mut apps_json = String::new();
    for (i, (p, u)) in installed.iter().enumerate() {
        if i > 0 {
            apps_json.push(',');
        }
        apps_json.push_str(&format!(
            "{{\"pkg\":\"{}\",\"uid\":{}}}",
            util::json_escape(p),
            u
        ));
    }

    let mut out = String::new();
    out.push_str("{\n");
    out.push_str("  \"schema\": \"bwl.ui/1\",\n");
    out.push_str(&format!("  \"version\": \"{}\",\n", util::VERSION));
    out.push_str(&format!("  \"generatedAt\": {},\n", now));
    out.push_str(&format!("  \"channel\": \"{}\",\n", channel));
    out.push_str(&format!(
        "  \"safeMode\": {}, \"safeModeReason\": \"{}\",\n",
        safe,
        util::json_escape(&sreason)
    ));
    out.push_str(&format!(
        "  \"touched\": {}, \"touchedNote\": \"{}\",\n",
        touched,
        util::json_escape(&tnote)
    ));
    out.push_str(&format!(
        "  \"watcher\": {{\"running\": {}, \"mode\": \"{}\", \"pid\": {}}},\n",
        wr, wm, wp
    ));
    out.push_str(&format!(
        "  \"lastWrite\": {{\"ts\": {}, \"file\": \"{}\", \"sha256\": \"{}\"}},\n",
        lts,
        util::json_escape(&lfile),
        util::json_escape(&lsha)
    ));
    out.push_str(&format!("  \"backups\": [{}],\n", backups_json));
    out.push_str(&format!("  \"desired\": {{{}}},\n", desired_json));
    out.push_str(&format!("  \"layerDesired\": {{{}}},\n", layer_desired_json));
    out.push_str(&format!("  \"profiles\": {},\n", json_to_string(&profiles)));
    out.push_str(&format!("  \"layers\": [{}],\n", layers_json));
    out.push_str(&format!("  \"packages\": {{{}}},\n", packages_json));
    out.push_str(&format!("  \"apps\": [{}]\n", apps_json));
    out.push_str("}\n");
    out
}

pub fn cmd_ui(args: &[String]) -> i32 {
    let mut skipped = false;
    for a in args {
        if !skipped && a == "ui" {
            skipped = true;
            continue;
        }
        if a == "-h" || a == "--help" {
            println!("usage: bwl ui [--json]");
            return 0;
        }
    }
    emit(&ui_document());
    0
}

pub fn cmd_status(args: &[String]) -> i32 {
    let json = args.iter().any(|a| a == "--json");
    let dry_flag = args.iter().any(|a| a == "--dry-run");
    let pairs = status_pairs(args, "status");
    if json {
        emit(&status_json_string(&pairs, dry_flag));
    } else {
        emit(&status_text(&pairs));
    }
    0
}

pub fn cmd_doctor(args: &[String]) -> i32 {
    let pairs = status_pairs(args, "doctor");
    let (out, rc) = doctor_report(&pairs);
    emit(&out);
    rc
}

pub fn cmd_layers(_args: &[String]) -> i32 {
    emit(&layers_table());
    0
}
