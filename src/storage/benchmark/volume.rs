use super::*;

fn same(a: &Json, b: &Json, keys: &[&str]) -> bool {
    keys.iter().all(|key| a[key] == b[key])
}

fn refresh(c: &Connection, disk: &Json) -> Result<Json> {
    scan(&objects(c)?)
        .into_iter()
        .find(|d| {
            same(
                d,
                disk,
                &[
                    "id", "dev", "sequence", "drive", "file", "size", "serial", "wwn", "table",
                    "ro",
                ],
            )
        })
        .ok_or_else(|| "The benchmark drive is no longer available.".into())
}

fn parts(disk: &Json) -> impl Iterator<Item = &Json> {
    disk["volumes"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|v| !b(v, "free"))
}

fn find<'a>(disk: &'a Json, part: &Json) -> Result<&'a Json> {
    parts(disk)
        .find(|v| {
            same(
                v,
                part,
                &[
                    "id", "dev", "size", "offset", "partUuid", "name", "number", "uuid", "fs",
                    "label", "partType", "ro",
                ],
            )
        })
        .ok_or_else(|| "The benchmark partition changed.".into())
}

pub(super) fn eligible(v: &Json) -> bool {
    !b(v, "ro")
        && !b(v, "container")
        && !b(v, "held")
        && !b(v, "swap")
        && !b(v, "encrypted")
        && !matches!(
            s(v, "partType").to_ascii_lowercase().as_str(),
            "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
                | "bc13c2ff-59e6-4262-a352-b275fd6f7172"
                | "0xef"
        )
        && !s(v, "mount").starts_with("/boot")
        && s(v, "mount") != "/efi"
}

// Let UDisks use a saved data mount, but never activate a system path,
// a bind mount or an ambiguous set of mount entries for a benchmark.
fn can_mount(v: &Json) -> bool {
    if !eligible(v) || !b(v, "filesystem") || b(v, "busy") || b(v, "system") {
        return false;
    }
    let entry = &v["fstab"];
    if entry.is_null() {
        return true;
    }
    let path = s(entry, "dir");
    !b(entry, "multiple")
        && ["/mnt/", "/media/", "/run/media/"].iter().any(|base| {
            path.strip_prefix(base)
                .is_some_and(|tail| tail.split('/').all(|part| !matches!(part, "" | "." | "..")))
        })
        && !s(entry, "options")
            .split(',')
            .any(|opt| matches!(opt.trim(), "ro" | "bind" | "rbind" | "remount" | "move"))
}

fn mount_id(path: &str, dev: &str) -> Option<u64> {
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_PATH | libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)
        .ok()?;
    on_device(&dir, dev)
}

struct Test<'a> {
    c: &'a Connection,
    disk: &'a Json,
    q: &'a Json,
    cancel: &'a AtomicBool,
    emit: &'a dyn Fn(Json),
}

impl Test<'_> {
    fn fresh(&self) -> Result<Json> {
        refresh(self.c, self.disk)
    }

    fn mounted(&self, part: &Json) -> Result<Option<Json>> {
        let disk = self.fresh()?;
        let v = find(&disk, part)?;
        if !can_mount(v) || v["fstab"] != part["fstab"] {
            return Ok(None);
        }
        (self.emit)(json!({"progress":0,"stage":"mount"}));
        let id = s(v, "id");
        let result = mount_filesystem(self.c, v, false);
        let reply = match result {
            Ok(reply) => reply,
            Err(zbus::Error::MethodError(name, _, _))
                if name.ends_with("NotAuthorizedDismissed") =>
            {
                return Ok(Some(json!({"cancelled":true})));
            }
            Err(_) => return Ok(None),
        };
        let path: String = reply.body().deserialize()?;
        let dev = s(v, "dev");
        let original = mount_id(&path, dev);
        let check_mount = || -> Result<Json> {
            let disk = self.fresh()?;
            let latest = find(&disk, part)?;
            if latest["mounts"] != json!([path])
                || b(latest, "system")
                || original.is_none()
                || mount_id(&path, dev) != original
            {
                return Err(
                    "The benchmark mount changed. Check the partition before unmounting it.".into(),
                );
            }
            Ok(latest.clone())
        };
        let result = (|| {
            let latest = check_mount()?;
            if self.cancel.load(Ordering::Acquire) {
                return Ok(Some(json!({"cancelled":true})));
            }
            let Some((file, dev)) = scratch(&latest, n(self.q, "rangeMiB")) else {
                return Ok(None);
            };
            run(
                file,
                n(&latest, "size"),
                self.q,
                self.cancel,
                self.emit,
                Some(dev),
            )
            .map(Some)
        })();
        // The anonymous file is closed even on cancellation or I/O failure.
        // Force only our own, still-identical mount. No mount FD is held here.
        check_mount()?;
        let mut opts = session::options();
        opts.insert("force", true.into());
        session::invoke(self.c, id, || {
            self.c.call_method(
                Some(SERVICE),
                id,
                Some("org.freedesktop.UDisks2.Filesystem"),
                "Unmount",
                &opts,
            )
        })?;
        result
    }

    fn temporary(&self, offset: u64, length: u64) -> Result<Option<Json>> {
        let disk = self.fresh()?;
        if disk["token"] != self.disk["token"]
            || free_offset(&disk, length) != Some(offset)
            || s(&disk, "sequence").is_empty()
        {
            return Err(StaleTarget.into());
        }
        let sys = PathBuf::from("/sys/class/block")
            .join(s(&disk, "dev").strip_prefix("/dev/").ok_or(StaleTarget)?);
        // Cross-check every kernel partition against the refreshed layout.
        // A missing UDisks object must never be mistaken for free space.
        let mut remaining: Vec<_> = parts(&disk).collect();
        for entry in fs::read_dir(sys)? {
            let entry = entry?;
            if entry.file_type()?.is_dir() && entry.path().join("partition").try_exists()? {
                let field = |name| -> Result<u64> {
                    Ok(fs::read_to_string(entry.path().join(name))?
                        .trim()
                        .parse()?)
                };
                let number = field("partition")?;
                let start = field("start")?.checked_mul(512).ok_or(StaleTarget)?;
                let size = field("size")?.checked_mul(512).ok_or(StaleTarget)?;
                let index = remaining
                    .iter()
                    .position(|v| {
                        n(v, "number") == number && n(v, "offset") == start && n(v, "size") == size
                    })
                    .ok_or(StaleTarget)?;
                remaining.swap_remove(index);
            }
        }
        if !remaining.is_empty() {
            return Err(StaleTarget.into());
        }
        if !std::path::Path::new("/usr/bin/mkfs.ext4").exists() {
            return Err("Creating a temporary partition requires e2fsprogs.".into());
        }
        let marker = format!(
            "Drives{}",
            &fs::read_to_string("/proc/sys/kernel/random/uuid")?[..8]
        );
        let name = if s(&disk, "table") == "gpt" {
            marker.as_str()
        } else {
            ""
        };
        let mut opts = session::options();
        opts.insert("take-ownership", true.into());
        opts.insert("label", marker.as_str().into());
        if self.cancel.load(Ordering::Acquire) {
            return Ok(Some(json!({"cancelled":true})));
        }
        (self.emit)(json!({"progress":0,"stage":"create"}));
        // Let UDisks format the partition it creates, never a path guessed
        // from a drive name or an inventory position.
        let created = session::invoke(self.c, s(&disk, "id"), || {
            self.c.call_method(
                Some(SERVICE),
                s(&disk, "id"),
                Some("org.freedesktop.UDisks2.PartitionTable"),
                "CreatePartitionAndFormat",
                &(offset, length, "", name, session::options(), "ext4", &opts),
            )
        });
        let reply = created.map_err(|e| {
            format!(
                "Could not prepare the temporary partition. Check {} for {marker}. {e}",
                s(&disk, "dev")
            )
        })?;
        let id: OwnedObjectPath = reply.body().deserialize()?;
        let after = self.fresh()?;
        let part = parts(&after)
            .find(|v| {
                s(v, "id") == id.as_str()
                    && s(v, "label") == marker
                    && s(v, "name") == name
                    && s(v, "fs") == "ext4"
                    && !s(v, "uuid").is_empty()
                    && n(v, "offset") == offset
                    && n(v, "size") == length
                    && !s(v, "partUuid").is_empty()
            })
            .ok_or_else(|| {
                format!("Unable to verify the temporary partition {marker}. Check the drive.")
            })?;
        let result = self.mounted(part);
        (self.emit)(json!({"progress":1,"stage":"cleanup"}));
        let remove = || -> Result<()> {
            let latest = self.fresh()?;
            let owned = find(&latest, part)?;
            if b(owned, "busy")
                || b(owned, "system")
                || !owned["fstab"].is_null()
                || !eligible(owned)
            {
                return Err("The temporary partition is in use.".into());
            }
            session::invoke(self.c, id.as_str(), || {
                self.c.call_method(
                    Some(SERVICE),
                    id.as_str(),
                    Some("org.freedesktop.UDisks2.Partition"),
                    "Delete",
                    &session::options(),
                )
            })?;
            Ok(())
        };
        remove().map_err(|e| {
            format!(
                "Could not remove temporary partition {marker} on {}. {e}",
                s(part, "dev")
            )
        })?;
        result?
            .map(Some)
            .ok_or_else(|| "Could not use the temporary filesystem.".into())
    }
}

fn free_offset(d: &Json, length: u64) -> Option<u64> {
    if !matches!(s(d, "table"), "gpt" | "dos")
        || !s(d, "fs").is_empty()
        || [
            "system",
            "ro",
            "busy",
            "held",
            "optical",
            "filesystem",
            "encrypted",
            "swap",
            "autoclear",
        ]
        .iter()
        .any(|k| b(d, k))
        || (s(d, "table") == "dos" && parts(d).count() >= 4)
    {
        return None;
    }
    let limit = n(d, "size").checked_sub(if s(d, "table") == "gpt" { MIB } else { 0 })?;
    let mut end = MIB;
    let mut chosen = None;
    for v in d["volumes"].as_array()? {
        let start = n(v, "offset");
        let size = n(v, "size");
        if start < end || size == 0 || b(v, "container") || b(v, "logical") {
            return None;
        }
        end = start.checked_add(size)?;
        if end > n(d, "size") {
            return None;
        }
        if b(v, "free")
            && !b(v, "ro")
            && start.is_multiple_of(MIB)
            && size >= length
            && start.checked_add(length)? <= limit
        {
            chosen.get_or_insert(start);
        }
    }
    chosen
}

pub(in crate::storage) fn automatic(
    c: &Connection,
    disk: &Json,
    q: &Json,
    cancel: &AtomicBool,
    emit: &dyn Fn(Json),
) -> Result<Option<Json>> {
    let mib = n(q, "rangeMiB");
    if !b(q, "whole")
        || !(16..=65536).contains(&mib)
        || !mib.is_power_of_two()
        || !(1..=9).contains(&n(q, "runs"))
        || !profile(q)
            .iter()
            .any(|case| matches!(s(q, "test"), "all") || s(q, "test") == case.name)
    {
        return Err("Invalid drive benchmark settings.".into());
    }
    if cancel.load(Ordering::Acquire) {
        return Ok(Some(json!({"cancelled":true})));
    }
    if let Some((file, dev)) = scratch(disk, mib) {
        return run(file, n(disk, "size"), q, cancel, emit, Some(dev)).map(Some);
    }
    let test = Test {
        c,
        disk,
        q,
        cancel,
        emit,
    };
    let mut candidates: Vec<_> = parts(disk)
        .filter(|v| can_mount(v) && n(v, "size") >= (mib + 64) * MIB)
        .collect();
    candidates.sort_by_key(|v| std::cmp::Reverse(n(v, "size")));
    for part in candidates {
        if cancel.load(Ordering::Acquire) {
            return Ok(Some(json!({"cancelled":true})));
        }
        if let Some(report) = test.mounted(part)? {
            return Ok(Some(report));
        }
    }
    let length = (mib + 128.max(mib / 8)) * MIB;
    if b(q, "temporary")
        && let Some(offset) = free_offset(disk, length)
    {
        return test.temporary(offset, length);
    }
    Ok(None)
}

#[test]
fn temporary_space_is_contiguous_and_unallocated() {
    let d =
        json!({"table":"gpt","size":202*MIB,"volumes":[{"free":true,"offset":MIB,"size":200*MIB}]});
    assert_eq!(free_offset(&d, 160 * MIB), Some(MIB));
    assert_eq!(free_offset(&d, 201 * MIB), None);
    for key in [
        "ro",
        "system",
        "busy",
        "held",
        "encrypted",
        "filesystem",
        "swap",
        "optical",
        "autoclear",
    ] {
        let mut unsafe_disk = d.clone();
        unsafe_disk[key] = json!(true);
        assert_eq!(free_offset(&unsafe_disk, 160 * MIB), None);
    }
    let mut disk = d;
    disk["volumes"] = json!([
        {"free":true,"offset":MIB,"size":20*MIB},
        {"offset":21*MIB,"size":20*MIB},
        {"free":true,"offset":41*MIB,"size":160*MIB}
    ]);
    assert_eq!(free_offset(&disk, 160 * MIB), Some(41 * MIB));
    assert_eq!(free_offset(&disk, 161 * MIB), None);
    disk["volumes"][1]["size"] = json!(21 * MIB);
    assert_eq!(free_offset(&disk, 160 * MIB), None);
}

#[test]
fn saved_data_mount_is_eligible() {
    let mut v = json!({"filesystem":true,"fstab":{"dir":"/mnt/qemu","options":"compress=zstd:3,noatime,nofail,x-flufflinux-drives"}});
    assert!(can_mount(&v));
    for key in ["busy", "system", "ro", "held", "swap", "encrypted"] {
        v[key] = json!(true);
        assert!(!can_mount(&v));
        v[key] = json!(false);
    }
    for entry in [
        json!({"multiple":true}),
        json!({"dir":"/"}),
        json!({"dir":"/mnt/../boot"}),
        json!({"dir":"/mnt/data","options":"defaults,ro"}),
    ] {
        v["fstab"] = entry;
        assert!(!can_mount(&v));
    }
}
