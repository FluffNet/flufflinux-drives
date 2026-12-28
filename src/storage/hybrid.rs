//! A hybrid installer can leave ISO9660 metadata outside all partitions.
//! UDisks hides its GPT interface when the last partition disappears.
use super::*;
use std::{
    io::{Seek, SeekFrom},
    os::unix::fs::{FileExt, FileTypeExt, MetadataExt},
    path::Path,
    process::Command,
    time::Duration,
};

// Inventory must never open the device, authenticate, or change a signature.
pub(super) fn empty_gpt(disk: &Json) -> Option<String> {
    if s(disk, "fs") != "iso9660"
        || b(disk, "busy")
        || b(disk, "ro")
        || s(disk, "sequence").is_empty()
        || n(disk, "size") < 4 * MIB
    {
        return None;
    }
    let dev = s(disk, "dev").strip_prefix("/dev/")?;
    if dev.contains('/') {
        return None;
    }
    let sys = Path::new("/sys/class/block").join(dev);
    if fs::read_to_string(sys.join("partscan")).ok()?.trim() != "1" {
        return None;
    }
    // During a rescan, kernel partition nodes may precede UDisks objects.
    for entry in fs::read_dir(&sys).ok()? {
        let entry = entry.ok()?;
        if entry.file_type().ok()?.is_dir() && entry.path().join("partition").try_exists().ok()? {
            return None;
        }
    }
    let number = fs::read_to_string(sys.join("dev")).ok()?;
    let props = fs::read_to_string(format!("/run/udev/data/b{}", number.trim())).ok()?;
    let value = |prefix| props.lines().find_map(|line| line.strip_prefix(prefix));
    if value("E:ID_PART_TABLE_TYPE=")? != "gpt" || value("E:ID_FS_TYPE=")? != "iso9660" {
        return None;
    }
    Some(value("E:ID_PART_TABLE_UUID=")?.to_owned()).filter(|uuid| !uuid.is_empty())
}

const MAGIC: u64 = 0x8001;

// Probe both GPT copies using the same system utility as image previews.
// A sandboxed desktop user can read the authorized fd but cannot reopen
// /dev/sdX via /proc/self/fd, so pass only the two metadata regions.
fn verify(file: &File, disk: &Json) -> Result<()> {
    let size = n(disk, "size");
    let sector = s(disk, "sector").parse::<u64>()?;
    if size < 4 * MIB || !matches!(sector, 512 | 4096) {
        return Err(StaleTarget.into());
    }
    let snapshot = image_preview::memory_file().ok_or("Unable to inspect the partition table.")?;
    snapshot.set_len(size)?;
    let mut bytes = vec![0; MIB as usize];
    for offset in [0, size - MIB] {
        file.read_exact_at(&mut bytes, offset)?;
        snapshot.write_all_at(&bytes, offset)?;
    }
    let info = image_preview::probe(
        Command::new("/usr/bin/sfdisk").args(["--json", "--sector-size", &sector.to_string()]),
        &snapshot,
    )
    .ok_or("Unable to verify the empty partition table.")?;
    let pt = &info["partitiontable"];
    // Do not touch a signature embedded in a nonstandard GPT entry array.
    let mut header = [0; 92];
    snapshot.read_exact_at(&mut header, sector)?;
    let entries_lba = u64::from_le_bytes(header[72..80].try_into()?);
    let count = u32::from_le_bytes(header[80..84].try_into()?);
    let stride = u32::from_le_bytes(header[84..88].try_into()?);
    let entries_end = entries_lba
        .checked_mul(sector)
        .and_then(|at| at.checked_add(u64::from(count) * u64::from(stride)));
    let mut magic = [0; 5];
    file.read_exact_at(&mut magic, MAGIC)?;
    if &magic != b"CD001"
        || &header[..8] != b"EFI PART"
        || entries_lba < 2
        || count == 0
        || stride < 128
        || entries_end.is_none_or(|end| end > MAGIC)
        || s(pt, "label") != "gpt"
        || !s(pt, "id").eq_ignore_ascii_case(s(disk, "emptyGpt"))
        || n(pt, "sectorsize") != sector
        || s(pt, "unit") != "sectors"
        || !(2..=MIB / sector).contains(&n(pt, "firstlba"))
        || n(pt, "lastlba") < (size - MIB) / sector
        || pt
            .get("partitions")
            .is_some_and(|v| v.as_array().is_none_or(|parts| !parts.is_empty()))
    {
        return Err(StaleTarget.into());
    }
    Ok(())
}

// Only after the user requests Create, remove the five-byte ISO signature
// so UDisks exposes the existing GPT. Never reformat or replace the table.
pub(super) fn prepare(c: &Connection, disk: &Json, q: &Json) -> Result<()> {
    let id = s(disk, "id");
    let mut opts = session::options();
    opts.insert("flags", (libc::O_EXCL | libc::O_CLOEXEC).into());
    let fd: OwnedFd = session::invoke(c, id, || {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "OpenDevice",
            &("rw", &opts),
        )
    })?
    .body()
    .deserialize()?;
    let mut file = File::from(std::os::fd::OwnedFd::from(fd));
    target(&scan(&objects(c)?), q)?;
    let meta = file.metadata()?;
    if !meta.file_type().is_block_device()
        || meta.rdev() != fs::metadata(s(disk, "dev"))?.rdev()
        || file.seek(SeekFrom::End(0))? != n(disk, "size")
    {
        return Err(StaleTarget.into());
    }
    verify(&file, disk)?;
    file.write_all_at(&[0; 5], MAGIC)?;
    file.sync_all()?;
    drop(file);
    session::invoke(c, id, || {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "Rescan",
            &session::options(),
        )
    })?;
    for _ in 0..30 {
        let data = objects(c)?;
        if properties(&data, id, "PartitionTable").is_some() {
            let drives = scan(&data);
            let current = drives
                .iter()
                .find(|d| d["id"] == disk["id"])
                .ok_or(StaleTarget)?;
            if [
                "sequence", "serial", "dev", "size", "drive", "table", "volumes",
            ]
            .iter()
            .any(|key| current[*key] != disk[*key])
                || b(current, "busy")
                || b(current, "system")
                || b(current, "ro")
            {
                return Err(StaleTarget.into());
            }
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    Err("The partition table did not refresh. Try creating the partition again.".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "read-only inventory check for an unmounted USB with an empty hybrid GPT"]
    fn empty_hybrid_inventory() -> Result<()> {
        let dev = std::env::var("DRIVES_EMPTY_GPT_DEVICE")?;
        let c = Connection::system()?;
        let disk = scan(&objects(&c)?)
            .into_iter()
            .find(|d| s(d, "dev") == dev)
            .ok_or(StaleTarget)?;
        assert_eq!(disk["table"], "gpt");
        let rows = disk["volumes"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert!(b(&rows[0], "free") && !s(&disk, "emptyGpt").is_empty());
        println!("{} free bytes on {}", rows[0]["size"], dev);
        Ok(())
    }

    #[test]
    fn verify_requires_empty_gpt_matching_id_and_iso_magic() {
        let file = image_preview::memory_file().unwrap();
        let size = 128 * MIB;
        file.set_len(size).unwrap();
        let make = |script: &[u8]| {
            use std::io::Write;
            let mut child = Command::new("/usr/bin/sfdisk")
                .args(["--quiet", "--wipe", "never", "/proc/self/fd/2"])
                .stdin(std::process::Stdio::piped())
                .stderr(file.try_clone().unwrap())
                .spawn()
                .unwrap();
            child.stdin.take().unwrap().write_all(script).unwrap();
            assert!(child.wait().unwrap().success());
        };
        make(b"label: gpt\n");
        let data =
            image_preview::probe(Command::new("/usr/bin/sfdisk").arg("--json"), &file).unwrap();
        let mut disk = json!({"size":size,"sector":"512","emptyGpt":data["partitiontable"]["id"]});
        assert!(verify(&file, &disk).is_err());
        file.write_all_at(b"CD001", MAGIC).unwrap();
        verify(&file, &disk).unwrap();
        disk["emptyGpt"] = json!("replacement");
        assert!(verify(&file, &disk).is_err());
        make(b"label: gpt\nstart=2048,size=65536\n");
        let data =
            image_preview::probe(Command::new("/usr/bin/sfdisk").arg("--json"), &file).unwrap();
        disk["emptyGpt"] = data["partitiontable"]["id"].clone();
        file.write_all_at(b"CD001", MAGIC).unwrap();
        assert!(verify(&file, &disk).is_err());
    }

    #[test]
    #[ignore = "requires a disposable loop device containing an empty GPT and ISO metadata"]
    fn create_on_empty_hybrid() -> Result<()> {
        let image = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?.join("sparse.img");
        let connection = Connection::system()?;
        let current = || -> Result<Json> {
            scan(&objects(&connection)?)
                .into_iter()
                .find(|d| {
                    s(d, "file") == image.to_str().unwrap() && s(d, "dev").starts_with("/dev/loop")
                })
                .ok_or_else(|| "Test loop missing".into())
        };
        let disk = current()?;
        let gap = &disk["volumes"][0];
        assert_eq!(disk["table"], "gpt", "{disk}");
        assert!(b(gap, "free") && !s(&disk, "emptyGpt").is_empty());
        let q = json!({"op":"create","whole":false,"disk":disk["id"],"token":disk["token"],
            "key":gap["key"],"confirm":disk["dev"],"kind":"vfat","mib":64});
        run(&q.to_string(), &AtomicBool::new(false), |_| {})?;
        std::thread::sleep(Duration::from_millis(500));
        let after = current()?;
        assert_eq!(after["table"], "gpt");
        assert_eq!(after["volumes"][0]["fs"], "vfat");
        assert!(b(&after["volumes"][1], "free"));
        Ok(())
    }
}
