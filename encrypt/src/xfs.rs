//! Use only the XFS tools for geometry, consistency checks and native resize.
use super::*;

impl Device<'_> {
    fn xfs_geometry(&self) -> Result<(u64, u64, u64)> {
        let fields = checked(
            "xfs_db",
            &[
                "-r",
                "-c",
                "sb 0",
                "-c",
                "p blocksize dblocks agblocks agcount rextents logstart",
                self.path,
            ],
        )?;
        let block = number(&fields, "blocksize =")?;
        let blocks = number(&fields, "dblocks =")?;
        let ag = number(&fields, "agblocks =")?;
        let groups = number(&fields, "agcount =")?;
        if !block.is_power_of_two()
            || !(512..=65536).contains(&block)
            || ag == 0
            || groups == 0
            || blocks == 0
            || blocks > self.bytes / block
            || blocks.div_ceil(ag) != groups
            || number(&fields, "rextents =")? != 0
            || number(&fields, "logstart =")? == 0
        {
            return Err(
                "Only single-device XFS filesystems with an internal log are supported.".into(),
            );
        }
        Ok((block, blocks, ag * (groups - 1)))
    }

    pub(super) fn check_xfs(&self) -> Result<()> {
        self.xfs_geometry()?;
        checked("xfs_repair", &["-n", self.path])?;
        Ok(())
    }

    pub(super) fn resize_xfs(&self, dir: &str, limit: u64, encrypt: bool) -> Result<()> {
        let (block, blocks, last) = self.xfs_geometry()?;
        let target = limit / block;
        if target == blocks || (encrypt && target > blocks) {
            return Ok(());
        }
        if limit > self.bytes || target <= last || target * block < 300 * MIB {
            return Err(
                "XFS can only shrink within its last allocation group. Choose a larger size."
                    .into(),
            );
        }
        self.validate()?;
        with_mount(self.path, "xfs", dir, false, || {
            checked("xfs_growfs",&["-D",&target.to_string(),dir])
                .map_err(|_| "XFS could not resize this filesystem. Its last allocation group must have enough unused space.")?;
            Ok(())
        })?;
        self.validate()?;
        if self.xfs_geometry()?.1 != target {
            return Err("The requested XFS size could not be verified.".into());
        }
        self.check_xfs()
    }
}
