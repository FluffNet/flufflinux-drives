//! Offline conversion of data filesystems. Never resize the partition itself.
use super::*;
use std::os::unix::fs::FileExt;

pub(super) mod exfat;

pub(super) fn valid_id(kind: &str, id: &str) -> bool {
    match kind {
        "vfat" | "exfat" => {
            id.len() == 9
                && id.bytes().enumerate().all(|(i, c)| {
                    if i == 4 {
                        c == b'-'
                    } else {
                        c.is_ascii_hexdigit()
                    }
                })
        }
        "ntfs" => id.len() == 16 && id.bytes().all(|c| c.is_ascii_hexdigit()),
        "btrfs" | "ext2" | "ext3" | "ext4" | "xfs" => valid_uuid(id),
        _ => false,
    }
}

impl Device<'_> {
    pub(super) fn portable(&self) -> bool {
        matches!(self.kind, "vfat" | "exfat" | "ntfs")
    }

    pub(super) fn check_portable(&self) -> Result<()> {
        match self.kind {
            "vfat" => {
                if probe(self.path, "VERSION")? != "FAT32" {
                    return Err("Only FAT32 data partitions are supported.".into());
                }
                checked("fsck.fat", &["-n", self.path])?;
            }
            "exfat" => {
                let out = command("fsck.exfat")
                    .args(["-n", self.path])
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped())
                    .output()?;
                if !out.status.success()
                    || [&out.stdout, &out.stderr]
                        .iter()
                        .any(|s| String::from_utf8_lossy(s).contains("ERROR:"))
                {
                    return Err("Check and repair the exFAT filesystem before continuing.".into());
                }
            }
            "ntfs" => {
                checked("ntfs-3g.probe", &["--readwrite",self.path])
                    .and_then(|_|checked("ntfsinfo",&["-m",self.path]))
                    .map_err(|_|"NTFS is unavailable. Fully shut down Windows, check the filesystem and make sure ntfs-3g is installed.")?;
            }
            _ => return Err("Unsupported filesystem.".into()),
        }
        Ok(())
    }

    pub(super) fn check_data_partition(&self, dir: &str) -> Result<()> {
        const BOOT: &str =
            "LUKS encryption is unavailable for EFI, Windows system and recovery partitions.";
        if self.sys.join("partition").exists() {
            let kind = probe(self.path, "PART_ENTRY_TYPE")?.to_ascii_lowercase();
            if kind.is_empty()
                || matches!(
                    kind.as_str(),
                    "0xef"
                        | "0x27"
                        | "0x42"
                        | "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
                        | "de94bba4-06d1-4d40-a16a-bfd50179d6ac"
                        | "e3c9e316-0b5c-4db8-817d-f92df00215ae"
                )
            {
                return Err(BOOT.into());
            }
        }
        let reserved = |name: &str| {
            [
                "EFI",
                "Windows",
                "Boot",
                "bootmgr",
                "Recovery",
                "ntldr",
                "hiberfil.sys",
            ]
            .iter()
            .any(|p| p.eq_ignore_ascii_case(name))
        };
        let boot = if self.kind == "ntfs" {
            checked("ntfsls", &["-a", "-s", "-p", "/", self.path])?
                .lines()
                .any(reserved)
        } else {
            with_mount(self.path, self.kind, dir, true, || {
                for entry in fs::read_dir(dir)? {
                    if reserved(&entry?.file_name().to_string_lossy()) {
                        return Ok(true);
                    }
                }
                Ok(false)
            })?
        };
        if boot {
            return Err(BOOT.into());
        }
        Ok(())
    }

    pub(super) fn shrink_portable(&self, limit: u64) -> Result<()> {
        let size = || -> Result<u64> {
            let bytes = probe(self.path, "FSSIZE")?.parse::<u64>()?;
            if bytes == 0 || bytes > self.bytes {
                return Err("Invalid filesystem size.".into());
            }
            Ok(bytes)
        };
        let old = size()?;
        if self.kind == "ntfs" {
            self.shrink_ntfs(limit)?;
        } else if old > limit {
            match self.kind {
                "vfat" => {
                    checked("vfat-resize", &[self.path, &limit.to_string()])?;
                    // libparted can drop the boot-sector label while preserving
                    // the root directory label. Only repair that specific mismatch.
                    let check = command("fsck.fat")
                        .args(["-n", self.path])
                        .stdout(Stdio::piped())
                        .output()?;
                    if check.status.code() == Some(1)
                        && String::from_utf8_lossy(&check.stdout)
                            .contains("There is no label in boot sector, but there is volume label")
                    {
                        self.validate()?;
                        let status = command("fsck.fat").args(["-a", self.path]).status()?;
                        if !matches!(status.code(), Some(0 | 1)) {
                            return Err("Could not synchronize the FAT32 label.".into());
                        }
                    }
                }
                "exfat" => exfat::resize(self, limit, false)?,
                _ => return Err("Unsupported filesystem.".into()),
            }
        }
        self.validate()?;
        self.check_portable()?;
        if size()? > limit {
            return Err("The filesystem still occupies space needed by LUKS2.".into());
        }
        Ok(())
    }

    // LUKS2 reserves a working area in addition to its permanent header.
    // The final mapping can therefore be longer than the preflight limit.
    pub(super) fn finish_ntfs(&self, id: &str, key: &[u8]) -> Result<()> {
        let name = format!("drives-verify-{id}");
        let path = format!("/dev/mapper/{name}");
        keyed(
            "cryptsetup",
            &["open", "--type", "luks2", "--key-file=-", self.path, &name],
            key,
        )?;
        let result = (|| -> Result<()> {
            if probe(&path, "UUID")? != self.id {
                return Err("Unexpected NTFS volume.".into());
            }
            let len = checked("blockdev", &["--getsize64", &path])?
                .trim()
                .parse::<u64>()?;
            let file = File::open(&path)?;
            let serial = ntfs_records(&file, self.bytes - RESERVE)?;
            if len > self.bytes - RESERVE {
                checked("ntfsfix", &["-d", &path])?;
            }
            if ntfs_records(&file, len)? != serial {
                return Err("NTFS verification failed.".into());
            }
            checked("ntfs-3g.probe", &["--readwrite", &path])?;
            Ok(())
        })();
        checked("cryptsetup", &["close", &name])?;
        result
    }

    fn shrink_ntfs(&self, limit: u64) -> Result<()> {
        let file = File::open(self.path)?;
        let original = ntfs_records(&file, self.bytes)?;
        if !Path::new("/usr/bin/ntfsfix").is_file() {
            return Err("Install ntfs-3g before encrypting NTFS.".into());
        }
        let size = limit.to_string();
        let args = ["--no-progress-bar", "--size", &size, self.path];
        // Run a no-write trial and answer the normal confirmation on stdin.
        // Never override a pre-existing dirty flag or ignore bad sectors.
        checked(
            "ntfsresize",
            &[
                "--no-action",
                "--no-progress-bar",
                "--size",
                &size,
                self.path,
            ],
        )?;
        self.validate()?;
        let mut child = command("ntfsresize")
            .args(args)
            .stdin(Stdio::piped())
            .spawn()?;
        let reply = child.stdin.take().unwrap().write_all(b"y\n");
        if !child.wait()?.success() {
            return Err(
                "NTFS resize failed. Check the filesystem in Windows before retrying.".into(),
            );
        }
        reply?;
        if ntfs_records(&file, limit)? != original {
            return Err("The NTFS volume ID changed. Encryption stopped.".into());
        }
        // As in the regular resize workflow, finish the check scheduled by
        // ntfsresize only after verifying the new primary and backup records.
        self.validate()?;
        checked("ntfsfix", &["-d", self.path])?;
        if ntfs_records(&file, limit)? != original {
            return Err("NTFS verification failed.".into());
        }
        Ok(())
    }
}

fn ntfs_records(file: &File, end: u64) -> Result<[u8; 8]> {
    let mut boot = [0; 512];
    file.read_exact_at(&mut boot, 0)?;
    let sector = u64::from(u16::from_le_bytes(boot[11..13].try_into()?));
    let count = u64::from_le_bytes(boot[40..48].try_into()?);
    if &boot[3..11] != b"NTFS    "
        || boot[510..] != [0x55, 0xaa]
        || !matches!(sector, 512 | 1024 | 2048 | 4096)
        || count == 0
        || count.checked_mul(sector).is_none_or(|size| size >= end)
    {
        return Err("Invalid NTFS boot record.".into());
    }
    let mut copy = [0; 512];
    file.read_exact_at(&mut copy, end - sector)?;
    if boot != copy {
        return Err("The NTFS boot records do not match. Check this partition in Windows.".into());
    }
    Ok(boot[72..80].try_into()?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn portable_ids() {
        for kind in ["vfat", "exfat"] {
            assert!(valid_id(kind, "BEEF-1234"));
            assert!(!valid_id(kind, "1234/ABCD"));
            assert!(!valid_id(kind, "01234-123"));
        }
        assert!(valid_id("ntfs", "0123456789ABCDEF"));
        assert!(!valid_id("ntfs", "0123456789ABCDEG"));
        assert!(!valid_id("ext4", "ABCD-1234"));
        assert!(!valid_id("ntfs", "ABCD-1234"));
    }
}
