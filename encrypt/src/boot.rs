//! Preserve mount policy and prepare the stock Fluff Linux boot layout.
//! Never run programs or source configuration from the selected installation.
use super::*;
use std::os::unix::fs::MetadataExt;

fn source_matches(source: &str, device: &str, id: &str) -> bool {
    if source == format!("UUID={id}")
        || source == format!("/dev/disk/by-uuid/{id}")
        || source == device
    {
        return true;
    }
    let path = if let Some((kind, name)) = source.split_once('=') {
        let link = match kind {
            "PARTUUID" => "partuuid",
            "LABEL" => "label",
            "PARTLABEL" => "partlabel",
            _ => return false,
        };
        format!("/dev/disk/by-{link}/{name}")
    } else if source.starts_with("/dev/") {
        source.to_owned()
    } else {
        return false;
    };
    fs::canonicalize(path).is_ok_and(|p| p == Path::new(device))
}

fn fields(line: &str) -> Vec<&str> {
    line.split('#')
        .next()
        .unwrap_or_default()
        .split_whitespace()
        .collect()
}
fn regular(path: &Path) -> Result<String> {
    if !fs::symlink_metadata(path)?.is_file() {
        return Err("Unexpected configuration file type.".into());
    }
    Ok(fs::read_to_string(path)?)
}
fn crypttab(dir: &Path) -> Result<String> {
    let p = dir.join("crypttab");
    match fs::symlink_metadata(&p) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        _ => regular(&p),
    }
}
fn replace(path: &Path, data: &[u8], mode: u32) -> Result<()> {
    let temp = path.with_file_name(format!(".drives-{}", uuid()?));
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(mode)
        .open(&temp)?;
    let saved = (|| -> Result<()> {
        file.write_all(data)?;
        file.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(path.parent().unwrap())?.sync_all()?;
        Ok(())
    })();
    if saved.is_err() {
        let _ = fs::remove_file(temp);
    }
    saved
}

pub(super) struct Config {
    first: &'static str,
    old: String,
    new: String,
    old_crypt: String,
    new_crypt: String,
}
impl Config {
    fn write(&self, etc: &Path, forward: bool) -> Result<()> {
        let first = etc.join(self.first);
        let second = etc.join("crypttab");
        let (from, to, prev, next) = if forward {
            (&self.old, &self.new, &self.old_crypt, &self.new_crypt)
        } else {
            (&self.new, &self.old, &self.new_crypt, &self.old_crypt)
        };
        if regular(&first)? != *from || crypttab(etc)? != *prev {
            return Err("Mount or boot settings changed. Check them before continuing.".into());
        }
        let mode = fs::metadata(&first)?.mode() & 0o777;
        replace(&second, next.as_bytes(), 0o600)?;
        if let Err(e) = replace(&first, to.as_bytes(), mode) {
            replace(&second, prev.as_bytes(), 0o600)?;
            return Err(e);
        }
        Ok(())
    }
}

// Reverse only a single identifiable crypttab mapping. Leave unrelated
// entries, mount options and filesystem UUID mounts untouched.
pub(super) fn decryption_config(d: &Device, fs_id: &str) -> Result<Option<Config>> {
    let etc = Path::new("/etc");
    remove_mapping(
        regular(&etc.join("fstab"))?,
        crypttab(etc)?,
        d.path,
        d.id,
        fs_id,
    )
}

fn remove_mapping(
    old: String,
    old_crypt: String,
    device: &str,
    luks: &str,
    id: &str,
) -> Result<Option<Config>> {
    let mut new_crypt = String::new();
    let mut name = None;
    for line in old_crypt.split_inclusive('\n') {
        let c = fields(line);
        if c.len() < 2 || !source_matches(c[1], device, luks) {
            new_crypt.push_str(line);
            continue;
        }
        if name.is_some()
            || !c[0]
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
            || c.get(2).is_some_and(|s| !matches!(*s, "-" | "none"))
        {
            return Err(
                "Review the custom unlock configuration before decrypting this partition.".into(),
            );
        }
        name = Some(c[0]);
    }
    let Some(name) = name else { return Ok(None) };
    if new_crypt.lines().any(|l| fields(l).first() == Some(&name)) {
        return Err("Ambiguous unlock configuration.".into());
    }
    let mapper = format!("/dev/mapper/{name}");
    let dependency = format!("x-systemd.requires={mapper}");
    let parent = format!("x-parent={luks}");
    let source = format!("UUID={id}");
    let mut new = String::new();
    for line in old.split_inclusive('\n') {
        let c = fields(line);
        if c.first() == Some(&mapper.as_str()) || c.first() == Some(&source.as_str()) {
            if c.len() < 4
                || !c[1].starts_with('/')
                || matches!(
                    c[1],
                    "/" | "/usr" | "/var" | "/etc" | "/boot" | "/boot/efi" | "/efi"
                )
            {
                return Err("This system mount needs manual boot configuration.".into());
            }
            let opts = c[3]
                .split(',')
                .filter(|o| *o != dependency && *o != parent)
                .collect::<Vec<_>>()
                .join(",");
            new.push_str(&mount_line(
                line,
                &c,
                id,
                if opts.is_empty() { "defaults" } else { &opts },
            ));
        } else {
            new.push_str(line);
        }
    }
    Ok(Some(Config {
        first: "fstab",
        old,
        new,
        old_crypt,
        new_crypt,
    }))
}

impl Config {
    pub(super) fn apply_decryption(&self) -> Result<()> {
        self.write(Path::new("/etc"), true)?;
        checked("systemctl", &["daemon-reload"])?;
        Ok(())
    }
}

#[test]
fn decryption_preserves_unrelated_mounts() {
    let old = "# keep\n/dev/mapper/luks-abc /mnt/photos auto nofail 0 0\nUUID=z /mnt/test ext4 noauto 0 0\n";
    let tab = "luks-abc UUID=abc none luks,tpm2-device=auto\nother UUID=def none luks\n";
    let c = remove_mapping(old.into(), tab.into(), "/dev/example", "abc", "123")
        .unwrap()
        .unwrap();
    assert_eq!(c.new_crypt, "other UUID=def none luks\n");
    assert_eq!(c.new, old.replace("/dev/mapper/luks-abc", "UUID=123"));
    assert!(remove_mapping(old.into(), tab.repeat(2), "/dev/example", "abc", "123").is_err());
    assert!(
        remove_mapping(
            old.replace("/mnt/photos", "/"),
            tab.into(),
            "/dev/example",
            "abc",
            "123"
        )
        .is_err()
    );
}

// Replace just the source and options columns. Preserve tabs, comments and
// identical words in the directory or other columns.
fn mount_line(line: &str, fields: &[&str], id: &str, options: &str) -> String {
    let mut next = line.to_owned();
    for (col, replacement) in [
        (fields[3], options),
        (fields[0], format!("UUID={id}").as_str()),
    ] {
        let start = col.as_ptr() as usize - line.as_ptr() as usize;
        next.replace_range(start..start + col.len(), replacement);
    }
    next
}

fn data_config(
    fstab: &str,
    old_crypt: String,
    device: &str,
    fs_id: &str,
    id: &str,
    tpm: bool,
    expected: bool,
) -> Result<Option<Config>> {
    let name = format!("luks-{id}");
    let mut updated = String::new();
    let mut found = false;
    let mut lazy = false;
    let mut optional = false;
    for line in fstab.split_inclusive('\n') {
        let cols = fields(line);
        if cols.is_empty() || !source_matches(cols[0], device, fs_id) {
            updated.push_str(line);
            continue;
        }
        if found
            || cols.len() < 4
            || !cols[1].starts_with('/')
            || matches!(
                cols[1],
                "/" | "/boot" | "/boot/efi" | "/efi" | "/usr" | "/var" | "/etc"
            )
        {
            return Err("This startup mount needs manual configuration.".into());
        }
        found = true;
        let opts: Vec<_> = cols[3].split(',').collect();
        lazy = opts.contains(&"noauto") || opts.contains(&"x-systemd.automount");
        optional = opts.contains(&"nofail");
        // Keep the inner filesystem UUID stable. The mapper dependency
        // pulls in lazy unlocks and x-parent identifies the locked child.
        let opts = format!(
            "{},x-systemd.requires=/dev/mapper/{name},x-parent={id}",
            cols[3]
        );
        updated.push_str(&mount_line(line, &cols, fs_id, &opts));
    }
    if expected && !found {
        return Err("Cannot identify the startup mount for this partition.".into());
    }
    if !found && !tpm {
        return Ok(None);
    }
    let mut options = "luks".to_string();
    if lazy {
        options.push_str(",noauto")
    }
    if optional || !found {
        options.push_str(",nofail")
    }
    if tpm {
        options.push_str(",tpm2-device=auto")
    }
    let separator = if old_crypt.is_empty() || old_crypt.ends_with('\n') {
        ""
    } else {
        "\n"
    };
    let new_crypt = format!("{old_crypt}{separator}{name} UUID={id} none {options}\n");
    Ok(Some(Config {
        first: "fstab",
        old: fstab.into(),
        new: updated,
        old_crypt,
        new_crypt,
    }))
}

// Mirrors fluffinstall's sd-encrypt hook ordering. The config used for
// the initial rebuild is generated separately from trusted, fixed strings.
fn hooks(config: &str) -> Result<String> {
    let mut out = String::new();
    let mut found = false;
    for line in config.split_inclusive('\n') {
        if !line.trim_start().starts_with("HOOKS=") {
            out.push_str(line);
            continue;
        }
        if found {
            return Err("Multiple HOOKS assignments.".into());
        }
        let list = line
            .split_once('(')
            .and_then(|(_, s)| s.split_once(')'))
            .ok_or("Unsupported mkinitcpio hooks.")?;
        let mut items: Vec<_> = list
            .0
            .split_whitespace()
            .filter(|h| *h != "sd-encrypt")
            .collect();
        let index = items
            .iter()
            .position(|h| *h == "filesystems")
            .ok_or("Missing filesystems hook.")?;
        if !["systemd", "keyboard", "block"]
            .iter()
            .all(|h| items[..index].contains(h))
        {
            return Err("A systemd-based Fluff Linux boot image is required.".into());
        }
        items.insert(index, "sd-encrypt");
        out.push_str(&format!(
            "HOOKS=({}){}\n",
            items.join(" "),
            list.1.trim_end()
        ));
        found = true;
    }
    if !found {
        return Err("Missing mkinitcpio hooks.".into());
    }
    Ok(out)
}

pub(super) struct Plan {
    config: Option<Config>,
    esp: Option<String>,
    entry: String,
    boot_id: String,
    pub(super) manual: bool,
}

fn ensure_dir(dir: &Path) -> Result<()> {
    if !fs::symlink_metadata(dir)?.is_dir() {
        return Err("Unexpected system directory layout.".into());
    }
    Ok(())
}
fn system_esp(d: &Device, table: &str) -> Result<(String, String)> {
    let mut root = false;
    let mut boot = None;
    for line in table.lines() {
        let cols = fields(line);
        if cols.len() < 4 {
            continue;
        }
        match cols[1] {
            "/" if cols[0] == format!("UUID={}", d.id) && cols[2] == d.kind && !root => root = true,
            "/boot" if cols[2] == "vfat" && boot.is_none() => boot = cols[0].strip_prefix("UUID="),
            "/" | "/boot" | "/usr" | "/etc" | "/boot/efi" | "/efi" => {
                return Err("Unsupported system mount layout.".into());
            }
            _ => (),
        }
    }
    let id = boot
        .filter(|s| s.len() == 9 && s.bytes().all(|b| b == b'-' || b.is_ascii_hexdigit()))
        .ok_or("A separate FAT EFI partition mounted at /boot is required.")?;
    if !root || !d.sys.join("partition").exists() {
        return Err("Cannot verify this installation's root partition.".into());
    }
    let esp = fs::canonicalize(format!("/dev/disk/by-uuid/{id}"))?;
    let sys = fs::canonicalize(
        Path::new("/sys/class/block").join(esp.file_name().ok_or("Missing EFI partition.")?),
    )?;
    if sys.parent() != Some(d.parent()) || !sys.join("partition").exists() {
        return Err("The EFI partition must be on the selected drive.".into());
    }
    Ok((esp.to_str().ok_or("Invalid EFI path.")?.into(), id.into()))
}
impl Plan {
    pub(super) fn is_system(&self) -> bool {
        self.esp.is_some()
    }
    pub(super) fn inspect(
        d: &Device,
        dir: &str,
        id: &str,
        tpm: bool,
        expected: bool,
        work: &str,
    ) -> Result<Self> {
        if d.portable() {
            d.check_data_partition(dir)?;
            return Self::data(d, id, tpm, expected);
        }
        with_mount(d.path, d.kind, dir, true, || {
            let root = Path::new(dir);
            let etc = root.join("etc");
            let looks_system = [
                "etc/fstab",
                "etc/os-release",
                "usr/lib/os-release",
                "usr/bin/init",
                "sbin/init",
                "boot/grub",
            ]
            .iter()
            .any(|p| fs::symlink_metadata(root.join(p)).is_ok());
            if !looks_system || expected {
                return Self::data(d, id, tpm, expected);
            }

            {
                // Recognition is optional. A nonstandard installation is
                // encrypted as data without writing to its boot partition.
                if let Ok(plan) = Self::installation(d, id, tpm, root, &etc)
                    && plan.stage_image(d, dir, work).is_ok()
                {
                    return Ok(plan);
                }
                Ok(Self {
                    config: None,
                    esp: None,
                    entry: String::new(),
                    boot_id: String::new(),
                    manual: true,
                })
            }
        })
    }
    fn data(d: &Device, id: &str, tpm: bool, expected: bool) -> Result<Self> {
        let host = Path::new("/etc");
        let config = data_config(
            &regular(&host.join("fstab"))?,
            crypttab(host)?,
            d.path,
            d.id,
            id,
            tpm,
            expected,
        )?;
        Ok(Self {
            config,
            esp: None,
            entry: String::new(),
            boot_id: String::new(),
            manual: false,
        })
    }
    fn installation(d: &Device, id: &str, tpm: bool, root: &Path, etc: &Path) -> Result<Self> {
        for path in ["etc", "usr", "usr/lib", "usr/lib/modules"] {
            ensure_dir(&root.join(path))?
        }
        if !regular(&root.join("usr/lib/os-release"))?
            .lines()
            .any(|l| l == "ID=flufflinux")
            || etc.join("crypttab.initramfs").try_exists()?
        {
            return Err("Only a standalone Fluff Linux installation with a separate EFI partition is supported.".into());
        }
        let (esp, boot_id) = system_esp(d, &regular(&etc.join("fstab"))?)?;
        let old = regular(&etc.join("mkinitcpio.conf"))?;
        let new = hooks(&old)?;
        let old_crypt = crypttab(etc)?;
        if old_crypt.lines().any(|l| !fields(l).is_empty()) {
            return Err(
                "This system already has an encryption configuration. Review it manually.".into(),
            );
        }
        let token = if tpm { ",tpm2-device=auto" } else { "" };
        let entry = format!("luks-{id} UUID={id} none luks,x-initrd.attach{token}\n");
        let new_crypt = format!("{old_crypt}\n{entry}");
        let config = Some(Config {
            first: "mkinitcpio.conf",
            old,
            new,
            old_crypt,
            new_crypt,
        });
        Ok(Self {
            config,
            esp: Some(esp),
            entry,
            boot_id,
            manual: false,
        })
    }
    fn stage_image(&self, d: &Device, dir: &str, work: &str) -> Result<()> {
        self.esp_mount(work, true, |esp| {
            let grub = regular(&Path::new(esp).join("grub/grub.cfg"))?;
            let root = format!("root=UUID={}", d.id);
            if !grub.lines().any(|l| {
                let cols = fields(l);
                cols.starts_with(&["linux", "/vmlinuz-linux"]) && cols.contains(&root.as_str())
            }) || !grub
                .lines()
                .any(|l| fields(l).last() == Some(&"/initramfs-linux.img"))
                || grub.contains("rd.luks.")
                || grub.contains("cryptdevice=")
            {
                return Err("This is not the standard Fluff Linux GRUB boot layout.".into());
            }
            let init = Path::new(esp).join("initramfs-linux.img");
            let backup = init.with_extension("img.before-drives");
            if !init.is_file() || backup.try_exists()? {
                return Err(
                    "Check the existing boot image and its backup before continuing.".into(),
                );
            }
            build_image(dir, esp, work, &self.entry)
        })
    }
    fn esp_mount<T>(&self, work: &str, ro: bool, f: impl FnOnce(&str) -> Result<T>) -> Result<T> {
        let dev = self.esp.as_deref().ok_or("Missing boot partition.")?;
        if probe(dev, "TYPE")? != "vfat" || probe(dev, "UUID")? != self.boot_id {
            return Err("The boot device changed.".into());
        }
        OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_EXCL)
            .open(dev)
            .map_err(|_| "Unmount the EFI partition before encrypting the installation.")?;
        let path = format!("{work}/esp");
        if !Path::new(&path).exists() {
            fs::create_dir(&path)?
        }
        with_mount(dev, "vfat", &path, ro, || f(&path))
    }
    pub(super) fn prepare(&self, d: &Device, dir: &str, work: &str) -> Result<()> {
        let Some(cfg) = &self.config else {
            return Ok(());
        };
        if !self.is_system() {
            return cfg.write(Path::new("/etc"), true);
        }
        with_mount(d.path, d.kind, dir, false, || {
            self.esp_mount(work, false, |esp| {
                let init = Path::new(esp).join("initramfs-linux.img");
                let backup = init.with_extension("img.before-drives");
                if !init.is_file() || backup.try_exists()? {
                    return Err("The boot image changed.".into());
                }
                let image = fs::read(format!("{work}/image"))?;
                fs::copy(&init, &backup)?;
                File::open(&backup)?.sync_all()?;
                let etc = Path::new(dir).join("etc");
                if let Err(e) = cfg.write(&etc, true) {
                    let _ = fs::remove_file(backup);
                    return Err(e);
                }
                if let Err(e) = replace(&init, &image, 0o600) {
                    cfg.write(&etc, false)?;
                    fs::rename(backup, init)?;
                    return Err(e);
                }
                Ok(())
            })
        })
    }
    pub(super) fn rollback(&self, d: &Device, dir: &str, work: &str) -> Result<()> {
        let Some(cfg) = &self.config else {
            return Ok(());
        };
        if !self.is_system() {
            return cfg.write(Path::new("/etc"), false);
        }
        with_mount(d.path, d.kind, dir, false, || {
            self.esp_mount(work, false, |esp| {
                let init = Path::new(esp).join("initramfs-linux.img");
                fs::rename(init.with_extension("img.before-drives"), init)?;
                cfg.write(&Path::new(dir).join("etc"), false)
            })
        })
    }
}
fn build_image(dir: &str, esp: &str, work: &str, entry: &str) -> Result<()> {
    let conf = format!("{work}/mkinitcpio.conf");
    let image = format!("{work}/image");
    let crypt = format!("{work}/crypttab");
    // Avoid executing the target's shell hooks or embedding unrelated host secrets.
    if Path::new("/etc/crypttab.initramfs").exists()
        || crypttab(Path::new("/etc"))?.lines().any(|l| {
            fields(l)
                .get(3)
                .is_some_and(|o| o.contains("x-initrd.attach"))
        })
    {
        return Err("Custom boot settings prevent automatic setup. Use a recovery environment or a Fluff Linux Live session without a custom boot crypttab.".into());
    }
    fs::write(&crypt, entry)?;
    fs::write(
        &conf,
        "HOOKS=(base systemd autodetect modconf keyboard sd-vconsole block sd-encrypt filesystems fsck)\n",
    )?;
    checked("mkinitcpio",&["--nopost","-r",dir,"-c",&conf,"-k",&format!("{esp}/vmlinuz-linux"),"-I",&format!("{crypt}:/etc/crypttab:600"),"-g",&image])
        .map_err(|_|"Could not build the encrypted boot image. Check the installed kernel modules and the tools in your recovery environment or Fluff Linux Live session.")?;
    let listing = checked("lsinitcpio", &["-l", &image])?;
    if ![
        "etc/crypttab",
        "usr/lib/systemd/systemd-cryptsetup",
        "usr/lib/systemd/system-generators/systemd-cryptsetup-generator",
    ]
    .iter()
    .all(|item| listing.lines().any(|l| l.trim_start_matches('/') == *item))
    {
        return Err("Could not verify the encrypted boot image.".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserve_automount_options_and_unrelated_entries() {
        let entry = "UUID=data /mnt/Projects ext4 nodev,x-systemd.automount,nofail 0 2 # local\n";
        let old = format!("# drives\nUUID=root / btrfs defaults 0 0\n{entry}");
        let cfg = data_config(
            &old,
            "# keys\n".into(),
            "/dev/sdb1",
            "data",
            "new",
            true,
            true,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            cfg.new,
            old.replace(
                "nofail 0",
                "nofail,x-systemd.requires=/dev/mapper/luks-new,x-parent=new 0"
            )
        );
        let restored = remove_mapping(
            cfg.new.clone(),
            cfg.new_crypt.clone(),
            "/dev/sdb1",
            "new",
            "data",
        )
        .unwrap()
        .unwrap();
        assert_eq!(restored.new, old);
        assert_eq!(restored.new_crypt, "# keys\n");
        assert!(
            cfg.new_crypt
                .ends_with("luks-new UUID=new none luks,noauto,nofail,tpm2-device=auto\n")
        );
        let cfg = data_config(
            "/dev/disk/by-uuid/data /mnt/data auto defaults 0 0",
            "".into(),
            "/dev/sdb1",
            "data",
            "new",
            false,
            true,
        )
        .unwrap()
        .unwrap();
        assert!(cfg.new_crypt.ends_with("luks-new UUID=new none luks\n"));
        assert!(cfg.new.starts_with("UUID=data /mnt/data "));
        assert!(
            data_config("", "".into(), "/dev/sdb1", "data", "new", false, false)
                .unwrap()
                .is_none()
        );
    }
    #[test]
    fn reject_ambiguous_or_changed_mount_settings() {
        for text in [
            "",
            "UUID=data / btrfs defaults 0 0",
            "UUID=data /boot ext4 defaults 0 2",
            "UUID=data /one auto defaults 0 0\nUUID=data /two auto defaults 0 0",
        ] {
            assert!(data_config(text, "".into(), "/dev/sdb1", "data", "new", false, true).is_err());
        }
    }
    #[test]
    fn boot_unlock_before_filesystems() {
        let initial = "HOOKS=(base systemd keyboard block filesystems fsck)\n";
        let updated = hooks(initial).unwrap();
        assert_eq!(
            updated,
            initial.replace("block filesystems", "block sd-encrypt filesystems")
        );
        assert_eq!(hooks(&updated).unwrap(), updated);
        assert!(hooks("HOOKS=(base udev block filesystems)").is_err());
    }
}
