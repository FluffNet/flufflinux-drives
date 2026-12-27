//! Root-only pkexec helper. No shell, caller-supplied commands or key files.
//! All executable paths, mount points and configuration destinations are fixed here.
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::{
        fs::{DirBuilderExt, FileTypeExt, OpenOptionsExt},
        io::AsRawFd,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
mod boot;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
const MIB: u64 = 1024 * 1024;
const RESERVE: u64 = 32 * MIB;

fn command(tool: &str) -> Command {
    let mut cmd = Command::new(format!("/usr/bin/{tool}"));
    cmd.env_clear()
        .env("PATH", "/usr/bin:/usr/sbin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    cmd
}
fn checked(tool: &str, args: &[&str]) -> Result<String> {
    let out = command(tool)
        .args(args)
        .stdout(Stdio::piped())
        .output()
        .map_err(|_| format!("Cannot run {tool}. Check that it is installed."))?;
    if !out.status.success() {
        return Err(format!("{tool} failed. Check the filesystem and available space.").into());
    }
    Ok(String::from_utf8(out.stdout)?)
}
fn emit(value: Value) {
    // A desktop crash must not interrupt the conversion.
    let _ = writeln!(io::stdout().lock(), "{value}");
}
fn keyed(tool: &str, args: &[&str], key: &[u8]) -> Result<()> {
    let mut child = command(tool)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let written = child.stdin.take().unwrap().write_all(key);
    for line in BufReader::new(child.stdout.take().unwrap())
        .lines()
        .map_while(|l| l.ok())
    {
        if let Ok(v) = serde_json::from_str::<Value>(&line) {
            let count = |k: &str| v[k].as_str().and_then(|s| s.parse::<u64>().ok());
            if let (Some(n), Some(total)) = (count("device_bytes"), count("device_size"))
                && total > 0
            {
                emit(json!({"progress":(n as f64/total as f64).min(1.)}));
            }
        }
    }
    let ok = child.wait()?.success();
    written?;
    if !ok {
        return Err(format!("{tool} failed.").into());
    }
    Ok(())
}
fn uuid() -> Result<String> {
    Ok(fs::read_to_string("/proc/sys/kernel/random/uuid")?
        .trim()
        .into())
}
fn valid_uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}
fn probe(dev: &str, field: &str) -> Result<String> {
    Ok(checked("blkid", &["-p", "-s", field, "-o", "value", dev])?
        .trim()
        .into())
}
struct Device<'a> {
    path: &'a str,
    kind: &'a str,
    id: &'a str,
    bytes: u64,
    seq: &'a str,
    sys: PathBuf,
}
impl<'a> Device<'a> {
    fn new(req: &'a Value) -> Result<Self> {
        let text = |k: &str| req[k].as_str().unwrap_or_default();
        let path = text("dev");
        let name = path.strip_prefix("/dev/").ok_or("Invalid device.")?;
        let kind = text("fs");
        let id = text("uuid");
        let bytes = req["bytes"].as_u64().unwrap_or(0);
        if name.is_empty()
            || !name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            || !matches!(kind, "btrfs" | "ext2" | "ext3" | "ext4")
            || !valid_uuid(id)
            || bytes < 320 * MIB
            || !fs::symlink_metadata(path)?.file_type().is_block_device()
        {
            return Err("Invalid encryption target.".into());
        }
        let sys = fs::canonicalize(Path::new("/sys/class/block").join(name))?;
        let dev = Self {
            path,
            kind,
            id,
            bytes,
            seq: text("sequence"),
            sys,
        };
        dev.validate()?;
        Ok(dev)
    }
    fn parent(&self) -> &Path {
        if self.sys.join("partition").exists() {
            self.sys.parent().unwrap()
        } else {
            &self.sys
        }
    }
    fn validate(&self) -> Result<()> {
        if fs::read_to_string(self.parent().join("diskseq"))?.trim() != self.seq
            || fs::read_to_string(self.sys.join("size"))?
                .trim()
                .parse::<u64>()?
                .checked_mul(512)
                != Some(self.bytes)
            || fs::read_to_string(self.sys.join("ro"))?.trim() != "0"
            || fs::read_dir(self.sys.join("holders"))?.next().is_some()
            || self.sys.join("dm").exists()
            || self.sys.join("md").exists()
            || probe(self.path, "TYPE")? != self.kind
            || probe(self.path, "UUID")? != self.id
        {
            return Err("The partition changed or is in use.".into());
        }
        // Linux refuses an exclusive block open for any mounted filesystem,
        // including root, bind mounts and mounts in other namespaces.
        OpenOptions::new().read(true).write(true).custom_flags(libc::O_EXCL|libc::O_NOFOLLOW).open(self.path)
            .map_err(|_|"The partition is in use. Close applications or start from a Fluff Linux live USB.")?;
        Ok(())
    }
    fn btrfs_size(&self) -> Result<u64> {
        let info = checked("btrfs", &["inspect-internal", "dump-super", self.path])?;
        if number(&info, "num_devices")? != 1
            || number(&info, "dev_item.devid")? != 1
            || info.contains("METADATA_UUID")
        {
            return Err("Only single-device Btrfs filesystems are supported.".into());
        }
        number(&info, "dev_item.total_bytes")
    }
    fn ext_size(&self) -> Result<u64> {
        let info = checked("dumpe2fs", &["-h", self.path])?;
        number(&info, "Block count:")?
            .checked_mul(number(&info, "Block size:")?)
            .ok_or("Invalid filesystem size.".into())
    }
    fn check(&self) -> Result<()> {
        if self.kind == "btrfs" {
            self.btrfs_size()?;
            checked("btrfs", &["check", "--readonly", self.path])?;
        } else {
            checked("e2fsck", &["-fn", self.path])
                .map_err(|_| "Check and repair the filesystem before encrypting it.")?;
        }
        Ok(())
    }
    fn shrink(&self, dir: &str) -> Result<()> {
        let limit = (self.bytes - RESERVE) / MIB * MIB;
        if self.kind == "btrfs" {
            if self.btrfs_size()? > limit {
                with_mount(self.path, self.kind, dir, false, || {
                    checked("btrfs", &["filesystem", "resize", &limit.to_string(), dir])?;
                    Ok(())
                })?;
            }
        } else if self.ext_size()? > limit {
            checked("e2fsck", &["-fp", self.path])?;
            checked("resize2fs", &[self.path, &format!("{}M", limit / MIB)])?;
        }
        self.check()?;
        let used = if self.kind == "btrfs" {
            self.btrfs_size()?
        } else {
            self.ext_size()?
        };
        if used == 0 || used > limit {
            return Err("Could not reserve 32 MiB for the LUKS2 header.".into());
        }
        Ok(())
    }
}
fn number(text: &str, label: &str) -> Result<u64> {
    text.lines()
        .find_map(|l| {
            l.trim_start()
                .strip_prefix(label)?
                .strip_prefix(char::is_whitespace)?
                .split_whitespace()
                .next()?
                .parse()
                .ok()
        })
        .ok_or("Cannot verify the size of this filesystem.".into())
}
fn with_mount<T>(
    dev: &str,
    kind: &str,
    dir: &str,
    ro: bool,
    f: impl FnOnce() -> Result<T>,
) -> Result<T> {
    let opts = if ro {
        "ro,nodev,nosuid,noexec"
    } else {
        "rw,nodev,nosuid,noexec"
    };
    checked("mount", &["-i", "-t", kind, "-o", opts, dev, dir])?;
    let result = f();
    checked("umount", &["-i", dir])?;
    result
}
fn convert(req: &Value, work: &str) -> Result<String> {
    let key = req["key"].as_str().ok_or("Missing key.")?.as_bytes();
    let tpm = req["tpm"].as_bool().ok_or("Missing unlock method.")?;
    if key.is_empty()
        || key.len() > 512
        || !key.iter().all(|c| matches!(c, b' '..=b'~'))
        || (tpm
            && (key.len() != 39
                || !key
                    .split(|&c| c == b'-')
                    .all(|part| part.len() == 4 && part.iter().all(u8::is_ascii_hexdigit))
                || !Path::new("/dev/tpmrm0").exists()
                || !Path::new("/usr/bin/systemd-cryptenroll").is_file()))
    {
        return Err("Invalid key or unavailable TPM.".into());
    }
    let d = Device::new(req)?;
    let _guard = File::open(d.path)?;
    if unsafe { libc::flock(_guard.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err("Device is busy.".into());
    }
    let id = uuid()?;
    let dir = format!("{work}/filesystem");
    fs::create_dir(&dir)?;
    checked("cryptsetup", &["--version"])?;
    d.check()?;
    let setup = boot::Plan::inspect(&d, &dir, &id, tpm, req["automount"] == true, work)?;
    d.validate()?;
    d.shrink(&dir)?;
    let system = setup.is_system();
    setup.prepare(&d, &dir, work)?;
    d.validate()?;
    // No mkfs, no signature wiping and no --force-offline-reencrypt.
    // cryptsetup takes its own exclusive lock and retains recovery metadata.
    let result = keyed(
        "cryptsetup",
        &[
            "reencrypt",
            "--encrypt",
            "--type",
            "luks2",
            "--batch-mode",
            "--reduce-device-size",
            "32M",
            "--uuid",
            &id,
            "--key-file=-",
            "--progress-json",
            "--progress-frequency",
            "1",
            d.path,
        ],
        key,
    );
    if result.is_err() || probe(d.path, "UUID").ok().as_ref() != Some(&id) {
        if probe(d.path, "UUID").ok().as_deref() == Some(d.id) {
            setup.rollback(&d, &dir, work)?;
            return Err(
                "Encryption could not start. The filesystem may be slightly smaller.".into(),
            );
        }
        return Err("Encryption was interrupted. Keep your key and use cryptsetup reencrypt --resume-only from a live USB before mounting. Do not format the partition.".into());
    }
    keyed("cryptsetup",&["open","--test-passphrase","--key-file=-",d.path],key)
        .map_err(|_|"The partition is encrypted but key verification failed. Keep your key and do not format it.")?;
    if tpm
        && keyed(
            "systemd-cryptenroll",
            &[
                "--unlock-key-file=/dev/stdin",
                "--tpm2-device=auto",
                "--tpm2-pcrs=7",
                d.path,
            ],
            key,
        )
        .is_err()
    {
        return Err(
            "Encryption completed but TPM enrollment failed. Unlock with your saved recovery key."
                .into(),
        );
    }
    drop(_guard);
    let _ = checked("udevadm", &["trigger", "--action=change", d.path]);
    if !system {
        let _ = checked("systemctl", &["daemon-reload"]);
    }
    Ok(if setup.manual {
        "Partition encrypted. Startup settings were left unchanged. Configure LUKS unlocking before booting this system."
    } else if system {
        "System partition encrypted. Remove the live USB before starting the installed system."
    } else {
        "Partition encrypted. Mount it to access your files."
    }
    .into())
}
// No general pkexec permission for cryptsetup or systemd-cryptenroll.
// Accept only a LUKS UUID and one of the three fixed operations.
fn tpm(mode: &str, id: &str) -> Result<String> {
    if !valid_uuid(id) || !matches!(mode, "open" | "open-ro" | "enroll") {
        return Err("Invalid TPM request.".into());
    }
    let dev = format!("/dev/disk/by-uuid/{id}");
    if !fs::metadata(&dev)?.file_type().is_block_device()
        || probe(&dev, "TYPE")? != "crypto_LUKS"
        || probe(&dev, "UUID")? != id
    {
        return Err("The encrypted partition changed.".into());
    }
    if mode == "enroll" {
        let mut key = Vec::new();
        io::stdin().take(513).read_to_end(&mut key)?;
        if key.is_empty() || key.len() > 512 {
            return Err("Invalid key.".into());
        }
        keyed(
            "systemd-cryptenroll",
            &[
                "--unlock-key-file=/dev/stdin",
                "--tpm2-device=auto",
                "--tpm2-pcrs=7",
                &dev,
            ],
            &key,
        )?;
    } else {
        let mut args = vec![
            "open",
            "--type",
            "luks2",
            "--batch-mode",
            "--token-only",
            "--token-type",
            "systemd-tpm2",
        ];
        if mode == "open-ro" {
            args.push("--readonly")
        }
        let name = format!("luks-{id}");
        args.extend([dev.as_str(), name.as_str()]);
        checked("cryptsetup", &args)?;
    }
    Ok(String::new())
}

fn run() -> Result<String> {
    if unsafe { libc::geteuid() } != 0 {
        return Err("Administrator authorization is required.".into());
    }
    match std::env::args().skip(1).collect::<Vec<_>>().as_slice() {
        [] => {}
        [mode, id] => return tpm(mode, id),
        _ => return Err("Invalid encryption request.".into()),
    }
    let req: Value = serde_json::from_reader(io::stdin().take(8192))?;
    // Private, non-propagating scratch mounts never appear on the desktop.
    if unsafe { libc::unshare(libc::CLONE_NEWNS) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    checked("mount", &["--make-rprivate", "/"])?;
    let work = format!("/run/drives-{}", uuid()?);
    fs::DirBuilder::new().mode(0o700).create(&work)?;
    let result = convert(&req, &work);
    // Never recursively remove a possibly mounted filesystem.
    for f in ["crypttab", "mkinitcpio.conf", "image"] {
        let _ = fs::remove_file(format!("{work}/{f}"));
    }
    for sub in ["/filesystem", "/esp", ""] {
        let _ = fs::remove_dir(format!("{work}{sub}"));
    }
    result
}
fn main() {
    match run() {
        Ok(message) => emit(json!({"message":message})),
        Err(e) => {
            emit(json!({"error":e.to_string()}));
            std::process::exit(1);
        }
    }
}
