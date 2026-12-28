//! Remove LUKS2 in place. Never use a cached mapping as proof of authorization.
use super::*;
use std::os::unix::fs::MetadataExt;

fn supported_layout(text: &str) -> Result<()> {
    let meta: Value = serde_json::from_str(text)?;
    let segment = &meta["segments"]["0"];
    if meta["segments"].as_object().is_none_or(|s| s.len() != 1)
        || segment["type"] != "crypt"
        || segment["size"] != "dynamic"
        || !segment["integrity"].is_null()
        || meta["config"]["requirements"]["mandatory"]
            .as_array()
            .is_some_and(|a| !a.is_empty())
        || meta["keyslots"]
            .as_object()
            .is_none_or(|slots| slots.values().any(|k| k["type"] == "reencrypt"))
    {
        return Err("This LUKS2 layout is unsupported or a conversion is unfinished. Finish the previous conversion before removing encryption.".into());
    }
    Ok(())
}

// A crash must leave the recovery header on persistent storage, never /run or
// the filesystem under conversion. Never reuse an existing header.
fn header_path(id: &str) -> Result<String> {
    let dir = Path::new("/var/lib/flufflinux-drives");
    match fs::DirBuilder::new().mode(0o700).create(dir) {
        Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e.into()),
        _ => (),
    }
    let meta = fs::symlink_metadata(dir)?;
    if !meta.is_dir() || meta.uid() != 0 || meta.mode() & 0o077 != 0 {
        return Err("Cannot secure the recovery header directory.".into());
    }
    let path = format!("/var/lib/flufflinux-drives/{id}.header");
    if Path::new(&path).try_exists()? {
        return Err(format!(
            "An earlier recovery header exists at {path}. Check it before continuing."
        )
        .into());
    }
    File::open("/var/lib")?.sync_all()?;
    Ok(path)
}

// Reclaim only the exact reserve used by Device::shrink. Preserve custom
// filesystem sizes and never expand a dirty or active filesystem.
fn reclaim_ext_reserve(d: &Device) -> Result<()> {
    if !matches!(d.kind, "ext2" | "ext3" | "ext4") || !d.bytes.is_multiple_of(MIB) {
        return Ok(());
    }
    d.validate()?;
    if d.ext_size()?.checked_add(RESERVE) != Some(d.bytes) {
        return Ok(());
    }
    d.check()?;
    d.validate()?;
    checked("e2fsck", &["-fp", d.path])?;
    d.validate()?;
    checked("resize2fs", &[d.path])?;
    d.validate()?;
    d.check()?;
    if d.ext_size()? != d.bytes {
        return Err("Could not reclaim the encryption reserve.".into());
    }
    Ok(())
}

pub(super) fn run(req: &Value, verify: bool) -> Result<String> {
    let d = Device::parse(req, true)?;
    if !d.sys.join("partition").exists() {
        return Err("Select a LUKS2 partition.".into());
    }
    d.identity()?;
    if probe(d.path, "VERSION")? != "2" {
        return Err("This operation requires LUKS2.".into());
    }
    let key = req["key"].as_str().ok_or("Missing credential.")?.as_bytes();
    let tpm = req["tpm"].as_bool().ok_or("Missing unlock method.")?;
    if key.is_empty() != tpm || key.len() > 4096 || key.contains(&0) {
        return Err("Invalid unlock method.".into());
    }
    let auth: &[&str] = if tpm {
        &["--token-only", "--token-type", "systemd-tpm2"]
    } else {
        &["--key-file=-", "--disable-external-tokens"]
    };
    let guard = File::open(d.path)?;
    if unsafe { libc::flock(guard.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err("Partition is busy.".into());
    }
    supported_layout(&checked(
        "cryptsetup",
        &["luksDump", "--dump-json-metadata", d.path],
    )?)?;
    let mut args = vec!["open", "--type", "luks2", "--batch-mode"];
    args.extend_from_slice(auth);
    if verify {
        args.extend(["--test-passphrase", d.path]);
        if keyed("cryptsetup", &args, key).is_err() {
            return Ok("credential-required".into());
        }
        return Ok("verified".into());
    }
    d.validate()?;
    // Obtain the original filesystem identity from a new read-only mapping.
    let name = format!("drives-inspect-{}", uuid()?);
    args.extend(["--readonly", d.path, &name]);
    keyed("cryptsetup", &args, key)
        .map_err(|_| "Could not unlock the partition again. Encryption was left in place.")?;
    let path = format!("/dev/mapper/{name}");
    let info = (|| -> Result<_> {
        let kind = probe(&path, "TYPE")?;
        let id = probe(&path, "UUID")?;
        if !portable::valid_id(&kind, &id) {
            return Err("Select an encrypted data filesystem.".into());
        }
        Ok((kind, id))
    })();
    checked("cryptsetup", &["close", &name])?;
    let (kind, id) = info?;
    let config = boot::decryption_config(&d, &id)?;
    let header = header_path(d.id)?;
    d.validate()?;
    let mut args = vec![
        "reencrypt",
        "--decrypt",
        "--type",
        "luks2",
        "--batch-mode",
        "--header",
        &header,
        "--progress-json",
        "--progress-frequency",
        "1",
    ];
    args.extend_from_slice(auth);
    args.push(d.path);
    let result = keyed("cryptsetup", &args, key);
    if result.is_err()
        || probe(d.path, "TYPE").ok().as_ref() != Some(&kind)
        || probe(d.path, "UUID").ok().as_ref() != Some(&id)
    {
        if Path::new(&header).exists() {
            return Err(format!("Could not verify decryption. Keep the recovery header at {header} and your password or recovery key. Do not format this partition.").into());
        }
        return Err("Decryption could not start. Check the drive and its unlock method.".into());
    }
    let plain = Device {
        kind: &kind,
        id: &id,
        ..d
    };
    let reclaimed = reclaim_ext_reserve(&plain);
    drop(guard);
    let _ = checked("udevadm", &["trigger", "--action=change", d.path]);
    if let Some(config) = config {
        config.apply_decryption().map_err(|_|format!("The partition was decrypted. Review the startup mount settings. The recovery header is at {header}."))?;
    }
    fs::remove_file(&header).map_err(|_| {
        format!("The partition was decrypted. Remove the old recovery header at {header}.")
    })?;
    reclaimed.map_err(|_| "The partition was decrypted, but Drives could not verify its full size. Check the filesystem before using it.")?;
    Ok("Partition decrypted.".into())
}

#[test]
fn refuses_mixed_and_interrupted_conversions() {
    let mut meta = json!({"segments":{"0":{"type":"crypt","size":"dynamic"}},"keyslots":{"0":{"type":"luks2"}}});
    assert!(supported_layout(&meta.to_string()).is_ok());
    meta["keyslots"]["1"] = json!({"type":"reencrypt"});
    assert!(supported_layout(&meta.to_string()).is_err());
    meta["keyslots"] = json!({});
    meta["segments"]["1"] = json!({"type":"linear"});
    assert!(supported_layout(&meta.to_string()).is_err());
}
