//! Keep all UDisks calls on the user's connection. Challenge only when
//! UDisks says authorization can be obtained. No passwords enter this code.
use super::*;
use std::{
    io::Read,
    path::Path,
    process::{Child, Command, Stdio},
    sync::Mutex,
};

const HELPER: &str = "/usr/lib/flufflinux-drives/drives-session";
pub(super) const ENCRYPT: &str = "/usr/lib/flufflinux-drives/drives-encrypt";
static GUARD: Mutex<Option<Child>> = Mutex::new(None);

fn installed() -> bool {
    std::env::current_exe().is_ok_and(|p| p == Path::new("/usr/bin/flufflinux-drives"))
        && Path::new(HELPER).is_file()
        && Path::new("/usr/share/polkit-1/actions/com.flufflinux.drives.policy").is_file()
        && Path::new("/usr/share/polkit-1/rules.d/99-flufflinux-drives.rules").is_file()
}

pub(super) fn options() -> Options<'static> {
    if installed() {
        noninteractive_options()
    } else {
        Options::new()
    }
}

pub(super) fn ensure() -> zbus::Result<()> {
    if !installed() {
        return Ok(());
    }
    let mut guard = GUARD
        .lock()
        .map_err(|_| zbus::Error::Failure("Authorization is unavailable.".into()))?;
    if let Some(child) = guard.as_mut()
        && child.try_wait()?.is_none()
    {
        return Ok(());
    }
    *guard = None;
    let mut child = Command::new("/usr/bin/pkexec")
        .args(["--disable-internal-agent", HELPER, "hold"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut reply = [0; 6];
    if child
        .stdout
        .as_mut()
        .unwrap()
        .read_exact(&mut reply)
        .is_err()
        || &reply != b"ready\n"
    {
        drop(child.stdout.take());
        let status = child.wait()?;
        return Err(zbus::Error::Failure(
            if status.code() == Some(126) {
                "Authorization was cancelled."
            } else {
                "Unable to authorize drive operations."
            }
            .into(),
        ));
    }
    // The pipe is close-on-exec. The kernel also watches the GUI's pidfd.
    *guard = Some(child);
    Ok(())
}

fn identity(c: &Connection, id: &str) -> zbus::Result<String> {
    if id == "/org/freedesktop/UDisks2/Manager" {
        return Ok(id.to_owned());
    }
    let data = objects(c).map_err(|e| zbus::Error::Failure(e.to_string()))?;
    scan(&data)
        .iter()
        .find(|d| {
            d["id"] == id
                || d["drive"] == id
                || d["volumes"]
                    .as_array()
                    .is_some_and(|rows| rows.iter().any(|v| v["id"] == id))
        })
        .filter(|d| !s(d, "token").is_empty())
        .map(|d| format!("{}:{}", s(d, "token"), d["settings"]))
        .ok_or_else(|| zbus::Error::Failure(StaleTarget.to_string()))
}

fn challenge(name: &str) -> bool {
    name == "org.freedesktop.UDisks2.Error.NotAuthorizedCanObtain"
}

pub(super) fn invoke(
    c: &Connection,
    id: &str,
    call: impl Fn() -> zbus::Result<zbus::Message>,
) -> zbus::Result<zbus::Message> {
    if !installed() {
        return call();
    }
    // A compound method can have side effects before a later policy check.
    // Don't repeat it if the original layout or mount state changed.
    let before = identity(c, id);
    let result = call();
    if !matches!(&result, Err(zbus::Error::MethodError(name, _, _)) if challenge(name.as_str())) {
        return result;
    }
    let before = before?;
    retry(&before, || identity(c, id), ensure, call)
}

// Automatic configuration can follow an operation that has already succeeded.
// Only retry the individual configuration call, never the preceding operation.
pub(super) fn add_configuration(
    c: &Connection,
    id: &str,
    kind: &str,
    fields: Options<'_>,
) -> zbus::Result<()> {
    let body = ((kind, fields), options());
    invoke(c, id, || {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "AddConfigurationItem",
            &body,
        )
    })?;
    Ok(())
}

pub(super) fn update_mount(
    c: &Connection,
    id: &str,
    old: (String, Props),
    fields: Props,
) -> zbus::Result<()> {
    let body = (old, ("fstab", fields), options());
    invoke(c, id, || {
        c.call_method(
            Some(SERVICE),
            id,
            Some("org.freedesktop.UDisks2.Block"),
            "UpdateConfigurationItem",
            &body,
        )
    })?;
    Ok(())
}

fn retry<T>(
    before: &str,
    current: impl Fn() -> zbus::Result<String>,
    authorize: impl FnOnce() -> zbus::Result<()>,
    call: impl FnOnce() -> zbus::Result<T>,
) -> zbus::Result<T> {
    let check = || {
        if current()? == before {
            Ok(())
        } else {
            Err(zbus::Error::Failure(StaleTarget.to_string()))
        }
    };
    check()?;
    authorize()?;
    check()?;
    call()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn changed_target_and_cancel_do_not_repeat_a_method() {
        let mut snapshots = ["same", "changed"].into_iter();
        let current = std::cell::RefCell::new(&mut snapshots);
        let unexpected = || -> zbus::Result<()> { panic!("unexpected replay") };
        assert!(retry("old", || Ok("new".into()), unexpected, unexpected).is_err());
        assert!(
            retry(
                "same",
                || Ok(current.borrow_mut().next().unwrap().into()),
                || Ok(()),
                unexpected
            )
            .is_err()
        );
        assert!(
            retry(
                "same",
                || Ok("same".into()),
                || Err(zbus::Error::Failure("cancel".into())),
                unexpected
            )
            .is_err()
        );
        assert_eq!(
            retry("same", || Ok("same".into()), || Ok(()), || Ok(1)).unwrap(),
            1
        );
    }

    #[test]
    fn only_retry_a_noninteractive_challenge() {
        assert!(challenge(
            "org.freedesktop.UDisks2.Error.NotAuthorizedCanObtain"
        ));
        for name in [
            "NotAuthorized",
            "NotAuthorizedDismissed",
            "DeviceBusy",
            "Failed",
        ] {
            assert!(!challenge(&format!("org.freedesktop.UDisks2.Error.{name}")));
        }
    }
}
