// Linux native AIO. One context per issuing thread. A slot is reused only
// after its completion has been reaped, including on a partial submission.
use super::*;
use std::ptr;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Event {
    data: u64,
    object: u64,
    result: i64,
    result2: i64,
}

fn checked(rc: libc::c_long) -> io::Result<usize> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(rc as usize)
    }
}

struct Context(libc::c_ulong);
impl Drop for Context {
    fn drop(&mut self) {
        // SAFETY: we own the context. io_destroy cancels or waits for all
        // outstanding requests before their buffers can be released.
        unsafe {
            libc::syscall(libc::SYS_io_destroy, self.0);
        }
    }
}

pub(super) fn measure(job: &Job, thread: usize, tick: impl Fn(f64)) -> io::Result<Stats> {
    let Case { block, depth, .. } = job.case;
    let mut data = vec![0u8; block * depth + ALIGN];
    let buf = aligned(&mut data, block * depth);
    if job.write_pct > 0 && !job.zero {
        File::open("/dev/urandom")?.read_exact(&mut buf[..block])?;
        for j in 1..depth {
            buf.copy_within(..block, j * block);
        }
    }
    // SAFETY: a zeroed Linux iocb is a POD with no invalid bit patterns.
    let mut slots = vec![unsafe { std::mem::zeroed::<libc::iocb>() }; depth];
    let mut events = vec![Event::default(); depth];
    let mut timestamps = vec![Instant::now(); depth];
    let mut ready: Vec<_> = (0..depth).collect();
    let mut batch = Vec::with_capacity(depth);
    for (i, slot) in slots.iter_mut().enumerate() {
        slot.aio_data = i as u64;
        slot.aio_fildes = job.file.as_raw_fd() as u32;
        slot.aio_nbytes = block as u64;
        slot.aio_buf = buf.as_mut_ptr().wrapping_add(i * block) as u64;
    }
    let mut id: libc::c_ulong = 0;
    // SAFETY: io_setup receives a valid, zero-initialized context ID.
    checked(unsafe { libc::syscall(libc::SYS_io_setup, depth, &mut id) })?;
    // Declared last so it drains before slots or data are dropped, even on errors.
    let context = Context(id);
    let mut position = 0;
    let mut rng = 0x9e3779b97f4a7c15u64 ^ (thread as u64 + 1).wrapping_mul(3571);
    let mut random = || {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        rng
    };
    let count = job.len / block;
    let bins = (job.duration.as_millis() as u64).div_ceil(SAMPLE_MS) as usize;
    let mut stats = Stats {
        samples: vec![Sample::default(); bins],
        ..Stats::default()
    };
    let mut last = Instant::now();
    let start = job.start();
    while !job.cancel.load(Ordering::Acquire) && start.elapsed() < job.duration {
        if !ready.is_empty() {
            batch.clear();
            let now = Instant::now();
            for &i in &ready {
                let slot = &mut slots[i];
                let index = if job.case.random {
                    random() as usize % count
                } else {
                    let index = position;
                    position = (position + 1) % count;
                    index
                };
                slot.aio_offset = (job.base + index * block) as i64;
                slot.aio_lio_opcode = u16::from(
                    job.write_pct == 100 || (job.write_pct > 0 && random() % 100 < job.write_pct),
                );
                timestamps[i] = now;
                batch.push(ptr::from_mut(slot));
            }
            // SAFETY: the batch points into stable slots with aligned, non-overlapping
            // buffers. Neither allocation moves until after io_destroy.
            let submitted = checked(unsafe {
                libc::syscall(libc::SYS_io_submit, context.0, batch.len(), batch.as_ptr())
            });
            match submitted {
                Ok(n) => {
                    ready.drain(..n);
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && ready.len() < depth => {}
                Err(e) => return Err(e),
            }
        }
        let mut timeout = libc::timespec {
            tv_sec: 0,
            tv_nsec: 50_000_000,
        };
        // SAFETY: events has space for depth Linux io_event records.
        let n = checked(unsafe {
            libc::syscall(
                libc::SYS_io_getevents,
                context.0,
                1usize,
                depth,
                events.as_mut_ptr(),
                &mut timeout,
            )
        });
        let now = Instant::now();
        let n = match n {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            other => other?,
        };
        let bucket = ((now - start).as_millis() as u64 / SAMPLE_MS) as usize;
        let sample = &mut stats.samples[bucket.min(bins - 1)];
        for event in &events[..n] {
            if event.result < 0 {
                return Err(io::Error::from_raw_os_error(-event.result as i32));
            }
            if event.result != block as i64 {
                return Err(io::Error::other("Incomplete benchmark I/O."));
            }
            let id = event.data as usize;
            ready.push(id);
            sample.ops += 1;
            sample.latency += now - timestamps[id];
            stats.latency += now - timestamps[id];
            stats.ops += 1;
        }
        if now - last >= Duration::from_millis(100) {
            tick(((now - start).as_secs_f64() / job.duration.as_secs_f64()).min(1.));
            last = now;
        }
    }
    stats.elapsed = start.elapsed();
    Ok(stats)
}
