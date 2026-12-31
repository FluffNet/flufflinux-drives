use serde_json::{Value as Json, json};
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    os::unix::fs::OpenOptionsExt,
    sync::atomic::AtomicBool,
};
use zbus::{
    blocking::Connection,
    fdo::ManagedObjects,
    zvariant::{Fd, OwnedFd, OwnedObjectPath, OwnedValue, Value},
};
mod automount;
mod benchmark;
mod cleanup;
mod convert;
pub(crate) mod encryption;
mod health;
mod hybrid;
mod image_preview;
mod inventory;
mod jobs;
mod maintenance;
pub(crate) mod optical;
mod power;
mod release;
mod resize;
pub(crate) mod self_tests;
mod session;
mod settings;
pub(crate) mod transfer;
mod transport;
use automount::collisions;
use inventory::{config, get, properties, scan};
use transfer::attachment;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
type Props = HashMap<String, OwnedValue>;
type Options<'a> = HashMap<&'a str, Value<'a>>;
const SERVICE: &str = "org.freedesktop.UDisks2";
const ROOT: &str = "/org/freedesktop/UDisks2";
const MIB: u64 = 1024 * 1024;
const BTRFS_MOUNT: &str = "compress=zstd:3,noatime";
const BTRFS_HDD_MOUNT: &str = "compress=zstd:3,noatime,nossd";

// Set the type at creation. Never retag an existing EFI or recovery partition.
fn new_partition_type(table: &str, kind: &str, encrypted: bool) -> &'static str {
    match (table, kind, encrypted) {
        ("gpt", _, true) => "ca7d7ccb-63ed-4c53-861c-1742536059cc",
        ("gpt", "vfat" | "exfat" | "ntfs", false) => "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",
        ("gpt", "swap", false) => "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f",
        ("dos", "vfat", false) => "0x0c",
        ("dos", "exfat" | "ntfs", false) => "0x07",
        ("dos", "swap", false) => "0x82",
        _ => "",
    }
}

// Only pass fixed formatter arguments derived from the scanned device.
fn partition_mkfs_args(
    disk: &Json,
    kind: &str,
    size: u64,
    encrypt: bool,
) -> Result<Option<Vec<&'static str>>> {
    // Reserve the standard LUKS2 header before validating the filesystem size.
    let usable = if encrypt {
        if size <= 16 * MIB {
            return Err("This partition is too small for LUKS2 encryption.".into());
        }
        size - 16 * MIB
    } else {
        size
    };
    match kind {
        "btrfs" if usable < n(disk, "btrfsMin") => {
            Err("This partition is too small for Btrfs.".into())
        }
        "btrfs" if b(disk, "rotational") => {
            // A removable HDD can have a generic icon. Use the physical drive's
            // rotation flag even when the filesystem will be inside LUKS.
            Ok(Some(vec!["--data=single", "--metadata=dup"]))
        }
        "vfat" if size > n(disk, "fat32Max") => {
            Err("This partition is too large for FAT32. Choose another filesystem.".into())
        }
        "vfat" if size >= n(disk, "fat32Min") && usable < n(disk, "fat32Min") => {
            Err("This partition is too small for encrypted FAT32.".into())
        }
        // Smaller devices may otherwise be formatted as FAT16 by mkfs.fat.
        "vfat" if size >= n(disk, "fat32Min") => Ok(Some(vec!["-F32"])),
        _ => Ok(None),
    }
}

fn noninteractive_options() -> Options<'static> {
    Options::from([("auth.no_user_interaction", Value::from(true))])
}

fn mount_filesystem(c: &Connection, v: &Json, interactive: bool) -> zbus::Result<zbus::Message> {
    let mut opts = if interactive {
        session::options()
    } else {
        noninteractive_options()
    };
    let mount = |options: &Options<'_>| {
        let call = || {
            c.call_method(
                Some(SERVICE),
                s(v, "id"),
                Some("org.freedesktop.UDisks2.Filesystem"),
                "Mount",
                options,
            )
        };
        if interactive {
            session::invoke(c, s(v, "id"), call)
        } else {
            call()
        }
    };
    // UDisks uses the existing fstab entry verbatim.
    if !v["fstab"].is_null() || s(v, "fs") != "btrfs" {
        return mount(&opts);
    }
    let hdd = s(v, "mountDefaults") == BTRFS_HDD_MOUNT;
    opts.insert(
        "options",
        Value::from(if hdd { BTRFS_HDD_MOUNT } else { BTRFS_MOUNT }),
    );
    let result = mount(&opts);
    // Older UDisks policies may reject nossd. Leave rotation detection to
    // Btrfs in that case, without retrying authorization or other failures.
    if hdd
        && matches!(&result, Err(zbus::Error::MethodError(name, _, _))
        if name.as_str() == "org.freedesktop.UDisks2.Error.OptionNotPermitted")
    {
        opts.insert("options", Value::from(BTRFS_MOUNT));
        return mount(&opts);
    }
    result
}

fn mount_auth_result(name: &str) -> Option<Json> {
    match name.strip_prefix("org.freedesktop.UDisks2.Error.")? {
        "NotAuthorizedDismissed" => Some(json!({"mountCancelled":true})),
        "NotAuthorized" | "NotAuthorizedCanObtain" => Some(json!({"mountDenied":true})),
        _ => None,
    }
}

fn mount_partition(c: &Connection, v: &Json) -> Result<Json> {
    // Direct requests follow desktop policy, unlike background benchmarks.
    let reply = mount_filesystem(c, v, true);
    if let Err(zbus::Error::MethodError(name, _, _)) = &reply
        && let Some(result) = mount_auth_result(name.as_str())
    {
        return Ok(result);
    }
    let dir: String = reply?.body().deserialize()?;
    Ok(json!({"message":format!("Mounted at {dir}")}))
}

fn s<'a>(x: &'a Json, key: &str) -> &'a str {
    x[key].as_str().unwrap_or_default()
}
fn n(x: &Json, key: &str) -> u64 {
    x[key].as_u64().unwrap_or_default()
}
fn b(x: &Json, key: &str) -> bool {
    x[key] == true
}

fn objects(c: &Connection) -> Result<ManagedObjects> {
    Ok(c.call_method(
        Some(SERVICE),
        ROOT,
        Some("org.freedesktop.DBus.ObjectManager"),
        "GetManagedObjects",
        &(),
    )?
    .body()
    .deserialize()?)
}

pub fn watch_inventory(notify: impl Fn() -> bool) -> zbus::Result<()> {
    let connection = Connection::system()?;
    let rule = zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .sender(SERVICE)?
        .path_namespace(ROOT)?
        .build();
    let signals = zbus::blocking::MessageIterator::for_match_rule(rule, &connection, None)?;
    // Cover changes between the initial snapshot and subscription, also on reconnect.
    if !notify() {
        return Ok(());
    }
    for signal in signals {
        let signal = signal?;
        let header = signal.header();
        let changed = match header.member().map(|name| name.as_str()) {
            Some("InterfacesAdded" | "InterfacesRemoved") => true,
            // Inserting media and mounting filesystems can leave the object tree intact.
            Some("PropertiesChanged") => header.path().is_some_and(|path| {
                path.starts_with("/org/freedesktop/UDisks2/drives/")
                    || path.starts_with("/org/freedesktop/UDisks2/block_devices/")
            }),
            _ => false,
        };
        if changed && !notify() {
            break;
        }
    }
    Ok(())
}

#[cfg(test)]
fn run(
    request: &str,
    cancel: &AtomicBool,
    progress: impl Fn(Json) + Clone + Send + 'static,
) -> Result<Json> {
    run_request(&serde_json::from_str(request)?, cancel, progress)
}

pub fn run_request(
    q: &Json,
    cancel: &AtomicBool,
    progress: impl Fn(Json) + Clone + Send + 'static,
) -> Result<Json> {
    let c = Connection::system()?;
    let data = objects(&c)?;
    let drives = scan(&data);
    if s(q, "op") == "scan" {
        let mut drives = drives;
        inventory::prepare_drive_list(&mut drives);
        for drive in &mut drives {
            inventory::add_power_and_usage(&c, drive);
            transport::add_details(drive);
            health::add_details(&c, drive);
        }
        resize::annotate(&c, &mut drives);
        let mut formats: Vec<_> = [
            "ext4", "btrfs", "vfat", "exfat", "ntfs", "xfs", "ext3", "ext2",
        ]
        .into_iter()
        .filter(|kind| std::path::Path::new(&format!("/usr/bin/mkfs.{kind}")).exists())
        .collect();
        formats.extend(["swap", "empty"]);
        return Ok(json!({"drives":drives,"formats":formats,"mountNames":automount::reserved()}));
    }
    let _job = jobs::Reservation::reserve(&drives, q)?;
    let _config;
    let (data, drives) = if jobs::edits_config(&data, &drives, q)? {
        _config = jobs::CONFIG.lock().unwrap_or_else(|e| e.into_inner());
        let data = objects(&c)?;
        let drives = scan(&data);
        target(&drives, q)?;
        (data, drives)
    } else {
        (data, drives)
    };
    match execute(&c, &data, &drives, q, cancel, progress) {
        Err(error)
            if s(q, "op") == "unmount"
                && matches!(error.downcast_ref::<zbus::Error>(),
                Some(zbus::Error::MethodError(name, _, _)) if name.as_str() == "org.freedesktop.UDisks2.Error.DeviceBusy") =>
        {
            Ok(json!({"unmountBusy":true}))
        }
        Err(error) if s(q, "op") == "backup" && error.is::<transfer::ImageCancelled>() => {
            Ok(json!({"backupCancelled": true, "whole": b(q, "whole")}))
        }
        Err(error) if s(q, "op") == "attach" && error.is::<transfer::ImageCancelled>() => {
            Ok(json!({"attachCancelled":true}))
        }
        Err(error) if error.is::<transfer::ImageCancelled>() => {
            Ok(json!({"applyCancelled": true, "whole": b(q, "whole")}))
        }
        result => result,
    }
}

// Never accept an arbitrary device or mount helper from the editor. Recheck
// the requested identity against the current UDisks snapshot at apply time.
fn validate_mount(v: &Json, q: &Json) -> Result<()> {
    let dir = s(q, "label");
    let source = s(q, "mountSource");
    let kind = s(q, "mountType");
    let options = s(q, "options");
    if !b(v, "filesystem")
        || !dir.starts_with('/')
        || dir.trim_matches('/').is_empty()
        || dir.split('/').any(|part| matches!(part, "." | ".."))
        || dir.contains(char::is_control)
    {
        return Err("Choose an absolute mount path other than the root directory.".into());
    }
    automount::validate_flags(options)?;
    let existing = &v["fstab"];
    if source.is_empty()
        || source.contains(char::is_control)
        || !(source == s(existing, "source")
            || source == s(v, "dev")
            || ["uuid", "label", "partUuid"].iter().any(|k| {
                !s(v, k).is_empty() && source == format!("{}={}", k.to_uppercase(), s(v, k))
            })
            || v["mountLinks"]
                .as_array()
                .is_some_and(|links| links.iter().any(|link| link == source)))
    {
        return Err("Choose an identifier for the selected filesystem.".into());
    }
    if kind.is_empty()
        || !(kind == "auto"
            || kind == s(v, "fs")
            || kind == s(existing, "type")
            || (s(v, "fs") == "ntfs" && matches!(kind, "ntfs3" | "ntfs-3g")))
    {
        return Err("Choose a supported filesystem type.".into());
    }
    Ok(())
}

fn put_field(fields: &mut Props, key: &str, val: &str) -> Result<()> {
    fields.insert(
        key.to_owned(),
        OwnedValue::try_from(Value::from(
            std::ffi::CString::new(val)?.into_bytes_with_nul(),
        ))?,
    );
    Ok(())
}

fn execute(
    c: &Connection,
    data: &ManagedObjects,
    drives: &[Json],
    q: &Json,
    cancel: &AtomicBool,
    progress: impl Fn(Json) + Clone + Send + 'static,
) -> Result<Json> {
    let op = s(q, "op");
    macro_rules! call {
        ($id:expr,$iface:expr,$method:expr,$body:expr) => {{
            let body = &$body;
            session::invoke(c, $id, || {
                c.call_method(
                    Some(SERVICE),
                    $id,
                    Some(format!("{SERVICE}.{}", $iface).as_str()),
                    $method,
                    body,
                )
            })?
        }};
    }
    let file = s(q, "file");
    let mut opts = session::options();
    let done = json!({"ok":true});
    if matches!(op, "attach" | "newImage") {
        let saving = op == "newImage" && attachment::working_path(file) != file;
        let (f, compressed) = if op == "newImage" {
            if saving {
                transfer::blank_image_space(file)?;
            }
            (
                transfer::create_blank_image(attachment::working_path(file), request_size(q)?)?,
                false,
            )
        } else {
            attachment::open(
                file,
                s(q, "imageIdentity"),
                b(q, "readOnly"),
                cancel,
                &progress,
            )?
        };
        let ro = compressed || (op == "attach" && b(q, "readOnly"));
        opts.insert("read-only", ro.into());
        let id: OwnedObjectPath = call!(
            "/org/freedesktop/UDisks2/Manager",
            "Manager",
            "LoopSetup",
            (Fd::from(&f), opts)
        )
        .body()
        .deserialize()?;
        if (compressed || saving)
            && let Err(e) = attachment::remember(id.as_str(), &f, file, saving)
        {
            let _ = call!(id.as_str(), "Loop", "Delete", session::options());
            return Err(e);
        }
        return Ok(json!({"select":id.as_str()}));
    }
    let (disk, v) = target(drives, q)?;
    let cleanup = if matches!(op, "delete" | "format" | "initialize") {
        cleanup::Cleanup::plan(data, drives, disk, v, b(q, "whole"))
    } else {
        cleanup::Cleanup::default()
    };
    if cleanup.tear_down {
        opts.insert("tear-down", true.into());
    }
    let id = s(v, "id");
    let drive = s(disk, "drive");
    let health = if b(disk, "nvme") {
        "NVMe.Controller"
    } else {
        "Drive.Ata"
    };
    let label = s(q, "label");
    let password = s(q, "password");
    let new = s(q, "newPassword");
    let kind = s(q, "kind");
    let size = n(v, "size");
    let empty = session::options;
    match op {
        "mount" if b(v, "encrypted") => return encryption::mount(c, disk, v, password),
        "mount" => {
            // Two previously separate drives can first meet at mount time.
            if collisions::duplicate(drives, v, s(v, "label")) {
                collisions::protect(c, data, drives, disk, None, s(v, "label"))?;
            }
            return mount_partition(c, v);
        }
        "unmount" | "stopSwap" if b(v, "encrypted") => {
            let mapping = encryption::mapping(drives, v).ok_or(StaleTarget)?;
            let inner = &mapping["volumes"][0];
            if mapping["token"] != q["mappingToken"]
                || mapping["id"] != q["mappingId"]
                || inner["id"] != mapping["id"]
                || (op == "unmount" && s(inner, "mount").is_empty())
                || (op == "stopSwap" && !b(inner, "active"))
            {
                return Err(StaleTarget.into());
            }
            release::prepare(c, drives, disk, v, release::Mode::Lock)?;
        }
        "unmount" => {
            call!(id, "Filesystem", "Unmount", opts);
        }
        "startSwap" | "stopSwap" => {
            call!(
                id,
                "Swapspace",
                if op == "startSwap" { "Start" } else { "Stop" },
                opts
            );
        }
        "lock" => {
            if !b(v, "encrypted") || !b(v, "unlocked") {
                return Err(StaleTarget.into());
            }
            // Release only the selected mapping, without forcing busy mounts.
            release::prepare(c, drives, disk, v, release::Mode::Lock)?;
        }
        "passphrase" => {
            check_password(q)?;
            call!(id, "Encrypted", "ChangePassphrase", (password, new, opts));
        }
        "eject" => {
            release::prepare(c, drives, disk, disk, release::Mode::Eject)?;
            return release::eject(
                disk,
                || Ok(scan(&objects(c)?)),
                |method| {
                    call!(drive, "Drive", method, opts);
                    Ok(())
                },
            );
        }
        "closeTray" => {
            optical::close(c, disk)?;
            return Ok(optical::completed(disk, false));
        }
        "standby" | "wake" => {
            // Recheck in case the drive changed state after the menu opened.
            if inventory::standby_state(c, disk) != Some(op == "wake") {
                return Err(StaleTarget.into());
            }
            call!(
                drive,
                "Drive.Ata",
                if op == "standby" {
                    "PmStandby"
                } else {
                    "PmWakeup"
                },
                opts
            );
            if op == "wake" {
                power::verify_wake(c, disk, q)?;
            }
        }
        "detach" => {
            let info = attachment::lookup(disk);
            call!(id, "Loop", "Delete", opts);
            if let Some(info) = info
                && let Err(e) = attachment::finish(disk, &info, cancel, &progress)
            {
                return Ok(json!({"error": e.to_string(), "workingImage":disk["file"]}));
            }
        }
        "label" => {
            let set = |name: &str| -> Result<()> {
                let interface = if b(v, "swap") {
                    "Swapspace"
                } else {
                    "Filesystem"
                };
                call!(id, interface, "SetLabel", (name, empty()));
                Ok(())
            };
            automount::relabel(c, data, drives, disk, v, q, set)?;
        }
        "type" => {
            call!(id, "Partition", "SetType", (label, opts));
        }
        "flags" => {
            let flags = partition_flags(disk, v, q)?;
            call!(id, "Partition", "SetFlags", (flags, opts));
        }
        "decrypt" => return convert::decrypt(c, drives, q, progress),
        "encrypt" => return convert::run(c, drives, disk, v, q, progress),
        "delete" => {
            release::prepare(c, drives, disk, v, release::Mode::ForceUnmount)?;
            // Deleting the GPT entry removes its name with it. A separate rename
            // would lose the original label if deletion fails or is cancelled.
            call!(id, "Partition", "Delete", opts);
        }
        "check" | "repair" => {
            let repair = op == "repair";
            let inspect_map = s(v, "fs") == "exfat"
                && n(v, "number") > 0
                && size >= 32 * MIB
                && !b(disk, "ro")
                && !b(v, "ro")
                && !s(disk, "sequence").is_empty()
                && !s(v, "uuid").is_empty()
                && (cfg!(test) || std::path::Path::new(session::ENCRYPT).is_file());
            if inspect_map {
                session::ensure()?;
                target(&scan(&objects(c)?), q)?;
            }
            let revalidate = || -> Result<()> {
                target(&scan(&objects(c)?), q)?;
                Ok(())
            };
            let check = || -> Result<bool> {
                Ok(call!(id, "Filesystem", "Check", empty())
                    .body()
                    .deserialize()?)
            };
            return maintenance::run(
                repair,
                || {
                    let mut pending = false;
                    if s(v, "fs") == "ntfs" && n(v, "number") > 0 && !b(v, "ro") && !b(disk, "ro") {
                        let fd: OwnedFd = call!(id, "Block", "OpenDevice", ("r", empty()))
                            .body()
                            .deserialize()?;
                        pending =
                            resize::ntfs_pending_check(File::from(std::os::fd::OwnedFd::from(fd)))?;
                        revalidate()?;
                    }
                    // A dirty flag can pass ntfsfix -n. Still run the read-only
                    // check and propagate any tool error before allowing writes.
                    match check() {
                        Ok(clean) => Ok(clean && !pending),
                        Err(err)
                            if s(v, "fs") == "exfat"
                                && maintenance::exfat_damage(&err.to_string()) =>
                        {
                            Ok(false)
                        }
                        result => result,
                    }
                },
                || {
                    revalidate()?;
                    let repaired: bool = call!(id, "Filesystem", "Repair", empty())
                        .body()
                        .deserialize()?;
                    if !repaired {
                        return Err("The filesystem could not be repaired.".into());
                    }
                    revalidate()
                },
                |fix| {
                    if !inspect_map {
                        return Ok(true);
                    }
                    revalidate()?;
                    let mode = if fix { "repair-exfat" } else { "check-exfat" };
                    match resize::helper(disk, v, size, size, false, mode) {
                        Ok(()) => Ok(true),
                        Err(err)
                            if !fix
                                && err.to_string() == "The exFAT allocation map needs repair." =>
                        {
                            Ok(false)
                        }
                        Err(err) => Err(err),
                    }
                },
            );
        }
        "ownership" => {
            opts.insert("recursive", b(q, "recursive").into());
            call!(id, "Filesystem", "TakeOwnership", opts);
        }
        "format" | "initialize" | "create" => {
            let allowed = if op == "initialize" {
                matches!(kind, "gpt" | "dos" | "empty")
            } else {
                matches!(
                    kind,
                    "ext4"
                        | "btrfs"
                        | "xfs"
                        | "ntfs"
                        | "vfat"
                        | "exfat"
                        | "ext3"
                        | "ext2"
                        | "swap"
                        | "empty"
                )
            };
            if !allowed {
                return Err("Choose a supported format.".into());
            }
            let format_size = if op == "create" {
                let len = request_size(q)?;
                if len > size {
                    return Err("Partition exceeds available space.".into());
                }
                len
            } else {
                size
            };
            if op != "initialize"
                && let Some(args) = partition_mkfs_args(disk, kind, format_size, b(q, "encrypt"))?
            {
                opts.insert("mkfs-args", args.into());
            }
            if !label.is_empty() && !matches!(kind, "gpt" | "dos" | "empty") {
                opts.insert("label", label.into());
            }
            if op != "create" && b(q, "erase") {
                opts.insert("erase", "zero".into());
            }
            encryption::validate(q)?;
            if b(q, "encrypt") {
                opts.insert("encrypt.passphrase", new.into());
                opts.insert("encrypt.type", "luks2".into());
            }
            if matches!(kind, "ext4" | "ext3" | "ext2" | "btrfs" | "xfs") {
                opts.insert("take-ownership", true.into());
            }
            if op == "create" && b(q, "autoMount") {
                automount::check_create(drives, disk, v, q)?;
            }
            let updated = if !matches!(kind, "gpt" | "dos" | "empty" | "swap") {
                collisions::protect(c, data, drives, disk, Some(v), label)?
            } else {
                None
            };
            let drives = updated.as_deref().unwrap_or(drives);
            let disk = drives
                .iter()
                .find(|d| d["id"] == disk["id"])
                .ok_or(StaleTarget)?;
            if op == "create" {
                if !s(disk, "emptyGpt").is_empty() {
                    hybrid::prepare(c, disk, q)?;
                }
                let part_type = new_partition_type(s(disk, "table"), kind, b(q, "encrypt"));
                let created: OwnedObjectPath = call!(
                    id,
                    "PartitionTable",
                    "CreatePartitionAndFormat",
                    (
                        n(v, "offset"),
                        format_size,
                        part_type,
                        "",
                        empty(),
                        kind,
                        opts
                    )
                )
                .body()
                .deserialize()?;
                encryption::finish(c, created.as_str(), q)?;
                if b(q, "autoMount")
                    && let Err(err) = automount::finish(c, disk, v, created.as_str(), q)
                {
                    return Ok(
                        json!({"volume":created.as_str(),"mountWarning":format!("Partition created, but auto mount did not finish. {err}")}),
                    );
                }
                return Ok(json!({"volume":created.as_str()}));
            }
            // Only release volumes after validating the target, confirmation and format options.
            release::prepare(c, drives, disk, v, release::Mode::ForceUnmount)?;
            call!(id, "Block", "Format", (kind, opts));
            encryption::finish(c, id, q)?;
        }
        "resize" => {
            let len = request_size(q)?;
            resize::validate(c, disk, v, len)?;
            let exfat = s(v, "fs") == "exfat";
            if exfat || (s(v, "fs") == "xfs" && s(v, "mount").is_empty() && resize::xfs_tools()) {
                let mode = if exfat { "resize-exfat" } else { "resize-xfs" };
                // Shrink the filesystem first. Growth needs an enlarged
                // partition, so run a read-only layout check before that.
                session::ensure()?;
                target(&scan(&objects(c)?), q)?;
                if exfat || len < size {
                    resize::helper(disk, v, size, len, len > size, mode)?;
                } else {
                    let clean: bool = call!(id, "Filesystem", "Check", empty())
                        .body()
                        .deserialize()?;
                    if !clean {
                        return Err("Repair the filesystem before resizing.".into());
                    }
                }
                resize::revalidate(disk, v, q, || Ok(scan(&objects(c)?)))?;
                call!(id, "Partition", "Resize", (len, empty()));
                resize::wait_partition(c, disk, v, len)?;
                if len > size {
                    resize::helper(disk, v, len, len, false, mode).map_err(|e| {
                        format!("The partition grew but the filesystem could not be expanded. {e}")
                    })?;
                }
                return Ok(done);
            }
            let open_ntfs = || -> Result<File> {
                let fd: OwnedFd = call!(id, "Block", "OpenDevice", ("r", empty()))
                    .body()
                    .deserialize()?;
                Ok(File::from(std::os::fd::OwnedFd::from(fd)))
            };
            let ntfs_id = if s(v, "fs") == "ntfs" {
                let file = open_ntfs()?;
                let serial = resize::ntfs_boot(&file, size)?;
                resize::ntfs_ready(file)?;
                target(&scan(&objects(c)?), q)?;
                Some(serial)
            } else {
                None
            };
            let verify_boot = || -> Result<()> {
                if let Some(serial) = ntfs_id
                    && resize::ntfs_boot(&open_ntfs()?, len)? != serial
                {
                    return Err(StaleTarget.into());
                }
                Ok(())
            };
            if s(v, "mount").is_empty() {
                let clean: bool = call!(id, "Filesystem", "Check", empty())
                    .body()
                    .deserialize()?;
                if !clean {
                    return Err("Repair the filesystem before resizing.".into());
                }
                if matches!(s(v, "fs"), "ext2" | "ext3" | "ext4") {
                    // Read-only Check does not record the forced check required by resize2fs.
                    target(&scan(&objects(c)?), q)?;
                    let ready: bool = call!(id, "Filesystem", "Repair", empty())
                        .body()
                        .deserialize()?;
                    if !ready {
                        return Err("The filesystem check failed. Resize was stopped.".into());
                    }
                }
            }
            // A failed shrink must leave the original partition boundary in place.
            // Growing does the reverse, after the kernel sees the new boundary.
            target(&scan(&objects(c)?), q)?;
            if len < size {
                call!(id, "Filesystem", "Resize", (len, empty()));
                verify_boot()?;
                target(&scan(&objects(c)?), q)?;
            }
            call!(id, "Partition", "Resize", (len, empty()));
            resize::wait_partition(c, disk, v, len)?;
            if len > size {
                call!(id, "Filesystem", "Resize", (0u64, opts));
                if ntfs_id.is_some() {
                    resize::wait_partition(c, disk, v, len)?;
                    verify_boot()?;
                }
            }
            if ntfs_id.is_some() {
                // ntfsresize schedules a check even on success. Only repair
                // our own completed resize, at the verified new boundary.
                let repaired: bool = call!(id, "Filesystem", "Repair", empty())
                    .body()
                    .deserialize()?;
                if !repaired {
                    return Err("The partition was resized, but NTFS still needs a check. Run chkdsk /f in Windows.".into());
                }
                resize::wait_partition(c, disk, v, len)?;
                verify_boot()?;
                resize::ntfs_ready(open_ntfs()?)?;
            }
        }
        "selftest" => {
            call!(drive, health, "SmartSelftestStart", (kind, opts));
        }
        "abortTest" => {
            call!(drive, health, "SmartSelftestAbort", opts);
        }
        "settings" => {
            let config = settings::update(
                get(properties(data, drive, "Drive"), "Configuration"),
                &disk["settings"],
                q,
            )?;
            call!(drive, "Drive", "SetConfiguration", (config, opts));
        }
        "fstab" | "crypttab" => {
            if op == "fstab" && b(v, "ambiguousMount") {
                return Err("Drives cannot identify the owner of the saved mount point.".into());
            }
            let selected;
            let multi = op == "fstab" && b(&v["fstab"], "multiple");
            let v = if multi {
                selected = automount::select_entry(v, q)?;
                &selected
            } else {
                v
            };
            let mut entries = config(properties(data, id, "Block"))
                .into_iter()
                .filter(|x| {
                    x.0 == op && (op != "fstab" || inventory::mount_entry(&x.1) == v["fstab"])
                });
            let old = entries.next();
            if op == "fstab" && v["fstab"].is_object() && old.is_none() {
                return Err(StaleTarget.into());
            }
            if entries.next().is_some() || b(&v[op], "keyfile") {
                return Err(
                    "Multiple entries or managed key files require manual configuration.".into(),
                );
            }
            if b(q, "remove") {
                call!(
                    id,
                    "Block",
                    "RemoveConfigurationItem",
                    (old.ok_or("Entry no longer exists.")?, opts)
                );
            } else {
                let mut fields = old.as_ref().map(|x| x.1.clone()).unwrap_or_default();
                let options = s(q, "options");
                if op == "fstab" {
                    validate_mount(v, q)?;
                    automount::check_point(drives, v, label)?;
                } else if label.is_empty()
                    || label
                        .chars()
                        .chain(options.chars())
                        .any(char::is_whitespace)
                    || options.is_empty()
                    || s(v, "uuid").is_empty()
                {
                    return Err(
                        "Choose a partition with a UUID and enter a name and options without whitespace."
                            .into(),
                    );
                }
                if op == "fstab" {
                    let source = collisions::uuid_source(drives, v)?;
                    let options = automount::mount_options(c, drives, v, options)?;
                    collisions::protect(c, data, drives, disk, Some(v), s(v, "label"))?;
                    put_field(&mut fields, "fsname", &source)?;
                    put_field(&mut fields, "type", s(q, "mountType"))?;
                    put_field(&mut fields, "dir", label)?;
                    put_field(&mut fields, "opts", &options)?;
                    if old.is_none() || s(v, "backing").len() > 1 {
                        fields.insert("track-parents".into(), true.into());
                    }
                    if old.is_none() {
                        fields.insert("freq".into(), 0i32.into());
                        fields.insert("passno".into(), 0i32.into());
                    }
                } else {
                    if label.contains('/') {
                        return Err("Mapping names cannot contain a slash.".into());
                    }
                    put_field(&mut fields, "name", label)?;
                    put_field(&mut fields, "options", options)?;
                    put_field(&mut fields, "passphrase-path", "")?;
                    put_field(&mut fields, "passphrase-contents", "")?;
                }
                if let Some(old) = old {
                    call!(
                        id,
                        "Block",
                        "UpdateConfigurationItem",
                        (old, (op, fields), opts)
                    );
                } else {
                    call!(id, "Block", "AddConfigurationItem", ((op, fields), opts));
                }
            }
        }
        "backup" | "restore" | "benchmark" => {
            let restore = op == "restore";
            if op == "benchmark"
                && b(q, "automatic")
                && s(q, "mode") != "read"
                && !b(disk, "ro")
                && let Some(report) = benchmark::volume::automatic(c, disk, q, cancel, &progress)?
            {
                return Ok(report);
            }
            if op == "benchmark" && s(q, "mode") == "write" {
                return Err("No writable test area with enough free space was found.".into());
            }
            let sector = s(disk, "sector").parse::<u64>().unwrap_or(512).max(512);
            // logind releases the inhibition as soon as this descriptor drops,
            // including on cancellation. Sessions may deny inhibition.
            let _inhibit = if op != "benchmark" {
                c.call_method(
                    Some("org.freedesktop.login1"),
                    "/org/freedesktop/login1",
                    Some("org.freedesktop.login1.Manager"),
                    "Inhibit",
                    &("sleep:shutdown", "Drives", "Copying a disk image", "block"),
                )
                .ok()
                .and_then(|reply| reply.body().deserialize::<OwnedFd>().ok())
            } else {
                None
            };
            if restore && b(q, "whole") {
                // Keep metadata probes off the write path. Each operation has
                // its own channel, so late previews cannot reach another job.
                let notify = progress.clone();
                let path = file.to_owned();
                let expected = s(q, "imageIdentity").to_owned();
                let _ = std::thread::Builder::new()
                    .name("image-preview".into())
                    .spawn(move || {
                        let layout = transfer::preview(&path, &expected, size, sector);
                        notify(json!({"imagePreview":layout}));
                    });
            }
            let source = if restore {
                let image = transfer::Image::open(
                    file,
                    s(q, "imageIdentity"),
                    size,
                    sector,
                    cancel,
                    &progress,
                )?;
                // Checking a large XZ stream may take minutes. Revalidate the
                // confirmed target and its mount state before opening it.
                target(&scan(&objects(c)?), q)?;
                Some(image)
            } else {
                None
            };
            // Whole disks and their partitions can cache different versions
            // of the same sectors. After syncfs, bypass the block cache for
            // backups. Only a live, read-only copy can share a mounted source.
            let flags = libc::O_CLOEXEC
                | match op {
                    "benchmark" => libc::O_DIRECT,
                    "backup" if b(v, "busy") => libc::O_DIRECT,
                    "backup" => libc::O_DIRECT | libc::O_EXCL,
                    _ => libc::O_EXCL,
                };
            opts.insert("flags", flags.into());
            let fd: OwnedFd = call!(
                id,
                "Block",
                "OpenDevice",
                (if restore { "w" } else { "r" }, opts)
            )
            .body()
            .deserialize()?;
            let mut device = File::from(std::os::fd::OwnedFd::from(fd));
            if op == "benchmark" {
                return benchmark::run(device, size, q, cancel, progress, None);
            }
            // Removable media can change before UDisks updates its cache.
            use std::io::{Seek, SeekFrom};
            if device.seek(SeekFrom::End(0))? != size {
                return Err(
                    "The device size changed. Check the selected media and try again.".into(),
                );
            }
            device.rewind()?;
            if op == "backup" {
                target(&scan(&objects(c)?), q)?;
            }
            if let Some(source) = source {
                let result = source.apply(device, cancel, &progress);
                let rescan = session::invoke(c, id, || {
                    c.call_method(
                        Some(SERVICE),
                        id,
                        Some("org.freedesktop.UDisks2.Block"),
                        "Rescan",
                        &empty(),
                    )
                });
                result?;
                rescan?;
            } else {
                return transfer::create(device, file, size, sector, cancel, &progress);
            }
        }
        _ => return Err("Unknown operation.".into()),
    }
    if let Err(err) = cleanup.finish(c, disk) {
        return Ok(json!({"ok":true,"mountWarning":err.to_string()}));
    }
    Ok(done)
}

// QML numbers cannot represent all 64-bit flag combinations. Merge only the
// switches the user edited into the freshly validated partition flags.
fn partition_flags(disk: &Json, v: &Json, q: &Json) -> Result<u64> {
    let Some(changes) = q.get("flagChanges") else {
        return Ok(s(q, "label").parse()?);
    };
    let mut flags = s(v, "flags").parse::<u64>()?;
    for (key, value) in changes.as_object().ok_or("Invalid partition flags.")? {
        let bit = key.parse::<u32>()?;
        match (s(disk, "table"), bit) {
            ("gpt", 0 | 2 | 60 | 62 | 63) | ("dos", 7) => {}
            _ => return Err("Invalid partition flag for this partition table.".into()),
        }
        if value.as_bool().ok_or("Invalid partition flag value.")? {
            flags |= 1_u64 << bit;
        } else {
            flags &= !(1_u64 << bit);
        }
    }
    Ok(flags)
}

fn request_size(q: &Json) -> Result<u64> {
    n(q, "mib")
        .checked_mul(MIB)
        .filter(|x| *x > 0)
        .ok_or_else(|| "Enter a positive size in MiB.".into())
}
fn check_password(q: &Json) -> Result<()> {
    if s(q, "newPassword").is_empty() || s(q, "newPassword") != s(q, "repeat") {
        return Err("Enter matching, nonempty passphrases.".into());
    }
    Ok(())
}

#[derive(Debug)]
pub struct StaleTarget;

impl std::fmt::Display for StaleTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("The selected storage target is no longer current.")
    }
}

impl std::error::Error for StaleTarget {}

fn target<'a>(drives: &'a [Json], q: &Json) -> Result<(&'a Json, &'a Json)> {
    let disk = drives
        .iter()
        .find(|x| x["id"] == q["disk"] && x["token"] == q["token"] && x["token"].is_string())
        .ok_or(StaleTarget)?;
    let v = if b(q, "whole") {
        disk
    } else {
        disk["volumes"]
            .as_array()
            .and_then(|vs| vs.iter().find(|x| x["key"] == q["key"]))
            .ok_or(StaleTarget)?
    };
    let op = s(q, "op");
    if !b(q, "whole")
        && matches!(
            op,
            "initialize"
                | "eject"
                | "closeTray"
                | "detach"
                | "standby"
                | "wake"
                | "settings"
                | "selftest"
                | "abortTest"
        )
    {
        return Err("Select the entire drive.".into());
    }
    if matches!(op, "selftest" | "abortTest") {
        if !b(disk, "smartEnabled") || !(b(disk, "ata") || b(disk, "nvme")) {
            return Err("SMART self-tests are unavailable on this drive.".into());
        }
        if op == "selftest" && !matches!(s(q, "kind"), "short" | "extended") {
            return Err("Choose a short or extended self-test.".into());
        }
        if (op == "abortTest") != (s(disk, "testStatus") == "inprogress") {
            return Err(StaleTarget.into());
        }
    }
    if (op == "create") != b(v, "free") || b(v, "container") {
        return Err("Select a suitable partition or free space.".into());
    }
    // A blank loop image can be initialized directly. Unknown partitions
    // and bare physical disks must go through delete or drive initialization.
    if op == "format"
        && s(v, "fs").is_empty()
        && !b(v, "encrypted")
        && !b(v, "swap")
        && (n(v, "number") != 0 || s(disk, "file").is_empty() || v["id"] != disk["id"])
    {
        return Err("Select a suitable partition or free space.".into());
    }
    if op == "delete" && (n(v, "number") == 0 || s(v, "dev").is_empty() || v["id"] == disk["id"]) {
        return Err("Select a partition to delete.".into());
    }
    if b(q, "whole")
        && !matches!(
            op,
            "initialize"
                | "benchmark"
                | "backup"
                | "restore"
                | "eject"
                | "closeTray"
                | "detach"
                | "standby"
                | "wake"
                | "selftest"
                | "abortTest"
                | "settings"
        )
    {
        return Err("Choose an individual partition.".into());
    }
    if op == "benchmark" && b(q, "writeTest") {
        return Err("Raw write benchmarks are not supported.".into());
    }
    let protected = matches!(
        op,
        "format"
            | "initialize"
            | "restore"
            | "delete"
            | "encrypt"
            | "decrypt"
            | "resize"
            | "repair"
            | "label"
            | "type"
            | "flags"
            | "ownership"
            | "passphrase"
            | "crypttab"
            | "fstab"
            | "create"
    );
    if protected && (b(v, "ro") || b(v, "system") || b(disk, "ro")) {
        return Err("The selected drive or partition is read-only or in use by the system.".into());
    }
    if op == "closeTray" && !optical::empty_tray(disk) {
        return Err(StaleTarget.into());
    }
    if op == "eject" && (!(b(disk, "eject") || b(disk, "power")) || s(disk, "drive").len() <= 1) {
        return Err("This drive does not support ejecting media.".into());
    }
    if b(v, "system") && matches!(op, "unmount" | "lock" | "standby" | "eject" | "closeTray") {
        return Err("System partition in use.".into());
    }
    if !s(v, "mount").is_empty() {
        match op {
            "repair" => {
                return Err("Unmount this partition to check and repair filesystem errors.".into());
            }
            "check" => return Err("Unmount this partition to check for filesystem errors.".into()),
            _ => {}
        }
    }
    if b(v, "busy")
        && matches!(
            op,
            "restore" | "check" | "repair" | "detach" | "standby" | "type" | "flags" | "startSwap"
        )
    {
        return Err(
            "Unmount the affected partitions, deactivate swap and lock encrypted partitions first."
                .into(),
        );
    }
    if matches!(
        op,
        "initialize"
            | "format"
            | "restore"
            | "delete"
            | "encrypt"
            | "decrypt"
            | "create"
            | "resize"
            | "repair"
            | "label"
            | "type"
            | "flags"
            | "ownership"
            | "fstab"
            | "crypttab"
    ) && s(q, "confirm") != s(if b(v, "free") { disk } else { v }, "dev")
    {
        return Err("Confirm the exact device path.".into());
    }
    Ok((disk, v))
}
#[cfg(test)]
mod tests;
