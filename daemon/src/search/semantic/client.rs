//! The embedding service client. One call is one HTTP attempt, hedged by a duplicate when it
//! stalls; retries, backoff and the state
//! machine live in the worker, so a fake embedder can drive every failure in tests.
//!
//! The key is never logged and never appears in an error: errors carry HTTP status codes only.

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::time::Duration;

use serde::Deserialize;

/// Dimensions requested from the service and stored on disk.
pub const STORE_DIMS: usize = 1024;
pub const MODEL: &str = "qwen/qwen3-embedding-8b";
pub const DEFAULT_URL: &str = "https://openrouter.ai/api/v1/embeddings";

#[derive(Debug, Clone, PartialEq)]
pub enum EmbedError {
    /// 401 / 402 / 403: the key or the credit is the problem.
    Auth(u16),
    /// 429, 5xx, network down, timeout: worth retrying later.
    Transient { status: Option<u16>, retry_after: Option<Duration> },
    /// Another 4xx: this input (or batch) is not acceptable.
    Rejected(u16),
    /// The body was not what we asked for.
    Malformed,
}

impl std::fmt::Display for EmbedError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            EmbedError::Auth(c) | EmbedError::Rejected(c) => write!(f, "HTTP {c}"),
            EmbedError::Transient { status: Some(c), .. } => write!(f, "HTTP {c}"),
            EmbedError::Transient { status: None, .. } => write!(f, "network error"),
            EmbedError::Malformed => write!(f, "malformed response"),
        }
    }
}

#[derive(Debug, Default)]
pub struct EmbedOk {
    pub vectors: Vec<Vec<f32>>,
    pub tokens: u64,
    /// Dollars, when the service reports it.
    pub cost: f64,
}

pub type BoxFut<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// Turns texts into `STORE_DIMS`-long vectors. Queries arrive with their instruct prefix already
/// applied by the caller.
pub trait Embedder: Send + Sync + 'static {
    fn embed(&self, inputs: Vec<String>) -> BoxFut<Result<EmbedOk, EmbedError>>;
}

pub struct HttpEmbedder {
    client: reqwest::Client,
    url: String,
    key: String,
}

#[derive(Deserialize)]
struct Resp {
    data: Vec<Item>,
    usage: Option<Usage>,
}
#[derive(Deserialize)]
struct Item {
    index: usize,
    embedding: Vec<f32>,
}
#[derive(Deserialize)]
struct Usage {
    prompt_tokens: Option<u64>,
    total_tokens: Option<u64>,
    cost: Option<f64>,
}

impl HttpEmbedder {
    pub fn new(url: String, key: String) -> Self {
        let client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(30))
            .pool_max_idle_per_host(8)
            .build()
            .expect("http client");
        Self { client, url, key }
    }
}

impl Embedder for HttpEmbedder {
    fn embed(&self, inputs: Vec<String>) -> BoxFut<Result<EmbedOk, EmbedError>> {
        let client = self.client.clone();
        let url = self.url.clone();
        let key = self.key.clone();
        Box::pin(async move {
            let n = inputs.len();
            let body = serde_json::json!({"model": MODEL, "input": inputs, "dimensions": STORE_DIMS});
            // Measured 2026-12-04 on every provider of this model: a request either answers in
            // 1-5 s or stalls for about a minute. A stalled request is hedged by a duplicate
            // after the healthy time is clearly over, and the first success wins; the
            // duplicate costs only on a stall.
            let first = post_once(&client, &url, &key, &body, n);
            tokio::pin!(first);
            let hedge_after = if n <= 1 { HEDGE_QUERY } else { HEDGE_BATCH };
            tokio::select! {
                r = &mut first => return r,
                _ = tokio::time::sleep(hedge_after) => {}
            }
            let second = post_once(&client, &url, &key, &body, n);
            tokio::pin!(second);
            tokio::select! {
                r = &mut first => if r.is_ok() { r } else { second.await },
                r = &mut second => if r.is_ok() { r } else { first.await },
            }
        })
    }
}

/// When a single-input request (a query) gets its duplicate.
const HEDGE_QUERY: Duration = Duration::from_millis(1500);
/// When a batch request gets its duplicate.
const HEDGE_BATCH: Duration = Duration::from_secs(10);

/// One HTTP attempt.
async fn post_once(
    client: &reqwest::Client,
    url: &str,
    key: &str,
    body: &serde_json::Value,
    n: usize,
) -> Result<EmbedOk, EmbedError> {
        let resp = match client.post(url).bearer_auth(key).json(body).send().await {
            Ok(r) => r,
            Err(_) => return Err(EmbedError::Transient { status: None, retry_after: None }),
        };
        let status = resp.status().as_u16();
        if !(200..300).contains(&status) {
            let retry_after = resp
                .headers()
                .get("retry-after")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.trim().parse::<u64>().ok())
                .map(Duration::from_secs);
            return Err(match status {
                401 | 402 | 403 => EmbedError::Auth(status),
                408 | 425 | 429 | 500..=599 => EmbedError::Transient { status: Some(status), retry_after },
                _ => EmbedError::Rejected(status),
            });
        }
        let parsed: Resp = match resp.json().await {
            Ok(p) => p,
            Err(e) if e.is_decode() && !e.is_timeout() && !e.is_body() => return Err(EmbedError::Malformed),
            Err(_) => return Err(EmbedError::Transient { status: None, retry_after: None }),
        };
        let mut items = parsed.data;
        items.sort_by_key(|i| i.index);
        if items.len() != n || items.iter().any(|i| i.embedding.len() != STORE_DIMS) {
            return Err(EmbedError::Malformed);
        }
        let u = parsed.usage;
        let tokens = u.as_ref().and_then(|u| u.prompt_tokens.or(u.total_tokens)).unwrap_or(0);
        let cost = u.as_ref().and_then(|u| u.cost).unwrap_or(0.0);
        Ok(EmbedOk { vectors: items.into_iter().map(|i| i.embedding).collect(), tokens, cost })
}

/// The key from `~/.claude-native/secrets/openrouter-key`, else `OPENROUTER_API_KEY`.
pub fn load_key() -> Option<String> {
    let file: Option<PathBuf> = dirs::home_dir().map(|h| h.join(".claude-native/secrets/openrouter-key"));
    let from_file = file.and_then(|p| std::fs::read_to_string(p).ok()).map(|s| s.trim().to_string());
    from_file
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("OPENROUTER_API_KEY").ok().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()))
}

pub fn embed_url() -> String {
    std::env::var("CLUST_EMBED_URL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| DEFAULT_URL.to_string())
}
