use super::*;
use std::{
    os::unix::fs::{FileExt, FileTypeExt, MetadataExt},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const BLOCK: usize = 4096;

// Some HDDs can satisfy PmWakeup's read without spinning up. Vary the
// aligned offset so successive wake requests don't hit the same cached data.
fn offset(size: u64, seed: u64) -> Result<u64> {
    let blocks = size / BLOCK as u64;
    if blocks == 0 {
        return Err("The drive is too small to read.".into());
    }
    Ok((seed % blocks) * BLOCK as u64)
}

fn read_once(c: &Connection, disk: &Json, q: &Json) -> Result<()> {
    let id = s(disk, "id");
    let mut opts = session::options();
    opts.insert("flags", (libc::O_DIRECT | libc::O_CLOEXEC).into());
    let fd: OwnedFd = session::invoke(c, id, || {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "OpenDevice",
            &("r", &opts),
        )
    })?
    .body()
    .deserialize()?;
    let file = File::from(std::os::fd::OwnedFd::from(fd));
    // Authorization can take time. Check the original media and the returned
    // descriptor before issuing any I/O, even if a device name was reused.
    target(&scan(&objects(c)?), q)?;
    let meta = file.metadata()?;
    if !meta.file_type().is_block_device() || meta.rdev() != fs::metadata(s(disk, "dev"))?.rdev() {
        return Err(StaleTarget.into());
    }
    let seed = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos() as u64;
    #[repr(align(4096))]
    struct Aligned([u8; BLOCK]);
    file.read_exact_at(&mut Aligned([0; BLOCK]).0, offset(n(disk, "size"), seed)?)?;
    Ok(())
}

pub(super) fn verify_wake(c: &Connection, disk: &Json, q: &Json) -> Result<()> {
    confirm(
        || inventory::standby_state(c, disk),
        || read_once(c, disk, q),
        || std::thread::sleep(Duration::from_millis(200)),
    )
}

fn confirm(
    mut sleeping: impl FnMut() -> Option<bool>,
    read: impl FnOnce() -> Result<()>,
    mut wait: impl FnMut(),
) -> Result<()> {
    // Only an explicit Wake Up can reach this path. Give the initial command
    // a moment to take effect before requesting a read-only device handle.
    for _ in 0..2 {
        if sleeping() == Some(false) {
            return Ok(());
        }
        wait();
    }
    match sleeping() {
        Some(false) => return Ok(()),
        Some(true) => read().map_err(|e| format!("Unable to wake the drive. {e}"))?,
        None => {}
    }
    for _ in 0..10 {
        wait();
        if sleeping() == Some(false) {
            return Ok(());
        }
    }
    Err("Unable to confirm that the drive woke up. Check its power status and try again.".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wake_checks_the_result_and_only_reads_for_confirmed_standby() {
        let no_read = || -> Result<()> { panic!("unexpected read") };
        for delay in 0..=2 {
            let mut states = std::iter::repeat_n(true, delay).chain([false]);
            confirm(|| states.next(), no_read, || {}).unwrap();
        }
        assert!(confirm(|| None, no_read, || {}).is_err());
        for wake_at in 3..=12 {
            let mut states = std::iter::repeat_n(true, wake_at).chain([false]);
            let mut reads = 0;
            confirm(
                || states.next(),
                || {
                    reads += 1;
                    Ok(())
                },
                || {},
            )
            .unwrap();
            assert_eq!(reads, 1);
        }
        assert!(confirm(|| Some(true), || Ok(()), || {}).is_err());
        let err = confirm(|| Some(true), || Err("Read failed".into()), || {}).unwrap_err();
        assert!(err.to_string().contains("Read failed"));
    }

    #[test]
    fn wake_read_is_aligned_and_within_the_device() {
        assert!(offset(4095, 0).is_err());
        for size in [4096, 8191, 2_000_398_934_016, u64::MAX] {
            for seed in [0, 1, 99, u64::MAX] {
                let pos = offset(size, seed).unwrap();
                assert_eq!(pos % 4096, 0);
                assert!(pos <= size - 4096);
            }
        }
    }

    #[test]
    #[ignore = "Wakes the explicitly selected sleeping HDD. Requires UDisks authorization."]
    fn wake_selected_hdd() {
        check_hardware(false);
    }

    #[test]
    #[ignore = "Exercises the read-only fallback on the explicitly selected sleeping HDD."]
    fn wake_selected_hdd_fallback() {
        check_hardware(true);
    }

    fn check_hardware(fallback_only: bool) {
        let serial = std::env::var("DRIVES_WAKE_SERIAL").unwrap();
        assert!(!serial.is_empty());
        let c = Connection::system().unwrap();
        let drives = scan(&objects(&c).unwrap());
        let matches: Vec<_> = drives.iter().filter(|d| s(d, "serial") == serial).collect();
        let [disk] = matches.as_slice() else {
            panic!("Expected one matching drive")
        };
        assert!(!b(disk, "system") && !b(disk, "busy"));
        assert_eq!(inventory::standby_state(&c, disk), Some(true));
        let q = json!({"op":"wake","whole":true,"disk":disk["id"],"token":disk["token"]});
        if fallback_only {
            verify_wake(&c, disk, &q).unwrap();
        } else {
            let reply = run(&q.to_string(), &AtomicBool::new(false), |_| {}).unwrap();
            assert_eq!(reply["ok"], true);
        }
        assert_eq!(inventory::standby_state(&c, disk), Some(false));
    }
}
