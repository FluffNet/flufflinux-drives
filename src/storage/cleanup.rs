// UDisks tear-down is all-or-nothing. When any row is shared, leave tear-down
// off and remove only the exact, unambiguous rows after the disk operation.
// Snapshot before release because locking hides the filesystem and its UUID.
use super::*;

#[derive(Default)]
pub(super) struct Cleanup {
    pub tear_down: bool,
    exact: Vec<(String, Props)>,
}

fn duplicate(drives: &[Json], v: &Json, key: &str) -> bool {
    let value = s(v, key).trim().to_lowercase();
    value.is_empty()
        || collisions::volumes(drives)
            .any(|other| other["id"] != v["id"] && s(other, key).trim().to_lowercase() == value)
}

fn shared(drives: &[Json], v: &Json, source: &str) -> bool {
    let key = if source.starts_with("PARTUUID=") || source.starts_with("/dev/disk/by-partuuid/") {
        "partUuid"
    } else if automount::gpt_source(source) {
        "name"
    } else if source.starts_with("LABEL=") || source.starts_with("/dev/disk/by-label/") {
        "label"
    } else if source.starts_with("UUID=") || source.starts_with("/dev/disk/by-uuid/") {
        "uuid"
    } else {
        // Device paths must correspond to just one block in the snapshot.
        return source.is_empty()
            || collisions::volumes(drives).any(|other| {
                other["id"] != v["id"]
                    && collisions::entries(other).any(|e| s(e, "source") == source)
            });
    };
    duplicate(drives, v, key)
}

impl Cleanup {
    pub fn changes_config(&self) -> bool {
        self.tear_down || !self.exact.is_empty()
    }

    pub fn plan(
        data: &ManagedObjects,
        drives: &[Json],
        disk: &Json,
        selected: &Json,
        whole: bool,
    ) -> Self {
        let mut exact = Vec::new();
        let mut selective = false;
        for part in disk["volumes"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|p| !b(p, "free") && (whole || p["id"] == selected["id"]))
        {
            let id = s(part, "id");
            let mapping = encryption::mapping(drives, part);
            let cloned = b(part, "encrypted") && duplicate(drives, part, "uuid");
            let mut mapped = Vec::new();
            for v in std::iter::once(part).chain(
                mapping
                    .into_iter()
                    .flat_map(|m| m["volumes"].as_array().into_iter().flatten()),
            ) {
                for (kind, props) in config(properties(data, s(v, "id"), "Block")) {
                    let field = |key| inventory::byte_string(Some(&props), key);
                    let keep = match kind.as_str() {
                        "fstab" => {
                            let entry = inventory::mount_entry(&props);
                            // Legacy mounts without x-parent disappear from the
                            // UDisks tree as soon as we close the mapping.
                            let mut parents = s(&entry, "options")
                                .split(',')
                                .filter_map(|o| o.strip_prefix("x-parent="))
                                .peekable();
                            let tracked = parents.peek().is_some();
                            let child = v["id"] != part["id"];
                            if child {
                                selective |= !tracked;
                                mapped.push(entry.clone());
                            }
                            cloned
                                || (tracked && (!child || !parents.eq([s(part, "uuid")])))
                                || shared(drives, v, s(&entry, "source"))
                                || !collisions::entries(v).any(|e| e == &entry)
                                || (b(v, "ambiguousMount")
                                    && automount::label_source(s(&entry, "source")))
                        }
                        "crypttab" => {
                            cloned
                                || b(&v["crypttab"], "keyfile")
                                || shared(drives, v, &field("device"))
                        }
                        _ => continue,
                    };
                    if keep {
                        selective = true;
                    } else {
                        exact.push((kind, props));
                    }
                }
            }
            // For a locked container only the recorded parent can establish
            // ownership. Never infer the parent from a mount directory.
            if b(part, "encrypted") {
                let children: Vec<(String, Props)> =
                    get(properties(data, id, "Encrypted"), "ChildConfiguration");
                for (kind, props) in children.into_iter().filter(|(kind, _)| kind == "fstab") {
                    let entry = inventory::mount_entry(&props);
                    if mapping.is_some() {
                        // A stale parent tag must not override a different live owner.
                        selective |= !mapped.contains(&entry);
                        continue;
                    }
                    let parents = s(&entry, "options")
                        .split(',')
                        .filter_map(|o| o.strip_prefix("x-parent="));
                    if cloned
                        || !parents.eq([s(part, "uuid")])
                        || collisions::volumes(drives).any(|other| {
                            collisions::entries(other)
                                .any(|e| s(e, "source") == s(&entry, "source"))
                        })
                    {
                        selective = true;
                    } else {
                        exact.push((kind, props));
                    }
                }
            }
        }
        if selective {
            Self {
                tear_down: false,
                exact,
            }
        } else {
            Self {
                tear_down: !exact.is_empty(),
                exact: Vec::new(),
            }
        }
    }

    pub fn finish(self, c: &Connection, disk: &Json) -> Result<()> {
        // The partition may no longer exist. Use its surviving parent block
        // to submit each original configuration tuple to UDisks.
        let id = s(disk, "id");
        for row in self.exact {
            let body = (row, session::options());
            session::invoke(c, id, || {
                c.call_method(
                    Some(SERVICE),
                    id,
                    Some("org.freedesktop.UDisks2.Block"),
                    "RemoveConfigurationItem",
                    &body,
                )
            })?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rows(data: &mut ManagedObjects, v: &mut Json, sources: &[&str]) -> Result<()> {
        let mut rows = Vec::new();
        let mut entries = Vec::new();
        for source in sources {
            let mut props = Props::new();
            put_field(&mut props, "fsname", source)?;
            put_field(&mut props, "dir", "/mnt/data")?;
            entries.push(inventory::mount_entry(&props));
            rows.push(("fstab".to_string(), props));
        }
        v["fstab"] = inventory::mount_config(entries);
        data.insert(
            OwnedObjectPath::try_from(s(v, "id").to_owned())?,
            HashMap::from([(
                format!("{SERVICE}.Block").try_into()?,
                Props::from([(
                    "Configuration".into(),
                    OwnedValue::try_from(Value::from(rows))?,
                )]),
            )]),
        );
        Ok(())
    }

    #[test]
    fn shared_sources_are_left_in_place() -> Result<()> {
        for (key, source) in [
            ("uuid", "UUID=abcd"),
            ("uuid", "/dev/disk/by-uuid/abcd"),
            ("partUuid", "PARTUUID=abcd"),
            ("partUuid", "/dev/disk/by-partuuid/abcd"),
            ("name", "PARTLABEL=abcd"),
            ("name", "/dev/disk/by-partlabel/abcd"),
            ("label", "LABEL=abcd"),
            ("label", "/dev/disk/by-label/abcd"),
        ] {
            let mut data = ManagedObjects::new();
            let mut a = json!({"id":"/one","uuid":"first","filesystem":true});
            let mut b = json!({"id":"/two","uuid":"second","filesystem":true});
            a[key] = json!("abcd");
            b[key] = json!("ABCD");
            rows(&mut data, &mut a, &[source, "/dev/sda1"])?;
            rows(&mut data, &mut b, &[source])?;
            let disk = json!({"volumes":[a]});
            let drives = [disk.clone(), json!({"volumes":[b]})];
            for whole in [false, true] {
                let plan = Cleanup::plan(&data, &drives, &disk, &a, whole);
                assert!(!plan.tear_down, "{source}");
                assert_eq!(plan.exact.len(), 1);
                assert_eq!(
                    inventory::mount_entry(&plan.exact[0].1)["source"],
                    "/dev/sda1"
                );
            }
            assert!(Cleanup::plan(&data, &drives[..1], &disk, &a, false).tear_down);
            let peer = &drives[1];
            let shared_only = Cleanup::plan(&data, &drives, peer, &b, false);
            assert!(!shared_only.tear_down && shared_only.exact.is_empty());
        }
        Ok(())
    }

    #[test]
    fn only_the_selected_scope_is_cleaned() -> Result<()> {
        let mut data = ManagedObjects::new();
        let a = json!({"id":"/one","uuid":"first","label":"Work"});
        let mut b = json!({"id":"/two","uuid":"second","label":"Work"});
        rows(&mut data, &mut b, &["UUID=second"])?;
        let disk = json!({"volumes":[a,b,{"free":true}]});
        let drives = std::slice::from_ref(&disk);
        assert!(!Cleanup::plan(&data, drives, &disk, &a, false).tear_down);
        assert!(Cleanup::plan(&data, drives, &disk, &b, false).tear_down);
        assert!(Cleanup::plan(&data, drives, &disk, &disk, true).tear_down);
        Ok(())
    }
}

#[test]
fn locked_mount_needs_a_unique_parent_and_no_other_visible_owner() -> Result<()> {
    let mut data = ManagedObjects::new();
    let mut fields = Props::new();
    put_field(&mut fields, "fsname", "UUID=inner")?;
    put_field(&mut fields, "opts", "defaults,x-parent=outer")?;
    let rows = vec![("fstab".to_string(), fields)];
    data.insert(
        OwnedObjectPath::try_from("/luks")?,
        HashMap::from([(
            format!("{SERVICE}.Encrypted").try_into()?,
            Props::from([(
                "ChildConfiguration".into(),
                OwnedValue::try_from(Value::from(rows))?,
            )]),
        )]),
    );
    let part = json!({"id":"/luks","encrypted":true,"uuid":"outer"});
    let disk = json!({"volumes":[part]});
    let mut drives = vec![disk.clone()];
    assert!(Cleanup::plan(&data, &drives, &disk, &part, false).tear_down);
    for other in [
        json!({"id":"/clone","uuid":"outer"}),
        json!({"id":"/plain","fstab":{"source":"UUID=inner"}}),
    ] {
        drives.truncate(1);
        drives.push(json!({"volumes":[other]}));
        let plan = Cleanup::plan(&data, &drives, &disk, &part, false);
        assert!(!plan.tear_down && plan.exact.is_empty());
    }
    Ok(())
}
