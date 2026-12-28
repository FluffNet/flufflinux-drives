//! Compute the same bounds at scan time and immediately before each resize.
//! UDisks CanResize flags are different for mounted and unmounted filesystems.
use super::*;
const OFFLINE_SHRINK: u64 = 2;
const OFFLINE_GROW: u64 = 4;
const ONLINE_SHRINK: u64 = 8;
const ONLINE_GROW: u64 = 16;

fn modes(c: &Connection, kind: &str) -> u64 {
    let query = || -> zbus::Result<(bool, u64, String)> {
        c.call_method(
            Some(SERVICE),
            "/org/freedesktop/UDisks2/Manager",
            Some("org.freedesktop.UDisks2.Manager"),
            "CanResize",
            &(kind,),
        )?
        .body()
        .deserialize()
    };
    match query() {
        Ok((true, flags, _)) => flags,
        _ => 0,
    }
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
                if !matches!(kind, "ext2" | "ext3" | "ext4" | "vfat" | "btrfs" | "xfs") {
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

pub(super) fn wait_partition(c: &Connection, d: &Json, v: &Json, len: u64) -> Result<()> {
    for _ in 0..30 {
        let drives = scan(&objects(c)?);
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
            "offset", "partUuid", "uuid", "fs", "mount", "held", "system", "ro",
        ]
        .iter()
        .any(|key| part[*key] != v[*key])
        {
            return Err(StaleTarget.into());
        }
        if n(part, "size") == len {
            return Ok(());
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    Err(
        "The new partition size could not be verified. Check the drive layout before continuing."
            .into(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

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
        v["fs"] = json!("ext4");
        d["ro"] = json!(true);
        assert_eq!(bounds(&d, &v, 22), None);
    }
}
