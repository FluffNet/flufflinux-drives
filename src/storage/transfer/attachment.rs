// UDisks needs a seekable file. An existing archive gets a private, unlinked
// read-only snapshot. A new image needs a durable working file until detach.
use super::*;
use std::{
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
};

fn cache() -> Result<PathBuf> {
    let root = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|p| PathBuf::from(p).join(".cache")))
        .ok_or("Choose a destination folder.")?;
    let dir = root.join("flufflinux-drives");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    Ok(dir)
}

fn snapshot() -> Result<File> {
    let dir = cache()?;
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).mode(0o600);
    if let Ok(file) = opts.custom_flags(libc::O_TMPFILE).open(&dir) {
        return Ok(file);
    }
    // Filesystems without O_TMPFILE still release the file on last close.
    let path = dir.join(fs::read_to_string("/proc/sys/kernel/random/uuid")?.trim());
    let file = opts.custom_flags(0).create_new(true).open(&path)?;
    fs::remove_file(path)?;
    Ok(file)
}

pub(in crate::storage) fn working_path(path: &str) -> &str {
    path.strip_suffix(".xz")
        .or_else(|| path.strip_suffix(".XZ"))
        .unwrap_or(path)
}

pub(in crate::storage) fn open(
    path: &str,
    expected: &str,
    read_only: bool,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<(File, bool)> {
    let (mut file, meta, compressed) = open_source(path)?;
    let tag = identity(&meta);
    if !expected.is_empty() && tag != expected {
        return Err("The selected image changed. Select it again.".into());
    }
    let size = image_size(file.try_clone()?, &meta, compressed)?;
    if size < 512 || (compressed && !size.is_multiple_of(512)) {
        return Err("The image does not contain a whole number of sectors.".into());
    }
    if !compressed {
        if !read_only {
            let writable = OpenOptions::new()
                .read(true)
                .write(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(path)?;
            if identity(&writable.metadata()?) != tag {
                return Err("The selected image changed. Select it again.".into());
            }
            file = writable;
        }
        return Ok((file, false));
    }

    file.rewind()?;
    let temp = snapshot()?;
    let mut meter = Meter::new();
    progress(json!({"progress":0.0}));
    let count = decode(&file, |input| {
        let mut buf = vec![0; CHUNK];
        let mut at = 0u64;
        while at < size {
            if cancel.load(Ordering::Acquire) {
                return Err(ImageCancelled.into());
            }
            let len = (size - at).min(CHUNK as u64) as usize;
            input.read_exact(&mut buf[..len])?;
            // Keep zero runs sparse. Leave some headroom on the cache volume.
            if buf[..len].iter().any(|&b| b != 0) {
                let fd = format!("/proc/self/fd/{}", temp.as_raw_fd());
                if inventory::directory_available(&fd).unwrap_or_default() < len as u64 + 64 * MIB {
                    return Err(io::Error::from_raw_os_error(libc::ENOSPC).into());
                }
                temp.write_all_at(&buf[..len], at)?;
            }
            at += len as u64;
            if let Some(event) = meter.sample(at, size, Instant::now()) {
                progress(event);
            }
        }
        if input.read(&mut [0])? != 0 {
            return Err("The image is larger than the destination.".into());
        }
        Ok(at)
    })?;
    if count != size || identity(&file.metadata()?) != tag {
        return Err("The selected image changed. Select it again.".into());
    }
    temp.set_len(size)?;
    temp.sync_data()?;
    if cancel.load(Ordering::Acquire) {
        return Err(ImageCancelled.into());
    }
    progress(json!({"progress":1.0,"finishingImage":true}));
    // Make read-only access explicit even at the descriptor level.
    Ok((
        File::open(format!("/proc/self/fd/{}", temp.as_raw_fd()))?,
        true,
    ))
}

// Persist the mapping across application restarts, independently of filenames.
// A reused loop number must never cause a normal image to be compressed.
fn record_path(name: &str, sequence: &str) -> Result<PathBuf> {
    name.strip_prefix("loop")
        .ok_or("Invalid loop device.")?
        .parse::<u32>()?;
    sequence.parse::<u64>()?;
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map_or_else(cache, Ok)?;
    Ok(runtime.join(format!("flufflinux-drives-{name}-{sequence}.json")))
}

pub(in crate::storage) fn remember(id: &str, file: &File, path: &str, saving: bool) -> Result<()> {
    let name = id.rsplit('/').next().unwrap_or_default();

    let meta = file.metadata()?;
    let backing = fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd()))?;
    let sequence = fs::read_to_string(format!("/sys/class/block/{name}/diskseq"))?;
    let record = record_path(name, sequence.trim())?;
    let info = json!({"backing":backing,"path":path,"saving":saving,"sequence":sequence.trim(),
        "boot":fs::read_to_string("/proc/sys/kernel/random/boot_id")?,
        "dev":meta.dev(),"ino":meta.ino()});
    let tmp = record.with_extension(format!("{}.tmp", std::process::id()));
    let mut out = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    out.write_all(info.to_string().as_bytes())?;
    fs::rename(tmp, record)?;
    Ok(())
}

pub(in crate::storage) fn lookup(disk: &Json) -> Option<Json> {
    let name = s(disk, "dev").strip_prefix("/dev/")?;
    let record = record_path(name, s(disk, "sequence")).ok()?;
    let info: Json = serde_json::from_slice(&fs::read(record).ok()?).ok()?;
    (s(&info, "sequence") == s(disk, "sequence")
        && s(&info, "backing") == s(disk, "file")
        && s(&info, "boot") == fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?)
    .then_some(info)
}

pub(in crate::storage) fn finish(
    disk: &Json,
    info: &Json,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<()> {
    let name = s(disk, "dev")
        .strip_prefix("/dev/")
        .ok_or("Invalid loop device.")?;
    let _ = fs::remove_file(record_path(name, s(disk, "sequence"))?);
    if !b(info, "saving") {
        return Ok(());
    }
    let raw = s(disk, "file");
    // Loop.Delete can defer removal when another application has a device open.
    for _ in 0..40 {
        if !Path::new(&format!("/sys/class/block/{name}/loop/backing_file")).try_exists()? {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    for entry in fs::read_dir("/sys/class/block")? {
        let p = entry?.path().join("loop/backing_file");
        if p.try_exists()? && fs::read_to_string(p)?.trim_end_matches('\n') == raw {
            return Err("Device is busy.".into());
        }
    }
    publish(raw, info, cancel, progress)
}

pub(super) fn publish(
    raw: &str,
    info: &Json,
    cancel: &AtomicBool,
    progress: &impl Fn(Json),
) -> Result<()> {
    let source = live::Destination::open(raw)?;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&source.path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || n(info, "dev") != meta.dev() || n(info, "ino") != meta.ino() {
        return Err("The selected image changed. Select it again.".into());
    }
    file.sync_all()?;
    let tag = identity(&meta);
    let dir = source.path.parent().unwrap();
    let target = dir.join(
        Path::new(s(info, "path"))
            .file_name()
            .ok_or("Choose an image filename.")?,
    );
    if target.try_exists()? {
        return Err(io::Error::from(io::ErrorKind::AlreadyExists).into());
    }
    let temp = dir.join(format!(
        ".{}.xz",
        fs::read_to_string("/proc/sys/kernel/random/uuid")?.trim()
    ));
    // create() verifies the archive and cleans up on cancellation or I/O error.
    let (_, archive) = create_checked(
        file,
        temp.to_str().unwrap(),
        meta.len(),
        512,
        cancel,
        progress,
    )?;
    let output = identity(&archive.metadata()?);
    let commit = || -> Result<()> {
        if cancel.load(Ordering::Acquire) {
            return Err(ImageCancelled.into());
        }
        if identity(&source.path.symlink_metadata()?) != tag
            || identity(&temp.symlink_metadata()?) != output
        {
            return Err("The selected image changed. Select it again.".into());
        }
        let from = std::ffi::CString::new(temp.as_os_str().as_encoded_bytes())?;
        let to = std::ffi::CString::new(target.as_os_str().as_encoded_bytes())?;
        // SAFETY: both C strings stay valid during this atomic no-replace rename.
        if unsafe {
            libc::renameat2(
                libc::AT_FDCWD,
                from.as_ptr(),
                libc::AT_FDCWD,
                to.as_ptr(),
                libc::RENAME_NOREPLACE,
            )
        } != 0
        {
            return Err(io::Error::last_os_error().into());
        }
        File::open(dir)?.sync_all()?;
        if identity(&target.symlink_metadata()?) != identity(&archive.metadata()?) {
            return Err("The selected image changed. Select it again.".into());
        }
        discard(source.path.to_str().unwrap(), &tag)
    };
    let result = commit();
    if result.is_err() {
        let _ = discard(temp.to_str().unwrap(), &output);
    }
    result
}
