mod sha256;
mod util;
mod read;
mod write;

use std::env;
use std::process::{Command, exit};

fn usage() {
    println!("usage: bwl [--dry-run] <subcommand> [args...]");
    println!("read-only (rust):  status [--json] [pkg...] | ui [--json] | doctor | layers");
    println!("write (rust):      on | off | layer | apply | freeze | unfreeze");
    println!("fallback (shell):  backup | list | restore | revert-all | watch | profile");
    println!("  --dry-run   compute only, write nothing");
}

fn fallback(args: &[String]) -> ! {
    let sh = format!("{}/bin/bwl-sh", util::module_dir());
    let status = Command::new("/system/bin/sh").arg(&sh).args(args).status();
    match status {
        Ok(s) => exit(s.code().unwrap_or(1)),
        Err(e) => { eprintln!("bwl: cannot run shell fallback {}: {}", sh, e); exit(2); }
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() { usage(); exit(2); }
    if args[0] == "--dry-run" { env::set_var("BWL_DRY_RUN", "1"); }
    for a in &args { if a == "-h" || a == "--help" || a == "help" { usage(); exit(0); } }
    if args[0] == "-V" || args[0] == "--version" || args[0] == "version" { println!("bwl {}", util::VERSION); exit(0); }
    let cmd = args.iter().find(|a| !a.starts_with('-')).cloned().unwrap_or_default();
    let rc = match cmd.as_str() {
        "ui" => read::cmd_ui(&args),
        "status" => read::cmd_status(&args),
        "doctor" => read::cmd_doctor(&args),
        "layers" => read::cmd_layers(&args),
        "on" => write::cmd_on(&args),
        "off" => write::cmd_off(&args),
        "layer" => write::cmd_layer(&args),
        "apply" => write::cmd_apply(&args),
        "freeze" => write::cmd_freeze(&args),
        "unfreeze" => write::cmd_unfreeze(&args),
        "backup" | "list" | "restore" | "revert-all" | "watch" | "profile" => fallback(&args),
        "" => { usage(); 2 }
        _ => { eprintln!("bwl: unknown subcommand: {}", cmd); usage(); 2 }
    };
    exit(rc);
}
