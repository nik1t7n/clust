//! Queue, dedupe, removal, compaction, reload, filters and state transitions, driven by a fake
//! embedder (no network).

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::client::{BoxFut, EmbedError, EmbedOk, Embedder, STORE_DIMS};
use super::redact::tests::Rng;
use super::worker::Tuning;
use super::*;
use crate::search::types::Role;

/// Bag-of-words vectors (each word a fixed random direction), so texts that share words are close.
pub(super) fn word_vec(text: &str) -> Vec<f32> {
    let mut v = vec![0f32; STORE_DIMS];
    for w in text.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()) {
        let mut r = Rng(text_hash(w) | 1);
        for x in v.iter_mut() {
            *x += (r.next() % 2001) as f32 / 1000.0 - 1.0;
        }
    }
    v
}

#[derive(Default)]
struct Fake {
    /// Errors returned by the next calls, in order.
    script: Mutex<VecDeque<EmbedError>>,
    /// Every call fails with this while set.
    always: Mutex<Option<EmbedError>>,
    calls: AtomicUsize,
    inputs: Mutex<Vec<Vec<String>>>,
    delay_ms: AtomicUsize,
    /// Inputs containing this marker are rejected with a 400.
    poison: Mutex<Option<String>>,
    down: AtomicBool,
}

impl Embedder for Fake {
    fn embed(&self, inputs: Vec<String>) -> BoxFut<Result<EmbedOk, EmbedError>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.inputs.lock().unwrap().push(inputs.clone());
        let scripted = self.script.lock().unwrap().pop_front();
        let always = self.always.lock().unwrap().clone();
        let delay = self.delay_ms.load(Ordering::SeqCst) as u64;
        let down = self.down.load(Ordering::SeqCst);
        let poisoned = self
            .poison
            .lock()
            .unwrap()
            .as_ref()
            .map_or(false, |p| inputs.iter().any(|i| i.contains(p.as_str())));
        Box::pin(async move {
            if delay > 0 {
                tokio::time::sleep(Duration::from_millis(delay)).await;
            }
            if down {
                return Err(EmbedError::Transient { status: None, retry_after: None });
            }
            if let Some(e) = scripted.or(always) {
                return Err(e);
            }
            if poisoned {
                return Err(EmbedError::Rejected(400));
            }
            let n = inputs.len() as u64;
            Ok(EmbedOk { vectors: inputs.iter().map(|t| word_vec(t)).collect(), tokens: n * 10, cost: n as f64 * 1e-7 })
        })
    }
}

fn fast() -> Tuning {
    Tuning {
        batch_max: 32,
        batch_chars: 100_000,
        concurrency: 4,
        backoff_base: Duration::from_millis(5),
        backoff_cap: Duration::from_millis(40),
        probe_interval: Duration::from_millis(150),
        fail_threshold: 3,
    }
}

fn tmp(name: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("clust-sem-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&p);
    p
}

fn unit(sid: &str, uuid: &str, role: Role, ts: i64, text: &str) -> Unit {
    Unit {
        meta: DocMeta {
            agent: Default::default(),
            session_id: sid.into(),
            project_id: "proj".into(),
            message_uuid: uuid.into(),
            role,
            ts_ms: ts,
            subagent: false,
            chunk: 0,
        },
        text: text.into(),
    }
}

fn open(name: &str, fake: &Arc<Fake>) -> (Arc<SemanticIndex>, PathBuf) {
    let dir = tmp(name);
    (open_at(&dir, fake), dir)
}

fn open_at(dir: &PathBuf, fake: &Arc<Fake>) -> Arc<SemanticIndex> {
    SemanticIndex::open_with(dir.clone(), fake.clone(), true, fast(), 1024).unwrap()
}

async fn until<F: Fn() -> bool>(what: &str, f: F) {
    for _ in 0..600 {
        if f() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("timed out waiting for: {what}");
}

async fn drained(ix: &SemanticIndex, vectors: usize) {
    until("queue drained", || {
        let s = ix.stats();
        s.pending == 0 && s.vectors == vectors
    })
    .await;
}

fn all(_: &DocMeta) -> bool {
    true
}

const T: Duration = Duration::from_secs(2);

#[tokio::test]
async fn queue_embeds_dedupes_and_skips_tools() {
    let fake = Arc::new(Fake::default());
    let (ix, _) = open("queue", &fake);
    let units: Vec<Unit> = (0..200)
        .map(|i| unit("s1", &format!("m{i}"), Role::User, i, &format!("message number {i} about topic{}", i % 9)))
        .collect();
    ix.enqueue(&units);
    ix.enqueue(&[unit("s1", "tool", Role::Tool, 0, "ls -la output")]);
    drained(&ix, 200).await;
    let calls = fake.calls.load(Ordering::SeqCst);
    assert!((7..=12).contains(&calls), "batched: {calls} calls for 200 units");
    // same units again: nothing is sent
    ix.enqueue(&units);
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(fake.calls.load(Ordering::SeqCst), calls);
    // one text changed: exactly one new call, vector count unchanged
    let mut changed = units[5].clone();
    changed.text = "a completely different text".into();
    ix.enqueue(&[changed]);
    until("one more call", || fake.calls.load(Ordering::SeqCst) == calls + 1).await;
    drained(&ix, 200).await;
    assert_eq!(ix.state(), SemanticState::On);
    assert_eq!(ix.usage().units, 201);
}

#[tokio::test]
async fn pending_duplicates_collapse() {
    let fake = Arc::new(Fake::default());
    fake.delay_ms.store(100, Ordering::SeqCst);
    let (ix, _) = open("dup", &fake);
    let u = unit("s", "m", Role::User, 0, "same text");
    ix.enqueue(&[u.clone(), u.clone()]);
    ix.enqueue(&[u.clone()]);
    drained(&ix, 1).await;
    assert_eq!(fake.inputs.lock().unwrap().iter().map(|b| b.len()).sum::<usize>(), 1);
}

#[tokio::test]
async fn search_finds_related_and_applies_filters() {
    let fake = Arc::new(Fake::default());
    let (ix, _) = open("search", &fake);
    ix.enqueue(&[
        unit("s1", "a", Role::User, 100, "how to keep scroll position when loading older messages"),
        unit("s1", "b", Role::Assistant, 200, "the sidebar color palette and dark mode tokens"),
        unit("s2", "c", Role::User, 300, "scroll position jumps when older messages load above"),
        unit("s3", "d", Role::Summary, 400, "database migration of the billing tables"),
    ]);
    drained(&ix, 4).await;
    let (hits, st) = ix.search("scroll position older messages", &Filter::default(), 3, T, &all).await;
    assert_eq!(st, SemanticState::On);
    let top: Vec<&str> = hits.iter().take(2).map(|h| h.0.message_uuid.as_str()).collect();
    assert!(top.contains(&"a") && top.contains(&"c"), "{top:?}");
    // query vectors are cached: asking again sends nothing
    let calls = fake.calls.load(Ordering::SeqCst);
    let (again, _) = ix.search("scroll position older messages", &Filter::default(), 3, T, &all).await;
    assert_eq!(fake.calls.load(Ordering::SeqCst), calls);
    assert_eq!(again.len(), hits.len());
    // filters
    let f = Filter { roles: vec![Role::Assistant], ..Default::default() };
    let (h, _) = ix.search("scroll position older messages", &f, 5, T, &all).await;
    assert_eq!(h.len(), 1);
    assert_eq!(h[0].0.message_uuid, "b");
    let (h, _) = ix.search("scroll position older messages", &Filter::default(), 5, T, &|m: &DocMeta| m.session_id != "s2").await;
    assert!(h.iter().all(|x| x.0.session_id != "s2") && h.len() == 3);
    let f = Filter { after_ms: Some(250), ..Default::default() };
    let (h, _) = ix.search("scroll position older messages", &f, 5, T, &all).await;
    assert_eq!(h.len(), 2);
}

#[tokio::test]
async fn query_gets_prefix_documents_do_not_and_secrets_are_masked() {
    let fake = Arc::new(Fake::default());
    let (ix, _) = open("prefix", &fake);
    let mut r = Rng(77);
    let secret = r.string("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", 44);
    ix.enqueue(&[unit("s", "m", Role::User, 0, &format!("my token is {secret} please keep it"))]);
    drained(&ix, 1).await;
    ix.search("token", &Filter::default(), 1, T, &all).await;
    let inputs = fake.inputs.lock().unwrap().clone();
    assert!(!inputs[0][0].contains(&secret[4..30]) && inputs[0][0].contains("please keep it"));
    assert!(inputs[0][0].contains("<redacted>"));
    assert!(!inputs[0][0].starts_with("Instruct:"));
    assert!(inputs[1][0].starts_with("Instruct: Given a search query, retrieve relevant passages from past conversations that answer the query\nQuery: token"));
}

#[tokio::test]
async fn remove_session_and_compaction() {
    let fake = Arc::new(Fake::default());
    let (ix, dir) = open("compact", &fake);
    let mut units = Vec::new();
    for i in 0..1200 {
        let sid = if i < 700 { "gone" } else { "kept" };
        units.push(unit(sid, &format!("m{i}"), Role::User, i, &format!("unit {i} word{}", i % 50)));
    }
    ix.enqueue(&units);
    drained(&ix, 1200).await;
    ix.remove_session("gone");
    assert_eq!(ix.stats().vectors, 500);
    // dead rows are 58%: the worker compacts on its next idle turn
    ix.enqueue(&[unit("kept", "x", Role::User, 5000, "nudge the worker")]);
    drained(&ix, 501).await;
    until("compacted", || ix.sh.store.read().unwrap().rows() == 501).await;
    let (h, _) = ix.search("word7", &Filter::default(), 3, T, &all).await;
    assert!(!h.is_empty() && h.iter().all(|x| x.0.session_id == "kept"));
    drop(ix);
    // reload from disk: the same 501 rows, and re-feeding everything sends only the removed session's units
    let ix2 = open_at(&dir, &fake);
    assert_eq!(ix2.stats().vectors, 501);
    let before = fake.calls.load(Ordering::SeqCst);
    ix2.enqueue(&units[700..]);
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(fake.calls.load(Ordering::SeqCst), before);
}

#[tokio::test]
async fn removal_voids_queued_and_inflight_units() {
    let fake = Arc::new(Fake::default());
    fake.delay_ms.store(150, Ordering::SeqCst);
    let (ix, _) = open("voided", &fake);
    ix.enqueue(&[unit("dead", "m1", Role::User, 0, "in flight now")]);
    tokio::time::sleep(Duration::from_millis(40)).await;
    ix.enqueue(&[unit("dead", "m2", Role::User, 0, "queued behind")]);
    ix.remove_session("dead");
    fake.delay_ms.store(0, Ordering::SeqCst);
    ix.enqueue(&[unit("live", "m3", Role::User, 0, "rewritten later")]);
    drained(&ix, 1).await;
    tokio::time::sleep(Duration::from_millis(250)).await;
    assert_eq!(ix.stats().vectors, 1);
}

#[tokio::test]
async fn no_key_is_off_and_sends_nothing() {
    let fake = Arc::new(Fake::default());
    let ix = SemanticIndex::open_with(tmp("off"), fake.clone(), false, fast(), 1024).unwrap();
    assert_eq!(ix.state(), SemanticState::Off);
    ix.enqueue(&[unit("s", "m", Role::User, 0, "hello")]);
    let (h, st) = ix.search("hello", &Filter::default(), 5, T, &all).await;
    assert!(h.is_empty() && st == SemanticState::Off);
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    assert_eq!(ix.stats().pending, 0);
}

#[tokio::test]
async fn payment_error_makes_unavailable_keeps_queue_and_recovers_by_probe() {
    let fake = Arc::new(Fake::default());
    *fake.always.lock().unwrap() = Some(EmbedError::Auth(402));
    let (ix, _) = open("402", &fake);
    ix.enqueue(&[unit("s", "a", Role::User, 0, "alpha"), unit("s", "b", Role::User, 0, "beta")]);
    until("unavailable", || ix.state() == SemanticState::Unavailable).await;
    assert_eq!(ix.stats().last_error.as_deref(), Some("HTTP 402"));
    assert_eq!(ix.stats().pending, 2);
    // at most one probe per interval (150 ms): over 400 ms there are a few calls, not a flood
    tokio::time::sleep(Duration::from_millis(400)).await;
    let c = fake.calls.load(Ordering::SeqCst);
    assert!((2..=5).contains(&c), "{c} calls while unavailable");
    // the service comes back: the next probe succeeds and the queue drains
    *fake.always.lock().unwrap() = None;
    drained(&ix, 2).await;
    assert_eq!(ix.state(), SemanticState::On);
    assert_eq!(ix.stats().last_error, None);
}

#[tokio::test]
async fn network_down_retries_then_unavailable_then_recovers() {
    let fake = Arc::new(Fake::default());
    fake.down.store(true, Ordering::SeqCst);
    let (ix, _) = open("down", &fake);
    ix.enqueue(&[unit("s", "a", Role::User, 0, "alpha text")]);
    until("unavailable", || ix.state() == SemanticState::Unavailable).await;
    assert!(fake.calls.load(Ordering::SeqCst) >= 3, "retried with backoff before giving up");
    assert_eq!(ix.stats().last_error.as_deref(), Some("network error"));
    fake.down.store(false, Ordering::SeqCst);
    drained(&ix, 1).await;
    assert_eq!(ix.state(), SemanticState::On);
}

#[tokio::test]
async fn short_rate_limit_is_retried_without_going_unavailable() {
    let fake = Arc::new(Fake::default());
    fake.script.lock().unwrap().push_back(EmbedError::Transient { status: Some(429), retry_after: Some(Duration::from_millis(20)) });
    fake.script.lock().unwrap().push_back(EmbedError::Transient { status: Some(503), retry_after: None });
    let (ix, _) = open("429", &fake);
    ix.enqueue(&[unit("s", "a", Role::User, 0, "alpha text")]);
    drained(&ix, 1).await;
    assert_eq!(ix.state(), SemanticState::On);
    assert_eq!(fake.calls.load(Ordering::SeqCst), 3);
}

#[tokio::test]
async fn search_times_out_then_the_late_vector_serves_the_retry() {
    let fake = Arc::new(Fake::default());
    let (ix, _) = open("timeout", &fake);
    ix.enqueue(&[unit("s", "a", Role::User, 0, "alpha beta gamma")]);
    drained(&ix, 1).await;
    fake.delay_ms.store(300, Ordering::SeqCst);
    let t = std::time::Instant::now();
    let (h, st) = ix.search("alpha", &Filter::default(), 3, Duration::from_millis(50), &all).await;
    assert!(h.is_empty() && st == SemanticState::Unavailable);
    assert!(t.elapsed() < Duration::from_millis(200));
    tokio::time::sleep(Duration::from_millis(400)).await;
    let t = std::time::Instant::now();
    let (h, st) = ix.search("alpha", &Filter::default(), 3, Duration::from_millis(50), &all).await;
    assert_eq!((h.len(), st), (1, SemanticState::On));
    assert!(t.elapsed() < Duration::from_millis(50));
}

#[tokio::test]
async fn failing_query_reports_unavailable_without_blocking() {
    let fake = Arc::new(Fake::default());
    let (ix, _) = open("qfail", &fake);
    ix.enqueue(&[unit("s", "a", Role::User, 0, "alpha")]);
    drained(&ix, 1).await;
    *fake.always.lock().unwrap() = Some(EmbedError::Auth(401));
    let (h, st) = ix.search("alpha", &Filter::default(), 3, T, &all).await;
    assert!(h.is_empty() && st == SemanticState::Unavailable);
    assert_eq!(ix.state(), SemanticState::Unavailable);
    // within the probe interval a second query does not touch the network
    let c = fake.calls.load(Ordering::SeqCst);
    let (_, st) = ix.search("beta", &Filter::default(), 3, T, &all).await;
    assert_eq!(st, SemanticState::Unavailable);
    assert_eq!(fake.calls.load(Ordering::SeqCst), c);
}

#[tokio::test]
async fn rejected_batch_is_split_and_the_poison_unit_dropped() {
    let fake = Arc::new(Fake::default());
    *fake.poison.lock().unwrap() = Some("POISON".into());
    let (ix, _) = open("poison", &fake);
    let units: Vec<Unit> = (0..6)
        .map(|i| unit("s", &format!("m{i}"), Role::User, i, if i == 3 { "POISON text".to_string() } else { format!("fine text {i}") }.as_str()))
        .collect();
    ix.enqueue(&units);
    drained(&ix, 5).await;
    assert_eq!(ix.usage().dropped, 1);
    assert_eq!(ix.state(), SemanticState::On);
}

#[tokio::test]
async fn smaller_search_dims_still_find_the_unit() {
    let fake = Arc::new(Fake::default());
    let dir = tmp("dims");
    let ix = SemanticIndex::open_with(dir, fake.clone(), true, fast(), 256).unwrap();
    ix.enqueue(&[
        unit("s", "a", Role::User, 0, "rust daemon vector store"),
        unit("s", "b", Role::User, 0, "swift ui sidebar layout"),
    ]);
    drained(&ix, 2).await;
    let (h, _) = ix.search("vector store", &Filter::default(), 2, T, &all).await;
    assert_eq!(h[0].0.message_uuid, "a");
    assert_eq!(ix.stats().dims, 256);
}
