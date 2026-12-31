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

pub(super) fn mount_entry(props: &Props) -> Json {
    let field = |name| byte_string(Some(props), name);
    json!({"source":field("fsname"),"dir":field("dir"),"type":field("type"),
        "options":field("opts"),"freq":get::<i32>(Some(props),"freq"),
        "passno":get::<i32>(Some(props),"passno")})
}

pub(super) fn mount_config(mut entries: Vec<Json>) -> Json {
    match entries.len() {
        0 => Json::Null,
        1 => entries.pop().unwrap(),
        _ => {
            // Include every path in the layout token, independent of D-Bus order.
            entries.sort_by(|a, b| {
                s(a, "dir")
                    .cmp(s(b, "dir"))
                    .then_with(|| s(a, "source").cmp(s(b, "source")))
            });
            json!({"multiple":true,"entries":entries})
        }
    }
}
struct Space {
    total: u64,
    used: u64,
    available: u64,
    read_only: bool,
}

fn space_from_blocks(blocks: u64, free: u64, available: u64, bytes: u64) -> Option<Space> {
    if blocks == 0 || bytes == 0 || available > free || free > blocks {
        return None;
    }
    // Reserved blocks are free, but are unavailable to the current user.
    Some(Space {
        total: blocks.checked_mul(bytes)?,
        used: (blocks - free) * bytes,
        available: available * bytes,
        read_only: false,
    })
}

fn filesystem_space(mount: &str) -> Option<Space> {
    let c = std::ffi::CString::new(mount).ok()?;
    let mut st = std::mem::MaybeUninit::uninit();
    // SAFETY: statvfs initializes the output structure on success.
    if unsafe { libc::statvfs(c.as_ptr(), st.as_mut_ptr()) } != 0 {
        return None;
    }
    let st = unsafe { st.assume_init() };
    let mut space = space_from_blocks(st.f_blocks, st.f_bfree, st.f_bavail, st.f_frsize)?;
    space.read_only = st.f_flag & libc::ST_RDONLY != 0;
    Some(space)
}

pub(super) fn directory_available(path: &str) -> Option<u64> {
    filesystem_space(path)
        .filter(|space| !space.read_only)
        .map(|space| space.available)
}

fn mounted_space(part: &Json) -> Option<Space> {
    part["mounts"]
        .as_array()?
        .iter()
        .find_map(|path| filesystem_space(path.as_str()?))
}

pub(super) fn writable_space(part: &Json) -> Option<u64> {
    mounted_space(part)
        .filter(|space| !space.read_only)
        .map(|space| space.available)
}

fn in_standby(drive: &Json, read_state: impl FnOnce() -> Option<u8>) -> Option<bool> {
    if !b(drive, "rotational") || b(drive, "optical") || !b(drive, "pmSupported") {
        return None;
    }
    // Keep unavailable or unfamiliar power modes distinct from confirmed idle/active.
    match read_state()? {
        0x00 => Some(true),
        0x80 | 0xff => Some(false),
        _ => None,
    }
}

pub(super) fn standby_state(c: &Connection, drive: &Json) -> Option<bool> {
    in_standby(drive, || {
        c.call_method(
            Some(SERVICE),
            s(drive, "drive"),
            Some("org.freedesktop.UDisks2.Drive.Ata"),
            "PmGetState",
            &noninteractive_options(),
        )
        .ok()?
        .body()
        .deserialize()
        .ok()
    })
}

pub(super) fn add_power_and_usage(c: &Connection, drive: &mut Json) {
    let sleeping = standby_state(c, drive);
    drive["sleeping"] = json!(sleeping);
    if sleeping == Some(true) {
        return;
    }
    // Only inspect mounted paths after checking the physical drive, including
    // for unlocked filesystems folded into their backing partitions.
    for part in drive["volumes"].as_array_mut().into_iter().flatten() {
        let fs = if part["cleartext"].is_object() {
            &mut part["cleartext"]
        } else {
            part
        };
        if let Some(space) = mounted_space(fs) {
            fs["available"] = json!(space.available);
            fs["mountReadOnly"] = json!(space.read_only);
            fs["fsTotal"] = json!(space.total);
            fs["fsUsed"] = json!(space.used);
        }
    }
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

fn is_rotational(flag: Option<&str>, rpm: i32) -> bool {
    // Some bridges report an RPM but hide the kernel rotation flag. UDisks
    // uses -1 for a spinning drive whose exact RPM is unknown.
    rpm > 0 || flag == Some("1") || (flag.is_none() && rpm == -1)
}

// Drive.Media describes the inserted disc. MediaCompatibility lists the
// formats the reader supports, which can be different from this disc.
fn disc_type(media: &str) -> Option<&'static str> {
    Some(match media {
        "optical_cd" => "CD",
        "optical_cd_r" => "CD-R",
        "optical_cd_rw" => "CD-RW",
        "optical_dvd" => "DVD",
        "optical_dvd_r" => "DVD-R",
        "optical_dvd_rw" => "DVD-RW",
        "optical_dvd_ram" => "DVD-RAM",
        "optical_dvd_plus_r" => "DVD+R",
        "optical_dvd_plus_rw" => "DVD+RW",
        "optical_dvd_plus_r_dl" => "DVD+R DL",
        "optical_dvd_plus_rw_dl" => "DVD+RW DL",
        "optical_bd" => "Blu-ray",
        "optical_bd_r" => "BD-R",
        "optical_bd_re" => "BD-RE",
        "optical_hddvd" => "HD DVD",
        "optical_hddvd_r" => "HD DVD-R",
        "optical_hddvd_rw" => "HD DVD-RW",
        "optical_mo" => "MO",
        _ => return None,
    })
}

fn physical_media(drive: Option<&Props>, dev: &str) -> (&'static str, bool) {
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
    let rpm = get::<i32>(drive, "RotationRate");
    let rotational = is_rotational(attribute(&sys, "queue/rotational").as_deref(), rpm);
    let removable = fs::read_to_string(sys.join("removable"))
        .map(|v| v.trim() == "1")
        .unwrap_or_else(|_| get::<bool>(drive, "Removable"));
    let kind = media_type(
        dev,
        &get::<String>(drive, "ConnectionBus"),
        &media,
        removable,
        i32::from(rotational),
    );
    (kind, rotational)
}

pub(super) fn attribute(dir: &Path, key: &str) -> Option<String> {
    fs::read_to_string(dir.join(key))
        .ok()
        .map(|s| s.trim().to_owned())
}

fn pcie_link(speed: &str, width: &str) -> Json {
    let mut fields = speed.split_whitespace();
    let rate = fields
        .next()
        .and_then(|v| v.parse::<f64>().ok())
        .filter(|v| v.is_finite() && *v > 0.0 && fields.next() == Some("GT/s"));
    let generation = rate.and_then(|v| {
        [2.5, 5.0, 8.0, 16.0, 32.0, 64.0, 128.0]
            .iter()
            .position(|&known| known == v)
            .map(|i| i + 1)
    });
    let lanes = width.parse::<u8>().ok().filter(|&n| n > 0);
    json!({"generation":generation, "lanes":lanes, "rate":rate})
}

fn composite_kelvin(controller: &Path) -> Option<f64> {
    // Read only this controller's composite sensor, never a board or CPU sensor.
    for entry in fs::read_dir(controller).ok()?.flatten() {
        if !entry.file_name().as_encoded_bytes().starts_with(b"hwmon") {
            continue;
        }
        let hw = entry.path();
        if attribute(&hw, "name").as_deref() == Some("nvme")
            && attribute(&hw, "temp1_label").as_deref() == Some("Composite")
        {
            let milli = attribute(&hw, "temp1_input")?.parse::<i32>().ok()?;
            let kelvin = f64::from(milli) / 1000.0 + 273.15;
            return (kelvin > 0.0).then_some(kelvin);
        }
    }
    None
}

pub(super) fn read_nvme_details(drive: &mut Json, controller: &Path) {
    // A namespace can exist without a corresponding UDisks Drive object.
    for (key, file) in [
        ("model", "model"),
        ("serial", "serial"),
        ("revision", "firmware_rev"),
    ] {
        if s(drive, key).trim().is_empty()
            && let Some(value) = attribute(controller, file)
        {
            drive[key] = json!(value);
        }
    }
    if attribute(controller, "transport").as_deref() != Some("pcie") {
        return;
    }
    let pci = controller.join("device");
    drive["pcie"] = pcie_link(
        &attribute(&pci, "current_link_speed").unwrap_or_default(),
        &attribute(&pci, "current_link_width").unwrap_or_default(),
    );
    // The endpoint reports the SSD's capability, independent of the upstream slot.
    drive["pcie"]["maximum"] = pcie_link(
        &attribute(&pci, "max_link_speed").unwrap_or_default(),
        &attribute(&pci, "max_link_width").unwrap_or_default(),
    );
    if b(drive, "smartEnabled")
        && attribute(&pci, "power/runtime_status").as_deref() == Some("active")
        && let Some(temp) = composite_kelvin(controller)
    {
        drive["temperature"] = json!(temp);
    }
}

// Some UDisks inventories expose the controller but leave Block.Drive at "/".
// Only accept a unique live controller matching the kernel's namespace parent.
fn nvme_controller(data: &ManagedObjects, device: &Path) -> Option<String> {
    let model = attribute(device, "model")?;
    let serial = attribute(device, "serial")?;
    let nqn = attribute(device, "subsysnqn")?;
    let id = attribute(device, "cntlid")?.parse::<u16>().ok()?;
    if model.is_empty() || serial.is_empty() || nqn.is_empty() {
        return None;
    }
    let mut matches = data.keys().filter(|path| {
        let Some(ctrl) = properties(data, path.as_str(), "NVMe.Controller") else {
            return false;
        };
        let info = properties(data, path.as_str(), "Drive");
        get::<String>(Some(ctrl), "State") == "live"
            && ctrl.get("ControllerID").and_then(|v| u16::try_from(v).ok()) == Some(id)
            && byte_string(Some(ctrl), "SubsystemNQN").trim() == nqn
            && get::<String>(info, "Serial").trim() == serial
            && get::<String>(info, "Model").trim() == model
    });
    let controller = matches.next()?;
    matches.next().is_none().then(|| controller.to_string())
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
    let cleartext = path(p("Encrypted"), "CleartextDevice");
    let unlocked = cleartext.len() > 1;
    let flags = get::<u64>(part, "Flags");
    let mut v = json!({
        "id":id,"dev":dev,"display":byte_string(block,"PreferredDevice"),
        "size":get::<u64>(block,"Size"),"ro":get::<bool>(block,"ReadOnly"),
        "label":get::<String>(block,"IdLabel"),"uuid":get::<String>(block,"IdUUID"),
        "fs":get::<String>(block,"IdType"),"version":get::<String>(block,"IdVersion"),
        "mount":mount,"mounts":mounts,
        "busy":!mount.is_empty()||active||held||unlocked,"system":system,"held":held,
        "swap":p("Swapspace").is_some(),"active":active,"filesystem":p("Filesystem").is_some(),
        "encrypted":p("Encrypted").is_some(),"unlocked":unlocked,"cleartextId":cleartext,
        "number":get::<u32>(part,"Number"),"offset":get::<u64>(part,"Offset"),
        "name":get::<String>(part,"Name"),"partType":get::<String>(part,"Type"),
        "partUuid":get::<String>(part,"UUID"),"flags":flags.to_string(),
        "flagBits":(0..64).filter(|i| flags & (1_u64 << i) != 0).collect::<Vec<_>>(),
        "container":get::<bool>(part,"IsContainer"),"logical":get::<bool>(part,"IsContained"),
        "backing":path(block,"CryptoBackingDevice"),"sequence":fs::read_to_string(sys.join("diskseq")).unwrap_or_default().trim(),
        "sector":fs::read_to_string(sys.join("queue/logical_block_size")).unwrap_or_default().trim(),
    });
    let mut mounts_config = Vec::new();
    for (kind, props) in config(block) {
        if kind == "fstab" {
            mounts_config.push(mount_entry(&props));
        } else if kind == "crypttab" {
            let multiple = v[&kind].is_object();
            v[&kind] = json!({"dir":byte_string(Some(&props),"dir"),"name":byte_string(Some(&props),"name"),
                "multiple":multiple,
                "options":byte_string(Some(&props),"options"),
                "keyfile":!byte_string(Some(&props),"passphrase-path").is_empty()});
        }
    }
    // An encrypted partition can have a saved filesystem entry even while locked.
    let children = get::<Vec<(String, Props)>>(p("Encrypted"), "ChildConfiguration");
    v["childMount"] = json!(children.iter().any(|(kind, _)| kind == "fstab"));
    let managed = |opts: &str| opts.split(',').any(|o| o == "x-flufflinux-drives");
    v["managedMount"] = json!(
        mounts_config
            .iter()
            .any(|entry| managed(s(entry, "options")))
            || children
                .iter()
                .any(|(kind, props)| kind == "fstab" && managed(&byte_string(Some(props), "opts")))
    );
    if !mounts_config.is_empty() {
        v["fstab"] = mount_config(mounts_config);
    }
    if b(&v, "filesystem") {
        let mut links: Vec<_> = get::<Vec<Vec<u8>>>(block, "Symlinks")
            .into_iter()
            .map(bytes)
            .filter(|p| p.starts_with("/dev/disk/") && !p.contains(char::is_control))
            .collect();
        links.sort_unstable();
        v["mountLinks"] = json!(links);
    }
    v
}

pub(super) fn layout(parts: Vec<Json>, size: u64, table: &str, id: &str, ro: bool) -> Vec<Json> {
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

// PowerOff disconnects the entire USB device, including any sibling drives.
// Keep readers available for the next card or disc.
fn can_disconnect(data: &ManagedObjects, path: &str, media: &str, optical: bool) -> bool {
    let drive = properties(data, path, "Drive");
    if optical || matches!(media, "sd" | "mmc") || !get::<bool>(drive, "CanPowerOff") {
        return false;
    }
    let sibling = get::<String>(drive, "SiblingId");
    sibling.is_empty()
        || !data.iter().any(|(other, interfaces)| {
            other.as_str() != path
                && interfaces
                    .get("org.freedesktop.UDisks2.Drive")
                    .is_some_and(|props| get::<String>(Some(props), "SiblingId") == sibling)
        })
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
        let mut drive = path(block, "Drive");
        if drive == "/"
            && properties(data, id, "NVMe.Namespace").is_some()
            && let Some(name) = byte_string(block, "Device").strip_prefix("/dev/")
            && name.starts_with("nvme")
            && !name.contains('/')
            && let Some(found) = nvme_controller(
                data,
                &Path::new("/sys/class/block").join(name).join("device"),
            )
        {
            drive = found;
        }
        let d = properties(data, &drive, "Drive");
        let ata = properties(data, &drive, "Drive.Ata");
        let nv = properties(data, &drive, "NVMe.Controller");
        let smart = nv.or(ata);
        let mut table = get::<String>(properties(data, id, "PartitionTable"), "Type");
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
        let optical = get::<bool>(d, "Optical") || s(&disk, "dev").starts_with("/dev/sr");
        if table.is_empty()
            && parts.is_empty()
            && !optical
            && let Some(uuid) = hybrid::empty_gpt(&disk)
        {
            table = "gpt".into();
            disk["emptyGpt"] = json!(uuid);
        }
        let serial = get::<String>(d, "Serial");
        let detected = get::<u64>(d, "TimeDetected");
        let media_detected = get::<u64>(d, "TimeMediaDetected");
        let mut identity = std::collections::hash_map::DefaultHasher::new();
        s(&disk, "emptyGpt").hash(&mut identity);
        for v in std::iter::once(&disk).chain(&parts) {
            for k in [
                "sequence",
                "dev",
                "size",
                "offset",
                "uuid",
                "partUuid",
                "fs",
                "label",
                "ro",
                "name",
                "flags",
                "partType",
                "fstab",
                "crypttab",
                "managedMount",
                "childMount",
            ] {
                v[k].to_string().hash(&mut identity);
            }
        }
        (&serial, &drive, &table, &backing, detected, media_detected).hash(&mut identity);
        // Releasing volumes changes mount state, but must keep the same media and layout.
        let layout_token = identity.finish().to_string();
        for v in std::iter::once(&disk).chain(&parts) {
            for k in ["mounts", "busy", "active", "unlocked"] {
                v[k].to_string().hash(&mut identity);
            }
        }
        let regions = if table.is_empty() && parts.is_empty() {
            disk["key"] = json!(id);
            vec![disk.clone()]
        } else {
            layout(parts, size, &table, id, b(&disk, "ro"))
        };
        let warnings = get::<Vec<String>>(nv, "SmartCriticalWarning");
        let remaining = smart
            .and_then(|props| props.get("SmartSelftestPercentRemaining"))
            .and_then(|value| i32::try_from(value).ok())
            .filter(|value| (0..=100).contains(value));
        let (media, rotational) = physical_media(d, s(&disk, "dev"));
        let mut extra = json!({
            "settings":settings::snapshot(d,ata,optical,rotational),
            "cacheEnabled":get::<bool>(ata,"WriteCacheEnabled"),
            "aamRecommended":get::<i32>(ata,"AamVendorRecommendedValue"),
            "token":identity.finish().to_string(),"layoutToken":layout_token,"drive":drive,"table":table,"file":backing,"autoclear":get::<bool>(properties(data,id,"Loop"),"Autoclear"),
            "mediaType":media,"rotational":rotational,
            "model":get::<String>(d,"Model"),"vendor":get::<String>(d,"Vendor"),
            "serial":serial,"revision":get::<String>(d,"Revision"),"bus":get::<String>(d,"ConnectionBus"),
            "wwn":get::<String>(d,"WWN"),"removable":get::<bool>(d,"Removable"),
            "eject":get::<bool>(d,"Ejectable"),"power":can_disconnect(data,&drive,media,optical),
            "detected":detected,"mediaDetected":media_detected,"optical":optical,
            "mediaAvailable":get::<bool>(d,"MediaAvailable"),
            "discType":disc_type(&get::<String>(d,"Media")),
            "rotation":get::<i32>(d,"RotationRate"),"ata":ata.is_some(),"nvme":nv.is_some(),
            "pmSupported":get::<bool>(ata,"PmSupported"),
            "smart":get::<bool>(ata,"SmartSupported")||nv.is_some(),"smartEnabled":get::<bool>(ata,"SmartEnabled")||nv.is_some(),
            "updated":get::<u64>(smart,"SmartUpdated"),"failing":get::<bool>(ata,"SmartFailing"),
            "criticalWarnings":warnings,"failingAttributes":get::<i32>(ata,"SmartNumAttributesFailing"),
            "temperature": if nv.is_some() { f64::from(get::<u16>(nv,"SmartTemperature")) } else { get::<f64>(ata,"SmartTemperature") },
            "hours":get::<u64>(ata,"SmartPowerOnSeconds")/3600+get::<u64>(nv,"SmartPowerOnHours"),
            "badSectors":ata.and_then(|props|props.get("SmartNumBadSectors")).and_then(|v|i64::try_from(v).ok()),
            "testStatus":get::<String>(smart,"SmartSelftestStatus"),"testRemaining":remaining,
            "busy":busy,"system":system,"volumes":regions
        });
        disk.as_object_mut()
            .unwrap()
            .append(extra.as_object_mut().unwrap());
        let sector = s(&disk, "sector")
            .parse::<u64>()
            .ok()
            .filter(|n| matches!(n, 512 | 1024 | 2048 | 4096))
            .unwrap_or(512);
        // FAT32 uses a 32-bit sector count. Leave room for both FATs at the low end.
        disk["fat32Min"] = json!(sector * 67_584);
        disk["fat32Max"] = json!(sector * u64::from(u32::MAX));
        disk["btrfsMin"] = json!(109 * MIB);
        out.push(disk);
    }
    set_mount_defaults(&mut out);
    automount::collisions::resolve_entries(&mut out);
    out
}

fn mounts_root(v: &Json) -> bool {
    s(v, "mount") == "/"
        || v["mounts"]
            .as_array()
            .is_some_and(|paths| paths.iter().any(|path| path == "/"))
}

pub(super) fn prepare_drive_list(drives: &mut Vec<Json>) {
    // Advanced Settings manages compressed RAM devices. Keep physical swap.
    drives.retain(|d| {
        !s(d, "dev")
            .strip_prefix("/dev/zram")
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|c| c.is_ascii_digit()))
    });
    for drive in drives.iter_mut().filter(|d| !s(d, "file").is_empty()) {
        if let Some(info) = attachment::lookup(drive) {
            drive["archive"] = info["path"].clone();
            drive["compressOnDetach"] = info["saving"].clone();
        }
    }
    fold_cleartext(drives);
    // Prefer the root filesystem over separate /boot and /home drives.
    drives.sort_by_key(|v| {
        let root = mounts_root(v)
            || v["volumes"].as_array().is_some_and(|parts| {
                parts
                    .iter()
                    .any(|p| mounts_root(p) || mounts_root(&p["cleartext"]))
            });
        (
            !root,
            !b(v, "system"),
            !s(v, "file").is_empty(),
            b(v, "optical"),
            s(v, "dev").to_owned(),
        )
    });
}

// Use only an actual hardware link reported for this partition. A model
// string alone cannot distinguish two drives or two NVMe namespaces.
fn model_source<'a>(v: &'a Json, serial: &str) -> Option<&'a str> {
    let serial = serial.trim();
    if serial.is_empty() || serial.chars().all(|c| c == '0') || n(v, "number") == 0 {
        return None;
    }
    let suffix = format!("-part{}", n(v, "number"));
    v["mountLinks"]
        .as_array()?
        .iter()
        .filter_map(Json::as_str)
        .filter(|link| {
            let Some(name) = link
                .strip_prefix("/dev/disk/by-id/")
                .and_then(|p| p.strip_suffix(&suffix))
            else {
                return false;
            };
            ["nvme-", "ata-", "usb-", "scsi-", "mmc-"]
                .iter()
                .any(|prefix| name.starts_with(prefix))
                && name.contains(serial)
                && !name.contains('/')
                && !name.contains(char::is_whitespace)
        })
        // Prefer the namespace-qualified NVMe link over its shorter alias.
        .max_by_key(|link| link.len())
}

// Resolve the physical drive before folding the cleartext mapping for the UI.
// dm-crypt's own queue can report different rotation information.
fn set_mount_defaults(drives: &mut [Json]) {
    let mut backing = HashMap::new();
    let mut links = HashMap::new();
    for disk in drives.iter() {
        for v in disk["volumes"].as_array().into_iter().flatten() {
            if let Some(link) = model_source(v, s(disk, "serial")) {
                *links.entry(link.to_owned()).or_insert(0) += 1;
            }
            if b(v, "unlocked") {
                backing.insert(
                    (s(v, "id").to_owned(), s(v, "cleartextId").to_owned()),
                    b(disk, "rotational"),
                );
            }
        }
    }
    for disk in drives {
        let rotational = if s(disk, "backing").len() > 1 {
            backing
                .get(&(s(disk, "backing").to_owned(), s(disk, "id").to_owned()))
                .copied()
        } else {
            None
        }
        .unwrap_or_else(|| b(disk, "rotational"));
        let btrfs = if rotational {
            BTRFS_HDD_MOUNT
        } else {
            BTRFS_MOUNT
        };
        disk["autoMountFlags"] = json!({"btrfs":automount::default_flags(btrfs),"standard":automount::default_flags("")});
        let serial = s(disk, "serial").to_owned();
        for v in disk["volumes"].as_array_mut().into_iter().flatten() {
            if let Some(link) = model_source(v, &serial)
                && links.get(link) == Some(&1)
            {
                v["modelSource"] = json!(link);
            }
            if s(v, "fs") == "btrfs" {
                v["mountDefaults"] = json!(btrfs);
            }
        }
    }
}

// Combine only direct filesystem/swap mappings in the presentation snapshot.
// Keep the unmodified device tree for operation validation and release ordering.
fn fold_cleartext(drives: &mut Vec<Json>) {
    let mut mappings = HashMap::new();
    for d in drives.iter() {
        let backing = s(d, "backing");
        if backing.len() <= 1 || !s(d, "table").is_empty() {
            continue;
        }
        let v = &d["volumes"][0];
        if v["id"] == d["id"] && (b(v, "filesystem") || b(v, "swap")) {
            let mut inner = v.clone();
            inner["token"] = d["token"].clone();
            mappings.insert((backing.to_owned(), s(d, "id").to_owned()), inner);
        }
    }
    if mappings.is_empty() {
        return;
    }
    let mut hidden = std::collections::HashSet::new();
    for disk in drives.iter_mut() {
        let mut system = b(disk, "system");
        for v in disk["volumes"].as_array_mut().into_iter().flatten() {
            if !b(v, "encrypted") || !b(v, "unlocked") {
                continue;
            }
            let pair = (s(v, "id").to_owned(), s(v, "cleartextId").to_owned());
            if let Some(inner) = mappings.remove(&pair) {
                if b(&inner, "system") {
                    v["system"] = json!(true);
                    system = true;
                }
                hidden.insert(pair.1);
                v["cleartext"] = inner;
            }
        }
        disk["system"] = json!(system);
    }
    drives.retain(|d| !hidden.contains(s(d, "id")));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_mount_uses_unique_partition_links() {
        let link = "/dev/disk/by-id/nvme-Example_S123_1-part1";
        let mut disks = vec![json!({"serial":"S123","volumes":[{"number":1,"mountLinks":[
            "/dev/disk/by-id/nvme-Example_S123-part1",link,
            "/dev/disk/by-id/nvme-Example_S123_1-part12","/dev/disk/by-path/S123-part1"]}]})];
        let mut twins = vec![disks[0].clone(), disks[0].clone()];
        set_mount_defaults(&mut twins);
        assert!(
            twins
                .iter()
                .all(|d| d["volumes"][0]["modelSource"].is_null())
        );
        set_mount_defaults(&mut disks);
        assert_eq!(disks[0]["volumes"][0]["modelSource"], link);
        let usb = json!({"number":1,"mountLinks":["/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_0055-0:0-part1"]});
        assert!(model_source(&usb, "0055").is_some());
        for serial in ["", "0000", "unknown"] {
            assert!(model_source(&usb, serial).is_none());
        }
    }

    #[test]
    fn inserted_disc_format() {
        assert_eq!(disc_type("optical_cd"), Some("CD"));
        assert_eq!(disc_type("optical_dvd"), Some("DVD"));
        assert_eq!(disc_type("optical_dvd_plus_r_dl"), Some("DVD+R DL"));
        assert_eq!(disc_type("optical_bd_re"), Some("BD-RE"));
        assert_eq!(disc_type("optical"), None);
        assert_eq!(disc_type(""), None);
    }

    #[test]
    fn root_first_without_zram_or_reordering_other_disks() {
        let mut drives = vec![
            json!({"dev":"/dev/zram0","swap":true}),
            json!({"dev":"/dev/zram12"}),
            json!({"dev":"/dev/sdc","volumes":[{"mounts":["/mnt/subvol","/"]}],"system":true}),
            json!({"dev":"/dev/sdb","volumes":[{"swap":true,"active":true}]}),
            json!({"dev":"/dev/sda","volumes":[{"mount":"/boot"}],"system":true}),
            json!({"dev":"/dev/nvme0n1","model":"zram0"}),
        ];
        prepare_drive_list(&mut drives);
        assert_eq!(
            drives.iter().map(|d| s(d, "dev")).collect::<Vec<_>>(),
            ["/dev/sdc", "/dev/sda", "/dev/nvme0n1", "/dev/sdb"]
        );
    }

    #[test]
    fn encrypted_root_places_its_physical_disk_first() {
        let mut drives = vec![
            json!({"dev":"/dev/sda","system":true,"volumes":[{"mount":"/home"}]}),
            json!({"dev":"/dev/sdb","volumes":[
                {"id":"part","encrypted":true,"unlocked":true,"cleartextId":"dm-1"}
            ]}),
            json!({"id":"dm-1","backing":"part","volumes":[
                {"id":"dm-1","filesystem":true,"system":true,"mount":"/"}
            ]}),
        ];
        prepare_drive_list(&mut drives);
        assert_eq!(drives.len(), 2);
        assert_eq!(s(&drives[0], "dev"), "/dev/sdb");
    }

    #[test]
    fn standby_requires_a_confirmed_rotational_drive() {
        let mut drive = json!({"rotational": true, "pmSupported": true});
        assert_eq!(in_standby(&drive, || Some(0)), Some(true));
        for state in [0x80, 0xff] {
            assert_eq!(in_standby(&drive, || Some(state)), Some(false));
        }
        for state in [Some(0x42), None] {
            assert_eq!(in_standby(&drive, || state), None);
        }
        for (key, value) in [
            ("optical", true),
            ("pmSupported", false),
            ("rotational", false),
        ] {
            drive[key] = json!(value);
            assert_eq!(
                in_standby(&drive, || panic!("unexpected power check")),
                None
            );
            drive[key] = json!(!value);
        }
    }

    #[test]
    fn btrfs_mount_defaults_follow_the_physical_disk() {
        for (rotational, expected) in [
            (true, "compress=zstd:3,noatime,nossd"),
            (false, "compress=zstd:3,noatime"),
        ] {
            let mut drives = vec![
                json!({"id":"mapped","backing":"luks","rotational":!rotational,
                    "volumes":[{"id":"mapped","filesystem":true,"fs":"btrfs"}]}),
                json!({"id":"disk","rotational":rotational,"volumes":[
                    {"fs":"btrfs"},{"fs":"ext4"},
                    {"id":"luks","encrypted":true,"unlocked":true,"cleartextId":"mapped"}
                ]}),
            ];
            set_mount_defaults(&mut drives);
            assert_eq!(drives[0]["volumes"][0]["mountDefaults"], expected);
            fold_cleartext(&mut drives);
            let parts = &drives[0]["volumes"];
            assert_eq!(parts[0]["mountDefaults"], expected);
            assert!(parts[1]["mountDefaults"].is_null());
            assert_eq!(parts[2]["cleartext"]["mountDefaults"], expected);
        }
    }

    #[test]
    fn only_fold_the_matching_unlocked_filesystem() {
        let outer = json!({"id":"disk","token":"outer","volumes":[
            {"id":"part","key":"part","encrypted":true,"unlocked":true,"cleartextId":"dm-1"}
        ]});
        let inner = json!({"id":"dm-1","token":"inner","backing":"part","volumes":[
            {"id":"dm-1","key":"dm-1","filesystem":true,"system":true,"mount":"/"}
        ]});
        for (key, value) in [("backing", "other"), ("table", "gpt"), ("id", "dm-2")] {
            let mut pair = vec![outer.clone(), inner.clone()];
            pair[1][key] = json!(value);
            fold_cleartext(&mut pair);
            assert_eq!(pair.len(), 2);
        }
        let mut pair = vec![inner, outer];
        fold_cleartext(&mut pair);
        assert_eq!(pair.len(), 1);
        let v = &pair[0]["volumes"][0];
        assert_eq!(s(v, "key"), "part");
        assert_eq!(s(&v["cleartext"], "token"), "inner");
        assert!(b(v, "system") && b(&pair[0], "system"));
    }

    #[test]
    fn filesystem_usage_excludes_reserved_blocks() {
        let s = space_from_blocks(512, 384, 300, 4096).unwrap();
        assert_eq!(
            (s.used, s.total, s.available),
            (128 * 4096, 512 * 4096, 300 * 4096)
        );
        assert_eq!(space_from_blocks(10, 0, 0, 512).unwrap().used, 5120);
        assert_eq!(space_from_blocks(10, 10, 10, 512).unwrap().used, 0);
        assert!(space_from_blocks(0, 0, 0, 512).is_none());
        assert!(space_from_blocks(1, 2, 0, 512).is_none());
        assert!(space_from_blocks(u64::MAX, 1, 1, 4096).is_none());
    }

    #[test]
    fn pcie_negotiated_speed() {
        assert_eq!(
            pcie_link("8.0 GT/s PCIe", "4"),
            json!({"generation":3,"lanes":4,"rate":8.0})
        );
        assert_eq!(pcie_link("2.5 GT/s PCIe", "1")["generation"], 1);
        assert_eq!(pcie_link("32.0 GT/s PCIe", "2")["generation"], 5);
        assert_eq!(
            pcie_link("Unknown", "0"),
            json!({"generation":null,"lanes":null,"rate":null})
        );
        assert_eq!(pcie_link("22 GT/s PCIe", "4")["generation"], Json::Null);
    }

    #[test]
    fn missing_drive_link_requires_a_unique_matching_controller() {
        let root = std::env::temp_dir().join(format!("drives-controller-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        for (name, value) in [
            ("model", "Example SSD   \n"),
            ("serial", "1234\n"),
            ("subsysnqn", "nqn.example"),
            ("cntlid", "1"),
        ] {
            fs::write(root.join(name), value).unwrap();
        }
        let mut data = ManagedObjects::new();
        let controller = |serial: &str| {
            let text = |v: &str| OwnedValue::try_from(Value::from(v)).unwrap();
            HashMap::from([
                (
                    format!("{SERVICE}.Drive").try_into().unwrap(),
                    Props::from([
                        ("Serial".into(), text(serial)),
                        ("Model".into(), text("Example SSD")),
                    ]),
                ),
                (
                    format!("{SERVICE}.NVMe.Controller").try_into().unwrap(),
                    Props::from([
                        ("State".into(), text("live")),
                        ("ControllerID".into(), OwnedValue::from(1u16)),
                        (
                            "SubsystemNQN".into(),
                            OwnedValue::try_from(Value::from(b"nqn.example\0".to_vec())).unwrap(),
                        ),
                    ]),
                ),
            ])
        };
        data.insert("/other".try_into().unwrap(), controller("1235"));
        assert!(nvme_controller(&data, &root).is_none());
        data.insert("/match".try_into().unwrap(), controller("1234"));
        assert_eq!(nvme_controller(&data, &root).as_deref(), Some("/match"));
        data.insert("/duplicate".try_into().unwrap(), controller("1234"));
        assert!(nvme_controller(&data, &root).is_none());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn nvme_sensor_and_transport_fallbacks() {
        let root = std::env::temp_dir().join(format!("drives-nvme-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        fs::create_dir_all(root.join("device/power")).unwrap();
        fs::create_dir(root.join("hwmon5")).unwrap();
        let write = |name: &str, value: &str| fs::write(root.join(name), value).unwrap();
        write("transport", "tcp\n");
        write("model", "Example SSD  \n");
        write("serial", "Controller serial\n");
        let mut d = json!({"smartEnabled":true,"temperature":273,"serial":"Existing"});
        read_nvme_details(&mut d, &root);
        assert_eq!(d["model"], "Example SSD");
        assert_eq!(d["serial"], "Existing");
        assert!(d.get("pcie").is_none());
        write("transport", "pcie\n");
        write("device/current_link_speed", "8.0 GT/s PCIe\n");
        write("device/max_link_speed", "16.0 GT/s PCIe\n");
        write("device/current_link_width", "4\n");
        write("device/max_link_width", "4\n");
        write("device/power/runtime_status", "active\n");
        read_nvme_details(&mut d, &root);
        assert_eq!(d["pcie"]["generation"], 3);
        assert_eq!(d["pcie"]["maximum"]["generation"], 4);
        assert_eq!(d["pcie"]["maximum"]["lanes"], 4);
        assert_eq!(d["temperature"], 273);
        write("hwmon5/name", "nvme\n");
        write("hwmon5/temp1_label", "Composite\n");
        write("hwmon5/temp1_input", "2850\n");
        read_nvme_details(&mut d, &root);
        assert_eq!(d["temperature"], 276.0);
        write("device/power/runtime_status", "suspended\n");
        write("hwmon5/temp1_input", "31850\n");
        read_nvme_details(&mut d, &root);
        assert_eq!(d["temperature"], 276.0);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn rotational_hints() {
        assert!(is_rotational(Some("1"), 0));
        assert!(is_rotational(Some("0"), 7200));
        assert!(is_rotational(None, -1));
        assert!(!is_rotational(None, 0));
        assert!(!is_rotational(Some("0"), 0));
    }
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
