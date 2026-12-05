//! Real-service smoke runs (ignored by default; they cost a few cents and need the key).
//! `cargo test --release smoke_ -- --ignored --nocapture --test-threads=1`
//! Reads `~/.claude/projects/**/*.jsonl` read-only (user and assistant text only). State goes
//! under /private/tmp/sem-smoke. Queries come from /private/tmp/sem-smoke/queries.txt, one per line.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use super::client::{self, BoxFut, EmbedError, EmbedOk, Embedder, HttpEmbedder, STORE_DIMS};
use super::redact::redact;
use super::store::{quantize, truncate_normalize};
use super::worker::Tuning;
use super::*;
use crate::search::types::Role;

const WORK: &str = "/private/tmp/sem-smoke";

struct Recording {
    inner: HttpEmbedder,
    seen: Mutex<Vec<(String, Vec<f32>)>>,
}
impl Embedder for Recording {
    fn embed(&self, inputs: Vec<String>) -> BoxFut<Result<EmbedOk, EmbedError>> {
        let f = self.inner.embed(inputs.clone());
        let seen = unsafe_static(&self.seen);
        Box::pin(async move {
            let r = f.await?;
            let mut s = seen.lock().unwrap();
            for (t, v) in inputs.into_iter().zip(r.vectors.iter()) {
                s.push((t, v.clone()));
            }
            drop(s);
            Ok(r)
        })
    }
}
// The Recording lives for the whole test; this keeps the future 'static without an Arc cycle.
fn unsafe_static(m: &Mutex<Vec<(String, Vec<f32>)>>) -> &'static Mutex<Vec<(String, Vec<f32>)>> {
    unsafe { &*(m as *const _) }
}

fn text_of(content: &serde_json::Value) -> String {
    match content {
        serde_json::Value::String(s) => s.clone(),
        serde_json::Value::Array(a) => a
            .iter()
            .filter(|b| b["type"] == "text")
            .filter_map(|b| b["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

fn collect_files(dir: &Path, out: &mut Vec<PathBuf>) {
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                if p.file_name().map_or(false, |n| n == "subagents") {
                    continue;
                }
                collect_files(&p, out);
            } else if p.extension().map_or(false, |x| x == "jsonl") {
                out.push(p);
            }
        }
    }
}

fn sample_units(n: usize) -> Vec<Unit> {
    let root = dirs::home_dir().unwrap().join(".claude/projects");
    let mut files = Vec::new();
    collect_files(&root, &mut files);
    files.sort();
    let step = (files.len() / 500).max(1);
    let mut units = Vec::new();
    for f in files.iter().step_by(step) {
        if std::fs::metadata(f).map_or(true, |m| m.len() > 40_000_000) {
            continue;
        }
        let Ok(raw) = std::fs::read_to_string(f) else { continue };
        let sid = f.file_stem().unwrap().to_string_lossy().to_string();
        let mut taken = 0;
        for line in raw.lines() {
            let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else { continue };
            let role = match v["type"].as_str() {
                Some("user") => Role::User,
                Some("assistant") => Role::Assistant,
                _ => continue,
            };
            if v["isMeta"] == true || v["isCompactSummary"] == true || v.get("toolUseResult").is_some() || v["isSidechain"] == true {
                continue;
            }
            let t = text_of(&v["message"]["content"]);
            let t = t.trim();
            if t.starts_with('<') || t.chars().count() < 80 || t.chars().count() > 3000 {
                continue;
            }
            taken += 1;
            units.push(Unit {
                meta: DocMeta {
                    agent: Default::default(),
                    session_id: sid.clone(),
                    project_id: "smoke".into(),
                    message_uuid: v["uuid"].as_str().unwrap_or("u").to_string(),
                    role,
                    ts_ms: 0,
                    subagent: false,
                    chunk: 0,
                },
                text: t.to_string(),
            });
            if units.len() >= n {
                return units;
            }
            if taken >= 3 {
                break;
            }
        }
    }
    units
}

fn top_k(q: &[f32], rows: &[Vec<f32>], k: usize, skip: Option<usize>) -> Vec<usize> {
    let mut s: Vec<(usize, f32)> = rows
        .iter()
        .enumerate()
        .filter(|(i, _)| Some(*i) != skip)
        .map(|(i, r)| (i, q.iter().zip(r).map(|(a, b)| a * b).sum()))
        .collect();
    s.sort_by(|a, b| b.1.total_cmp(&a.1));
    s.into_iter().take(k).map(|x| x.0).collect()
}

fn recall(docs: &[Vec<f32>], queries: &[(Vec<f32>, Option<usize>)], dims: usize, k: usize, rows: impl Fn(&[f32]) -> Vec<f32>) -> f64 {
    let exact: Vec<Vec<f32>> = docs.iter().map(|d| truncate_normalize(d, dims)).collect();
    let approx: Vec<Vec<f32>> = docs.iter().map(|d| truncate_normalize(&rows(d), dims)).collect();
    let mut tot = 0.0;
    for (q, skip) in queries {
        let q = truncate_normalize(q, dims);
        let a = top_k(&q, &exact, k, *skip);
        let b = top_k(&q, &approx, k, *skip);
        tot += a.iter().filter(|x| b.contains(x)).count() as f64 / k as f64;
    }
    tot / queries.len() as f64
}

fn snippet(s: &str) -> String {
    s.chars().take(110).collect::<String>().replace('\n', " ")
}

#[tokio::test]
#[ignore]
async fn smoke_real_service() {
    let key = client::load_key().expect("key");
    let rec = Arc::new(Recording { inner: HttpEmbedder::new(client::embed_url(), key), seen: Mutex::new(Vec::new()) });
    let dir = PathBuf::from(WORK).join("store");
    let _ = std::fs::remove_dir_all(&dir);
    let units = sample_units(300);
    let masked = units.iter().filter(|u| matches!(redact(&u.text), std::borrow::Cow::Owned(_))).count();
    for u in &units {
        let r = redact(&u.text);
        if let Some(i) = r.find("<redacted>") {
            let pre: String = r[..i].chars().rev().take(30).collect::<Vec<_>>().into_iter().rev().collect();
            let post: String = r[i + 10..].chars().take(20).collect();
            println!("  masked in context: {:?}", format!("{pre}<redacted>{post}").replace('\n', " "));
        }
    }
    let chars: usize = units.iter().map(|u| u.text.chars().count()).sum();
    println!("units {} ({} chars), units with a masked token: {}", units.len(), chars, masked);
    let dump: String = units.iter().map(|u| format!("{:?} {}\n", u.meta.role, snippet(&u.text))).collect();
    let _ = std::fs::write(Path::new(WORK).join("units.txt"), dump);
    let env = |k: &str, d: usize| std::env::var(k).ok().and_then(|v| v.parse().ok()).unwrap_or(d);
    let tuning = Tuning { batch_max: env("SMOKE_BATCH", 32), batch_chars: env("SMOKE_CHARS", 60_000), concurrency: env("SMOKE_CONC", 6), ..Tuning::default() };
    println!("batch_max {} batch_chars {} concurrency {}", tuning.batch_max, tuning.batch_chars, tuning.concurrency);
    let ix = SemanticIndex::open_with(dir, rec.clone(), true, tuning, 1024).unwrap();
    let t = Instant::now();
    ix.enqueue(&units);
    loop {
        let s = ix.stats();
        if s.pending == 0 && s.vectors > 0 || t.elapsed() > Duration::from_secs(120) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let secs = t.elapsed().as_secs_f64();
    let u = ix.usage();
    println!(
        "embedded {} units in {:.1}s: {:.0} units/s, {} tokens ({:.0} tokens/s), {} requests, cost ${:.5}, dropped {}, state {:?}, vectors {}",
        u.units, secs, u.units as f64 / secs, u.tokens, u.tokens as f64 / secs, u.requests, u.cost_usd, u.dropped, ix.state(), ix.stats().vectors
    );

    let queries: Vec<String> = std::fs::read_to_string(Path::new(WORK).join("queries.txt"))
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(String::from)
        .collect();
    for q in &queries {
        let t = Instant::now();
        let (hits, st) = ix.search(q, &Filter::default(), 3, Duration::from_secs(10), &|_| true).await;
        let first = t.elapsed().as_millis();
        let t = Instant::now();
        let _ = ix.search(q, &Filter::default(), 3, Duration::from_secs(10), &|_| true).await;
        println!("\nQUERY {q:?} ({st:?}; first {first} ms, cached {} ms)", t.elapsed().as_millis());
        for (m, s) in hits {
            let text = units.iter().find(|u| u.meta.message_uuid == m.message_uuid).map_or("", |u| u.text.as_str());
            println!("  {s:.3} [{:?}] {}", m.role, snippet(text));
        }
    }

    // int8 and f16 against f32, on the vectors the service returned
    let seen = rec.seen.lock().unwrap().clone();
    let docs: Vec<Vec<f32>> = seen.iter().filter(|(t, _)| !t.starts_with("Instruct:")).map(|(_, v)| v.clone()).collect();
    let qvecs: Vec<(Vec<f32>, Option<usize>)> = seen.iter().filter(|(t, _)| t.starts_with("Instruct:")).map(|(_, v)| (v.clone(), None)).collect();
    let self_q: Vec<(Vec<f32>, Option<usize>)> = docs.iter().enumerate().map(|(i, d)| (d.clone(), Some(i))).collect();
    let int8 = |v: &[f32]| {
        let (s, q) = quantize(v);
        q.iter().map(|&x| x as f32 * s).collect::<Vec<f32>>()
    };
    let f16 = |v: &[f32]| v.iter().map(|&x| half::f16::from_f32(x).to_f32()).collect::<Vec<f32>>();
    for dims in [1024usize, 768] {
        for k in [10usize] {
            println!(
                "dims {dims} recall@{k} vs f32 over {} docs as queries: int8 {:.4}, f16 {:.4}; over {} real queries: int8 {:.4}, f16 {:.4}",
                self_q.len(),
                recall(&docs, &self_q, dims, k, int8),
                recall(&docs, &self_q, dims, k, f16),
                qvecs.len(),
                recall(&docs, &qvecs, dims, k, int8),
                recall(&docs, &qvecs, dims, k, f16)
            );
        }
    }
    // 1024 vs 768 dims agreement (both f32)
    let agree = {
        let mut tot = 0.0;
        for (q, skip) in &self_q {
            let a = top_k(&truncate_normalize(q, 1024), &docs.iter().map(|d| truncate_normalize(d, 1024)).collect::<Vec<_>>(), 10, *skip);
            let b = top_k(&truncate_normalize(q, 768), &docs.iter().map(|d| truncate_normalize(d, 768)).collect::<Vec<_>>(), 10, *skip);
            tot += a.iter().filter(|x| b.contains(x)).count() as f64 / 10.0;
        }
        tot / self_q.len() as f64
    };
    println!("768 vs 1024 dims (f32) top-10 overlap: {agree:.4}");
    assert_eq!(STORE_DIMS, 1024);
}

fn quick_tuning() -> Tuning {
    Tuning { backoff_base: Duration::from_millis(200), backoff_cap: Duration::from_secs(1), probe_interval: Duration::from_secs(5), ..Tuning::default() }
}

async fn fallback_run(label: &str, emb: Arc<dyn Embedder>) {
    let dir = PathBuf::from(WORK).join(format!("store-{label}"));
    let _ = std::fs::remove_dir_all(&dir);
    let ix = SemanticIndex::open_with(dir, emb, true, quick_tuning(), 1024).unwrap();
    println!("[{label}] start: state {:?}", ix.state());
    ix.enqueue(&[
        Unit { meta: DocMeta { agent: Default::default(), session_id: "s".into(), project_id: "p".into(), message_uuid: "m".into(), role: Role::User, ts_ms: 0, subagent: false, chunk: 0 }, text: "a short test message about scrolling".into() },
    ]);
    let t = Instant::now();
    while ix.state() != SemanticState::Unavailable && t.elapsed() < Duration::from_secs(20) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let s = ix.stats();
    println!("[{label}] after {:.1}s: state {:?}, pending {}, vectors {}, last_error {:?}", t.elapsed().as_secs_f64(), ix.state(), s.pending, s.vectors, s.last_error);
    let t = Instant::now();
    let (h, st) = ix.search("scrolling", &Filter::default(), 5, Duration::from_secs(2), &|_| true).await;
    println!("[{label}] search with nothing stored: {} hits, {:?}, {} ms", h.len(), st, t.elapsed().as_millis());
}

#[tokio::test]
#[ignore]
async fn smoke_wrong_key() {
    fallback_run("wrong-key", Arc::new(HttpEmbedder::new(client::DEFAULT_URL.to_string(), "not-a-real-key".to_string()))).await;
}

#[tokio::test]
#[ignore]
async fn smoke_unreachable() {
    fallback_run("unreachable", Arc::new(HttpEmbedder::new("http://127.0.0.1:9/v1/embeddings".to_string(), "x".to_string()))).await;
}
