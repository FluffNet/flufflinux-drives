// One exclusive operation per physical device. Image inputs are shared so the
// same image can feed independent destinations. Never wait holding a subset.
use super::*;
use std::{
    collections::HashSet,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::Path,
    sync::{Arc, Mutex},
};

#[derive(Default)]
struct Resources {
    exclusive: HashSet<String>,
    shared: HashSet<String>,
}

impl Resources {
    fn conflicts(&self, other: &Self) -> bool {
        !self.exclusive.is_disjoint(&other.exclusive)
            || !self.exclusive.is_disjoint(&other.shared)
            || !self.shared.is_disjoint(&other.exclusive)
    }

    fn for_request(drives: &[Json], q: &Json) -> Result<Self> {
        let mut r = Self::default();
        let op = s(q, "op");
        if op == "benchmark" {
            r.exclusive.insert("benchmark".into());
        }
        if !matches!(op, "newImage" | "attach") {
            let (disk, _) = target(drives, q)?;
            let hardware = s(disk, "drive");
            if hardware.len() > 1 {
                r.exclusive.insert(hardware.to_owned());
            }
            let meta = fs::metadata(s(disk, "dev"))?;
            if !meta.file_type().is_block_device() {
                return Err(StaleTarget.into());
            }
            let mut devs = HashSet::from([transfer::live::number(meta.rdev())]);
            // Mounted multi-device filesystems can span several disks.
            for v in disk["volumes"].as_array().into_iter().flatten() {
                if s(v, "fs") == "btrfs" {
                    devs.insert(transfer::live::number(fs::metadata(s(v, "dev"))?.rdev()));
                }
            }
            transfer::live::include_btrfs_members(&mut devs)?;
            for dev in devs {
                block(&dev, &mut r.exclusive)?;
            }
        }
        if matches!(op, "restore" | "backup" | "newImage" | "attach") {
            let path = Path::new(s(q, "file"));
            let creating = matches!(op, "backup" | "newImage");
            let host = if creating {
                path.parent()
                    .filter(|p| !p.as_os_str().is_empty())
                    .unwrap_or(Path::new("."))
            } else {
                path
            };
            let shared = op == "restore" || (op == "attach" && b(q, "readOnly"));
            let mut keys = HashSet::new();
            let file = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_PATH)
                .open(host)?;
            if !creating {
                keys.insert(inode(&file.metadata()?));
            }
            for dev in transfer::live::hosts(&file)? {
                block(&dev, &mut keys)?;
            }
            if shared {
                if !keys.is_disjoint(&r.exclusive) {
                    return Err("Device is busy.".into());
                }
                r.shared.extend(keys);
            } else {
                r.exclusive.extend(keys);
            }
        }
        Ok(r)
    }
}

fn inode(m: &fs::Metadata) -> String {
    format!("file:{}:{}", m.dev(), m.ino())
}

// Resolve partition parents and all dm/RAID slaves, including devices that
// UDisks exposes without a Drive object. Loop aliases share their backing file.
fn block(dev: &str, keys: &mut HashSet<String>) -> Result<()> {
    let mut node = fs::canonicalize(Path::new("/sys/dev/block").join(dev))?;
    if node.join("partition").try_exists()? {
        node.pop();
    }
    if !keys.insert(node.to_string_lossy().into_owned()) {
        return Ok(());
    }
    for entry in fs::read_dir(node.join("slaves"))? {
        block(fs::read_to_string(entry?.path().join("dev"))?.trim(), keys)?;
    }
    let backing = node.join("loop/backing_file");
    if backing.try_exists()? {
        let path = fs::read_to_string(backing)?;
        if let Ok(meta) = fs::metadata(path.trim_end_matches('\n')) {
            keys.insert(inode(&meta));
        }
    }
    Ok(())
}

static ACTIVE: Mutex<Vec<Arc<Resources>>> = Mutex::new(Vec::new());
pub(super) struct Reservation(Arc<Resources>);

impl Reservation {
    fn acquire(resources: Resources) -> Result<Self> {
        let mut active = ACTIVE.lock().unwrap();
        if active.iter().any(|other| resources.conflicts(other)) {
            return Err("Device is busy.".into());
        }
        let r = Arc::new(resources);
        active.push(r.clone());
        Ok(Self(r))
    }

    pub(super) fn reserve(drives: &[Json], q: &Json) -> Result<Self> {
        Self::acquire(Resources::for_request(drives, q)?)
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        ACTIVE.lock().unwrap().retain(|r| !Arc::ptr_eq(r, &self.0));
    }
}

// Only requests that can edit shared boot configuration need this second
// lock. Re-read UDisks after waiting so plans never use a previous writer's
// snapshot. Plain image transfers and benchmarks never take this lock.
pub(super) static CONFIG: Mutex<()> = Mutex::new(());
pub(super) fn edits_config(data: &ManagedObjects, drives: &[Json], q: &Json) -> Result<bool> {
    let op = s(q, "op");
    Ok(match op {
        "fstab" | "crypttab" | "decrypt" | "label" => true,
        "create" => b(q, "autoMount") || s(q, "encryptionMode") == "tpm",
        "encrypt" => s(q, "encryptionMode") == "tpm" || target(drives, q)?.1["fstab"].is_object(),
        "format" | "initialize" | "delete" => {
            let (disk, v) = target(drives, q)?;
            s(q, "encryptionMode") == "tpm"
                || cleanup::Cleanup::plan(data, drives, disk, v, b(q, "whole")).changes_config()
        }
        _ => false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn simultaneous_jobs_share_input_and_exclude_conflicts() {
        use std::sync::Barrier;
        let gate = Barrier::new(17);
        let request = |name: String| Resources {
            exclusive: HashSet::from([name]),
            shared: HashSet::from(["source".into()]),
        };
        std::thread::scope(|scope| {
            for i in 0..16 {
                let gate = &gate;
                scope.spawn(move || {
                    let guard = Reservation::acquire(request(format!("target{i}")));
                    gate.wait();
                    gate.wait();
                    assert!(guard.is_ok());
                });
            }
            gate.wait();
            let blocked =
                (0..16).all(|i| Reservation::acquire(request(format!("target{i}"))).is_err());
            let writer = Reservation::acquire(Resources {
                exclusive: HashSet::from(["source".into()]),
                ..Default::default()
            });
            gate.wait();
            assert!(blocked && writer.is_err());
        });
        let _writer = Reservation::acquire(Resources {
            exclusive: HashSet::from(["source".into()]),
            ..Default::default()
        })
        .unwrap();
        assert!(Reservation::acquire(request("new".into())).is_err());
    }
}
