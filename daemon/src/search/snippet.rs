//! Snippets and highlights: about 240 chars of a unit around the densest cluster of matches,
//! highlights as `(start, len)` in Unicode scalar values of the snippet.

use std::collections::HashSet;

use super::analyze::analyze_words;

pub const SNIPPET_CHARS: usize = 240;

fn fold_char(c: char) -> char {
    match c {
        'ё' | 'Ё' => 'е',
        c if c.is_whitespace() => ' ',
        c => c.to_lowercase().next().unwrap_or(c),
    }
}

/// The query as it is searched for as a substring: folded, whitespace runs collapsed.
pub fn fold_query(q: &str) -> Vec<char> {
    let mut out: Vec<char> = Vec::new();
    for c in q.trim().chars() {
        let f = fold_char(c);
        if f == ' ' && out.last() == Some(&' ') {
            continue;
        }
        out.push(f);
    }
    out
}

/// Match ranges `[start, end)` in chars of `text`.
fn matches(text: &str, chars: &[char], qterms: &HashSet<String>, needles: &[Needle]) -> Vec<(usize, usize)> {
    let mut out: Vec<(usize, usize)> = Vec::new();
    if !qterms.is_empty() {
        // byte -> char index
        let mut b2c = vec![0u32; text.len() + 1];
        for (ci, (bi, c)) in text.char_indices().enumerate() {
            for k in 0..c.len_utf8() {
                b2c[bi + k] = ci as u32;
            }
        }
        b2c[text.len()] = chars.len() as u32;
        for t in analyze_words(text) {
            if qterms.contains(&t.term) {
                out.push((b2c[t.from] as usize, b2c[t.to] as usize));
            }
        }
    }
    for n in needles {
        out.extend(needle_hits(chars, n));
    }
    out.sort();
    // merge overlaps
    let mut merged: Vec<(usize, usize)> = Vec::new();
    for (s, e) in out {
        match merged.last_mut() {
            Some(l) if s <= l.1 => l.1 = l.1.max(e),
            _ => merged.push((s, e)),
        }
    }
    merged
}

/// A literal to mark: the whole query (anywhere, so a fragment of an identifier is found) or a
/// quoted phrase (whole words only, the way the search matched it).
pub struct Needle {
    pub chars: Vec<char>,
    pub whole_words: bool,
}

impl Needle {
    pub fn anywhere(q: &str) -> Needle {
        Needle { chars: fold_query(q), whole_words: false }
    }
    pub fn phrase(q: &str) -> Needle {
        Needle { chars: fold_query(q), whole_words: true }
    }
}

/// Where a needle occurs, folded.
fn needle_hits(chars: &[char], n: &Needle) -> Vec<(usize, usize)> {
    let needle = &n.chars;
    let mut out = Vec::new();
    let word = |i: usize| chars.get(i).map_or(false, |c| c.is_alphanumeric());
    if needle.len() >= 2 && needle.len() <= chars.len() {
        let folded: Vec<char> = chars.iter().map(|c| fold_char(*c)).collect();
        let mut i = 0;
        while i + needle.len() <= folded.len() {
            let end = i + needle.len();
            let bounded = !n.whole_words
                || ((!needle[0].is_alphanumeric() || i == 0 || !word(i - 1))
                    && (!needle[needle.len() - 1].is_alphanumeric() || !word(end)));
            if folded[i..end] == **needle && bounded {
                out.push((i, i + needle.len()));
                i += needle.len();
            } else {
                i += 1;
            }
        }
    }
    out
}

/// Snippet and highlights for `text`: `qterms` are analysed query words, `needles` folded strings
/// marked where they occur literally (the whole query, or each quoted phrase).
pub fn make(text: &str, qterms: &HashSet<String>, needles: &[Needle]) -> (String, Vec<(u32, u32)>) {
    let chars: Vec<char> = text.chars().collect();
    let ms = matches(text, &chars, qterms, needles);
    let n = chars.len();
    // window start: the one that holds the most matches, earliest on ties
    let mut start = 0usize;
    if let Some(first) = ms.first() {
        if n > SNIPPET_CHARS {
            // the literal query outweighs any number of scattered words: a quoted phrase is
            // what the person asked to see
            let whole: Vec<(usize, usize)> = needles.iter().flat_map(|n| needle_hits(&chars, n)).collect();
            let mut best = (0usize, usize::MAX);
            for m in ms.iter().take(60) {
                let s = m.0.saturating_sub(40).min(n.saturating_sub(SNIPPET_CHARS));
                let inside = |x: &&(usize, usize)| x.0 >= s && x.1 <= s + SNIPPET_CHARS;
                let count = ms.iter().filter(inside).count() + 1000 * whole.iter().filter(inside).count();
                if count > best.0 {
                    best = (count, s);
                }
            }
            start = if best.1 == usize::MAX { first.0.saturating_sub(40) } else { best.1 };
        }
    }
    // snap to a word start
    if start > 0 {
        let lo = start.saturating_sub(15);
        if let Some(p) = (lo..start).rev().find(|i| chars[*i].is_whitespace()) {
            start = p + 1;
        }
    }
    let mut end = (start + SNIPPET_CHARS).min(n);
    if end < n {
        let lo = end.saturating_sub(15).max(start);
        if let Some(p) = (lo..end).rev().find(|i| chars[*i].is_whitespace()) {
            end = p;
        }
    }
    let lead = usize::from(start > 0);
    let mut s = String::with_capacity(end - start + 2);
    if start > 0 {
        s.push('\u{2026}');
    }
    for c in &chars[start..end] {
        s.push(if c.is_whitespace() { ' ' } else { *c });
    }
    if end < n {
        s.push('\u{2026}');
    }
    let hl: Vec<(u32, u32)> = ms
        .iter()
        .filter_map(|&(a, b)| {
            let (a, b) = (a.max(start), b.min(end));
            (a < b).then(|| ((a - start + lead) as u32, (b - a) as u32))
        })
        .collect();
    (s, hl)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn highlights_are_scalar_offsets_of_the_snippet() {
        let text = format!("{} Диктовку делаем через getTranscript {}", "слово ".repeat(60), "хвост ".repeat(60));
        let q = "диктовка transcript";
        let terms: HashSet<String> = analyze_words(q).into_iter().map(|t| t.term).collect();
        let (snip, hl) = make(&text, &terms, &[Needle::anywhere(q)]);
        assert!(snip.chars().count() <= SNIPPET_CHARS + 2);
        assert!(!hl.is_empty());
        let sc: Vec<char> = snip.chars().collect();
        let first: String = sc[hl[0].0 as usize..(hl[0].0 + hl[0].1) as usize].iter().collect();
        assert_eq!(first, "Диктовку");
        assert!(hl.iter().any(|h| sc[h.0 as usize..(h.0 + h.1) as usize].iter().collect::<String>().contains("Transcript")));
    }

    #[test]
    fn substring_hit_inside_identifier_and_short_text() {
        let (snip, hl) = make("see get_transcript_tail here", &HashSet::new(), &[Needle::anywhere("transcript_ta")]);
        assert_eq!(snip, "see get_transcript_tail here");
        assert_eq!(hl, vec![(8, 13)]);
        let (snip, hl) = make("nothing to match", &HashSet::new(), &[Needle::anywhere("zzz")]);
        assert_eq!(snip, "nothing to match");
        assert!(hl.is_empty());
    }
}

#[cfg(test)]
mod phrase_tests {
    use super::*;

    #[test]
    fn phrase_marks_whole_words_only() {
        let (_, hl) = make("мне плохой день, а потом мне плохо.", &HashSet::new(), &[Needle::phrase("мне плохо")]);
        assert_eq!(hl.len(), 1);
        assert_eq!(hl[0], (25, 9));
    }
}
