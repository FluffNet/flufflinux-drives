use super::*;
use std::{collections::HashSet, io, os::fd::AsRawFd};

// Linux UAPI, <linux/cdrom.h>. Both requests take scalar arguments.
const CDROM_DRIVE_STATUS: libc::c_ulong = 0x5326;
const CDROMCLOSETRAY: libc::c_ulong = 0x5319;
const CDSL_CURRENT: libc::c_int = libc::c_int::MAX;
const CDS_NO_DISC: libc::c_int = 1;
const CDS_TRAY_OPEN: libc::c_int = 2;

pub(super) fn empty_tray(disk: &Json) -> bool {
    b(disk, "optical")
        && b(disk, "eject")
        && !b(disk, "mediaAvailable")
        && !b(disk, "busy")
        && n(disk, "size") == 0
        && s(disk, "drive").len() > 1
        && s(disk, "dev")
            .strip_prefix("/dev/sr")
            .is_some_and(|index| !index.is_empty() && index.bytes().all(|c| c.is_ascii_digit()))
}

fn open(disk: &Json) -> io::Result<File> {
    // Avoid loading the tray or waiting for a disc on open.
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(s(disk, "dev"))
}

fn position(disk: &Json) -> Option<bool> {
    // A background refresh must never request authorization.
    let file = open(disk).ok()?;
    // SAFETY: the descriptor stays open and CDSL_CURRENT is an integer slot.
    match unsafe { libc::ioctl(file.as_raw_fd(), CDROM_DRIVE_STATUS, CDSL_CURRENT) } {
        CDS_TRAY_OPEN => Some(true),
        CDS_NO_DISC => Some(false),
        _ => None,
    }
}

pub(super) fn close(c: &Connection, disk: &Json) -> Result<()> {
    let file = match open(disk) {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
            // Remote sessions may lack the local seat's optical device ACL.
            // Ask UDisks only in response to an explicit Close Tray action.
            let mut opts = session::options();
            opts.insert("flags", libc::O_NONBLOCK.into());
            let fd: OwnedFd = session::invoke(c, s(disk, "id"), || {
                c.call_method(
                    Some(SERVICE),
                    s(disk, "id"),
                    Some("org.freedesktop.UDisks2.Block"),
                    "OpenDevice",
                    &("r", &opts),
                )
            })?
            .body()
            .deserialize()?;
            File::from(std::os::fd::OwnedFd::from(fd))
        }
        Err(e) => return Err(e.into()),
    };
    // SAFETY: CDROMCLOSETRAY has no pointer argument. Never toggle or eject.
    if unsafe { libc::ioctl(file.as_raw_fd(), CDROMCLOSETRAY, 0) } < 0 {
        return Err(format!("Unable to close the tray. {}", io::Error::last_os_error()).into());
    }
    Ok(())
}

pub(super) fn completed(disk: &Json, opened: bool) -> Json {
    json!({"ok":true, "trayDrive":disk["drive"], "trayOpened":opened})
}

// UDisks reports disc presence but not the position of an empty tray.
// Keep successful opens only for the lifetime of that drive in this session.
#[derive(Default)]
pub(crate) struct Trays {
    opened: HashSet<String>,
}

impl Trays {
    pub(crate) fn observe(&mut self, result: &mut Json) {
        if let Some(id) = result["trayDrive"].as_str() {
            if b(result, "trayOpened") {
                self.opened.insert(id.to_owned());
            } else {
                self.opened.remove(id);
            }
        }
        if let Some(drives) = result.get_mut("drives").and_then(Json::as_array_mut) {
            self.refresh(drives, position);
        }
    }

    fn refresh(&mut self, drives: &mut [Json], probe: impl Fn(&Json) -> Option<bool>) {
        self.opened
            .retain(|id| drives.iter().any(|d| s(d, "drive") == id && empty_tray(d)));
        for disk in drives.iter_mut().filter(|d| empty_tray(d)) {
            let id = s(disk, "drive");
            let opened = probe(disk).unwrap_or_else(|| self.opened.contains(id));
            if !opened {
                self.opened.remove(id);
            }
            disk["trayOpen"] = json!(opened);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dvd() -> Json {
        json!({"id":"sr0","dev":"/dev/sr0","drive":"/drive/dvd","token":"empty",
               "size":0,"eject":true,"optical":true,"ro":true})
    }

    #[test]
    fn close_requires_a_current_empty_optical_drive() {
        let request = json!({"op":"closeTray","disk":"sr0","token":"empty","whole":true});
        assert!(target(&[dvd()], &request).is_ok());
        for change in [
            json!({"dev":"/dev/sda"}),
            json!({"optical":false}),
            json!({"eject":false}),
            json!({"size":2048}),
            json!({"mediaAvailable":true}),
            json!({"system":true}),
            json!({"busy":true}),
            json!({"token":"changed"}),
        ] {
            let mut disk = dvd();
            disk.as_object_mut()
                .unwrap()
                .extend(change.as_object().unwrap().clone());
            assert!(target(&[disk], &request).is_err(), "{change}");
        }
    }

    #[test]
    fn session_state_tracks_only_successful_opens_and_defers_to_hardware() {
        let mut trays = Trays::default();
        let mut drives = [dvd(), dvd()];
        drives[1]["drive"] = json!("/drive/other");
        trays.observe(&mut completed(&drives[0], true));
        trays.refresh(&mut drives, |_| None);
        assert!(b(&drives[0], "trayOpen"));
        assert!(!b(&drives[1], "trayOpen"));
        trays.observe(&mut completed(&drives[0], false));
        trays.refresh(&mut drives, |_| None);
        assert!(!b(&drives[0], "trayOpen"));
        trays.refresh(&mut drives, |_| Some(true));
        assert!(b(&drives[0], "trayOpen"));
        trays.observe(&mut completed(&drives[0], true));
        trays.refresh(&mut drives, |_| Some(false));
        trays.refresh(&mut drives, |_| None);
        assert!(!b(&drives[0], "trayOpen"));
    }

    #[test]
    fn insertion_and_disconnect_clear_the_open_hint() {
        let mut trays = Trays::default();
        for snapshot in [
            json!([]),
            json!([{"drive":"/drive/dvd","mediaAvailable":true}]),
        ] {
            trays.observe(&mut completed(&dvd(), true));
            trays.observe(&mut json!({"drives":snapshot}));
            let mut empty = [dvd()];
            trays.refresh(&mut empty, |_| None);
            assert!(!b(&empty[0], "trayOpen"));
        }
    }
}
