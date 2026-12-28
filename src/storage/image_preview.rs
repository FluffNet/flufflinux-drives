//! Read-only, best-effort layout inspection. Never attach or mount the image.
//! Applying an image still verifies the complete stream and the target separately.
use super::*;
use std::{
    io::{BufRead, BufReader, Read, Seek, Write},
    os::{fd::FromRawFd, unix::fs::FileExt},
    process::{Command, Stdio},
};

const HEADER: u64 = 256 * 1024;
const MAX_PARTS: usize = 128;

pub(super) fn memory_file() -> Option<File> {
    // SAFETY: the name is NUL-terminated and a successful call returns an owned fd.
    let fd = unsafe { libc::memfd_create(c"drives-preview".as_ptr(), libc::MFD_CLOEXEC) };
    (fd >= 0).then(|| unsafe { File::from_raw_fd(fd) })
}

pub(super) fn probe(command: &mut Command, file: &File) -> Option<Json> {
    let result = command
        .arg("/proc/self/fd/0")
        .stdin(file.try_clone().ok()?)
        .env("LC_ALL", "C.UTF-8")
        .output()
        .ok()?;
    if !result.status.success() {
        return None;
    }
    serde_json::from_slice(&result.stdout).ok()
}

struct Block {
    stream: u64,
    packed: u64,
    start: u64,
    len: u64,
}

// XZ blocks are independently decodable. Keep a sparse in-memory view with
// just the metadata we need, even when a filesystem starts terabytes in.
struct Samples<'a> {
    source: &'a File,
    sparse: File,
    blocks: Vec<Block>,
    budget: u64,
}

impl<'a> Samples<'a> {
    fn new(source: &'a File, size: u64) -> Option<Self> {
        let sparse = memory_file()?;
        sparse.set_len(size).ok()?;
        let mut input = source.try_clone().ok()?;
        input.rewind().ok()?;
        let mut child = transfer::xz()
            .args(["--robot", "--list", "--verbose", "--", "/proc/self/fd/0"])
            .stdin(input)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        // Stream the index instead of keeping verbose tool output in memory.
        let blocks = Self::index(BufReader::new(child.stdout.take()?));
        if !child.wait().ok()?.success() {
            return None;
        }
        Some(Self {
            source,
            sparse,
            blocks: blocks?,
            budget: 64 * MIB,
        })
    }

    fn index(mut input: impl BufRead) -> Option<Vec<Block>> {
        let mut blocks = Vec::new();
        let mut stream = 0;
        let mut line = String::new();
        loop {
            line.clear();
            if input.read_line(&mut line).ok()? == 0 {
                break;
            }
            if line.starts_with("stream\t") {
                stream = line.split('\t').nth(3)?.parse().ok()?;
            }
            if !line.starts_with("block\t") {
                continue;
            }
            if blocks.len() >= 1_048_576 {
                return None;
            }
            let mut fields = line.split('\t').skip(4);
            let packed = fields.next()?.parse().ok()?;
            let start = fields.next()?.parse().ok()?;
            let len = fields.nth(1)?.parse().ok()?;
            blocks.push(Block {
                stream,
                packed,
                start,
                len,
            });
        }
        Some(blocks)
    }

    fn sample(&mut self, offset: u64, len: u64) -> Option<()> {
        let index = self
            .blocks
            .partition_point(|b| b.start <= offset)
            .checked_sub(1)?;
        let block = self.blocks.get(index)?;
        let skip = offset.checked_sub(block.start)?;
        if skip >= block.len {
            return None;
        }
        let need = skip.checked_add(len.min(HEADER))?;
        if need > 16 * MIB || need > self.budget {
            return None;
        }
        self.budget -= need;
        let mut input = memory_file()?;
        let mut header = [0; 12];
        self.source.read_exact_at(&mut header, block.stream).ok()?;
        input.write_all(&header).ok()?;
        let mut source = self.source.try_clone().ok()?;
        source.seek(std::io::SeekFrom::Start(block.packed)).ok()?;
        // A small allowance covers incompressible data and block framing.
        std::io::copy(&mut source.take(need + HEADER), &mut input).ok()?;
        input.rewind().ok()?;
        let mut decoder = transfer::xz()
            .args(["-dc", "--threads=1", "--memlimit-decompress=128MiB"])
            .stdin(input)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        // Only consume this prefix. It intentionally omits the archive trailer.
        let mut data = vec![0; need as usize];
        let read = decoder.stdout.take()?.read_exact(&mut data);
        let _ = decoder.kill();
        decoder.wait().ok()?;
        read.ok()?;
        self.sparse
            .write_all_at(&data[skip as usize..], offset)
            .ok()
    }
}

fn filesystem(file: &File, offset: u64, size: u64) -> Option<Json> {
    let result = probe(
        Command::new("/usr/bin/blkid").args([
            "-p",
            "-o",
            "json",
            "-O",
            &offset.to_string(),
            "-S",
            &size.to_string(),
        ]),
        file,
    )?;
    let info = &result["blkid"][0];
    let kind = info["type"].as_str()?;
    Some(
        json!({"fs":kind,"label":s(info,"label"),"version":s(info,"version"),
        "encrypted":kind=="crypto_LUKS"}),
    )
}

pub(super) fn inspect(
    file: &File,
    compressed: bool,
    size: u64,
    capacity: u64,
    sector: u64,
) -> Option<Vec<Json>> {
    let mut samples = if compressed {
        let mut samples = Samples::new(file, size)?;
        samples.sample(0, size)?;
        Some(samples)
    } else {
        None
    };
    let source = samples
        .as_ref()
        .map_or(file, |s| &s.sparse)
        .try_clone()
        .ok()?;
    let table = probe(
        Command::new("/usr/bin/sfdisk").args(["--json", "--sector-size", &sector.to_string()]),
        &source,
    );
    let whole = filesystem(&source, 0, size);
    let mut parts = Vec::new();
    let label = if let Some(data) = table {
        let pt = &data["partitiontable"];
        let label = s(pt, "label");
        if !matches!(label, "gpt" | "dos")
            || n(pt, "sectorsize") != sector
            || s(pt, "unit") != "sectors"
        {
            return None;
        }
        let entries = pt["partitions"].as_array()?;
        if entries.len() > MAX_PARTS {
            return None;
        }
        let mut end = 0;
        let mut sorted: Vec<_> = entries.iter().collect();
        sorted.sort_by_key(|v| n(v, "start"));
        for (i, p) in sorted.into_iter().enumerate() {
            let offset = n(p, "start").checked_mul(sector)?;
            let len = n(p, "size").checked_mul(sector)?;
            if offset < end || len == 0 || offset.checked_add(len)? > size {
                return None;
            }
            end = offset + len;
            let iso = i == 0 && whole.as_ref().is_some_and(|f| s(f, "fs") == "iso9660");
            let mut part = if iso {
                whole.clone()
            } else {
                if let Some(samples) = samples.as_mut() {
                    let _ = samples.sample(offset, len);
                }
                filesystem(&source, offset, len)
            }
            .unwrap_or_else(|| json!({}));
            part["id"] = json!(format!("image-{i}"));
            part["size"] = json!(len);
            part["offset"] = json!(offset);
            part["name"] = json!(s(p, "name"));
            parts.push(part);
        }
        label.to_owned()
    } else {
        // Some bootable ISOs and filesystem images have no partition table.
        let mut part = whole?;
        part["size"] = json!(size);
        part["id"] = json!("image-0");
        part["offset"] = json!(0);
        part["key"] = json!("image-0");
        return Some(vec![part]);
    };
    let layout = inventory::layout(parts, capacity, &label, "image", true);
    (!layout.is_empty()).then_some(layout)
}
