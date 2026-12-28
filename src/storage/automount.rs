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
    match s(q, "mountSource") {
        "mapper" if b(q, "encrypt") && s(q, "encryptionMode") != "tpm" => (),
        "uuid" => (),
        "label"
            if !s(q, "label").is_empty()
                && !s(q, "label").contains(char::is_control)
                && !conflicting_label(drives, "", &s(q, "label").trim().to_lowercase()) =>
        {
            ()
        }
        _ => return Err("Choose a unique label or use the filesystem UUID.".into()),
    }
    check_point(drives, gap, s(q, "mountPoint"))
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
    let dir = s(q, "mountPoint");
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
    } else if s(q, "mountSource") == "label"
        && fs["label"] == q["label"]
        && !conflicting_label(&drives, s(fs, "id"), &s(fs, "label").to_lowercase())
    {
        format!("LABEL={}", s(fs, "label"))
    } else {
        format!("UUID={}", s(fs, "uuid"))
    };
    let defaults = s(fs, "mountDefaults");
    let mut opts = "nosuid,nodev,nofail,x-gvfs-show,x-flufflinux-drives".to_owned();
    if !defaults.is_empty() {
        opts = format!("{defaults},{opts}")
    }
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
