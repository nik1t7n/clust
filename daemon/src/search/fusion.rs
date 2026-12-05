//! Reciprocal rank fusion of ranked lists (docs/SEARCH.md, "Fusion").

use std::collections::HashMap;

use super::types::Source;

/// Constant of RRF: score = sum 1 / (K + rank), rank from 1.
pub const RRF_K: f32 = 60.0;

/// Fuses ranked lists of unit keys, each with its weight. Returns keys by fused score, each with
/// the signals that found it.
pub fn rrf(lists: &[(Source, f32, Vec<String>)]) -> Vec<(String, f32, Vec<Source>)> {
    let mut acc: HashMap<&str, (f32, Vec<Source>)> = HashMap::new();
    for (src, w, keys) in lists {
        for (i, k) in keys.iter().enumerate() {
            let e = acc.entry(k.as_str()).or_insert((0.0, Vec::new()));
            e.0 += w / (RRF_K + (i as f32 + 1.0));
            if !e.1.contains(src) {
                e.1.push(*src);
            }
        }
    }
    let mut out: Vec<(String, f32, Vec<Source>)> =
        acc.into_iter().map(|(k, (s, v))| (k.to_string(), s, v)).collect();
    out.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn agreement_wins() {
        let r = rrf(&[
            (Source::Words, 1.0, vec!["a".into(), "b".into()]),
            (Source::Meaning, 1.0, vec!["b".into(), "c".into()]),
        ]);
        assert_eq!(r[0].0, "b");
        assert_eq!(r[0].2.len(), 2);
    }
}
