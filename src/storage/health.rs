//! Evaluate current SMART warnings without changing the drive or running tests.
use super::{
    Connection, Json, Props, SERVICE, b, inventory::attribute, json, n, noninteractive_options, s,
};
use std::path::Path;

pub(super) type AtaAttribute = (u8, String, u16, i32, i32, i32, i64, i32, Props);

fn nvme_remaining(attrs: &Props) -> Option<u8> {
    // Missing data is not the same as zero wear. NVMe allows more than 100% used.
    let used = u8::try_from(attrs.get("percent_used")?).ok()?;
    Some(100u8.saturating_sub(used))
}

fn ata_lifetime(model: &str, attrs: &[AtaAttribute]) -> Option<(u8, u8)> {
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
        (lifetime && (0..=100).contains(value)).then_some((*id, *value as u8))
    })
}

fn cached_attributes(c: &Connection, drive: &Json, interface: &str) -> Option<zbus::Message> {
    // Use the cached report. A background inventory scan must not trigger
    // authorization prompts or a forced SMART update.
    c.call_method(
        Some(SERVICE),
        s(drive, "drive"),
        Some(format!("{SERVICE}.{interface}").as_str()),
        "SmartGetAttributes",
        &noninteractive_options(),
    )
    .ok()
}

// Levels shared with the two detail rows and the sidebar.
const NORMAL: u8 = 0;
const WARNING: u8 = 1;
const CRITICAL: u8 = 2;

fn ata_limits(dev: &str) -> Option<(Option<i32>, Option<i32>)> {
    let name = dev.strip_prefix("/dev/")?;
    if name.contains('/') || name.starts_with('.') {
        return None;
    }
    let dir = Path::new("/sys/class/block")
        .join(name)
        .join("device/hwmon");
    let sensor = std::fs::read_dir(dir)
        .ok()?
        .flatten()
        .map(|entry| entry.path())
        .find(|p| attribute(p, "name").as_deref() == Some("drivetemp"))?;
    // Only read limits, not temp1_input, which can wake an idle disk.
    let limit = |key| {
        attribute(&sensor, key)?
            .parse::<i32>()
            .ok()
            .map(|v| v / 1000)
    };
    Some((limit("temp1_max"), limit("temp1_crit")))
}

fn temperature_limits(ssd: bool, warn: Option<i32>, critical: Option<i32>) -> (i32, i32) {
    // The SSD alert is a ceiling. Honor lower hardware limits and keep a
    // warning band even when the controller first warns at 70 °C or above.
    const SSD_CRITICAL: i32 = 70;
    let default = if ssd { 60 } else { 50 };
    let valid = |v: &i32| (1..=125).contains(v);
    let warn = warn
        .filter(valid)
        .filter(|&t| !ssd || t < SSD_CRITICAL)
        .unwrap_or(default);
    let mut critical = critical.filter(valid).unwrap_or(warn + 10);
    if ssd {
        critical = critical.min(SSD_CRITICAL);
    }
    (warn.min(critical), critical)
}

fn nvme_limits(attrs: &Props) -> (Option<i32>, Option<i32>) {
    let limit = |key: &str| {
        u16::try_from(attrs.get(key)?)
            .ok()
            .map(|v| i32::from(v) - 273)
    };
    (limit("wctemp"), limit("cctemp"))
}

fn wear_level(life: Option<u64>) -> u8 {
    match life {
        Some(0..=10) => CRITICAL,
        Some(11..=20) => WARNING,
        _ => NORMAL,
    }
}

fn ata_details(drive: &mut Json, mut attrs: Vec<AtaAttribute>, ssd: bool) {
    attrs.sort_by_key(|a| a.0);
    let lifetime = ssd
        .then(|| ata_lifetime(s(drive, "model"), &attrs))
        .flatten();
    if let Some((_, left)) = lifetime {
        drive["lifeRemaining"] = json!(left);
    }
    let mut rows = Vec::new();
    for (id, name, flags, current, worst, threshold, pretty, unit, _) in attrs {
        let mut level = NORMAL;
        if threshold > 0 && (0..=threshold).contains(&current) {
            level = if flags & 1 == 1 { CRITICAL } else { WARNING };
            drive[if level == CRITICAL {
                "prefail"
            } else {
                "thresholdWarning"
            }] = json!(true);
        }
        if let Some((life_id, left)) = lifetime
            && id == life_id
        {
            level = level.max(wear_level(Some(left.into())));
        }
        // UDisks interprets these counters for us. Unit zero means unknown,
        // and the normalized SMART score is never a count of sectors.
        if matches!(unit, 1 | 3) && pretty >= 0 {
            match id {
                0x05 => drive["reallocated"] = json!(pretty),
                0xc5 => drive["pendingSectors"] = json!(pretty),
                0xc6 => drive["uncorrectable"] = json!(pretty),
                0x0c => drive["cycles"] = json!(pretty.to_string()),
                _ => {}
            }
            if matches!(id, 0xc5 | 0xc6) && pretty > 0 {
                level = level.max(WARNING);
            }
        }
        rows.push(json!({
            "id":format!("{id:02X}"),"name":name,"current":current,"worst":worst,
            "threshold":threshold,"level":level,"unit":unit,
            "value":(unit != 0 && pretty >= 0).then(|| pretty.to_string())
        }));
    }
    drive["ataRows"] = Json::Array(rows);
    let known = n(drive, "reallocated").saturating_add(n(drive, "pendingSectors"));
    if known > n(drive, "badSectors") {
        drive["badSectors"] = json!(known);
    }
}

fn nvme_details(drive: &mut Json, attrs: &Props) {
    if let Some(left) = nvme_remaining(attrs) {
        drive["lifeRemaining"] = json!(left);
    }
    // Keep 64-bit counters exact across the JavaScript boundary.
    let mut stats = json!({});
    for key in [
        "total_data_read",
        "total_data_written",
        "ctrl_busy_time",
        "power_cycles",
        "unsafe_shutdowns",
        "media_errors",
        "num_err_log_entries",
    ] {
        if let Some(value) = attrs.get(key).and_then(|v| u64::try_from(v).ok()) {
            stats[key] = json!(value.to_string());
        }
    }
    for key in ["warning_temp_time", "critical_temp_time"] {
        if let Some(value) = attrs.get(key).and_then(|v| u32::try_from(v).ok()) {
            stats[key] = json!(value);
        }
    }
    for key in ["avail_spare", "spare_thresh", "percent_used"] {
        if let Some(value) = attrs.get(key).and_then(|v| u8::try_from(v).ok())
            && (value <= 100 || key == "percent_used")
        {
            stats[key] = json!(value);
        }
    }
    if let Some(sensors) = attrs
        .get("temp_sensors")
        .and_then(|v| v.try_clone().ok())
        .and_then(|v| Vec::<u16>::try_from(v).ok())
    {
        stats["sensors"] = json!(sensors);
    }
    drive["nvmeStats"] = stats;
}

fn evaluate(drive: &mut Json, attrs: &Props, limits: (i32, i32)) {
    let (warn, critical) = limits;
    let temp = drive["temperature"]
        .as_f64()
        .filter(|t| *t > 0.0 && *t < 65535.0)
        .map(|k| (k - 273.15).round() as i32);
    let mut heat = match temp {
        Some(t) if t >= critical => CRITICAL,
        Some(t) if t >= warn => WARNING,
        _ => NORMAL,
    };
    let mut issues = Vec::new();
    if b(drive, "failing") {
        issues.push("failure");
    }
    if let Some(flags) = drive["criticalWarnings"].as_array() {
        for flag in flags {
            match flag.as_str() {
                // The controller can also flag an *under*temperature or another sensor.
                Some("temperature") => heat = CRITICAL,
                Some(
                    code @ ("spare" | "degraded" | "readonly" | "volatile_mem" | "pmr_readonly"),
                ) => issues.push(code),
                _ => issues.push("critical"),
            }
        }
    }
    let byte = |key: &str| {
        attrs
            .get(key)
            .and_then(|v| u8::try_from(v).ok())
            .filter(|v| *v <= 100)
    };
    if let (Some(spare), Some(threshold)) = (byte("avail_spare"), byte("spare_thresh"))
        && spare < threshold
        && !issues.contains(&"spare")
    {
        issues.push("spare");
    }
    if b(drive, "prefail") {
        issues.push("prefail");
    }
    let life = drive["lifeRemaining"].as_u64();
    let wear = wear_level(life);
    if wear == CRITICAL {
        issues.push(if life == Some(0) { "exhausted" } else { "wear" });
    }
    let critical_health = !issues.is_empty();
    if wear == WARNING {
        issues.push("wear");
    }
    // Remapped sectors are history. Flag unresolved sectors or an
    // unclassified aggregate, even if the overall SMART check passes.
    // Only 05 and C5 contribute to the total. A separate C6 failure,
    // self-test result or temperature alert must not recolor remapped sectors.
    let mut sector_level = drive["ataRows"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|row| matches!(s(row, "id"), "05" | "C5"))
        .map(|row| n(row, "level") as u8)
        .max()
        .unwrap_or(NORMAL);
    if n(drive, "pendingSectors") > 0 {
        issues.push("pending");
        sector_level = sector_level.max(WARNING);
    } else if n(drive, "badSectors") > n(drive, "reallocated") {
        issues.push("sectors");
        sector_level = sector_level.max(WARNING);
    }
    if n(drive, "uncorrectable") > 0 {
        issues.push("uncorrectable");
    }
    if b(drive, "thresholdWarning")
        || (n(drive, "failingAttributes") > 0 && !b(drive, "failing") && !b(drive, "prefail"))
    {
        issues.push("attributes");
    }
    if attrs
        .get("media_errors")
        .and_then(|v| u64::try_from(v).ok())
        .is_some_and(|n| n > 0)
    {
        issues.push("media");
    }
    let test = s(drive, "testStatus");
    if test.starts_with("error_")
        || matches!(
            test,
            "fatal" | "fatal_error" | "unknown_seg_fail" | "known_seg_fail"
        )
    {
        issues.push("selftest");
    }
    let health = if critical_health {
        CRITICAL
    } else if !issues.is_empty() {
        WARNING
    } else {
        NORMAL
    };
    let codes = json!(issues);
    drive["badSectorLevel"] = json!(sector_level);
    drive["wearLevel"] = json!(wear);
    drive["healthIssues"] = codes;
    drive["healthLevel"] = json!(health);
    drive["temperatureLevel"] = json!(heat);
    drive["warningC"] = json!(warn);
    drive["criticalC"] = json!(critical);
}

pub(super) fn add_details(c: &Connection, drive: &mut Json) {
    if !b(drive, "smartEnabled") || n(drive, "updated") == 0 {
        return;
    }
    let nvme = b(drive, "nvme");
    // A USB bridge can hide the SSD behind a generic USB drive icon.
    let ssd = nvme
        || s(drive, "mediaType") == "ssd"
        || (b(drive, "ata") && drive["rotation"].as_i64() == Some(0));
    let mut attrs = Props::new();
    let (warn, critical) = if nvme {
        attrs = cached_attributes(c, drive, "NVMe.Controller")
            .and_then(|m| m.body().deserialize().ok())
            .unwrap_or_default();
        nvme_details(drive, &attrs);
        nvme_limits(&attrs)
    } else {
        if b(drive, "ata")
            && let Some(rows) = cached_attributes(c, drive, "Drive.Ata")
                .and_then(|m| m.body().deserialize::<Vec<AtaAttribute>>().ok())
        {
            ata_details(drive, rows, ssd);
        }
        ata_limits(s(drive, "dev")).unwrap_or_default()
    };
    evaluate(drive, &attrs, temperature_limits(ssd, warn, critical));
}

#[cfg(test)]
mod tests {
    use super::*;
    use zbus::zvariant::OwnedValue;

    #[test]
    fn temperature_boundaries_and_recovery() {
        let mut attrs = Props::new();
        attrs.insert("wctemp".into(), OwnedValue::from(352u16));
        attrs.insert("cctemp".into(), OwnedValue::from(355u16));
        let (warn, critical) = nvme_limits(&attrs);
        let limits = temperature_limits(true, warn, critical);
        assert_eq!(limits, (60, 70));
        let mut d = json!({"lifeRemaining":94});
        for (kelvin, level) in [
            (332, NORMAL),
            (333, WARNING),
            (342, WARNING),
            (343, CRITICAL),
            (344, CRITICAL),
            (355, CRITICAL),
            (342, WARNING),
            (332, NORMAL),
            (0, NORMAL),
            (65535, NORMAL),
        ] {
            d["temperature"] = json!(kelvin);
            evaluate(&mut d, &attrs, limits);
            assert_eq!(d["temperatureLevel"], level);
            assert_eq!(d["healthLevel"], NORMAL);
        }
        d["criticalWarnings"] = json!(["temperature"]);
        evaluate(&mut d, &attrs, limits);
        assert_eq!(d["temperatureLevel"], CRITICAL);
        assert_eq!(temperature_limits(false, None, None), (50, 60));
        assert_eq!(temperature_limits(true, Some(-273), Some(65262)), (60, 70));
        assert_eq!(temperature_limits(true, Some(72), None), (60, 70));
        assert_eq!(temperature_limits(true, Some(70), Some(80)), (60, 70));
        assert_eq!(temperature_limits(true, Some(65), Some(85)), (65, 70));
        assert_eq!(temperature_limits(true, Some(55), Some(63)), (55, 63));
        assert_eq!(temperature_limits(false, Some(65), Some(75)), (65, 75));
        assert_eq!(temperature_limits(false, None, Some(48)), (48, 48));
    }

    #[test]
    fn wear_and_smart_alerts_are_independent() {
        let mut attrs = Props::new();
        let mut d = json!({"temperature":343,"testStatus":"aborted","badSectors":-1});
        for (left, level) in [
            (21, NORMAL),
            (20, WARNING),
            (11, WARNING),
            (10, CRITICAL),
            (1, CRITICAL),
            (0, CRITICAL),
        ] {
            d["lifeRemaining"] = json!(left);
            evaluate(&mut d, &attrs, (60, 70));
            assert_eq!(d["healthLevel"], level);
            assert_eq!(d["temperatureLevel"], CRITICAL);
        }
        d = json!({"lifeRemaining":4,"criticalWarnings":["degraded","readonly"]});
        evaluate(&mut d, &attrs, (60, 70));
        assert_eq!(d["healthLevel"], CRITICAL);
        assert_eq!(d["healthIssues"], json!(["degraded", "readonly", "wear"]));
        d = json!({"badSectors":1,"testStatus":"error_read","failingAttributes":1});
        evaluate(&mut d, &attrs, (50, 60));
        assert_eq!(d["healthLevel"], WARNING);
        assert_eq!(
            d["healthIssues"],
            json!(["sectors", "attributes", "selftest"])
        );
        d = json!({"failing":true});
        evaluate(&mut d, &attrs, (50, 60));
        assert_eq!(d["healthIssues"], json!(["failure"]));
        assert_eq!(d["healthLevel"], CRITICAL);
        d = json!({});
        attrs.insert("spare_thresh".into(), OwnedValue::from(5u8));
        attrs.insert("num_err_log_entries".into(), OwnedValue::from(2322u64));
        evaluate(&mut d, &attrs, (60, 70));
        assert_eq!(d["healthLevel"], NORMAL);
        attrs.insert("avail_spare".into(), OwnedValue::from(4u8));
        attrs.insert("media_errors".into(), OwnedValue::from(1u64));
        evaluate(&mut d, &attrs, (60, 70));
        assert_eq!(d["healthLevel"], CRITICAL);
        assert_eq!(d["healthIssues"], json!(["spare", "media"]));
    }

    #[test]
    fn sector_context_is_independent_of_failure() {
        let attr = |id, count, unit| (id, String::new(), 1, 100, 99, 5, count, unit, Props::new());
        for (id, count, unit, level) in [
            (5, 2, 3, NORMAL),
            (197, 1, 3, WARNING),
            (198, 8, 1, WARNING),
            (197, 1, 0, NORMAL),
        ] {
            let mut d = json!({});
            ata_details(&mut d, vec![attr(id, count, unit)], false);
            evaluate(&mut d, &Props::new(), (50, 60));
            assert_eq!(d["healthLevel"], level);
            assert_eq!(d["ataRows"][0]["level"], level);
            if id == 5 {
                assert_eq!(d["badSectors"], 2);
            }
            if unit == 0 {
                assert!(d["ataRows"][0]["value"].is_null());
            }
        }
        let mut d = json!({"badSectors":2});
        let mut failing = attr(5, 2, 3);
        failing.3 = 5;
        ata_details(&mut d, vec![failing, attr(197, 1, 3)], false);
        evaluate(&mut d, &Props::new(), (50, 60));
        assert_eq!(d["healthLevel"], CRITICAL);
        assert_eq!(d["healthIssues"], json!(["prefail", "pending"]));
        assert_eq!(d["badSectors"], 3);
        assert_eq!(d["badSectorLevel"], CRITICAL);
        assert_eq!(d["ataRows"][1]["id"], "C5");

        let mut d = json!({"testStatus":"error_read"});
        ata_details(&mut d, vec![attr(5, 508, 3), attr(197, 4, 3)], false);
        evaluate(&mut d, &Props::new(), (50, 60));
        assert_eq!(d["badSectors"], 512);
        assert_eq!(d["badSectorLevel"], WARNING);
        assert_eq!(d["ataRows"][0]["level"], NORMAL);
        assert_eq!(d["ataRows"][1]["level"], WARNING);
        let mut d = json!({"testStatus":"error_read"});
        ata_details(&mut d, vec![attr(5, 512, 3)], false);
        evaluate(&mut d, &Props::new(), (50, 60));
        assert_eq!(d["healthLevel"], WARNING);
        assert_eq!(d["badSectorLevel"], NORMAL);
        let mut d = json!({"badSectors":512});
        evaluate(&mut d, &Props::new(), (50, 60));
        assert_eq!(d["badSectorLevel"], WARNING);
    }

    #[test]
    fn nvme_health_can_override_high_endurance() {
        let mut d = json!({});
        let mut attrs = Props::new();
        attrs.insert("percent_used".into(), OwnedValue::from(6u8));
        attrs.insert("num_err_log_entries".into(), OwnedValue::from(u64::MAX));
        attrs.insert("media_errors".into(), OwnedValue::from(1u64));
        nvme_details(&mut d, &attrs);
        evaluate(&mut d, &attrs, (60, 70));
        assert_eq!(d["lifeRemaining"], 94);
        assert_eq!(d["nvmeStats"]["num_err_log_entries"], u64::MAX.to_string());
        assert_eq!(d["healthLevel"], WARNING);
        d["criticalWarnings"] = json!(["readonly"]);
        evaluate(&mut d, &attrs, (60, 70));
        assert_eq!(d["healthLevel"], CRITICAL);
        assert_eq!(d["healthIssues"], json!(["readonly", "media"]));
    }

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
            ata_lifetime(
                model,
                &[(id, name.into(), 0, value, 0, 0, 4242, 0, Props::new())],
            )
            .map(|(_, left)| left)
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
