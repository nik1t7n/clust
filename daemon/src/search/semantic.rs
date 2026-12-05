//! Semantic layer (docs/SEARCH.md, "Meaning" and "The key"). Lane S2 implements this file and
//! its private submodules; lane S1 calls only the public API below. The signatures are the seam
//! between the lanes: change them only together with both callers.
//!
//! Parts: `client` (embedding service, one HTTP attempt), `redact` (masks secrets before text
//! leaves), `store` (append-only int8 vectors, exact cosine scan), `worker` (queue, retries,
//! On / Unavailable / Off state machine).

mod client;
mod redact;
mod store;
mod worker;

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::Serialize;

use super::types::{DocMeta, Filter, SemanticState, Unit};
use client::{Embedder, HttpEmbedder, STORE_DIMS};
use store::{text_hash, truncate_normalize, Store};
use worker::{Shared, Tuning};

const QUERY_PREFIX: &str =
    "Instruct: Given a search query, retrieve relevant passages from past conversations that answer the query\nQuery: ";
const QUERY_CACHE: usize = 4096;

#[derive(Debug, Clone, Default, Serialize)]
pub struct SemanticStats {
    pub vectors: usize,
    pub pending: usize,
    pub dims: usize,
    pub last_error: Option<String>,
}

/// What the service has been asked and charged so far (this process).
#[derive(Debug, Clone, Default, Serialize)]
pub struct SemanticUsage {
    pub requests: u64,
    pub units: u64,
    pub tokens: u64,
    pub cost_usd: f64,
    pub dropped: u64,
}

/// Small LRU of query vectors: a stamp per entry, the oldest goes when full.
#[derive(Default)]
struct QueryCache {
    map: HashMap<String, (Arc<Vec<f32>>, u64)>,
    tick: u64,
    inflight: HashMap<String, ()>,
}

impl QueryCache {
    fn get(&mut self, q: &str) -> Option<Arc<Vec<f32>>> {
        self.tick += 1;
        let t = self.tick;
        self.map.get_mut(q).map(|e| {
            e.1 = t;
            e.0.clone()
        })
    }
    fn put(&mut self, q: String, v: Arc<Vec<f32>>) {
        self.tick += 1;
        if self.map.len() >= QUERY_CACHE && !self.map.contains_key(&q) {
            if let Some(oldest) = self.map.iter().min_by_key(|(_, e)| e.1).map(|(k, _)| k.clone()) {
                self.map.remove(&oldest);
            }
        }
        self.map.insert(q, (v, self.tick));
    }
}

/// Owns the vector store, the embedding queue and the query cache. Cheap to share behind an Arc;
/// every method is safe to call from any task and never blocks on the network.
pub struct SemanticIndex {
    sh: Arc<Shared>,
    cache: Arc<Mutex<QueryCache>>,
    dims: usize,
    _dir: PathBuf,
}

fn search_dims() -> usize {
    std::env::var("CLUST_SEARCH_DIMS")
        .ok()
        .and_then(|s| s.trim().parse::<usize>().ok())
        .map_or(STORE_DIMS, |d| d.clamp(8, STORE_DIMS))
}

fn spawn_bg<F: std::future::Future<Output = ()> + Send + 'static>(f: F) {
    if let Ok(h) = tokio::runtime::Handle::try_current() {
        h.spawn(f);
    } else {
        // opened outside a runtime: the worker gets its own thread and runtime
        std::thread::spawn(move || {
            if let Ok(rt) = tokio::runtime::Builder::new_current_thread().enable_all().build() {
                rt.block_on(f);
            }
        });
    }
}

impl SemanticIndex {
    /// Opens or creates the store under `dir`, loads the key (file, then env), starts the
    /// background embedding worker. Without a key the state is `Off` and nothing is sent.
    pub fn open(dir: PathBuf) -> anyhow::Result<std::sync::Arc<Self>> {
        let key = client::load_key();
        let has_key = key.is_some();
        let emb: Arc<dyn Embedder> = Arc::new(HttpEmbedder::new(client::embed_url(), key.unwrap_or_default()));
        Self::open_with(dir, emb, has_key, Tuning::default(), search_dims())
    }

    fn open_with(
        dir: PathBuf,
        embedder: Arc<dyn Embedder>,
        has_key: bool,
        tuning: Tuning,
        dims: usize,
    ) -> anyhow::Result<Arc<Self>> {
        let store = Store::open(&dir, dims)?;
        let sh = Shared::new(store, embedder, has_key, tuning);
        spawn_bg(worker::run(sh.clone()));
        Ok(Arc::new(Self { sh, cache: Arc::new(Mutex::new(QueryCache::default())), dims, _dir: dir }))
    }

    /// Queues units for embedding (only roles with `Role::embedded()`; others are ignored).
    /// Units already embedded with the same key and text are skipped.
    pub fn enqueue(&self, units: &[Unit]) {
        if self.sh.health.state() == SemanticState::Off {
            return;
        }
        let items: Vec<(DocMeta, String, u64)> = units
            .iter()
            .filter(|u| u.meta.role.embedded() && !u.text.trim().is_empty())
            .map(|u| (u.meta.clone(), u.text.clone(), text_hash(&u.text)))
            .collect();
        if !items.is_empty() {
            self.sh.enqueue(items);
        }
    }

    /// Removes every vector of a session (deleted or rewritten transcript).
    pub fn remove_session(&self, session_id: &str) {
        self.sh.remove_session(session_id);
    }

    /// Top `k` units by cosine similarity to the query that pass `filter`, best first.
    /// Waits at most `timeout` for the query vector; on timeout or failure returns no hits and
    /// the state that explains why. `extra_ok` lets the caller apply filters only it knows
    /// (archived sessions).
    pub async fn search(
        &self,
        query: &str,
        filter: &Filter,
        k: usize,
        timeout: Duration,
        extra_ok: &(dyn Fn(&DocMeta) -> bool + Send + Sync),
    ) -> (Vec<(DocMeta, f32)>, SemanticState) {
        let state = self.state();
        if state == SemanticState::Off || query.trim().is_empty() || k == 0 {
            return (Vec::new(), state);
        }
        if self.sh.store.read().unwrap().live() == 0 {
            return (Vec::new(), state);
        }
        let qv = match self.query_vector(query, timeout).await {
            Some(v) => v,
            None => return (Vec::new(), SemanticState::Unavailable),
        };
        let q = truncate_normalize(&qv, self.dims);
        let store = self.sh.store.read().unwrap();
        let hits = store.search(&q, filter, extra_ok, k);
        let out = hits.into_iter().map(|(row, s)| (store.meta(row).clone(), s)).collect();
        (out, SemanticState::On)
    }

    /// The query vector from the cache or the service, waiting at most `timeout`. A request that
    /// outlives the timeout still finishes and fills the cache, so the next try is instant.
    async fn query_vector(&self, query: &str, timeout: Duration) -> Option<Arc<Vec<f32>>> {
        if let Some(v) = self.cache.lock().unwrap().get(query) {
            return Some(v);
        }
        let health = &self.sh.health;
        if health.state() == SemanticState::Unavailable && !health.claim_probe() {
            return None;
        }
        let (tx, rx) = tokio::sync::oneshot::channel();
        let sh = self.sh.clone();
        let cache = self.cache.clone();
        let q = query.to_string();
        let start = {
            let mut c = cache.lock().unwrap();
            c.inflight.insert(q.clone(), ()).is_none()
        };
        if start {
            tokio::spawn(async move {
                let res = sh.embedder.embed(vec![format!("{QUERY_PREFIX}{q}")]).await;
                let out = match res {
                    Ok(mut ok) if ok.vectors.len() == 1 && ok.vectors[0].len() == STORE_DIMS => {
                        sh.health.on_success();
                        sh.record_usage(&ok);
                        let v = Arc::new(ok.vectors.remove(0));
                        cache.lock().unwrap().put(q.clone(), v.clone());
                        Some(v)
                    }
                    Ok(_) => {
                        sh.health.on_failure(&client::EmbedError::Malformed);
                        None
                    }
                    Err(e) => {
                        sh.health.on_failure(&e);
                        None
                    }
                };
                cache.lock().unwrap().inflight.remove(&q);
                let _ = tx.send(out);
            });
            tokio::time::timeout(timeout, rx).await.ok().and_then(|r| r.ok()).flatten()
        } else {
            // the same query is already on its way: poll the cache until the deadline
            let deadline = tokio::time::Instant::now() + timeout;
            loop {
                if let Some(v) = self.cache.lock().unwrap().get(query) {
                    return Some(v);
                }
                if tokio::time::Instant::now() >= deadline || !self.cache.lock().unwrap().inflight.contains_key(query) {
                    return self.cache.lock().unwrap().get(query);
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
        }
    }

    pub fn state(&self) -> SemanticState {
        self.sh.health.state()
    }

    pub fn stats(&self) -> SemanticStats {
        SemanticStats {
            vectors: self.sh.store.read().unwrap().live(),
            pending: self.sh.pending(),
            dims: self.dims,
            last_error: self.sh.health.last_error(),
        }
    }

    /// Requests, tokens and cost of this process (not in the contract; for status and tests).
    pub fn usage(&self) -> SemanticUsage {
        let u = &self.sh.usage;
        let l = |a: &std::sync::atomic::AtomicU64| a.load(std::sync::atomic::Ordering::Relaxed);
        SemanticUsage {
            requests: l(&u.requests),
            units: l(&u.units),
            tokens: l(&u.tokens),
            cost_usd: l(&u.cost_micro) as f64 / 1e6,
            dropped: l(&u.dropped),
        }
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod latency;
#[cfg(test)]
mod smoke;
