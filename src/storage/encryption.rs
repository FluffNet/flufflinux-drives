// Recovery-key handling and TPM policy from fluffinstall (see LICENSE.fluffinstall).
use super::*;
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};

pub fn tpm_available() -> bool {
    Path::new("/dev/tpmrm0").exists()
        && Path::new("/usr/bin/systemd-cryptenroll").exists()
        && Path::new("/usr/bin/pkexec").exists()
        && fs::read_to_string("/sys/class/tpm/tpm0/tpm_version_major")
            .is_ok_and(|v| v.trim() == "2")
}

pub fn recovery_key() -> std::io::Result<String> {
    let mut bytes = [0u8; 16];
    fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|b| format!("{:02X}{:02X}", b[0], b[1]))
        .collect::<Vec<_>>()
        .join("-"))
}

fn valid_recovery_key(key: &[u8]) -> bool {
    key.len() == 39
        && key
            .split(|b| *b == b'-')
            .all(|part| part.len() == 4 && part.iter().all(u8::is_ascii_hexdigit))
}

pub fn save_recovery_key(path: &Path, key: &[u8]) -> std::io::Result<()> {
    if !path.is_absolute() || !valid_recovery_key(key) {
        return Err(std::io::ErrorKind::InvalidInput.into());
    }
    // Write privately alongside the destination, then replace only after a full write.
    let mut nonce = [0u8; 16];
    fs::File::open("/dev/urandom")?.read_exact(&mut nonce)?;
    let temp = path.with_file_name(format!(
        ".flufflinux-drives-{:032x}",
        u128::from_ne_bytes(nonce)
    ));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)?;
    let result = file
        .write_all(key)
        .and_then(|_| file.sync_all())
        .and_then(|_| fs::rename(&temp, path));
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

// Check before releasing mounts or creating any partition.
pub(super) fn validate(q: &Json) -> Result<()> {
    let key = s(q, "newPassword").as_bytes();
    if !b(q, "encrypt") {
        return match s(q, "encryptionMode") {
            "" | "off" => Ok(()),
            _ => Err("Missing encryption key.".into()),
        };
    }
    if s(q, "op") == "initialize" || s(q, "kind") == "empty" {
        return Err("Select a filesystem for encryption.".into());
    }
    check_password(q)?;
    match s(q, "encryptionMode") {
        "tpm" if valid_recovery_key(key) => {
            if !tpm_available() {
                return Err("TPM 2.0 is unavailable. Choose password encryption.".into());
            }
        }
        "" | "password" if key.len() <= 512 && key.iter().all(|b| matches!(b, b' '..=b'~')) => {}
        _ => return Err("Invalid drive encryption settings.".into()),
    }
    Ok(())
}

fn enroll(device: &Path, key: &[u8]) -> Result<()> {
    // Keep the key out of argv, environment, files and diagnostics.
    let mut child = Command::new("/usr/bin/pkexec")
        .args([
            "--disable-internal-agent",
            "/usr/bin/systemd-cryptenroll",
            "--unlock-key-file=/dev/stdin",
            "--tpm2-device=auto",
            "--tpm2-pcrs=7",
        ])
        .arg(device)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let written = child.stdin.take().unwrap().write_all(key);
    let status = child.wait()?;
    written?;
    if !status.success() {
        return Err("TPM enrollment failed.".into());
    }
    Ok(())
}

fn luks_uuid(c: &Connection, id: &str) -> Result<String> {
    let data = objects(c)?;
    let p = properties(&data, id, "Block");
    let uuid = get::<String>(p, "IdUUID");
    if get::<String>(p, "IdType") != "crypto_LUKS"
        || uuid.len() != 36
        || !uuid.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
    {
        return Err(StaleTarget.into());
    }
    Ok(uuid)
}

pub(super) fn finish(c: &Connection, id: &str, q: &Json) -> Result<()> {
    if s(q, "encryptionMode") != "tpm" {
        return Ok(());
    }
    // Enroll against the new LUKS UUID, never a potentially reused /dev/sdX name.
    let bind = || -> Result<String> {
        let uuid = luks_uuid(c, id)?;
        let device = Path::new("/dev/disk/by-uuid").join(&uuid);
        enroll(&device, s(q, "newPassword").as_bytes())?;
        if luks_uuid(c, id)? != uuid {
            return Err(StaleTarget.into());
        }
        Ok(uuid)
    };
    let uuid = bind().map_err(|_| "The partition was encrypted, but TPM setup failed. Use your saved recovery key to unlock it.")?;
    // Unlock this data partition at startup without making boot depend on it.
    let mut fields = Options::new();
    fields.insert("device", format!("UUID={uuid}\0").into_bytes().into());
    fields.insert("name", format!("luks-{uuid}\0").into_bytes().into());
    fields.insert("passphrase-path", vec![0u8].into());
    // UDisks requires both byte strings even when the TPM supplies the key.
    fields.insert("passphrase-contents", vec![0u8].into());
    fields.insert(
        "options",
        b"luks,nofail,headless,tpm2-device=auto\0".to_vec().into(),
    );
    c.call_method(Some(SERVICE), id, Some("org.freedesktop.UDisks2.Block"),
        "AddConfigurationItem", &(("crypttab", fields), Options::new()))
        .map_err(|_| "TPM enrollment succeeded, but automatic unlock at startup could not be configured. Keep your recovery key.")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_before_formatting() {
        let mut q = json!({"op":"format","kind":"ext4","encrypt":true,"encryptionMode":"password"});
        for key in ["", "é", "abc\n", "שלום", &"x".repeat(513)] {
            q["newPassword"] = json!(key);
            q["repeat"] = json!(key);
            assert!(validate(&q).is_err());
        }
        q["newPassword"] = json!(" a b~ ");
        q["repeat"] = q["newPassword"].clone();
        assert!(validate(&q).is_ok());
        q["encryptionMode"] = json!("tpm");
        assert!(validate(&q).is_err());
        q["encrypt"] = json!(false);
        assert!(validate(&q).is_err());
    }

    #[test]
    #[ignore = "requires TPM2 and UDisks privileges on a disposable VM"]
    fn tpm_round_trip() -> Result<()> {
        let dir = fs::canonicalize(std::env::var("DRIVES_TEST_DIR")?)?;
        let image = dir.join("new-tpm.img");
        let send = |q: Json| run(&q.to_string(), &AtomicBool::new(false), |_| {});
        let created = send(json!({"op":"newImage","file":image,"mib":256}))?;
        let id = s(&created, "select");
        assert!(id.starts_with("/org/freedesktop/UDisks2/block_devices/loop"));
        let c = Connection::system()?;
        let current = || -> Result<Json> {
            std::thread::sleep(std::time::Duration::from_millis(450));
            scan(&objects(&c)?)
                .into_iter()
                .find(|d| s(d, "id") == id && s(d, "file") == image.to_str().unwrap())
                .ok_or_else(|| "Missing test image.".into())
        };
        let test = || -> Result<()> {
            let d = current()?;
            let key = recovery_key()?;
            send(
                json!({"op":"format","disk":id,"key":id,"confirm":d["dev"],"token":d["token"],
                "kind":"ext4","encrypt":true,"encryptionMode":"password","newPassword":key,"repeat":key}),
            )?;
            let snapshot = || -> Result<Json> {
                let d = current()?;
                let msg = send(json!({"op":"scan"}))?;
                let drives = msg["drives"].as_array().unwrap();
                assert!(!drives.iter().any(|m| s(m, "backing") == id));
                let parent = drives
                    .iter()
                    .find(|p| p["id"] == d["id"])
                    .ok_or("Missing encrypted image")?;
                let part = &parent["volumes"][0];
                assert_eq!(part["key"], id);
                assert_eq!(s(&part["cleartext"], "fs"), "ext4");
                Ok(part["cleartext"].clone())
            };
            let fs = snapshot()?;
            send(json!({"op":"mount","disk":fs["id"],"key":fs["key"],"token":fs["token"]}))?;
            assert!(!s(&snapshot()?, "mount").is_empty());
            let d = current()?;
            send(json!({"op":"lock","disk":id,"key":id,"token":d["token"]}))?;
            assert!(!b(&current()?, "unlocked"));
            let uuid = luks_uuid(&c, id)?;
            let path = Path::new("/dev/disk/by-uuid").join(uuid);
            enroll(&path, key.as_bytes())?;
            let status = Command::new("/usr/bin/cryptsetup")
                .args([
                    "open",
                    "--test-passphrase",
                    "--token-only",
                    "--token-type",
                    "systemd-tpm2",
                ])
                .arg(&path)
                .status()?;
            if !status.success() {
                return Err("TPM token test failed.".into());
            }
            let d = current()?;
            let result =
                send(json!({"op":"unlock","disk":id,"key":id,"token":d["token"],"password":key}))?;
            assert_eq!(result["volume"], id);
            snapshot()?;
            Ok(())
        };
        let result = test();
        let d = current()?;
        if b(&d, "unlocked") {
            send(json!({"op":"lock","disk":id,"key":id,"token":d["token"]}))?;
        }
        let d = current()?;
        send(json!({"op":"detach","disk":id,"whole":true,"token":d["token"]}))?;
        fs::remove_file(image)?;
        result
    }

    #[test]
    fn export_exact_key_privately() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("fluff-export-{}", recovery_key().unwrap()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("key with spaces");
        let key = recovery_key().unwrap();
        save_recovery_key(&path, key.as_bytes()).unwrap();
        assert_eq!(fs::read(&path).unwrap(), key.as_bytes());
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o077, 0);
        assert!(save_recovery_key(&path, b"invalid").is_err());
        assert_eq!(fs::read(&path).unwrap(), key.as_bytes());
        let next = recovery_key().unwrap();
        save_recovery_key(&path, next.as_bytes()).unwrap();
        assert_eq!(fs::read(&path).unwrap(), next.as_bytes());
        fs::remove_file(path).unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
