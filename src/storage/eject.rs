//! Release only the volumes belonging to the selected media, without forcing
//! unmounts. UDisks still owns authorization and the final drive operation.
use super::*;
use std::{cmp::Reverse, collections::HashSet, thread, time::Duration};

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
            return Err("Cannot eject a drive in use by the system.".into());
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
                return Err(format!("Cannot eject while {dev} is in use by the system.").into());
            }
            if b(v, "unlocked") {
                let mut children = drives.iter().filter(|child| s(child, "backing") == id);
                let child = children.next().ok_or(StaleTarget)?;
                if children.next().is_some() {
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

fn release(c: &Connection, step: &Step) -> Result<()> {
    match c.call_method(
        Some(SERVICE),
        step.id,
        Some(format!("{SERVICE}.{}", step.interface).as_str()),
        step.method,
        &Options::new(),
    ) {
        Ok(_) => Ok(()),
        Err(zbus::Error::MethodError(name, _, _)) if name.ends_with(".DeviceBusy") => Err(format!(
            "{} is still in use. Close any open files and try ejecting again.",
            step.dev
        )
        .into()),
        Err(e) => Err(e.into()),
    }
}

pub(super) fn prepare(c: &Connection, drives: &[Json], disk: &Json) -> Result<()> {
    let steps = plan(drives, disk)?;
    for (index, step) in steps.iter().enumerate() {
        release(c, step)?;
        // A successful call can precede its property change on the bus.
        // Never act on newly mounted volumes or a replacement device.
        for retry in 0..=20 {
            let current = scan(&objects(c)?);
            let latest = current
                .iter()
                .find(|d| d["id"] == disk["id"] && d["layoutToken"] == disk["layoutToken"])
                .ok_or(StaleTarget)?;
            let remaining = plan(&current, latest)?;
            if remaining == steps[index + 1..] && (!remaining.is_empty() || !b(latest, "busy")) {
                break;
            }
            if remaining != steps[index..] || retry == 20 {
                return Err(format!(
                    "Could not eject {} because its volumes changed or are still in use.",
                    s(disk, "dev")
                )
                .into());
            }
            thread::sleep(Duration::from_millis(50));
        }
    }
    if steps.is_empty() && b(disk, "busy") {
        return Err("Cannot eject while the drive is in use.".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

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
        drives[0]["token"] = json!("new");
        assert!(target(&drives, &q).unwrap_err().is::<StaleTarget>());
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
