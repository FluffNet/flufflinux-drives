use super::*;

// exfatprogs reports unresolved errors via exit code 4. UDisks can
// propagate this as an error instead of its usual false result.
pub(super) fn exfat_damage(error: &str) -> bool {
    error
        .split_once("exit code ")
        .is_some_and(|(_, code)| code.split(|c: char| !c.is_ascii_digit()).next() == Some("4"))
}

pub(super) fn run(
    allow_repair: bool,
    check: impl Fn() -> Result<bool>,
    repair: impl FnOnce() -> Result<()>,
    allocation_map: impl Fn(bool) -> Result<bool>,
) -> Result<Json> {
    // Errors in the checker (including failed authorization) must never
    // trigger writes. Only a positive finding can enable a repair.
    let clean = check()?;
    let map_needs_repair = clean && !allocation_map(false)?;
    if clean && !map_needs_repair {
        return Ok(json!({"message":"No filesystem errors found."}));
    }
    if !allow_repair {
        return Err("The filesystem needs repair.".into());
    }
    if !clean {
        repair()?;
    }
    // exFAT can also have allocation damage invisible to the standard check.
    if (map_needs_repair || !allocation_map(false)?) && !allocation_map(true)? {
        return Err("The exFAT allocation map could not be repaired.".into());
    }
    if !check()? || !allocation_map(false)? {
        return Err("The filesystem still has errors after repair.".into());
    }
    Ok(json!({"message":"Filesystem repaired and verified."}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    #[test]
    fn healthy_read_only_and_inconclusive_checks_never_write() {
        let no_fix = || panic!("unexpected repair");
        let ok = |fix: bool| {
            assert!(!fix);
            Ok(true)
        };
        assert!(run(true, || Ok(true), no_fix, ok).is_ok());
        assert!(run(false, || Ok(false), no_fix, ok).is_err());
        assert!(run(true, || Err("cancelled".into()), no_fix, ok).is_err());
        assert!(
            run(
                true,
                || Ok(true),
                no_fix,
                |fix| {
                    assert!(!fix);
                    Err("I/O error".into())
                }
            )
            .is_err()
        );
        assert!(exfat_damage("fsck.exfat failed with exit code 4."));
        assert!(!exfat_damage("exit code 40"));
    }
    #[test]
    fn repair_once_then_verify() {
        let fixed = Cell::new(false);
        let count = Cell::new(0);
        run(
            true,
            || {
                count.set(count.get() + 1);
                Ok(fixed.get())
            },
            || {
                fixed.set(true);
                Ok(())
            },
            |_| Ok(true),
        )
        .unwrap();
        assert_eq!(count.get(), 2);
        assert!(run(true, || Ok(false), || Ok(()), |_| Ok(true)).is_err());
        assert!(run(true, || Ok(false), || Err(StaleTarget.into()), |_| Ok(true)).is_err());
    }
    #[test]
    fn allocation_only_damage_is_repaired_separately() {
        let fixed = Cell::new(false);
        let map = |fix: bool| {
            if fix {
                assert!(!fixed.replace(true));
            }
            Ok(fixed.get())
        };
        assert!(run(false, || Ok(true), || panic!(), map).is_err());
        assert!(!fixed.get());
        run(true, || Ok(true), || panic!(), map).unwrap();
        assert!(fixed.get());
    }
}
