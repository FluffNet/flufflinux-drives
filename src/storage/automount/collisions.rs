use super::*;

const OWNER: &str = "X-flufflinux-drives.uuid=";

fn volumes(drives: &[Json]) -> impl Iterator<Item = &Json> + Clone {
    drives
        .iter()
        .flat_map(|d| d["volumes"].as_array().into_iter().flatten())
        .filter(|v| !b(v, "free"))
}

pub(crate) fn uuid_source(drives: &[Json], v: &Json) -> Result<String> {
    let uuid = s(v, "uuid");
    if uuid.is_empty()
        || uuid.contains(char::is_whitespace)
        || uuid.contains(char::is_control)
        || volumes(drives)
            .any(|other| other["id"] != v["id"] && s(other, "uuid").eq_ignore_ascii_case(uuid))
    {
        return Err(
            "These partitions need distinct filesystem UUIDs before Drives can set up auto mount."
                .into(),
        );
    }
    Ok(format!("UUID={uuid}"))
}

fn by_label(source: &str) -> bool {
    source.starts_with("LABEL=") || source.starts_with("/dev/disk/by-label/")
}

// UDisks may report a LABEL entry on every partition with that label. Keep
// the original owner in an ignored mount option for disks connected later.
pub(crate) fn options(opts: &str, source: &str, v: &Json) -> String {
    let mut parts: Vec<_> = opts.split(',').filter(|o| !o.starts_with(OWNER)).collect();
    let uuid = s(v, "uuid");
    let owner;
    if by_label(source)
        && !uuid.is_empty()
        && uuid.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
    {
        owner = format!("{OWNER}{uuid}");
        parts.push(&owner);
    }
    parts.join(",")
}

fn owner<'a>(drives: &'a [Json], v: &'a Json, entry: &Json) -> Result<&'a Json> {
    let label = s(v, "label");
    let marker = s(entry, "options")
        .split(',')
        .find_map(|o| o.strip_prefix(OWNER));
    let candidates = volumes(drives).filter(|p| s(p, "label") == label && b(p, "filesystem"));
    let unique = candidates.clone().count() == 1;
    let dir = s(entry, "dir");
    let mut matching = candidates.filter(|p| match marker {
        Some(uuid) => s(p, "uuid") == uuid,
        None => {
            unique
                || s(p, "mount") == dir
                || p["mounts"]
                    .as_array()
                    .is_some_and(|paths| paths.iter().any(|path| path == dir))
        }
    });
    if let Some(one) = matching.next()
        && matching.next().is_none()
    {
        return Ok(one);
    }
    Err("Drives cannot tell which partition owns this saved mount. Connect the original drive and disconnect the other drives with the same label first.".into())
}

pub(super) fn entries(v: &Json) -> impl Iterator<Item = &Json> {
    let saved = &v["fstab"];
    saved["entries"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_else(|| std::slice::from_ref(saved))
        .iter()
        .filter(|e| e.is_object())
}

// Inventory reads must never edit system configuration. Show a shared
// label-based entry only on the filesystem that actually owns it.
pub(crate) fn resolve_entries(drives: &mut [Json]) {
    let mut changes = HashMap::new();
    for v in volumes(drives).filter(|v| b(v, "filesystem") && !s(v, "label").is_empty()) {
        let mut retained = Vec::new();
        let mut ambiguous = false;
        for entry in entries(v) {
            if by_label(s(entry, "source")) {
                match owner(drives, v, entry) {
                    Ok(other) if other["id"] != v["id"] => continue,
                    Err(_) => ambiguous = true,
                    _ => {}
                }
            }
            retained.push(entry.clone())
        }
        if ambiguous || retained.len() != entries(v).count() {
            changes.insert(
                s(v, "id").to_string(),
                (inventory::mount_config(retained), ambiguous),
            );
        }
    }
    for d in drives {
        for v in d["volumes"].as_array_mut().into_iter().flatten() {
            if let Some((saved, ambiguous)) = changes.remove(s(v, "id")) {
                if b(v, "filesystem") {
                    v["managedMount"] = json!(
                        saved["entries"]
                            .as_array()
                            .map(Vec::as_slice)
                            .unwrap_or_else(|| std::slice::from_ref(&saved))
                            .iter()
                            .any(|e| s(e, "options")
                                .split(',')
                                .any(|o| o == "x-flufflinux-drives"))
                    );
                }
                v["fstab"] = saved;
                if ambiguous {
                    v["ambiguousMount"] = json!(true);
                }
            }
        }
    }
}

pub(crate) fn duplicate(drives: &[Json], v: &Json, label: &str) -> bool {
    !label.trim().is_empty() && conflicting_label(drives, s(v, "id"), &label.trim().to_lowercase())
}

pub(crate) fn source(drives: &[Json], v: &Json, requested: &str) -> Result<String> {
    if !requested.starts_with("/dev/mapper/") && duplicate(drives, v, s(v, "label")) {
        uuid_source(drives, v)
    } else {
        Ok(requested.to_owned())
    }
}

struct Change<'a> {
    volume: &'a Json,
    entry: &'a Json,
    source: String,
}

fn plan<'a>(drives: &'a [Json], target: Option<&Json>, label: &str) -> Result<Vec<Change<'a>>> {
    let mut changes = Vec::new();
    if label.trim().is_empty() || (target.is_some_and(|t| !duplicate(drives, t, label))) {
        return Ok(changes);
    }
    let key = label.trim().to_lowercase();
    for v in volumes(drives).filter(|v| {
        target.is_none_or(|t| v["id"] != t["id"])
            && b(v, "filesystem")
            && s(v, "label").trim().to_lowercase() == key
    }) {
        for entry in entries(v) {
            let source = s(entry, "source");
            let dir = s(entry, "dir");
            if !by_label(source)
                && !(source == s(v, "modelSource")
                    && !source.is_empty()
                    && dir.starts_with("/mnt/"))
            {
                continue;
            }
            if by_label(source) && owner(drives, v, entry)?["id"] != v["id"] {
                continue;
            }
            if b(v, "system")
                || !dir.starts_with("/mnt/")
                || entries(v).filter(|e| s(e, "dir") == dir).count() != 1
            {
                return Err("This label is used by a system or custom mount. Choose a different filesystem label.".into());
            }
            changes.push(Change {
                volume: v,
                entry,
                source: uuid_source(drives, v)?,
            });
        }
    }
    Ok(changes)
}

// Pin the old filesystem while its label still has an unambiguous owner.
// Each update matches the full prior entry. If the next operation fails,
// the already pinned mounts remain valid and retain all their directories.
pub(crate) fn protect(
    c: &Connection,
    data: &ManagedObjects,
    drives: &[Json],
    disk: &Json,
    target: Option<&Json>,
    label: &str,
) -> Result<Option<Vec<Json>>> {
    let changes = plan(drives, target, label)?;
    for change in &changes {
        let id = s(change.volume, "id");
        let old = config(properties(data, id, "Block"))
            .into_iter()
            .find(|(kind, props)| kind == "fstab" && inventory::mount_entry(props) == *change.entry)
            .ok_or(StaleTarget)?;
        let mut fields = old.1.clone();
        put_field(&mut fields, "fsname", &change.source)?;
        put_field(
            &mut fields,
            "opts",
            &options(s(change.entry, "options"), &change.source, change.volume),
        )?;
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "UpdateConfigurationItem",
            &(old, ("fstab", fields), Options::new()),
        )?;
    }
    if changes.is_empty() {
        return Ok(None);
    }
    // Authorization can take time. Recheck the selected device and all
    // original partitions, allowing only the intended source changes.
    for attempt in 0..=20 {
        let fresh = scan(&objects(c)?);
        let current = fresh
            .iter()
            .find(|d| d["id"] == disk["id"])
            .ok_or(StaleTarget)?;
        let mut expected = disk["volumes"].clone();
        let mut ready = true;
        for change in &changes {
            let updated = volumes(&fresh)
                .find(|v| v["id"] == change.volume["id"] && v["uuid"] == change.volume["uuid"])
                .ok_or(StaleTarget)?;
            ready &= entries(updated)
                .any(|e| e["dir"] == change.entry["dir"] && e["source"] == change.source);
            if let Some(v) = expected
                .as_array_mut()
                .and_then(|a| a.iter_mut().find(|v| v["id"] == updated["id"]))
            {
                v["fstab"] = updated["fstab"].clone();
            }
        }
        if ready {
            if expected != current["volumes"]
                || [
                    "sequence",
                    "dev",
                    "serial",
                    "size",
                    "table",
                    "mediaDetected",
                    "file",
                    "ro",
                ]
                .iter()
                .any(|k| disk[k] != current[k])
            {
                return Err(StaleTarget.into());
            }
            return Ok(Some(fresh));
        }
        if attempt < 20 {
            std::thread::sleep(std::time::Duration::from_millis(50))
        }
    }
    Err("Could not verify the updated UUID mount entries. Refresh the drive and try again.".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn part(index: usize) -> Json {
        let uuid = format!("example-{index}");
        let source = "LABEL=Work";
        let saved = json!({"source":source,"dir":format!("/mnt/Work{index}"),"type":"auto","options":format!("rw,noauto,{OWNER}{uuid}")});
        json!({"id":index,"uuid":uuid,"label":"Work","filesystem":true,"fstab":saved,"mounts":[]})
    }

    #[test]
    fn duplicate_groups_keep_owners_and_numbered_paths() {
        for size in [2, 3, 10, 50, 100] {
            let mut parts: Vec<_> = (1..=size).map(part).collect();
            for v in &mut parts {
                v["id"] = v["uuid"].clone();
            }
            let saved = parts.iter().map(|v| v["fstab"].clone()).collect::<Vec<_>>();
            for v in &mut parts {
                v["fstab"] = json!({"multiple":true,"entries":saved});
            }
            parts.reverse();
            let mut drives = vec![json!({"volumes":parts})];
            resolve_entries(&mut drives);
            let changes = plan(&drives, None, "Work").unwrap();
            assert_eq!(changes.len(), size);
            for (index, change) in changes.iter().rev().enumerate() {
                assert_eq!(change.entry, saved.get(index).unwrap());
                assert_eq!(change.source, format!("UUID=example-{}", index + 1));
                assert_eq!(
                    options(s(change.entry, "options"), &change.source, change.volume),
                    "rw,noauto"
                );
            }
        }
    }

    #[test]
    fn never_guess_owner_or_write_a_cloned_uuid() {
        let mut a = part(1);
        a["id"] = json!("one");
        let mut b = part(2);
        b["id"] = json!("two");
        a["fstab"]["options"] = json!("nofail");
        b["fstab"] = a["fstab"].clone();
        let mut drives = [json!({"volumes":[a,b]})];
        assert!(plan(&drives, None, "Work").is_err());
        resolve_entries(&mut drives);
        assert!(volumes(&drives).all(|v| v["ambiguousMount"] == true));
        a["mounts"] = json!(["/somewhere", "/mnt/Work1"]);
        let drives = [json!({"volumes":[b,a]})];
        let pinned = plan(&drives, None, "Work").unwrap();
        assert_eq!(pinned.len(), 1);
        assert_eq!(pinned[0].source, "UUID=example-1");
        b["uuid"] = a["uuid"].clone();
        let drives = [json!({"volumes":[a,b]})];
        assert!(plan(&drives, None, "Work").is_err());
        assert!(source(&drives, &a, "LABEL=Work").is_err());
        b["uuid"] = Json::Null;
        assert!(source(&drives, &b, "LABEL=Work").is_err());
    }

    #[test]
    fn duplicate_source_priority_and_scope() {
        let mut target = part(1);
        target["id"] = json!("one");
        let mut peer = part(2);
        peer["id"] = json!("two");
        peer["fstab"]["source"] = json!("/dev/disk/by-label/Work");
        let drives = [json!({"volumes":[peer,target]})];
        for req in [
            "LABEL=Work",
            "/dev/example",
            "/dev/disk/by-id/ata-model-part1",
        ] {
            assert_eq!(source(&drives, &target, req).unwrap(), "UUID=example-1");
        }
        assert_eq!(
            source(&drives, &target, "/dev/mapper/luks-test").unwrap(),
            "/dev/mapper/luks-test"
        );
        assert!(plan(&drives, Some(&target), "New").unwrap().is_empty());
        let updates = plan(&drives, Some(&target), " WORK ").unwrap();
        assert_eq!(updates.len(), 1);
        assert_eq!(updates[0].source, "UUID=example-2");
        for path in ["/", "/home", "/boot", "/srv/custom"] {
            peer["fstab"]["dir"] = json!(path);
            assert!(plan(&[json!({"volumes":[peer]})], Some(&target), "Work").is_err());
        }
    }
}
