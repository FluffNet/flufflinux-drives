//! Display-only transport information for the block device being scanned.
use super::{Json, fs, inventory, inventory::attribute, json, s};
use std::path::Path;

type Link = (&'static str, Option<f64>);

pub(super) fn add_details(drive: &mut Json) {
    let Some(block) = s(drive, "dev")
        .strip_prefix("/dev/")
        .filter(|name| !name.contains('/') && !name.starts_with('.'))
    else {
        return;
    };
    let device = Path::new("/sys/class/block").join(block).join("device");
    if block.starts_with("nvme") {
        inventory::read_nvme_details(drive, &device);
        return;
    }
    let device = device.canonicalize().ok();
    let (bus, rate) = detect(device.as_deref(), s(drive, "bus"));
    drive["bus"] = json!(bus);
    drive["linkMbps"] = json!(rate);
}

fn positive(value: &str) -> Option<f64> {
    value
        .parse::<f64>()
        .ok()
        .filter(|n| n.is_finite() && *n > 0.0)
}

// libata reports "6.0 Gbps", SAS transport reports "12.0 Gbit".
fn serial_rate(value: &str) -> Option<f64> {
    let mut fields = value.split_whitespace();
    let rate = positive(fields.next()?)?;
    matches!(fields.next()?, "Gbps" | "Gbit" | "Gb/s").then_some(rate * 1000.0)
}

fn sas_rate(port: &Path) -> Option<f64> {
    // A wide SAS port can contain several PHYs. Don't pick an arbitrary lane.
    let mut phys = fs::read_dir(port)
        .ok()?
        .flatten()
        .filter(|p| p.file_name().as_encoded_bytes().starts_with(b"phy-"));
    let phy = phys.next()?;
    if phys.next().is_some() {
        return None;
    }
    let dir = phy.path().join("sas_phy").join(phy.file_name());
    serial_rate(&attribute(&dir, "negotiated_linkrate")?)
}

fn ata_link(port: &Path, id: &str, device: &Path, hint: &str) -> Link {
    // A port multiplier has a separate link per SCSI channel. Never use its
    // upstream speed for an individual disk.
    let channel = device
        .file_name()
        .and_then(|v| v.to_str())
        .and_then(|v| v.split(':').nth(1))
        .and_then(|v| v.parse::<u32>().ok());
    let mut link = format!("link{id}");
    if port.join(format!("{link}.0")).is_dir() {
        let Some(ch) = channel else {
            return ("sata", None);
        };
        link = format!("{link}.{ch}");
    }
    let path = port.join(&link).join("ata_link").join(&link);
    if let Some(rate) = attribute(&path, "sata_spd").and_then(|v| serial_rate(&v)) {
        return ("sata", Some(rate));
    }
    let class = port
        .parent()
        .and_then(|p| attribute(p, "class"))
        .unwrap_or_default();
    if hint == "sata" || class.starts_with("0x0106") {
        ("sata", None)
    } else if matches!(hint, "ide" | "pata") || class.starts_with("0x0101") {
        ("ide", None)
    } else {
        ("", None)
    }
}

fn detect(device: Option<&Path>, hint: &str) -> Link {
    let fallback = match hint {
        "usb" => "usb",
        "sata" => "sata",
        "ide" | "pata" => "ide",
        "sas" => "sas",
        "scsi" => "scsi",
        _ => "",
    };
    let Some(device) = device else {
        return (fallback, None);
    };
    // USB mass storage and ATA also use the Linux SCSI layer. Walk outward
    // from the disk and prefer the physical transport over that generic layer.
    for parent in device.ancestors() {
        let Some(name) = parent.file_name().and_then(|v| v.to_str()) else {
            break;
        };
        if name == "devices" {
            break;
        }
        if parent.join("busnum").is_file() && parent.join("devnum").is_file() {
            return ("usb", attribute(parent, "speed").and_then(|v| positive(&v)));
        }
        if let Some(id) = name
            .strip_prefix("ata")
            .filter(|v| v.parse::<u32>().is_ok())
        {
            return ata_link(parent, id, device, hint);
        }
        if name.starts_with("end_device-")
            && let Some(port) = parent.parent()
        {
            return ("sas", sas_rate(port));
        }
        if name.starts_with("ide") && name[3..].parse::<u32>().is_ok() {
            return ("ide", None);
        }
        if name.starts_with("session") || name.starts_with("rport-") {
            return ("", None);
        }
    }
    if !hint.is_empty() {
        return (fallback, None);
    }
    if device
        .join("subsystem")
        .read_link()
        .is_ok_and(|p| p.ends_with("scsi"))
    {
        return ("scsi", None);
    }
    ("", None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn known_and_unknown_buses() {
        for bus in ["usb", "sata", "scsi", "ide", "sas"] {
            assert_eq!(detect(None, bus), (bus, None));
        }
        assert_eq!(detect(None, "pata"), ("ide", None));
        for bus in ["", "ata", "unknown", "firewire"] {
            assert_eq!(detect(None, bus), ("", None));
        }
        for speed in ["<unknown>", "0 Gbps", "NaN Gbit", "6", "disabled"] {
            assert_eq!(serial_rate(speed), None);
        }
    }

    #[test]
    fn disk_transport_uses_its_own_negotiated_link() {
        let root = std::env::temp_dir().join(format!("drives-links-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let devices = root.join("devices");
        let write = |dir: &Path, name: &str, value: &str| {
            let file = dir.join(name);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, value).unwrap();
        };
        let scsi_disk = |base: &Path| {
            let disk = base.join("host3/target3:0:0/3:0:0:0");
            fs::create_dir_all(&disk).unwrap();
            std::os::unix::fs::symlink("/sys/bus/scsi", disk.join("subsystem")).unwrap();
            disk
        };
        let hub = devices.join("usb1/1-1");
        let usb = hub.join("1-1.2");
        for dev in [&hub, &usb] {
            write(dev, "busnum", "1");
            write(dev, "devnum", "2");
        }
        write(&hub, "speed", "10000");
        let disk = scsi_disk(&usb.join("1-1.2:1.0"));
        assert_eq!(detect(Some(&disk), "scsi"), ("usb", None));
        write(&usb, "speed", "480\n");
        assert_eq!(detect(Some(&disk), "ata"), ("usb", Some(480.0)));
        write(&usb, "speed", "5000\n");
        assert_eq!(detect(Some(&disk), "usb"), ("usb", Some(5000.0)));

        let port = devices.join("pci/ata2");
        let disk = scsi_disk(&port);
        let link = port.join("link2/ata_link/link2");
        write(&link, "sata_spd_limit", "6.0 Gbps");
        write(&link, "sata_spd", "<unknown>");
        assert_eq!(detect(Some(&disk), "ata"), ("", None));
        write(&devices, "pci/class", "0x010180");
        assert_eq!(detect(Some(&disk), ""), ("ide", None));
        write(&devices, "pci/class", "0x010601");
        assert_eq!(detect(Some(&disk), ""), ("sata", None));
        write(&link, "sata_spd", "3.0 Gbps\n");
        assert_eq!(detect(Some(&disk), "ata"), ("sata", Some(3000.0)));
        write(&port, "link2.0/ata_link/link2.0/sata_spd", "1.5 Gbps");
        assert_eq!(detect(Some(&disk), ""), ("sata", Some(1500.0)));

        let port = devices.join("host0/port-0:0");
        let disk = scsi_disk(&port.join("end_device-0:0"));
        write(
            &port,
            "phy-0:0/sas_phy/phy-0:0/negotiated_linkrate",
            "12.0 Gbit\n",
        );
        assert_eq!(detect(Some(&disk), "scsi"), ("sas", Some(12000.0)));
        write(
            &port,
            "phy-0:1/sas_phy/phy-0:1/negotiated_linkrate",
            "6.0 Gbit",
        );
        assert_eq!(detect(Some(&disk), ""), ("sas", None));
        assert_eq!(
            detect(Some(&scsi_disk(&devices.join("virtio0"))), ""),
            ("scsi", None)
        );
        assert_eq!(
            detect(Some(&scsi_disk(&devices.join("session1"))), ""),
            ("", None)
        );
        fs::remove_dir_all(root).unwrap();
    }
}
