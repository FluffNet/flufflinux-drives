//! Drive.Configuration is a replacement dictionary. Preserve everything
//! outside the supported settings explicitly changed by the user.
use super::*;

const FIELDS: [(&str, &str, &str); 4] = [
    ("standby", "PmSupported", "ata-pm-standby"),
    ("apm", "ApmSupported", "ata-apm-level"),
    ("aam", "AamSupported", "ata-aam-level"),
    ("cache", "WriteCacheSupported", "ata-write-cache-enabled"),
];

fn valid(field: &str, value: &Json) -> bool {
    match field {
        "standby" => matches!(value.as_u64(), Some(0..=252 | 255)),
        "apm" => matches!(value.as_u64(), Some(1..=255)),
        "aam" => matches!(value.as_u64(), Some(0 | 128..=254)),
        "cache" => value.is_boolean(),
        _ => false,
    }
}

pub(super) fn snapshot(
    d: Option<&Props>,
    ata: Option<&Props>,
    optical: bool,
    rotational: bool,
) -> Json {
    let mut fields = json!({});
    // An ATA interface alone says nothing about configurable features.
    // UDisks requires a stable Drive.Id to persist a configuration.
    if optical || ata.is_none() || get::<String>(d, "Id").is_empty() {
        return fields;
    }
    let config: Props = get(d, "Configuration");
    for (name, support, key) in FIELDS {
        if !get::<bool>(ata, support) || (!rotational && matches!(name, "standby" | "aam")) {
            continue;
        }
        let value = match config.get(key) {
            None => Json::Null,
            Some(v) if name == "cache" => match bool::try_from(v) {
                Ok(b) => json!(b),
                Err(_) => continue,
            },
            Some(v) => match i32::try_from(v) {
                Ok(n) => json!(n),
                Err(_) => continue,
            },
        };
        // Read existing vendor-defined timers, but never offer or write new ones.
        if value.is_null() || valid(name, &value) || (name == "standby" && value == 253) {
            fields[name] = value;
        }
    }
    fields
}

pub(super) fn update(mut config: Props, current: &Json, request: &Json) -> Result<Props> {
    let changes = request["changes"]
        .as_object()
        .ok_or("Missing drive settings.")?;
    if changes.is_empty() || current != &request["original"] {
        return Err("Drive settings changed. Reopen Drive Settings and try again.".into());
    }
    for (name, value) in changes {
        let (_, _, key) = FIELDS
            .iter()
            .find(|(field, _, _)| field == name && current.get(name).is_some())
            .ok_or("This drive does not support the requested setting.")?;
        if value.is_null() {
            config.remove(*key);
        } else if !valid(name, value) {
            return Err("Invalid drive setting.".into());
        } else if let Some(flag) = value.as_bool() {
            config.insert(key.to_string(), OwnedValue::from(flag));
        } else {
            config.insert(
                key.to_string(),
                OwnedValue::from(value.as_i64().unwrap() as i32),
            );
        }
    }
    Ok(config)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture(mask: u8, saved: Props) -> (Props, Props) {
        let drive = Props::from([
            (
                "Id".into(),
                OwnedValue::from(zbus::zvariant::Str::from("test")),
            ),
            ("Configuration".into(), OwnedValue::from(saved)),
        ]);
        let mut ata = Props::new();
        for (i, (_, feature, _)) in FIELDS.iter().enumerate() {
            ata.insert(feature.to_string(), OwnedValue::from(mask & (1 << i) != 0));
        }
        (drive, ata)
    }
    #[test]
    fn feature_matrix() {
        for mask in 0..16 {
            let (d, ata) = fixture(mask, Props::new());
            for optical in [false, true] {
                for hdd in [false, true] {
                    let fields = snapshot(Some(&d), Some(&ata), optical, hdd);
                    for (i, (name, _, _)) in FIELDS.iter().enumerate() {
                        assert_eq!(
                            fields.get(name).is_some(),
                            !optical && mask & (1 << i) != 0 && (hdd || i == 1 || i == 3)
                        );
                    }
                }
            }
            assert_eq!(snapshot(None, Some(&ata), false, true), json!({}));
            assert_eq!(snapshot(Some(&d), None, false, true), json!({}));
        }
    }

    #[test]
    fn every_encoded_level_and_cache_type() {
        let original = json!({"standby":null,"apm":null,"aam":null,"cache":null});
        for n in -1..=256 {
            for (field, ok) in [
                ("standby", (0..=252).contains(&n) || n == 255),
                ("apm", (1..=255).contains(&n)),
                ("aam", n == 0 || (128..=254).contains(&n)),
                ("cache", false),
            ] {
                let result = update(
                    Props::new(),
                    &original,
                    &json!({"original":original,"changes":{(field):n}}),
                );
                assert_eq!(result.is_ok(), ok, "{field} {n}");
                if let Ok(config) = result {
                    let (d, ata) = fixture(15, config);
                    assert_eq!(snapshot(Some(&d), Some(&ata), false, true)[field], n);
                }
            }
        }
    }

    #[test]
    fn preserve_existing_vendor_timeout_until_edited() {
        let config = Props::from([("ata-pm-standby".into(), OwnedValue::from(253i32))]);
        let (d, ata) = fixture(9, config);
        let current = snapshot(Some(&d), Some(&ata), false, true);
        assert_eq!(current, json!({"standby":253,"cache":null}));
        let save = |changes: Json| {
            update(
                get(Some(&d), "Configuration"),
                &current,
                &json!({"original":current,"changes":changes}),
            )
            .unwrap()
        };
        assert_eq!(
            get::<i32>(Some(&save(json!({"cache":true}))), "ata-pm-standby"),
            253
        );
        assert_eq!(
            get::<i32>(Some(&save(json!({"standby":251}))), "ata-pm-standby"),
            251
        );
    }

    #[test]
    fn merge_reset_and_stale_requests() {
        let config = Props::from([
            ("ata-pm-standby".into(), OwnedValue::from(12i32)),
            ("ata-read-lookahead-enabled".into(), OwnedValue::from(true)),
        ]);
        let (d, ata) = fixture(11, config);
        let current = snapshot(Some(&d), Some(&ata), false, true);
        assert_eq!(current, json!({"standby":12,"apm":null,"cache":null}));
        let q = json!({"original":current,"changes":{"standby":null,"cache":false,"apm":127}});
        let result = update(get(Some(&d), "Configuration"), &current, &q).unwrap();
        assert!(get::<bool>(Some(&result), "ata-read-lookahead-enabled"));
        assert!(!result.contains_key("ata-pm-standby"));
        let (d, ata) = fixture(11, result);
        let after = snapshot(Some(&d), Some(&ata), false, true);
        assert_eq!(after, json!({"standby":null,"apm":127,"cache":false}));
        assert!(update(Props::new(), &after, &q).is_err());
        for changes in [
            json!({}),
            json!({"cache":"0"}),
            json!({"standby":true}),
            json!({"apm":1,"aam":128}),
            json!({"bogus":null}),
        ] {
            assert!(
                update(
                    Props::new(),
                    &current,
                    &json!({"original":current,"changes":changes})
                )
                .is_err()
            );
        }
    }

    struct MockDrive(std::sync::mpsc::Sender<Props>);
    #[zbus::interface(name = "org.freedesktop.UDisks2.Drive")]
    impl MockDrive {
        fn set_configuration(&self, config: Props, _options: Props) {
            self.0.send(config).unwrap();
        }
    }

    #[test]
    #[ignore = "requires an isolated dbus-run-session test bus"]
    fn private_bus_settings_round_trip() -> Result<()> {
        const DRIVE: &str = "/org/freedesktop/UDisks2/drives/DrivesTestOnly";
        let (tx, rx) = std::sync::mpsc::channel();
        // Only issue requests to our own simulated drive on this private session bus.
        let server = zbus::blocking::connection::Builder::session()?
            .serve_at(DRIVE, MockDrive(tx))?
            .name(SERVICE)?
            .build()?;
        let client = Connection::session()?;
        let owner: String = client
            .call_method(
                Some("org.freedesktop.DBus"),
                "/org/freedesktop/DBus",
                Some("org.freedesktop.DBus"),
                "GetNameOwner",
                &(SERVICE,),
            )?
            .body()
            .deserialize()?;
        assert_eq!(owner, server.unique_name().unwrap().as_str());
        let mut saved =
            Props::from([("ata-read-lookahead-enabled".into(), OwnedValue::from(true))]);
        for i in 0..512 {
            let (d, ata) = fixture(15, saved);
            let before = snapshot(Some(&d), Some(&ata), false, true);
            let drives = [json!({"id":"test","drive":DRIVE,"token":"stable","settings":before})];
            let data = ManagedObjects::from([(
                OwnedObjectPath::try_from(DRIVE)?,
                HashMap::from([(
                    zbus::names::OwnedInterfaceName::try_from("org.freedesktop.UDisks2.Drive")?,
                    d,
                )]),
            )]);
            let changes = if i % 8 == 7 {
                json!({"standby":null,"apm":null,"aam":null,"cache":null})
            } else {
                json!({"standby":i%252,"apm":(i%255)+1,"aam":128+i%127,"cache":i%2==0})
            };
            let request = json!({"op":"settings","disk":"test","token":"stable","whole":true,"original":before,"changes":changes});
            execute(
                &client,
                &data,
                &drives,
                &request,
                &AtomicBool::new(false),
                |_| {},
            )?;
            saved = rx.recv_timeout(std::time::Duration::from_secs(2))?;
            assert!(get::<bool>(Some(&saved), "ata-read-lookahead-enabled"));
            let (result, ata) = fixture(15, saved);
            assert_eq!(snapshot(Some(&result), Some(&ata), false, true), changes);
            saved = get(Some(&result), "Configuration");
        }
        Ok(())
    }
}
