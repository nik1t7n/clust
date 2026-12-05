//! Shared state, the health state machine, the queue and the background embedding worker.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, AtomicU8, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use futures::stream::{FuturesUnordered, StreamExt};
use tokio::sync::Notify;

use super::super::types::{DocMeta, SemanticState};
use super::client::{EmbedError, EmbedOk, Embedder, STORE_DIMS};
use super::redact::redact;
use super::store::Store;

/// Longest text sent for one unit (characters); the extractor already chunks near 1500 tokens.
const MAX_UNIT_CHARS: usize = 12_000;

#[derive(Debug, Clone)]
pub struct Tuning {
    pub batch_max: usize,
    pub batch_chars: usize,
    pub concurrency: usize,
    pub backoff_base: Duration,
    pub backoff_cap: Duration,
    pub probe_interval: Duration,
    /// Consecutive transient failures before the state turns `Unavailable`.
    pub fail_threshold: u32,
}

impl Default for Tuning {
    fn default() -> Self {
        Tuning {
            batch_max: 32,
            batch_chars: 60_000,
            concurrency: 8,
            backoff_base: Duration::from_secs(1),
            backoff_cap: Duration::from_secs(30),
            probe_interval: Duration::from_secs(60),
            fail_threshold: 6,
        }
    }
}

const ST_OFF: u8 = 0;
const ST_ON: u8 = 1;
const ST_UNAVAILABLE: u8 = 2;

/// On / Unavailable bookkeeping shared by the worker and by queries.
pub struct Health {
    state: AtomicU8,
    consecutive: Mutex<u32>,
    last_error: Mutex<Option<String>>,
    next_probe: Mutex<Instant>,
    tuning: Tuning,
}

fn jitter(d: Duration) -> Duration {
    let n = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |t| t.subsec_nanos());
    d.mul_f64(0.75 + (n % 1000) as f64 / 2000.0)
}

impl Health {
    pub fn new(has_key: bool, tuning: Tuning) -> Self {
        Health {
            state: AtomicU8::new(if has_key { ST_ON } else { ST_OFF }),
            consecutive: Mutex::new(0),
            last_error: Mutex::new(None),
            next_probe: Mutex::new(Instant::now()),
            tuning,
        }
    }
    pub fn state(&self) -> SemanticState {
        match self.state.load(Ordering::Relaxed) {
            ST_OFF => SemanticState::Off,
            ST_ON => SemanticState::On,
            _ => SemanticState::Unavailable,
        }
    }
    pub fn last_error(&self) -> Option<String> {
        self.last_error.lock().unwrap().clone()
    }
    pub fn on_success(&self) {
        if self.state.load(Ordering::Relaxed) == ST_UNAVAILABLE {
            self.state.store(ST_ON, Ordering::Relaxed);
            tracing::info!("semantic search is back");
        }
        *self.consecutive.lock().unwrap() = 0;
        *self.last_error.lock().unwrap() = None;
    }
    /// Records a failure; returns how long to pause new requests.
    pub fn on_failure(&self, e: &EmbedError) -> Duration {
        *self.last_error.lock().unwrap() = Some(e.to_string());
        tracing::warn!("embedding request failed: {e}");
        if self.state.load(Ordering::Relaxed) == ST_OFF {
            return Duration::ZERO;
        }
        let make_unavailable = || {
            self.state.store(ST_UNAVAILABLE, Ordering::Relaxed);
            *self.next_probe.lock().unwrap() = Instant::now() + self.tuning.probe_interval;
            self.tuning.probe_interval
        };
        match e {
            EmbedError::Auth(_) => make_unavailable(),
            EmbedError::Transient { .. } | EmbedError::Malformed => {
                let c = {
                    let mut c = self.consecutive.lock().unwrap();
                    *c += 1;
                    *c
                };
                if self.state.load(Ordering::Relaxed) == ST_UNAVAILABLE || c >= self.tuning.fail_threshold {
                    return make_unavailable();
                }
                let exp = self.tuning.backoff_base.saturating_mul(1u32 << (c - 1).min(10));
                let ra = match e {
                    EmbedError::Transient { retry_after: Some(r), .. } => *r,
                    _ => Duration::ZERO,
                };
                jitter(exp.min(self.tuning.backoff_cap)).max(ra)
            }
            EmbedError::Rejected(_) => Duration::ZERO,
        }
    }
    /// While `Unavailable`, whether a probe request may go out now.
    pub fn probe_due(&self) -> bool {
        Instant::now() >= *self.next_probe.lock().unwrap()
    }
    pub fn claim_probe(&self) -> bool {
        let mut p = self.next_probe.lock().unwrap();
        if Instant::now() >= *p {
            *p = Instant::now() + self.tuning.probe_interval;
            true
        } else {
            false
        }
    }
    pub fn until_probe(&self) -> Duration {
        self.next_probe.lock().unwrap().saturating_duration_since(Instant::now())
    }
}

#[derive(Clone)]
pub struct Pending {
    pub meta: DocMeta,
    pub text: String,
    pub hash: u64,
    /// Removal epoch at enqueue time; a later removal of the session voids the unit.
    pub epoch: u64,
    /// Sent alone after a batch was rejected.
    pub solo: bool,
}

#[derive(Default)]
struct Queue {
    items: HashMap<String, Pending>,
    order: VecDeque<String>,
}

#[derive(Default)]
pub struct Usage {
    pub requests: AtomicU64,
    pub units: AtomicU64,
    pub tokens: AtomicU64,
    /// Micro-dollars.
    pub cost_micro: AtomicU64,
    pub dropped: AtomicU64,
}

pub struct Shared {
    pub store: RwLock<Store>,
    queue: Mutex<Queue>,
    pub notify: Notify,
    pub health: Health,
    pub embedder: Arc<dyn Embedder>,
    pub tuning: Tuning,
    inflight: AtomicUsize,
    epoch: AtomicU64,
    removed_epoch: Mutex<HashMap<String, u64>>,
    pub usage: Usage,
}

impl Shared {
    pub fn new(store: Store, embedder: Arc<dyn Embedder>, has_key: bool, tuning: Tuning) -> Arc<Self> {
        Arc::new(Shared {
            store: RwLock::new(store),
            queue: Mutex::new(Queue::default()),
            notify: Notify::new(),
            health: Health::new(has_key, tuning.clone()),
            embedder,
            tuning,
            inflight: AtomicUsize::new(0),
            epoch: AtomicU64::new(1),
            removed_epoch: Mutex::new(HashMap::new()),
            usage: Usage::default(),
        })
    }

    pub fn pending(&self) -> usize {
        self.queue.lock().unwrap().items.len() + self.inflight.load(Ordering::Relaxed)
    }

    pub fn current_epoch(&self) -> u64 {
        self.epoch.load(Ordering::Relaxed)
    }

    pub fn enqueue(&self, units: Vec<(DocMeta, String, u64)>) {
        let epoch = self.current_epoch();
        {
            let store = self.store.read().unwrap();
            let mut q = self.queue.lock().unwrap();
            for (meta, text, hash) in units {
                let key = meta.key();
                if store.has(&key, hash) || q.items.get(&key).map_or(false, |p| p.hash == hash) {
                    continue;
                }
                if q.items.insert(key.clone(), Pending { meta, text, hash, epoch, solo: false }).is_none() {
                    q.order.push_back(key);
                }
            }
        }
        self.notify.notify_one();
    }

    pub fn remove_session(&self, sid: &str) {
        let e = self.epoch.fetch_add(1, Ordering::Relaxed) + 1;
        self.removed_epoch.lock().unwrap().insert(sid.to_string(), e);
        self.queue.lock().unwrap().items.retain(|_, p| p.meta.session_id != sid);
        self.store.write().unwrap().remove_session(sid);
        self.notify.notify_one();
    }

    fn take_batch(&self) -> Option<Vec<Pending>> {
        let mut q = self.queue.lock().unwrap();
        let mut batch: Vec<Pending> = Vec::new();
        let mut chars = 0usize;
        while let Some(key) = q.order.pop_front() {
            let Some(p) = q.items.get(&key) else { continue };
            let n = p.text.chars().count().min(MAX_UNIT_CHARS);
            if p.solo && !batch.is_empty() {
                q.order.push_front(key);
                break;
            }
            if !batch.is_empty() && chars + n > self.tuning.batch_chars {
                q.order.push_front(key);
                break;
            }
            let p = q.items.remove(&key).unwrap();
            chars += n;
            let solo = p.solo;
            batch.push(p);
            if solo || batch.len() >= self.tuning.batch_max {
                break;
            }
        }
        if batch.is_empty() {
            None
        } else {
            self.inflight.fetch_add(batch.len(), Ordering::Relaxed);
            Some(batch)
        }
    }

    /// Puts units back at the front (newer text for the same key wins).
    fn requeue(&self, items: Vec<Pending>, solo: bool) {
        let mut q = self.queue.lock().unwrap();
        for mut p in items.into_iter().rev() {
            let key = p.meta.key();
            if q.items.contains_key(&key) {
                continue;
            }
            p.solo = solo || p.solo;
            q.items.insert(key.clone(), p);
            q.order.push_front(key);
        }
    }

    fn store_results(&self, items: Vec<Pending>, ok: EmbedOk) {
        let removed = self.removed_epoch.lock().unwrap().clone();
        let rows: Vec<(DocMeta, u64, Vec<f32>)> = items
            .into_iter()
            .zip(ok.vectors)
            .filter(|(p, _)| removed.get(&p.meta.session_id).map_or(true, |&e| p.epoch >= e))
            .map(|(p, v)| (p.meta, p.hash, v))
            .collect();
        let n = rows.len() as u64;
        match self.store.write().unwrap().append(rows) {
            Ok(()) => {
                self.usage.units.fetch_add(n, Ordering::Relaxed);
            }
            Err(e) => {
                *self.health.last_error.lock().unwrap() = Some(format!("store write failed: {}", e.kind()));
                self.usage.dropped.fetch_add(n, Ordering::Relaxed);
            }
        }
    }

    pub fn record_usage(&self, ok: &EmbedOk) {
        self.usage.requests.fetch_add(1, Ordering::Relaxed);
        self.usage.tokens.fetch_add(ok.tokens, Ordering::Relaxed);
        self.usage.cost_micro.fetch_add((ok.cost * 1e6).round() as u64, Ordering::Relaxed);
    }

    async fn run_batch(self: Arc<Self>, batch: Vec<Pending>) -> (Vec<Pending>, Result<EmbedOk, EmbedError>) {
        let texts: Vec<String> = batch
            .iter()
            .map(|p| {
                let cut: String = p.text.chars().take(MAX_UNIT_CHARS).collect();
                redact(&cut).into_owned()
            })
            .collect();
        let r = self.embedder.embed(texts).await;
        let r = match r {
            Ok(ok) if ok.vectors.len() != batch.len() || ok.vectors.iter().any(|v| v.len() != STORE_DIMS) => {
                Err(EmbedError::Malformed)
            }
            other => other,
        };
        (batch, r)
    }

    fn compact_if_due(&self) {
        if self.store.read().unwrap().needs_compaction() {
            if let Err(e) = self.store.write().unwrap().compact() {
                tracing::warn!("vector store compaction failed: {e}");
            }
        }
    }
}

/// The background loop: a pipeline of up to `concurrency` batches in flight.
pub async fn run(sh: Arc<Shared>) {
    let mut inflight = FuturesUnordered::new();
    let mut paused_until: Option<Instant> = None;
    loop {
        let now = Instant::now();
        if paused_until.map_or(false, |p| p <= now) {
            paused_until = None;
        }
        if paused_until.is_none() && sh.health.state() != SemanticState::Off {
            loop {
                let unavailable = sh.health.state() == SemanticState::Unavailable;
                let limit = if unavailable { 1 } else { sh.tuning.concurrency };
                if inflight.len() >= limit || (unavailable && !sh.health.probe_due()) {
                    break;
                }
                match sh.take_batch() {
                    Some(b) => {
                        if unavailable {
                            sh.health.claim_probe();
                        }
                        inflight.push(sh.clone().run_batch(b));
                    }
                    None => break,
                }
            }
        }
        if inflight.is_empty() {
            sh.compact_if_due();
            let has_work = !sh.queue.lock().unwrap().items.is_empty();
            let wait = if !has_work || sh.health.state() == SemanticState::Off {
                None
            } else {
                let pause = paused_until.map_or(Duration::ZERO, |p| p.saturating_duration_since(now));
                let probe = if sh.health.state() == SemanticState::Unavailable {
                    sh.health.until_probe()
                } else {
                    Duration::ZERO
                };
                Some(pause.max(probe).max(Duration::from_millis(1)))
            };
            match wait {
                Some(d) => {
                    tokio::select! { _ = tokio::time::sleep(d) => {}, _ = sh.notify.notified() => {} }
                }
                None => sh.notify.notified().await,
            }
            continue;
        }
        let remaining = paused_until.map_or(Duration::from_secs(3600), |p| p.saturating_duration_since(now));
        tokio::select! {
            Some((batch, res)) = inflight.next() => {
                sh.inflight.fetch_sub(batch.len(), Ordering::Relaxed);
                match res {
                    Ok(ok) => {
                        sh.health.on_success();
                        sh.record_usage(&ok);
                        sh.store_results(batch, ok);
                    }
                    Err(EmbedError::Rejected(code)) => {
                        tracing::warn!("embedding request rejected: HTTP {code}");
                        *sh.health.last_error.lock().unwrap() = Some(format!("HTTP {code}"));
                        if batch.len() > 1 {
                            sh.requeue(batch, true);
                        } else {
                            sh.usage.dropped.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                    Err(e) => {
                        let pause = sh.health.on_failure(&e);
                        sh.requeue(batch, false);
                        if !pause.is_zero() {
                            paused_until = Some(Instant::now() + pause);
                        }
                    }
                }
            }
            _ = sh.notify.notified() => {}
            _ = tokio::time::sleep(remaining) => {}
        }
    }
}
