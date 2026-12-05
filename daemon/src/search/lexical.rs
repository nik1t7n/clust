//! Lexical index: Tantivy with a stemmed words field and a trigram field (docs/SEARCH.md).
//!
//! Layout of a document: `words` (BM25, freqs only), `tri` (3-char windows, freqs only), `text`
//! (stored, for snippets), and filter/identity fields (`session`, `project`, `msg`, `chunk`,
//! `role`, `ts`, `subagent` as fast fields, `src` = the transcript file the unit came from, for
//! deleting a file's units). A search reads identities from fast fields only; the stored text is
//! read just for the hits that are shown.

use std::collections::HashSet;
use std::ops::Bound;
use std::path::Path;
use std::sync::{Arc, RwLock};

use anyhow::{Context, Result};
use tantivy::collector::TopDocs;
use tantivy::query::{BooleanQuery, BoostQuery, ConstScoreQuery, Occur, Query, RangeQuery, TermQuery, TermSetQuery};
use tantivy::schema::{
    Field, IndexRecordOption, NumericOptions, Schema, TextFieldIndexing, TextOptions, Value, FAST, STORED, STRING,
};
use tantivy::store::{Compressor, ZstdCompressor};
use tantivy::{
    DocAddress, Index, IndexReader, IndexSettings, IndexWriter, ReloadPolicy, Searcher, TantivyDocument, Term,
};

use super::analyze::{TrigramTokenizer, WordsTokenizer};
use super::types::{DocMeta, Filter, Role, Unit};

/// Bump when the schema or the analysis changes: an index of another version is rebuilt.
pub const FORMAT_VERSION: u32 = 2;

fn role_code(r: Role) -> u64 {
    match r {
        Role::User => 0,
        Role::Assistant => 1,
        Role::Tool => 2,
        Role::Summary => 3,
    }
}
fn role_from(c: u64) -> Role {
    match c {
        0 => Role::User,
        1 => Role::Assistant,
        2 => Role::Tool,
        _ => Role::Summary,
    }
}

/// Which roles get character trigrams. Measured on the owner's history (645 k units, 2026-12-04):
/// trigrams of user, assistant and summary text cost 69 MB; trigrams of tool output (head and tail
/// of results, tool inputs) cost 370 MB and tool words already split paths and identifiers.
pub fn trigram_for(role: Role) -> bool {
    role != Role::Tool
}

#[derive(Clone)]
struct Fields {
    src: Field,
    session: Field,
    project: Field,
    msg: Field,
    chunk: Field,
    role: Field,
    ts: Field,
    subagent: Field,
    agent: Field,
    words: Field,
    tri: Field,
    text: Field,
}

fn build_schema() -> (Schema, Fields) {
    let mut b = Schema::builder();
    let src = b.add_text_field("src", STRING);
    let session = b.add_text_field("session", STRING | FAST);
    let project = b.add_text_field("project", STRING | FAST);
    let msg = b.add_text_field("msg", STRING | FAST);
    let chunk = b.add_u64_field("chunk", FAST);
    let num = NumericOptions::default().set_indexed().set_fast();
    let role = b.add_u64_field("role", num.clone());
    let ts = b.add_i64_field("ts", num.clone());
    let subagent = b.add_u64_field("subagent", num.clone());
    let agent = b.add_u64_field("agent", num);
    let freqs = |tok: &str| {
        TextOptions::default().set_indexing_options(
            TextFieldIndexing::default().set_tokenizer(tok).set_index_option(IndexRecordOption::WithFreqs),
        )
    };
    let words = b.add_text_field("words", freqs("words"));
    let tri = b.add_text_field("tri", freqs("tri"));
    let text = b.add_text_field("text", STORED);
    (b.build(), Fields { src, session, project, msg, chunk, role, ts, subagent, agent, words, tri, text })
}

/// A scored unit found by the index.
#[derive(Debug, Clone)]
pub struct Cand {
    pub meta: DocMeta,
    pub score: f32,
    pub addr: DocAddress,
}

pub struct Lexical {
    index: Index,
    f: Fields,
    reader: IndexReader,
    writer: RwLock<Option<IndexWriter>>,
}

struct SegCols {
    session: tantivy::columnar::StrColumn,
    project: tantivy::columnar::StrColumn,
    msg: tantivy::columnar::StrColumn,
    chunk: tantivy::columnar::Column<u64>,
    role: tantivy::columnar::Column<u64>,
    ts: tantivy::columnar::Column<i64>,
    subagent: tantivy::columnar::Column<u64>,
    agent: tantivy::columnar::Column<u64>,
}

/// The identity of doc `d` of a segment, from its fast fields.
fn meta_at(c: &SegCols, d: u32) -> DocMeta {
    let read = |col: &tantivy::columnar::StrColumn| -> String {
        let mut s = String::new();
        if let Some(o) = col.ords().first(d) {
            let _ = col.ord_to_str(o, &mut s);
        }
        s
    };
    DocMeta {
        agent: crate::search::types::Agent::from_code(c.agent.first(d).unwrap_or(0)),
        session_id: read(&c.session),
        project_id: read(&c.project),
        message_uuid: read(&c.msg),
        role: role_from(c.role.first(d).unwrap_or(0)),
        ts_ms: c.ts.first(d).unwrap_or(0),
        subagent: c.subagent.first(d).unwrap_or(0) == 1,
        chunk: c.chunk.first(d).unwrap_or(0) as u32,
    }
}

fn seg_cols(ff: &tantivy::fastfield::FastFieldReaders) -> Option<SegCols> {
    Some(SegCols {
        session: ff.str("session").ok()??,
        project: ff.str("project").ok()??,
        msg: ff.str("msg").ok()??,
        chunk: ff.u64("chunk").ok()?,
        role: ff.u64("role").ok()?,
        ts: ff.i64("ts").ok()?,
        subagent: ff.u64("subagent").ok()?,
        agent: ff.u64("agent").ok()?,
    })
}

impl Lexical {
    /// Opens the index under `dir`, creating it when missing. `writable` takes the writer lock
    /// (one daemon only); a read-only open serves the CLI when no daemon runs.
    pub fn open(dir: &Path, writable: bool) -> Result<Arc<Self>> {
        std::fs::create_dir_all(dir)?;
        let (schema, f) = build_schema();
        let mmap = tantivy::directory::MmapDirectory::open(dir)?;
        let index = if Index::exists(&mmap)? {
            Index::open(mmap)?
        } else if writable {
            let settings = IndexSettings {
                docstore_compression: Compressor::Zstd(ZstdCompressor::default()),
                docstore_blocksize: 32 * 1024,
                ..Default::default()
            };
            Index::builder().schema(schema).settings(settings).open_or_create(mmap)?
        } else {
            anyhow::bail!("no index at {}", dir.display());
        };
        index.tokenizers().register("words", WordsTokenizer);
        index.tokenizers().register("tri", TrigramTokenizer);
        let reader = index.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
        let lex = Arc::new(Self { index, f, reader, writer: RwLock::new(None) });
        if writable {
            lex.set_writer(1, 32 << 20)?;
        }
        Ok(lex)
    }

    /// Replaces the writer: many threads and a big heap for the initial build, one thread and a
    /// small heap for steady state. The old writer is dropped (its uncommitted work is lost, so
    /// call `commit` first).
    pub fn set_writer(&self, threads: usize, heap_bytes: usize) -> Result<()> {
        let mut w = self.writer.write().unwrap();
        *w = None;
        let writer = self.index.writer_with_num_threads(threads, heap_bytes).context("index writer")?;
        *w = Some(writer);
        Ok(())
    }

    /// Adds units that came from file `src`.
    pub fn add(&self, src: &str, units: &[Unit]) -> Result<()> {
        let guard = self.writer.read().unwrap();
        let w = guard.as_ref().context("index is read-only")?;
        for u in units {
            let m = &u.meta;
            let mut d = TantivyDocument::default();
            d.add_text(self.f.src, src);
            d.add_text(self.f.session, &m.session_id);
            d.add_text(self.f.project, &m.project_id);
            d.add_text(self.f.msg, &m.message_uuid);
            d.add_u64(self.f.chunk, m.chunk as u64);
            d.add_u64(self.f.role, role_code(m.role));
            d.add_i64(self.f.ts, m.ts_ms);
            d.add_u64(self.f.subagent, m.subagent as u64);
            d.add_u64(self.f.agent, m.agent.code());
            d.add_text(self.f.words, &u.text);
            if trigram_for(m.role) {
                d.add_text(self.f.tri, &u.text);
            }
            d.add_text(self.f.text, &u.text);
            w.add_document(d)?;
        }
        Ok(())
    }

    /// Deletes every unit that came from file `src` (applied at the next commit).
    pub fn delete_src(&self, src: &str) {
        if let Some(w) = self.writer.read().unwrap().as_ref() {
            w.delete_term(Term::from_field_text(self.f.src, src));
        }
    }

    /// Makes added and deleted units searchable.
    pub fn commit(&self) -> Result<()> {
        {
            let mut guard = self.writer.write().unwrap();
            if let Some(w) = guard.as_mut() {
                w.commit()?;
            }
        }
        self.reader.reload()?;
        Ok(())
    }

    pub fn reload(&self) {
        let _ = self.reader.reload();
    }

    pub fn num_docs(&self) -> u64 {
        self.reader.searcher().num_docs()
    }

    fn searcher(&self) -> Searcher {
        self.reader.searcher()
    }

    fn filter_clauses(&self, filter: &Filter, exclude_sessions: &HashSet<String>) -> Vec<(Occur, Box<dyn Query>)> {
        let f = &self.f;
        let cs = |q: Box<dyn Query>| -> Box<dyn Query> { Box::new(ConstScoreQuery::new(q, 0.0)) };
        let any_of = |terms: Vec<Term>| -> Box<dyn Query> {
            let qs: Vec<Box<dyn Query>> =
                terms.into_iter().map(|t| Box::new(TermQuery::new(t, IndexRecordOption::Basic)) as Box<dyn Query>).collect();
            cs(Box::new(BooleanQuery::union(qs)))
        };
        let mut out: Vec<(Occur, Box<dyn Query>)> = Vec::new();
        if !filter.agents.is_empty() {
            out.push((Occur::Must, any_of(filter.agents.iter().map(|a| Term::from_field_u64(f.agent, a.code())).collect())));
        }
        if !filter.project_ids.is_empty() {
            out.push((Occur::Must, any_of(filter.project_ids.iter().map(|p| Term::from_field_text(f.project, p)).collect())));
        }
        if !filter.session_ids.is_empty() {
            out.push((Occur::Must, any_of(filter.session_ids.iter().map(|s| Term::from_field_text(f.session, s)).collect())));
        }
        if !filter.roles.is_empty() {
            out.push((Occur::Must, any_of(filter.roles.iter().map(|r| Term::from_field_u64(f.role, role_code(*r))).collect())));
        }
        if filter.after_ms.is_some() || filter.before_ms.is_some() {
            let lo = filter.after_ms.map_or(Bound::Unbounded, |a| Bound::Included(Term::from_field_i64(f.ts, a)));
            let hi = filter.before_ms.map_or(Bound::Unbounded, |b| Bound::Excluded(Term::from_field_i64(f.ts, b)));
            out.push((Occur::Must, cs(Box::new(RangeQuery::new(lo, hi)))));
        }
        if !filter.include_subagents {
            out.push((Occur::Must, any_of(vec![Term::from_field_u64(f.subagent, 0)])));
        }
        if !exclude_sessions.is_empty() {
            let set = TermSetQuery::new(exclude_sessions.iter().map(|s| Term::from_field_text(f.session, s)));
            out.push((Occur::MustNot, Box::new(set)));
        }
        out
    }

    fn run(&self, searcher: &Searcher, main: Box<dyn Query>, filter: &Filter, exclude: &HashSet<String>, k: usize) -> Vec<Cand> {
        let mut clauses = self.filter_clauses(filter, exclude);
        clauses.push((Occur::Must, main));
        let q = BooleanQuery::new(clauses);
        let Ok(top) = searcher.search(&q, &TopDocs::with_limit(k.max(1)).order_by_score()) else { return Vec::new() };
        self.cands(searcher, top)
    }

    fn cands(&self, searcher: &Searcher, top: Vec<(f32, DocAddress)>) -> Vec<Cand> {
        let mut cols: Vec<Option<SegCols>> = Vec::new();
        let mut out = Vec::with_capacity(top.len());
        for (score, addr) in top {
            let si = addr.segment_ord as usize;
            while cols.len() <= si {
                cols.push(None);
            }
            if cols[si].is_none() {
                cols[si] = seg_cols(searcher.segment_reader(addr.segment_ord).fast_fields());
            }
            let Some(c) = cols[si].as_ref() else { continue };
            let meta = meta_at(c, addr.doc_id);
            out.push(Cand { meta, score, addr });
        }
        out
    }

    /// Units containing an analyzed word term.
    pub fn term_df(&self, term: &str) -> u64 {
        self.searcher().doc_freq(&Term::from_field_text(self.f.words, term)).unwrap_or(0)
    }

    /// Ranked units by word terms (already stemmed by `analyze_words`). Terms in more than
    /// `common_df` of all units are dropped when other terms remain (their weight is nil and
    /// they only widen the scan); of the rest, at least `ceil(min_frac * n)` must match.
    /// `must`: terms every unit must contain (words of quoted phrases); `must_not`: excluded.
    pub fn words_search(
        &self,
        terms: &[String],
        must: &[String],
        must_not: &[String],
        min_frac: f32,
        filter: &Filter,
        exclude: &HashSet<String>,
        k: usize,
    ) -> Vec<Cand> {
        let searcher = self.searcher();
        let total = searcher.num_docs().max(1) as f64;
        let mut uniq: Vec<String> = Vec::new();
        for t in terms {
            if !uniq.contains(t) {
                uniq.push(t.clone());
            }
        }
        if uniq.is_empty() && must.is_empty() {
            return Vec::new();
        }
        let term_q = |t: &str| -> Box<dyn Query> {
            Box::new(TermQuery::new(Term::from_field_text(self.f.words, t), IndexRecordOption::WithFreqs))
        };
        // quoted phrases: every word required (common ones too); exclusions: none allowed
        let mut outer: Vec<(Occur, Box<dyn Query>)> = Vec::new();
        for t in must {
            outer.push((Occur::Must, term_q(t)));
        }
        for t in must_not {
            outer.push((Occur::MustNot, term_q(t)));
        }
        let with_df: Vec<(String, f64)> = uniq
            .iter()
            .map(|t| (t.clone(), searcher.doc_freq(&Term::from_field_text(self.f.words, t)).unwrap_or(0) as f64 / total))
            .collect();
        let mut kept: Vec<&(String, f64)> = with_df.iter().filter(|(_, df)| *df > 0.0 && *df <= COMMON_DF).collect();
        if kept.is_empty() {
            kept = with_df.iter().filter(|(_, df)| *df > 0.0).collect();
        }
        if kept.is_empty() {
            if must.is_empty() {
                return Vec::new();
            }
            return self.run(&searcher, Box::new(BooleanQuery::new(outer)), filter, exclude, k);
        }
        let n = kept.len();
        let required = if n >= 3 { ((n as f32) * min_frac).ceil().max(1.0) as usize } else { 1 };
        let subs: Vec<(Occur, Box<dyn Query>)> = kept
            .iter()
            .map(|(t, _)| {
                let q: Box<dyn Query> =
                    Box::new(TermQuery::new(Term::from_field_text(self.f.words, t), IndexRecordOption::WithFreqs));
                (Occur::Should, q)
            })
            .collect();
        let main: Box<dyn Query> = Box::new(BooleanQuery::with_minimum_required_clauses(subs, required));
        if outer.is_empty() {
            return self.run(&searcher, main, filter, exclude, k);
        }
        // free words still rank and gate the result unless phrases already pin it down
        outer.push((if must.is_empty() { Occur::Must } else { Occur::Should }, main));
        self.run(&searcher, Box::new(BooleanQuery::new(outer)), filter, exclude, k)
    }

    /// Ranked units by trigram overlap: all trigrams for a short query, `TRI_FRAC` of them for a
    /// long one (typos and nearby edits still match).
    pub fn tri_search(&self, grams: &[String], filter: &Filter, exclude: &HashSet<String>, k: usize) -> Vec<Cand> {
        let mut uniq: Vec<&String> = Vec::new();
        for g in grams {
            if !uniq.contains(&g) {
                uniq.push(g);
            }
        }
        if uniq.is_empty() {
            return Vec::new();
        }
        let searcher = self.searcher();
        let n = uniq.len();
        let required = if n <= 8 { n } else { ((n as f32) * TRI_FRAC).ceil() as usize };
        let subs: Vec<(Occur, Box<dyn Query>)> = uniq
            .iter()
            .map(|g| {
                let q: Box<dyn Query> =
                    Box::new(TermQuery::new(Term::from_field_text(self.f.tri, g), IndexRecordOption::WithFreqs));
                (Occur::Should, q)
            })
            .collect();
        let main: Box<dyn Query> = Box::new(BooleanQuery::with_minimum_required_clauses(subs, required));
        self.run(&searcher, main, filter, exclude, k)
    }

    /// The stored text of a unit.
    /// Every live unit whose role passes `want`, handed to `f` in batches of `batch`. The index
    /// holds every unit's text, so derived stores (the vectors) can be rebuilt from it at any
    /// time instead of depending on an in-memory queue surviving.
    pub fn for_each_unit(&self, want: impl Fn(Role) -> bool, batch: usize, mut f: impl FnMut(Vec<Unit>)) {
        let searcher = self.searcher();
        let mut out: Vec<Unit> = Vec::with_capacity(batch);
        for seg in searcher.segment_readers() {
            let Some(c) = seg_cols(seg.fast_fields()) else { continue };
            let Ok(store) = seg.get_store_reader(64) else { continue };
            let alive = seg.alive_bitset();
            for d in 0..seg.max_doc() {
                if alive.map_or(false, |a| !a.is_alive(d)) || !want(role_from(c.role.first(d).unwrap_or(0))) {
                    continue;
                }
                let Ok(doc) = store.get::<TantivyDocument>(d) else { continue };
                let text = doc.get_first(self.f.text).and_then(|v| v.as_str()).unwrap_or("").to_string();
                out.push(Unit { meta: meta_at(&c, d), text });
                if out.len() >= batch {
                    f(std::mem::take(&mut out));
                }
            }
        }
        if !out.is_empty() {
            f(out);
        }
    }

    pub fn text(&self, addr: DocAddress) -> Option<String> {
        let doc: TantivyDocument = self.searcher().doc(addr).ok()?;
        doc.get_first(self.f.text).and_then(|v| v.as_str()).map(String::from)
    }

    /// Finds units by identity (hits that came from another index, e.g. meaning).
    pub fn lookup(&self, metas: &[&DocMeta]) -> Vec<Option<Cand>> {
        let searcher = self.searcher();
        metas
            .iter()
            .map(|m| {
                let q = TermQuery::new(Term::from_field_text(self.f.msg, &m.message_uuid), IndexRecordOption::Basic);
                let top = searcher.search(&q, &TopDocs::with_limit(16).order_by_score()).ok()?;
                self.cands(&searcher, top).into_iter().find(|c| c.meta.session_id == m.session_id && c.meta.chunk == m.chunk)
            })
            .collect()
    }

    #[allow(unused)]
    fn boost(q: Box<dyn Query>, b: f32) -> Box<dyn Query> {
        Box::new(BoostQuery::new(q, b))
    }
}

/// A term in more than this share of all units is a stop word by statistics. Gold set (words
/// mode) is flat for 0.02 .. 0.3 here and for MIN_FRAC 0.3 .. 0.6; 0.8 loses hit@5 (14 -> 11 of 20).
pub const COMMON_DF: f64 = 0.08;
/// Of the informative terms of a query, this share must match.
pub const MIN_FRAC: f32 = 0.6;
/// Of the trigrams of a long query, this share must match.
pub const TRI_FRAC: f32 = 0.8;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::search::analyze::analyze_words;

    fn unit(session: &str, uuid: &str, role: Role, ts: i64, text: &str) -> Unit {
        Unit {
            meta: DocMeta {
                agent: Default::default(),
                session_id: session.into(),
                project_id: "p".into(),
                message_uuid: uuid.into(),
                role,
                ts_ms: ts,
                subagent: false,
                chunk: 0,
            },
            text: text.into(),
        }
    }

    fn terms(q: &str) -> Vec<String> {
        analyze_words(q).into_iter().map(|t| t.term).collect()
    }

    #[test]
    fn words_trigrams_filters_and_delete() {
        let dir = std::env::temp_dir().join(format!("clust-lex-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let lex = Lexical::open(&dir, true).unwrap();
        lex.add(
            "f1",
            &[
                unit("s1", "u1", Role::User, 1000, "Нужна диктовка текста в приложении"),
                unit("s1", "a1", Role::Assistant, 2000, "Диктовку делаем через getTranscript и src/search/mod.rs"),
                unit("s2", "u2", Role::User, 3000, "совсем другая тема про погоду"),
            ],
        )
        .unwrap();
        lex.commit().unwrap();
        let none = HashSet::new();
        let f = Filter::default();
        let r = lex.words_search(&terms("диктовки"), &[], &[], MIN_FRAC, &f, &none, 10);
        assert_eq!(r.len(), 2);
        // identifier part and path part
        assert_eq!(lex.words_search(&terms("transcript"), &[], &[], MIN_FRAC, &f, &none, 10).len(), 1);
        // substring of an identifier
        let g = crate::search::analyze::trigrams("search/mod.rs");
        let r = lex.tri_search(&g, &f, &none, 10);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].meta.message_uuid, "a1");
        assert!(lex.text(r[0].addr).unwrap().contains("getTranscript"));
        // filters
        let mut fr = Filter::default();
        fr.roles = vec![Role::User];
        assert_eq!(lex.words_search(&terms("диктовка"), &[], &[], MIN_FRAC, &fr, &none, 10).len(), 1);
        let mut fd = Filter::default();
        fd.after_ms = Some(2500);
        assert_eq!(lex.words_search(&terms("тема"), &[], &[], MIN_FRAC, &fd, &none, 10).len(), 1);
        let ex: HashSet<String> = ["s2".to_string()].into();
        assert_eq!(lex.words_search(&terms("тема"), &[], &[], MIN_FRAC, &f, &ex, 10).len(), 0);
        // lookup by identity
        let m = unit("s2", "u2", Role::User, 0, "").meta;
        assert!(lex.lookup(&[&m])[0].is_some());
        // delete by file
        lex.delete_src("f1");
        lex.commit().unwrap();
        assert_eq!(lex.num_docs(), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
