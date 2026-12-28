//! NTFS tools reopen devices by name. Accept only an already-open partition
//! on stdin, never a path or command from the desktop.
use std::{
    fs,
    os::unix::fs::{FileTypeExt, MetadataExt},
    process::{Command, ExitCode, Stdio},
};

const DEVICE: &str = "/proc/self/fd/0";

fn run(program: &str, option: &str) -> Option<i32> {
    Command::new(program)
        .env_clear()
        .env("LC_ALL", "C")
        .args([option, DEVICE])
        .stdin(Stdio::inherit())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .ok()?
        .code()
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
    // ntfsinfo refuses a pre-existing dirty flag. The mountability probe
    // also identifies hibernation and an unclean Windows journal.
    match run("/usr/bin/ntfsinfo", "-m") {
        Some(0) => (),
        Some(_) => return ExitCode::from(10),
        None => return ExitCode::FAILURE,
    }
    match run("/usr/bin/ntfs-3g.probe", "--readwrite") {
        Some(0) => ExitCode::SUCCESS,
        Some(14) => ExitCode::from(14),
        Some(_) => ExitCode::from(10),
        None => ExitCode::FAILURE,
    }
}
