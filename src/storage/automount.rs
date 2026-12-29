pub(super) mod collisions;
use super::*;
use std::collections::BTreeSet;

// Read directory entries only. Never traverse the mounted filesystems.
pub(super) fn reserved() -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for entry in fs::read_dir("/mnt").into_iter().flatten().flatten() {
        names.insert(entry.file_name().to_string_lossy().to_lowercase());
    }
    // Disconnected drives still reserve their configured mount points.
    for line in fs::read_to_string("/etc/fstab").unwrap_or_default().lines() {
        if !line.trim_start().starts_with('#')
            && let Some(dir) = line.split_whitespace().nth(1)
            && let Some(name) = dir.strip_prefix("/mnt/").and_then(|p| p.split('/').next())
        {
            names.insert(
                name.replace("\\040", " ")
                    .replace("\\134", "\\")
                    .to_lowercase(),
            );
        }
    }
    names
}

// Match the saved path and its original settings, never a list position.
// Validate edits against this entry only, including its existing custom path.
pub(super) fn select_entry(v: &Json, q: &Json) -> Result<Json> {
    let entries = v["fstab"]["entries"].as_array().ok_or(StaleTarget)?;
    let old = &q["mountEntry"];
    let dir = s(old, "dir");
    let mut matching = entries.iter().filter(|entry| s(entry, "dir") == dir);
    let saved = matching.next().ok_or(StaleTarget)?;
    if dir.is_empty() || saved != old || matching.next().is_some() {
        return Err(StaleTarget.into());
    }
    if entries
        .iter()
        .any(|entry| entry != saved && s(entry, "dir") == s(q, "label"))
    {
        return Err("That mount point is already in use. Choose another one.".into());
    }
    let mut selected = v.clone();
    selected["fstab"] = saved.clone();
    Ok(selected)
}

#[test]
fn mount_selection_is_bound_to_the_original_entry() {
    let first = json!({"source":"UUID=demo","dir":"/mnt/data","type":"auto","options":"noauto"});
    let second =
        json!({"source":"UUID=demo","dir":"/srv/archive","type":"ext4","options":"rw,nofail"});
    let mut v = json!({"fstab":{"multiple":true,"entries":[first,second]}});
    let mut q = json!({"mountEntry":second,"label":"/srv/archive"});
    for _ in 0..2 {
        let selected = select_entry(&v, &q).unwrap();
        assert_eq!(selected["fstab"], second);
        check_point(&[], &selected, "/srv/archive").unwrap();
        v["fstab"]["entries"].as_array_mut().unwrap().reverse();
    }
    q["label"] = json!("/mnt/data");
    assert!(select_entry(&v, &q).is_err());
    q["label"] = json!("/srv/archive");
    assert!(select_entry(&v, &json!({})).is_err());
    v["fstab"]["entries"][1]["options"] = json!("ro");
    assert!(select_entry(&v, &q).is_err());
    v["fstab"]["entries"] = json!([second, second]);
    assert!(select_entry(&v, &q).is_err());
}

fn conflicting_label(drives: &[Json], except: &str, name: &str) -> bool {
    drives
        .iter()
        .flat_map(|d| d["volumes"].as_array().into_iter().flatten())
        .any(|v| {
            s(v, "id") != except
                && !s(v, "label").is_empty()
                && s(v, "label").trim().to_lowercase() == name
        })
}

pub(super) fn check_point(drives: &[Json], v: &Json, path: &str) -> Result<()> {
    if path == s(&v["fstab"], "dir") && !path.is_empty() {
        return Ok(());
    }
    let name = path
        .strip_prefix("/mnt/")
        .ok_or("Choose a mount point under /mnt.")?;
    if matches!(name, "" | "." | "..")
        || name.contains('/')
        || name.contains(char::is_control)
        || name.len() > 255
    {
        return Err("Choose a valid mount point under /mnt.".into());
    }
    let name = name.to_lowercase();
    if reserved().contains(&name) || conflicting_label(drives, s(v, "id"), &name) {
        return Err("That mount point is already in use. Choose another one.".into());
    }
    Ok(())
}

fn preferred_source(drives: &[Json], v: &Json, label: &str) -> Result<String> {
    if collisions::duplicate(drives, v, label) {
        return collisions::uuid_source(drives, v);
    }
    if !label.trim().is_empty() && !label.contains(char::is_control) {
        Ok(format!("LABEL={label}"))
    } else if !s(v, "modelSource").is_empty() {
        Ok(s(v, "modelSource").to_owned())
    } else if !s(v, "uuid").is_empty() {
        Ok(format!("UUID={}", s(v, "uuid")))
    } else {
        Err("Choose a unique label for this partition before updating auto mount.".into())
    }
}

fn gpt_source(source: &str) -> bool {
    source.starts_with("PARTLABEL=") || source.starts_with("/dev/disk/by-partlabel/")
}

fn label_source(source: &str) -> bool {
    source.starts_with("LABEL=") || source.starts_with("/dev/disk/by-label/") || gpt_source(source)
}

// Both label symlinks can disappear during a rename. Use the same filesystem
// identifier as a newly configured mount once the two names are in sync.
// Never redirect a saved mount to another filesystem with the same label.
fn rename_source(drives: &[Json], v: &Json, label: &str) -> Result<String> {
    let source = s(&v["fstab"], "source");
    if !label_source(source) {
        if collisions::duplicate(drives, v, label) && source.starts_with("/dev/disk/by-id/") {
            return collisions::uuid_source(drives, v);
        }
        return Ok(source.to_owned());
    }
    preferred_source(drives, v, label)
}

#[test]
fn prefer_mount_label_then_model_then_uuid() {
    let drives = [json!({"volumes":[{"id":"other","label":"Work"}]})];
    let mut fs =
        json!({"id":"v","uuid":"abc","modelSource":"/dev/disk/by-id/ata-Example_123-part1"});
    assert_eq!(
        preferred_source(&drives, &fs, "Archive").unwrap(),
        "LABEL=Archive"
    );
    assert_eq!(preferred_source(&drives, &fs, "work").unwrap(), "UUID=abc");
    for label in ["", "  ", "Data\nFiles"] {
        assert_eq!(
            preferred_source(&drives, &fs, label).unwrap(),
            fs["modelSource"]
        );
    }
    fs["modelSource"] = Json::Null;
    assert_eq!(preferred_source(&drives, &fs, "").unwrap(), "UUID=abc");
}

#[test]
fn label_identifiers_follow_renames() {
    let others = [json!({"volumes":[{"id":"other","label":"Photos"}]})];
    for source in [
        "LABEL=Old",
        "/dev/disk/by-label/Old",
        "/dev/disk/by-partlabel/Old",
        "PARTLABEL=Old",
        "UUID=abc",
        "PARTUUID=123",
        "/dev/mapper/secure",
    ] {
        let v = json!({"id":"target","uuid":"abc","fstab":{"source":source}});
        let by_label = source.contains("label") || source.ends_with("=Old");
        for label in ["", "photos", "Work גיבוי"] {
            let expected = if !by_label {
                source
            } else if label == "Work גיבוי" {
                "LABEL=Work גיבוי"
            } else {
                "UUID=abc"
            };
            assert_eq!(rename_source(&others, &v, label).unwrap(), expected);
        }
    }
}

fn renamed_volume<'a>(drives: &'a [Json], v: &Json) -> Result<&'a Json> {
    drives
        .iter()
        .flat_map(|d| d["volumes"].as_array().into_iter().flatten())
        .find(|p| {
            [
                "id", "sequence", "dev", "uuid", "partUuid", "backing", "fs", "size", "offset",
            ]
            .iter()
            .all(|k| p[k] == v[k])
                && !b(p, "system")
                && !b(p, "ro")
        })
        .ok_or_else(|| StaleTarget.into())
}

// A cleartext filesystem has its own UDisks object. Only follow the
// verified two-way LUKS mapping back to the partition shown in the dialog.
fn named_partition<'a>(drives: &'a [Json], v: &Json, q: &Json) -> Result<Option<&'a Json>> {
    for disk in drives.iter().filter(|d| s(d, "table") == "gpt") {
        for part in disk["volumes"].as_array().into_iter().flatten() {
            if n(part, "number") == 0 {
                continue;
            }
            if part["id"] != v["id"] {
                if part["id"] != v["backing"]
                    || part["cleartextId"] != v["id"]
                    || !b(part, "encrypted")
                {
                    continue;
                }
                if q["backingToken"] != disk["token"] {
                    return Err(StaleTarget.into());
                }
            }
            if s(part, "name").trim().is_empty() {
                return Ok(None);
            }
            if b(part, "system") || b(part, "ro") || b(disk, "ro") {
                return Err(StaleTarget.into());
            }
            if s(q, "label").encode_utf16().count() > 36 {
                return Err("The GPT partition label is too long. Use a shorter name.".into());
            }
            // A duplicate GPT name could redirect another partition's
            // by-partlabel link even when its filesystem has no label.
            let next = s(q, "label");
            if !next.is_empty()
                && next != s(part, "name")
                && drives
                    .iter()
                    .filter(|d| s(d, "table") == "gpt")
                    .flat_map(|d| d["volumes"].as_array().into_iter().flatten())
                    .any(|other| {
                        other["id"] != part["id"]
                            && s(other, "name").eq_ignore_ascii_case(next)
                            && collisions::entries(other).any(|e| gpt_source(s(e, "source")))
                    })
            {
                return Err(
                    "Another partition uses this GPT label for mounting. Choose a different name."
                        .into(),
                );
            }
            return Ok(Some(part));
        }
    }
    Ok(None)
}

#[test]
fn gpt_rename_protects_existing_mount_sources() {
    let v = json!({"id":"v","number":1,"name":"Work"});
    let mut drives = [json!({"table":"gpt","volumes":[v,{"id":"w","number":2,"name":"Data"}]})];
    let q = json!({"label":"Data"});
    for (source, allowed) in [
        ("/dev/disk/by-partlabel/Data", false),
        ("PARTLABEL=Data", false),
        ("UUID=123", true),
    ] {
        drives[0]["volumes"][1]["fstab"] = json!({"entries":[{"source":source}]});
        assert_eq!(named_partition(&drives, &v, &q).is_ok(), allowed);
    }
    drives[0]["volumes"][0]["name"] = json!("");
    assert!(named_partition(&drives, &v, &q).unwrap().is_none());
}

fn set_name(c: &Connection, part: &Json, name: &str) -> Result<()> {
    let id = s(part, "id");
    session::invoke(c, id, || {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Partition"),
            "SetName",
            &(name, session::options()),
        )
    })?;
    Ok(())
}

pub(super) fn relabel(
    c: &Connection,
    data: &ManagedObjects,
    drives: &[Json],
    disk: &Json,
    v: &Json,
    q: &Json,
    set: impl Fn(&str) -> Result<()>,
) -> Result<()> {
    let label = s(q, "label");
    let saved = &v["fstab"];
    if b(v, "ambiguousMount") {
        return Err("Resolve the duplicate mount entries before renaming this partition.".into());
    }
    let part = named_partition(drives, v, q)?;
    if b(saved, "multiple")
        && !saved["entries"].as_array().is_some_and(|entries| {
            !entries.is_empty()
                && entries.iter().all(|entry| {
                    let source = s(entry, "source");
                    !source.is_empty() && !label_source(source)
                })
        })
    {
        return Err(
            "Change label-based mount entries to use the UUID before renaming this filesystem."
                .into(),
        );
    }
    let dir = s(q, "mountPoint");
    let previous = s(saved, "dir");
    if !saved.is_null() && !b(saved, "multiple") && dir != previous {
        if !b(v, "filesystem")
            || !previous
                .strip_prefix("/mnt/")
                .is_some_and(|p| !p.is_empty() && !p.contains('/'))
        {
            return Err("Keep the existing custom mount point.".into());
        }
        check_point(drives, v, dir)?;
    }
    let id = s(v, "id");
    // Capture the full configuration before changing either lookup name.
    let old = if !saved.is_null()
        && !b(saved, "multiple")
        && (dir != previous || rename_source(drives, v, label)? != s(saved, "source"))
    {
        Some(
            config(properties(data, id, "Block"))
                .into_iter()
                .find(|entry| entry.0 == "fstab" && inventory::mount_entry(&entry.1) == *saved)
                .ok_or(StaleTarget)?,
        )
    } else {
        None
    };
    collisions::protect(c, data, drives, disk, Some(v), label)?;
    set(label)?;
    if part.is_none() && old.is_none() {
        return Ok(());
    }
    let mut changed_name = None;
    let update = (|| -> Result<()> {
        let fresh = scan(&objects(c)?);
        let current = renamed_volume(&fresh, v)?;
        let actual = s(current, "label");
        if !actual.eq_ignore_ascii_case(label) {
            return Err("The filesystem did not report the requested label.".into());
        }
        if let Some(part) = part {
            let live = renamed_volume(&fresh, part)?;
            if live["name"] != part["name"] || live["cleartextId"] != part["cleartextId"] {
                return Err(StaleTarget.into());
            }
            if s(part, "name") != actual {
                set_name(c, part, actual)?;
                changed_name = Some(actual.to_owned());
                let after = scan(&objects(c)?);
                if s(renamed_volume(&after, part)?, "name") != actual
                    || s(renamed_volume(&after, v)?, "label") != actual
                {
                    return Err("The partition did not report the requested labels.".into());
                }
            }
        }
        let Some(old) = old else {
            return Ok(());
        };
        if dir != previous {
            check_point(&fresh, v, dir)?;
        }
        let mut fields = old.1.clone();
        let next = rename_source(&fresh, v, actual)?;
        put_field(&mut fields, "fsname", &next)?;
        put_field(
            &mut fields,
            "opts",
            &collisions::options(s(saved, "options"), &next, v),
        )?;
        put_field(&mut fields, "dir", dir)?;
        // UDisks matches the complete original entry and replaces it in one
        // operation. Preserve mount flags, parent tracking, dump and fsck order.
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "UpdateConfigurationItem",
            &(old, ("fstab", fields), Options::new()),
        )?;
        Ok(())
    })();
    if let Err(err) = update {
        // Restore the two independent original values, but never overwrite
        // a later edit or a replacement device if authorization was delayed.
        let fresh = scan(&objects(c)?);
        if let Ok(current) = renamed_volume(&fresh, v)
            && s(current, "label").eq_ignore_ascii_case(label)
            && (current["fstab"].is_null() || current["fstab"] == *saved)
        {
            let restored = match (part, changed_name) {
                (Some(p), Some(expected)) => renamed_volume(&fresh, p).is_ok_and(|live| {
                    s(live, "name") == expected
                        && live["cleartextId"] == p["cleartextId"]
                        && set_name(c, p, s(p, "name")).is_ok()
                }),
                _ => true,
            };
            if restored && set(s(v, "label")).is_ok() {
                return Err(format!(
                    "Could not complete the rename. The original labels were restored. {err}"
                )
                .into());
            }
        }
        return Err(format!(
            "Check the partition labels and mount settings. The rename was incomplete. {err}"
        )
        .into());
    }
    Ok(())
}

pub(super) fn validate_flags(flags: &str) -> Result<()> {
    if flags
        .split(',')
        .any(|o| o.is_empty() || o.contains(char::is_whitespace) || o.contains(char::is_control))
    {
        return Err("Separate mount flags with commas and no spaces.".into());
    }
    Ok(())
}

pub(super) fn check_create(drives: &[Json], disk: &Json, gap: &Json, q: &Json) -> Result<()> {
    if !matches!(s(q, "kind"), "ext4" | "btrfs")
        || b(disk, "removable")
        || b(disk, "optical")
        || matches!(s(disk, "mediaType"), "usb" | "usb_hdd" | "sd" | "removable")
        || matches!(s(disk, "bus"), "usb" | "firewire" | "thunderbolt")
    {
        return Err(
            "Auto mount during creation requires an internal ext4 or BTRFS partition.".into(),
        );
    }
    if q.get("mountFlags").is_some() {
        let flags = s(q, "mountFlags");
        validate_flags(flags)?;
        if flags.split(',').any(|o| {
            o == "noauto"
                || o.starts_with("X-flufflinux-drives.")
                || o == "x-flufflinux-drives"
                || o.starts_with("x-udisks-")
        }) {
            return Err(
                "Use Auto mount to control startup mounting and leave internal flags to Drives."
                    .into(),
            );
        }
    }
    match s(q, "mountSource") {
        "mapper" if b(q, "encrypt") && s(q, "encryptionMode") != "tpm" => (),
        "auto" | "uuid" => (),
        "label"
            if !s(q, "label").is_empty()
                && !s(q, "label").contains(char::is_control)
                && !conflicting_label(drives, "", &s(q, "label").trim().to_lowercase()) => {}
        _ => return Err("Choose a unique label or use the filesystem UUID.".into()),
    }
    // With no label or model, the UUID is available only after formatting.
    if s(q, "mountPoint").is_empty() && matches!(s(q, "mountSource"), "auto" | "mapper") {
        return Ok(());
    }
    check_point(drives, gap, s(q, "mountPoint"))
}

pub(super) fn default_flags(filesystem_flags: &str) -> String {
    [filesystem_flags, "nosuid", "nodev", "nofail", "x-gvfs-show"]
        .into_iter()
        .filter(|o| !o.is_empty())
        .collect::<Vec<_>>()
        .join(",")
}

fn creation_options(fs: &Json, source: &str, by_manufacturer: bool, flags: Option<&str>) -> String {
    let mut opts = flags
        .map(str::to_owned)
        .unwrap_or_else(|| default_flags(s(fs, "mountDefaults")));
    opts.push_str(",x-flufflinux-drives");
    // Model and manufacturer use the same by-id link. Only remember the
    // display choice when that link is the actual source after formatting.
    if by_manufacturer && !source.is_empty() && source == s(fs, "modelSource") {
        opts.push_str(",X-flufflinux-drives.manufacturer");
    }
    opts
}

#[test]
fn editable_creation_flags() {
    let disk = json!({});
    let gap = json!({});
    let fs = json!({"mountDefaults": BTRFS_HDD_MOUNT});
    let mut request = json!({"kind":"btrfs","mountSource":"auto"});
    for flags in [
        "defaults",
        "compress=zstd:1,noatime,nossd,nofail",
        "nosuid,nodev,noexec",
    ] {
        request["mountFlags"] = json!(flags);
        check_create(&[], &disk, &gap, &request).unwrap();
        assert_eq!(
            creation_options(&fs, "UUID=test", false, Some(flags)),
            format!("{flags},x-flufflinux-drives")
        );
    }
    for flags in [
        "",
        "rw,,noexec",
        "nosuid, nodev",
        "noauto",
        "rw,\nnoexec",
        "X-flufflinux-drives.uuid=bad",
        "x-flufflinux-drives",
    ] {
        request["mountFlags"] = json!(flags);
        assert!(check_create(&[], &disk, &gap, &request).is_err());
    }
}

#[test]
fn hardware_naming_only_marks_the_selected_by_id_source() {
    let link = "/dev/disk/by-id/ata-Example_123-part1";
    let fs = json!({"modelSource":link,"mountDefaults":"compress=zstd:3,noatime,nossd"});
    let marker = "X-flufflinux-drives.manufacturer";
    for (source, by_maker, marked) in [
        (link, true, true),
        (link, false, false),
        ("LABEL=Work", true, false),
        ("UUID=abc", true, false),
        ("/dev/mapper/luks-test", true, false),
    ] {
        let options = creation_options(&fs, source, by_maker, None);
        assert!(options.starts_with("compress=zstd:3,noatime,nossd,"));
        assert_eq!(options.split(',').any(|opt| opt == marker), marked);
    }
}

// Configure the newly created filesystem independently of the format request.
// Declining the system configuration prompt must never retry partition creation.
pub(super) fn finish(
    c: &Connection,
    original: &Json,
    gap: &Json,
    created: &str,
    q: &Json,
) -> Result<()> {
    let data = objects(c)?;
    let drives = scan(&data);
    let disk = drives
        .iter()
        .find(|d| {
            ["id", "sequence", "serial", "mediaDetected", "file"]
                .iter()
                .all(|key| d[key] == original[key])
        })
        .ok_or(StaleTarget)?;
    let part = disk["volumes"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|p| s(p, "id") == created && p["offset"] == gap["offset"])
        .ok_or(StaleTarget)?;
    let fs = if b(q, "encrypt") {
        &encryption::mapping(&drives, part).ok_or(StaleTarget)?["volumes"][0]
    } else {
        part
    };
    if fs["fs"] != q["kind"]
        || !b(fs, "filesystem")
        || s(fs, "uuid").is_empty()
        || !fs["fstab"].is_null()
        || b(fs, "system")
        || b(fs, "ro")
    {
        return Err(StaleTarget.into());
    }
    let uuid_dir;
    let dir = if s(q, "mountPoint").is_empty() {
        uuid_dir = format!("/mnt/{}", s(fs, "uuid"));
        uuid_dir.as_str()
    } else {
        s(q, "mountPoint")
    };
    check_point(&drives, fs, dir)?;
    let password = b(q, "encrypt") && s(q, "encryptionMode") != "tpm";
    let uuid = s(part, "uuid");
    let name = format!("luks-{uuid}");
    let source = if password {
        // Using the mapped device pulls in its noauto crypttab unit only
        // when the mount is requested. No password is written to disk.
        if uuid.len() != 36 || !uuid.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-') {
            return Err(StaleTarget.into());
        }
        format!("/dev/mapper/{name}")
    } else if s(q, "mountSource") == "auto" {
        preferred_source(&drives, fs, s(fs, "label"))?
    } else if s(q, "mountSource") == "label"
        && fs["label"] == q["label"]
        && !conflicting_label(&drives, s(fs, "id"), &s(fs, "label").to_lowercase())
    {
        format!("LABEL={}", s(fs, "label"))
    } else {
        format!("UUID={}", s(fs, "uuid"))
    };
    let opts = collisions::options(
        &creation_options(
            fs,
            &source,
            b(q, "mountByManufacturer"),
            q["mountFlags"].as_str(),
        ),
        &source,
        fs,
    );
    let bytes = |v: &str| Value::from(format!("{v}\0").into_bytes());
    let add = |id: &str, kind: &str, fields: Options| {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "AddConfigurationItem",
            &((kind, fields), Options::new()),
        )
    };
    if password {
        add(
            created,
            "crypttab",
            Options::from([
                ("device", bytes(&format!("UUID={uuid}"))),
                ("name", bytes(&name)),
                ("passphrase-path", bytes("")),
                ("passphrase-contents", bytes("")),
                ("options", bytes("luks,noauto,nofail")),
            ]),
        )?;
    }
    add(
        s(fs, "id"),
        "fstab",
        Options::from([
            ("fsname", bytes(&source)),
            ("dir", bytes(dir)),
            ("type", bytes("auto")),
            ("opts", bytes(&opts)),
            ("freq", 0i32.into()),
            ("passno", 0i32.into()),
            ("track-parents", true.into()),
        ]),
    )?;
    let latest = scan(&objects(c)?);
    let current = latest
        .iter()
        .flat_map(|d| d["volumes"].as_array().into_iter().flatten())
        .find(|p| p["id"] == fs["id"] && p["uuid"] == fs["uuid"] && s(&p["fstab"], "dir") == dir)
        .ok_or("Mount settings were saved. Refresh the partition before mounting it.")?;
    if s(current, "mount").is_empty() {
        let result = mount_partition(c, current)?;
        if !result["message"].is_string() {
            return Err("Mount settings were saved but the partition could not be mounted.".into());
        }
    }
    Ok(())
}
