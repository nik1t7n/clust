//! Wrong keyboard layout ("ghbdtn" typed for "привет", "дфнщге" for "layout").
//!
//! Each whitespace-separated piece of the query is retyped on the other layout through the key
//! map below, which is the physical keyboard (US QWERTY and Russian JCUKEN share key positions),
//! not a list of words. Which reading is meant is decided by the index itself: a piece is
//! replaced only when its retyped words occur in clearly more units than the words as typed.
//! So "API", "tantivy" or a session id stay as they are, and a phrase typed half in the wrong
//! layout is fixed piece by piece. A handful of document-frequency lookups: microseconds.

use std::collections::HashMap;
use std::sync::OnceLock;

use super::analyze;

/// Key pairs: the character a key gives on the US layout, then on the Russian layout. Both the
/// PC and the macOS Russian layouts are covered for the keys where they differ (ё).
const KEYS: &[(&str, &str)] = &[
    ("qwertyuiop[]", "йцукенгшщзхъ"),
    ("asdfghjkl;'", "фывапролджэ"),
    ("zxcvbnm,.", "ячсмитьбю"),
    ("QWERTYUIOP{}", "ЙЦУКЕНГШЩЗХЪ"),
    ("ASDFGHJKL:\"", "ФЫВАПРОЛДЖЭ"),
    ("ZXCVBNM<>", "ЯЧСМИТЬБЮ"),
    ("`~", "ёЁ"),
];

struct Maps {
    lat_to_cyr: HashMap<char, char>,
    cyr_to_lat: HashMap<char, char>,
}

fn maps() -> &'static Maps {
    static M: OnceLock<Maps> = OnceLock::new();
    M.get_or_init(|| {
        let mut lat_to_cyr = HashMap::new();
        let mut cyr_to_lat = HashMap::new();
        for (lat, cyr) in KEYS {
            for (l, c) in lat.chars().zip(cyr.chars()) {
                lat_to_cyr.insert(l, c);
                cyr_to_lat.insert(c, l);
            }
        }
        Maps { lat_to_cyr, cyr_to_lat }
    })
}

/// A retyped piece must be this many times more frequent (in units, +1 smoothing) than the
/// piece as typed. High enough that a real but rare word is never "corrected" into a common
/// one by accident, low enough that a word met a few times in history is found.
const MIN_GAIN: f64 = 4.0;

/// The piece retyped on the other layout, or None when the piece has no letters to retype.
/// Direction follows the piece's letters: mostly Latin goes to Cyrillic and back.
fn retype(piece: &str) -> Option<String> {
    let m = maps();
    let (mut lat, mut cyr) = (0usize, 0usize);
    for c in piece.chars() {
        if c.is_ascii_alphabetic() {
            lat += 1;
        } else if m.cyr_to_lat.contains_key(&c) {
            cyr += 1;
        }
    }
    if lat == 0 && cyr == 0 {
        return None;
    }
    let map = if lat >= cyr { &m.lat_to_cyr } else { &m.cyr_to_lat };
    Some(piece.chars().map(|c| *map.get(&c).unwrap_or(&c)).collect())
}

/// How well a piece reads in the index: the least frequent of its words (a reading is only as
/// good as its rarest word). Zero when a word never occurs.
fn support(piece: &str, df: &dyn Fn(&str) -> u64) -> Option<u64> {
    let terms = analyze::analyze_words(piece);
    if terms.is_empty() {
        return None;
    }
    terms.iter().map(|t| df(&t.term)).min()
}

/// The query with wrong-layout pieces retyped, or None when nothing changes. `df` returns the
/// number of indexed units that contain an analyzed term.
pub fn correct(query: &str, df: &dyn Fn(&str) -> u64) -> Option<String> {
    let mut out = String::with_capacity(query.len());
    let mut changed = false;
    let mut rest = query;
    while !rest.is_empty() {
        let ws = rest.find(|c: char| !c.is_whitespace()).unwrap_or(rest.len());
        out.push_str(&rest[..ws]);
        rest = &rest[ws..];
        let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
        let piece = &rest[..end];
        rest = &rest[end..];
        if piece.is_empty() {
            continue;
        }
        match best_reading(piece, df) {
            Some(fixed) => {
                out.push_str(&fixed);
                changed = true;
            }
            None => out.push_str(piece),
        }
    }
    changed.then_some(out)
}

/// The retyped reading of one piece when the index clearly prefers it.
fn best_reading(piece: &str, df: &dyn Fn(&str) -> u64) -> Option<String> {
    let typed = support(piece, df).unwrap_or(0);
    // Trailing punctuation is ambiguous ("ghbdtn," is "привет," or "приветб"): try the piece
    // retyped whole and retyped with its trailing non-letters kept as typed.
    let core_end = piece.trim_end_matches(|c: char| !c.is_alphanumeric()).len();
    let mut candidates: Vec<String> = Vec::with_capacity(2);
    if let Some(whole) = retype(piece) {
        candidates.push(whole);
    }
    if core_end > 0 && core_end < piece.len() {
        if let Some(core) = retype(&piece[..core_end]) {
            candidates.push(format!("{core}{}", &piece[core_end..]));
        }
    }
    let (best, score) = candidates
        .into_iter()
        .filter(|c| c != piece)
        .filter_map(|c| support(&c, df).map(|s| (c, s)))
        .max_by_key(|(_, s)| *s)?;
    (score > 0 && (score as f64 + 1.0) >= MIN_GAIN * (typed as f64 + 1.0)).then_some(best)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A toy index: the analyzed terms of these texts, each in `n` units.
    fn df_of(texts: &[(&str, u64)]) -> impl Fn(&str) -> u64 {
        let mut m: HashMap<String, u64> = HashMap::new();
        for (t, n) in texts {
            for w in analyze::analyze_words(t) {
                *m.entry(w.term).or_default() += n;
            }
        }
        move |t: &str| *m.get(t).unwrap_or(&0)
    }

    #[test]
    fn latin_typed_for_cyrillic() {
        let df = df_of(&[("привет как дела", 50)]);
        assert_eq!(correct("ghbdtn", &df).as_deref(), Some("привет"));
        assert_eq!(correct("Ghbdtn", &df).as_deref(), Some("Привет"));
        // a letter that sits on a punctuation key (ж on ';', б on ',', э on '\'')
        let df = df_of(&[("уже обед этап", 50)]);
        assert_eq!(correct("e;t", &df).as_deref(), Some("уже"));
        assert_eq!(correct("j,ts", &df), None);
        assert_eq!(correct("j,tl", &df).as_deref(), Some("обед"));
        assert_eq!(correct("'nfg", &df).as_deref(), Some("этап"));
    }

    #[test]
    fn cyrillic_typed_for_latin() {
        let df = df_of(&[("layout render daemon", 30)]);
        assert_eq!(correct("дфнщге", &df).as_deref(), Some("layout"));
    }

    #[test]
    fn mixed_phrase_fixed_piece_by_piece() {
        let df = df_of(&[("привет tantivy индекс", 20)]);
        assert_eq!(correct("ghbdtn tantivy bylprc", &df).as_deref(), Some("привет tantivy bylprc"));
        assert_eq!(correct("ghbdtn tantivy byltrc", &df).as_deref(), Some("привет tantivy индекс"));
    }

    #[test]
    fn real_words_and_ids_stay() {
        // "API" retyped is "ФЗШ"; a rare real word is not traded for a common one
        let df = df_of(&[("API tantivy", 5), ("привет", 100), ("ghbdtn", 50)]);
        assert_eq!(correct("API tantivy", &df), None);
        assert_eq!(correct("ghbdtn", &df), None);
        assert_eq!(correct("803ce5f6", &df), None);
        assert_eq!(correct("", &df), None);
    }

    #[test]
    fn trailing_punctuation() {
        let df = df_of(&[("привет", 40)]);
        assert_eq!(correct("ghbdtn,", &df).as_deref(), Some("привет,"));
        assert_eq!(correct("ghbdtn?", &df).as_deref(), Some("привет?"));
    }
}
