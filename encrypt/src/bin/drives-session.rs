//! Polkit starts this helper after an administrator approves the session.
//! No command channel, device handles, credentials, or user-selected paths.
//! The kernel drops our one-byte write lock even if the helper is killed.
use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::unix::{
        fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
        io::AsRawFd,
    },
    path::Path,
};

const LOCKS: &str = "/run/flufflinux-drives.sessions";
const APP: &str = "/usr/bin/flufflinux-drives";

fn file(write: bool) -> io::Result<File> {
    let f = OpenOptions::new()
        .read(true)
        .write(write)
        .create(write)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .mode(0o644)
        .open(LOCKS)?;
    let m = f.metadata()?;
    if !m.is_file() || m.uid() != 0 || m.mode() & 0o022 != 0 {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    if write && m.mode() & 0o777 != 0o644 {
        // A restrictive desktop umask must not prevent polkitd reading the empty file.
        f.set_permissions(fs::Permissions::from_mode(0o644))?;
    }
    Ok(f)
}

fn lock(f: &File, pid: i32, set: bool) -> io::Result<Option<i32>> {
    if pid <= 1 {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut range = libc::flock {
        l_type: libc::F_WRLCK as _,
        l_whence: libc::SEEK_SET as _,
        l_start: pid.into(),
        l_len: 1,
        l_pid: 0,
    };
    let cmd = if set { libc::F_SETLK } else { libc::F_GETLK };
    // SAFETY: the descriptor is open and range is a writable POSIX flock.
    if unsafe { libc::fcntl(f.as_raw_fd(), cmd, &mut range) } == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok((range.l_type == libc::F_WRLCK as i16 && range.l_pid > 1).then_some(range.l_pid))
}

// An unrelated process can hold a read lock, never a write lock. Also
// verify live parentage, so a recycled PID cannot inherit an orphan's grant.
fn child_of(status: &str, parent: i32) -> bool {
    let lines = status.lines();
    let field = |name: &str| lines.clone().find_map(|s| s.strip_prefix(name));
    field("PPid:").and_then(|v| v.trim().parse().ok()) == Some(parent)
        && field("Uid:").is_some_and(|s| s.split_whitespace().eq(["0"; 4]))
}

fn check(pid: i32) -> io::Result<bool> {
    let f = file(false)?;
    let Some(owner) = lock(&f, pid, false)? else {
        return Ok(false);
    };
    let status = fs::read_to_string(format!("/proc/{owner}/status"))?;
    Ok(child_of(&status, pid) && lock(&f, pid, false)? == Some(owner))
}

fn hold() -> io::Result<()> {
    let denied = || io::Error::from(io::ErrorKind::PermissionDenied);
    let uid: u32 = env::var("PKEXEC_UID")
        .ok()
        .and_then(|s| s.parse().ok())
        .ok_or_else(denied)?;
    // SAFETY: scalar identity queries. pkexec originally watches the spawning
    // thread. A storage worker exits after each request, so watch its process.
    let parent = unsafe { libc::getppid() };
    if uid == 0 || parent <= 1 || unsafe { libc::getuid() } != 0 {
        return Err(denied());
    }
    let pidfd = unsafe { libc::syscall(libc::SYS_pidfd_open, parent, 0) } as i32;
    if pidfd < 0 || unsafe { libc::prctl(libc::PR_SET_PDEATHSIG, 0, 0, 0, 0) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let path = format!("/proc/{parent}");
    let app = fs::metadata(APP)?;
    let exe = fs::metadata(format!("{path}/exe"))?;
    if !app.is_file()
        || app.uid() != 0
        || app.mode() & 0o022 != 0
        || (app.dev(), app.ino()) != (exe.dev(), exe.ino())
        || fs::metadata(&path)?.uid() != uid
        || fs::read_link(format!("{path}/exe"))? != Path::new(APP)
        || unsafe { libc::getppid() } != parent
    {
        return Err(denied());
    }
    let f = file(true)?;
    lock(&f, parent, true)?;
    io::stdout().write_all(b"ready\n")?;
    // No reads or commands. A closed pipe also revokes on exec or early exit.
    let mut watch = [
        libc::pollfd {
            fd: pidfd,
            events: libc::POLLIN,
            revents: 0,
        },
        libc::pollfd {
            fd: libc::STDOUT_FILENO,
            events: 0,
            revents: 0,
        },
    ];
    loop {
        // SAFETY: watch contains exactly two initialized descriptors.
        if unsafe { libc::poll(watch.as_mut_ptr(), 2, -1) } >= 0 {
            return Ok(());
        }
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
}

fn main() {
    match env::args().skip(1).collect::<Vec<_>>().as_slice() {
        [arg] if arg == "hold" => {
            if hold().is_err() {
                std::process::exit(1)
            }
        }
        [arg, pid] if arg == "check" => {
            if pid.parse().is_ok_and(|p| check(p).unwrap_or(false)) {
                println!("approved");
            }
        }
        _ => std::process::exit(2),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn no_reuse_or_unprivileged_holder() {
        assert!(child_of("PPid:\t45\nUid:\t0 0 0 0\n", 45));
        assert!(!child_of("PPid:\t1\nUid:\t0 0 0 0\n", 45));
        assert!(!child_of("PPid:\t45\nUid:\t1000 1000 1000 1000\n", 45));
        assert!(lock(&File::open("/dev/null").unwrap(), -1, false).is_err());
    }
}
