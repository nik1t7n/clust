//! Text analysis shared by the index, the query and the highlighter, so all three agree.
//!
//! Words: runs of letters and digits, lowercased. A run that is camelCase or mixes letters and
//! digits is emitted whole and as its parts (`loadTranscript` -> `loadtranscript`, `load`,
//! `transcript`); `_ - . / :` and every other symbol separate runs, so identifiers and paths
//! split into their words. Cyrillic tokens are stemmed with the Russian stemmer, Latin tokens
//! with the English one (the script of the token picks the stemmer; no word lists). Runs longer
//! than `MAX_WORD_BYTES` (hashes, base64, keys) are not words.
//!
//! Trigrams: lowercased text with whitespace collapsed, every window of 3 chars.

use rust_stemmers::{Algorithm, Stemmer};
use tantivy::tokenizer::{BoxTokenStream, Token, TokenStream, Tokenizer};

pub const MAX_WORD_BYTES: usize = 96;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WordTok {
    /// Stemmed token text (the indexed term).
    pub term: String,
    /// Byte offsets of the source run in the text.
    pub from: usize,
    pub to: usize,
}

fn is_cyrillic(c: char) -> bool {
    ('\u{0400}'..='\u{052F}').contains(&c)
}

thread_local! {
    static RU: Stemmer = Stemmer::create(Algorithm::Russian);
    static EN: Stemmer = Stemmer::create(Algorithm::English);
}

/// Lowercase, fold `ё` to `е`, stem by script.
fn norm_term(raw: &str) -> String {
    let mut lower = String::with_capacity(raw.len());
    for c in raw.chars() {
        match c {
            'ё' | 'Ё' => lower.push('е'),
            _ => lower.extend(c.to_lowercase()),
        }
    }
    if lower.chars().any(is_cyrillic) {
        RU.with(|s| s.stem(&lower).into_owned())
    } else if lower.len() > 3 && lower.bytes().all(|b| b.is_ascii_lowercase()) {
        EN.with(|s| s.stem(&lower).into_owned())
    } else {
        lower
    }
}

/// Splits a run at camelCase and letter/digit boundaries. Returns byte ranges.
fn parts(run: &str) -> Vec<(usize, usize)> {
    let cs: Vec<(usize, char)> = run.char_indices().collect();
    let mut cuts: Vec<usize> = Vec::new(); // indexes into cs where a new part starts
    for k in 1..cs.len() {
        let (p, c) = (cs[k - 1].1, cs[k].1);
        let case_edge = p.is_lowercase() && c.is_uppercase();
        let digit_edge = p.is_alphabetic() != c.is_alphabetic() && (p.is_numeric() || c.is_numeric());
        if case_edge || digit_edge {
            cuts.push(k);
        } else if k >= 2 && p.is_uppercase() && c.is_lowercase() && cs[k - 2].1.is_uppercase() {
            // "HTTPServer": the last capital of an acronym starts the next word
            cuts.push(k - 1);
        }
    }
    let mut out = Vec::new();
    let mut start = 0;
    for k in cuts {
        if cs[k].0 > start {
            out.push((start, cs[k].0));
            start = cs[k].0;
        }
    }
    out.push((start, run.len()));
    out
}

/// Word tokens of a text.
pub fn analyze_words(text: &str) -> Vec<WordTok> {
    let mut out = Vec::new();
    let mut run_start: Option<usize> = None;
    let flush = |a: usize, b: usize, out: &mut Vec<WordTok>| {
        let run = &text[a..b];
        if run.len() > MAX_WORD_BYTES {
            return;
        }
        let ps = parts(run);
        if ps.len() > 1 {
            out.push(WordTok { term: norm_term(run), from: a, to: b });
            for (x, y) in ps {
                push_word(&run[x..y], a + x, a + y, out);
            }
        } else {
            push_word(run, a, b, out);
        }
    };
    for (i, c) in text.char_indices() {
        if c.is_alphanumeric() {
            if run_start.is_none() {
                run_start = Some(i);
            }
        } else if let Some(a) = run_start.take() {
            flush(a, i, &mut out);
        }
    }
    if let Some(a) = run_start {
        flush(a, text.len(), &mut out);
    }
    out
}

fn push_word(w: &str, from: usize, to: usize, out: &mut Vec<WordTok>) {
    // a lone letter is noise; a lone digit is not
    if w.chars().count() == 1 && !w.chars().next().map_or(false, |c| c.is_numeric()) {
        return;
    }
    out.push(WordTok { term: norm_term(w), from, to });
}

/// Normalized text the trigrams are cut from: lowercase, `ё` -> `е`, whitespace runs -> one space.
pub fn trigram_base(text: &str) -> Vec<char> {
    let mut out: Vec<char> = Vec::with_capacity(text.len());
    let mut last_space = true;
    for c in text.chars() {
        if c.is_whitespace() {
            if !last_space {
                out.push(' ');
            }
            last_space = true;
            continue;
        }
        last_space = false;
        match c {
            'ё' | 'Ё' => out.push('е'),
            _ => out.extend(c.to_lowercase()),
        }
    }
    while out.last() == Some(&' ') {
        out.pop();
    }
    out
}

/// Trigram terms of a text, in order, with the char index each starts at in `trigram_base`.
pub fn trigrams(text: &str) -> Vec<String> {
    let base = trigram_base(text);
    base.windows(3).map(|w| w.iter().collect::<String>()).collect()
}

// ---- tantivy tokenizers: the index and the query parser use the same analysis ----

#[derive(Clone, Default)]
pub struct WordsTokenizer;
#[derive(Clone, Default)]
pub struct TrigramTokenizer;

pub struct VecStream {
    tokens: Vec<Token>,
    idx: usize,
}

impl TokenStream for VecStream {
    fn advance(&mut self) -> bool {
        if self.idx < self.tokens.len() {
            self.idx += 1;
            true
        } else {
            false
        }
    }
    fn token(&self) -> &Token {
        &self.tokens[self.idx - 1]
    }
    fn token_mut(&mut self) -> &mut Token {
        &mut self.tokens[self.idx - 1]
    }
}

impl Tokenizer for WordsTokenizer {
    type TokenStream<'a> = VecStream;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> VecStream {
        let tokens = analyze_words(text)
            .into_iter()
            .enumerate()
            .map(|(i, t)| Token {
                offset_from: t.from,
                offset_to: t.to,
                position: i,
                text: t.term,
                position_length: 1,
            })
            .collect();
        VecStream { tokens, idx: 0 }
    }
}

impl Tokenizer for TrigramTokenizer {
    type TokenStream<'a> = VecStream;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> VecStream {
        let tokens = trigrams(text)
            .into_iter()
            .enumerate()
            .map(|(i, t)| Token { offset_from: i, offset_to: i + 3, position: i, text: t, position_length: 1 })
            .collect();
        VecStream { tokens, idx: 0 }
    }
}

#[allow(unused)]
fn _assert_box(_: BoxTokenStream) {}

#[cfg(test)]
mod tests {
    use super::*;

    fn terms(s: &str) -> Vec<String> {
        analyze_words(s).into_iter().map(|t| t.term).collect()
    }

    #[test]
    fn russian_and_english_inflections_meet() {
        assert_eq!(terms("диктовка"), terms("диктовку"));
        assert_eq!(terms("Прокрутка")[0], terms("прокрутки")[0]);
        assert_eq!(terms("searching"), terms("searched"));
        assert_eq!(terms("ёжик"), terms("ежик"));
    }

    #[test]
    fn identifiers_and_paths_split() {
        let t = terms("loadTranscript");
        assert!(t.contains(&norm_term("loadTranscript")) && t.contains(&norm_term("load")) && t.contains(&norm_term("transcript")));
        let t = terms("get_transcript src/search/mod.rs");
        for w in ["get", "transcript", "src", "search", "mod", "rs"] {
            assert!(t.contains(&norm_term(w)), "{w} in {t:?}");
        }
        let t = terms("HTTPServer2");
        assert!(t.contains(&"http".to_string()) && t.contains(&norm_term("server")) && t.contains(&"2".to_string()), "{t:?}");
    }

    #[test]
    fn long_runs_are_not_words() {
        let h = "a1b2c3d4".repeat(20);
        assert!(terms(&h).is_empty());
    }

    #[test]
    fn offsets_point_into_the_text() {
        let s = "Привет, loadTranscript!";
        for t in analyze_words(s) {
            assert!(s.is_char_boundary(t.from) && s.is_char_boundary(t.to));
        }
    }

    #[test]
    fn trigrams_cross_spaces_and_fold_case() {
        assert_eq!(trigrams("AbCd  e"), vec!["abc", "bcd", "cd ", "d e"]);
        assert!(trigrams("ab").is_empty());
    }
}
