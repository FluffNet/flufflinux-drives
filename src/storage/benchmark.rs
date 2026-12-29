use super::*;
use std::{
    io::{self, Read},
    os::fd::AsRawFd,
    os::unix::fs::FileExt,
    os::unix::fs::MetadataExt,
    path::PathBuf,
    sync::{OnceLock, atomic::Ordering},
    thread,
    time::{Duration, Instant},
};

// Pin the directory and verify its mounted block device before creating a
// nameless file. No filename or directory supplied by the UI is ever opened.
fn on_device(dir: &File, dev: &str) -> Option<u64> {
    let info = fs::read_to_string(format!("/proc/self/fdinfo/{}", dir.as_raw_fd())).ok()?;
    let id = info.lines().find_map(|l| l.strip_prefix("mnt_id:"))?.trim();
    let mounts = fs::read_to_string("/proc/self/mountinfo").ok()?;
    let line = mounts
        .lines()
        .find(|l| l.split_whitespace().next() == Some(id))?;
    let source = line.split_once(" - ")?.1.split_whitespace().nth(1)?;
    let expected = fs::metadata(dev).ok()?.rdev();
    (expected != 0 && fs::metadata(source).ok()?.rdev() == expected).then_some(id.parse().ok()?)
}

pub(super) fn scratch(v: &Json, mib: u64) -> Option<(File, &str)> {
    if !(16..=65536).contains(&mib) {
        return None;
    }
    let mut candidates: Vec<_> = std::iter::once(v)
        .chain(v["volumes"].as_array().into_iter().flatten())
        .filter(|part| volume::eligible(part) && !s(part, "mount").is_empty())
        .filter_map(|part| Some((part, inventory::writable_space(part)?)))
        .filter(|(_, available)| *available >= (mib + 64) * MIB)
        .collect();
    candidates.sort_by_key(|(_, available)| std::cmp::Reverse(*available));
    for (part, _) in candidates {
        let dev = s(part, "dev");
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let mount = PathBuf::from(s(part, "mount"));
        // Root-owned mounts may provide a writable benchmark directory.
        for path in home.into_iter().chain([
            mount.join(".flufflinux-drives"),
            mount,
            std::env::temp_dir(),
        ]) {
            let Ok(dir) = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                .open(path)
            else {
                continue;
            };
            if on_device(&dir, dev).is_none() {
                continue;
            }
            let pinned = format!("/proc/self/fd/{}", dir.as_raw_fd());
            if let Ok(file) = OpenOptions::new()
                .read(true)
                .write(true)
                .mode(0o600)
                .custom_flags(libc::O_TMPFILE | libc::O_EXCL | libc::O_DIRECT)
                .open(pinned)
            {
                return Some((file, dev));
            }
            // FAT and some other filesystems lack O_TMPFILE. Create exclusively
            // and unlink before any I/O. run() also verifies a zero link count.
            if matches!(s(part, "fs"), "vfat" | "exfat" | "ntfs" | "ntfs3") {
                let nonce = fs::read_to_string("/proc/sys/kernel/random/uuid").ok()?;
                let path = format!("/proc/self/fd/{}/.drives-{}", dir.as_raw_fd(), nonce.trim());
                if let Ok(file) = OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .custom_flags(libc::O_DIRECT | libc::O_NOFOLLOW)
                    .open(&path)
                    && fs::remove_file(path).is_ok()
                    && file.metadata().ok()?.nlink() == 0
                {
                    return Some((file, dev));
                }
            }
        }
    }
    None
}

mod aio;
pub(super) mod volume;
const ALIGN: usize = 4096;
fn aligned(bytes: &mut [u8], len: usize) -> &mut [u8] {
    let start = bytes.as_ptr().align_offset(ALIGN);
    &mut bytes[start..start + len]
}

#[derive(Clone, Copy)]
struct Case {
    name: &'static str,
    block: usize,
    depth: usize,
    threads: usize,
    random: bool,
}
fn profile(q: &Json) -> Vec<Case> {
    let nvme = s(q, "preset") == "nvme";
    let seq = Case {
        name: "seq8",
        block: 1048576,
        depth: 8,
        threads: 1,
        random: false,
    };
    let seq1 = Case {
        name: "seq1",
        depth: 1,
        ..seq
    };
    let rnd = Case {
        name: "rnd32",
        block: 4096,
        depth: 32,
        threads: if nvme { 16 } else { 1 },
        random: true,
    };
    let rnd1 = Case {
        name: "rnd1",
        depth: 1,
        threads: 1,
        ..rnd
    };
    match s(q, "profile") {
        "peak" => vec![seq, rnd],
        "real" => vec![seq1, rnd1],
        "demo" => vec![seq],
        _ => vec![
            seq,
            if nvme {
                Case {
                    name: "seq128",
                    block: 131072,
                    depth: 32,
                    ..seq
                }
            } else {
                seq1
            },
            rnd,
            rnd1,
        ],
    }
}

const SAMPLE_MS: u64 = 200;

#[derive(Clone, Copy, Default)]
struct Sample {
    ops: u64,
    latency: Duration,
}

#[derive(Default)]
struct Stats {
    samples: Vec<Sample>,
    ops: u64,
    elapsed: Duration,
    latency: Duration,
}
impl Stats {
    fn update_best(&self, score: &mut Json, block: usize) {
        let iops = self.ops as f64 / self.elapsed.as_secs_f64().max(1e-9);
        let us = self.latency.as_secs_f64() * 1e6 / self.ops as f64;
        if score["runs"].is_null() {
            score["runs"] = json!([]);
        }
        let points: Vec<_>=self.samples.iter().map(|sample|{
            let iops=sample.ops as f64*1000./SAMPLE_MS as f64;
            json!({"bytesPerSecond":iops*block as f64,"iops":iops,
                "micros":if sample.ops==0 {None} else {Some(sample.latency.as_secs_f64()*1e6/sample.ops as f64)}})
        }).collect();
        score["runs"]
            .as_array_mut()
            .unwrap()
            .push(json!({"samples":points,
            "bytesPerSecond":iops*block as f64,"iops":iops,"micros":us}));
        if iops > score["iops"].as_f64().unwrap_or(0.) {
            score["iops"] = json!(iops);
            score["bytesPerSecond"] = json!(iops * block as f64);
        }
        if us < score["micros"].as_f64().unwrap_or(f64::INFINITY) {
            score["micros"] = json!(us);
        }
    }
}

struct Job<'a> {
    file: &'a File,
    base: usize,
    len: usize,
    case: Case,
    write_pct: u64,
    zero: bool,
    duration: Duration,
    cancel: &'a AtomicBool,
    clock: OnceLock<Instant>,
}
impl Job<'_> {
    fn start(&self) -> Instant {
        *self.clock.get_or_init(Instant::now)
    }

    fn measure(&self, tick: impl Fn(f64)) -> io::Result<Stats> {
        if self.case.threads == 1 {
            return aio::measure(self, 0, tick);
        }
        thread::scope(|scope| {
            let mut handles = Vec::new();
            for id in 1..self.case.threads {
                handles.push(
                    thread::Builder::new()
                        .spawn_scoped(scope, move || aio::measure(self, id, |_| {}))?,
                );
            }
            let mut total = aio::measure(self, 0, tick)?;
            for handle in handles {
                let part = handle
                    .join()
                    .map_err(|_| io::Error::other("Benchmark worker stopped."))??;
                for (sum, slice) in total.samples.iter_mut().zip(part.samples) {
                    sum.ops += slice.ops;
                    sum.latency += slice.latency;
                }
                total.ops += part.ops;
                total.latency += part.latency;
                total.elapsed = total.elapsed.max(part.elapsed);
            }
            Ok(total)
        })
    }
}

fn seconds(q: &Json) -> (u64, u64) {
    if s(q, "preset") == "flash" {
        (1, 30)
    } else {
        (5, 5)
    }
}

pub(super) fn run(
    file: File,
    size: u64,
    q: &Json,
    cancel: &AtomicBool,
    emit: impl Fn(Json),
    scratch_dev: Option<&str>,
) -> Result<Json> {
    let (measure, interval) = seconds(q);
    run_timed(
        file,
        size,
        q,
        cancel,
        emit,
        scratch_dev,
        (Duration::from_secs(measure), Duration::from_secs(interval)),
    )
}

fn run_timed(
    file: File,
    size: u64,
    q: &Json,
    cancel: &AtomicBool,
    emit: impl Fn(Json),
    scratch_dev: Option<&str>,
    timing: (Duration, Duration),
) -> Result<Json> {
    let (duration, interval) = timing;
    let runs = n(q, "runs");
    let mib = n(q, "rangeMiB");
    let cases: Vec<_> = profile(q)
        .into_iter()
        .filter(|c| s(q, "test") == "all" || s(q, "test") == c.name)
        .collect();
    if cases.is_empty()
        || !(1..=9).contains(&runs)
        || !(16..=65536).contains(&mib)
        || !mib.is_power_of_two()
        || mib * MIB > size
    {
        return Err("Choose a test size that fits the selected device.".into());
    }
    let len = (mib * MIB) as usize;
    let temp = scratch_dev.is_some();
    let zero = b(q, "zero");
    let mut modes = vec![("read", 0)];
    let base = if temp {
        let meta = file.metadata()?;
        if !meta.is_file() || meta.nlink() != 0 || meta.len() != 0 {
            return Err("Expected a new temporary benchmark file.".into());
        }
        let mut data = vec![0; MIB as usize + ALIGN];
        let buf = aligned(&mut data, MIB as usize);
        if !zero {
            File::open("/dev/urandom")?.read_exact(buf)?;
        }
        let mut last = Instant::now();
        emit(json!({"progress":0,"preparing":true,"scratch":scratch_dev}));
        for i in 0..mib {
            if cancel.load(Ordering::Acquire) {
                return Ok(json!({"cancelled":true}));
            }
            file.write_all_at(buf, i * MIB)?;
            if last.elapsed() >= Duration::from_millis(100) {
                emit(json!({"progress":0,"preparing":true,"prepared":i+1,"scratch":scratch_dev}));
                last = Instant::now();
            }
        }
        file.sync_data()?;
        if s(q, "mode") == "write" {
            modes.clear()
        }
        if s(q, "mode") != "read" {
            modes.push(("write", 100));
        }
        if b(q, "mix") {
            modes.push(("mix", n(q, "mixWrite").clamp(10, 90)));
        }
        0
    } else {
        if s(q, "mode") == "write" {
            return Err("Mount a writable partition with space for the test file.".into());
        }
        ((size as usize - len) / 2) & !(MIB as usize - 1)
    };
    let count = (cases.len() * modes.len()) as u64;
    let total = (runs + 1) as f64 * duration.as_secs_f64() * count as f64
        + interval.as_secs_f64() * (count - 1) as f64;
    let mut elapsed = 0.;
    let mut scores = json!({});
    for (mode, write_pct) in modes {
        for &case in &cases {
            if elapsed > 0. {
                let since = Instant::now();
                while let Some(left) = interval.checked_sub(since.elapsed()) {
                    if cancel.load(Ordering::Acquire) {
                        return Ok(json!({"cancelled":true}));
                    }
                    emit(
                        json!({"progress":(elapsed+since.elapsed().as_secs_f64())/total,"interval":left.as_secs_f64().ceil(),"scratch":scratch_dev}),
                    );
                    thread::sleep(left.min(Duration::from_millis(100)));
                }
                elapsed += interval.as_secs_f64();
            }
            for pass in 0..=runs {
                if cancel.load(Ordering::Acquire) {
                    return Ok(json!({"cancelled":true}));
                }
                let tick = |fraction: f64| {
                    emit(
                        json!({"progress":(elapsed+fraction*duration.as_secs_f64())/total,
                    "test":case.name,"pass":pass,"mode":mode,"scratch":scratch_dev}),
                    )
                };
                tick(0.);
                let job = Job {
                    file: &file,
                    base,
                    len,
                    case,
                    write_pct,
                    zero,
                    duration,
                    cancel,
                    clock: OnceLock::new(),
                };
                let stats = job.measure(tick)?;
                if cancel.load(Ordering::Acquire) {
                    return Ok(json!({"cancelled":true}));
                }
                if stats.ops == 0 {
                    return Err("No I/O completed.".into());
                }
                if pass > 0 {
                    stats.update_best(&mut scores[case.name][mode], case.block);
                }
                elapsed += duration.as_secs_f64();
            }
            // Publish the cell only once all measured passes for this mode have finished.
            emit(
                json!({"progress":(elapsed/total).min(1.),"scores":{(case.name):&scores[case.name]},"scratch":scratch_dev}),
            );
        }
    }
    Ok(json!({"scores":scores,"scratch":scratch_dev}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn defaults_and_scoring() {
        let q = json!({});
        let workloads: Vec<_> = profile(&q)
            .into_iter()
            .map(|c| (c.block, c.depth, c.threads, c.random))
            .collect();
        assert_eq!(
            workloads,
            [
                (1048576, 8, 1, false),
                (1048576, 1, 1, false),
                (4096, 32, 1, true),
                (4096, 1, 1, true)
            ]
        );
        assert_eq!(seconds(&q), (5, 5));
        let mut best = Json::Null;
        for (ops, us) in [(100, 10), (200, 20), (150, 8)] {
            Stats {
                samples: vec![],
                ops,
                latency: Duration::from_micros(ops * us),
                elapsed: Duration::from_secs(1),
            }
            .update_best(&mut best, 4096);
        }
        assert_eq!(best["bytesPerSecond"], 819200.);
        assert!((best["micros"].as_f64().unwrap() - 8.).abs() < 0.001);
    }

    #[test]
    fn anonymous_test_file_and_cancel() -> Result<()> {
        let f = OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_TMPFILE)
            .open(std::env::temp_dir())?;
        let q = json!({"test":"all","runs":3,"rangeMiB":16,"mix":true,"mixWrite":30});
        let timing = (Duration::from_millis(30), Duration::from_millis(1));
        let cancel = AtomicBool::new(false);
        let last = Cell::new(0.0);
        let published = Cell::new(0);
        let result = run_timed(
            f.try_clone()?,
            16 * MIB,
            &q,
            &cancel,
            |msg| {
                let value = msg["progress"].as_f64().unwrap();
                assert!((last.get()..=1.0).contains(&value));
                last.set(value);
                if let Some(rows) = msg["scores"].as_object() {
                    published.set(published.get() + 1);
                    for row in rows.values() {
                        for cell in row.as_object().unwrap().values() {
                            assert_eq!(cell["runs"].as_array().unwrap().len(), 3);
                        }
                    }
                }
            },
            Some("test"),
            timing,
        )?;
        assert_eq!(published.get(), profile(&q).len() * 3);
        for case in profile(&q) {
            for mode in ["read", "write", "mix"] {
                let cell = &result["scores"][case.name][mode];
                assert_eq!(cell["runs"].as_array().unwrap().len(), 3);
                assert_eq!(cell["runs"][0]["samples"].as_array().unwrap().len(), 1);
                assert!(cell["iops"].as_f64().unwrap() > 0.);
                assert!(cell["micros"].as_f64().unwrap() > 0.);
            }
        }
        assert_eq!(f.metadata()?.nlink(), 0);
        assert_eq!(f.metadata()?.len(), 16 * MIB);
        assert!(
            run_timed(
                f.try_clone()?,
                16 * MIB,
                &q,
                &cancel,
                |_| {},
                Some("test"),
                timing
            )
            .is_err()
        );
        let single = json!({"test":"rnd1","runs":1,"rangeMiB":16});
        let read = run_timed(
            f.try_clone()?,
            16 * MIB,
            &single,
            &cancel,
            |_| {},
            None,
            timing,
        )?;
        assert_eq!(read["scores"].as_object().unwrap().len(), 1);
        assert!(read["scores"]["rnd1"]["write"].is_null());
        let stop = run_timed(
            f,
            16 * MIB,
            &q,
            &cancel,
            |msg| {
                assert!(msg.get("scores").is_none());
                if msg["pass"] == 2 {
                    cancel.store(true, Ordering::Release);
                }
            },
            None,
            timing,
        )?;
        assert!(b(&stop, "cancelled"));
        Ok(())
    }

    #[test]
    #[ignore = "runs a full timed benchmark in an anonymous file on DRIVES_TEST_DEVICE"]
    fn timed_scratch() -> Result<()> {
        let device = std::env::var("DRIVES_TEST_DEVICE")?;
        let list = super::super::run(r#"{"op":"scan"}"#, &AtomicBool::new(false), |_| {})?;
        let disk = list["drives"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| s(d, "dev") == device)
            .ok_or("drive missing")?;
        assert!(!b(disk, "system"));
        let (file, dev) = scratch(disk, 1024).ok_or("No writable test area")?;
        assert_eq!(file.metadata()?.nlink(), 0);
        let q = json!({"test":"all","runs":3,"rangeMiB":1024,"automatic":true});
        let r = run(
            file,
            n(disk, "size"),
            &q,
            &AtomicBool::new(false),
            |_| {},
            Some(dev),
        )?;
        println!("RESULT {}", r);
        assert_eq!(r["scores"].as_object().unwrap().len(), 4);
        for case in profile(&q) {
            for side in ["read", "write"] {
                let runs = r["scores"][case.name][side]["runs"].as_array().unwrap();
                assert_eq!(runs.len(), 3);
                assert!(
                    runs.iter()
                        .all(|v| v["samples"].as_array().unwrap().len() == 25)
                );
            }
        }
        Ok(())
    }
}
