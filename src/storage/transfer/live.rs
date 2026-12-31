// Linux mount/device checks for read-only block imaging.
use super::*;
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
};

pub(in crate::storage) fn number(dev: u64) -> String {
    format!("{}:{}", libc::major(dev), libc::minor(dev))
}

// A disk includes its partitions. A partition includes consumers such as
// an unlocked LUKS mapping, but never the neighboring partitions.
fn collect(node: &Path, devices: &mut HashSet<String>) -> io::Result<()> {
    if !devices.insert(fs::read_to_string(node.join("dev"))?.trim().to_owned()) {
        return Ok(());
    }
    if !node.join("partition").exists() {
        for entry in fs::read_dir(node)? {
            let path = entry?.path();
            if path.join("partition").exists() {
                collect(&path, devices)?;
            }
        }
    }
    for entry in fs::read_dir(node.join("holders"))? {
        collect(&entry?.path(), devices)?;
    }
    Ok(())
}

// mountinfo can name any one device of a multi-device Btrfs filesystem.
pub(in crate::storage) fn include_btrfs_members(devices: &mut HashSet<String>) -> io::Result<()> {
    let root = Path::new("/sys/fs/btrfs");
    if !root.try_exists()? {
        return Ok(());
    }
    for entry in fs::read_dir(root)? {
        let members = entry?.path().join("devices");
        if !members.is_dir() {
            continue;
        }
        let mut ids = Vec::new();
        for member in fs::read_dir(members)? {
            ids.push(
                fs::read_to_string(member?.path().join("dev"))?
                    .trim()
                    .to_owned(),
            );
        }
        if ids.iter().any(|id| devices.contains(id)) {
            devices.extend(ids);
        }
    }
    Ok(())
}

fn mount_id(file: &File) -> Result<String> {
    let info = fs::read_to_string(format!("/proc/self/fdinfo/{}", file.as_raw_fd()))?;
    info.lines()
        .find_map(|line| line.strip_prefix("mnt_id:"))
        .map(|id| id.trim().to_owned())
        .ok_or_else(|| "Cannot identify the destination mount.".into())
}

fn unescape(path: &str) -> String {
    path.replace("\\040", " ")
        .replace("\\011", "\t")
        .replace("\\012", "\n")
        .replace("\\134", "\\")
}

pub(in crate::storage) fn hosts(file: &File) -> Result<HashSet<String>> {
    let mut hosts = HashSet::new();
    let dev = number(file.metadata()?.dev());
    if Path::new("/sys/dev/block").join(&dev).try_exists()? {
        hosts.insert(dev);
    } else {
        let id = mount_id(file)?;
        let mounts = fs::read_to_string("/proc/self/mountinfo")?;
        let line = mounts
            .lines()
            .find(|line| line.split_whitespace().next() == Some(&id))
            .ok_or("The destination is no longer mounted.")?;
        if let Some(dev) = mount_source(line) {
            hosts.insert(dev);
        }
    }
    include_btrfs_members(&mut hosts)?;
    Ok(hosts)
}

fn matches_device(line: &str, devices: &HashSet<String>) -> bool {
    if line
        .split_whitespace()
        .nth(2)
        .is_some_and(|dev| devices.contains(dev))
    {
        return true;
    }
    mount_source(line).is_some_and(|dev| devices.contains(&dev))
}

fn mount_source(line: &str) -> Option<String> {
    let (_, tail) = line.split_once(" - ")?;
    let source = tail.split_whitespace().nth(1)?.strip_prefix("/dev/")?;
    let meta = fs::metadata(Path::new("/dev").join(unescape(source))).ok()?;
    meta.file_type()
        .is_block_device()
        .then(|| number(meta.rdev()))
}

pub(super) struct Destination {
    directory: File,
    pub(super) path: PathBuf,
    stat: Option<PathBuf>,
    before: Option<(u64, u64)>,
}

fn counters(stat: &Path) -> Option<(u64, u64)> {
    let contents = fs::read_to_string(stat).ok()?;
    let values: Vec<_> = contents.split_whitespace().collect();
    Some((
        values.get(6)?.parse().ok()?,
        values.get(13).unwrap_or(&"0").parse().ok()?,
    ))
}

impl Destination {
    pub(super) fn open(path: &str) -> Result<Self> {
        let path = Path::new(path);
        let parent = path.parent().ok_or("Choose a destination folder.")?;
        let name = path.file_name().ok_or("Choose an image filename.")?;
        // Resolve the parent once. A symlink change or unmount must not
        // redirect the eventual create_new call back onto the source.
        let directory = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_PATH)
            .open(if parent.as_os_str().is_empty() {
                Path::new(".")
            } else {
                parent
            })?;
        let pinned = PathBuf::from(format!("/proc/self/fd/{}", directory.as_raw_fd())).join(name);
        Ok(Self {
            directory,
            path: pinned,
            stat: None,
            before: None,
        })
    }

    pub(super) fn available(&self) -> Result<u64> {
        // Check the directory we pinned, including ACLs and reserved blocks.
        // SAFETY: the fd stays open and the relative name is NUL terminated.
        if unsafe {
            libc::faccessat(
                self.directory.as_raw_fd(),
                c".".as_ptr(),
                libc::W_OK | libc::X_OK,
                0,
            )
        } != 0
        {
            return Err(io::Error::last_os_error().into());
        }
        inventory::directory_available(self.path.parent().and_then(Path::to_str).unwrap())
            .ok_or_else(|| "Choose a destination folder.".into())
    }

    pub(super) fn prepare(source: &File, path: &str) -> Result<Self> {
        let mut dest = Self::open(path)?;
        let meta = source.metadata()?;
        if !meta.file_type().is_block_device() {
            return Ok(dest);
        }
        let sys = PathBuf::from("/sys/dev/block").join(number(meta.rdev()));
        let mut devices = HashSet::new();
        collect(&sys, &mut devices)?;
        include_btrfs_members(&mut devices)?;
        let mounts = fs::read_to_string("/proc/self/mountinfo")?;
        let id = mount_id(&dest.directory)?;
        let output = mounts
            .lines()
            .find(|line| line.split_whitespace().next() == Some(&id))
            .ok_or("The destination is no longer mounted.")?;
        if matches_device(output, &devices) {
            return Err("Choose a destination outside the drive or partition being copied.".into());
        }
        // Flush only matching filesystems, including mounted system and EFI
        // partitions. This reduces pending writes but is not a snapshot.
        let mut flushed = HashSet::new();
        for line in mounts.lines().filter(|line| matches_device(line, &devices)) {
            let mut fields = line.split_whitespace();
            let Some(mount) = fields.next() else { continue };
            let Some(path) = fields.nth(3) else { continue };
            let folder = match OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK)
                .open(unescape(path))
            {
                Ok(dir) => dir,
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::PermissionDenied | io::ErrorKind::NotADirectory
                    ) =>
                {
                    continue;
                }
                Err(e) => return Err(e.into()),
            };
            if mount_id(&folder)? != mount || !flushed.insert(folder.metadata()?.dev()) {
                continue;
            }
            // SAFETY: folder owns this descriptor until syncfs returns.
            if unsafe { libc::syncfs(folder.as_raw_fd()) } != 0 {
                return Err(format!(
                    "Could not flush pending writes. {}",
                    io::Error::last_os_error()
                )
                .into());
            }
        }
        let stat = sys.join("stat");
        dest.before = counters(&stat);
        dest.stat = Some(stat);
        Ok(dest)
    }

    pub(super) fn changed(&self) -> bool {
        self.stat
            .as_ref()
            .is_some_and(|stat| self.before.is_none() || counters(stat) != self.before)
    }
}
