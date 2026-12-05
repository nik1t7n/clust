//! The vector store: append-only files, one in-memory copy, exact cosine scan.
//!
//! Layout under `<dir>/CURRENT` (generation number) and `<dir>/g<N>/`:
//! - `vectors.bin`: header (magic, format version, dims) then fixed rows of
//!   `f32 scale` + `DIMS x i8`. Row i is at `HDR + i * ROW`.
//! - `vectors.meta`: header line, then one JSON line per row (`h` = text hash, `m` = DocMeta).
//! - `removed.log`: u32 LE row numbers of removed rows.
//!
//! Crash safety: rows are appended to `vectors.bin` first, then their meta lines. On load the
//! row count is the smaller of the complete rows and the complete, parseable meta lines; both
//! files are cut to it, so a torn tail on either file is dropped. Compaction writes a whole new
//! generation, flips `CURRENT` with an atomic rename and deletes the old one.
//!
//! Search is cosine over int8 rows: `dot(query_f32, row_i8) / ||row_i8[..dims]||`. The per-row
//! scale cancels in a cosine, so it is kept only for exact dequantization. Searching fewer dims
//! than stored uses the row prefix with its own norm (Matryoshka truncation, renormalized).

use std::cmp::Ordering;
use std::collections::{BinaryHeap, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use super::super::types::{DocMeta, Filter};
use super::client::STORE_DIMS;

pub const DIMS: usize = STORE_DIMS;
const MAGIC: &[u8; 8] = b"CLSTVEC\0";
const FORMAT: u32 = 1;
const HDR: usize = 16;
const ROW: usize = 4 + DIMS;
/// Compact when this share of rows is dead and there are at least `COMPACT_MIN_DEAD` of them.
const COMPACT_RATIO: usize = 4;
const COMPACT_MIN_DEAD: usize = 500;

pub struct Store {
    root: PathBuf,
    gen: u64,
    bin: File,
    meta: File,
    removed: File,
    /// Header + all rows, exactly as on disk.
    data: Vec<u8>,
    metas: Vec<DocMeta>,
    hashes: Vec<u64>,
    alive: Vec<bool>,
    /// 1 / norm of the first `sdims` int8 values of each row.
    inv_norm: Vec<f32>,
    sdims: usize,
    key_row: HashMap<String, u32>,
    by_session: HashMap<String, Vec<u32>>,
    dead: usize,
}

fn header() -> Vec<u8> {
    let mut h = Vec::with_capacity(HDR);
    h.extend_from_slice(MAGIC);
    h.extend_from_slice(&FORMAT.to_le_bytes());
    h.extend_from_slice(&(DIMS as u32).to_le_bytes());
    h
}

fn meta_header() -> String {
    format!("{{\"format\":{FORMAT},\"dims\":{DIMS}}}\n")
}

fn open_append(p: &Path) -> io::Result<File> {
    OpenOptions::new().create(true).append(true).read(true).open(p)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut f = File::create(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    fs::rename(tmp, path)
}

/// Per-row scale and int8 values.
pub fn quantize(v: &[f32]) -> (f32, Vec<i8>) {
    let max = v.iter().fold(0f32, |m, x| m.max(x.abs()));
    if max == 0.0 {
        return (0.0, vec![0; v.len()]);
    }
    let scale = max / 127.0;
    (scale, v.iter().map(|x| (x / scale).round().clamp(-127.0, 127.0) as i8).collect())
}

pub fn text_hash(s: &str) -> u64 {
    // FNV-1a 64, stable across runs and versions (the hash is persisted).
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.as_bytes() {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h ^ (s.len() as u64).wrapping_mul(0x9E3779B97F4A7C15)
}

#[inline]
fn dot(q: &[f32], r: &[u8]) -> f32 {
    const L: usize = 16;
    let mut acc = [0f32; L];
    let mut qc = q.chunks_exact(L);
    let mut rc = r.chunks_exact(L);
    for (a, b) in (&mut qc).zip(&mut rc) {
        for l in 0..L {
            acc[l] += a[l] * (b[l] as i8 as f32);
        }
    }
    let mut s: f32 = acc.iter().sum();
    for (a, b) in qc.remainder().iter().zip(rc.remainder()) {
        s += a * (*b as i8 as f32);
    }
    s
}

struct Cand(f32, u32);
impl PartialEq for Cand {
    fn eq(&self, o: &Self) -> bool {
        self.0.total_cmp(&o.0) == Ordering::Equal
    }
}
impl Eq for Cand {}
impl PartialOrd for Cand {
    fn partial_cmp(&self, o: &Self) -> Option<Ordering> {
        Some(self.cmp(o))
    }
}
impl Ord for Cand {
    // reversed: the heap's top is the worst of the best k
    fn cmp(&self, o: &Self) -> Ordering {
        o.0.total_cmp(&self.0)
    }
}

impl Store {
    pub fn open(root: &Path, sdims: usize) -> anyhow::Result<Store> {
        fs::create_dir_all(root)?;
        let gen = fs::read_to_string(root.join("CURRENT"))
            .ok()
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(0);
        // stale generations (an interrupted compaction)
        if let Ok(rd) = fs::read_dir(root) {
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().to_string();
                if name.starts_with('g') && name != format!("g{gen}") && name[1..].parse::<u64>().is_ok() {
                    let _ = fs::remove_dir_all(e.path());
                }
            }
        }
        let dir = root.join(format!("g{gen}"));
        fs::create_dir_all(&dir)?;
        let (bin_p, meta_p, rem_p) = (dir.join("vectors.bin"), dir.join("vectors.meta"), dir.join("removed.log"));

        let mut data = fs::read(&bin_p).unwrap_or_default();
        let mut meta_raw = fs::read(&meta_p).unwrap_or_default();
        let good_hdr = data.len() >= HDR && data[..HDR] == header()[..];
        let hdr_line = meta_header();
        let good_meta_hdr = meta_raw.starts_with(hdr_line.as_bytes());
        if !good_hdr || !good_meta_hdr {
            // missing or another format: the index is a cache, start empty
            data = header();
            meta_raw = hdr_line.clone().into_bytes();
            fs::write(&bin_p, &data)?;
            fs::write(&meta_p, &meta_raw)?;
            fs::write(&rem_p, b"")?;
        }

        // meta lines: complete and parseable ones only
        let mut metas = Vec::new();
        let mut hashes = Vec::new();
        let mut pos = hdr_line.len();
        let mut good_len = pos;
        while let Some(nl) = meta_raw[pos..].iter().position(|&b| b == b'\n') {
            let line = &meta_raw[pos..pos + nl];
            #[derive(serde::Deserialize)]
            struct Line {
                h: u64,
                m: DocMeta,
            }
            match serde_json::from_slice::<Line>(line) {
                Ok(l) => {
                    metas.push(l.m);
                    hashes.push(l.h);
                }
                Err(_) => break,
            }
            pos += nl + 1;
            good_len = pos;
        }
        let nbin = (data.len() - HDR) / ROW;
        let n = nbin.min(metas.len());
        metas.truncate(n);
        hashes.truncate(n);
        data.truncate(HDR + n * ROW);
        let _ = good_len;
        // cut the meta file to exactly n lines
        let mut cut = hdr_line.len();
        for _ in 0..n {
            let nl = meta_raw[cut..].iter().position(|&b| b == b'\n').unwrap();
            cut += nl + 1;
        }
        for (p, len) in [(&bin_p, data.len()), (&meta_p, cut)] {
            let f = OpenOptions::new().write(true).open(p)?;
            if f.metadata()?.len() != len as u64 {
                f.set_len(len as u64)?;
            }
        }
        let mut alive = vec![true; n];
        let rem_raw = fs::read(&rem_p).unwrap_or_default();
        let rem_good = rem_raw.len() / 4 * 4;
        for c in rem_raw[..rem_good].chunks_exact(4) {
            let i = u32::from_le_bytes([c[0], c[1], c[2], c[3]]) as usize;
            if i < n {
                alive[i] = false;
            }
        }
        if rem_good != rem_raw.len() {
            OpenOptions::new().write(true).open(&rem_p)?.set_len(rem_good as u64)?;
        }
        let mut s = Store {
            root: root.to_path_buf(),
            gen,
            bin: open_append(&bin_p)?,
            meta: open_append(&meta_p)?,
            removed: open_append(&rem_p)?,
            data,
            metas,
            hashes,
            alive,
            inv_norm: Vec::new(),
            sdims: sdims.clamp(8, DIMS),
            key_row: HashMap::new(),
            by_session: HashMap::new(),
            dead: 0,
        };
        s.reindex();
        Ok(s)
    }

    /// Rebuilds every derived structure from data, metas and the alive flags.
    fn reindex(&mut self) {
        let n = self.metas.len();
        self.key_row.clear();
        self.by_session.clear();
        for i in 0..n {
            if !self.alive[i] {
                continue;
            }
            let k = self.metas[i].key();
            if let Some(old) = self.key_row.insert(k, i as u32) {
                // two live rows for one key (crash between append and tombstone): the later wins
                self.alive[old as usize] = false;
            }
        }
        for i in 0..n {
            if self.alive[i] {
                self.by_session.entry(self.metas[i].session_id.clone()).or_default().push(i as u32);
            }
        }
        self.dead = self.alive.iter().filter(|a| !**a).count();
        self.inv_norm = (0..n).map(|i| self.compute_inv_norm(i)).collect();
    }

    fn row_vals(&self, i: usize) -> &[u8] {
        let o = HDR + i * ROW + 4;
        &self.data[o..o + DIMS]
    }

    fn compute_inv_norm(&self, i: usize) -> f32 {
        let ss: i64 = self.row_vals(i)[..self.sdims].iter().map(|&b| (b as i8 as i64) * (b as i8 as i64)).sum();
        if ss == 0 {
            0.0
        } else {
            1.0 / (ss as f32).sqrt()
        }
    }

    pub fn dims(&self) -> usize {
        self.sdims
    }
    pub fn live(&self) -> usize {
        self.metas.len() - self.dead
    }
    pub fn rows(&self) -> usize {
        self.metas.len()
    }
    pub fn dead(&self) -> usize {
        self.dead
    }
    pub fn bytes_in_memory(&self) -> usize {
        self.data.len()
    }
    /// Whether the key is stored with this exact text hash.
    pub fn has(&self, key: &str, hash: u64) -> bool {
        self.key_row.get(key).map_or(false, |&r| self.hashes[r as usize] == hash)
    }
    pub fn meta(&self, row: u32) -> &DocMeta {
        &self.metas[row as usize]
    }
    pub fn needs_compaction(&self) -> bool {
        self.dead >= COMPACT_MIN_DEAD && self.dead * COMPACT_RATIO >= self.metas.len()
    }
    /// The stored int8 row dequantized (for tests and measurements).
    pub fn vector(&self, row: u32) -> Vec<f32> {
        let o = HDR + row as usize * ROW;
        let scale = f32::from_le_bytes(self.data[o..o + 4].try_into().unwrap());
        self.row_vals(row as usize).iter().map(|&b| b as i8 as f32 * scale).collect()
    }

    /// Appends rows (meta, text hash, f32 vector). A key already stored is replaced.
    pub fn append(&mut self, items: Vec<(DocMeta, u64, Vec<f32>)>) -> io::Result<()> {
        if items.is_empty() {
            return Ok(());
        }
        let (bin_len, meta_len) = (self.bin.metadata()?.len(), self.meta.metadata()?.len());
        let mut bin_buf = Vec::with_capacity(items.len() * ROW);
        let mut meta_buf = Vec::new();
        for (m, h, v) in &items {
            debug_assert_eq!(v.len(), DIMS);
            let (scale, q) = quantize(v);
            bin_buf.extend_from_slice(&scale.to_le_bytes());
            bin_buf.extend(q.iter().map(|&x| x as u8));
            serde_json::to_writer(&mut meta_buf, &serde_json::json!({"h": h, "m": m}))?;
            meta_buf.push(b'\n');
        }
        let res = self.bin.write_all(&bin_buf).and_then(|_| self.meta.write_all(&meta_buf));
        if let Err(e) = res {
            let _ = self.bin.set_len(bin_len);
            let _ = self.meta.set_len(meta_len);
            return Err(e);
        }
        let mut tomb = Vec::new();
        for (idx, (m, h, _)) in items.into_iter().enumerate() {
            let row = self.metas.len() as u32;
            let key = m.key();
            if let Some(old) = self.key_row.insert(key, row) {
                self.kill(old);
                tomb.extend_from_slice(&old.to_le_bytes());
            }
            self.by_session.entry(m.session_id.clone()).or_default().push(row);
            self.metas.push(m);
            self.hashes.push(h);
            self.alive.push(true);
            let o = idx * ROW;
            self.data.extend_from_slice(&bin_buf[o..o + ROW]);
            let inv = self.compute_inv_norm(row as usize);
            self.inv_norm.push(inv);
        }
        if !tomb.is_empty() {
            self.removed.write_all(&tomb)?;
        }
        Ok(())
    }

    fn kill(&mut self, row: u32) {
        if self.alive[row as usize] {
            self.alive[row as usize] = false;
            self.dead += 1;
            let sid = &self.metas[row as usize].session_id;
            if let Some(v) = self.by_session.get_mut(sid) {
                v.retain(|&r| r != row);
            }
        }
    }

    /// Removes every row of a session; returns how many.
    pub fn remove_session(&mut self, sid: &str) -> usize {
        let rows = self.by_session.remove(sid).unwrap_or_default();
        let mut tomb = Vec::with_capacity(rows.len() * 4);
        for &r in &rows {
            if self.alive[r as usize] {
                self.alive[r as usize] = false;
                self.dead += 1;
                let k = self.metas[r as usize].key();
                if self.key_row.get(&k) == Some(&r) {
                    self.key_row.remove(&k);
                }
                tomb.extend_from_slice(&r.to_le_bytes());
            }
        }
        let _ = self.removed.write_all(&tomb);
        rows.len()
    }

    /// Rewrites the store without dead rows as a new generation.
    pub fn compact(&mut self) -> anyhow::Result<()> {
        let keep: Vec<usize> = (0..self.metas.len()).filter(|&i| self.alive[i]).collect();
        let mut data = header();
        data.reserve(keep.len() * ROW);
        let mut meta_buf = meta_header().into_bytes();
        for &i in &keep {
            let o = HDR + i * ROW;
            data.extend_from_slice(&self.data[o..o + ROW]);
            serde_json::to_writer(&mut meta_buf, &serde_json::json!({"h": self.hashes[i], "m": self.metas[i]}))?;
            meta_buf.push(b'\n');
        }
        let new_gen = self.gen + 1;
        let dir = self.root.join(format!("g{new_gen}"));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        for (name, bytes) in [("vectors.bin", &data[..]), ("vectors.meta", &meta_buf[..]), ("removed.log", &[][..])] {
            let mut f = File::create(dir.join(name))?;
            f.write_all(bytes)?;
            f.sync_all()?;
        }
        write_atomic(&self.root.join("CURRENT"), format!("{new_gen}\n").as_bytes())?;
        let old = self.root.join(format!("g{}", self.gen));
        self.bin = open_append(&dir.join("vectors.bin"))?;
        self.meta = open_append(&dir.join("vectors.meta"))?;
        self.removed = open_append(&dir.join("removed.log"))?;
        self.gen = new_gen;
        self.metas = keep.iter().map(|&i| self.metas[i].clone()).collect();
        self.hashes = keep.iter().map(|&i| self.hashes[i]).collect();
        self.alive = vec![true; keep.len()];
        self.data = data;
        self.reindex();
        let _ = fs::remove_dir_all(old);
        Ok(())
    }

    /// The query must be `dims()` long and unit length. Returns (row, cosine) best first.
    pub fn search(
        &self,
        q: &[f32],
        filter: &Filter,
        extra_ok: &(dyn Fn(&DocMeta) -> bool + Send + Sync),
        k: usize,
    ) -> Vec<(u32, f32)> {
        let n = self.metas.len();
        if k == 0 || n == 0 {
            return Vec::new();
        }
        let threads = if n < 20_000 {
            1
        } else {
            std::thread::available_parallelism().map_or(4, |p| p.get()).min(8)
        };
        let per = n.div_ceil(threads);
        let mut heaps: Vec<BinaryHeap<Cand>> = Vec::new();
        if threads == 1 {
            heaps.push(self.scan(0, n, q, filter, extra_ok, k));
        } else {
            std::thread::scope(|sc| {
                let hs: Vec<_> = (0..threads)
                    .map(|t| {
                        let (lo, hi) = (t * per, ((t + 1) * per).min(n));
                        sc.spawn(move || self.scan(lo, hi, q, filter, extra_ok, k))
                    })
                    .collect();
                for h in hs {
                    heaps.push(h.join().expect("scan thread"));
                }
            });
        }
        let mut all: Vec<Cand> = heaps.into_iter().flat_map(|h| h.into_vec()).collect();
        all.sort_by(|a, b| b.0.total_cmp(&a.0));
        all.truncate(k);
        all.into_iter().map(|c| (c.1, c.0)).collect()
    }

    fn scan(
        &self,
        lo: usize,
        hi: usize,
        q: &[f32],
        filter: &Filter,
        extra_ok: &(dyn Fn(&DocMeta) -> bool + Send + Sync),
        k: usize,
    ) -> BinaryHeap<Cand> {
        let sd = self.sdims;
        let mut heap = BinaryHeap::with_capacity(k + 1);
        for i in lo..hi {
            if !self.alive[i] {
                continue;
            }
            let m = &self.metas[i];
            if !filter.accepts(m) || !extra_ok(m) {
                continue;
            }
            let o = HDR + i * ROW + 4;
            let s = dot(q, &self.data[o..o + sd]) * self.inv_norm[i];
            if heap.len() < k {
                heap.push(Cand(s, i as u32));
            } else if s > heap.peek().map_or(f32::MIN, |c| c.0) {
                heap.pop();
                heap.push(Cand(s, i as u32));
            }
        }
        heap
    }
}

/// The first `dims` values, renormalized to unit length.
pub fn truncate_normalize(v: &[f32], dims: usize) -> Vec<f32> {
    let t = &v[..dims.min(v.len())];
    let norm = t.iter().map(|x| x * x).sum::<f32>().sqrt();
    if norm == 0.0 {
        return t.to_vec();
    }
    t.iter().map(|x| x / norm).collect()
}

#[cfg(test)]
pub(super) mod tests {
    use super::super::redact::tests::Rng;
    use super::*;
    use crate::search::types::Role;

    pub fn meta(sid: &str, uuid: &str, chunk: u32, role: Role, ts: i64) -> DocMeta {
        DocMeta {
            agent: Default::default(),
            session_id: sid.into(),
            project_id: format!("p-{}", sid.len() % 3),
            message_uuid: uuid.into(),
            role,
            ts_ms: ts,
            subagent: false,
            chunk,
        }
    }

    pub fn rand_vec(r: &mut Rng) -> Vec<f32> {
        let v: Vec<f32> = (0..DIMS).map(|_| (r.next() % 20001) as f32 / 10000.0 - 1.0).collect();
        truncate_normalize(&v, DIMS)
    }

    fn tmp(name: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("clust-store-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        p
    }

    fn exact_cos(a: &[f32], b: &[f32]) -> f32 {
        let d: f32 = a.iter().zip(b).map(|(x, y)| x * y).sum();
        let na = a.iter().map(|x| x * x).sum::<f32>().sqrt();
        let nb = b.iter().map(|x| x * x).sum::<f32>().sqrt();
        d / (na * nb)
    }

    fn any(_: &DocMeta) -> bool {
        true
    }

    #[test]
    fn append_search_reload() {
        let dir = tmp("basic");
        let mut r = Rng(1);
        let vs: Vec<Vec<f32>> = (0..50).map(|_| rand_vec(&mut r)).collect();
        {
            let mut s = Store::open(&dir, 1024).unwrap();
            let items = vs
                .iter()
                .enumerate()
                .map(|(i, v)| (meta(&format!("s{}", i % 5), &format!("m{i}"), 0, Role::User, i as i64), i as u64, v.clone()))
                .collect();
            s.append(items).unwrap();
            let hits = s.search(&vs[7], &Filter::default(), &any, 3);
            assert_eq!(s.meta(hits[0].0).message_uuid, "m7");
            assert!((hits[0].1 - 1.0).abs() < 0.01);
        }
        let s = Store::open(&dir, 1024).unwrap();
        assert_eq!(s.live(), 50);
        let hits = s.search(&vs[7], &Filter::default(), &any, 3);
        assert_eq!(s.meta(hits[0].0).message_uuid, "m7");
        assert!(s.has("s2/m7/0", 7) && !s.has("s2/m7/0", 8));
        let c = exact_cos(&s.vector(hits[0].0), &vs[7]);
        assert!(c > 0.999);
    }

    #[test]
    fn replace_same_key_and_remove_session() {
        let dir = tmp("replace");
        let mut r = Rng(2);
        let mut s = Store::open(&dir, 1024).unwrap();
        let (a, b) = (rand_vec(&mut r), rand_vec(&mut r));
        s.append(vec![(meta("s1", "m1", 0, Role::User, 1), 1, a.clone())]).unwrap();
        s.append(vec![(meta("s1", "m1", 0, Role::User, 1), 2, b.clone())]).unwrap();
        s.append(vec![(meta("s2", "m2", 0, Role::User, 1), 3, a.clone())]).unwrap();
        assert_eq!((s.live(), s.dead(), s.rows()), (2, 1, 3));
        assert!(s.has("s1/m1/0", 2) && !s.has("s1/m1/0", 1));
        assert_eq!(s.remove_session("s1"), 1);
        assert_eq!(s.live(), 1);
        drop(s);
        let mut s = Store::open(&dir, 1024).unwrap();
        assert_eq!((s.live(), s.rows()), (1, 3));
        let hits = s.search(&a, &Filter::default(), &any, 5);
        assert_eq!(hits.len(), 1);
        s.compact().unwrap();
        assert_eq!((s.live(), s.rows(), s.dead()), (1, 1, 0));
        drop(s);
        let s = Store::open(&dir, 1024).unwrap();
        assert_eq!((s.live(), s.rows()), (1, 1));
        assert!(s.has("s2/m2/0", 3));
        assert!(!dir.join("g0").exists() && dir.join("g1").exists());
    }

    #[test]
    fn torn_tails_are_dropped() {
        let dir = tmp("torn");
        let mut r = Rng(3);
        {
            let mut s = Store::open(&dir, 1024).unwrap();
            let items = (0..10)
                .map(|i| (meta("s", &format!("m{i}"), 0, Role::User, i), i as u64, rand_vec(&mut r)))
                .collect();
            s.append(items).unwrap();
        }
        let bin = dir.join("g0/vectors.bin");
        let meta_p = dir.join("g0/vectors.meta");
        // a half row on the bin file and a half line on the meta file
        let mut f = OpenOptions::new().append(true).open(&bin).unwrap();
        f.write_all(&[7u8; 300]).unwrap();
        let mut f = OpenOptions::new().append(true).open(&meta_p).unwrap();
        f.write_all(b"{\"h\":1,\"m\":{\"session_id\":\"s\"").unwrap();
        let s = Store::open(&dir, 1024).unwrap();
        assert_eq!(s.rows(), 10);
        assert_eq!(fs::metadata(&bin).unwrap().len() as usize, HDR + 10 * ROW);
        drop(s);
        // meta has 10 lines but bin lost the last row
        let f = OpenOptions::new().write(true).open(&bin).unwrap();
        f.set_len((HDR + 9 * ROW + 100) as u64).unwrap();
        let mut s = Store::open(&dir, 1024).unwrap();
        assert_eq!(s.rows(), 9);
        // appends after recovery are aligned and survive another reload
        s.append(vec![(meta("s", "new", 0, Role::User, 99), 5, rand_vec(&mut r))]).unwrap();
        drop(s);
        let s = Store::open(&dir, 1024).unwrap();
        assert_eq!(s.rows(), 10);
        assert!(s.has("s/new/0", 5));
    }

    #[test]
    fn filters_and_extra() {
        let dir = tmp("filters");
        let mut r = Rng(4);
        let q = rand_vec(&mut r);
        let mut s = Store::open(&dir, 1024).unwrap();
        let mut sub = meta("s1", "sub", 0, Role::Assistant, 500);
        sub.subagent = true;
        s.append(vec![
            (meta("s1", "u", 0, Role::User, 100), 1, q.clone()),
            (meta("s1", "a", 0, Role::Assistant, 200), 2, q.clone()),
            (meta("s2", "old", 0, Role::User, 10), 3, q.clone()),
            (sub, 4, q.clone()),
        ])
        .unwrap();
        let ids = |f: &Filter, ok: &(dyn Fn(&DocMeta) -> bool + Send + Sync)| {
            let mut v: Vec<String> = s.search(&q, f, ok, 10).iter().map(|h| s.meta(h.0).message_uuid.clone()).collect();
            v.sort();
            v
        };
        assert_eq!(ids(&Filter::default(), &any), ["a", "old", "u"]);
        let f = Filter { roles: vec![Role::User], ..Default::default() };
        assert_eq!(ids(&f, &any), ["old", "u"]);
        let f = Filter { after_ms: Some(100), before_ms: Some(201), include_subagents: true, ..Default::default() };
        assert_eq!(ids(&f, &any), ["a", "u"]);
        let f = Filter { session_ids: vec!["s1".into()], include_subagents: true, ..Default::default() };
        assert_eq!(ids(&f, &any), ["a", "sub", "u"]);
        assert_eq!(ids(&Filter::default(), &|m: &DocMeta| m.session_id != "s2"), ["a", "u"]);
    }

    #[test]
    fn truncated_dims_search() {
        let dir = tmp("dims");
        let mut r = Rng(5);
        let vs: Vec<Vec<f32>> = (0..40).map(|_| rand_vec(&mut r)).collect();
        let mut s = Store::open(&dir, 256).unwrap();
        s.append(vs.iter().enumerate().map(|(i, v)| (meta("s", &format!("m{i}"), 0, Role::User, 0), 0, v.clone())).collect())
            .unwrap();
        let q = truncate_normalize(&vs[11], 256);
        let hits = s.search(&q, &Filter::default(), &any, 1);
        assert_eq!(s.meta(hits[0].0).message_uuid, "m11");
        assert!((hits[0].1 - 1.0).abs() < 0.02);
    }

    /// `cargo test --release bench_150k -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn bench_150k() {
        let rows = 150_000usize;
        let mut r = Rng(99);
        let dir = tmp("bench");
        let mut s = Store::open(&dir, 1024).unwrap();
        let base: Vec<Vec<f32>> = (0..512).map(|_| rand_vec(&mut r)).collect();
        for chunk in 0..(rows / 5000) {
            let items = (0..5000)
                .map(|j| {
                    let i = chunk * 5000 + j;
                    // a little noise so rows differ
                    let mut v = base[i % 512].clone();
                    v[i % DIMS] += (i % 7) as f32 * 0.01;
                    (meta(&format!("session-{}", i / 20), &format!("m{i}"), 0, Role::User, i as i64), i as u64, v)
                })
                .collect();
            s.append(items).unwrap();
        }
        println!("rows {} memory {} MB", s.rows(), s.bytes_in_memory() / 1_000_000);
        drop(s);
        let t = std::time::Instant::now();
        let s0 = Store::open(&dir, 1024).unwrap();
        println!("load 1024: {} ms", t.elapsed().as_millis());
        drop(s0);
        for dims in [1024usize, 768] {
            let s = Store::open(&dir, dims).unwrap();
            for (label, filter) in [
                ("no filter", Filter::default()),
                ("role+date", Filter { roles: vec![Role::User], after_ms: Some(1000), ..Default::default() }),
            ] {
                let mut times = Vec::new();
                for qi in 0..200 {
                    let q = truncate_normalize(&base[qi % 512], dims);
                    let t = std::time::Instant::now();
                    let h = s.search(&q, &filter, &|m: &DocMeta| !m.session_id.ends_with('7'), 50);
                    times.push(t.elapsed().as_secs_f64() * 1000.0);
                    assert_eq!(h.len(), 50);
                }
                times.sort_by(|a, b| a.partial_cmp(b).unwrap());
                println!("dims {dims} {label}: p50 {:.1} ms p95 {:.1} ms", times[100], times[190]);
            }
        }
    }
}
