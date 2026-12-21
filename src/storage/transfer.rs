use super::*;
use std::{
    io::{Read, Write},
    os::unix::fs::FileExt,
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

pub(super) fn benchmark(
    file: File,
    size: u64,
    q: &Json,
    cancel: &AtomicBool,
    progress: impl Fn(f64),
) -> Result<Json> {
    let count = n(q, "samples").clamp(5, 1000);
    let len = n(q, "sampleSize").clamp(1, 64) * MIB;
    if len > size {
        return Err("The sample is larger than the device.".into());
    }
    // Direct I/O needs both aligned offsets and an aligned buffer.
    let mut buf = vec![0u8; len as usize + 4096];
    let skip = buf.as_ptr().align_offset(4096);
    let buf = &mut buf[skip..skip + len as usize];
    let mut reads = vec![];
    let mut writes = vec![];
    let mut times = vec![];
    let mut seed = 13u64;
    for i in 0..count {
        if cancel.load(Ordering::Acquire) {
            return Err("Benchmark canceled.".into());
        }
        let offset = ((size - len) / (count - 1) * i) / 4096 * 4096;
        let start = Instant::now();
        file.read_exact_at(buf, offset)?;
        reads.push(len as f64 / start.elapsed().as_secs_f64().max(1e-9) / 1e6);
        if b(q, "writeTest") {
            let start = Instant::now();
            file.write_all_at(buf, offset)?;
            writes.push(len as f64 / start.elapsed().as_secs_f64().max(1e-9) / 1e6);
        }
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        let start = Instant::now();
        file.read_exact_at(&mut buf[..4096], seed % (size / 4096) * 4096)?;
        times.push(start.elapsed().as_secs_f64() * 1000.);
        progress((i + 1) as f64 / count as f64);
    }
    Ok(
        json!({"reads":reads,"writes":writes,"writeRate":writes.iter().sum::<f64>()/count as f64,"times":times,"rate":reads.iter().sum::<f64>()/count as f64,"latency":times.iter().sum::<f64>()/count as f64}),
    )
}
