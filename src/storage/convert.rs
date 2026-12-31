//! In-place conversion has no path through Block.Format.
use super::*;
use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};

use session::ENCRYPT as HELPER;

pub(super) fn validate(d: &Json, v: &Json, q: &Json) -> Result<()> {
    if !b(q, "encrypt") || !matches!(s(q, "encryptionMode"), "password" | "tpm") || b(q, "erase") {
        return Err("Choose a password or TPM recovery key.".into());
    }
    encryption::validate(q)?;
    if b(v, "system") || s(v, "mount") == "/" {
        return Err("To encrypt a system partition, restart in a recovery environment or a Fluff Linux Live session.".into());
    }
    if !b(v, "filesystem")
        || b(v, "held")
        || b(v, "encrypted")
        || b(v, "unlocked")
        || b(v, "ro")
        || b(d, "ro")
        || b(v, "container")
        || s(v, "backing").len() > 1
        || s(d, "backing").len() > 1
        || s(v, "uuid").is_empty()
        || s(v, "dev").is_empty()
        || s(d, "sequence").is_empty()
        || v["crypttab"].is_object()
        || !matches!(
            s(v, "fs"),
            "ext2" | "ext3" | "ext4" | "btrfs" | "xfs" | "exfat" | "ntfs" | "vfat"
        )
        || (s(v, "fs") == "vfat" && s(v, "version") != "FAT32")
        || matches!(
            s(v, "partType").to_ascii_lowercase().as_str(),
            "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
                | "0xef"
                | "0x27"
                | "0x42"
                | "e3c9e316-0b5c-4db8-817d-f92df00215ae"
                | "de94bba4-06d1-4d40-a16a-bfd50179d6ac"
        )
    {
        return Err(
            "Choose a writable, unencrypted data partition with a supported filesystem.".into(),
        );
    }
    let min = if matches!(s(v, "fs"), "ext2" | "ext3" | "ext4" | "exfat") {
        128
    } else {
        320
    };
    if n(v, "size") < min * MIB {
        return Err("This partition is too small for in-place encryption.".into());
    }
    Ok(())
}

pub(super) fn run(
    c: &Connection,
    drives: &[Json],
    d: &Json,
    v: &Json,
    q: &Json,
    progress: impl Fn(Json),
) -> Result<Json> {
    validate(d, v, q)?;
    if v["fstab"].is_object() {
        collisions::uuid_source(drives, v)?;
    }
    if !cfg!(test) && !std::path::Path::new(HELPER).is_file() {
        return Err(
            "Install the Drives encryption helper before encrypting existing partitions.".into(),
        );
    }
    session::ensure()?;
    target(&scan(&objects(c)?), q)?;
    let request = json!({"dev":v["dev"],"uuid":v["uuid"],"fs":v["fs"],"bytes":v["size"],
        "sequence":d["sequence"],"automount":v["fstab"].is_object(),"tpm":s(q,"encryptionMode")=="tpm",
        "key":q["newPassword"]});
    // A busy filesystem must stop cleanly. Never force, detach or format it.
    if b(v, "busy") {
        release::prepare(c, drives, d, v, release::Mode::Graceful)?;
    }
    invoke(None, &request, &progress)
}

fn invoke(mode: Option<&str>, request: &Json, progress: &impl Fn(Json)) -> Result<Json> {
    let mut cmd = Command::new("/usr/bin/pkexec");
    cmd.args(["--disable-internal-agent", HELPER]);
    #[cfg(test)]
    if unsafe { libc::geteuid() } == 0 {
        cmd = Command::new(std::env::current_exe()?.with_file_name("drives-encrypt"));
    }
    if let Some(mode) = mode {
        cmd.arg(mode);
    }
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let written = child
        .stdin
        .take()
        .unwrap()
        .write_all(&serde_json::to_vec(request)?);
    let mut result = None;
    for line in BufReader::new(child.stdout.take().unwrap()).lines() {
        let Ok(line) = line else { break };
        if let Ok(msg) = serde_json::from_str::<Json>(&line) {
            if msg["progress"].is_number() {
                progress(msg)
            } else {
                result = Some(msg)
            }
        }
    }
    let status = child.wait()?;
    if let Some(msg) = result {
        if let Some(e) = msg["error"].as_str() {
            return Err(e.into());
        }
        if status.success() && msg["message"].is_string() {
            return Ok(msg);
        }
    }
    if matches!(status.code(), Some(126 | 127)) {
        return Err("Authorization to manage partition encryption was cancelled or denied.".into());
    }
    written?;
    Err("The conversion stopped unexpectedly. Check the partition before retrying.".into())
}

fn decrypt_target(drives: &[Json], q: &Json) -> Result<()> {
    let (disk, v) = target(drives, q)?;
    if s(q, "op") != "decrypt"
        || b(q, "whole")
        || !b(v, "encrypted")
        || s(v, "fs") != "crypto_LUKS"
        || s(v, "version") != "2"
        || n(v, "number") == 0
        || b(v, "system")
        || b(v, "ro")
        || b(disk, "ro")
        || s(disk, "sequence").is_empty()
        || s(v, "uuid").is_empty()
        || s(v, "dev").is_empty()
        || b(&v["crypttab"], "multiple")
        || b(&v["crypttab"], "keyfile")
        || s(disk, "backing").len() > 1
        || s(v, "backing").len() > 1
    {
        return Err(
            "Choose a writable LUKS2 data partition with a single unlock configuration.".into(),
        );
    }
    if b(v, "unlocked") {
        let mapped = encryption::mapping(drives, v).ok_or(StaleTarget)?;
        let inner = &mapped["volumes"][0];
        if mapped["id"] != q["mappingId"]
            || mapped["token"] != q["mappingToken"]
            || mapped["id"] != inner["id"]
            || !b(inner, "filesystem")
            || b(mapped, "system")
            || b(inner, "system")
            || b(inner, "held")
            || b(inner, "ro")
        {
            return Err(StaleTarget.into());
        }
    } else if b(v, "busy") || !s(q, "mappingId").is_empty() {
        return Err(StaleTarget.into());
    }
    Ok(())
}

pub(super) fn decrypt(
    c: &Connection,
    drives: &[Json],
    q: &Json,
    progress: impl Fn(Json),
) -> Result<Json> {
    decrypt_target(drives, q)?;
    let (disk, v) = target(drives, q)?;
    let password = s(q, "password");
    let tpm = password.is_empty();
    let request = json!({"dev":v["dev"],"fs":v["fs"],"uuid":v["uuid"],"sequence":disk["sequence"],"bytes":v["size"],"key":password,"tpm":tpm});
    session::ensure()?;
    decrypt_target(&scan(&objects(c)?), q)?;
    // Verify while mounted, before closing any filesystem. A cached mapping
    // never replaces a fresh TPM challenge or password.
    let check = invoke(Some("verify-decrypt"), &request, &progress)?;
    match s(&check, "message") {
        "credential-required" => {
            return Ok(
                json!({"passwordRequired":true,"incorrectPassphrase":!tpm,"disk":disk["id"],"token":disk["token"],"key":v["key"],"mappingToken":q["mappingToken"]}),
            );
        }
        "verified" => (),
        _ => return Err("Could not verify the unlock method.".into()),
    }
    let fresh = scan(&objects(c)?);
    decrypt_target(&fresh, q)?;
    release::prepare(c, &fresh, disk, v, release::Mode::Graceful)?;
    let latest = scan(&objects(c)?);
    let part = release::refresh(&latest, disk, v)?;
    if b(part, "busy") || b(part, "system") || b(part, "ro") {
        return Err(StaleTarget.into());
    }
    let result = invoke(Some("decrypt"), &request, &progress)?;
    if s(v, "partType").eq_ignore_ascii_case("ca7d7ccb-63ed-4c53-861c-1742536059cc") {
        // Only retag an explicit Linux LUKS type. Never change boot or
        // recovery roles, and never act on a replacement partition.
        for _ in 0..30 {
            let list = scan(&objects(c)?);
            let Some(d) = list
                .iter()
                .find(|d| d["id"] == disk["id"] && d["sequence"] == disk["sequence"])
            else {
                break;
            };
            let Some(p) = d["volumes"]
                .as_array()
                .and_then(|parts| parts.iter().find(|p| p["id"] == v["id"]))
            else {
                break;
            };
            if ["size", "offset", "partUuid", "partType", "dev"]
                .iter()
                .any(|k| v[*k] != p[*k])
                || b(p, "system")
                || b(p, "busy")
            {
                break;
            }
            if b(p, "filesystem") && !b(p, "encrypted") {
                let ty = match s(p, "fs") {
                    "ntfs" | "exfat" | "vfat" => new_partition_type("gpt", s(p, "fs"), false),
                    "ext2" | "ext3" | "ext4" | "xfs" | "btrfs" => {
                        "0fc63daf-8483-4772-8e79-3d69d8477de4"
                    }
                    _ => break,
                };
                let id = s(p, "id");
                if session::invoke(c, id, || {
                    c.call_method(
                        Some(SERVICE),
                        id,
                        Some("org.freedesktop.UDisks2.Partition"),
                        "SetType",
                        &(ty, session::options()),
                    )
                })
                .is_ok()
                {
                    return Ok(result);
                }
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        return Err(
            "The partition was decrypted. Check the GPT partition type in Partition Settings."
                .into(),
        );
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_plain_filesystems_with_explicit_consent() {
        let q = json!({"op":"encrypt","encrypt":true,"newPassword":"test","repeat":"test","encryptionMode":"password","key":"v","disk":"d","token":"t","confirm":"/dev/test1"});
        let v = json!({"key":"v","filesystem":true,"size":1024*MIB,"dev":"/dev/test1","fs":"btrfs","uuid":"u","mount":"/mnt/media","busy":true,"fstab":{"dir":"/mnt/media"}});
        let d = json!({"id":"d","token":"t","sequence":"1","volumes":[v]});
        assert!(validate(&d, &v, &q).is_ok());
        for kind in ["vfat", "exfat", "ntfs", "xfs"] {
            let mut data = v.clone();
            data["fs"] = json!(kind);
            data["version"] = json!("FAT32");
            assert!(validate(&d, &data, &q).is_ok());
            data["partType"] = json!("c12a7328-f81f-11d2-ba4b-00a0c93ec93b");
            assert!(validate(&d, &data, &q).is_err());
        }
        for prop in ["system", "held", "encrypted", "ro", "container", "unlocked"] {
            let mut bad = v.clone();
            bad[prop] = json!(true);
            assert!(validate(&d, &bad, &q).is_err());
        }
        for (prop, value) in [
            ("fs", json!("iso9660")),
            ("uuid", json!("")),
            ("backing", json!("/dm")),
            ("mount", json!("/")),
        ] {
            let mut bad = v.clone();
            bad[prop] = value;
            assert!(validate(&d, &bad, &q).is_err());
        }
        for prop in ["confirm", "token", "key"] {
            let mut stale = q.clone();
            stale[prop] = json!("stale");
            assert!(target(std::slice::from_ref(&d), &stale).is_err());
        }
        for prop in ["encrypt", "repeat", "encryptionMode"] {
            let mut missing = q.clone();
            missing[prop] = Json::Null;
            assert!(validate(&d, &v, &missing).is_err());
        }
    }
}
