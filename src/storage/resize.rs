//! Compute the same bounds at scan time and immediately before each resize.
//! UDisks CanResize flags are different for mounted and unmounted filesystems.
use super::*;
const OFFLINE_SHRINK: u64 = 2;
const OFFLINE_GROW: u64 = 4;
const ONLINE_SHRINK: u64 = 8;
const ONLINE_GROW: u64 = 16;

fn modes(c: &Connection, kind: &str) -> u64 {
    if kind == "exfat" {
        return if [session::ENCRYPT, "/usr/bin/fsck.exfat"]
            .iter()
            .all(|p| std::path::Path::new(p).is_file())
        {
            OFFLINE_SHRINK | OFFLINE_GROW
        } else {
            0
        };
    }
    let query = |method: &str| {
        c.call_method(
            Some(SERVICE),
            "/org/freedesktop/UDisks2/Manager",
            Some("org.freedesktop.UDisks2.Manager"),
            method,
            &(kind,),
        )
    };
    if kind == "ntfs"
        && !["/usr/bin/ntfsinfo", "/usr/bin/ntfs-3g.probe"]
            .iter()
            .all(|path| std::path::Path::new(path).is_file())
    {
        return 0;
    }
    if kind == "ntfs"
        && !["CanCheck", "CanRepair"].iter().all(|method| {
            matches!(
                query(method).and_then(|m| m.body().deserialize::<(bool, String)>()),
                Ok((true, _))
            )
        })
    {
        return 0;
    }
    match query("CanResize").and_then(|m| m.body().deserialize::<(bool, u64, String)>()) {
        Ok((true, flags, _)) if kind == "xfs" && xfs_tools() => {
            flags | OFFLINE_SHRINK | OFFLINE_GROW
        }
        Ok((true, flags, _)) => flags,
        _ => 0,
    }
}

pub(super) fn xfs_tools() -> bool {
    [
        session::ENCRYPT,
        "/usr/bin/xfs_growfs",
        "/usr/bin/xfs_repair",
        "/usr/bin/xfs_db",
    ]
    .iter()
    .all(|path| std::path::Path::new(path).is_file())
}

// Keep the beginning fixed. Never count gaps behind another partition or
// beyond the usable end of the partition table.
fn bounds(d: &Json, v: &Json, flags: u64) -> Option<(u64, u64)> {
    if !matches!(s(d, "table"), "gpt" | "dos")
        || b(d, "ro")
        || b(d, "optical")
        || n(v, "number") == 0
        || !b(v, "filesystem")
        || b(v, "ro")
        || b(v, "system")
        || b(v, "encrypted")
        || b(v, "held")
        || b(v, "container")
        || b(v, "logical")
        || b(v, "active")
        || n(v, "offset") == 0
        || n(v, "size") == 0
        || v["id"] == d["id"]
        || b(v, "free")
    {
        return None;
    }
    let mounted = !s(v, "mount").is_empty();
    if b(v, "busy") != mounted {
        return None;
    }
    let available = if mounted {
        if b(d, "sleeping") || b(v, "mountReadOnly") {
            return None;
        }
        match v["available"].as_u64() {
            Some(bytes) => bytes,
            None => inventory::writable_space(v)?,
        }
    } else {
        0
    };
    let (shrink, grow) = if mounted {
        (ONLINE_SHRINK, ONLINE_GROW)
    } else {
        (OFFLINE_SHRINK, OFFLINE_GROW)
    };
    let parts = d["volumes"].as_array()?;
    let i = parts.iter().position(|item| item["key"] == v["key"])?;
    let start = n(v, "offset");
    let len = n(v, "size");
    let end = start.checked_add(len)?;
    // The editor and partition boundaries use whole MiB. Avoid silently
    // rounding unaligned partitions down when the dialog first opens.
    if !start.is_multiple_of(MIB) || !len.is_multiple_of(MIB) {
        return None;
    }
    let gap = parts
        .get(i + 1)
        .filter(|p| b(p, "free") && n(p, "offset") == end);
    let limit = n(d, "size").checked_sub(if s(d, "table") == "gpt" { MIB } else { 0 })?;
    if end > n(d, "size") {
        return None;
    }
    let mut max = len;
    if flags & grow != 0
        && let Some(g) = gap
    {
        max = n(g, "offset")
            .checked_add(n(g, "size"))?
            .min(limit)
            .min(parts.get(i + 2).map_or(limit, |p| n(p, "offset")))
            .checked_sub(start)?;
    }
    let floor = match s(v, "fs") {
        "ext2" | "ext3" | "ext4" => 16 * MIB,
        "ntfs" if !mounted => 32 * MIB,
        "exfat"
            if !mounted
                && len >= 32 * MIB
                && !s(v, "uuid").is_empty()
                && !s(d, "sequence").is_empty() =>
        {
            32 * MIB
        }
        "vfat" if s(v, "version") == "FAT32" => {
            max = max.min(n(d, "fat32Max"));
            (512 * MIB).max(n(d, "fat32Min"))
        }
        "btrfs" if mounted => {
            // Resizing a multi-device Btrfs volume needs explicit device selection.
            let uuid = s(v, "uuid");
            if uuid.len() != 36 || !uuid.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-') {
                return None;
            }
            let devices = fs::read_dir(format!("/sys/fs/btrfs/{uuid}/devices")).ok()?;
            if devices.count() != 1 {
                return None;
            }
            len.saturating_sub(available)
                .saturating_add(64 * MIB)
                .max(256 * MIB)
        }
        "xfs" if mounted => len,
        "xfs" if len >= 320 * MIB && !s(v, "uuid").is_empty() && !s(d, "sequence").is_empty() => {
            320 * MIB
        }
        _ => return None,
    };
    let min = if flags & shrink != 0 {
        floor.min(len)
    } else {
        len
    };
    let min = min.div_ceil(MIB);
    let max = max / MIB;
    if min > max || (min == max && min == len / MIB) {
        return None;
    }
    Some((min, max))
}

pub(super) fn annotate(c: &Connection, drives: &mut [Json]) {
    let mut cache = HashMap::new();
    for d in drives {
        let Some(parts) = d["volumes"].as_array() else {
            continue;
        };
        let ranges: Vec<_> = parts
            .iter()
            .map(|v| {
                let kind = s(v, "fs");
                if !matches!(
                    kind,
                    "ext2" | "ext3" | "ext4" | "vfat" | "exfat" | "ntfs" | "btrfs" | "xfs"
                ) {
                    return None;
                }
                let flags = *cache
                    .entry(kind.to_string())
                    .or_insert_with(|| modes(c, kind));
                bounds(d, v, flags)
            })
            .collect();
        for (i, range) in ranges.into_iter().enumerate() {
            if let Some((min, max)) = range {
                d["volumes"][i]["resize"] = json!({"min":min,"max":max});
            }
        }
    }
}

pub(super) fn validate(c: &Connection, d: &Json, v: &Json, len: u64) -> Result<()> {
    let (min, max) =
        bounds(d, v, modes(c, s(v, "fs"))).ok_or("Resize is unavailable for this partition.")?;
    if len == n(v, "size") || len < min * MIB || len > max * MIB {
        return Err("Choose a different size within the available space.".into());
    }
    Ok(())
}

// Re-probe the partition identity in the privileged helper on every invocation.
pub(super) fn helper(
    d: &Json,
    v: &Json,
    bytes: u64,
    target: u64,
    trial: bool,
    mode: &str,
) -> Result<()> {
    use std::io::Write;
    use std::process::{Command, Stdio};
    session::ensure()?;
    let req = json!({"dev":v["dev"],"uuid":v["uuid"],"fs":v["fs"],"sequence":d["sequence"],
                   "bytes":bytes,"targetBytes":target,"trial":trial});
    let mut command = Command::new("/usr/bin/pkexec");
    command.args(["--disable-internal-agent", session::ENCRYPT]);
    #[cfg(test)]
    if unsafe { libc::geteuid() } == 0 {
        command = Command::new(std::env::current_exe()?.with_file_name("drives-encrypt"));
    }
    let mut child = command
        .arg(mode)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let written = child
        .stdin
        .take()
        .unwrap()
        .write_all(&serde_json::to_vec(&req)?);
    let out = child.wait_with_output()?;
    if matches!(out.status.code(), Some(126 | 127)) {
        return Err("Authorization for the filesystem operation was cancelled or denied.".into());
    }
    written?;
    let result: Json = serde_json::from_slice(&out.stdout)?;
    if let Some(error) = result["error"].as_str() {
        return Err(error.into());
    }
    if !out.status.success() || !result["message"].is_string() {
        return Err("Unable to verify the filesystem.".into());
    }
    Ok(())
}

// UDisks can briefly drop both IdType and IdUUID while probing exFAT
// metadata. Only wait on the same idle partition with both fields absent.
// Never use an incomplete snapshot to authorize a write.
fn observed_size(drives: &[Json], d: &Json, v: &Json, len: u64) -> Result<Option<u64>> {
    let disk = drives
        .iter()
        .find(|item| {
            item["id"] == d["id"]
                && item["serial"] == d["serial"]
                && item["sequence"] == d["sequence"]
                && item["file"] == d["file"]
        })
        .ok_or(StaleTarget)?;
    let part = disk["volumes"]
        .as_array()
        .and_then(|parts| parts.iter().find(|p| p["key"] == v["key"]))
        .ok_or(StaleTarget)?;
    if [
        "dev", "offset", "partUuid", "partType", "flags", "mount", "held", "system", "ro",
    ]
    .iter()
    .any(|key| part[*key] != v[*key])
    {
        return Err(StaleTarget.into());
    }
    let size = n(part, "size");
    if size != n(v, "size") && size != len {
        return Err(StaleTarget.into());
    }
    if s(v, "fs") == "exfat"
        && !s(v, "uuid").is_empty()
        && part["fs"] == ""
        && part["uuid"] == ""
        && !b(part, "busy")
        && !b(part, "ro")
        && !b(part, "system")
    {
        return Ok(None);
    }
    if part["uuid"] != v["uuid"] || part["fs"] != v["fs"] {
        return Err(StaleTarget.into());
    }
    Ok(Some(size))
}

pub(super) fn revalidate(
    d: &Json,
    v: &Json,
    q: &Json,
    mut snapshot: impl FnMut() -> Result<Vec<Json>>,
) -> Result<()> {
    for attempt in 0..=20 {
        if attempt > 0 {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let drives = snapshot()?;
        if observed_size(&drives, d, v, n(v, "size"))?.is_some() {
            target(&drives, q)?;
            return Ok(());
        }
    }
    Err(StaleTarget.into())
}

pub(super) fn wait_partition(c: &Connection, d: &Json, v: &Json, len: u64) -> Result<()> {
    for _ in 0..30 {
        let drives = scan(&objects(c)?);
        if observed_size(&drives, d, v, len)? == Some(len) {
            return Ok(());
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    Err(
        "The new partition size could not be verified. Check the drive layout before continuing."
            .into(),
    )
}

// Use the native NTFS tools. Filesystem.Check alone accepts a pending
// chkdsk and even a hibernated Windows volume. Never pass --force.
pub(super) fn ntfs_ready(file: File) -> Result<()> {
    if ntfs_pending_check(file)? {
        return Err("NTFS needs a check. Run chkdsk /f in Windows and shut down Windows fully before resizing.".into());
    }
    Ok(())
}

pub(super) fn ntfs_pending_check(file: File) -> Result<bool> {
    use std::process::Command;
    #[cfg(not(test))]
    let mut command = {
        session::ensure()?;
        let mut cmd = Command::new("/usr/bin/pkexec");
        cmd.args([
            "--disable-internal-agent",
            "/usr/lib/flufflinux-drives/drives-ntfs-check",
        ]);
        cmd
    };
    // The privileged loop test runs with the freshly built helper.
    #[cfg(test)]
    let mut command = Command::new(std::env::current_exe()?.with_file_name("drives-ntfs-check"));
    ntfs_check_result(command.stdin(file).status()?.code())
}

fn ntfs_check_result(code: Option<i32>) -> Result<bool> {
    match code {
        Some(0) => Ok(false),
        // The helper distinguishes a scheduled check from an unclean unmount.
        // Both require a verified repair before resizing.
        Some(11 | 15) => Ok(true),
        Some(16) => Err("The NTFS partition is in use. Close any programs using it and try again.".into()),
        Some(14) => Err("Windows is hibernated. Resume Windows and shut it down fully before continuing.".into()),
        Some(10) => Err("NTFS needs a check. Run chkdsk /f in Windows and shut down Windows fully before continuing.".into()),
        Some(126) => Err("Authorization was cancelled.".into()),
        _ => Err("Unable to check NTFS. Check that Drives and ntfs-3g are installed.".into()),
    }
}

// Validate the primary and backup boot sectors at the requested boundary.
// The backup may contain the final copy of Windows boot code. Never write
// either sector directly or shorten a partition around a larger filesystem.
pub(super) fn ntfs_boot(file: &File, size: u64) -> Result<[u8; 8]> {
    use std::os::unix::fs::FileExt;
    let mut boot = [0; 512];
    file.read_exact_at(&mut boot, 0)?;
    let sector = u64::from(u16::from_le_bytes(boot[11..13].try_into()?));
    let sectors = u64::from_le_bytes(boot[40..48].try_into()?);
    if &boot[3..11] != b"NTFS    "
        || boot[510..] != [0x55, 0xaa]
        || !matches!(sector, 512 | 1024 | 2048 | 4096)
        || sectors == 0
        || sectors.checked_mul(sector).is_none_or(|bytes| bytes > size)
    {
        return Err("The NTFS filesystem does not fit the expected partition layout. Check it in Windows before resizing.".into());
    }
    let mut backup = [0; 512];
    file.read_exact_at(&mut backup, size - sector)?;
    if boot != backup {
        return Err(
            "The NTFS boot sectors do not match. Check the partition in Windows before resizing."
                .into(),
        );
    }
    Ok(boot[72..80].try_into()?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exfat_reprobe_requires_original_identity_and_layout() -> Result<()> {
        let v = json!({"key":"p","dev":"/dev/loop0p1","offset":MIB,"partUuid":"part",
                       "fs":"exfat","uuid":"6F77-F23F","size":960*MIB,"mount":"","held":false});
        let d = json!({"id":"loop0","token":"original","sequence":"156","volumes":[v]});
        let q =
            json!({"disk":"loop0","token":"original","key":"p","op":"resize","confirm":v["dev"]});
        let len = 640 * MIB;
        let mut missing = d.clone();
        missing["token"] = json!("probing");
        missing["volumes"][0]["fs"] = json!("");
        missing["volumes"][0]["uuid"] = json!("");
        let mut snapshots = [missing.clone(), d.clone()].into_iter();
        revalidate(&d, &v, &q, || Ok(vec![snapshots.next().unwrap()]))?;
        assert!(snapshots.next().is_none());

        let mut changed = d.clone();
        changed["token"] = json!("neighbor changed");
        let mut snapshots = [missing.clone(), changed].into_iter();
        assert!(
            revalidate(&d, &v, &q, || Ok(vec![snapshots.next().unwrap()]))
                .unwrap_err()
                .is::<StaleTarget>()
        );

        missing["volumes"][0]["size"] = json!(len);
        assert_eq!(observed_size(&[missing.clone()], &d, &v, len)?, None);
        for (field, value) in [
            ("uuid", json!("ABCD-4321")),
            ("fs", json!("ext4")),
            ("partUuid", json!("other")),
            ("mount", json!("/mnt/data")),
            ("held", json!(true)),
            ("size", json!(641 * MIB)),
            ("offset", json!(2 * MIB)),
            ("ro", json!(true)),
        ] {
            let mut wrong = missing.clone();
            wrong["volumes"][0][field] = value;
            assert!(observed_size(&[wrong], &d, &v, len).is_err(), "{field}");
        }
        missing["sequence"] = json!("157");
        assert!(observed_size(&[missing], &d, &v, len).is_err());
        Ok(())
    }

    #[test]
    fn ntfs_probe_only_allows_specific_repair_findings() {
        assert!(!ntfs_check_result(Some(0)).unwrap());
        for code in [11, 15] {
            assert!(ntfs_check_result(Some(code)).unwrap());
        }
        for code in [
            None,
            Some(1),
            Some(10),
            Some(13),
            Some(14),
            Some(16),
            Some(126),
        ] {
            assert!(ntfs_check_result(code).is_err());
        }
    }

    #[test]
    fn ntfs_rejects_inconsistent_or_truncated_boot_records() {
        use std::os::unix::fs::FileExt;
        let file = image_preview::memory_file().unwrap();
        let mut boot = [0; 512];
        boot[3..11].copy_from_slice(b"NTFS    ");
        boot[11..13].copy_from_slice(&512u16.to_le_bytes());
        boot[40..48].copy_from_slice(&2047u64.to_le_bytes());
        boot[510..].copy_from_slice(&[0x55, 0xaa]);
        file.write_all_at(&boot, 0).unwrap();
        assert!(ntfs_boot(&file, MIB).is_err());
        file.write_all_at(&boot, MIB - 512).unwrap();
        assert_eq!(ntfs_boot(&file, MIB).unwrap(), [0; 8]);
        file.write_all_at(&[1], MIB - 512 + 72).unwrap();
        assert!(ntfs_boot(&file, MIB).is_err());
        boot[40..48].copy_from_slice(&u64::MAX.to_le_bytes());
        file.write_all_at(&boot, 0).unwrap();
        file.write_all_at(&boot, MIB - 512).unwrap();
        assert!(ntfs_boot(&file, MIB).is_err());
    }

    #[test]
    fn ntfs_requires_an_offline_partition_and_supported_direction() {
        let mut v = json!({"key":"p","id":"p","number":1,"offset":MIB,"size":1024*MIB,
                           "fs":"ntfs","filesystem":true});
        let d = json!({"table":"gpt","size":2048*MIB,"volumes":[v,
            {"free":true,"offset":1025*MIB,"size":1022*MIB}]});
        assert_eq!(bounds(&d, &v, 0), None);
        assert_eq!(bounds(&d, &v, 6), Some((32, 2046)));
        v["busy"] = json!(true);
        v["mount"] = json!("/mnt/test");
        v["available"] = json!(100 * MIB);
        assert_eq!(bounds(&d, &v, 30), None);
    }

    #[test]
    fn adjacent_space_only() {
        let v = json!({"key":"p","id":"p","number":1,"offset":MIB,"size":1024*MIB,
                       "filesystem":true,"fs":"ext4"});
        let mut d = json!({"table":"gpt","size":2048*MIB,"volumes":[v,
            {"free":true,"offset":1025*MIB,"size":511*MIB},{"offset":1536*MIB}]});
        assert_eq!(bounds(&d, &v, 6), Some((16, 1535)));
        assert_eq!(bounds(&d, &v, 4), Some((1024, 1535)));
        assert_eq!(bounds(&d, &v, 0), None);
        for field in [
            "ro",
            "busy",
            "system",
            "container",
            "held",
            "logical",
            "encrypted",
            "free",
        ] {
            let mut part = v.clone();
            part[field] = json!(true);
            assert_eq!(bounds(&d, &part, 6), None, "{field}");
        }
        d["volumes"][1]["size"] = json!(2000 * MIB);
        assert_eq!(bounds(&d, &v, 6), Some((16, 1535)));
        d["volumes"][1]["offset"] = json!(1026 * MIB);
        assert_eq!(bounds(&d, &v, 6), Some((16, 1024)));
        assert_eq!(bounds(&d, &v, 4), None);
    }

    #[test]
    fn online_grow_only_and_unsupported_filesystems() {
        let mut v = json!({"key":"p","id":"p","number":1,"offset":MIB,"size":1024*MIB,
                           "fs":"xfs","filesystem":true,"mount":"/mnt/test","busy":true,"available":100*MIB});
        let mut d = json!({"table":"gpt","size":2048*MIB,"volumes":[v,
            {"free":true,"offset":1025*MIB,"size":1023*MIB}]});
        assert_eq!(bounds(&d, &v, 20), Some((1024, 2046)));
        assert_eq!(bounds(&d, &v, 6), None);
        v["mountReadOnly"] = json!(true);
        assert_eq!(bounds(&d, &v, 20), None);
        v["mountReadOnly"] = json!(false);
        v["fs"] = json!("exfat");
        assert_eq!(bounds(&d, &v, 16), None);
        v["mount"] = json!("");
        v["busy"] = json!(false);
        d["sequence"] = json!("77");
        v["uuid"] = json!("4142-4344");
        assert_eq!(bounds(&d, &v, 6), Some((32, 2046)));
        v["fs"] = json!("xfs");
        assert_eq!(bounds(&d, &v, 22), Some((320, 2046)));
        assert_eq!(bounds(&d, &v, 20), Some((1024, 2046)));
        v["fs"] = json!("ext4");
        d["ro"] = json!(true);
        assert_eq!(bounds(&d, &v, 22), None);
    }
}
