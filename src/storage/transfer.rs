pub(super) mod attachment;
pub(super) mod live;
use super::*;
use std::{
    io::{self, Read, Seek, Write},
    os::fd::AsRawFd,
    os::unix::fs::{FileExt, FileTypeExt, MetadataExt},
    process::{Command, Stdio},
    sync::atomic::Ordering,
    time::{Instant, SystemTime},
};

const CHUNK: usize = 4 * MIB as usize;
const XZ_MAGIC: &[u8] = b"\xfd7zXZ\0";

#[derive(Debug)]
pub(super) struct ImageCancelled;

impl std::fmt::Display for ImageCancelled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Image transfer was cancelled")
    }
}

impl std::error::Error for ImageCancelled {}

// Each phase has its own byte counter. Smooth recent throughput over a few
// seconds so one unusually fast block doesn't dominate the time estimate.
struct Meter {
    last: Instant,
    bytes: u64,
    rate: f64,
}

impl Meter {
    fn new() -> Self {
        Self {
            last: Instant::now(),
            bytes: 0,
            rate: 0.0,
        }
    }

    fn sample(&mut self, bytes: u64, size: u64, now: Instant) -> Option<Json> {
        let elapsed = now.duration_since(self.last).as_secs_f64();
        if bytes <= self.bytes || bytes >= size || elapsed < 0.2 {
            return None;
        }
        let delta = bytes - self.bytes;
        self.last = now;
        self.bytes = bytes;
        let fraction = bytes as f64 / size as f64;
        // A short first burst can be serviced from the drive's cache. Start
        // the estimate on the next sample and react quickly to major stalls.
        if delta == bytes && elapsed < 1.0 {
            return Some(json!({"progress":fraction}));
        }
        let rate = delta as f64 / elapsed;
        let weight = if self.rate == 0.0 || rate < self.rate / 2.0 {
            1.0
        } else {
            1.0 - (-elapsed / 3.0).exp()
        };
        self.rate += weight * (rate - self.rate);
        Some(json!({
            "progress":fraction,
            "bytesPerSecond": self.rate.round() as u64,
            "secondsLeft": ((size - bytes) as f64 / self.rate).ceil() as u64
        }))
    }
}

pub(super) struct Image {
    file: File,
    modified: SystemTime,
    size: u64,
    compressed: bool,
}

fn open_source(path: &str) -> Result<(File, fs::Metadata, bool)> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() < XZ_MAGIC.len() as u64 {
        return Err("Choose a non-empty raw or XZ-compressed image file.".into());
    }
    let mut header = [0; 6];
    file.read_exact_at(&mut header, 0)?;
    let compressed = header == XZ_MAGIC;
    if !compressed && path.to_ascii_lowercase().ends_with(".xz") {
        return Err("The selected file is not a valid XZ image.".into());
    }
    Ok((file, meta, compressed))
}

pub(super) fn xz() -> Command {
    let mut cmd = Command::new("/usr/bin/xz");
    cmd.env_remove("XZ_DEFAULTS")
        .env_remove("XZ_OPT")
        .env("LC_ALL", "C");
    cmd
}

fn identity(meta: &fs::Metadata) -> String {
    format!(
        "{}:{}:{}:{}:{}",
        meta.dev(),
        meta.ino(),
        meta.len(),
        meta.ctime(),
        meta.ctime_nsec()
    )
}

// Never create a file just to inspect a candidate save path.
fn blank_image_destination(path: &str) -> Result<(live::Destination, u64)> {
    if !path.starts_with('/') || path.ends_with('/') {
        return Err("Choose an image filename.".into());
    }
    let dest = live::Destination::open(path)?;
    match dest.path.symlink_metadata() {
        Ok(_) => return Err(io::Error::from(io::ErrorKind::AlreadyExists).into()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let available = dest.available()? / MIB;
    Ok((dest, available))
}

pub(crate) fn blank_image_space(path: &str) -> Result<u64> {
    let working = attachment::working_path(path);
    if working != path {
        blank_image_destination(working)?;
    }
    Ok(blank_image_destination(path)?.1)
}

pub(super) fn create_blank_image(path: &str, size: u64) -> Result<File> {
    // Recheck at submission, then create through that same directory descriptor.
    let (dir, available) = blank_image_destination(path)?;
    if size > available * MIB {
        return Err(io::Error::from_raw_os_error(libc::ENOSPC).into());
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&dir.path)?;
    file.set_len(size)?;
    Ok(file)
}

// Read the XZ index for the dialog. The actual operation also verifies the data.
pub(crate) fn inspect(path: &str) -> Result<Json> {
    let (file, meta, compressed) = open_source(path)?;
    let size = image_size(file, &meta, compressed)?;
    Ok(json!({"bytes":size,"compressed":compressed,"identity":identity(&meta)}))
}

fn image_size(file: File, meta: &fs::Metadata, compressed: bool) -> Result<u64> {
    let size = if compressed {
        let output = xz()
            .args(["--robot", "--list", "--", "/proc/self/fd/0"])
            .stdin(file)
            .output()?;
        let report = std::str::from_utf8(&output.stdout)?;
        report
            .lines()
            .find(|line| line.starts_with("file\t"))
            .filter(|_| output.status.success())
            .and_then(|line| line.split('\t').nth(4)?.parse::<u64>().ok())
            .ok_or("Could not read the XZ image index.")?
    } else {
        meta.len()
    };
    Ok(size)
}

pub(super) fn preview(path: &str, expected: &str, capacity: u64, sector: u64) -> Option<Vec<Json>> {
    let (file, meta, compressed) = open_source(path).ok()?;
    if identity(&meta) != expected || !matches!(sector, 512 | 4096) {
        return None;
    }
    let size = image_size(file.try_clone().ok()?, &meta, compressed).ok()?;
    if size == 0 || size > capacity || !size.is_multiple_of(sector) {
        return None;
    }
    let parts = image_preview::inspect(&file, compressed, size, capacity, sector)?;
    (identity(&file.metadata().ok()?) == expected).then_some(parts)
}

impl Image {
    // Verify the entire stream before requesting write access to the target.
    // Keep the same open file for both passes, even if the path is replaced.
    pub(super) fn open(
        path: &str,
        expected: &str,
        capacity: u64,
        sector: u64,
        cancel: &AtomicBool,
        progress: &impl Fn(Json),
    ) -> Result<Self> {
        let (mut file, meta, compressed) = open_source(path)?;
        if !expected.is_empty() && expected != identity(&meta) {
            return Err("The selected image changed. Select it again.".into());
        }
        let modified = meta.modified()?;
        let size = if compressed {
            verify_xz(&mut file, capacity, cancel, progress)?
        } else {
            meta.len()
        };
        if size == 0 || size > capacity || !size.is_multiple_of(sector) {
            return Err(
                "Choose an image that fits the target and contains a whole number of sectors."
                    .into(),
            );
        }
        if cancel.load(Ordering::Acquire) {
            return Err(ImageCancelled.into());
        }
        Ok(Self {
            file,
            modified,
            size,
            compressed,
        })
    }

    pub(super) fn apply(
        mut self,
        mut target: File,
        cancel: &AtomicBool,
        progress: &impl Fn(Json),
    ) -> Result<()> {
        if self.file.metadata()?.modified()? != self.modified {
            return Err("The image changed. Select it again.".into());
        }
        progress(json!({"progress":0.0}));
        let mut meter = Meter::new();
        let report = |bytes| {
            if let Some(event) = meter.sample(bytes, self.size, Instant::now()) {
                progress(event);
            }
        };
        let written = if self.compressed {
            decode(&self.file, |input| {
                stream(input, Some(&mut target), self.size, cancel, report)
            })?
        } else {
            stream(&mut self.file, Some(&mut target), self.size, cancel, report)?
        };
        if written != self.size || self.file.metadata()?.modified()? != self.modified {
            return Err("The image changed while copying. The destination is incomplete.".into());
        }
        progress(json!({"progress":1.0,"finishingImage":true}));
        target.sync_all()?;
        Ok(())
    }
}

fn verify_xz(
    file: &mut File,
    capacity: u64,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<u64> {
    file.rewind()?;
    let len = file.metadata()?.len();
    progress(json!({"progress":0.0,"checkingImage":true}));
    let mut position = file.try_clone()?;
    let mut meter = Meter::new();
    let size = decode(file, |input| {
        stream(input, None, capacity, cancel, |_| {
            if let Ok(bytes) = position.stream_position()
                && let Some(mut event) = meter.sample(bytes, len, Instant::now())
            {
                event["checkingImage"] = json!(true);
                progress(event);
            }
        })
    })?;
    file.rewind()?;
    Ok(size)
}

fn decode(file: &File, consume: impl FnOnce(&mut dyn Read) -> Result<u64>) -> Result<u64> {
    let mut child = xz()
        .args([
            "--decompress",
            "--stdout",
            "--format=xz",
            "--threads=1",
            "--memlimit-decompress=512MiB",
        ])
        .stdin(file.try_clone()?)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("Could not start the XZ decoder. {e}"))?;
    let result = consume(&mut child.stdout.take().unwrap());
    if result.is_err() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    let len = result?;
    if !status.success() {
        return Err("Could not decode the XZ image. It may be damaged or require more than 512 MiB of decoder memory.".into());
    }
    Ok(len)
}

// Buffer pipe reads into aligned writes. Enforce the bound on both passes.
fn stream(
    input: &mut dyn Read,
    mut target: Option<&mut File>,
    limit: u64,
    cancel: &AtomicBool,
    mut report: impl FnMut(u64),
) -> Result<u64> {
    let mut buf = vec![0; CHUNK];
    let mut total = 0;
    loop {
        let mut used = 0;
        while used < buf.len() {
            if cancel.load(Ordering::Acquire) && (target.is_none() || total < limit) {
                return Err(ImageCancelled.into());
            }
            match input.read(&mut buf[used..]) {
                Ok(0) => break,
                Ok(count) => used += count,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e.into()),
            }
            if used as u64 > limit - total {
                return Err("The image is larger than the destination.".into());
            }
        }
        if used == 0 {
            return Ok(total);
        }
        if let Some(device) = target.as_deref_mut() {
            if cancel.load(Ordering::Acquire) {
                return Err(ImageCancelled.into());
            }
            device.write_all(&buf[..used])?;
            // Buffered writes can queue gigabytes in RAM on slow USB media.
            // Only count a batch after Linux has flushed it to this device.
            device.sync_data()?;
        }
        total += used as u64;
        report(total);
        if used < buf.len() {
            return Ok(total);
        }
    }
}

// A large read can fail because of a single sector. Split only failed
// ranges, keeping every readable sector at its original byte offset.
fn recover(
    read: &mut impl FnMut(&mut [u8], u64) -> io::Result<()>,
    offset: u64,
    buf: &mut [u8],
    sector: usize,
    cancel: &AtomicBool,
) -> Result<u64> {
    if cancel.load(Ordering::Acquire) {
        return Err("Copy canceled. The destination is incomplete.".into());
    }
    match read(buf, offset) {
        Ok(()) => return Ok(0),
        Err(e) if e.raw_os_error() == Some(libc::EIO) => (),
        Err(e) => return Err(e.into()),
    }
    if buf.len() == sector {
        buf.fill(0);
        return Ok(1);
    }
    let middle = (buf.len() / sector / 2) * sector;
    let (left, right) = buf.split_at_mut(middle);
    Ok(recover(read, offset, left, sector, cancel)?
        + recover(read, offset + middle as u64, right, sector, cancel)?)
}

pub(crate) fn discard(path: &str, tag: &str) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_file() || tag != identity(&meta) {
        return Err("The image file changed and was not deleted.".into());
    }
    fs::remove_file(path)?;
    Ok(())
}

pub(super) fn create(
    source: File,
    path: &str,
    size: u64,
    sector: u64,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<Json> {
    create_checked(source, path, size, sector, cancel, progress).map(|(report, _)| report)
}

// Keep the verified descriptor for callers that publish the archive atomically.
fn create_checked(
    source: File,
    path: &str,
    size: u64,
    sector: u64,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<(Json, File)> {
    if !path.to_ascii_lowercase().ends_with(".xz") {
        return Err("Save the compressed image with an .xz extension.".into());
    }
    let destination = live::Destination::prepare(&source, path)?;
    let mut output = OpenOptions::new()
        .create_new(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(&destination.path)?;
    progress(json!({"progress":0.0}));
    let result = encode(&output, cancel, |writer| {
        capture(source, writer, size, sector, cancel, progress)
    })
    .and_then(|mut report| {
        report["sourceChanged"] = json!(destination.changed());
        output.sync_all()?;
        if verify_xz(&mut output, size, cancel, progress)? != size {
            return Err("The saved image is incomplete.".into());
        }
        Ok(report)
    });
    let tag = identity(&output.metadata()?);
    match result {
        Ok(mut report) => {
            if n(&report, "unreadableSectors") > 0 {
                report["incompleteImage"] = json!({"path":path,"tag":tag});
            }
            Ok((report, output))
        }
        Err(e) => {
            if let Err(cleanup) = discard(
                destination.path.to_str().ok_or("Invalid output path.")?,
                &tag,
            ) {
                return Err(format!("{e} Could not remove the incomplete image. {cleanup}").into());
            }
            Err(e)
        }
    }
}

// The encoder writes directly into the private file we created. Never create
// a second, uncompressed copy or reopen a user-supplied path in the child.
fn encode(
    output: &File,
    cancel: &AtomicBool,
    copy: impl FnOnce(&mut dyn Write) -> Result<Json>,
) -> Result<Json> {
    let mut child = xz()
        .args([
            "--compress",
            "--stdout",
            "-3",
            "--threads=2",
            "--memlimit-compress=256MiB",
            "--check=crc64",
        ])
        .stdin(Stdio::piped())
        .stdout(output.try_clone()?)
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Could not start XZ compression. {e}"))?;
    // Dropping the pipe signals EOF so XZ can finish the index and checksums.
    let result = copy(&mut child.stdin.take().unwrap());
    if result.is_err() {
        let _ = child.kill();
    }
    while child.try_wait()?.is_none() {
        if cancel.load(Ordering::Acquire) {
            let _ = child.kill();
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(40));
    }
    let status = child.wait_with_output()?;
    if cancel.load(Ordering::Acquire) {
        return Err(ImageCancelled.into());
    }
    if !status.status.success() && !status.stderr.is_empty() {
        return Err(format!(
            "Could not save the compressed image. {}",
            String::from_utf8_lossy(&status.stderr).trim()
        )
        .into());
    }
    let report = result?;
    if !status.status.success() {
        return Err("Could not finish compressing the image.".into());
    }
    Ok(report)
}

fn capture(
    source: File,
    output: &mut dyn Write,
    size: u64,
    sector: u64,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<Json> {
    if !sector.is_power_of_two()
        || !(512..=CHUNK as u64).contains(&sector)
        || !size.is_multiple_of(sector)
    {
        return Err("Invalid device sector size.".into());
    }
    let meta = source.metadata()?;
    let block = meta.file_type().is_block_device();
    let dev = meta.rdev();
    let sys_size = format!(
        "/sys/dev/block/{}:{}/size",
        libc::major(dev),
        libc::minor(dev)
    );
    // Buffered I/O can report a whole page as unreadable for one failed
    // sector. On block devices, retry individual failures outside the cache.
    let alignment = (sector as usize).max(4096);
    let mut storage = vec![0u8; CHUNK + alignment];
    let start = storage.as_ptr().align_offset(alignment);
    let buf = &mut storage[start..start + CHUNK];
    let fd = source.as_raw_fd();
    let mut total = 0;
    let mut bad = 0;
    let mut meter = Meter::new();
    while total < size {
        let len = (size - total).min(buf.len() as u64) as usize;
        let mut checked = false;
        let mut read = |bytes: &mut [u8], at| {
            let result = source.read_exact_at(bytes, at);
            // Unplugging a disk can also produce EIO. Never synthesize a
            // successful zero-filled image after the source disappears.
            if !block || !matches!(&result, Err(e) if e.raw_os_error() == Some(libc::EIO)) {
                return result;
            }
            if !checked {
                checked = true;
                if fs::read_to_string(&sys_size)
                    .ok()
                    .and_then(|s| s.trim().parse::<u64>().ok())
                    != Some(size / 512)
                {
                    return Err(io::Error::new(
                        io::ErrorKind::NotConnected,
                        "The source device is no longer available.",
                    ));
                }
            }
            if bytes.len() == sector as usize {
                // This is the private source descriptor for this copy. Keep
                // buffered reads if the device does not support direct I/O.
                let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
                if flags >= 0
                    && unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_DIRECT) } == 0
                {
                    let retry = source.read_exact_at(bytes, at);
                    if unsafe { libc::fcntl(fd, libc::F_SETFL, flags) } < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    if !matches!(&retry, Err(e) if matches!(e.raw_os_error(), Some(libc::EINVAL | libc::EOPNOTSUPP)))
                    {
                        return retry;
                    }
                }
            }
            result
        };
        bad += recover(&mut read, total, &mut buf[..len], sector as usize, cancel)?;
        output.write_all(&buf[..len])?;
        total += len as u64;
        if let Some(mut event) = meter.sample(total, size, Instant::now()) {
            event["unreadableSectors"] = json!(bad);
            progress(event);
        }
    }
    progress(json!({"progress":1.0,"finishingImage":true,"unreadableSectors":bad}));
    Ok(json!({"ok":true,"unreadableSectors":bad,"unreadableBytes":bad*sector,"imageBytes":size}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    struct Scratch(std::path::PathBuf);
    impl Scratch {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!("drives-{}-{name}", std::process::id()));
            use std::os::unix::fs::DirBuilderExt;
            fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
            Self(path)
        }
    }
    impl Drop for Scratch {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    #[ignore = "Linux VM with distinct writable project and /dev/shm mounts"]
    fn blank_image_follows_destination_mount() -> Result<()> {
        use std::os::unix::fs::symlink;
        let temp = Scratch::new("switch-mounts");
        let link = temp.0.join("selected");
        let home = std::env::current_dir()?;
        let ram = std::path::Path::new("/dev/shm");
        assert_ne!(home.metadata()?.dev(), ram.metadata()?.dev());
        let filename = format!("drives-space-test-{}.img", std::process::id());
        for dir in [home.as_path(), ram, home.as_path()] {
            symlink(dir, &link)?;
            let file = link.join(&filename);
            let actual = blank_image_space(file.to_str().unwrap())?;
            let output = Command::new("df")
                .args(["-B1", "--output=avail"])
                .arg(dir)
                .output()?;
            assert!(output.status.success());
            let expected = std::str::from_utf8(&output.stdout)?
                .lines()
                .last()
                .unwrap()
                .trim()
                .parse::<u64>()?
                / MIB;
            println!(
                "{} - slider max {actual} MiB, df {expected} MiB",
                dir.display()
            );
            assert!(actual.abs_diff(expected) <= 1);
            assert!(!file.exists());
            fs::remove_file(&link)?;
        }
        Ok(())
    }

    #[test]
    fn blank_image_limit_uses_destination_and_never_overwrites() -> Result<()> {
        let root = Scratch::new("capacity");
        let folder = root.0.join("תמונות (USB)");
        fs::create_dir(&folder)?;
        let target = folder.join("Project.img");
        let path = target.to_str().unwrap();
        assert!(blank_image_space("relative.img").is_err());
        assert!(blank_image_space(folder.to_str().unwrap()).is_err());
        assert!(blank_image_space(&format!("{path}/absent.img")).is_err());
        let mib = blank_image_space(path)?;
        assert!(mib > 0);
        assert!(!target.exists());
        assert!(create_blank_image(path, (mib + 1024) * MIB).is_err());
        assert!(!target.exists());
        let file = create_blank_image(path, MIB)?;
        assert_eq!(file.metadata()?.len(), MIB);
        assert!(blank_image_space(path).is_err());
        assert!(create_blank_image(path, 2 * MIB).is_err());
        assert_eq!(file.metadata()?.len(), MIB);
        fs::remove_file(&target)?;
        std::os::unix::fs::symlink("missing", &target)?;
        assert!(blank_image_space(path).is_err());
        Ok(())
    }

    fn compressed(bytes: &[u8], dir: &Scratch) -> Vec<u8> {
        let input = dir.0.join("xz-input");
        fs::write(&input, bytes).unwrap();
        let output = xz().args(["-0", "-c", "--"]).arg(input).output().unwrap();
        assert!(output.status.success());
        output.stdout
    }

    #[test]
    fn preview_partition_layout() -> Result<()> {
        let dir = Scratch::new("preview");
        let src = dir.0.join("source");
        let archive = dir.0.join("image.img.xz");
        let size = 48 * MIB;
        File::create(&src)?.set_len(size)?;
        for table in ["gpt", "dos"] {
            let mut cmd = Command::new("/usr/bin/sfdisk")
                .args(["--quiet", "--wipe", "always"])
                .arg(&src)
                .stdin(Stdio::piped())
                .spawn()?;
            writeln!(
                cmd.stdin.take().unwrap(),
                "label: {table}\nstart=2048,size=63488\nstart=65536,size=30720"
            )?;
            assert!(cmd.wait()?.success());
            create(
                File::open(&src)?,
                archive.to_str().unwrap(),
                size,
                512,
                &AtomicBool::new(false),
                &drop,
            )?;
            for file in [&src, &archive] {
                let path = file.to_str().unwrap();
                let info = inspect(path)?;
                let tag = s(&info, "identity");
                let parts = preview(path, tag, 64 * MIB, 512).expect("image layout");
                assert_eq!(parts.len(), 3);
                assert_eq!(n(&parts[0], "size"), 31 * MIB);
                assert_eq!(n(&parts[1], "offset"), 32 * MIB);
                assert!(b(&parts[2], "free"));
                assert!(preview(path, tag, size - 512, 512).is_none());
                assert!(preview(path, "replaced", size, 512).is_none());
            }
            fs::remove_file(&archive)?;
        }
        Ok(())
    }

    #[test]
    #[ignore = "requires a prepared disk image fixture"]
    fn measure_preview() -> Result<()> {
        let path = std::env::var("DRIVES_PREVIEW_SOURCE")?;
        let meta = fs::metadata(&path)?;
        let size = n(&inspect(&path)?, "bytes");
        let capacity = std::env::var("DRIVES_PREVIEW_CAPACITY")
            .ok()
            .and_then(|s| s.parse().ok())
            .unwrap_or(size + 1024 * MIB);
        let dir = Scratch::new("timing");
        let archive = dir.0.join("test.img.xz");
        let source = if std::env::var_os("DRIVES_PREVIEW_COMPRESS").is_some() {
            create(
                File::open(&path)?,
                archive.to_str().unwrap(),
                meta.len(),
                512,
                &AtomicBool::new(false),
                &drop,
            )?;
            archive.to_str().unwrap()
        } else {
            &path
        };
        let tag = identity(&fs::metadata(source)?);
        for i in 0..3 {
            let start = Instant::now();
            let parts = preview(source, &tag, capacity, 512).expect("preview");
            println!(
                "{} bytes / {} packed, preview {:?}",
                size,
                fs::metadata(source)?.len(),
                start.elapsed()
            );
            if i == 0 {
                println!("Layout {}", json!(parts));
            }
        }
        Ok(())
    }

    #[test]
    fn transfer_speed_and_time_left() {
        use std::time::Duration;
        let mut meter = Meter::new();
        let start = meter.last;
        assert!(meter.sample(512, 16 * MIB, start).is_none());
        let event = meter
            .sample(4 * MIB, 16 * MIB, start + Duration::from_secs(1))
            .unwrap();
        assert_eq!(event["progress"], 0.25);
        assert_eq!(n(&event, "bytesPerSecond"), 4 * MIB);
        assert_eq!(n(&event, "secondsLeft"), 3);
        let slow = meter
            .sample(8 * MIB, 16 * MIB, start + Duration::from_secs(6))
            .unwrap();
        assert!(n(&slow, "bytesPerSecond") < 2 * MIB);
        assert!(n(&slow, "secondsLeft") > 4);

        let mut burst = Meter::new();
        let start = burst.last;
        let first = burst
            .sample(48 * MIB, 128 * MIB, start + Duration::from_millis(300))
            .unwrap();
        assert!(first.get("secondsLeft").is_none());
        let next = burst
            .sample(52 * MIB, 128 * MIB, start + Duration::from_millis(700))
            .unwrap();
        assert_eq!(n(&next, "bytesPerSecond"), 10 * MIB);
        assert_eq!(n(&next, "secondsLeft"), 8);
    }

    #[test]
    fn stop_after_one_flushed_batch() -> Result<()> {
        let dir = Scratch::new("stop");
        let mut target = File::create(dir.0.join("output"))?;
        let mut source = io::repeat(0xaa).take(3 * CHUNK as u64);
        let cancel = AtomicBool::new(false);
        let result = stream(
            &mut source,
            Some(&mut target),
            3 * CHUNK as u64,
            &cancel,
            |total| {
                assert_eq!(total, CHUNK as u64);
                cancel.store(true, Ordering::Release);
            },
        );
        assert!(result.unwrap_err().is::<ImageCancelled>());
        assert_eq!(target.metadata()?.len(), CHUNK as u64);
        Ok(())
    }

    #[test]
    fn parallel_image_writes_are_independent() -> Result<()> {
        let dir = Scratch::new("fanout");
        let data: Vec<_> = (0..CHUNK * 2 + 512)
            .map(|n| (n.wrapping_mul(1337) >> 8) as u8)
            .collect();
        let input = dir.0.join("shared.img");
        let path = input.to_str().unwrap();
        for packed in [false, true] {
            if packed {
                fs::write(path, compressed(&data, &dir))?;
            } else {
                fs::write(path, &data)?;
            }
            let info = inspect(path)?;
            let id = s(&info, "identity");
            let gate = std::sync::Barrier::new(6);
            std::thread::scope(|scope| {
                for index in 0..6 {
                    let out = dir.0.join(format!("target{index}"));
                    let data = &data;
                    let gate = &gate;
                    scope.spawn(move || {
                        let cancel = AtomicBool::new(false);
                        gate.wait();
                        let image =
                            Image::open(path, id, data.len() as u64, 512, &cancel, &drop).unwrap();
                        let result = image.apply(File::create(&out).unwrap(), &cancel, &|event| {
                            if index == 2 && event["progress"] == 0.0 {
                                cancel.store(true, Ordering::Release);
                            }
                        });
                        if index == 2 {
                            assert!(result.unwrap_err().is::<ImageCancelled>());
                            assert_eq!(fs::metadata(&out).unwrap().len(), 0);
                        } else {
                            result.unwrap();
                            assert!(fs::read(out).unwrap() == *data);
                        }
                    });
                }
            });
        }
        Ok(())
    }

    #[test]
    #[ignore = "requires UDisks permission to create disposable loop devices"]
    fn parallel_loop_writes() -> Result<()> {
        use std::sync::{Arc, atomic::AtomicUsize};
        use std::time::Duration;
        let dir = Scratch::new("parallel-loops");
        let archive = dir.0.join("shared.img.xz");
        let data = vec![0x5a; 3 * CHUNK + 512];
        fs::write(&archive, compressed(&data, &dir))?;
        let info = inspect(archive.to_str().unwrap())?;
        let send = |q: &Json| run_request(q, &AtomicBool::new(false), drop);
        let mut devices = vec![];
        let find = |id: &str, path: &std::path::Path| -> Result<Json> {
            let c = Connection::system()?;
            scan(&objects(&c)?)
                .into_iter()
                .find(|d| {
                    s(d, "id") == id
                        && s(d, "file") == path.to_str().unwrap()
                        && s(d, "dev").starts_with("/dev/loop")
                        && n(d, "size") == 16 * MIB
                })
                .ok_or_else(|| "Missing disposable loop device".into())
        };
        let result = (|| -> Result<()> {
            for i in 0..5 {
                let path = dir.0.join(format!("device{i}.img"));
                let created = send(&json!({"op":"newImage","file":path,"mib":16}))?;
                devices.push((s(&created, "select").to_owned(), path));
            }
            std::thread::sleep(Duration::from_millis(500));
            let mut requests = vec![];
            for (id, path) in &devices {
                let disk = find(id, path)?;
                requests.push(
                    json!({"op":"restore","disk":id,"whole":true,"token":disk["token"],
                    "confirm":disk["dev"],"file":archive,"imageIdentity":info["identity"]}),
                );
            }
            let benchmark = |i: usize| {
                json!({"op":"benchmark","whole":true,
                "disk":requests[i]["disk"],"token":requests[i]["token"],"runs":1,
                "mode":"read","rangeMiB":16,"test":"seq1","preset":"flash"})
            };
            // Hold all targets open together before cancelling just one. The
            // timeout lets other workers finish even if one open fails.
            let ready = Arc::new(AtomicUsize::new(0));
            let release = Arc::new(AtomicBool::new(false));
            let cancels = [
                AtomicBool::new(false),
                AtomicBool::new(false),
                AtomicBool::new(false),
            ];
            std::thread::scope(|scope| -> Result<()> {
                let mut workers = vec![];
                for (q, cancel) in requests.iter().zip(&cancels) {
                    let (counter, gate) = (ready.clone(), release.clone());
                    workers.push(scope.spawn(move || {
                        run_request(q, cancel, move |event| {
                            if event["progress"] == 0.0 && !b(&event, "checkingImage") {
                                counter.fetch_add(1, Ordering::Release);
                                let start = Instant::now();
                                while !gate.load(Ordering::Acquire)
                                    && start.elapsed() < Duration::from_secs(20)
                                {
                                    std::thread::sleep(Duration::from_millis(5));
                                }
                            }
                        })
                        .map_err(|e| e.to_string())
                    }));
                }
                let start = Instant::now();
                while ready.load(Ordering::Acquire) < 3
                    && start.elapsed() < Duration::from_secs(15)
                    && !workers.iter().any(|w| w.is_finished())
                {
                    std::thread::sleep(Duration::from_millis(10));
                }
                let overlap = ready.load(Ordering::Acquire) == 3;
                let blocked = overlap
                    && matches!(send(&requests[0]),Err(e) if e.to_string()=="Device is busy.");
                let inventory = send(&json!({"op":"scan"}));
                // A benchmark on a fourth disk can run during imaging.
                // A fifth disk must wait for that benchmark to finish.
                let second = benchmark(4);
                let rejected = Arc::new(AtomicBool::new(false));
                let seen = rejected.clone();
                let scores = run_request(&benchmark(3), &AtomicBool::new(false), move |_| {
                    if !seen.load(Ordering::Acquire) {
                        seen.store(
                            matches!(send(&second),Err(e) if e.to_string()=="Device is busy."),
                            Ordering::Release,
                        );
                    }
                });
                cancels[1].store(true, Ordering::Release);
                release.store(true, Ordering::Release);
                for (i, worker) in workers.into_iter().enumerate() {
                    let result = worker.join().unwrap()?;
                    if (i == 1 && !b(&result, "applyCancelled")) || (i != 1 && !b(&result, "ok")) {
                        return Err(format!("Unexpected job {i}: {result}").into());
                    }
                }
                inventory?;
                if !rejected.load(Ordering::Acquire)
                    || !scores?["scores"]["seq1"]["read"].is_object()
                {
                    return Err("Benchmark isolation failed".into());
                }
                if !blocked {
                    return Err("Expected concurrent writes with duplicate target excluded".into());
                }
                Ok(())
            })?;
            for (i, (_, path)) in devices.iter().enumerate() {
                let bytes = fs::read(path)?;
                let end = if matches!(i, 0 | 2) { data.len() } else { 0 };
                if bytes[..end] != data[..end] || bytes[end..].iter().any(|v| *v != 0) {
                    return Err("Unexpected loop contents".into());
                }
            }
            Ok(())
        })();
        let mut cleanup = Ok(());
        for (id, path) in &devices {
            let detach = find(id, path).and_then(|disk| {
                send(&json!({"op":"detach","whole":true,"disk":id,"token":disk["token"]}))
            });
            if let Err(err) = detach {
                cleanup = Err(err);
            }
        }
        result.and(cleanup)
    }

    #[test]
    fn images_round_trip_at_buffer_boundaries() -> Result<()> {
        let dir = Scratch::new("images");
        let dest = dir.0.join("out");
        let cancel = AtomicBool::new(false);
        for len in [512, 4096, CHUNK - 512, CHUNK, CHUNK + 4096, 3 * CHUNK + 512] {
            let data: Vec<_> = (0..len)
                .map(|i| (i.wrapping_mul(31337) >> 8) as u8)
                .collect();
            let packed = compressed(&data, &dir);
            let mut multi = compressed(&data[..len / 2], &dir);
            multi.extend(compressed(&data[len / 2..], &dir));
            for (name, bytes) in [
                ("raw.img", &data),
                ("packed.img.xz", &packed),
                ("renamed", &packed),
                ("תמונה.XZ", &multi),
            ] {
                let p = dir.0.join(name);
                fs::write(&p, bytes)?;
                let path = p.to_str().unwrap();
                let info = inspect(path)?;
                assert_eq!(n(&info, "bytes"), len as u64);
                assert_eq!(b(&info, "compressed"), name != "raw.img");
                let sector = if len % 4096 == 0 { 4096 } else { 512 };
                let image = Image::open(
                    path,
                    s(&info, "identity"),
                    len as u64 + 512,
                    sector,
                    &cancel,
                    &drop,
                )?;
                fs::write(&dest, vec![0x55; len + 512])?;
                image.apply(OpenOptions::new().write(true).open(&dest)?, &cancel, &drop)?;
                let result = fs::read(&dest)?;
                assert_eq!(&result[..len], data);
                assert_eq!(&result[len..], &[0x55; 512]);
            }
        }
        Ok(())
    }

    #[test]
    fn invalid_images_rejected_before_writing() -> Result<()> {
        let dir = Scratch::new("bad-xz");
        let path = dir.0.join("file.xz");
        let p = path.to_str().unwrap();
        let cancel = AtomicBool::new(false);
        let valid = compressed(&vec![37; 65536], &dir);
        let mut corrupt = valid.clone();
        let mid = corrupt.len() / 2;
        corrupt[mid] ^= 1;
        for input in [
            corrupt,
            valid[..valid.len() - 2].to_vec(),
            vec![9; 512],
            compressed(&[], &dir),
            compressed(&[1; 513], &dir),
            compressed(&vec![0; CHUNK + 512], &dir),
        ] {
            fs::write(p, input)?;
            assert!(Image::open(p, "", 65536, 512, &cancel, &drop).is_err());
        }
        fs::write(p, valid)?;
        let tag = inspect(p)?;
        assert!(Image::open(p, "", 65535, 512, &cancel, &drop).is_err());
        assert!(
            matches!(Image::open(p, "", 65536, 512, &AtomicBool::new(true), &drop),
            Err(error) if error.is::<ImageCancelled>())
        );
        let img = Image::open(p, "", 65536, 512, &cancel, &drop)?;
        fs::write(p, compressed(&[0; 512], &dir))?;
        assert!(Image::open(p, s(&tag, "identity"), 65536, 512, &cancel, &drop).is_err());
        let dest = dir.0.join("dst");
        assert!(img.apply(File::create(&dest)?, &cancel, &drop).is_err());
        assert_eq!(fs::metadata(dest)?.len(), 0);
        Ok(())
    }

    #[test]
    fn sector_recovery_preserves_offsets() -> Result<()> {
        for sector in [512, 2048, 4096] {
            for count in [1, 2, 3, 7, 16, 31, 257, CHUNK / sector] {
                for stride in [1, 3, 17, 251, 8191] {
                    let broken = |i: usize| i == 0 || i + 1 == count || i.is_multiple_of(stride);
                    let mut buf = vec![0xaa; count * sector];
                    let mut read = |dst: &mut [u8], offset: u64| {
                        let start = offset as usize / sector;
                        if (start..start + dst.len() / sector).any(broken) {
                            dst.fill(99);
                            return Err(io::Error::from_raw_os_error(libc::EIO));
                        }
                        for (i, block) in dst.chunks_exact_mut(sector).enumerate() {
                            block.fill(((start + i) % 255 + 1) as u8);
                        }
                        Ok(())
                    };
                    let bad = recover(&mut read, 0, &mut buf, sector, &AtomicBool::new(false))?;
                    assert_eq!(bad, (0..count).filter(|i| broken(*i)).count() as u64);
                    for (i, block) in buf.chunks_exact(sector).enumerate() {
                        let expected = if broken(i) { 0 } else { (i % 255 + 1) as u8 };
                        assert!(block.iter().all(|b| *b == expected));
                    }
                }
            }
        }
        Ok(())
    }

    #[test]
    fn copy_errors_and_cancellation_are_not_bad_sectors() -> Result<()> {
        let dir = Scratch::new("io");
        let src = dir.0.join("source");
        let dest = dir.0.join("dest.img.xz");
        let path = dest.to_str().unwrap();
        fs::write(&src, vec![2; CHUNK + 512])?;
        let cancel = AtomicBool::new(false);
        let calls = Cell::new(0);
        let mut read = |_: &mut [u8], _: u64| {
            calls.set(calls.get() + 1);
            cancel.store(true, Ordering::Release);
            Err(io::Error::from_raw_os_error(libc::EIO))
        };
        assert!(recover(&mut read, 0, &mut [0; 4096], 512, &cancel).is_err());
        assert_eq!(calls.get(), 1);
        assert!(create(File::open(&src)?, path, 512, 512, &cancel, &drop).is_err());
        assert!(!dest.exists());
        cancel.store(false, Ordering::Release);
        for errno in [libc::EACCES, libc::ENODEV, libc::ENXIO] {
            assert!(
                recover(
                    &mut |_, _| Err(io::Error::from_raw_os_error(errno)),
                    0,
                    &mut [0; 512],
                    512,
                    &cancel
                )
                .is_err()
            );
        }
        assert!(
            create(
                File::open(&src)?,
                path,
                (CHUNK + 1024) as u64,
                512,
                &cancel,
                &drop
            )
            .is_err()
        );
        assert!(!dest.exists());
        let ok = create(
            File::open(&src)?,
            path,
            (CHUNK + 512) as u64,
            512,
            &cancel,
            &drop,
        )?;
        assert_eq!(n(&ok, "unreadableSectors"), 0);
        assert!(create(File::open(&src)?, path, 512, 512, &cancel, &drop).is_err());
        let decoded = xz().args(["-dc", "--", path]).output()?;
        assert!(decoded.status.success() && decoded.stdout == fs::read(&src)?);
        let tag = identity(&fs::metadata(&dest)?);
        fs::write(&dest, "replacement")?;
        assert!(discard(path, &tag).is_err());
        assert!(dest.exists());
        let mut full = OpenOptions::new().write(true).open("/dev/full")?;
        assert!(capture(File::open(&src)?, &mut full, 512, 512, &cancel, &drop).is_err());
        Ok(())
    }

    #[test]
    fn backup_verification_rejects_corruption_and_handles_cancellation() -> Result<()> {
        let dir = Scratch::new("verify-created");
        let source = dir.0.join("source");
        fs::write(&source, vec![0x55; 1024 * 1024])?;
        let output = dir.0.join("backup.img.xz");
        for stop in [false, true] {
            let cancel = AtomicBool::new(false);
            let checked = Cell::new(false);
            let error = create(
                File::open(&source)?,
                output.to_str().unwrap(),
                MIB,
                512,
                &cancel,
                &|event| {
                    if b(&event, "checkingImage") && !checked.replace(true) {
                        if stop {
                            cancel.store(true, Ordering::Release);
                        } else {
                            OpenOptions::new()
                                .write(true)
                                .open(&output)
                                .unwrap()
                                .write_all_at(b"bad", 0)
                                .unwrap();
                        }
                    }
                },
            )
            .unwrap_err();
            assert!(checked.get());
            assert_eq!(error.is::<ImageCancelled>(), stop);
            assert!(!output.exists());
        }
        Ok(())
    }

    #[test]
    fn compressed_capture_and_cleanup() -> Result<()> {
        let dir = Scratch::new("capture-xz");
        let source = dir.0.join("source");
        let archive = dir.0.join("תמונה.img.xz");
        let path = archive.to_str().unwrap();
        let cancel = AtomicBool::new(false);
        let len = 4 * CHUNK + 512;
        let data: Vec<_> = (0..len).map(|i| (i >> 7) as u8).collect();
        fs::write(&source, &data)?;
        let save = |size| create(File::open(&source)?, path, size, 512, &cancel, &drop);
        cancel.store(true, Ordering::Release);
        assert!(save(len as u64).is_err());
        assert!(!archive.exists());
        cancel.store(false, Ordering::Release);
        assert!(save(len as u64 + 512).is_err());
        assert!(!archive.exists());
        save(len as u64)?;
        assert!(save(len as u64).is_err());
        assert!(fs::metadata(path)?.len() < len as u64);
        assert_eq!(n(&inspect(path)?, "bytes"), len as u64);
        let raw = xz().args(["-dc", "--", path]).output()?;
        assert!(raw.status.success() && raw.stdout == data);
        let full = OpenOptions::new().write(true).open("/dev/full")?;
        assert!(
            encode(&full, &cancel, |out| {
                out.write_all(&data[..512])?;
                Ok(json!({}))
            })
            .is_err()
        );
        Ok(())
    }

    #[test]
    #[ignore = "requires a read-only sample source and private temporary storage"]
    fn read_only_image_sample() -> Result<()> {
        let source = File::open(std::env::var("DRIVES_SAMPLE_SOURCE")?)?;
        let cancel = AtomicBool::new(false);
        let dir = Scratch::new("sample");
        let archive = dir.0.join("sample.img.xz");
        let dest = dir.0.join("applied.img");
        let len = 64 * MIB;
        let report = create(
            source.try_clone()?,
            archive.to_str().unwrap(),
            len,
            512,
            &cancel,
            &drop,
        )?;
        assert_eq!(n(&report, "unreadableSectors"), 0);
        let mut expected = vec![0; len as usize];
        source.read_exact_at(&mut expected, 0)?;
        let p = archive.to_str().unwrap();
        let info = inspect(p)?;
        assert_eq!(n(&info, "bytes"), len);
        Image::open(p, s(&info, "identity"), len, 512, &cancel, &drop)?.apply(
            File::create(&dest)?,
            &cancel,
            &drop,
        )?;
        assert!(fs::read(dest)? == expected);
        Ok(())
    }

    #[test]
    #[ignore = "requires UDisks permission to create a disposable loop device"]
    fn xz_loop_round_trip() -> Result<()> {
        let dir = Scratch::new("xz-loop");
        let device = dir.0.join("device.img");
        let archive = dir.0.join("archive.img.xz");
        let copy = dir.0.join("copy.img.xz");
        let data = vec![0xab; 3 * CHUNK + 512];
        let packed = compressed(&data, &dir);
        let send = |q: Json| run(&q.to_string(), &AtomicBool::new(false), |_| {});
        let created = send(json!({"op":"newImage","file":device,"mib":16}))?;
        let id = s(&created, "select");
        assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
        let action = |op: &str, file: &std::path::Path| -> Result<Json> {
            std::thread::sleep(std::time::Duration::from_millis(400));
            let scan = send(json!({"op":"scan"}))?;
            let disk = scan["drives"]
                .as_array()
                .unwrap()
                .iter()
                .find(|d| s(d, "id") == id && s(d, "file") == device.to_str().unwrap())
                .ok_or("Missing disposable loop device")?;
            let mut q = json!({"op":op,"whole":true,"disk":id,"token":disk["token"],
                "confirm":disk["dev"],"file":file});
            if op == "restore" {
                q["imageIdentity"] = inspect(file.to_str().unwrap())?["identity"].clone();
            }
            send(q)
        };
        let result = (|| -> Result<()> {
            let mut corrupt = packed.clone();
            corrupt[packed.len() / 2] ^= 1;
            for bad in [corrupt, compressed(&vec![1; 4 * CHUNK + 512], &dir)] {
                fs::write(&archive, bad)?;
                if action("restore", &archive).is_ok() || fs::read(&device)?.iter().any(|b| *b != 0)
                {
                    return Err("Invalid image was accepted or changed the loop device".into());
                }
            }
            fs::write(&archive, packed)?;
            action("restore", &archive)?;
            let compressed_copy = dir.0.join("backup.img.xz");
            action("backup", &compressed_copy)?;
            assert!(fs::metadata(&compressed_copy)?.len() < 16 * MIB);
            action("restore", &compressed_copy)?;
            let report = action("backup", &copy)?;
            if n(&report, "unreadableSectors") != 0 {
                return Err("Unexpected unreadable sectors".into());
            }
            Ok(())
        })();
        let detached = action("detach", &device);
        result?;
        detached?;
        let decoded = xz().args(["-dc", "--"]).arg(copy).output()?;
        assert!(decoded.status.success());
        let bytes = decoded.stdout;
        assert_eq!(bytes.len(), 4 * CHUNK);
        assert!(bytes.starts_with(&data));
        assert!(bytes[data.len()..].iter().all(|b| *b == 0));
        Ok(())
    }

    #[test]
    #[ignore = "read-only test of an isolated linear/error device mapper fixture"]
    fn kernel_sector_errors() -> Result<()> {
        let path = std::env::var("DRIVES_FAULT_SOURCE")?;
        assert!(path.starts_with("/dev/mapper/drives-fault-"));
        let dir = Scratch::new("kernel");
        let dest = dir.0.join("result.img.xz");
        let output = dest.to_str().unwrap();
        let result = create(
            File::open(path)?,
            output,
            8 * MIB,
            512,
            &AtomicBool::new(false),
            &drop,
        )?;
        println!("{result}");
        let failed: u64 = std::env::var("DRIVES_FAULT_LENGTH")?.parse()?;
        assert_eq!(n(&result, "unreadableSectors"), 2 * failed);
        assert_eq!(n(&result, "unreadableBytes"), 1024 * failed);
        let decoded = xz().args(["-dc", "--", output]).output()?;
        assert!(decoded.status.success());
        let bytes = decoded.stdout;
        assert_eq!(bytes.len(), 8 * MIB as usize);
        for (i, sector) in bytes.as_chunks::<512>().0.iter().enumerate() {
            let bad = [2048, 8192]
                .iter()
                .any(|&start| (start..start + failed as usize).contains(&i));
            let expected = if bad { 0 } else { 0x5a };
            assert!(sector.iter().all(|b| *b == expected), "sector {i}");
        }
        discard(output, s(&result["incompleteImage"], "tag"))?;
        assert!(!dest.exists());
        Ok(())
    }
    #[test]
    fn compressed_attachment_faults() -> Result<()> {
        let dir = Scratch::new("attach-invalid");
        let path = dir.0.join("archive.img.xz");
        let name = path.to_str().unwrap();
        let data = vec![0x83; CHUNK + 512];
        let mut packed = compressed(&data, &dir);
        let cancel = AtomicBool::new(false);
        let open = || attachment::open(name, "", false, &cancel, &drop);
        for bad in [
            vec![0; 512],
            compressed(&[0; 513], &dir),
            packed[..packed.len() - 1].to_vec(),
        ] {
            fs::write(&path, bad)?;
            assert!(open().is_err());
        }
        fs::write(&path, &packed)?;
        assert!(attachment::open(name, "stale", true, &cancel, &drop).is_err());
        assert!(
            attachment::open(name, "", true, &cancel, &|_| cancel
                .store(true, Ordering::Release))
            .unwrap_err()
            .is::<ImageCancelled>()
        );
        cancel.store(false, Ordering::Release);
        let (file, ro) = open()?;
        assert!(ro && file.write_at(&[0], 0).is_err());
        assert_eq!(file.metadata()?.nlink(), 0);
        assert_eq!(file.metadata()?.len(), data.len() as u64);
        let mut buf = vec![0; data.len()];
        file.read_exact_at(&mut buf, 0)?;
        assert!(buf == data);
        assert_eq!(fs::read(&path)?, packed);
        let middle = packed.len() / 2;
        packed[middle] ^= 1;
        fs::write(&path, &packed)?;
        assert!(open().is_err());
        Ok(())
    }

    #[test]
    fn interrupted_archive_publication() -> Result<()> {
        let dir = Scratch::new("save-faults");
        let path = dir.0.join("test.img");
        let name = path.to_str().unwrap();
        let target = dir.0.join("test.img.xz");
        let cancel = AtomicBool::new(false);
        let data = vec![0x42; CHUNK + 512];
        fs::write(&path, &data)?;
        let meta = path.metadata()?;
        let info = json!({"path":target,"dev":meta.dev(),"ino":meta.ino()});
        assert!(blank_image_space(target.to_str().unwrap()).is_err());
        for phase in [false, true] {
            let result = attachment::publish(name, &info, &cancel, &|event| {
                if b(&event, "checkingImage") == phase {
                    cancel.store(true, Ordering::Release);
                }
            });
            assert!(result.unwrap_err().is::<ImageCancelled>());
            cancel.store(false, Ordering::Release);
            assert!(fs::read(&path)? == data && !target.exists());
            assert_eq!(fs::read_dir(&dir.0)?.count(), 1);
        }
        let result = attachment::publish(name, &info, &cancel, &|event| {
            if b(&event, "checkingImage") {
                fs::write(&target, "keep me").unwrap();
            }
        });
        assert!(result.is_err() && fs::read(&path)? == data);
        assert_eq!(fs::read_to_string(&target)?, "keep me");
        fs::remove_file(&target)?;
        let result = attachment::publish(name, &info, &cancel, &|event| {
            if b(&event, "checkingImage") {
                fs::write(&path, "changed").unwrap();
            }
        });
        assert!(result.is_err() && !target.exists());
        assert_eq!(fs::read_to_string(&path)?, "changed");
        fs::write(&path, &data)?;
        attachment::publish(name, &info, &cancel, &drop)?;
        assert!(!path.exists() && fs::read_dir(&dir.0)?.count() == 1);
        let output = xz().args(["-dc", "--"]).arg(&target).output()?;
        assert!(output.status.success() && output.stdout == data);
        Ok(())
    }

    #[test]
    #[ignore = "Disposable VM with UDisks loop, mount and unmount privileges"]
    fn compressed_loop_session() -> Result<()> {
        let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
        let archive = dir.join("תמונה (Test).img.xz");
        let raw = archive.with_extension("");
        let send = |q: Json| run(&q.to_string(), &AtomicBool::new(false), |_| {});
        let disk = |id: &Json| -> Result<Json> {
            std::thread::sleep(std::time::Duration::from_millis(400));
            let scan = send(json!({"op":"scan"}))?;
            let d = scan["drives"]
                .as_array()
                .unwrap()
                .iter()
                .find(|d| d["id"] == *id)
                .ok_or("missing loop")?;
            assert!(s(d, "dev").starts_with("/dev/loop"));

            Ok(d.clone())
        };
        let detach =
            |d: &Json| send(json!({"op":"detach","disk":d["id"],"whole":true,"token":d["token"]}));
        let new = send(json!({"op":"newImage","file":archive,"mib":160}))?;
        let id = &new["select"];
        let d = disk(id)?;
        assert_eq!(d["file"], json!(raw));
        let request = |d: &Json, index: usize, op: &str| {
            json!({"op":op,"disk":d["id"],"token":d["token"],
            "key":d["volumes"][index]["key"],"confirm":d["volumes"][index]["dev"]})
        };
        let fill = (|| -> Result<()> {
            send(
                json!({"op":"initialize","disk":id,"token":d["token"],"confirm":d["dev"],"whole":true,"kind":"gpt"}),
            )?;
            for (i, kind) in ["ext4", "vfat"].iter().enumerate() {
                let d = disk(id)?;
                let mut q = request(&d, i, "create");
                q["kind"] = json!(kind);
                q["mib"] = json!(64);
                q["confirm"] = d["dev"].clone();
                send(q)?;
                let mount = send(request(&disk(id)?, i, "mount"))?;
                let path = s(&mount, "message")
                    .strip_prefix("Mounted at ")
                    .ok_or("mount failed")?;
                let result = fs::write(
                    std::path::Path::new(path).join("proof.txt"),
                    format!("partition {i}"),
                );
                let mounted = disk(id)?;
                assert!(detach(&mounted).is_err());
                send(request(&mounted, i, "unmount"))?;
                result?;
            }
            Ok(())
        })();
        let d = disk(id)?;
        let detached = detach(&d);
        fill?;
        let result = detached?;
        assert!(!result["error"].is_string(), "{result}");
        assert!(!raw.exists() && archive.exists());
        let bytes = fs::read(&archive)?;
        assert!(bytes.starts_with(XZ_MAGIC) && bytes.len() < MIB as usize);
        for i in 0..8 {
            let info = inspect(archive.to_str().unwrap())?;
            let attached = send(
                json!({"op":"attach","file":archive,"imageIdentity":info["identity"],"readOnly":i%2==0}),
            )?;
            let id = &attached["select"];
            let result = (|| -> Result<()> {
                for index in 0..2 {
                    let d = disk(id)?;
                    if !b(&d, "ro") || d["archive"] != json!(archive) || n(&d, "size") != 160 * MIB
                    {
                        return Err("Incorrect compressed loop".into());
                    }
                    let mount = send(request(&d, index, "mount"))?;
                    let path = s(&mount, "message")
                        .strip_prefix("Mounted at ")
                        .ok_or("mount failed")?;
                    let content = fs::read_to_string(std::path::Path::new(path).join("proof.txt"));
                    send(request(&disk(id)?, index, "unmount"))?;
                    assert_eq!(content?, format!("partition {index}"));
                }
                Ok(())
            })();
            let detached = detach(&disk(id)?);
            result?;
            detached?;
            assert!(fs::read(&archive)? == bytes);
            println!("cycle {}: both filesystems preserved", i + 1);
        }
        fs::remove_file(archive)?;
        Ok(())
    }
}
