//! NTFS tools reopen devices by name. Accept only an already-open partition
//! on stdin, never a path or command from the desktop.
use std::{
    fs,
    os::unix::fs::{FileTypeExt, MetadataExt},
    process::{Command, ExitCode, Stdio},
};

const DEVICE: &str = "/proc/self/fd/0";

fn run(program: &str, option: &str) -> Option<std::process::Output> {
    Command::new(program)
        .env_clear()
        .env("LC_ALL", "C")
        .args([option, DEVICE])
        .stdin(Stdio::inherit())
        .output()
        .ok()
}

fn main() -> ExitCode {
    let Ok(meta) = fs::metadata(DEVICE) else {
        return ExitCode::FAILURE;
    };
    let dev = meta.rdev();
    if !meta.file_type().is_block_device()
        || !std::path::Path::new(&format!(
            "/sys/dev/block/{}:{}/partition",
            libc::major(dev),
            libc::minor(dev)
        ))
        .is_file()
    {
        return ExitCode::FAILURE;
    }
    // A pending Windows check can pass the mountability probe. Distinguish
    // this specific flag from a failed probe, an I/O error or hibernation.
    match run("/usr/bin/ntfs-3g.probe", "--readwrite").and_then(|o| o.status.code()) {
        Some(0) => (),
        // Preserve hibernation, an unclean unmount and exclusive use.
        // Never pass through probe code 11 (syntax error) as a dirty flag.
        Some(code @ 14..=16) => return ExitCode::from(code as u8),
        Some(_) => return ExitCode::from(10),
        None => return ExitCode::FAILURE,
    }
    let Some(info) = run("/usr/bin/ntfsinfo", "-m") else {
        return ExitCode::FAILURE;
    };
    if info.status.success() {
        ExitCode::SUCCESS
    } else if [&info.stderr, &info.stdout].iter().any(|output| {
        String::from_utf8_lossy(output)
            .lines()
            .any(|line| line.trim() == "Volume is scheduled for check.")
    }) {
        ExitCode::from(11)
    } else {
        ExitCode::from(10)
    }
}
