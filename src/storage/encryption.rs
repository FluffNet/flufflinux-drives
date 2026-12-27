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
    let mut cmd = if unsafe { libc::geteuid() } == 0 {
        let mut cmd = Command::new("/usr/bin/systemd-cryptenroll");
        cmd.args([
            "--unlock-key-file=/dev/stdin",
            "--tpm2-device=auto",
            "--tpm2-pcrs=7",
        ])
        .arg(device);
        cmd
    } else {
        session::ensure()?;
        let mut cmd = Command::new("/usr/bin/pkexec");
        cmd.args(["--disable-internal-agent", session::ENCRYPT, "enroll"])
            .arg(device.file_name().ok_or(StaleTarget)?);
        cmd
    };
    let mut child = cmd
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

// UDisks needs a passphrase or keyfile for Unlock. Ask cryptsetup to use
// the enrolled TPM token only, never its own interactive password prompt.
fn try_tpm(c: &Connection, v: &Json) -> Result<Option<std::path::PathBuf>> {
    if s(v, "fs") != "crypto_LUKS" || s(v, "version") != "2" || !tpm_available() {
        return Ok(None);
    }
    let mut options = s(&v["crypttab"], "options").split(',');
    let configured = options
        .clone()
        .any(|option| option.starts_with("tpm2-device="));
    // Never request admin authorization just to probe a password-only disk.
    let privileged = unsafe { libc::geteuid() } == 0;
    if !configured && !privileged {
        return Ok(None);
    }
    let uuid = luks_uuid(c, s(v, "id"))?;
    let path = Path::new("/dev/disk/by-uuid").join(&uuid);
    if uuid != s(v, "uuid") {
        return Err(StaleTarget.into());
    }
    if path.canonicalize().ok().as_deref() != Some(Path::new(s(v, "dev"))) {
        return Ok(None);
    }
    let name = format!("luks-{uuid}");
    let ro = b(v, "ro") || options.any(|opt| matches!(opt, "readonly" | "read-only" | "ro"));
    let mut cmd = if privileged {
        let mut cmd = Command::new("/usr/bin/cryptsetup");
        cmd.args([
            "open",
            "--type",
            "luks2",
            "--batch-mode",
            "--token-only",
            "--token-type",
            "systemd-tpm2",
        ]);
        if ro {
            cmd.arg("--readonly");
        }
        cmd.arg(path).arg(&name);
        cmd
    } else {
        session::ensure()?;
        let mut cmd = Command::new("/usr/bin/pkexec");
        cmd.args([
            "--disable-internal-agent",
            session::ENCRYPT,
            if ro { "open-ro" } else { "open" },
            &uuid,
        ]);
        cmd
    };
    let opened = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    Ok(opened.then(|| Path::new("/dev/mapper").join(name)))
}

pub(super) fn mapping<'a>(drives: &'a [Json], v: &Json) -> Option<&'a Json> {
    drives
        .iter()
        .find(|d| b(v, "unlocked") && d["id"] == v["cleartextId"] && d["backing"] == v["id"])
}

// UDisks also uses Error.Failed for device and I/O failures. Only classify
// an explicit credential rejection from Encrypted.Unlock.
fn incorrect_passphrase(name: &str, detail: &str) -> bool {
    if name != "org.freedesktop.UDisks2.Error.Failed" {
        return false;
    }
    let reason = detail
        .rsplit(':')
        .next()
        .unwrap_or_default()
        .trim()
        .trim_end_matches('.');
    [
        "Incorrect passphrase",
        "No key available with this passphrase",
    ]
    .iter()
    .any(|message| reason.eq_ignore_ascii_case(message))
}

pub(super) fn mount(c: &Connection, disk: &Json, v: &Json, password: &str) -> Result<Json> {
    if b(v, "unlocked") || b(v, "held") || b(v, "system") {
        return Err(StaleTarget.into());
    }
    let (expected_id, expected_dev) = if password.is_empty() {
        let Some(device) = try_tpm(c, v)? else {
            return Ok(
                json!({"passwordRequired":true,"disk":disk["id"],"token":disk["token"],"key":v["key"]}),
            );
        };
        (None, Some(device))
    } else {
        let reply = session::invoke(c, s(v, "id"), || {
            c.call_method(
                Some(SERVICE),
                s(v, "id"),
                Some("org.freedesktop.UDisks2.Encrypted"),
                "Unlock",
                &(password, session::options()),
            )
        });
        if let Err(zbus::Error::MethodError(name, detail, _)) = &reply {
            if let Some(result) = mount_auth_result(name.as_str()) {
                return Ok(result);
            }
            if incorrect_passphrase(name.as_str(), detail.as_deref().unwrap_or_default()) {
                return Ok(json!({
                    "incorrectPassphrase": true,
                    "drive": {"model":disk["model"], "vendor":disk["vendor"], "file":disk["file"]},
                    "partition": {"dev":v["dev"], "size":v["size"], "label":v["label"],
                        "name":v["name"], "fs":v["fs"], "version":v["version"]}
                }));
            }
        }
        let id: OwnedObjectPath = reply?.body().deserialize()?;
        (Some(id), None)
    };
    // Unlock and filesystem discovery are separate UDisks notifications.
    // Follow only the mapping we opened on the original media.
    for attempt in 0..=50 {
        if attempt != 0 {
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        let drives = scan(&objects(c)?);
        let parent = release::refresh(&drives, disk, v)?;
        let Some(mapped) = mapping(&drives, parent) else {
            continue;
        };
        if expected_id
            .as_ref()
            .is_some_and(|id| id.as_str() != s(mapped, "id"))
            || expected_dev.as_ref().is_some_and(|path| {
                path.canonicalize().ok().as_deref() != Some(Path::new(s(mapped, "dev")))
            })
        {
            return Err(StaleTarget.into());
        }
        let inner = &mapped["volumes"][0];
        let direct = inner["id"] == mapped["id"];
        let result = if direct && !s(inner, "mount").is_empty() {
            return Ok(json!({"message":format!("Mounted at {}",s(inner,"mount"))}));
        } else if direct && b(inner, "swap") {
            // Unlocking storage must never silently activate swap.
            return Ok(json!({"message":"Swap partition unlocked."}));
        } else if direct && b(inner, "filesystem") {
            mount_partition(c, inner)
        } else if attempt < 50 {
            continue;
        } else {
            Err("No mountable filesystem was found on the encrypted partition.".into())
        };
        if !result.as_ref().is_ok_and(|msg| msg["message"].is_string()) {
            // A denied or failed mount must not leave an idle mapping open.
            // Lock directly so a concurrent mount can never be unmounted here.
            if session::invoke(c, s(parent, "id"), || {
                c.call_method(
                    Some(SERVICE),
                    s(parent, "id"),
                    Some("org.freedesktop.UDisks2.Encrypted"),
                    "Lock",
                    &session::options(),
                )
            })
            .is_err()
            {
                return Err("Mount failed and the partition could not be locked again.".into());
            }
        }
        return result;
    }
    Err(
        "The partition was unlocked, but its mapping did not appear. Check the drive status."
            .into(),
    )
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
    fn distinguish_bad_credentials_from_other_unlock_errors() {
        let failed = "org.freedesktop.UDisks2.Error.Failed";
        let message = "Error unlocking /dev/sda1: Failed to activate device: Incorrect passphrase.";
        assert!(incorrect_passphrase(failed, message));
        assert!(incorrect_passphrase(
            failed,
            "No key available with this passphrase."
        ));
        assert!(!incorrect_passphrase(
            failed,
            "Error unlocking /dev/sda1: Input/output error"
        ));
        assert!(!incorrect_passphrase(
            failed,
            "No key available to unlock device /dev/sda1"
        ));
        assert!(!incorrect_passphrase(
            "org.freedesktop.UDisks2.Error.NotAuthorized",
            message
        ));
    }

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
            let mount = |password: &str| -> Result<Json> {
                let d = current()?;
                send(
                    json!({"op":"mount","disk":id,"key":id,"token":d["token"],"password":password}),
                )
            };
            let stop = |fs: &Json| -> Result<Json> {
                let d = current()?;
                send(json!({"op":"unmount","disk":id,"key":id,"token":d["token"],
                    "mappingId":fs["id"],"mappingToken":fs["token"]}))
            };
            assert!(b(&mount("")?, "passwordRequired"));
            let rejected = mount("incorrect")?;
            assert!(b(&rejected, "incorrectPassphrase"));
            assert_eq!(rejected["partition"]["dev"], d["dev"]);
            assert!(rejected.get("password").is_none());
            assert!(!b(&current()?, "unlocked"));
            for _ in 0..2 {
                mount(&key)?;
                let fs = snapshot()?;
                assert!(!s(&fs, "mount").is_empty());
                let mut stale = fs.clone();
                stale["token"] = json!("stale");
                assert!(stop(&stale).is_err());
                let busy = File::open(s(&fs, "mount"))?;
                assert!(stop(&fs).is_err());
                assert!(!s(&snapshot()?, "mount").is_empty());
                drop(busy);
                stop(&fs)?;
                assert!(!b(&current()?, "unlocked"));
                assert!(b(&mount("")?, "passwordRequired"));
            }
            let uuid = luks_uuid(&c, id)?;
            let path = Path::new("/dev/disk/by-uuid").join(uuid);
            enroll(&path, key.as_bytes())?;
            let result = mount("")?;
            assert!(s(&result, "message").starts_with("Mounted at "));
            let fs = snapshot()?;
            assert!(!s(&fs, "mount").is_empty());
            stop(&fs)?;
            assert!(!b(&current()?, "unlocked"));
            mount(&key)?;
            stop(&snapshot()?)?;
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
