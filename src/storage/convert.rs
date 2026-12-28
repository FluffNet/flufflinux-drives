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
        return Err("Start from a Fluff Linux live USB to encrypt a system partition.".into());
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
    if n(v, "size") < 320 * MIB {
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
    if !std::path::Path::new(HELPER).is_file() {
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
        release::prepare(c, drives, d, v, release::Mode::Eject)?;
    }
    let mut child = Command::new("/usr/bin/pkexec")
        .args(["--disable-internal-agent", HELPER])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let written = child
        .stdin
        .take()
        .unwrap()
        .write_all(&serde_json::to_vec(&request)?);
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
        return Err("Authorization to encrypt the partition was cancelled or denied.".into());
    }
    written?;
    Err("Encryption stopped unexpectedly. Check the partition before retrying.".into())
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
