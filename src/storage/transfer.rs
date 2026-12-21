use super::*;
use std::{
    io::{Read, Write},
    sync::atomic::Ordering,
    time::Instant,
};

pub(super) fn copy(
    mut from: File,
    mut to: File,
    size: u64,
    cancel: &AtomicBool,
    progress: impl Fn(f64),
) -> Result<()> {
    let mut buf = vec![0; 4 * MIB as usize];
    let mut total = 0;
    let mut last = Instant::now();
    while total < size {
        if cancel.load(Ordering::Acquire) {
            return Err("Copy canceled. The destination is incomplete.".into());
        }
        let len = (size - total).min(buf.len() as u64) as usize;
        from.read_exact(&mut buf[..len])?;
        to.write_all(&buf[..len])?;
        total += len as u64;
        if last.elapsed().as_millis() >= 100 {
            progress(total as f64 / size as f64);
            last = Instant::now();
        }
    }
    to.sync_all()?;
    progress(1.0);
    Ok(())
}
