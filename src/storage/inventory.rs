use super::*;
use std::hash::{Hash, Hasher};
use std::path::Path;

pub(super) fn properties<'a>(
    data: &'a ManagedObjects,
    path: &str,
    interface: &str,
) -> Option<&'a Props> {
    data.get(&zbus::zvariant::ObjectPath::try_from(path).ok()?)?
        .get(format!("{SERVICE}.{interface}").as_str())
}
pub(super) fn get<T: TryFrom<OwnedValue> + Default>(p: Option<&Props>, key: &str) -> T {
    p.and_then(|x| x.get(key))
        .and_then(|v| v.try_clone().ok())
        .and_then(|v| v.try_into().ok())
        .unwrap_or_default()
}
fn path(p: Option<&Props>, key: &str) -> String {
    p.and_then(|x| x.get(key))
        .and_then(|v| <&zbus::zvariant::ObjectPath>::try_from(v).ok())
        .map(|p| p.to_string())
        .unwrap_or_default()
}
fn bytes(v: Vec<u8>) -> String {
    String::from_utf8_lossy(&v)
        .trim_end_matches('\0')
        .to_string()
}
pub(super) fn byte_string(p: Option<&Props>, key: &str) -> String {
    bytes(get(p, key))
}
pub(super) fn config(p: Option<&Props>) -> Vec<(String, Props)> {
    get(p, "Configuration")
}
fn available(mount: &str) -> Option<u64> {
    let c = std::ffi::CString::new(mount).ok()?;
    let mut st = std::mem::MaybeUninit::uninit();
    // SAFETY: statvfs initializes the output structure on success.
    if unsafe { libc::statvfs(c.as_ptr(), st.as_mut_ptr()) } != 0 {
        return None;
    }
    let st = unsafe { st.assume_init() };
    Some(st.f_bavail.saturating_mul(st.f_frsize))
}

// Keep the installer's classification order. A USB disk still uses its USB icon.
fn media_type(dev: &str, bus: &str, media: &str, removable: bool, rotation: i32) -> &'static str {
    if dev.starts_with("/dev/mmcblk")
        || matches!(
            media,
            "flash_sd" | "flash_sdhc" | "flash_sdxc" | "flash_mmc"
        )
    {
        return if media.starts_with("flash_sd") {
            "sd"
        } else {
            "mmc"
        };
    }
    if bus == "usb" {
        return if rotation > 0 { "usb_hdd" } else { "usb" };
    }
    if removable {
        return "removable";
    }
    if dev.starts_with("/dev/nvme") || bus == "nvme" || rotation == 0 {
        "ssd"
    } else {
        "hdd"
    }
}

fn physical_media(drive: Option<&Props>, dev: &str) -> &'static str {
    let mut media = get::<String>(drive, "Media");
    let sys = Path::new("/sys/class/block").join(dev.trim_start_matches("/dev/"));
    if dev.starts_with("/dev/mmcblk")
        && let Ok(card) = fs::read_to_string(sys.join("device/type"))
    {
        media = if card.trim() == "SD" {
            "flash_sd"
        } else {
            "flash_mmc"
        }
        .into();
    }
    // Use the same rotational flag as fluffinstall's lsblk ROTA column.
    let rotation = fs::read_to_string(sys.join("queue/rotational"))
        .map(|v| i32::from(v.trim() != "0"))
        .unwrap_or_else(|_| i32::from(get::<i32>(drive, "RotationRate") != 0));
    let removable = fs::read_to_string(sys.join("removable"))
        .map(|v| v.trim() == "1")
        .unwrap_or_else(|_| get::<bool>(drive, "Removable"));
    media_type(
        dev,
        &get::<String>(drive, "ConnectionBus"),
        &media,
        removable,
        rotation,
    )
}

fn volume(data: &ManagedObjects, id: &str) -> Json {
    let p = |i: &str| properties(data, id, i);
    let block = p("Block");
    let part = p("Partition");
    let dev = byte_string(block, "Device");
    let mounts: Vec<_> = get::<Vec<Vec<u8>>>(p("Filesystem"), "MountPoints")
        .into_iter()
        .map(bytes)
        .collect();
    let mount = mounts.first().cloned().unwrap_or_default();
    let system = mounts.iter().any(|m| {
        m == "/"
            || [
                "/boot", "/home", "/usr", "/var", "/etc", "/opt", "/root", "/tmp",
            ]
            .iter()
            .any(|&x| m == x || m.starts_with(&format!("{x}/")))
    });
    let active = get::<bool>(p("Swapspace"), "Active");
    let sys = Path::new("/sys/class/block").join(dev.trim_start_matches("/dev/"));
    let held = fs::read_dir(sys.join("holders"))
        .map(|mut dir| dir.next().is_some())
        .unwrap_or(true);
    let unlocked = path(p("Encrypted"), "CleartextDevice").len() > 1;
    let mut v = json!({
        "id":id,"dev":dev,"display":byte_string(block,"PreferredDevice"),
        "size":get::<u64>(block,"Size"),"ro":get::<bool>(block,"ReadOnly"),
        "label":get::<String>(block,"IdLabel"),"uuid":get::<String>(block,"IdUUID"),
        "fs":get::<String>(block,"IdType"),"version":get::<String>(block,"IdVersion"),
        "mount":mount,"mounts":mounts,"available":if mount.is_empty(){None}else{available(&mount)},
        "busy":!mount.is_empty()||active||held||unlocked,"system":system,"held":held,
        "swap":p("Swapspace").is_some(),"active":active,"filesystem":p("Filesystem").is_some(),
        "encrypted":p("Encrypted").is_some(),"unlocked":unlocked,
        "number":get::<u32>(part,"Number"),"offset":get::<u64>(part,"Offset"),
        "name":get::<String>(part,"Name"),"partType":get::<String>(part,"Type"),
        "partUuid":get::<String>(part,"UUID"),"flags":get::<u64>(part,"Flags").to_string(),
        "container":get::<bool>(part,"IsContainer"),"logical":get::<bool>(part,"IsContained"),
        "backing":path(block,"CryptoBackingDevice"),"sequence":fs::read_to_string(sys.join("diskseq")).unwrap_or_default().trim(),
        "sector":fs::read_to_string(sys.join("queue/logical_block_size")).unwrap_or_default().trim(),
    });
    for (kind, props) in config(block) {
        if kind == "fstab" || kind == "crypttab" {
            v[&kind] = json!({"dir":byte_string(Some(&props),"dir"),"name":byte_string(Some(&props),"name"),
                "options":byte_string(Some(&props),if kind=="fstab"{"opts"}else{"options"}),
                "keyfile":!byte_string(Some(&props),"passphrase-path").is_empty()});
        }
    }
    v
}

fn layout(parts: Vec<Json>, size: u64, table: &str, id: &str, ro: bool) -> Vec<Json> {
    let mut result = vec![];
    let mut start = MIB;
    let gap = |start: u64, end: u64, out: &mut Vec<Json>| {
        let left = start.div_ceil(MIB) * MIB;
        let len = end.saturating_sub(left) / MIB * MIB;
        if len >= MIB && matches!(table, "gpt" | "dos") {
            out.push(json!({"id":id,"key":format!("{id}@{left}"),"free":true,"offset":left,"size":len,"ro":ro}));
        }
    };
    for mut v in parts {
        let offset = n(&v, "offset");
        gap(start, offset, &mut result);
        start = start.max(offset.saturating_add(n(&v, "size")));
        v["key"] = v["id"].clone();
        result.push(v);
    }
    gap(
        start,
        size.saturating_sub(if table == "gpt" { MIB } else { 0 }),
        &mut result,
    );
    result
}

pub(super) fn scan(data: &ManagedObjects) -> Vec<Json> {
    let mut out = vec![];
    let ids: Vec<_> = data
        .keys()
        .map(|p| p.as_str())
        .filter(|p| properties(data, p, "Block").is_some())
        .collect();
    for &id in &ids {
        if properties(data, id, "Partition").is_some() {
            continue;
        }
        let block = properties(data, id, "Block");
        let drive = path(block, "Drive");
        let d = properties(data, &drive, "Drive");
        let ata = properties(data, &drive, "Drive.Ata");
        let nv = properties(data, &drive, "NVMe.Controller");
        let smart = nv.or(ata);
        let table = get::<String>(properties(data, id, "PartitionTable"), "Type");
        let backing = byte_string(properties(data, id, "Loop"), "BackingFile");
        let mut disk = volume(data, id);
        let size = n(&disk, "size");
        if size == 0 && d.is_none() {
            continue;
        }
        let mut parts: Vec<_> = ids
            .iter()
            .filter(|p| path(properties(data, p, "Partition"), "Table") == id)
            .map(|p| volume(data, p))
            .collect();
        parts.sort_by_key(|v| n(v, "offset"));
        let busy = b(&disk, "busy") || parts.iter().any(|v| b(v, "busy"));
        let system = b(&disk, "system") || parts.iter().any(|v| b(v, "system"));
        let serial = get::<String>(d, "Serial");
        let mut identity = std::collections::hash_map::DefaultHasher::new();
        for v in std::iter::once(&disk).chain(&parts) {
            for k in [
                "sequence", "dev", "size", "offset", "uuid", "partUuid", "fs", "mount", "busy",
                "label", "ro", "name", "flags", "partType", "fstab", "crypttab",
            ] {
                v[k].to_string().hash(&mut identity);
            }
        }
        (
            &serial,
            &drive,
            &table,
            &backing,
            get::<u64>(d, "TimeMediaDetected"),
        )
            .hash(&mut identity);
        let regions = if table.is_empty() && parts.is_empty() {
            disk["key"] = json!(id);
            vec![disk.clone()]
        } else {
            layout(parts, size, &table, id, b(&disk, "ro"))
        };
        let warnings = get::<Vec<String>>(nv, "SmartCriticalWarning");
        let mut extra = json!({
            "token":identity.finish().to_string(),"drive":drive,"table":table,"file":backing,"autoclear":get::<bool>(properties(data,id,"Loop"),"Autoclear"),
            "mediaType":physical_media(d,s(&disk,"dev")),
            "model":get::<String>(d,"Model"),"vendor":get::<String>(d,"Vendor"),
            "serial":serial,"revision":get::<String>(d,"Revision"),"bus":get::<String>(d,"ConnectionBus"),
            "wwn":get::<String>(d,"WWN"),"removable":get::<bool>(d,"Removable"),
            "eject":get::<bool>(d,"Ejectable"),"power":get::<bool>(d,"CanPowerOff"),
            "optical":get::<bool>(d,"Optical")||s(&disk,"dev").starts_with("/dev/sr"),
            "rotation":get::<i32>(d,"RotationRate"),"ata":ata.is_some(),"nvme":nv.is_some(),
            "smart":get::<bool>(ata,"SmartSupported")||nv.is_some(),"smartEnabled":get::<bool>(ata,"SmartEnabled")||nv.is_some(),
            "updated":get::<u64>(smart,"SmartUpdated"),"failing":get::<bool>(ata,"SmartFailing")||!warnings.is_empty(),
            "temperature":get::<f64>(ata,"SmartTemperature")+get::<u16>(nv,"SmartTemperature") as f64,
            "hours":get::<u64>(ata,"SmartPowerOnSeconds")/3600+get::<u64>(nv,"SmartPowerOnHours"),
            "badSectors":get::<i64>(ata,"SmartNumBadSectors"),"testStatus":get::<String>(smart,"SmartSelftestStatus"),
            "busy":busy,"system":system,"volumes":regions
        });
        disk.as_object_mut()
            .unwrap()
            .append(extra.as_object_mut().unwrap());
        out.push(disk);
    }
    out.sort_by_key(|v| {
        (
            !s(v, "file").is_empty(),
            b(v, "optical"),
            s(v, "dev").to_owned(),
        )
    });
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn installer_icon_types() {
        for (dev, bus, card, removable, rpm, expected) in [
            ("/dev/sda", "ata", "", false, 7200, "hdd"),
            ("/dev/sda", "ata", "", false, 0, "ssd"),
            ("/dev/nvme0n1", "", "", false, -1, "ssd"),
            ("/dev/sdb", "usb", "", true, 0, "usb"),
            ("/dev/sdb", "usb", "", false, 5400, "usb_hdd"),
            ("/dev/mmcblk0", "", "flash_sd", true, 0, "sd"),
            ("/dev/mmcblk0", "", "flash_mmc", false, 0, "mmc"),
            ("/dev/sdc", "", "", true, 0, "removable"),
        ] {
            assert_eq!(media_type(dev, bus, card, removable, rpm), expected);
        }
    }
    #[test]
    fn gaps_are_aligned_and_bounded() {
        for count in 0..128 {
            let parts = (0..count)
                .map(|i| json!({"offset":(4*i+2)*MIB,"size":MIB+512}))
                .collect();
            let total = (count * 4 + 10) * MIB;
            let mut end = 0;
            for v in layout(parts, total, "gpt", "disk", false) {
                assert!(n(&v, "offset") >= end);
                end = n(&v, "offset") + n(&v, "size");
                assert!(end <= total - MIB);
                if b(&v, "free") {
                    assert_eq!(n(&v, "offset") % MIB, 0);
                    assert_eq!(n(&v, "size") % MIB, 0)
                }
            }
        }
    }
}
