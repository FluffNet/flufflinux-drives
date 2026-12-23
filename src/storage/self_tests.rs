//! UDisks supplies a status but no self-test timestamp. Only date a result
//! after seeing the same drive change from running to a terminal state.
use super::{Json, b, fs, json, s};
use std::{
    collections::HashSet,
    hash::{DefaultHasher, Hash, Hasher},
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Default)]
pub(crate) struct History {
    running: HashSet<u64>,
}

impl History {
    pub(crate) fn observe(&mut self, drives: &mut [Json]) {
        let dir = std::env::var_os("XDG_STATE_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .or_else(|| std::env::var_os("HOME").map(|p| PathBuf::from(p).join(".local/state")));
        if let Some(dir) = dir {
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            self.scan(drives, &dir.join("flufflinux-drives/self-tests"), now);
        }
    }

    fn scan(&mut self, drives: &mut [Json], dir: &Path, now: u64) {
        let previous = std::mem::take(&mut self.running);
        for d in drives {
            let serial = s(d, "serial");
            let wwn = s(d, "wwn");
            if !b(d, "smartEnabled") || (serial.is_empty() && wwn.is_empty()) {
                continue;
            }
            // Device paths can be reused. Never use drive-supplied text as a filename.
            let mut key = DefaultHasher::new();
            (wwn, serial, s(d, "model")).hash(&mut key);
            let id = key.finish();
            let status = s(d, "testStatus");
            match status {
                "inprogress" => {
                    self.running.insert(id);
                    continue;
                }
                "" | "never" => continue,
                _ => {}
            }
            let path = dir.join(format!("{id:016x}.json"));
            if previous.contains(&id) {
                let entry = json!({"status":status,"observed":now});
                let _ = save(&path, &entry);
                d["testObserved"] = json!(now);
            } else if let Ok(data) = fs::read(path)
                && let Ok(entry) = serde_json::from_slice::<Json>(&data)
                && entry["status"] == status
                && let Some(time) = entry["observed"].as_u64()
                && time <= now
            {
                d["testObserved"] = json!(time);
            }
        }
    }
}

fn save(path: &Path, entry: &Json) -> std::io::Result<()> {
    fs::create_dir_all(path.parent().unwrap())?;
    let tmp = path.with_extension(format!("{}.tmp", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = write!(file, "{entry}").and_then(|_| fs::rename(&tmp, path));
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn date_only_observed_results_for_the_same_drive() {
        let dir = std::env::temp_dir().join(format!("drives-selftest-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let mut history = History::default();
        let scan = |h: &mut History, serial: &str, status: &str, now| {
            let mut drives =
                [json!({"serial":serial,"smartEnabled":true,"testStatus":status,"updated":100})];
            h.scan(&mut drives, &dir, now);
            drives[0]["testObserved"].as_u64()
        };
        assert_eq!(scan(&mut history, "a", "success", 101), None);
        assert_eq!(scan(&mut history, "a", "inprogress", 102), None);
        assert_eq!(scan(&mut history, "a", "success", 103), Some(103));
        let mut history = History::default();
        assert_eq!(scan(&mut history, "a", "success", 200), Some(103));
        assert_eq!(scan(&mut history, "a", "error_read", 201), None);
        assert_eq!(scan(&mut history, "b", "success", 202), None);
        scan(&mut history, "b", "inprogress", 203);
        history.scan(&mut [], &dir, 204);
        assert_eq!(scan(&mut history, "b", "success", 205), None);
        fs::remove_dir_all(dir).unwrap();
    }
}
