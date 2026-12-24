//! Release the selected drive or partition and its dependent volumes before a
//! UDisks operation. Only confirmed formatting and deletion may force an unmount.
use super::*;
use std::{cmp::Reverse, collections::HashSet, thread, time::Duration};

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Mode {
    Eject,
    Lock,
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

fn options(mode: Mode, step: &Step) -> Options<'static> {
    let mut opts = Options::new();
    if mode == Mode::ForceUnmount && step.method == "Unmount" {
        opts.insert("force", true.into());
    }
    opts
}

fn run_step(c: &Connection, step: &Step, mode: Mode) -> Result<()> {
    match c.call_method(
        Some(SERVICE),
        step.id,
        Some(format!("{SERVICE}.{}", step.interface).as_str()),
        step.method,
        &options(mode, step),
    ) {
        Ok(_) => Ok(()),
        Err(zbus::Error::MethodError(name, _, _)) if name.ends_with(".DeviceBusy") => Err(format!(
            "{} is still in use. Close any open files and try again.",
            step.dev
        )
        .into()),
        Err(e) => Err(e.into()),
    }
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
        run_step(c, step, mode)?;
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
