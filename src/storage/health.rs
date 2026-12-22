//! Estimated SSD endurance, separate from SMART failure status.
use super::{Connection, Json, Options, Props, SERVICE, Value, b, n, s};

pub(super) type AtaAttribute = (u8, String, u16, i32, i32, i32, i64, i32, Props);

fn nvme_remaining(attrs: &Props) -> Option<u8> {
    // Missing data is not the same as zero wear. NVMe allows more than 100% used.
    let used = u8::try_from(attrs.get("percent_used")?).ok()?;
    Some(100u8.saturating_sub(used))
}

fn ata_remaining(model: &str, attrs: &[AtaAttribute]) -> Option<u8> {
    // ATA IDs are vendor-specific. Only use normalized lifetime values from
    // recognized attributes, never raw erase counts or available spare blocks.
    let model = model.to_ascii_uppercase();
    attrs.iter().find_map(|(id, name, _, value, ..)| {
        let name = name.to_ascii_lowercase().replace('_', "-");
        let lifetime = match *id {
            177 => model.starts_with("SAMSUNG") && name == "wear-leveling-count",
            202 => {
                model.starts_with("MICRON")
                    || model.starts_with("CRUCIAL")
                    || matches!(
                        name.as_str(),
                        "percent-lifetime-remain" | "percent-lifetime-left"
                    )
            }
            209 => name == "remaining-drive-life",
            231 => matches!(name.as_str(), "ssd-life-left" | "ssd-life-remaining"),
            233 => model.starts_with("INTEL") || name == "media-wearout-indicator",
            _ => false,
        };
        (lifetime && (0..=100).contains(value)).then_some(*value as u8)
    })
}

pub(super) fn remaining(c: &Connection, drive: &Json) -> Option<u8> {
    if !b(drive, "smartEnabled") || n(drive, "updated") == 0 {
        return None;
    }
    let nvme = b(drive, "nvme");
    let interface = if nvme {
        "NVMe.Controller"
    } else if b(drive, "ata") && s(drive, "mediaType") == "ssd" {
        "Drive.Ata"
    } else {
        return None;
    };
    // Use the cached report. A background inventory scan must not trigger
    // authorization prompts or a forced SMART update.
    let opts = Options::from([("auth.no_user_interaction", Value::from(true))]);
    let reply = c
        .call_method(
            Some(SERVICE),
            s(drive, "drive"),
            Some(format!("{SERVICE}.{interface}").as_str()),
            "SmartGetAttributes",
            &opts,
        )
        .ok()?;
    if nvme {
        nvme_remaining(&reply.body().deserialize::<Props>().ok()?)
    } else {
        let attrs = reply.body().deserialize::<Vec<AtaAttribute>>().ok()?;
        ata_remaining(s(drive, "model"), &attrs)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zbus::zvariant::OwnedValue;

    #[test]
    fn nvme_wear_is_optional_and_saturates() {
        let mut attrs = Props::new();
        attrs.insert("avail_spare".into(), OwnedValue::from(100u8));
        assert_eq!(nvme_remaining(&attrs), None);
        for (used, left) in [(0u8, 100), (6, 94), (90, 10), (100, 0), (255, 0)] {
            attrs.insert("percent_used".into(), OwnedValue::from(used));
            assert_eq!(nvme_remaining(&attrs), Some(left));
        }
    }

    #[test]
    fn ata_wear_is_not_a_generic_attribute_number() {
        let life = |model, id, name: &str, value| {
            ata_remaining(
                model,
                &[(id, name.into(), 0, value, 0, 0, 4242, 0, Props::new())],
            )
        };
        assert_eq!(
            life("Samsung SSD", 177, "wear-leveling-count", 91),
            Some(91)
        );
        assert_eq!(life("Other", 177, "wear-leveling-count", 91), None);
        assert_eq!(life("Other", 231, "temperature-celsius", 38), None);
        assert_eq!(life("Other", 231, "SSD_Life_Left", 8), Some(8));
        assert_eq!(
            life("Micron SSD", 202, "percent-lifetime-remain", 72),
            Some(72)
        );
        assert_eq!(life("INTEL SSD", 233, "media-wearout-indicator", -1), None);
        assert_eq!(life("INTEL SSD", 233, "media-wearout-indicator", 110), None);
    }
}
