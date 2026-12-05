//! Masks long high-entropy tokens (keys, tokens, hashes) before text leaves the machine.
//!
//! A structural rule, no provider names or prefixes: a candidate is a maximal run of characters
//! from the base64 / base64url alphabet plus `-_+/`. It is masked when it is long enough and
//! either a hex digest (hex digits only, at least one digit and one letter, 32+ long) or a mix
//! of at least two character classes (lower, upper, digit) whose Shannon entropy is close to the
//! ceiling of a random string of that length and alphabet. Natural text, paths, URLs, slugs and
//! identifiers have a much lower entropy ratio and pass through.

use std::borrow::Cow;

const MASK: &str = "<redacted>";
/// Shortest candidate (in characters) that can be a secret.
const MIN_LEN: usize = 20;
const HEX_MIN_LEN: usize = 32;

fn is_cand(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '+' | '/')
}

fn is_edge_sep(c: char) -> bool {
    matches!(c, '-' | '_' | '+' | '/')
}

/// Whether a token (already trimmed of separators at its edges) looks like a secret.
fn looks_secret(tok: &str) -> bool {
    let n = tok.chars().count();
    if n < MIN_LEN {
        return false;
    }
    let (mut lower, mut upper, mut digit, mut sym) = (false, false, false, false);
    let mut counts = [0u32; 128];
    let mut hex_only = true;
    let mut hex_letter = false;
    for c in tok.chars() {
        counts[c as usize & 127] += 1;
        if c.is_ascii_lowercase() {
            lower = true;
        } else if c.is_ascii_uppercase() {
            upper = true;
        } else if c.is_ascii_digit() {
            digit = true;
        } else {
            sym = true;
        }
        if !c.is_ascii_hexdigit() {
            hex_only = false;
        } else if c.is_ascii_alphabetic() {
            hex_letter = true;
        }
    }
    if hex_only {
        return n >= HEX_MIN_LEN && digit && hex_letter;
    }
    let mix = lower as u32 + upper as u32 + digit as u32;
    let nf = n as f64;
    let h: f64 = counts
        .iter()
        .filter(|&&c| c > 0)
        .map(|&c| {
            let p = c as f64 / nf;
            -p * p.log2()
        })
        .sum();
    let digit_share = tok.chars().filter(|c| c.is_ascii_digit()).count() as f64 / nf;
    let _ = sym;
    // Random strings gain entropy with length (4.0 bits at 20 chars, 4.8 at 60, 5.3 at 80) while
    // names, paths and slugs stay near 3.9-4.3 at any length, so the bar rises with length and
    // the class requirement relaxes: short tokens need all three classes, mid-length ones a
    // healthy share of digits, long ones only a mix.
    if n >= 50 {
        mix >= 2 && h >= 4.4
    } else if n >= 32 {
        h >= 4.0 && (mix == 3 || (digit && mix >= 2 && digit_share >= 0.15))
    } else {
        mix == 3 && h >= 3.6
    }
}

/// Pushes `core` with secret parts masked; returns whether anything was. The whole token is
/// tried first, then each alphanumeric segment on its own (a secret behind a prefix like `sk-`).
fn mask_plain(core: &str, out: &mut String) -> bool {
    if looks_secret(core) {
        out.push_str(MASK);
        return true;
    }
    let mut masked = false;
    let bytes = core.as_bytes();
    let mut seg_start = 0;
    for i in 0..=bytes.len() {
        if i == bytes.len() || !bytes[i].is_ascii_alphanumeric() {
            let seg = &core[seg_start..i];
            if looks_secret(seg) {
                out.push_str(MASK);
                masked = true;
            } else {
                out.push_str(seg);
            }
            if i < bytes.len() {
                out.push(bytes[i] as char);
            }
            seg_start = i + 1;
        }
    }
    masked
}

/// Pushes `run` with secret parts masked. A run with `/` is a path or URL path or base64: its
/// components are judged one by one (a random tail after a long path), and only when none is
/// secret on its own is the whole run judged (base64 split by its own slashes).
fn handle_run(run: &str, out: &mut String) {
    let core_start = run.find(|c| !is_edge_sep(c)).unwrap_or(run.len());
    let core_end = run
        .rfind(|c: char| !is_edge_sep(c))
        .map_or(core_start, |i| i + 1)
        .max(core_start);
    let (head, rest) = run.split_at(core_start);
    let (core, tail) = rest.split_at(core_end - core_start);
    out.push_str(head);
    if core.contains('/') {
        let mut tmp = String::with_capacity(core.len());
        let mut any = false;
        for (i, comp) in core.split('/').enumerate() {
            if i > 0 {
                tmp.push('/');
            }
            any |= mask_plain(comp, &mut tmp);
        }
        if any {
            out.push_str(&tmp);
        } else if looks_secret(core) {
            out.push_str(MASK);
        } else {
            out.push_str(core);
        }
    } else {
        mask_plain(core, out);
    }
    out.push_str(tail);
}

/// Returns the text with secret-looking tokens replaced by a fixed placeholder.
pub fn redact(text: &str) -> Cow<'_, str> {
    // Fast exit: nothing can qualify without a 20-long run of candidate characters.
    let mut run = 0usize;
    let mut any = false;
    for c in text.chars() {
        if is_cand(c) {
            run += 1;
            if run >= MIN_LEN {
                any = true;
                break;
            }
        } else {
            run = 0;
        }
    }
    if !any {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(text.len());
    let mut start: Option<usize> = None;
    for (i, c) in text.char_indices() {
        match (is_cand(c), start) {
            (true, None) => start = Some(i),
            (false, Some(s)) => {
                handle_run(&text[s..i], &mut out);
                start = None;
                out.push(c);
            }
            (false, None) => out.push(c),
            _ => {}
        }
    }
    if let Some(s) = start {
        handle_run(&text[s..], &mut out);
    }
    Cow::Owned(out)
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;

    pub struct Rng(pub u64);
    impl Rng {
        pub fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        pub fn string(&mut self, alphabet: &str, n: usize) -> String {
            let a: Vec<char> = alphabet.chars().collect();
            (0..n).map(|_| a[(self.next() % a.len() as u64) as usize]).collect()
        }
    }

    const B62: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    const B64URL: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const B64: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const HEX: &str = "0123456789abcdef";

    #[test]
    fn random_secrets_are_masked() {
        let mut r = Rng(0x9E3779B97F4A7C15);
        let mut missed = Vec::new();
        for i in 0..400usize {
            let (alpha, n) = match i % 6 {
                0 => (B62, 24 + (i % 40)),
                1 => (B62, 40 + (i % 60)),
                2 => (B64URL, 43),
                3 => (B64, 44 + (i % 30)),
                4 => (HEX, [32, 40, 64][i % 3]),
                _ => (B62, 20 + (i % 6)),
            };
            let secret = r.string(alpha, n);
            let prefix = if i % 4 == 0 {
                "sk-live-v1-"
            } else if i % 4 == 1 {
                "tok_"
            } else {
                ""
            };
            let text = format!("use {prefix}{secret} for the call");
            let out = redact(&text);
            if out.contains(&secret[secret.len().min(12)..]) || !out.contains(MASK) {
                missed.push((i, n));
            }
        }
        // random strings of 20-25 characters are the least separable from names; a small miss is allowed
        assert!(missed.iter().all(|&(_, n)| n < 26), "missed: {missed:?}");
        assert!(missed.len() < 14, "missed too many: {missed:?}");
    }

    #[test]
    fn key_in_assignment_and_json() {
        let mut r = Rng(42);
        let s = r.string(B62, 48);
        let t = format!("API_KEY={s}\n{{\"token\":\"{s}\"}}\nAuthorization: Bearer {s}");
        let out = redact(&t);
        assert!(!out.contains(&s[8..30]));
        assert_eq!(out.matches(MASK).count(), 3);
        assert!(out.contains("API_KEY=") && out.contains("\"token\":\""));
    }

    #[test]
    fn secret_tail_after_long_path() {
        let mut r = Rng(7);
        let s = r.string(B62, 40);
        let t = format!("/Users/someone/Projects/application-name/config/{s}");
        let out = redact(&t);
        assert!(out.starts_with("/Users/someone/Projects/application-name/config/"));
        assert!(out.contains(MASK) && !out.contains(&s[5..25]));
    }

    #[test]
    fn ordinary_text_survives() {
        let keep = [
            "internationalization and Pneumonoultramicroscopicsilicovolcanoconiosis are long words",
            "/Users/someone/Projects/clust/daemon/src/search/semantic/redact.rs",
            "https://github.com/anthropics/claude-code/blob/main/docs/some-long-page-name/index.html#section-two",
            "SemanticIndexQueueWorkerHandleFactory and getUserAccountSessionManagerFactoryInstance",
            "claude-native-session-search-semantic-layer-2026-12-04-final-report-v2",
            "session 3f2b8c1e-9d4a-4b7e-8a15-0c6d2e9f1a77 started",
            "commit abc1234 and def56789ab fixed it",
            "NSAttributedStringKeyForegroundColorAttributeNameTranslation",
            "tools/search/gold.jsonl and tools/re/zoomlint.py and app/build-app.sh",
            "число 12345678901234567890123456789012345 длинное и слова длинные без пробелов",
            "the_quick_brown_fox_jumps_over_the_lazy_dog_and_keeps_running_forever",
            "com.apple.security.application-groups.some.very.long.identifier.name",
            "~/.claude-native/secrets/openrouter-key and CLUST_SEARCH_DIMS environment",
            "2026-12-04T10:20:30.123456+00:00 timestamp",
            "feature/audit-stage1-parity-extractor-lexical-index-and-more-things",
        ];
        for t in keep {
            assert_eq!(redact(t), t, "changed: {t}");
        }
    }

    #[test]
    fn long_hash_masked_short_kept() {
        let h40 = "da39a3ee5e6b4b0d3255bfef95601890afd80709";
        let t = format!("commit {h40} and 7e3f9a1");
        let out = redact(&t);
        assert!(!out.contains(h40) && out.contains("7e3f9a1"));
    }
}
