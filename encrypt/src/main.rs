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
mod decrypt;
mod portable;
mod xfs;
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
// cryptsetup --progress-json reports byte counts and milliseconds as
// decimal strings. Forward only the measured values required by the UI.
fn encryption_progress(v: &Value) -> Option<Value> {
    let count = |k: &str| v[k].as_u64().or_else(|| v[k].as_str()?.parse::<u64>().ok());
    let bytes = count("device_bytes")?;
    let size = count("device_size")?;
    if size == 0 || bytes > size {
        return None;
    }
    let mut update = json!({"progress":bytes as f64 / size as f64});
    if bytes > 0
        && bytes < size
        && let Some(rate) = count("speed").filter(|n| *n > 0)
    {
        update["bytesPerSecond"] = json!(rate);
        let seconds = count("eta_ms")
            .filter(|n| *n > 0)
            .map(|ms| ms.div_ceil(1000))
            .unwrap_or_else(|| (size - bytes).div_ceil(rate));
        update["secondsLeft"] = json!(seconds);
    }
    Some(update)
}

#[test]
fn encryption_progress_uses_cryptsetup_units() {
    let update = |p: Value| encryption_progress(&p).unwrap();
    assert_eq!(
        update(json!({"device_bytes":"250","device_size":"1000","speed":"12","eta_ms":"62041"})),
        json!({"progress":0.25,"bytesPerSecond":12,"secondsLeft":63})
    );
    assert_eq!(
        update(json!({"device_bytes":50,"device_size":100,"speed":3}))["secondsLeft"],
        17
    );
    for n in [0, 100] {
        assert!(
            update(json!({"device_bytes":n,"device_size":100,"speed":20,"eta_ms":300}))
                .get("secondsLeft")
                .is_none()
        );
    }
    assert_eq!(
        update(json!({"device_bytes":"1","device_size":"2","speed":"0"})),
        json!({"progress":0.5})
    );
    assert!(encryption_progress(&json!({"device_bytes":"1","device_size":"0"})).is_none());
    assert!(encryption_progress(&json!({"device_bytes":"8","device_size":"5"})).is_none());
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
        if let Ok(v) = serde_json::from_str::<Value>(&line)
            && let Some(update) = encryption_progress(&v)
        {
            emit(update);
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
        let d = Self::parse(req, false)?;
        d.validate()?;
        Ok(d)
    }
    fn parse(req: &'a Value, luks: bool) -> Result<Self> {
        let text = |k: &str| req[k].as_str().unwrap_or_default();
        let path = text("dev");
        let name = path.strip_prefix("/dev/").ok_or("Invalid device.")?;
        let kind = text("fs");
        let id = text("uuid");
        let bytes = req["bytes"].as_u64().unwrap_or(0);
        if name.is_empty()
            || !name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            || !(if luks {
                kind == "crypto_LUKS" && valid_uuid(id)
            } else {
                portable::valid_id(kind, id)
            })
            || bytes
                < if luks {
                    16 * MIB
                } else if kind == "exfat" {
                    32 * MIB
                } else {
                    encryption_min(kind)
                }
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
        Ok(dev)
    }
    fn parent(&self) -> &Path {
        if self.sys.join("partition").exists() {
            self.sys.parent().unwrap()
        } else {
            &self.sys
        }
    }
    fn identity(&self) -> Result<()> {
        if fs::read_to_string(self.parent().join("diskseq"))?.trim() != self.seq
            || fs::read_to_string(self.sys.join("size"))?
                .trim()
                .parse::<u64>()?
                .checked_mul(512)
                != Some(self.bytes)
            || fs::read_to_string(self.sys.join("ro"))?.trim() != "0"
            || self.sys.join("dm").exists()
            || self.sys.join("md").exists()
            || probe(self.path, "TYPE")? != self.kind
            || probe(self.path, "UUID")? != self.id
        {
            return Err("The partition changed or is in use.".into());
        }
        Ok(())
    }
    fn validate(&self) -> Result<()> {
        self.identity()?;
        if fs::read_dir(self.sys.join("holders"))?.next().is_some() {
            return Err("The partition is in use.".into());
        }
        // Linux refuses an exclusive block open for any mounted filesystem,
        // including root, bind mounts and mounts in other namespaces.
        OpenOptions::new().read(true).write(true).custom_flags(libc::O_EXCL|libc::O_NOFOLLOW).open(self.path)
            .map_err(|_|"This partition is in use. Close apps using it or restart in a recovery environment or a Fluff Linux Live session.")?;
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
        if self.kind == "xfs" {
            self.check_xfs()?;
        } else if self.portable() {
            self.check_portable()?;
        } else if self.kind == "btrfs" {
            self.btrfs_size()?;
            checked("btrfs", &["check", "--readonly", self.path])?;
        } else {
            checked("e2fsck", &["-fn", self.path])
                .map_err(|_| "Check and repair the filesystem before encrypting it.")?;
        }
        Ok(())
    }
    fn shrink(&self, dir: &str) -> Result<()> {
        if self.portable() {
            return self.shrink_portable(self.bytes - RESERVE);
        }
        let limit = (self.bytes - RESERVE) / MIB * MIB;
        if self.kind == "xfs" {
            return self.resize_xfs(dir, limit, true);
        }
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
fn encryption_min(kind: &str) -> u64 {
    match kind {
        "ext2" | "ext3" | "ext4" | "exfat" => 128 * MIB,
        _ => 320 * MIB,
    }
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
    if d.bytes < encryption_min(d.kind) {
        return Err("Partition too small for conversion.".into());
    }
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
        return Err("Encryption was interrupted. Keep your key and do not format the partition. In a recovery environment or a Fluff Linux Live session, run cryptsetup reencrypt --resume-only on this partition before mounting it.".into());
    }
    keyed("cryptsetup",&["open","--test-passphrase","--key-file=-",d.path],key)
        .map_err(|_|"The partition is encrypted but key verification failed. Keep your key and do not format it.")?;
    if d.kind == "ntfs" {
        d.finish_ntfs(&id,key).map_err(|err|format!("Encryption completed but NTFS verification failed. Keep your key and check the filesystem before use. {err}"))?;
    }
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
        "System partition encrypted. Restart your computer and choose your installed system."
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
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let mode = match args.as_slice() {
        [] => "encrypt",
        [mode]
            if matches!(
                mode.as_str(),
                "resize-exfat"
                    | "check-exfat"
                    | "repair-exfat"
                    | "resize-xfs"
                    | "verify-decrypt"
                    | "decrypt"
            ) =>
        {
            mode.as_str()
        }
        [mode, id] => return tpm(mode, id),
        _ => return Err("Invalid encryption request.".into()),
    };
    let req: Value = serde_json::from_reader(io::stdin().take(8192))?;
    if matches!(mode, "verify-decrypt" | "decrypt") {
        return decrypt::run(&req, mode == "verify-decrypt");
    }
    if mode.ends_with("-exfat") {
        let d = Device::new(&req)?;
        if d.kind != "exfat" || !d.sys.join("partition").exists() {
            return Err("Invalid exFAT partition.".into());
        }
        let guard = File::open(d.path)?;
        if unsafe { libc::flock(guard.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err("Partition is busy.".into());
        }
        if mode != "resize-exfat" {
            portable::exfat::check_metadata(&d, mode == "repair-exfat")?;
            return Ok("exFAT checked.".into());
        }
        let target = req["targetBytes"].as_u64().ok_or("Missing size.")?;
        let trial = req["trial"].as_bool().ok_or("Missing resize mode.")?;
        if !target.is_multiple_of(MIB)
            || !d.bytes.is_multiple_of(MIB)
            || (trial && target <= d.bytes)
            || (!trial && target > d.bytes)
        {
            return Err("Invalid exFAT resize request.".into());
        }
        d.check_portable()?;
        d.validate()?;
        portable::exfat::resize(&d, target, trial)?;
        return Ok("exFAT verified.".into());
    }
    // Private, non-propagating scratch mounts never appear on the desktop.
    if unsafe { libc::unshare(libc::CLONE_NEWNS) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    checked("mount", &["--make-rprivate", "/"])?;
    let work = format!("/run/drives-{}", uuid()?);
    fs::DirBuilder::new().mode(0o700).create(&work)?;
    let result = if mode == "resize-xfs" {
        (|| -> Result<String> {
            let d = Device::new(&req)?;
            let target = req["targetBytes"].as_u64().ok_or("Missing size.")?;
            if d.kind != "xfs"
                || !d.sys.join("partition").exists()
                || !target.is_multiple_of(MIB)
                || target > d.bytes
            {
                return Err("Invalid XFS resize request.".into());
            }
            let guard = File::open(d.path)?;
            if unsafe { libc::flock(guard.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
                return Err("Partition is busy.".into());
            }
            let dir = format!("{work}/filesystem");
            fs::create_dir(&dir)?;
            d.check_xfs()?;
            d.resize_xfs(&dir, target, false)?;
            Ok("XFS verified.".into())
        })()
    } else {
        convert(&req, &work)
    };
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
