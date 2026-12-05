//! Request latency by batch shape and by parallelism, to choose batch size and concurrency.
//! `cargo test --release smoke_latency -- --ignored --nocapture` (costs well under a cent).

use std::sync::Arc;
use std::time::Instant;

use super::client::{self, Embedder, HttpEmbedder};

fn doc(words: usize, j: usize) -> String {
    (0..words)
        .map(|i| format!("слово{} пример текста про данные и отчёты {}", i % 97, i + j))
        .collect::<Vec<_>>()
        .join(" ")
}

#[tokio::test]
#[ignore]
async fn smoke_latency() {
    let emb = Arc::new(HttpEmbedder::new(client::embed_url(), client::load_key().expect("key")));
    for (n, words) in [(1usize, 40usize), (8, 40), (32, 40), (1, 150), (8, 150), (16, 150)] {
        let inputs: Vec<String> = (0..n).map(|j| doc(words, j)).collect();
        let t = Instant::now();
        let r = emb.embed(inputs).await;
        println!(
            "one request: {n} inputs x {words} words -> {} tokens {} in {:.2}s",
            r.as_ref().map(|_| "ok".to_string()).unwrap_or_else(|e| e.to_string()),
            r.as_ref().map_or(0, |o| o.tokens),
            t.elapsed().as_secs_f64()
        );
    }
    for (par, n, words) in [(2usize, 8usize, 150usize), (4, 8, 150), (4, 4, 150), (6, 4, 150)] {
        let t = Instant::now();
        let futs: Vec<_> = (0..par)
            .map(|p| {
                let e = emb.clone();
                let inputs: Vec<String> = (0..n).map(|j| doc(words, p * 100 + j)).collect();
                tokio::spawn(async move {
                    let s = Instant::now();
                    (e.embed(inputs).await, s.elapsed().as_secs_f64())
                })
            })
            .collect();
        let mut tokens = 0;
        let mut lat = Vec::new();
        let mut errs = Vec::new();
        for f in futs {
            let (r, l) = f.await.unwrap();
            lat.push(l);
            match r {
                Ok(o) => tokens += o.tokens,
                Err(e) => errs.push(e.to_string()),
            }
        }
        lat.sort_by(|a, b| a.partial_cmp(b).unwrap());
        let total = t.elapsed().as_secs_f64();
        println!(
            "parallel {par} x ({n} inputs x {words} words): total {total:.2}s, {tokens} tokens ({:.0} tok/s), latency min {:.1}s max {:.1}s, errors {errs:?}",
            tokens as f64 / total,
            lat[0],
            lat[lat.len() - 1]
        );
    }
}
