//! Release the selected drive or partition and its dependent volumes before a
//! UDisks operation. Eject and image detach retry busy unmounts once.
use super::*;
use std::{cmp::Reverse, collections::HashSet, thread, time::Duration};

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Mode {
    Eject,
    Graceful,
    ForceUnmount,
}

#[derive(Debug, PartialEq)]
struct Step<'a> {
    id: &'a str,
    dev: &'a str,
    layout: &'a str,
    interface: &'static str,
    method: &'static str,
    mounts: &'a Json,
}

fn plan<'a>(drives: &'a [Json], disk: &'a Json) -> Result<Vec<Step<'a>>> {
    let mut pending = vec![disk];
    let mut seen = HashSet::new();
    let mut steps = Vec::new();
    let mut locks = Vec::new();
    while let Some(d) = pending.pop() {
        if !seen.insert(s(d, "id")) || b(d, "system") {
            return Err("Cannot release a partition in use by the system.".into());
        }
        // A filesystem directly on the device is also listed as its sole volume.
        let partitions = d["volumes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|v| !b(v, "free") && v["id"] != d["id"]);
        for v in std::iter::once(d).chain(partitions) {
            let id = s(v, "id");
            let dev = s(v, "dev");
            let step = |interface, method| Step {
                id,
                dev,
                layout: s(d, "layoutToken"),
                interface,
                method,
                mounts: &v["mounts"],
            };
            if b(v, "system") || (b(v, "held") && !b(v, "unlocked")) {
                return Err(format!("{dev} is in use by the system.").into());
            }
            if b(v, "unlocked") {
                let mut children = drives.iter().filter(|child| s(child, "backing") == id);
                let child = children.next().ok_or(StaleTarget)?;
                if children.next().is_some()
                    || (v["cleartextId"].is_string() && child["id"] != v["cleartextId"])
                {
                    return Err(StaleTarget.into());
                }
                pending.push(child);
                locks.push(step("Encrypted", "Lock"));
            }
            if b(v, "active") {
                steps.push(step("Swapspace", "Stop"));
            }
            if !s(v, "mount").is_empty() {
                steps.push(step("Filesystem", "Unmount"));
            }
        }
    }
    // Child mounts must go before their parents. Close inner mappings first.
    steps.sort_by_key(|step| {
        Reverse(
            step.mounts
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Json::as_str)
                .map(|m| m.matches('/').count())
                .max()
                .unwrap_or(0),
        )
    });
    steps.extend(locks.into_iter().rev());
    Ok(steps)
}

fn options(mode: Mode, step: &Step) -> Options<'static> {
    let mut opts = Options::new();
    if mode == Mode::ForceUnmount && step.method == "Unmount" {
        opts.insert("force", true.into());
    }
    opts
}

fn run_step(c: &Connection, step: &Step, mode: Mode) -> zbus::Result<()> {
    let mut opts = options(mode, step);
    opts.extend(session::options());
    session::invoke(c, step.id, || {
        c.call_method(
            Some(SERVICE),
            step.id,
            Some(format!("{SERVICE}.{}", step.interface).as_str()),
            step.method,
            &opts,
        )
    })
    .map(|_| ())
}

fn busy(error: &zbus::Error) -> bool {
    matches!(error, zbus::Error::MethodError(name, _, _) if name.as_str() == "org.freedesktop.UDisks2.Error.DeviceBusy")
}

pub(super) fn refresh<'a>(current: &'a [Json], disk: &Json, selected: &Json) -> Result<&'a Json> {
    let latest = current
        .iter()
        .find(|d| d["id"] == disk["id"] && d["layoutToken"] == disk["layoutToken"])
        .ok_or(StaleTarget)?;
    if selected["id"] == disk["id"] {
        return Ok(latest);
    }
    latest["volumes"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|v| v["id"] == selected["id"] && v["key"] == selected["key"])
        .ok_or_else(|| StaleTarget.into())
}

pub(super) fn prepare(
    c: &Connection,
    drives: &[Json],
    disk: &Json,
    selected: &Json,
    mode: Mode,
) -> Result<()> {
    // A filesystem directly on a disk also has a volume row. Use the
    // disk's layout token here just as refresh() does after each step.
    let selected = if selected["id"] == disk["id"] {
        disk
    } else {
        selected
    };
    let steps = plan(drives, selected)?;
    if steps.is_empty() && b(selected, "busy") {
        return Err("Cannot release a partition that is still in use.".into());
    }
    for (index, step) in steps.iter().enumerate() {
        let mut result = run_step(c, step, mode);
        if mode == Mode::Eject && step.method == "Unmount" && result.as_ref().is_err_and(busy) {
            // Recheck the device, mappings and exact mount points before escalating.
            let current = scan(&objects(c)?);
            let latest = refresh(&current, disk, selected)?;
            if plan(&current, latest)? != steps[index..] {
                return Err(StaleTarget.into());
            }
            result = run_step(c, step, Mode::ForceUnmount);
        }
        if let Err(error) = result {
            if busy(&error) {
                return Err(format!(
                    "{} is still in use. Close any open files and try again.",
                    step.dev
                )
                .into());
            }
            return Err(error.into());
        }
        // A successful call can precede its property change on the bus.
        // Never act on newly mounted volumes or a replacement device.
        for retry in 0..=20 {
            let current = scan(&objects(c)?);
            let latest = refresh(&current, disk, selected)?;
            let remaining = plan(&current, latest)?;
            if remaining == steps[index + 1..] && (!remaining.is_empty() || !b(latest, "busy")) {
                break;
            }
            if remaining != steps[index..] || retry == 20 {
                return Err(format!(
                    "Could not release {} because the partition layout changed or a partition is still in use.",
                    s(selected, "dev")
                )
                .into());
            }
            thread::sleep(Duration::from_millis(50));
        }
    }
    Ok(())
}

// Called only after prepare() releases the selected drive. A successful eject
// can remove the block device, change its disk sequence, or empty its layout.
pub(super) fn eject(
    disk: &Json,
    rescan: impl FnOnce() -> Result<Vec<Json>>,
    mut call: impl FnMut(&str) -> Result<()>,
) -> Result<Json> {
    let done = json!({"ok":true});
    if !b(disk, "eject") {
        // Some external disks only support safe power-off.
        call("PowerOff")?;
        return Ok(done);
    }
    call("Eject")?;
    if b(disk, "optical") {
        return Ok(optical::completed(disk, true));
    }
    if !b(disk, "power") {
        return Ok(done);
    }

    // Verify the physical drive rather than the pre-eject partition token.
    // Never disconnect a new device or newly inserted media at the same path.
    let current = rescan()
        .map_err(|e| format!("Ejected the drive, but could not verify it for power-off. {e}"))?;
    let Some(same) = current.iter().find(|d| {
        d["id"] == disk["id"]
            && d["drive"] == disk["drive"]
            && d["serial"] == disk["serial"]
            && n(disk, "detected") != 0
            && d["detected"] == disk["detected"]
            && (n(d, "mediaDetected") == 0 || d["mediaDetected"] == disk["mediaDetected"])
    }) else {
        return Ok(done);
    };
    if !b(same, "power") {
        return Ok(done);
    }
    if b(same, "system") || b(same, "busy") {
        return Err(
            "The media was ejected, but the drive is in use and could not be powered off.".into(),
        );
    }
    if let Err(error) = call("PowerOff") {
        if matches!(error.downcast_ref::<zbus::Error>(), Some(zbus::Error::MethodError(name, _, _))
            if matches!(name.as_str(), "org.freedesktop.UDisks2.Error.NotSupported"
                | "org.freedesktop.DBus.Error.UnknownMethod" | "org.freedesktop.DBus.Error.UnknownObject"))
        {
            return Ok(done);
        }
        return Err(format!(
            "The media was ejected, but the drive could not be powered off. {error}"
        )
        .into());
    }
    Ok(done)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn combined_eject_obeys_capabilities_and_rechecks_the_device() {
        let disk = json!({"id":"usb","drive":"/drive","serial":"ABC","detected":11,
                         "mediaDetected":12,"eject":true,"power":true});
        let run = |original: &Json, after: Vec<Json>, fail: &str| {
            let mut calls = vec![];
            let result = eject(
                original,
                || Ok(after),
                |method| {
                    calls.push(method.to_owned());
                    if method == fail {
                        return Err("busy".into());
                    }
                    Ok(())
                },
            );
            (calls, result)
        };
        let mut empty = disk.clone();
        empty["mediaDetected"] = json!(0);
        empty["size"] = json!(0);
        let (calls, result) = run(&disk, vec![empty.clone()], "");
        assert_eq!(calls, ["Eject", "PowerOff"]);
        assert!(result.is_ok());
        assert_eq!(run(&disk, vec![], "").0, ["Eject"]);
        for change in [
            json!({"detected":13}),
            json!({"serial":"XYZ"}),
            json!({"mediaDetected":14}),
            json!({"power":false}),
            json!({"system":true}),
            json!({"busy":true}),
        ] {
            let mut changed = empty.clone();
            changed
                .as_object_mut()
                .unwrap()
                .extend(change.as_object().unwrap().clone());
            assert_eq!(run(&disk, vec![changed], "").0, ["Eject"]);
        }
        let (calls, result) = run(&disk, vec![empty.clone()], "Eject");
        assert!(result.is_err());
        assert_eq!(calls, ["Eject"]);
        assert!(
            run(&disk, vec![empty], "PowerOff")
                .1
                .unwrap_err()
                .to_string()
                .contains("was ejected")
        );
        let mut single = disk.clone();
        single["eject"] = json!(false);
        assert_eq!(run(&single, vec![], "").0, ["PowerOff"]);
        single = disk.clone();
        single["power"] = json!(false);
        assert_eq!(run(&single, vec![disk.clone()], "").0, ["Eject"]);
        single["optical"] = json!(true);
        let (calls, result) = run(&single, vec![], "");
        assert_eq!(calls, ["Eject"]);
        assert!(b(&result.unwrap(), "trayOpened"));
    }

    #[test]
    fn mounted_media_can_eject_but_system_and_stale_targets_cannot() {
        let mut drives = [
            json!({"id":"usb","drive":"/drive","token":"now","busy":true,
            "eject":true,"mount":"/media/usb","volumes":[{"id":"usb","mount":"/media/usb"}]}),
        ];
        let q = json!({"op":"eject","disk":"usb","whole":true,"token":"now"});
        let (d, _) = target(&drives, &q).unwrap();
        let steps = plan(&drives, d).unwrap();
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].method, "Unmount");
        drives[0]["system"] = json!(true);
        assert!(target(&drives, &q).is_err());
        drives[0]["system"] = json!(false);
        drives[0]["eject"] = json!(false);
        assert!(target(&drives, &q).is_err());
        drives[0]["power"] = json!(true);
        assert!(target(&drives, &q).is_ok());
        drives[0]["token"] = json!("new");
        assert!(target(&drives, &q).unwrap_err().is::<StaleTarget>());
    }

    #[test]
    fn detach_only_releases_the_selected_loop_and_locks_unmounted_children() {
        let mut drives = [
            json!({"id":"loop","token":"now","file":"/vault.img","busy":true,"volumes":[
                {"id":"p1","unlocked":true,"held":true,"cleartextId":"clear"}]}),
            json!({"id":"clear","backing":"p1","mount":""}),
            json!({"id":"other","mount":"/mnt/data"}),
        ];
        let q = json!({"op":"detach","disk":"loop","whole":true,"token":"now"});
        let (d, _) = target(&drives, &q).unwrap();
        let steps = plan(&drives, d).unwrap();
        assert_eq!(steps.len(), 1);
        assert_eq!((steps[0].id, steps[0].method), ("p1", "Lock"));
        drives[1]["system"] = json!(true);
        assert!(plan(&drives, &drives[0]).is_err());
        drives[0]["system"] = json!(true);
        assert!(target(&drives, &q).is_err());
        drives[0]["system"] = json!(false);
        drives[0]["file"] = json!("");
        assert!(target(&drives, &q).is_err());
    }

    #[test]
    fn forced_unmount_releases_only_its_target_and_rejects_replacement_media() {
        let d = json!({"id":"usb","layoutToken":"same","volumes":[
            {"key":"a","id":"a","mount":"/run/media/a","busy":true},
            {"key":"b","id":"b","mount":"/run/media/b","busy":true}
        ]});
        let selected = &d["volumes"][0];
        let steps = plan(std::slice::from_ref(&d), selected).unwrap();
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].id, "a");
        assert!(options(Mode::ForceUnmount, &steps[0]).contains_key("force"));
        assert!(options(Mode::Eject, &steps[0]).is_empty());
        let mut after = [d.clone()];
        after[0]["volumes"][0]["busy"] = json!(false);
        after[0]["volumes"][0]["mount"] = json!("");
        let fresh = refresh(&after, &d, selected).unwrap();
        assert!(plan(&after, fresh).unwrap().is_empty());
        after[0]["layoutToken"] = json!("new");
        assert!(refresh(&after, &d, selected).is_err());
    }

    #[test]
    fn release_selected_children_before_parents() {
        let mut drives = [
            json!({"id":"usb","volumes":[
                {"id":"p1","mount":"/media/usb","mounts":["/media/usb"]},
                {"id":"p2","active":true,"swap":true},
                {"id":"p3","held":true,"unlocked":true},
                {"id":"p4","mount":""}]}),
            json!({"id":"clear","backing":"p3","mount":"/media/usb/data","mounts":["/media/usb/data"]}),
            json!({"id":"other","mount":"/","system":true}),
        ];
        let steps = plan(&drives, &drives[0]).unwrap();
        assert!(options(Mode::ForceUnmount, &steps[2]).is_empty());
        assert!(options(Mode::ForceUnmount, &steps[3]).is_empty());
        assert_eq!(
            steps.iter().map(|s| (s.id, s.method)).collect::<Vec<_>>(),
            [
                ("clear", "Unmount"),
                ("p1", "Unmount"),
                ("p2", "Stop"),
                ("p3", "Lock")
            ]
        );
        drives[1]["system"] = json!(true);
        assert!(plan(&drives, &drives[0]).is_err());
        drives[1]["system"] = json!(false);
        drives[1]["held"] = json!(true);
        assert!(plan(&drives, &drives[0]).is_err());
        assert!(plan(&drives[..1], &drives[0]).is_err());
    }
}
