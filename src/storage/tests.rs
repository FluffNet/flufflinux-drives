use super::*;

fn send(q: Json) -> Result<Json> {
    run(&q.to_string(), &AtomicBool::new(false), |_| {})
}

// The disposable images live in the same directory. Serialize only setup
// on that host filesystem, then exercise the actual per-device scheduler.
fn new_test_disk(path: &std::path::Path, mib: u64) -> Result<Json> {
    static SETUP: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = SETUP.lock().unwrap();
    send(json!({"op":"newImage","file":path,"mib":mib}))
}

#[test]
#[ignore = "Disposable VM with UDisks, LUKS2 and a fresh DRIVES_TEST_DIR"]
fn writable_encrypted_image() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let kind = std::env::var("DRIVES_TEST_FS").unwrap_or_else(|_| "ext4".into());
    assert!(matches!(kind.as_str(), "ext4" | "btrfs"));
    let image = dir.join("vault.img");
    let archive = dir.join("vault.img.xz");
    let mut expected = String::new();
    for cycle in 0..6 {
        let attached = if cycle == 0 {
            new_test_disk(&image, 256)?
        } else {
            let info = transfer::inspect(image.to_str().unwrap())?;
            send(
                json!({"op":"attach","file":image,"readOnly":false,"imageIdentity":info["identity"]}),
            )?
        };
        let id = &attached["select"];
        let action = |op: &str, extra: Json| -> Result<Json> {
            std::thread::sleep(std::time::Duration::from_millis(400));
            let scan = send(json!({"op":"scan"}))?;
            let d = scan["drives"]
                .as_array()
                .unwrap()
                .iter()
                .find(|d| {
                    d["id"] == *id
                        && s(d, "dev").starts_with("/dev/loop")
                        && d["file"] == json!(image)
                })
                .ok_or("missing test image")?;
            let whole = matches!(op, "initialize" | "detach");
            let v = &d["volumes"][0];
            let mut q = json!({"op":op,"disk":id,"whole":whole,"token":d["token"],"key":v["key"],
                "confirm":if whole || b(v,"free") { &d["dev"] } else { &v["dev"] }});
            if let Some(mapping) = v.get("cleartext").filter(|m| m.is_object()) {
                q["mappingId"] = mapping["id"].clone();
                q["mappingToken"] = mapping["token"].clone();
            }
            q.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            send(q)
        };
        let result = (|| -> Result<()> {
            if cycle == 0 {
                action("initialize", json!({"kind":"gpt"}))?;
                action(
                    "create",
                    json!({"kind":kind,"mib":200,"encrypt":true,"newPassword":"test1","repeat":"test1"}),
                )?;
                action("lock", json!({}))?;
            }
            if !b(&action("mount", json!({}))?, "passwordRequired") {
                return Err("Expected a locked partition".into());
            }
            let mounted = action("mount", json!({"password":"test1"}))?;
            let path = std::path::Path::new(
                s(&mounted, "message")
                    .strip_prefix("Mounted at ")
                    .ok_or("unlock failed")?,
            )
            .join("proof.txt");
            if cycle > 0 && fs::read_to_string(&path)? != expected {
                return Err("Encrypted image contents changed".into());
            }
            expected.push_str(&format!("edit {cycle}\n"));
            fs::write(path, &expected)?;
            if cycle % 2 == 1 {
                // Reproduce an external unmount that left the LUKS device unlocked.
                let c = Connection::system()?;
                let drives = scan(&objects(&c)?);
                let disk = drives
                    .iter()
                    .find(|d| d["id"] == *id && d["file"] == json!(image))
                    .ok_or(StaleTarget)?;
                let inner = encryption::mapping(&drives, &disk["volumes"][0]).ok_or(StaleTarget)?;
                c.call_method(
                    Some(SERVICE),
                    s(inner, "id"),
                    Some("org.freedesktop.UDisks2.Filesystem"),
                    "Unmount",
                    &Options::new(),
                )?;
                let fresh = scan(&objects(&c)?);
                let clear = fresh
                    .iter()
                    .find(|d| d["id"] == inner["id"])
                    .ok_or(StaleTarget)?;
                assert!(s(clear, "mount").is_empty());
            }
            Ok(())
        })();
        if result.is_err() {
            let _ = action("unmount", json!({}));
            let _ = action("lock", json!({}));
        }
        let detached = action("detach", json!({}));
        result?;
        detached?;
        assert!(image.exists() && !archive.exists());
        println!("{kind} encrypted write and detach {}", cycle + 1);
    }
    fs::remove_file(image)?;
    Ok(())
}

#[test]
#[ignore = "VM only: UDisks, fresh DRIVES_TEST_DIR, DRIVES_TEST_FS=ext4 or btrfs"]
fn parallel_mixed_operations() {
    std::thread::scope(|scope| {
        scope.spawn(|| resize_round_trip().unwrap());
        scope.spawn(|| eject_format_and_delete_mounted_partitions().unwrap());
        scope.spawn(|| benchmark_temporary_partition().unwrap());
        stress_inventory();
    });
}

// Requires a freshly created 200 MiB LUKS2 test partition with a single
// ext4 filesystem, a unique outer UUID and a disposable test passphrase.
#[test]
#[ignore = "decrypts a disposable LUKS2 fixture selected by UUID"]
fn remove_encryption() -> Result<()> {
    let uuid = std::env::var("DRIVES_TEST_LUKS_UUID")?;
    let pass = std::env::var("DRIVES_TEST_PASSPHRASE")?;
    assert_eq!(uuid.len(), 36);
    assert!(!pass.is_empty());
    let c = Connection::system()?;
    let current = || -> Result<Json> {
        let drives = scan(&objects(&c)?);
        let mut requests = vec![];
        for d in &drives {
            for v in d["volumes"].as_array().into_iter().flatten() {
                if s(v, "uuid") != uuid {
                    continue;
                }
                assert_eq!(n(v, "size"), 200 * MIB);
                assert!(b(v, "encrypted") && !v["crypttab"].is_object());
                let mut q = json!({"op":"decrypt","disk":d["id"],"token":d["token"],"key":v["key"],"confirm":v["dev"]});
                if let Some(child) = encryption::mapping(&drives, v) {
                    assert!(!s(&child["volumes"][0], "mount").is_empty());
                    q["mappingId"] = child["id"].clone();
                    q["mappingToken"] = child["token"].clone();
                }
                requests.push(q);
            }
        }
        assert_eq!(requests.len(), 1);
        Ok(requests.pop().unwrap())
    };
    let mut q = current()?;
    let mut stale = q.clone();
    stale["confirm"] = json!("/dev/invalid");
    assert!(send(stale).is_err());
    q["password"] = json!("wrong-test-password");
    assert_eq!(send(q.clone())?["incorrectPassphrase"], true);
    assert_eq!(q["mappingToken"], current()?["mappingToken"]);
    let using_tpm = std::env::var_os("DRIVES_TEST_USE_TPM").is_some();
    q["password"] = json!("");
    if !using_tpm {
        assert_eq!(send(q.clone())?["passwordRequired"], true);
        q["password"] = json!(pass);
    }
    let result = send(q)?;
    assert_eq!(result["message"], "Partition decrypted.");
    Ok(())
}

#[test]
#[ignore = "checks and repairs only a disposable loop partition"]
fn filesystem_maintenance() -> Result<()> {
    let file = fs::canonicalize(std::env::var("DRIVES_TEST_IMAGE")?)?;
    let c = Connection::system()?;
    let disks = scan(&objects(&c)?);
    let d = disks
        .iter()
        .find(|d| {
            s(d, "id").starts_with("/org/freedesktop/UDisks2/block_devices/loop")
                && s(d, "file") == file.to_str().unwrap()
        })
        .ok_or("Missing test loop")?;
    let v = &d["volumes"][0];
    assert_eq!(n(v, "number"), 1);
    assert!(b(v, "filesystem"));
    let mut q = json!({"op":"repair","disk":d["id"],"key":v["key"],"token":d["token"]});
    if let Ok(reason) = std::env::var("DRIVES_EXPECT_BLOCKED") {
        let expected = match reason.as_str() {
            "mounted" => "Unmount this partition to check and repair filesystem errors.",
            "hibernated" => "Windows is hibernated.",
            _ => panic!("Unexpected test condition"),
        };
        assert_eq!(b(v, "busy"), reason == "mounted");
        q["confirm"] = v["dev"].clone();
        let error = send(q).unwrap_err().to_string();
        assert!(error.contains(expected), "{error}");
        println!("{error}");
        return Ok(());
    }
    assert!(!b(v, "busy"));
    assert!(send(q.clone()).is_err());
    q["confirm"] = v["dev"].clone();
    let result = send(q)?;
    println!("{} {}", v["fs"], result["message"]);
    assert_eq!(
        result["message"],
        if std::env::var_os("DRIVES_EXPECT_REPAIR").is_some() {
            "Filesystem repaired and verified."
        } else {
            "No filesystem errors found."
        }
    );
    Ok(())
}

#[test]
fn validate_mount_configuration() {
    let v = json!({"filesystem":true,"fs":"ext4","uuid":"abc","label":"Work disk",
        "dev":"/dev/test1","partUuid":"def","mountLinks":["/dev/disk/by-id/test"]});
    let mut q = json!({"mountType":"auto","options":"nosuid,nodev,nofail,noauto,x-gvfs-show","label":"/mnt/Work דיסק"});
    for source in [
        "UUID=abc",
        "/dev/test1",
        "LABEL=Work disk",
        "PARTUUID=def",
        "/dev/disk/by-id/test",
    ] {
        q["mountSource"] = json!(source);
        validate_mount(&v, &q).unwrap();
    }
    for (key, value) in [
        ("label", "/"),
        ("label", "//"),
        ("label", "/mnt/.."),
        ("label", "/mnt/./dir"),
        ("label", "relative"),
        ("label", "/mnt/a\nb"),
        ("mountType", "other"),
        ("mountSource", "/dev/test2"),
        ("mountSource", "UUID=xyz"),
        ("options", "defaults, nofail"),
        ("options", "rw,,nodev"),
        ("options", ""),
    ] {
        let mut bad = q.clone();
        bad[key] = json!(value);
        assert!(validate_mount(&v, &bad).is_err());
    }
}

#[test]
#[ignore = "disposable VM only: temporarily adds one loop partition to fstab via UDisks"]
fn mount_configuration_round_trip() -> Result<()> {
    use std::process::Command;
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let image = dir.join("mount-test.img");
    // The test loop has 512-byte sectors. Read partition 1's name in both
    // GPTs directly, even after the partition disappears from UDisks.
    let verify_gpt_name = |expected: &str| -> Result<()> {
        use std::os::unix::fs::FileExt;
        let file = fs::File::open(&image)?;
        let mut wanted = [0; 72];
        for (pair, unit) in wanted
            .as_chunks_mut::<2>()
            .0
            .iter_mut()
            .zip(expected.encode_utf16())
        {
            pair.copy_from_slice(&unit.to_le_bytes());
        }
        for header in [512, file.metadata()?.len() - 512] {
            let mut lba = [0; 8];
            file.read_exact_at(&mut lba, header + 72)?;
            let mut name = [0; 72];
            file.read_exact_at(&mut name, u64::from_le_bytes(lba) * 512 + 56)?;
            if name != wanted {
                return Err(format!(
                    "unexpected GPT name at header {header}, expected {expected:?}"
                )
                .into());
            }
        }
        Ok(())
    };
    let created = send(json!({"op":"newImage","file":image,"mib":320}))?;
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let snapshot = || -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(450));
        let scan = send(json!({"op":"scan"}))?;
        let d = scan["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
            .ok_or("missing test image")?;
        Ok(d.clone())
    };
    let action = |op: &str, extra: Json| -> Result<Json> {
        let d = snapshot()?;
        let v = &d["volumes"][0];
        let whole = matches!(op, "initialize" | "detach");
        let mut q = json!({"op":op,"whole":whole,"disk":id,"token":d["token"],"key":v["key"],
            "confirm":if whole||b(v,"free"){&d["dev"]}else{&v["dev"]}});
        q.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        send(q)
    };
    let point = format!("/mnt/drivesmounttest{}", std::process::id());
    let new_label = format!("Backup{}", std::process::id());
    let new_point = format!("/mnt/{new_label}");
    if std::path::Path::new(&new_point).exists() {
        return Err("test path already exists".into());
    }
    fs::create_dir(&point)?;
    let result = (|| -> Result<()> {
        action("initialize", json!({"kind":"gpt"}))?;
        if action("create",json!({"kind":"ext4","mib":96,"autoMount":true,"mountPoint":point,"mountSource":"uuid"})).is_ok(){
            return Err("accepted existing directory".into());
        }
        fs::remove_dir(&point)?;
        for (kind, source) in [("ext4", "label"), ("btrfs", "uuid"), ("ext4", "mapper")] {
            let encrypted = source == "mapper";
            let result = action(
                "create",
                json!({"kind":kind,"mib":220,"label":"DrivesTest","autoMount":true,"mountPoint":point,"mountSource":source,
                    "encrypt":encrypted,"newPassword":"test","repeat":"test"}),
            )?;
            let d = snapshot()?;
            let outer = &d["volumes"][0];
            let part = if encrypted {
                &outer["cleartext"]
            } else {
                outer
            };
            if !result["mountWarning"].is_null()
                || part["mount"] != point
                || part["fstab"]["dir"] != point
                || part["fstab"]["source"] != format!("UUID={}", s(part, "uuid"))
                || !b(outer, "managedMount")
                || (kind == "btrfs" && !s(&part["fstab"], "options").contains(BTRFS_MOUNT))
            {
                return Err(format!(
                    "auto mount failed {result}, {:?}, managed {:?}",
                    part["fstab"], outer["managedMount"]
                )
                .into());
            }
            println!("created and mounted {kind} by UUID (request: {source})");
            // Neither a mount path nor a symlink to a cleartext mapping may
            // become the destination of an image of its own backing device.
            let link = dir.join("mounted-link");
            std::os::unix::fs::symlink(&point, &link)?;
            for whole in [false, true] {
                let invalid = link.join("recursive.img.xz");
                let error = send(
                    json!({"op":"backup","disk":id,"key":outer["key"],"token":d["token"],
                    "whole":whole,"file":invalid}),
                )
                .err()
                .ok_or("accepted target on source")?;
                if !error.to_string().contains("outside") || invalid.exists() {
                    return Err(format!("wrong self-copy rejection: {error}").into());
                }
            }
            fs::remove_file(link)?;
            if !encrypted {
                let held = File::open(&point)?;
                let response = action("unmount", json!({}))?;
                if !b(&response, "unmountBusy") || snapshot()?["volumes"][0]["mount"] != point {
                    return Err("expected a busy partition to stay mounted".into());
                }
                drop(held);
                println!("verified busy unmount on {kind}");
            }
            let rename = |dir: &str| {
                let mut args = json!({"label":new_label,"mountPoint":dir});
                if encrypted {
                    for key in ["token", "key"] {
                        args[key] = part[key].clone();
                    }
                    args["backingToken"] = d["token"].clone();
                    args["disk"] = part["id"].clone();
                    args["confirm"] = part["dev"].clone();
                }
                action("label", args)
            };
            fs::create_dir(&new_point)?;
            let collision = rename(&new_point);
            fs::remove_dir(&new_point)?;
            if collision.is_ok() {
                return Err("accepted an occupied destination".into());
            }
            if source == "label" {
                // Claim the path between SetLabel and the configuration write.
                // Exercise rollback without changing the filesystem UUID.
                let c = Connection::system()?;
                let data = objects(&c)?;
                let failed = automount::relabel(
                    &c,
                    &data,
                    &scan(&data),
                    &d,
                    part,
                    &json!({"label":new_label,"mountPoint":new_point}),
                    |name| {
                        c.call_method(
                            Some(SERVICE),
                            s(part, "id"),
                            Some("org.freedesktop.UDisks2.Filesystem"),
                            "SetLabel",
                            &(name, Options::new()),
                        )?;
                        if name == new_label {
                            fs::create_dir(&new_point)?;
                        }
                        Ok(())
                    },
                );
                fs::remove_dir(&new_point)?;
                let restored = snapshot()?;
                let volume = &restored["volumes"][0];
                if failed.is_ok()
                    || volume["label"] != part["label"]
                    || volume["fstab"] != part["fstab"]
                {
                    return Err("failed to roll back a mount path collision".into());
                }
                println!("verified rollback after a late mount path collision");
            }
            rename(&new_point)?;
            let after = snapshot()?;
            let mut changed = &after["volumes"][0];
            if encrypted {
                changed = &changed["cleartext"];
            }
            let mut expected = part["fstab"].clone();
            expected["dir"] = json!(new_point);
            expected["source"] = json!(format!("UUID={}", s(part, "uuid")));
            if changed["label"] != new_label
                || changed["mount"] != point
                || changed["fstab"] != expected
            {
                return Err(format!(
                    "rename did not retain the active mount and update auto mount: {:?}",
                    changed["fstab"]
                )
                .into());
            }
            if !encrypted {
                action("unmount", json!({}))?;
                action("mount", json!({}))?;
                if snapshot()?["volumes"][0]["mount"] != new_point {
                    return Err("new mount path did not take effect".into());
                }
            }
            println!("verified label and path change for {source}");
            verify_gpt_name("")?;
            // Simulate a GPT label from another partition editor.
            let name = "Archive גיבוי";
            Connection::system()?.call_method(
                Some(SERVICE),
                s(outer, "id"),
                Some("org.freedesktop.UDisks2.Partition"),
                "SetName",
                &(name, Options::new()),
            )?;
            let named = snapshot()?;
            let volume = &named["volumes"][0];
            if s(volume, "name") != name || (!encrypted && s(volume, "label") != new_label) {
                return Err("GPT and filesystem labels were not read separately".into());
            }
            if action("delete", json!({"confirm":""})).is_ok() {
                return Err("deleted without confirmation".into());
            }
            verify_gpt_name(name)?;
            let both = format!("Work{}", std::process::id());
            let mut edit = json!({"label":both,"mountPoint":new_point});
            if encrypted {
                let inner = &volume["cleartext"];
                edit["backingToken"] = named["token"].clone();
                edit["disk"] = inner["id"].clone();
                edit["token"] = inner["token"].clone();
                edit["key"] = inner["key"].clone();
                edit["confirm"] = inner["dev"].clone();
            }
            action("label", edit)?;
            verify_gpt_name(&both)?;
            let synced = snapshot()?;
            let current = &synced["volumes"][0];
            let fs = if encrypted {
                &current["cleartext"]
            } else {
                current
            };
            if current["name"] != both || fs["label"] != both || fs["fstab"]["dir"] != new_point {
                return Err(format!("label sync failed on {source}").into());
            }
            println!("verified GPT sync for {source}");
            if encrypted {
                let secret_marker = format!("{point}/marker");
                fs::write(secret_marker, "uuid-remount")?;
                action("lock", json!({}))?;
                let locked = snapshot()?;
                let v = &locked["volumes"][0];
                if b(v, "unlocked") || !b(v, "childMount") {
                    return Err("Lost the tracked mount when locking".into());
                }
                let generated = dir.join("unlock-units");
                fs::create_dir(&generated)?;
                for tool in ["systemd-fstab-generator", "systemd-cryptsetup-generator"] {
                    let status = Command::new(format!("/usr/lib/systemd/system-generators/{tool}"))
                        .args([&generated, &generated, &generated])
                        .status()?;
                    assert!(status.success());
                }
                let unit = fs::read_to_string(
                    generated.join(format!("{}.mount", new_point[1..].replace('/', "-"))),
                )?;
                let name = s(&v["crypttab"], "name");
                let mapper = format!("dev-mapper-{}.device", name.replace('-', r"\x2d"));
                assert!(
                    unit.contains(&format!("What=/dev/disk/by-uuid/{}", s(fs, "uuid")))
                        && unit.contains(&format!("Requires={mapper}"))
                        && generated.join(format!("{mapper}.requires")).is_dir(),
                    "{unit}"
                );
                action("mount", json!({"password":"test"}))?;
                assert_eq!(
                    fs::read_to_string(format!("{new_point}/marker"))?,
                    "uuid-remount"
                );
                action("lock", json!({}))?;
                println!("verified startup dependency and locked UUID remount");
            }
            action("delete", json!({}))?;
            verify_gpt_name("")?;
            let free = snapshot()?;
            if !b(&free["volumes"][0], "free") || !s(&free["volumes"][0], "name").is_empty() {
                return Err("expected free space without a GPT label".into());
            }
            if std::path::Path::new(&new_point).exists() {
                fs::remove_dir(&new_point)?;
            }
            let contents = fs::read_to_string("/etc/fstab")?;
            if contents.contains(&point) || contents.contains(&new_point) {
                return Err("left a stale mount".into());
            }
            fs::remove_dir(&point)?;
        }
        // FAT labels are changed offline. Verify both the default path and
        // a subsequent rename that keeps a custom path.
        action("create", json!({"kind":"vfat","mib":160,"label":"TEST"}))?;
        action(
            "fstab",
            json!({"label":point,"options":"nosuid,nodev,nofail","mountSource":"LABEL=TEST","mountType":"auto"}),
        )?;
        for next in ["BACKUP", "ARCHIVE"] {
            action("label", json!({"label":next,"mountPoint":new_point}))?;
            let changed = snapshot()?;
            let v = &changed["volumes"][0];
            if v["label"] != next
                || v["fstab"]["dir"] != new_point
                || v["fstab"]["source"] != format!("UUID={}", s(v, "uuid"))
            {
                return Err(
                    format!("FAT32 auto mount did not follow {next}: {:?}", v["fstab"]).into(),
                );
            }
            action("mount", json!({}))?;
            if snapshot()?["volumes"][0]["mount"] != new_point {
                return Err("wrong FAT32 mount path".into());
            }
            action("unmount", json!({}))?;
            println!("verified FAT32 remount by UUID after renaming to {next}");
        }
        action("fstab", json!({"remove":true}))?;
        action("delete", json!({}))?;
        fs::remove_dir(&new_point)?;
        action("create", json!({"kind":"ext4","mib":96}))?;
        let d = snapshot()?;
        let v = &d["volumes"][0];
        if !v["fstab"].is_null() || s(v, "uuid").is_empty() {
            return Err("expected a fresh filesystem".into());
        }
        // Reproduce an ext4 partition named only in GPT, mounted by its udev link.
        let c = Connection::system()?;
        let gpt = format!("pcie{}", std::process::id());
        c.call_method(
            Some(SERVICE),
            s(v, "id"),
            Some("org.freedesktop.UDisks2.Partition"),
            "SetName",
            &(gpt.as_str(), Options::new()),
        )?;
        let link = format!("/dev/disk/by-partlabel/{gpt}");
        action(
            "fstab",
            json!({"label":point,"options":"nosuid,nodev,nofail","mountSource":link,"mountType":"auto"}),
        )?;
        action("mount", json!({}))?;
        let before = snapshot()?;
        let original = &before["volumes"][0];
        if original["fstab"]["source"] != format!("UUID={}", s(original, "uuid"))
            || !s(original, "label").is_empty()
        {
            return Err("missing GPT-only fixture".into());
        }
        let data = objects(&c)?;
        let failed = automount::relabel(
            &c,
            &data,
            &scan(&data),
            &before,
            original,
            &json!({"label":new_label,"mountPoint":new_point}),
            |label| {
                c.call_method(
                    Some(SERVICE),
                    s(original, "id"),
                    Some("org.freedesktop.UDisks2.Filesystem"),
                    "SetLabel",
                    &(label, Options::new()),
                )?;
                if label == new_label {
                    fs::create_dir(&new_point)?;
                }
                Ok(())
            },
        );
        fs::remove_dir(&new_point)?;
        let restored = snapshot()?;
        verify_gpt_name(&gpt)?;
        if failed.is_ok()
            || restored["volumes"][0]["fstab"] != original["fstab"]
            || restored["volumes"][0]["label"] != original["label"]
        {
            return Err("GPT-only label rollback failed".into());
        }
        action("label", json!({"label":new_label,"mountPoint":new_point}))?;
        verify_gpt_name(&new_label)?;
        let changed = snapshot()?;
        let part = &changed["volumes"][0];
        if part["label"] != new_label
            || part["fstab"]["source"] != format!("UUID={}", s(part, "uuid"))
            || part["mount"] != point
        {
            return Err(format!(
                "GPT-based auto mount did not follow rename: {:?}",
                part["fstab"]
            )
            .into());
        }
        action("unmount", json!({}))?;
        action("mount", json!({}))?;
        if snapshot()?["volumes"][0]["mount"] != new_point {
            return Err("unexpected GPT remount path".into());
        }
        action("unmount", json!({}))?;
        action("fstab", json!({"remove":true}))?;
        fs::remove_dir(&new_point)?;
        fs::remove_dir(&point)?;
        action("label", json!({"label":""}))?;
        verify_gpt_name("")?;
        println!("verified GPT-only rename, rollback, remount and clearing");
        let source = format!("UUID={}", s(v, "uuid"));
        for i in 0..6 {
            let opts = [
                "nosuid,nodev,nofail,noauto,x-gvfs-show",
                "nosuid,nodev,nofail,x-gvfs-show",
                "nosuid,nodev,nofail,x-systemd.automount,x-gvfs-name=Test%20Drive",
            ][i % 3];
            let kind = if i < 3 { "auto" } else { "ext4" };
            action(
                "fstab",
                json!({"label":point,"options":opts,"mountSource":source,"mountType":kind}),
            )?;
            let d = snapshot()?;
            let saved = &d["volumes"][0]["fstab"];
            if saved["dir"] != point
                || saved["source"] != source
                || saved["options"] != opts
                || saved["type"] != kind
            {
                return Err(format!("unexpected saved configuration: {saved}").into());
            }
            let out = dir.join(format!("generator-{i}"));
            fs::create_dir(&out)?;
            let status = Command::new("/usr/lib/systemd/system-generators/systemd-fstab-generator")
                .arg(&out)
                .arg(&out)
                .arg(&out)
                .status()?;
            let unit = point[1..].replace('/', "-");
            let wants = out.join("local-fs.target.wants");
            if !status.success()
                || !out.join(format!("{unit}.mount")).exists()
                || wants.join(format!("{unit}.mount")).is_symlink() != (i % 3 == 1)
                || wants.join(format!("{unit}.automount")).is_symlink() != (i % 3 == 2)
            {
                return Err(format!("wrong generated startup dependencies: {opts}").into());
            }
            if i % 3 != 2 {
                let reply = action("mount", json!({}))?;
                if s(&reply, "message") != format!("Mounted at {point}") {
                    return Err("wrong mount point".into());
                }
                action("unmount", json!({}))?;
            }
            println!("verified {kind} {opts}");
            if i % 3 == 2 {
                action("fstab", json!({"remove":true}))?;
                fs::remove_dir(&point)?;
                if !snapshot()?["volumes"][0]["fstab"].is_null() {
                    return Err("entry was not removed".into());
                }
            }
        }
        Ok(())
    })();
    let d = snapshot()?;
    let v = &d["volumes"][0];
    if s(v, "mount") == point || s(v, "mount") == new_point {
        action("unmount", json!({}))?;
    }
    if s(&v["fstab"], "dir") == point || s(&v["fstab"], "dir") == new_point {
        action("fstab", json!({"remove":true}))?;
    }
    action("detach", json!({}))?;
    if std::path::Path::new(&new_point).exists() {
        fs::remove_dir(new_point)?;
    }
    if std::path::Path::new(&point).exists() {
        fs::remove_dir(point)?;
    }
    fs::remove_file(image)?;
    result
}

#[test]
#[ignore = "disposable VM only: encrypted loop, real mount and unlock configuration"]
fn encrypted_uuid_startup() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let image = dir.join("uuid.img");
    let tpm = std::env::var_os("DRIVES_TEST_USE_TPM").is_some();
    let point = format!("/mnt/uuidtest{}", std::process::id());
    let marker = format!("{point}/marker");
    let key = encryption::recovery_key()?;
    let before = fs::read_to_string("/etc/fstab")?;
    assert!(!before.contains(&point) && !std::path::Path::new(&point).exists());
    let created = send(json!({"op":"newImage","file":image,"mib":400}))?;
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let c = Connection::system()?;
    let current = || -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(500));
        scan(&objects(&c)?)
            .into_iter()
            .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
            .ok_or_else(|| StaleTarget.into())
    };
    let act = |op: &str, extra: Json| -> Result<Json> {
        let d = current()?;
        let p = &d["volumes"][0];
        let whole = matches!(op, "initialize" | "detach");
        let mut q = json!({"op":op,"disk":id,"whole":whole,"token":d["token"],"key":p["key"],
            "confirm":if whole || b(p,"free"){&d["dev"]}else{&p["dev"]}});
        q.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        send(q)
    };
    let run = (|| -> Result<()> {
        act("initialize", json!({"kind":"gpt"}))?;
        let label = format!("U{}", std::process::id());
        let result = act(
            "create",
            json!({"kind":"ext4","mib":256,"autoMount":true,"mountSource":"uuid","mountPoint":point,"label":label,
            "encrypt":tpm,"encryptionMode":if tpm {"tpm"}else{"off"},"newPassword":if tpm {&key}else{""},"repeat":if tpm {&key}else{""}}),
        )?;
        if let Some(msg) = result["mountWarning"].as_str() {
            return Err(msg.into());
        }
        let d = current()?;
        let p = &d["volumes"][0];
        let list = scan(&objects(&c)?);
        let fs = if tpm {
            &encryption::mapping(&list, p).ok_or(StaleTarget)?["volumes"][0]
        } else {
            p
        };
        let uuid = s(fs, "uuid");
        let source = format!("UUID={uuid}");
        assert_eq!(fs["fstab"]["source"], source);
        assert_eq!(fs["mount"], point);
        fs::write(&marker, "survived")?;
        if !tpm {
            act(
                "encrypt",
                json!({"encrypt":true,"encryptionMode":"password","newPassword":key,"repeat":key}),
            )?;
        }
        let d = current()?;
        let outer = &d["volumes"][0];
        let luks = s(outer, "uuid");
        assert!(b(outer, "encrypted") && uuid != luks);
        if b(outer, "unlocked") {
            act("lock", json!({}))?;
        }
        let table = fs::read_to_string("/etc/fstab")?;
        let row = table
            .lines()
            .find(|line| line.split_whitespace().nth(1) == Some(&point))
            .ok_or(StaleTarget)?;
        assert_eq!(row.split_whitespace().next(), Some(source.as_str()));
        assert!(row.contains(&format!("x-systemd.requires=/dev/mapper/luks-{luks}")));
        assert!(fs::read_to_string("/etc/crypttab")?.contains(&format!("UUID={luks}")));
        println!("verified inner UUID and outer unlock dependency");
        if tpm {
            // Start just the test mount through the same generated units
            // systemd uses at boot, with the LUKS device fully locked.
            let unit = format!("{}.mount", point[1..].replace('/', "-"));
            let crypt = format!(
                "systemd-cryptsetup@luks\\x2d{}.service",
                luks.replace('-', r"\x2d")
            );
            let systemctl = |args: &[&str]| -> Result<()> {
                let ok = std::process::Command::new("systemctl")
                    .args(args)
                    .status()?;
                if !ok.success() {
                    return Err(format!("systemctl {args:?}: {ok}").into());
                }
                Ok(())
            };
            systemctl(&["daemon-reload"])?;
            systemctl(&["start", &unit])?;
            let data = fs::read_to_string(&marker);
            systemctl(&["stop", &unit, &crypt])?;
            assert_eq!(data?, "survived");
            assert!(!b(&current()?["volumes"][0], "unlocked"));
            println!("verified systemd auto unlock and UUID mount");
        }
        act("mount", json!({"password":if tpm {""}else{&key}}))?;
        assert_eq!(fs::read_to_string(&marker)?, "survived");
        act("lock", json!({}))?;
        if !tpm {
            act("decrypt", json!({"password":key}))?;
            act("mount", json!({}))?;
            assert_eq!(fs::read_to_string(&marker)?, "survived");
            assert_eq!(current()?["volumes"][0]["uuid"], uuid);
            assert!(!fs::read_to_string("/etc/fstab")?.contains(luks));
            println!("verified decryption and remount");
        }
        act("initialize", json!({"kind":"gpt"}))?;
        assert_eq!(fs::read_to_string("/etc/fstab")?, before);
        assert!(!fs::read_to_string("/etc/crypttab")?.contains(luks));
        assert!(std::path::Path::new(&point).is_dir());
        Ok(())
    })();
    if run.is_err() && !b(&current()?["volumes"][0], "free") {
        act("initialize", json!({"kind":"gpt"}))?;
    }
    act("detach", json!({}))?;
    fs::remove_file(image)?;
    if std::path::Path::new(&point).exists() {
        fs::remove_dir(point)?;
    }
    run
}

#[test]
fn partition_flag_switches_preserve_other_bits() {
    let gpt = json!({"table":"gpt"});
    let mbr = json!({"table":"dos"});
    let v = json!({"flags":"9223372036854775809"});
    for old in [0, 1, u64::MAX, (1 << 61) | 3] {
        for bit in [0, 2, 60, 62, 63] {
            for on in [true, false] {
                let q = json!({"flagChanges":{(bit.to_string()):on}});
                let result = partition_flags(&gpt, &json!({"flags":old.to_string()}), &q).unwrap();
                assert_eq!(result, (old & !(1_u64 << bit)) | ((on as u64) << bit));
                assert!(partition_flags(&mbr, &v, &q).is_err());
            }
        }
    }
    let boot = json!({"flagChanges":{"7":true}});
    assert_eq!(
        partition_flags(&mbr, &json!({"flags":"0"}), &boot).unwrap(),
        128
    );
    for q in [
        boot,
        json!({"flagChanges":{"64":true}}),
        json!({"flagChanges":{"0":1}}),
    ] {
        assert!(partition_flags(&gpt, &v, &q).is_err());
    }
    assert_eq!(
        partition_flags(&gpt, &v, &json!({"label":u64::MAX.to_string()})).unwrap(),
        u64::MAX
    );
}

#[test]
fn partition_types_match_outer_format() {
    for fs in ["vfat", "exfat", "ntfs"] {
        assert_eq!(
            new_partition_type("gpt", fs, false),
            "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"
        );
        assert_eq!(
            new_partition_type("dos", fs, false),
            if fs == "vfat" { "0x0c" } else { "0x07" }
        );
        assert_eq!(
            new_partition_type("gpt", fs, true),
            "ca7d7ccb-63ed-4c53-861c-1742536059cc"
        );
        assert_eq!(new_partition_type("dos", fs, true), "");
    }
    assert_eq!(new_partition_type("gpt", "ext4", false), "");
    assert_eq!(new_partition_type("dos", "swap", false), "0x82");
}

#[test]
fn partition_formatter_options() {
    let mut disk = json!({"mediaType":"hdd","fat32Min":33*MIB,"btrfsMin":109*MIB,"fat32Max":u64::from(u32::MAX)*512});
    for (media, rotational) in [
        ("hdd", true),
        ("usb_hdd", true),
        ("removable", true),
        ("removable", false),
        ("ssd", false),
        ("usb", false),
    ] {
        disk["mediaType"] = json!(media);
        disk["rotational"] = json!(rotational);
        for encrypted in [false, true] {
            let args = partition_mkfs_args(&disk, "btrfs", 1024 * MIB, encrypted).unwrap();
            if rotational {
                assert_eq!(args.unwrap(), ["--data=single", "--metadata=dup"]);
            } else {
                assert!(args.is_none());
            }
            assert!(
                partition_mkfs_args(&disk, "ext4", 1024 * MIB, encrypted)
                    .unwrap()
                    .is_none()
            );
        }
    }
    let max = n(&disk, "fat32Max");
    assert!(partition_mkfs_args(&disk, "ext4", 16 * MIB, true).is_err());
    assert!(partition_mkfs_args(&disk, "btrfs", 110 * MIB, true).is_err());
    assert!(partition_mkfs_args(&disk, "vfat", 40 * MIB, true).is_err());
    assert_eq!(
        partition_mkfs_args(&disk, "vfat", max, false)
            .unwrap()
            .unwrap(),
        ["-F32"]
    );
    assert!(partition_mkfs_args(&disk, "vfat", max + 512, false).is_err());
    assert!(
        partition_mkfs_args(&disk, "exfat", max + 512, false)
            .unwrap()
            .is_none()
    );
    assert!(
        partition_mkfs_args(&disk, "vfat", 16 * MIB, false)
            .unwrap()
            .is_none()
    );
}
#[test]
fn refuse_stale_or_unsafe_targets() {
    let drives = [
        json!({"id":"d","token":"1","dev":"/dev/test","busy":true,"volumes":[
        {"key":"a","dev":"/dev/a","ro":true,"fs":"ext4"},{"key":"b","dev":"/dev/b","system":true,"fs":"ext4"},{"key":"c","dev":"/dev/c","fs":"ext4"}]}),
    ];
    let mut q = json!({"op":"format","disk":"d","key":"c","token":"1","confirm":"/dev/c"});
    for whole in [true, false] {
        let source = [
            json!({"id":"d","token":"1","busy":true,"system":true,"dev":"/dev/test",
            "volumes":[{"key":"root","mount":"/","system":true,"busy":true,"dev":"/dev/test1"}]}),
        ];
        let mut image = json!({"op":"backup","disk":"d","key":"root","whole":whole,"token":"1",
            "confirm":if whole {"/dev/test"} else {"/dev/test1"}});
        assert!(target(&source, &image).is_ok());
        image["op"] = json!("restore");
        assert!(target(&source, &image).is_err());
    }
    assert!(target(&drives, &q).is_ok());
    for key in ["a", "b", "missing"] {
        q["key"] = json!(key);
        q["confirm"] = json!(format!("/dev/{key}"));
        let error = target(&drives, &q).unwrap_err();
        assert_eq!(error.is::<StaleTarget>(), key == "missing");
    }
    q["key"] = json!("c");
    assert!(target(&drives, &q).is_err());
    q["confirm"] = json!("/dev/c");
    q["token"] = json!("2");
    assert!(target(&drives, &q).unwrap_err().is::<StaleTarget>());
    q["token"] = json!("1");
    q["op"] = json!("initialize");
    q["whole"] = json!(true);
    q["confirm"] = json!("/dev/test");
    assert!(target(&drives, &q).is_ok());
    q["confirm"] = json!("/dev/other");
    assert!(target(&drives, &q).is_err());
    q["op"] = json!("restore");
    q["confirm"] = json!("/dev/test");
    assert!(target(&drives, &q).is_err());
}
#[test]
fn unknown_volumes_cannot_be_formatted_as_partitions() {
    let mut disks = [json!({"id":"d","dev":"/dev/test","token":"1","volumes":[
        {"id":"p","key":"part","number":1,"dev":"/dev/test1","fs":""}
    ]})];
    let mut q = json!({"op":"format","disk":"d","key":"part","token":"1","confirm":"/dev/test1"});
    assert!(target(&disks, &q).is_err());
    disks[0]["volumes"][0]["fs"] = json!("ext4");
    assert!(target(&disks, &q).is_ok());
    disks[0]["volumes"][0] = json!({"id":"d","key":"d","number":0,"dev":"/dev/test","fs":""});
    q["key"] = json!("d");
    q["confirm"] = json!("/dev/test");
    assert!(target(&disks, &q).is_err());
    q["whole"] = json!(true);
    q["op"] = json!("initialize");
    assert!(target(&disks, &q).is_ok());
}

#[test]
fn only_confirmed_numbered_partitions_can_be_deleted() {
    let mut disks = [json!({"id":"d","dev":"/dev/test","token":"1","volumes":[
        {"id":"p","key":"part","number":1,"dev":"/dev/test1","busy":true,"mount":"/media/a"}
    ]})];
    let q = json!({"op":"delete","disk":"d","key":"part","token":"1","confirm":"/dev/test1"});
    assert!(target(&disks, &q).is_ok());
    for (field, value) in [
        ("whole", json!(true)),
        ("confirm", json!("/dev/test")),
        ("token", json!("old")),
        ("key", json!("missing")),
    ] {
        let mut bad = q.clone();
        bad[field] = value;
        assert!(target(&disks, &bad).is_err());
    }
    for field in ["system", "ro", "container", "free"] {
        disks[0]["volumes"][0][field] = json!(true);
        assert!(target(&disks, &q).is_err());
        disks[0]["volumes"][0][field] = json!(false);
    }
    disks[0]["volumes"][0]["number"] = json!(0);
    assert!(target(&disks, &q).is_err());
}

#[test]
fn mount_policy_responses_have_no_retry_step() {
    for name in ["NotAuthorized", "NotAuthorizedCanObtain"] {
        assert_eq!(
            mount_auth_result(&format!("org.freedesktop.UDisks2.Error.{name}")),
            Some(json!({"mountDenied":true}))
        );
    }
    assert_eq!(
        mount_auth_result("org.freedesktop.UDisks2.Error.NotAuthorizedDismissed"),
        Some(json!({"mountCancelled":true}))
    );
    assert!(mount_auth_result("org.freedesktop.UDisks2.Error.DeviceBusy").is_none());
}

#[test]
fn self_tests_require_a_matching_drive_and_status() {
    let mut disks =
        [json!({"id":"d","token":"1","nvme":true,"smartEnabled":true,"testStatus":"success"})];
    let mut q = json!({"op":"selftest","disk":"d","token":"1","whole":true,"kind":"short"});
    assert!(target(&disks, &q).is_ok());
    q["kind"] = json!("invalid");
    assert!(target(&disks, &q).is_err());
    q["kind"] = json!("extended");
    assert!(target(&disks, &q).is_ok());
    disks[0]["testStatus"] = json!("inprogress");
    assert!(target(&disks, &q).unwrap_err().is::<StaleTarget>());
    q["op"] = json!("abortTest");
    assert!(target(&disks, &q).is_ok());
    q["whole"] = json!(false);
    assert!(target(&disks, &q).is_err());
    q["whole"] = json!(true);
    disks[0]["smartEnabled"] = json!(false);
    assert!(target(&disks, &q).is_err());
}

#[test]
fn validation() {
    for size in [0, u64::MAX] {
        assert!(request_size(&json!({"mib":size})).is_err())
    }
    assert!(check_password(&json!({"newPassword":"a","repeat":"b"})).is_err());
    assert!(check_password(&json!({})).is_err());
    assert_eq!(request_size(&json!({"mib":32})).unwrap(), 32 * MIB);
}

#[test]
#[ignore = "needs UDisks2"]
fn stress_inventory() {
    let start = std::time::Instant::now();
    for i in 0..250 {
        let scan = send(json!({"op":"scan"})).unwrap();
        for d in scan["drives"].as_array().unwrap() {
            if i == 0 {
                println!(
                    "{} {} {} {:?}",
                    d["dev"],
                    d["model"],
                    d["table"],
                    d["volumes"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|v| (&v["dev"], &v["fs"], &v["busy"]))
                        .collect::<Vec<_>>()
                )
            }
            assert!(s(d, "dev").starts_with("/dev/"));
        }
    }
    println!("250 scans in {:?}", start.elapsed());
}

#[test]
#[ignore = "VM only: requires a disposable system.img with EFI and ext4 or Btrfs partitions"]
fn mounted_boot_image_round_trip() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let image = dir.join("system.img");
    let restored = dir.join("restored.img");
    let archive = dir.join("system.img.xz");
    let c = Connection::system()?;
    let current = |id: &str, path: &std::path::Path| -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(450));
        scan(&objects(&c)?)
            .into_iter()
            .find(|d| {
                id.starts_with("/org/freedesktop/UDisks2/block_devices/loop")
                    && s(d, "id") == id
                    && Some(s(d, "file")) == path.to_str()
            })
            .ok_or_else(|| "missing test loop".into())
    };
    let src = send(json!({"op":"attach","file":image}))?;
    let id = s(&src, "select");
    let capture = (|| -> Result<()> {
        for i in 0..2 {
            let d = current(id, &image)?;
            let v = &d["volumes"][i];
            if !matches!((i, s(v, "fs")), (0, "vfat") | (1, "ext4" | "btrfs")) {
                return Err("unexpected boot disk layout".into());
            }
            send(json!({"op":"mount","disk":id,"token":d["token"],"key":v["key"]}))?;
        }
        let d = current(id, &image)?;
        let part = &d["volumes"][1];
        let root = s(part, "mount");
        if root.is_empty() || s(&d["volumes"][0], "mount").is_empty() {
            return Err("expected both partitions mounted".into());
        }
        let proof = std::path::Path::new(root).join("proof");
        if fs::read_to_string(&proof)?.trim() != "BOOT_PROOF" {
            return Err("unexpected fixture".into());
        }
        // Exercise a concurrent writer separately from the clean boot test.
        let writer = proof.clone();
        let changed = run(
            &json!({"op":"backup","file":dir.join("changing.img.xz"),
            "whole":true,"disk":id,"token":d["token"]})
            .to_string(),
            &AtomicBool::new(false),
            move |event| {
                if event["progress"] == 0.0 && !b(&event, "checkingImage") {
                    let _ = fs::write(&writer, "CONCURRENT_CHANGE")
                        .and_then(|_| File::open(&writer)?.sync_all());
                }
            },
        )?;
        if !b(&changed, "sourceChanged") || fs::read_to_string(&proof)? != "CONCURRENT_CHANGE" {
            return Err("expected a warning about changes during capture".into());
        }
        fs::write(proof, "MOUNTED_BACKUP")?;
        for whole in [false, true] {
            let file = if whole {
                archive.clone()
            } else {
                dir.join("partition.img.xz")
            };
            let report = send(json!({"op":"backup","file":file,"whole":whole,
                "disk":id,"token":d["token"],"key":part["key"]}))?;
            println!("mounted backup {whole}: {report}");
            if n(&report, "imageBytes") != n(if whole { &d } else { part }, "size")
                || n(&report, "unreadableSectors") != 0
                || current(id, &image)?["volumes"][1]["mount"] != root
            {
                return Err("incomplete capture or unexpected unmount".into());
            }
        }
        Ok(())
    })();
    let d = current(id, &image)?;
    let offset = n(&d["volumes"][1], "offset");
    let root_size = n(&d["volumes"][1], "size");
    release::prepare(&c, std::slice::from_ref(&d), &d, &d, release::Mode::Eject)?;
    send(json!({"op":"detach","disk":id,"whole":true,"token":current(id,&image)?["token"]}))?;
    capture?;
    let dest =
        send(json!({"op":"newImage","file":restored,"mib":fs::metadata(&image)?.len()/MIB}))?;
    let id = s(&dest, "select");
    let d = current(id, &restored)?;
    let result = send(
        json!({"op":"restore","whole":true,"disk":id,"token":d["token"],
        "confirm":d["dev"],"file":archive}),
    );
    send(json!({"op":"detach","disk":id,"whole":true,"token":current(id,&restored)?["token"]}))?;
    result?;
    // A fresh whole-disk read must not reuse sectors cached before the
    // partition write. Check the restored root against the partition backup.
    use std::process::{Command, Stdio};
    let mut xz = Command::new("/usr/bin/xz")
        .arg("-dc")
        .arg(dir.join("partition.img.xz"))
        .stdout(Stdio::piped())
        .spawn()?;
    let status = Command::new("/usr/bin/cmp")
        .arg("-n")
        .arg(root_size.to_string())
        .arg("-i")
        .arg(format!("0:{offset}"))
        .arg("-")
        .arg(restored)
        .stdin(xz.stdout.take().unwrap())
        .status()?;
    if !xz.wait()?.success() || !status.success() {
        return Err("restored root differs from mounted partition backup".into());
    }
    Ok(())
}

#[test]
#[ignore = "requires UDisks2 privileges and a fresh writable test directory"]
fn loop_round_trip() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let image = dir.join("device.img");
    let backup = dir.join("backup.img.xz");
    assert!(send(json!({"op":"newImage","file":image,"mib":0})).is_err());
    assert!(!image.exists());
    let created = send(json!({"op":"newImage","file":image,"mib":256}))?;
    assert_eq!(fs::metadata(&image)?.len(), 256 * MIB);
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let action = |op: &str, whole: bool, extra: Json| -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(400));
        let scan = send(json!({"op":"scan"}))?;
        let d = scan["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| s(d, "id") == id)
            .ok_or("missing loop")?;
        assert_eq!(s(d, "file"), image.to_str().unwrap());
        let v = &d["volumes"][0];
        println!("{op} {} {} {} {}", d["dev"], v["dev"], v["fs"], v["label"]);
        let mut q = json!({"op":op,"whole":whole,"disk":id,"token":d["token"],"key":v["key"],
            "confirm":if whole||b(v,"free"){&d["dev"]}else{&v["dev"]}});
        q.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        send(q)
    };
    let result = (|| -> Result<()> {
        action("initialize", true, json!({"kind":"gpt"}))?;
        assert!(action("create", false, json!({"kind":"btrfs","mib":64})).is_err());
        action("create", false, json!({"kind":"vfat","mib":64}))?;
        std::thread::sleep(std::time::Duration::from_millis(400));
        let scan = send(json!({"op":"scan"}))?;
        let disk = scan["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| s(d, "id") == id)
            .unwrap();
        assert_eq!(s(&disk["volumes"][0], "version"), "FAT32");
        assert_eq!(n(&disk["volumes"][0], "size"), 64 * MIB);
        action("delete", false, json!({}))?;
        action(
            "create",
            false,
            json!({"kind":"ext4","label":"FluffTest","mib":100}),
        )?;
        assert!(action("label", false, json!({"label":"Testing","confirm":""})).is_err());
        action("flags", false, json!({"flagChanges":{"2":true}}))?;
        action("flags", false, json!({"flagChanges":{"2":false}}))?;
        action(
            "type",
            false,
            json!({"label":"0fc63daf-8483-4772-8e79-3d69d8477de4"}),
        )?;
        action("label", false, json!({"label":"Drives"}))?;
        action("check", false, json!({}))?;
        action("resize", false, json!({"mib":124}))?;
        action("resize", false, json!({"mib":100}))?;
        let mount = action("mount", false, json!({}))?;
        let dir = s(&mount, "message").strip_prefix("Mounted at ").unwrap();
        let payload = vec![41u8; 4096 * 65];
        fs::write(std::path::Path::new(dir).join("proof"), &payload)?;
        assert!(action("delete", false, json!({"confirm":""})).is_err());
        assert!(action("benchmark", true, json!({"writeTest":true})).is_err());
        let write_report = action(
            "benchmark",
            true,
            json!({"test":"all","runs":1,"rangeMiB":16,"automatic":true}),
        )?;
        assert!(
            write_report["scores"]["rnd32"]["write"]["micros"]
                .as_f64()
                .unwrap()
                > 0.0
        );
        assert_eq!(fs::read(std::path::Path::new(dir).join("proof"))?, payload);
        action("unmount", false, json!({}))?;
        action("repair", false, json!({}))?;
        let partition_image = image.with_extension("partition.img.xz");
        action("backup", false, json!({"file":partition_image}))?;
        action("label", false, json!({"label":"Changed"}))?;
        action("restore", false, json!({"file":partition_image}))?;
        fs::remove_file(partition_image)?;
        action("check", false, json!({}))?;
        let report = action(
            "benchmark",
            true,
            json!({"test":"all","runs":2,"rangeMiB":16}),
        )?;
        assert!(report["scores"]["seq8"]["read"]["iops"].as_f64().unwrap() > 0.0);
        action("backup", true, json!({"file":backup}))?;
        assert!(action("backup", true, json!({"file":backup})).is_err());
        action("delete", false, json!({}))?;
        action("restore", true, json!({"file":backup}))?;
        let mount = action("mount", false, json!({}))?;
        let dir = s(&mount, "message").strip_prefix("Mounted at ").unwrap();
        assert_eq!(fs::read(std::path::Path::new(dir).join("proof"))?, payload);
        action("unmount", false, json!({}))?;
        action(
            "format",
            false,
            json!({"kind":"ext4","encrypt":true,"newPassword":"test1","repeat":"test1"}),
        )?;
        action("lock", false, json!({}))?;
        action(
            "passphrase",
            false,
            json!({"password":"test1","newPassword":"test2","repeat":"test2"}),
        )?;
        assert!(b(
            &action("mount", false, json!({"password":"test1"}))?,
            "incorrectPassphrase"
        ));
        let mounted = action("mount", false, json!({"password":"test2"}))?;
        assert!(s(&mounted, "message").starts_with("Mounted at "));
        let scan = send(json!({"op":"scan"}))?;
        let fs = &scan["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| s(d, "id") == id)
            .ok_or("missing loop")?["volumes"][0]["cleartext"];
        action(
            "unmount",
            false,
            json!({"mappingId":fs["id"],"mappingToken":fs["token"]}),
        )?;
        assert!(b(&action("mount", false, json!({}))?, "passwordRequired"));
        action("delete", false, json!({}))?;
        action("initialize", true, json!({"kind":"dos"}))?;
        action(
            "create",
            false,
            json!({"kind":"vfat","mib":220,"label":"TEST"}),
        )?;
        for kind in ["vfat", "exfat", "ntfs", "btrfs", "swap"] {
            if kind != "swap" && !std::path::Path::new(&format!("/usr/bin/mkfs.{kind}")).exists() {
                continue;
            }
            action("format", false, json!({"kind":kind,"label":"TEST"}))?;
            let scan = send(json!({"op":"scan"}))?;
            let disk = scan["drives"]
                .as_array()
                .unwrap()
                .iter()
                .find(|d| s(d, "id") == id)
                .unwrap();
            assert_eq!(s(&disk["volumes"][0], "fs"), kind);
            if kind == "vfat" {
                assert_eq!(s(&disk["volumes"][0], "version"), "FAT32");
            }
        }
        action("delete", false, json!({}))?;
        Ok(())
    })();
    if result.is_err() {
        let _ = action("unmount", false, json!({}));
        let _ = action("lock", false, json!({}));
    }
    let detached = action("detach", true, json!({}));
    result?;
    detached?;
    assert!(send(json!({"op":"attach","file":image,"imageIdentity":"outdated"})).is_err());
    let packed = send(json!({"op":"attach","file":backup,"readOnly":true}))?;
    let scan = send(json!({"op":"scan"}))?;
    let d = scan["drives"]
        .as_array()
        .unwrap()
        .iter()
        .find(|d| d["id"] == packed["select"])
        .unwrap();
    send(json!({"op":"detach","disk":d["id"],"token":d["token"],"whole":true}))?;
    assert!(b(d, "ro") && d["archive"] == json!(backup));
    for _ in 0..16 {
        let info = transfer::inspect(image.to_str().unwrap())?;
        let ro = send(
            json!({"op":"attach","file":image,"readOnly":true,"imageIdentity":info["identity"]}),
        )?;
        let scan = send(json!({"op":"scan"}))?;
        let d = scan["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| d["id"] == ro["select"])
            .unwrap();
        assert!(b(d, "ro"));
        send(json!({"op":"detach","disk":d["id"],"token":d["token"],"whole":true}))?;
    }
    println!("16 read-only attach/detach cycles passed");
    fs::remove_file(backup)?;
    fs::remove_file(image)?;
    Ok(())
}

#[test]
#[ignore = "requires UDisks2 privileges, btrfs-progs and a fresh DRIVES_TEST_DIR"]
fn hdd_btrfs_profiles() -> Result<()> {
    let image = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?.join("hdd.img");
    let created = send(json!({"op":"newImage","file":image,"mib":2048}))?;
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let c = Connection::system()?;
    let current = || -> Result<_> {
        std::thread::sleep(std::time::Duration::from_millis(400));
        let data = objects(&c)?;
        let disk = scan(&data)
            .into_iter()
            .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
            .ok_or("test image detached")?;
        Ok((data, disk))
    };
    let test = || -> Result<()> {
        let (_, disk) = current()?;
        send(
            json!({"op":"initialize","disk":id,"token":disk["token"],"whole":true,"kind":"gpt","confirm":disk["dev"]}),
        )?;
        for op in ["create", "format"] {
            let (data, mut disk) = current()?;
            // Only simulate the rotational hint. Use the real UDisks calls and inspect the result.
            disk["rotational"] = json!(true);
            let v = &disk["volumes"][0];
            let request = json!({"op":op,"disk":id,"key":v["key"],"token":disk["token"],
                "confirm":if op=="create" {&disk["dev"]} else {&v["dev"]},
                "kind":"btrfs","mib":1536,"label":op});
            execute(
                &c,
                &data,
                &[disk],
                &request,
                &AtomicBool::new(false),
                |_| {},
            )?;
            let (_, result) = current()?;
            let part = &result["volumes"][0];
            if s(part, "fs") != "btrfs" || s(part, "label") != op {
                return Err(format!("{op}: expected a freshly formatted BTRFS partition").into());
            }
            let dump = std::process::Command::new("/usr/bin/btrfs")
                .args([
                    "inspect-internal",
                    "dump-tree",
                    "-t",
                    "chunk",
                    s(part, "dev"),
                ])
                .output()?;
            if !dump.status.success() {
                return Err(String::from_utf8_lossy(&dump.stderr).into_owned().into());
            }
            let tree = String::from_utf8(dump.stdout)?;
            let profiles: Vec<_> = tree
                .lines()
                .filter_map(|line| line.split_once(" type ").map(|(_, profile)| profile.trim()))
                .collect();
            if !profiles.contains(&"METADATA|DUP")
                || !profiles
                    .iter()
                    .any(|p| matches!(*p, "DATA" | "DATA|single"))
            {
                return Err(format!("{op}: unexpected BTRFS profiles {profiles:?}").into());
            }
            println!("{op} verified single data and duplicate metadata");
        }
        Ok(())
    };
    let result = test();
    let (_, disk) = current()?;
    send(json!({"op":"detach","disk":id,"token":disk["token"],"whole":true}))?;
    fs::remove_file(image)?;
    result
}

#[test]
#[ignore = "requires an explicitly selected test filesystem UUID or a disposable locked loop image"]
fn benchmark_live_mounts() -> Result<()> {
    use std::sync::{Arc, Mutex, atomic::Ordering};
    let device = std::env::var("DRIVES_TEST_DEVICE")?;
    let uuid = std::env::var("DRIVES_TEST_UUID")?;
    assert!(!uuid.is_empty());
    let c = Connection::system()?;
    let current = || -> Result<Json> {
        scan(&objects(&c)?)
            .into_iter()
            .find(|d| {
                s(d, "dev") == device
                    && !b(d, "system")
                    && !b(d, "ro")
                    && d["volumes"][0]["uuid"] == uuid
            })
            .ok_or_else(|| "Missing test device or UUID".into())
    };
    let before = current()?;
    let part = &before["volumes"][0];
    let locked = b(part, "encrypted");
    let gap = locked
        && before["volumes"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| b(v, "free") && n(v, "size") >= 144 * MIB);
    if locked {
        assert!(device.starts_with("/dev/loop") && !b(part, "unlocked") && !b(&before, "busy"));
        assert_eq!(
            before["volumes"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|v| !b(v, "free"))
                .count(),
            1
        );
    } else {
        assert!(b(part, "filesystem") && !part["fstab"].is_null());
        assert_eq!(before["volumes"].as_array().unwrap().len(), 1);
    }
    let path = s(&part["fstab"], "dir").to_owned();
    let busy = b(part, "busy");
    println!("device={device} locked={locked} gap={gap} mounted={busy} path={path}");
    let bench = |mode: &str, stop: bool, full: bool| -> Result<Json> {
        let cancel = Arc::new(AtomicBool::new(false));
        let flag = cancel.clone();
        let hold = Arc::new(Mutex::new(None));
        let dir = hold.clone();
        let root = path.clone();
        let q = json!({"op":"benchmark","disk":before["id"],"whole":true,"token":before["token"],
            "test":if full {"all"} else {"seq1"},"mode":mode,
            "rangeMiB":if full {1024} else {16},"runs":if full {3} else {1},
            "automatic":true,"temporary":gap,"preset":if full {"default"} else {"flash"}});
        let result = run(&q.to_string(), &cancel, move |e| {
            if e["stage"].is_string() {
                println!("stage {}", e["stage"]);
            }
            if let Some(scores) = e["scores"].as_object() {
                for (case, row) in scores {
                    println!(
                        "{case} read={} write={} B/s",
                        row["read"]["bytesPerSecond"], row["write"]["bytesPerSecond"]
                    );
                }
            }
            if stop
                && e["test"].is_string()
                && !flag.swap(true, Ordering::SeqCst)
                && !locked
                && !busy
            {
                *dir.lock().unwrap() = File::open(&root).ok();
            }
        });
        if stop && !locked && !busy {
            assert!(
                hold.lock().unwrap().is_some(),
                "did not hold the test mount open"
            );
        }
        drop(hold);
        std::thread::sleep(std::time::Duration::from_millis(400));
        let after = current()?;
        assert_eq!(before["token"], after["token"], "drive or mount changed");
        result
    };
    if locked && !gap {
        let result = bench("both", false, false)?;
        assert!(result["scratch"].is_null());
        assert!(result["scores"]["seq1"]["read"]["iops"].as_f64().unwrap() > 0.);
        assert!(result["scores"]["seq1"]["write"].is_null());
        assert!(
            bench("write", false, false)
                .unwrap_err()
                .to_string()
                .contains("No writable test area")
        );
    } else {
        for _ in 0..3 {
            assert!(b(&bench("write", true, false)?, "cancelled"));
        }
        let full = !locked && !busy;
        let result = bench(if full { "both" } else { "write" }, false, full)?;
        if locked {
            assert_ne!(result["scratch"], part["dev"]);
        } else {
            assert_eq!(result["scratch"], part["dev"]);
        }
        let scores = result["scores"].as_object().unwrap();
        assert_eq!(scores.len(), if full { 4 } else { 1 });
        for row in scores.values() {
            assert!(row["write"]["iops"].as_f64().unwrap() > 0.);
            if full {
                for side in ["read", "write"] {
                    assert_eq!(row[side]["runs"].as_array().unwrap().len(), 3);
                }
            }
        }
    }
    Ok(())
}

#[test]
#[ignore = "needs UDisks2 privileges and a fresh test directory for a disposable loop image"]
fn benchmark_temporary_partition() -> Result<()> {
    let image = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?.join("benchmark.img");
    let created = new_test_disk(&image, 384)?;
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let current = || -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(400));
        let scan = send(json!({"op":"scan"}))?;
        let d = scan["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
            .ok_or("test image detached")?;
        Ok(d.clone())
    };
    let test = || -> Result<()> {
        for kind in ["gpt", "dos"] {
            let d = current()?;
            send(
                json!({"op":"initialize","disk":id,"token":d["token"],"whole":true,"kind":kind,"confirm":d["dev"]}),
            )?;
            for (with_neighbor, stop) in
                [(false, false), (false, true), (true, false), (true, true)]
            {
                if with_neighbor && !stop {
                    let d = current()?;
                    send(
                        json!({"op":"create","disk":id,"token":d["token"],"key":d["volumes"][0]["key"],"kind":"ext4","label":"Neighbor","mib":100,"confirm":d["dev"]}),
                    )?;
                }
                let d = current()?;
                println!(
                    "Benchmark {kind} neighbor={with_neighbor} cancel={stop} {} seq={} autoclear={}",
                    d["dev"], d["sequence"], d["autoclear"]
                );
                assert_eq!(s(&d, "table"), kind);
                assert!(b(&d["volumes"][usize::from(with_neighbor)], "free"));
                let q = json!({"op":"benchmark","disk":id,"whole":true,"token":d["token"],"test":"seq1","mode":"write","rangeMiB":64,"runs":1,"automatic":true,"temporary":true,"preset":"flash"});
                let cancel = std::sync::Arc::new(AtomicBool::new(false));
                let stop_flag = cancel.clone();
                let original = d["volumes"][0]["dev"].clone();
                let created = std::sync::Arc::new(AtomicBool::new(false));
                let made_temp = created.clone();
                let report = run(&q.to_string(), &cancel, move |e| {
                    if e["stage"] == "create" {
                        made_temp.store(true, std::sync::atomic::Ordering::Release);
                    }
                    if with_neighbor && e["scratch"].is_string() {
                        assert_ne!(original, e["scratch"]);
                    }
                    if stop && e["test"] == "seq1" {
                        stop_flag.store(true, std::sync::atomic::Ordering::Release)
                    }
                })?;
                assert!(created.load(std::sync::atomic::Ordering::Acquire));
                if stop {
                    assert!(b(&report, "cancelled"))
                } else {
                    assert!(report["scores"]["seq1"]["write"]["iops"].as_f64().unwrap() > 0.)
                }
                let after = current()?;
                assert_eq!(d["volumes"], after["volumes"]);
                assert_eq!(d["table"], after["table"]);
            }
        }
        let d = current()?;
        send(
            json!({"op":"initialize","disk":id,"token":d["token"],"whole":true,"kind":"gpt","confirm":d["dev"]}),
        )?;
        let d = current()?;
        send(
            json!({"op":"create","disk":id,"token":d["token"],"key":d["volumes"][0]["key"],"kind":"ext4","label":"KeepMe","mib":200,"confirm":d["dev"]}),
        )?;
        for kind in ["ext4", "vfat"] {
            let d = current()?;
            if kind == "vfat" {
                let v = &d["volumes"][0];
                send(
                    json!({"op":"format","disk":id,"token":d["token"],"key":v["key"],"kind":kind,"label":"KeepMe","confirm":v["dev"]}),
                )?;
            }
            let d = current()?;
            let v = &d["volumes"][0];
            println!("automatic {}", v["fs"]);
            assert_eq!(v["fs"], kind);
            assert!(s(v, "label").eq_ignore_ascii_case("KeepMe"));
            assert!(!b(v, "busy"));
            let report = send(
                json!({"op":"benchmark","disk":id,"whole":true,"token":d["token"],"test":"rnd1","mode":"write","rangeMiB":16,"runs":1,"automatic":true,"temporary":true,"preset":"flash"}),
            )?;
            assert_eq!(report["scratch"], v["dev"]);
            let after = current()?;
            assert_eq!(after["volumes"], d["volumes"]);
            send(json!({"op":"mount","disk":id,"token":after["token"],"key":v["key"]}))?;
            let mounted = current()?;
            let path = &mounted["volumes"][0]["mount"];
            assert!(!path.as_str().unwrap().is_empty());
            let report = send(
                json!({"op":"benchmark","disk":id,"whole":true,"token":mounted["token"],"test":"seq1","mode":"both","rangeMiB":16,"runs":1,"automatic":true,"temporary":true,"preset":"flash"}),
            )?;
            assert_eq!(report["scratch"], v["dev"]);
            let still_mounted = current()?;
            assert_eq!(&still_mounted["volumes"][0]["mount"], path);
            send(json!({"op":"unmount","disk":id,"token":still_mounted["token"],"key":v["key"]}))?;
        }
        Ok(())
    };
    let result = test();
    let d = current()?;
    if !b(&d, "busy") {
        send(json!({"op":"detach","disk":id,"whole":true,"token":d["token"]}))?;
        fs::remove_file(image)?;
    }
    result
}

#[test]
#[ignore = "needs UDisks2 privileges and a fresh directory for a disposable loop image"]
fn eject_format_and_delete_mounted_partitions() -> Result<()> {
    let image = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?.join("eject.img");
    let created = new_test_disk(&image, 256)?;
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let c = Connection::system()?;
    let current = || -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(350));
        scan(&objects(&c)?)
            .into_iter()
            .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
            .ok_or_else(|| "missing test loop".into())
    };
    let prepare = || -> Result<()> {
        let d = current()?;
        release::prepare(&c, std::slice::from_ref(&d), &d, &d, release::Mode::Eject)
    };
    let result = (|| -> Result<()> {
        let d = current()?;
        send(
            json!({"op":"initialize","disk":id,"whole":true,"token":d["token"],"kind":"gpt","confirm":d["dev"]}),
        )?;
        for kind in ["ext4", "vfat"] {
            let d = current()?;
            let gap = d["volumes"]
                .as_array()
                .unwrap()
                .iter()
                .rev()
                .find(|v| b(v, "free"))
                .ok_or("no space")?;
            send(
                json!({"op":"create","disk":id,"token":d["token"],"key":gap["key"],"kind":kind,"mib":96,"confirm":d["dev"]}),
            )?;
        }
        let mount_both = || -> Result<()> {
            for index in 0..2 {
                let d = current()?;
                let v = &d["volumes"][index];
                send(json!({"op":"mount","disk":id,"token":d["token"],"key":v["key"]}))?;
            }
            Ok(())
        };
        for _ in 0..3 {
            mount_both()?;
            let d = current()?;
            let parts = &d["volumes"];
            assert!(!s(&parts[1], "mount").is_empty());
            let held = File::open(s(&parts[0], "mount"))?;
            // A normal release must fail. Eject retries that busy mount with force.
            let err = release::prepare(
                &c,
                std::slice::from_ref(&d),
                &d,
                &d,
                release::Mode::Graceful,
            )
            .unwrap_err();
            println!("Open directory prevented normal release: {err}");
            assert!(b(&current()?["volumes"][0], "busy"));
            prepare()?;
            assert!(!b(&current()?, "busy"));
            drop(held);
        }
        mount_both()?;
        let d = current()?;
        let v = &d["volumes"][0];
        let mut request = json!({"op":"format","disk":id,"token":d["token"],"key":v["key"],
            "confirm":v["dev"],"kind":"invalid"});
        assert!(send(request.clone()).is_err());
        assert_eq!(current()?["token"], d["token"]);
        request["kind"] = json!("vfat");
        send(request)?;
        let after = current()?;
        assert_eq!(s(&after["volumes"][0], "fs"), "vfat");
        assert_eq!(s(&after["volumes"][0], "version"), "FAT32");
        assert!(!b(&after["volumes"][0], "busy"));
        assert_eq!(after["volumes"][1]["mounts"], d["volumes"][1]["mounts"]);
        send(
            json!({"op":"mount","disk":id,"token":after["token"],"key":after["volumes"][0]["key"]}),
        )?;
        let d = current()?;
        assert!(
            d["volumes"].as_array().unwrap()[..2]
                .iter()
                .all(|v| b(v, "busy"))
        );
        let first = &d["volumes"][0];
        let second = &d["volumes"][1];
        let proof = std::path::Path::new(s(second, "mount")).join("keep.txt");
        fs::write(&proof, "still mounted")?;
        let mut delete = json!({"op":"delete","disk":id,"token":d["token"],
            "key":first["key"],"confirm":second["dev"]});
        assert!(send(delete.clone()).is_err());
        assert_eq!(current()?["token"], d["token"]);
        delete["confirm"] = first["dev"].clone();
        send(delete)?;
        let d = current()?;
        let remaining = d["volumes"].as_array().unwrap();
        assert!(remaining.iter().all(|v| v["key"] != first["key"]));
        let sibling = remaining
            .iter()
            .find(|v| v["key"] == second["key"])
            .unwrap();
        assert_eq!(sibling["mounts"], second["mounts"]);
        assert_eq!(fs::read_to_string(proof)?, "still mounted");
        println!("Deleted mounted partition, sibling still mounted and readable");
        send(
            json!({"op":"initialize","disk":id,"whole":true,"token":d["token"],"kind":"dos","confirm":d["dev"]}),
        )?;
        let after = current()?;
        assert_eq!(s(&after, "table"), "dos");
        assert!(!b(&after, "busy"));
        assert!(
            after["volumes"]
                .as_array()
                .unwrap()
                .iter()
                .all(|v| b(v, "free"))
        );
        Ok(())
    })();
    if result.is_err() {
        let _ = prepare();
    }
    let d = current()?;
    if !b(&d, "busy") {
        send(json!({"op":"detach","disk":id,"whole":true,"token":d["token"]}))?;
        fs::remove_file(image)?;
    }
    result
}

#[test]
#[ignore = "VM only, requires UDisks privileges and a new DRIVES_TEST_DIR"]
fn resize_round_trip() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let kind = std::env::var("DRIVES_TEST_FS")?;
    let image = dir.join("resize.img");
    let created = new_test_disk(&image, 1540)?;
    let id = s(&created, "select");
    let c = Connection::system()?;
    let current = || -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(350));
        let mut list = scan(&objects(&c)?);
        resize::annotate(&c, &mut list);
        list.into_iter()
            .find(|d| {
                id.starts_with("/org/freedesktop/UDisks2/block_devices/loop")
                    && s(d, "id") == id
                    && s(d, "file") == image.to_str().unwrap()
            })
            .ok_or_else(|| "unexpected loop identity".into())
    };
    let action = |op: &str, index: usize, mib: u64, format: &str| -> Result<Json> {
        let d = current()?;
        let v = &d["volumes"][index];
        let whole = matches!(op, "initialize" | "detach");
        if op == "resize" {
            println!(
                "{kind} from {} to {mib} MiB, limits {}",
                n(v, "size") / MIB,
                v["resize"]
            );
        }
        send(
            json!({"op":op,"disk":id,"whole":whole,"key":v["key"],"token":d["token"],"mib":mib,"kind":format,
            "confirm":if whole || b(v,"free"){&d["dev"]}else{&v["dev"]}}),
        )
    };
    let result = (|| -> Result<()> {
        action("initialize", 0, 0, "gpt")?;
        action("create", 0, 1024, &kind)?;
        action("create", 1, 128, "ext4")?;
        let d = current()?;
        let neighbor = d["volumes"][1].clone();
        let original = d["volumes"][0].clone();
        if action("resize", 0, 1100, "").is_ok() {
            return Err("grew across neighbor".into());
        }
        let mounted = action("mount", 0, 0, "")?;
        let path = std::path::PathBuf::from(
            s(&mounted, "message")
                .strip_prefix("Mounted at ")
                .ok_or("mount failed")?,
        )
        .join("resize-check.bin");
        let bytes: Vec<_> = (0..1024 * 1024).map(|i| (i % 251) as u8).collect();
        fs::write(&path, &bytes)?;
        if kind != "btrfs" {
            if action("resize", 0, 768, "").is_ok() {
                return Err("unsafe mounted shrink".into());
            }
            action("unmount", 0, 0, "")?;
        }
        let mut stale = None;
        // On this 1 GiB XFS fixture, the fourth allocation group starts
        // at 768 MiB. Check the rejected boundary as well as valid sizes.
        let sizes = if kind == "xfs" {
            if action("resize", 0, 768, "").is_ok()
                || n(&current()?["volumes"][0], "size") != 1024 * MIB
            {
                return Err("XFS shrink crossed an allocation group".into());
            }
            [928, 992, 896, 1024]
        } else {
            [768, 960, 640, 1024]
        };
        // Repeat the exFAT shrink/grow pair to exercise asynchronous
        // filesystem re-identification between the two resize steps.
        let rounds = if kind == "exfat" { 4 } else { 1 };
        for mib in sizes.into_iter().cycle().take(rounds * sizes.len()) {
            let d = current()?;
            let v = &d["volumes"][0];
            if v["resize"].is_null() {
                return Err("missing resize".into());
            }
            if let Some(old) = stale.take()
                && send(old).is_ok()
            {
                return Err("accepted stale layout".into());
            }
            stale = Some(
                json!({"op":"resize","disk":id,"key":v["key"],"token":d["token"],"confirm":v["dev"],"mib":840}),
            );
            action("resize", 0, mib, "")?;
            let after = current()?;
            if n(&after["volumes"][0], "size") != mib * MIB
                || !after["volumes"].as_array().unwrap().contains(&neighbor)
            {
                return Err("wrong size or neighbor changed".into());
            }
            if kind == "exfat" {
                let resized = &after["volumes"][0];
                for field in ["uuid", "partUuid", "offset", "fs", "label"] {
                    if resized[field] != original[field] {
                        return Err(format!("exFAT {field} changed after resize").into());
                    }
                }
                action("check", 0, 0, "")?;
            }
            if kind == "ntfs" {
                let dev = s(&after["volumes"][0], "dev");
                if !dev.starts_with("/dev/loop") || dev != format!("{}p1", s(&after, "dev")) {
                    return Err("unexpected test partition".into());
                }
                let run = |cmd: &str, args: &[&str]| -> Result<bool> {
                    Ok(std::process::Command::new(cmd)
                        .args(args)
                        .arg(dev)
                        .output()?
                        .status
                        .success())
                };
                for key in [
                    "partUuid", "partType", "flags", "offset", "uuid", "name", "number",
                ] {
                    if after["volumes"][0][key] != original[key] {
                        return Err(format!("NTFS identity changed: {key}").into());
                    }
                }
                let data = std::process::Command::new("ntfscat")
                    .args([dev, "/resize-check.bin"])
                    .output()?;
                if !data.status.success() || data.stdout != bytes {
                    return Err("NTFS test file changed".into());
                }
                // Independent check that the next resize will be accepted.
                if !run("ntfsresize", &["--info"])? {
                    return Err("NTFS resize left a pending check".into());
                }
                if mib == 768 {
                    // Simulate a pending check on the disposable volume before growth.
                    if !run("ntfsfix", &[])? || run("ntfsresize", &["--info"])? {
                        return Err("could not schedule an NTFS check".into());
                    }
                    let err = action("resize", 0, 960, "")
                        .err()
                        .ok_or("accepted dirty NTFS")?;
                    if !err.to_string().contains("chkdsk")
                        || n(&current()?["volumes"][0], "size") != mib * MIB
                        || run("ntfsresize", &["--info"])?
                    {
                        return Err("did not preserve pre-existing NTFS check".into());
                    }
                    action("repair", 0, 0, "")?;
                }
            }
        }
        if kind != "btrfs" {
            action("check", 0, 0, "")?;
            action("mount", 0, 0, "")?;
        }
        if fs::read(&path)? != bytes {
            return Err("payload changed".into());
        }
        if kind == "ntfs" {
            // A synthetic hiberfile exercises the native Windows safety probe.
            let mut header = vec![0u8; 8192];
            header[..4].copy_from_slice(b"hibr");
            fs::write(path.with_file_name("hiberfil.sys"), header)?;
            action("unmount", 0, 0, "")?;
            let result = action("resize", 0, 768, "")
                .err()
                .ok_or("accepted hibernated NTFS")?;
            if !result.to_string().contains("hibernated")
                || n(&current()?["volumes"][0], "size") != 1024 * MIB
            {
                return Err(format!("failed hibernation protection: {result}").into());
            }
        }
        if kind == "ext4" {
            action("unmount", 0, 0, "")?;
            action("resize", 0, 768, "")?;
            action("mount", 0, 0, "")?;
            action("resize", 0, 1024, "")?;
            if fs::read(&path)? != bytes {
                return Err("payload changed after online growth".into());
            }
        }
        Ok(())
    })();
    let d = current()?;
    release::prepare(&c, std::slice::from_ref(&d), &d, &d, release::Mode::Eject)?;
    action("detach", 0, 0, "")?;
    fs::remove_file(image)?;
    result
}

#[test]
#[ignore = "disposable VM only: temporary loop filesystems and UDisks mount entries"]
fn duplicate_mount_round_trip() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let image = dir.join("duplicate-test.img");
    let label = format!("Dm{}", std::process::id());
    let paths: Vec<String> = ["", "2", "3", "4", "5"]
        .iter()
        .map(|n| format!("/mnt/{label}{n}"))
        .collect();
    let separate = format!("/mnt/{label}Old");
    assert!(!fs::read_to_string("/etc/fstab")?.contains(&label));
    assert!(
        paths
            .iter()
            .chain([&separate])
            .all(|path| !std::path::Path::new(path).exists())
    );
    fs::write(dir.join("label"), &label)?;
    let created = send(json!({"op":"newImage","file":image,"mib":1024}))?;
    let id = s(&created, "select");
    assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
    let c = Connection::system()?;
    let snapshot = || -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(300));
        scan(&objects(&c)?)
            .into_iter()
            .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
            .ok_or_else(|| "test fixture disappeared".into())
    };
    let act = |index: usize, op: &str, extra: Json| -> Result<Json> {
        let d = snapshot()?;
        let v = &d["volumes"][index];
        let whole = matches!(op, "initialize" | "detach");
        let mut q = json!({"op":op,"whole":whole,"disk":id,"token":d["token"],"key":v["key"],"confirm":if whole||b(v,"free"){&d["dev"]}else{&v["dev"]}});
        q.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let result = send(q)?;
        if let Some(warning) = result["mountWarning"].as_str() {
            return Err(warning.into());
        }
        Ok(result)
    };
    let run = (|| -> Result<()> {
        act(0, "initialize", json!({ "kind":"gpt" }))?;
        for i in 0..5 {
            let kind = if i == 1 { "btrfs" } else { "ext4" };
            let (name, path) = if i == 3 {
                (format!("{label}Old"), &separate)
            } else {
                (label.clone(), &paths[i])
            };
            println!("creating {i} {kind} {name} {path}");
            let mut request = json!({"kind":kind,"mib":160,"label":name,"autoMount":i!=4,"mountPoint":path,"mountSource":"auto"});
            if i == 0 {
                request["mountFlags"] = json!("nodev,nosuid,noexec,nofail");
            }
            act(i, "create", request)?;
            if i == 3 {
                act(i, "label", json!({"label":label,"mountPoint":paths[i]}))?;
                act(i, "unmount", json!({}))?;
                act(i, "mount", json!({}))?;
            }
            if i == 4 {
                let current = snapshot()?;
                let v = &current["volumes"][i];
                act(
                    i,
                    "fstab",
                    json!({"mountType":"auto","mountSource":format!("UUID={}",s(v,"uuid")),"label":path,"options":"nosuid,nodev,nofail,x-gvfs-show"}),
                )?;
                act(i, "mount", json!({}))?;
            }
            let current = snapshot()?;
            for (j, dir) in paths.iter().enumerate().take(i + 1) {
                let v = &current["volumes"][j];
                let expected = format!("UUID={}", s(v, "uuid"));
                if v["mount"] != *dir
                    || v["fstab"]["dir"] != *dir
                    || v["fstab"]["source"] != expected
                    || v["label"] != label
                {
                    return Err(format!(
                        "unexpected mount {i}/{j}: {:?} {:?}",
                        v["mount"], v["fstab"]
                    )
                    .into());
                }
                if j == 0
                    && !s(&v["fstab"], "options")
                        .starts_with("nodev,nosuid,noexec,nofail,x-flufflinux-drives")
                {
                    return Err("edited mount flags changed during UUID migration".into());
                }
                if j == 1 && !s(&v["fstab"], "options").contains(BTRFS_MOUNT) {
                    return Err("lost BTRFS options".into());
                }
            }
            fs::write(format!("{}/marker", paths[i]), format!("partition-{i}"))?;
        }
        let volume = &snapshot()?["volumes"][1];
        let flags = "compress=zstd:1,noatime,noexec,nodev,nofail,x-flufflinux-drives";
        act(
            1,
            "fstab",
            json!({"mountType":"auto","mountSource":volume["fstab"]["source"],"label":paths[1],"options":flags}),
        )?;
        if snapshot()?["volumes"][1]["fstab"]["options"] != flags {
            return Err("BTRFS mount flag edits were not saved".into());
        }
        for pass in 0..3 {
            for i in 0..5 {
                let j = (i * 3 + pass) % 5;
                act(j, "unmount", json!({}))?;
                act(j, "mount", json!({}))?;
                if j < 2 {
                    let result = std::process::Command::new("findmnt")
                        .args(["-n", "-o", "OPTIONS", "--mountpoint", &paths[j]])
                        .output()?;
                    let opts = String::from_utf8(result.stdout)?;
                    if !result.status.success()
                        || !opts.trim().split(',').any(|opt| opt == "noexec")
                        || (j == 1
                            && (!opts.contains("compress=zstd:1,") || opts.contains("nosuid")))
                    {
                        return Err(
                            format!("edited flags not applied on {}: {opts}", paths[j]).into()
                        );
                    }
                }
                if fs::read_to_string(format!("{}/marker", paths[j]))? != format!("partition-{j}") {
                    return Err("wrong partition mounted".into());
                }
            }
            println!("verified all five markers after remount cycle {}", pass + 1);
        }
        // Include an entry first added via Partition Settings. Only the
        // targeted filesystem may lose its mount entry until disk format.
        act(4, "format", json!({"kind":"ext4"}))?;
        let table = fs::read_to_string("/etc/fstab")?;
        for (i, path) in paths.iter().enumerate() {
            assert_eq!(table.split_whitespace().any(|p| p == path), i != 4);
        }
        act(0, "initialize", json!({"kind":"gpt"}))?;
        assert!(!fs::read_to_string("/etc/fstab")?.contains(&label));
        println!("verified single partition and whole-drive cleanup");
        Ok(())
    })();
    for (i, path) in paths.iter().enumerate() {
        let current = snapshot()?;
        let v = &current["volumes"][i];
        if v.is_null() || b(v, "free") {
            continue;
        }
        if !s(v, "mount").is_empty() {
            act(i, "unmount", json!({}))?;
        }
        if v["fstab"]["dir"] == *path || v["fstab"]["dir"] == separate {
            act(i, "fstab", json!({"remove":true}))?;
        }
    }
    act(0, "detach", json!({}))?;
    for path in paths.iter().chain([&separate]) {
        if std::path::Path::new(path).exists() {
            fs::remove_dir(path)?;
        }
    }
    if fs::read_to_string("/etc/fstab")?.contains(&label) {
        return Err("test mount remains".into());
    }
    fs::remove_file(image)?;
    run
}

#[test]
#[ignore = "disposable VM only: attach two independent ext4 images with one label"]
fn duplicate_hotplug() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let label = format!("Dh{}", std::process::id());
    let paths = [format!("/mnt/{label}"), format!("/mnt/{label}2")];
    let images = [dir.join("first.img"), dir.join("second.img")];
    assert!(!fs::read_to_string("/etc/fstab")?.contains(&label));
    assert!(
        paths
            .iter()
            .all(|path| !std::path::Path::new(path).exists())
    );
    fs::write(dir.join("label"), &label)?;
    let c = Connection::system()?;
    let disk = |i: usize| -> Result<Json> {
        std::thread::sleep(std::time::Duration::from_millis(350));
        scan(&objects(&c)?)
            .into_iter()
            .find(|d| {
                s(d, "file") == images[i].to_str().unwrap() && s(d, "dev").starts_with("/dev/loop")
            })
            .ok_or_else(|| "missing hotplug image".into())
    };
    let action = |i: usize, op: &str, extra: Json| -> Result<Json> {
        let d = disk(i)?;
        let v = &d["volumes"][0];
        let mut q = json!({"op":op,"whole":op=="detach","disk":d["id"],"key":v["key"],"token":d["token"],"confirm":v["dev"]});
        q.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        send(q)
    };
    let run = (|| -> Result<()> {
        for i in 0..2 {
            File::create_new(&images[i])?.set_len(64 * MIB)?;
            if !std::process::Command::new("mkfs.ext4")
                .args(["-q", "-F", "-L", &label])
                .arg(&images[i])
                .status()?
                .success()
            {
                return Err("failed to create test image".into());
            }
            send(json!({"op":"attach","file":images[i]}))?;
            let d = disk(i)?;
            let v = &d["volumes"][0];
            if v["label"] != label || !v["fstab"].is_null() {
                return Err(format!("unexpected settings on image {i}: {:?}", v["fstab"]).into());
            }
            if i == 1 {
                action(0, "mount", json!({}))?;
                if fs::read_to_string(format!("{}/marker", paths[0]))? != "first" {
                    return Err("mounted wrong drive after attaching duplicate".into());
                }
            }
            action(
                i,
                "fstab",
                json!({"mountType":"auto","mountSource":format!("LABEL={label}"),"label":paths[i],"options":"nosuid,nodev,nofail"}),
            )?;
            action(i, "mount", json!({}))?;
            if disk(i)?["mount"] != paths[i] {
                return Err("unexpected mount folder".into());
            }
            if i == 0 {
                fs::write(format!("{}/marker", paths[i]), "first")?;
                action(i, "unmount", json!({}))?;
            }
        }
        for (i, path) in paths.iter().enumerate() {
            let d = disk(i)?;
            let saved = &d["volumes"][0]["fstab"];
            if saved["source"] != format!("UUID={}", s(&d, "uuid")) || saved["dir"] != *path {
                return Err(format!("unexpected saved mount after hotplug: {saved}").into());
            }
        }
        Ok(())
    })();
    for i in (0..2).rev() {
        let Ok(d) = disk(i) else { continue };
        if !s(&d, "mount").is_empty() {
            action(i, "unmount", json!({}))?;
        }
        if d["volumes"][0]["fstab"]["dir"] == paths[i] {
            action(i, "fstab", json!({"remove":true}))?;
        }
        action(i, "detach", json!({}))?;
        fs::remove_file(&images[i])?;
        if std::path::Path::new(&paths[i]).exists() {
            fs::remove_dir(&paths[i])?;
        }
    }
    run
}
