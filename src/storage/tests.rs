use super::*;

fn send(q: Json) -> Result<Json> {
    run(&q.to_string(), &AtomicBool::new(false), |_| {})
}
#[test]
fn refuse_stale_or_unsafe_targets() {
    let drives = [
        json!({"id":"d","token":"1","dev":"/dev/test","busy":true,"volumes":[
        {"key":"a","dev":"/dev/a","ro":true},{"key":"b","dev":"/dev/b","system":true},{"key":"c","dev":"/dev/c"}]}),
    ];
    let mut q = json!({"op":"format","disk":"d","key":"c","token":"1","confirm":"/dev/c"});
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
    assert!(target(&drives, &q).is_err());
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
#[ignore = "requires UDisks2 privileges and a fresh writable test directory"]
fn loop_round_trip() -> Result<()> {
    let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
    let image = dir.join("device.img");
    let backup = dir.join("backup.img");
    let created = send(json!({"op":"newImage","file":image,"mib":256}))?;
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
        action(
            "create",
            false,
            json!({"kind":"ext4","label":"FluffTest","mib":100}),
        )?;
        action("name", false, json!({"label":"Testing"}))?;
        action("label", false, json!({"label":"Drives"}))?;
        action("check", false, json!({}))?;
        action("resize", false, json!({"mib":124}))?;
        action("resize", false, json!({"mib":100}))?;
        let mount = action("mount", false, json!({}))?;
        let dir = s(&mount, "message").strip_prefix("Mounted at ").unwrap();
        let payload = vec![41u8; 4096 * 65];
        fs::write(std::path::Path::new(dir).join("proof"), &payload)?;
        assert!(action("delete", false, json!({})).is_err());
        assert!(action("benchmark", true, json!({"writeTest":true})).is_err());
        action("unmount", false, json!({}))?;
        action("repair", false, json!({}))?;
        let report = action("benchmark", true, json!({"samples":60,"sampleSize":1}))?;
        assert_eq!(report["reads"].as_array().unwrap().len(), 60);
        let write_report = action(
            "benchmark",
            true,
            json!({"samples":50,"sampleSize":1,"writeTest":true}),
        )?;
        assert_eq!(write_report["writes"].as_array().unwrap().len(), 50);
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
        assert!(action("unlock", false, json!({"password":"test1"})).is_err());
        action("unlock", false, json!({"password":"test2"}))?;
        action("lock", false, json!({}))?;
        action("delete", false, json!({}))?;
        action("initialize", true, json!({"kind":"dos"}))?;
        action(
            "create",
            false,
            json!({"kind":"vfat","mib":220,"label":"TEST"}),
        )?;
        for kind in ["exfat", "ntfs", "btrfs", "swap"] {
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
    for _ in 0..16 {
        let ro = send(json!({"op":"attach","file":image,"readOnly":true}))?;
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
