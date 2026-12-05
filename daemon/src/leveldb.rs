//! Minimal read-only LevelDB reader (tables + write-ahead log), enough to read the
//! Chromium localStorage of another app without opening it with a real LevelDB engine
//! (which would take the LOCK file and could write). No dependencies: the on-disk format
//! is small (snappy blocks, prefix-compressed entries, 32 KiB log blocks).
//!
//! The reader works on a private copy of the directory (see `snapshot_dir`), so the
//! source profile is never opened for writing and never locked.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

/// Copy `src` into `dst`, incrementally: a file is copied only when it is new or its size or
/// mtime changed (table files are immutable, so after the first run only the log and the
/// manifest move). Files that vanished from `src` are removed from `dst`. LOCK is skipped.
pub fn snapshot_dir(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    let mut keep: Vec<std::ffi::OsString> = Vec::new();
    for e in fs::read_dir(src)?.flatten() {
        let name = e.file_name();
        if name == "LOCK" {
            continue;
        }
        let Ok(md) = e.metadata() else { continue };
        if !md.is_file() {
            continue;
        }
        keep.push(name.clone());
        let target = dst.join(&name);
        let fresh = fs::metadata(&target)
            .map(|t| t.len() == md.len() && t.modified().ok() == md.modified().ok())
            .unwrap_or(false);
        if !fresh {
            // copy + stamp the source mtime so the next call can tell it is unchanged
            if fs::copy(e.path(), &target).is_ok() {
                if let Ok(m) = md.modified() {
                    if let Ok(f) = fs::OpenOptions::new().write(true).open(&target) {
                        let _ = f.set_modified(m);
                    }
                }
            }
        }
    }
    for e in fs::read_dir(dst)?.flatten() {
        if !keep.contains(&e.file_name()) {
            let _ = fs::remove_file(e.path());
        }
    }
    Ok(())
}

/// Cheap change signature of a directory (names, sizes, mtimes in ms).
pub fn dir_signature(dir: &Path) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut items: Vec<(String, u64, u128)> = Vec::new();
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            if let Ok(md) = e.metadata() {
                let ms = md
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_millis())
                    .unwrap_or(0);
                items.push((e.file_name().to_string_lossy().into_owned(), md.len(), ms));
            }
        }
    }
    items.sort();
    let mut h = std::collections::hash_map::DefaultHasher::new();
    items.hash(&mut h);
    h.finish()
}

fn varint(b: &[u8], mut i: usize) -> Option<(u64, usize)> {
    let mut n = 0u64;
    let mut sh = 0u32;
    loop {
        let c = *b.get(i)?;
        i += 1;
        n |= ((c & 0x7f) as u64).checked_shl(sh)?;
        sh += 7;
        if c < 0x80 {
            return Some((n, i));
        }
        if sh > 63 {
            return None;
        }
    }
}

fn snappy(b: &[u8]) -> Option<Vec<u8>> {
    let (total, mut i) = varint(b, 0)?;
    let mut out: Vec<u8> = Vec::with_capacity(total as usize);
    while i < b.len() {
        let t = b[i];
        i += 1;
        let kind = t & 3;
        if kind == 0 {
            let mut l = (t >> 2) as usize;
            if l >= 60 {
                let nb = l - 59;
                let mut v = 0usize;
                for k in 0..nb {
                    v |= (*b.get(i + k)? as usize) << (8 * k);
                }
                i += nb;
                l = v;
            }
            l += 1;
            out.extend_from_slice(b.get(i..i + l)?);
            i += l;
        } else {
            let (l, off) = match kind {
                1 => {
                    let l = (((t >> 2) & 7) as usize) + 4;
                    let o = (((t >> 5) as usize) << 8) | *b.get(i)? as usize;
                    i += 1;
                    (l, o)
                }
                2 => {
                    let l = ((t >> 2) as usize) + 1;
                    let o = u16::from_le_bytes([*b.get(i)?, *b.get(i + 1)?]) as usize;
                    i += 2;
                    (l, o)
                }
                _ => {
                    let l = ((t >> 2) as usize) + 1;
                    let o = u32::from_le_bytes([
                        *b.get(i)?,
                        *b.get(i + 1)?,
                        *b.get(i + 2)?,
                        *b.get(i + 3)?,
                    ]) as usize;
                    i += 4;
                    (l, o)
                }
            };
            if off == 0 || off > out.len() {
                return None;
            }
            for _ in 0..l {
                let c = out[out.len() - off];
                out.push(c);
            }
        }
    }
    Some(out)
}

fn read_block(d: &[u8], off: usize, size: usize) -> Option<Vec<u8>> {
    let raw = d.get(off..off + size)?;
    let t = *d.get(off + size)?;
    if t == 1 {
        snappy(raw)
    } else {
        Some(raw.to_vec())
    }
}

/// Entries of one block as (key, value), undoing the prefix compression.
fn block_entries(b: &[u8]) -> Option<Vec<(Vec<u8>, Vec<u8>)>> {
    if b.len() < 4 {
        return None;
    }
    let nr = u32::from_le_bytes(b[b.len() - 4..].try_into().ok()?) as usize;
    let end = b.len().checked_sub(4 + 4 * nr)?;
    let mut i = 0;
    let mut key: Vec<u8> = Vec::new();
    let mut out = Vec::new();
    while i < end {
        let (shared, j) = varint(b, i)?;
        let (non_shared, j) = varint(b, j)?;
        let (vlen, j) = varint(b, j)?;
        key.truncate(shared as usize);
        key.extend_from_slice(b.get(j..j + non_shared as usize)?);
        let vstart = j + non_shared as usize;
        let val = b.get(vstart..vstart + vlen as usize)?.to_vec();
        i = vstart + vlen as usize;
        out.push((key.clone(), val));
    }
    Some(out)
}

/// A decoded internal record: user key, sequence number, is_put, value.
pub struct Rec {
    pub key: Vec<u8>,
    pub seq: u64,
    pub put: bool,
    pub value: Vec<u8>,
}

fn read_table(path: &Path, want: &dyn Fn(&[u8]) -> bool, out: &mut Vec<Rec>) -> Option<()> {
    let d = fs::read(path).ok()?;
    if d.len() < 48 {
        return None;
    }
    let ft = &d[d.len() - 48..];
    let (_, p) = varint(ft, 0)?;
    let (_, p) = varint(ft, p)?;
    let (io, p) = varint(ft, p)?;
    let (isz, _) = varint(ft, p)?;
    let index = block_entries(&read_block(&d, io as usize, isz as usize)?)?;
    for (_, handle) in index {
        let (off, p) = varint(&handle, 0)?;
        let (sz, _) = varint(&handle, p)?;
        let Some(blk) = read_block(&d, off as usize, sz as usize) else { continue };
        let Some(entries) = block_entries(&blk) else { continue };
        for (k, v) in entries {
            if k.len() < 8 {
                continue;
            }
            let (uk, tail) = k.split_at(k.len() - 8);
            if !want(uk) {
                continue;
            }
            let tag = u64::from_le_bytes(tail.try_into().ok()?);
            out.push(Rec { key: uk.to_vec(), seq: tag >> 8, put: tag & 0xff == 1, value: v });
        }
    }
    Some(())
}

fn read_log(path: &Path, want: &dyn Fn(&[u8]) -> bool, out: &mut Vec<Rec>) -> Option<()> {
    const BLOCK: usize = 32768;
    let d = fs::read(path).ok()?;
    let mut pos = 0usize;
    let mut frag: Vec<u8> = Vec::new();
    let mut batches: Vec<Vec<u8>> = Vec::new();
    while pos + 7 <= d.len() {
        let in_block = BLOCK - (pos % BLOCK);
        if in_block < 7 {
            pos += in_block;
            continue;
        }
        let len = u16::from_le_bytes([d[pos + 4], d[pos + 5]]) as usize;
        let typ = d[pos + 6];
        let start = pos + 7;
        if typ == 0 && len == 0 {
            pos += in_block; // zero padding to the end of the block
            continue;
        }
        let Some(payload) = d.get(start..start + len) else { break };
        match typ {
            1 => batches.push(payload.to_vec()),
            2 => {
                frag.clear();
                frag.extend_from_slice(payload);
            }
            3 => frag.extend_from_slice(payload),
            4 => {
                frag.extend_from_slice(payload);
                batches.push(std::mem::take(&mut frag));
            }
            _ => {}
        }
        pos = start + len;
    }
    for b in batches {
        if b.len() < 12 {
            continue;
        }
        let mut seq = u64::from_le_bytes(b[0..8].try_into().ok()?);
        let count = u32::from_le_bytes(b[8..12].try_into().ok()?);
        let mut i = 12;
        for _ in 0..count {
            let Some(&t) = b.get(i) else { break };
            i += 1;
            let Some((kl, j)) = varint(&b, i) else { break };
            let Some(key) = b.get(j..j + kl as usize) else { break };
            i = j + kl as usize;
            let mut value = Vec::new();
            if t == 1 {
                let Some((vl, j)) = varint(&b, i) else { break };
                let Some(v) = b.get(j..j + vl as usize) else { break };
                value = v.to_vec();
                i = j + vl as usize;
            }
            if want(key) {
                out.push(Rec { key: key.to_vec(), seq, put: t == 1, value });
            }
            seq += 1;
        }
    }
    Some(())
}

/// Newest live value per user key (deletions drop the key) for keys accepted by `want`.
pub fn read_latest(dir: &Path, want: &dyn Fn(&[u8]) -> bool) -> HashMap<Vec<u8>, Vec<u8>> {
    let mut recs: Vec<Rec> = Vec::new();
    let mut files: Vec<PathBuf> = fs::read_dir(dir)
        .map(|rd| rd.flatten().map(|e| e.path()).collect())
        .unwrap_or_default();
    files.sort();
    for f in files {
        match f.extension().and_then(|e| e.to_str()) {
            Some("ldb") | Some("sst") => {
                let _ = read_table(&f, want, &mut recs);
            }
            Some("log") => {
                let _ = read_log(&f, want, &mut recs);
            }
            _ => {}
        }
    }
    let mut best: HashMap<Vec<u8>, Rec> = HashMap::new();
    for r in recs {
        match best.get(&r.key) {
            Some(b) if b.seq >= r.seq => {}
            _ => {
                best.insert(r.key.clone(), r);
            }
        }
    }
    best.into_iter().filter(|(_, r)| r.put).map(|(k, r)| (k, r.value)).collect()
}

/// Decode a Chromium localStorage value: first byte 0 = UTF-16LE, 1 = Latin-1.
pub fn local_storage_string(v: &[u8]) -> Option<String> {
    let (&tag, rest) = v.split_first()?;
    match tag {
        0 => {
            let u: Vec<u16> = rest.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
            String::from_utf16(&u).ok()
        }
        1 => Some(rest.iter().map(|&b| b as char).collect()),
        _ => None,
    }
}
