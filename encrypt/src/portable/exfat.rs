//! Metadata-only resize of clean, single-FAT exFAT volumes. Preserve the
//! cluster heap offset, every file cluster and both volume serials. See
//! Microsoft exFAT specification sections 3.1, 3.4 and 7.1.
use super::*;

const INVALID: &str = "Cannot safely resize this exFAT layout. Check the filesystem first.";
const BUSY: &str =
    "Files occupy the end of the exFAT partition. Choose a larger size or move those files first.";
const LARGE: &str = "This size would require moving the exFAT data area. Choose a smaller size.";

fn le32(b: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes(b[offset..offset + 4].try_into().unwrap())
}

fn checksum(data: &[u8]) -> u32 {
    data.iter()
        .enumerate()
        .filter(|(i, _)| !matches!(i, 106 | 107 | 112))
        .fold(0u32, |sum, (_, byte)| {
            sum.rotate_right(1).wrapping_add(u32::from(*byte))
        })
}

struct Edit {
    at: u64,
    old: Vec<u8>,
    new: Vec<u8>,
}

fn patch(edits: &mut Vec<Edit>, file: &File, at: u64, new: Vec<u8>) -> Result<()> {
    let mut old = vec![0; new.len()];
    file.read_exact_at(&mut old, at)?;
    if old != new {
        edits.push(Edit { at, old, new });
    }
    Ok(())
}

fn plan(file: &File, size: u64, limit: u64) -> Result<Vec<Edit>> {
    inspect(file, size, Some(limit))
}

fn inspect(file: &File, size: u64, requested: Option<u64>) -> Result<Vec<Edit>> {
    let mut header = [0; 512];
    file.read_exact_at(&mut header, 0)?;
    if &header[3..11] != b"EXFAT   "
        || header[510..] != [0x55, 0xaa]
        || header[104..106] != [0, 1]
        || header[106..108] != [0, 0]
        || header[110] != 1
        || !(9..=12).contains(&header[108])
        || header[109] > 25 - header[108]
        || requested.is_some_and(|limit| limit < 32 * MIB)
    {
        return Err(INVALID.into());
    }
    let sector = 1usize << header[108];
    let mut original = vec![0; 24 * sector];
    file.read_exact_at(&mut original, 0)?;
    let (primary, backup) = original.split_at(12 * sector);
    if primary[..512] != header
        || primary[..106] != backup[..106]
        || primary[108..112] != backup[108..112]
        || primary[113..11 * sector] != backup[113..11 * sector]
    {
        return Err(INVALID.into());
    }
    for region in [primary, backup] {
        let sum = checksum(&region[..11 * sector]).to_le_bytes();
        if !region[11 * sector..]
            .as_chunks::<4>()
            .0
            .iter()
            .all(|v| *v == sum)
        {
            return Err(INVALID.into());
        }
    }
    let bytes = sector as u64;
    let cluster = bytes << header[109];
    let length = u64::from_le_bytes(header[72..80].try_into()?);
    let fat = u64::from(le32(&header, 80)) * bytes;
    let fat_bytes = u64::from(le32(&header, 84)) * bytes;
    let heap = u64::from(le32(&header, 88)) * bytes;
    let count = u64::from(le32(&header, 92));
    let root = u64::from(le32(&header, 96));
    let volume = length.checked_mul(bytes).ok_or(INVALID)?;
    let limit = requested.unwrap_or(volume);
    if volume <= heap
        || length > size / bytes
        || !limit.is_multiple_of(bytes)
        || heap >= limit
        || fat < 24 * bytes
        || fat + fat_bytes > heap
        || count > 0xfffffff5
        || (count + 2) * 4 > fat_bytes
        || (length * bytes - heap) / cluster != count
    {
        return Err(INVALID.into());
    }
    let keep = (limit - heap) / cluster;
    if keep == 0 || !(2..count.min(keep) + 2).contains(&root) {
        return Err(INVALID.into());
    }
    // The root and allocation bitmap are themselves allocated clusters.
    // Reject unfamiliar layouts instead of guessing where the bitmap lives.
    let at = |index: u64| heap + (index - 2) * cluster;
    let mut entries = vec![0; cluster.min(65536) as usize];
    file.read_exact_at(&mut entries, at(root))?;
    let bitmap = entries
        .as_chunks::<32>()
        .0
        .iter()
        .take_while(|v| v[0] != 0)
        .find(|v| v[0] == 0x81 && v[1] == 0)
        .ok_or(INVALID)?;
    let entry_offset = at(root) + (bitmap.as_ptr() as usize - entries.as_ptr() as usize) as u64;
    let first = u64::from(le32(bitmap, 20));
    let bitmap_bytes = u64::from_le_bytes(bitmap[24..32].try_into()?);
    if bitmap_bytes != count.div_ceil(8)
        || bitmap_bytes > 64 * MIB
        || keep > 0xfffffff5
        || keep.div_ceil(8) > 64 * MIB
    {
        return Err(INVALID.into());
    }
    let old_n = bitmap_bytes.div_ceil(cluster);
    let new_bytes = keep.div_ceil(8);
    let new_n = new_bytes.div_ceil(cluster);
    if first < 2 || first + old_n > count.min(keep) + 2 || (first..first + old_n).contains(&root) {
        return Err(INVALID.into());
    }
    let fat_len = ((keep + 2) * 4).div_ceil(bytes).max(fat_bytes / bytes);
    if fat_len * bytes > heap - fat {
        return Err(LARGE.into());
    }
    let chain = |base: u64, n: u64| -> Vec<u8> {
        (1..=n)
            .flat_map(|i| if i == n { u32::MAX } else { (base + i) as u32 }.to_le_bytes())
            .collect()
    };
    let mut actual = vec![0; old_n as usize * 4];
    file.read_exact_at(&mut actual, fat + first * 4)?;
    if actual != chain(first, old_n) {
        return Err(INVALID.into());
    }
    let mut bits = vec![0; bitmap_bytes as usize];
    file.read_exact_at(&mut bits, at(first))?;
    let allocated = |i: u64| bits[(i / 8) as usize] & (1 << (i % 8)) != 0;
    // Some fsck.exfat versions miss a free bit for the root directory.
    // Restore only known metadata allocations after validating both boot
    // regions, the bitmap entry, and its complete cluster chain.
    let missing = std::iter::once(root)
        .chain(first..first + old_n)
        .filter(|c| !allocated(*c - 2))
        .collect::<Vec<_>>();
    if requested.is_none() {
        let mut edits = Vec::new();
        if !missing.is_empty() {
            for c in missing {
                let bit = c - 2;
                bits[(bit / 8) as usize] |= 1 << (bit % 8);
            }
            patch(&mut edits, file, at(first), bits)?;
        }
        return Ok(edits);
    }
    if !missing.is_empty() {
        return Err(INVALID.into());
    }
    if keep < count && (keep..count).rev().any(allocated) {
        return Err(BUSY.into());
    }
    if keep == count && length == limit / bytes {
        return Ok(vec![]);
    }
    // Linux also requires a contiguous bitmap. When it outgrows its
    // allocation, place its replacement entirely in unused clusters.
    let next = if new_n <= old_n {
        first
    } else {
        let mut run = 0;
        let mut slot = None;
        for i in 0..count {
            if allocated(i) {
                run = 0;
                continue;
            }
            run += 1;
            if run == new_n {
                slot = Some(i + 3 - run);
                break;
            }
        }
        slot.ok_or("No contiguous space for the enlarged exFAT allocation bitmap.")?
    };
    let mut edits = vec![];
    if keep > count {
        // Entries outside the old heap may contain stale links.
        let start = fat + 4 * (count + 2);
        let len = 4 * (keep - count);
        if len > 64 * MIB {
            return Err(LARGE.into());
        }
        patch(&mut edits, file, start, vec![0; len as usize])?;
        if !count.is_multiple_of(8) {
            *bits.last_mut().unwrap() &= (1 << (count % 8)) - 1;
        }
    }
    bits.resize(new_bytes as usize, 0);
    let mut mark = |index: u64, set: bool| {
        let bit = index - 2;
        let b = &mut bits[(bit / 8) as usize];
        let mask = 1 << (bit % 8);
        if set {
            *b |= mask;
        } else {
            *b &= !mask;
        }
    };
    for i in first..first + old_n {
        mark(i, false);
    }
    for i in next..next + new_n {
        mark(i, true);
    }
    if !keep.is_multiple_of(8) {
        *bits.last_mut().unwrap() &= (1 << (keep % 8)) - 1;
    }
    patch(&mut edits, file, at(next), bits)?;
    let mut links = chain(next, new_n);
    if next == first {
        links.resize(old_n as usize * 4, 0);
    }
    patch(&mut edits, file, fat + next * 4, links)?;
    if next != first {
        patch(
            &mut edits,
            file,
            fat + first * 4,
            vec![0; old_n as usize * 4],
        )?;
    }
    let mut entry = bitmap.to_vec();
    entry[20..24].copy_from_slice(&(next as u32).to_le_bytes());
    entry[24..32].copy_from_slice(&new_bytes.to_le_bytes());
    patch(&mut edits, file, entry_offset, entry)?;
    for offset in [12 * sector, 0] {
        let mut region = original[offset..offset + 12 * sector].to_vec();
        region[72..80].copy_from_slice(&(limit / bytes).to_le_bytes());
        region[84..88].copy_from_slice(&(fat_len as u32).to_le_bytes());
        region[92..96].copy_from_slice(&(keep as u32).to_le_bytes());
        region[112] = 0xff;
        let sum = checksum(&region[..11 * sector]).to_le_bytes();
        patch(&mut edits, file, offset as u64, region[..sector].to_vec())?;
        patch(
            &mut edits,
            file,
            (offset + 11 * sector) as u64,
            sum.repeat(sector / 4),
        )?;
    }
    Ok(edits)
}

fn commit(file: &File, edits: &[Edit], verify: impl FnOnce() -> Result<()>) -> Result<()> {
    let write = |item: &Edit, bytes: &[u8]| -> Result<()> {
        file.write_all_at(bytes, item.at)?;
        file.sync_all()?;
        let mut actual = vec![0; bytes.len()];
        file.read_exact_at(&mut actual, item.at)?;
        if actual != bytes {
            return Err("Could not verify exFAT metadata.".into());
        }
        Ok(())
    };
    let mut touched = 0;
    let result = edits
        .iter()
        .try_for_each(|edit| {
            touched += 1;
            write(edit, &edit.new)
        })
        .and_then(|_| verify());
    if result.is_err() {
        let mut failed = false;
        for edit in edits[..touched].iter().rev() {
            failed |= write(edit, &edit.old).is_err();
        }
        if failed {
            return Err(
                "Unable to restore the original exFAT metadata. Check the drive before using it."
                    .into(),
            );
        }
    }
    result
}

pub(crate) fn check_metadata(d: &Device, repair: bool) -> Result<()> {
    d.validate()?;
    let file = OpenOptions::new()
        .read(true)
        .write(repair)
        .custom_flags(libc::O_EXCL | libc::O_NOFOLLOW)
        .open(d.path)?;
    let inspect_map =
        || inspect(&file, d.bytes, None).map_err(|_| "Could not verify the exFAT allocation map.");
    let edits = inspect_map()?;
    if edits.is_empty() {
        return Ok(());
    }
    if !repair {
        return Err("The exFAT allocation map needs repair.".into());
    }
    commit(&file, &edits, || {
        d.check_portable()?;
        if !inspect_map()?.is_empty() {
            return Err("Could not repair the exFAT allocation map.".into());
        }
        Ok(())
    })
}

pub(crate) fn resize(d: &Device, limit: u64, trial: bool) -> Result<()> {
    if !trial && limit > d.bytes {
        return Err(INVALID.into());
    }
    let file = OpenOptions::new()
        .read(true)
        .write(!trial)
        .custom_flags(libc::O_EXCL | libc::O_NOFOLLOW)
        .open(d.path)?;
    let edits = plan(&file, d.bytes, limit)?;
    if trial {
        return Ok(());
    }
    commit(&file, &edits, || {
        d.check_portable()?;
        if probe(d.path, "FSSIZE")?.parse::<u64>()? != limit || probe(d.path, "UUID")? != d.id {
            return Err(INVALID.into());
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_media_and_rollback() -> Result<()> {
        let fd = unsafe { libc::memfd_create(c"resize-test".as_ptr(), libc::MFD_CLOEXEC) };
        if fd < 0 {
            return Err(io::Error::last_os_error().into());
        }
        use std::os::fd::FromRawFd;
        let file = unsafe { File::from_raw_fd(fd) };
        file.set_len(64 * MIB)?;
        assert!(plan(&file, 64 * MIB, 32 * MIB).is_err());
        let mut edits = Vec::new();
        patch(&mut edits, &file, 0, vec![1; 512])?;
        patch(&mut edits, &file, 12 * 512, vec![2; 512])?;
        assert!(
            commit(&file, &edits, || Err(
                "simulated verification failure".into()
            ))
            .is_err()
        );
        let mut bytes = [1; 13 * 512];
        file.read_exact_at(&mut bytes, 0)?;
        assert_eq!(bytes, [0; 13 * 512]);
        Ok(())
    }

    #[test]
    #[ignore = "Requires exfatprogs and a filesystem supporting large sparse files"]
    fn sparse_stress() -> Result<()> {
        let path = std::env::temp_dir().join(format!("drives-exfat-{}", uuid()?));
        let file = OpenOptions::new()
            .create_new(true)
            .read(true)
            .write(true)
            .mode(0o600)
            .open(&path)?;
        let dev = path.to_str().unwrap();
        let result = (|| -> Result<()> {
            for (mib, sizes) in [
                (256, [128, 64, 240, 256]),
                (1024, [33, 1024, 2048, 333]),
                (16384, [800, 8192, 16384, 12100]),
                (131072, [4096, 64000, 131072, 65000]),
            ] {
                file.set_len(0)?;
                let mut size = mib * MIB;
                file.set_len(size)?;
                checked("mkfs.exfat", &["-L", "PORTABLE", dev])?;
                let serial = probe(dev, "UUID")?;
                // mkfs.exfat starts its allocation bitmap at the first heap
                // cluster. Simulate the missing root bit missed by some fsck
                // versions. Check must only plan the change.
                let mut boot = [0; 512];
                file.read_exact_at(&mut boot, 0)?;
                let heap = u64::from(le32(&boot, 88)) << boot[108];
                let root_bit = le32(&boot, 96) - 2;
                let location = heap + u64::from(root_bit / 8);
                let mut byte = [0; 1];
                file.read_exact_at(&mut byte, location)?;
                let damaged = [byte[0] & !(1 << (root_bit % 8))];
                assert_ne!(byte, damaged);
                file.write_all_at(&damaged, location)?;
                let repair = inspect(&file, size, None)?;
                assert_eq!(repair.len(), 1);
                assert!(plan(&file, size, size / 2).is_err());
                let mut actual = [0; 1];
                file.read_exact_at(&mut actual, location)?;
                assert_eq!(actual, damaged);
                commit(&file, &repair, || Ok(()))?;
                assert!(inspect(&file, size, None)?.is_empty());
                file.read_exact_at(&mut actual, location)?;
                assert_eq!(actual, byte);
                for next in sizes.into_iter().cycle().take(24).map(|n| n * MIB) {
                    let edits = plan(&file, size, next)?;
                    if next > size {
                        file.set_len(next)?;
                    }
                    commit(&file, &edits, || Ok(()))?;
                    file.set_len(next)?;
                    let output = checked("fsck.exfat", &["-n", dev])?;
                    assert!(!output.contains("ERROR"), "{output}");
                    assert_eq!(probe(dev, "FSSIZE")?, next.to_string());
                    assert_eq!(probe(dev, "UUID")?, serial);
                    assert_eq!(probe(dev, "LABEL")?, "PORTABLE");
                    size = next;
                }
                file.write_all_at(&[1], 11 * 512)?;
                assert!(plan(&file, size, 64 * MIB).is_err());
            }
            Ok(())
        })();
        fs::remove_file(&path)?;
        result
    }
}
