//! Sidebar model: Claude.app's own sidebar state (read-only, from its Chromium localStorage
//! LevelDB) merged with the clone's overlay (its own edits). The clone never writes into
//! Claude.app's profile; edits made in the clone live in `<state dir>/sidebar-overlay.json`
//! and win per key over what Claude.app stored. See docs/re/04-sidebar-chrome.md section 8.

use crate::leveldb;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

const ORIGIN_PREFIX: &[u8] = b"_https://claude.ai\x00\x01";

pub fn state_dir() -> PathBuf {
    static DIR: OnceLock<PathBuf> = OnceLock::new();
    DIR.get_or_init(|| {
        dirs::home_dir().unwrap_or_else(|| PathBuf::from("/tmp")).join(".claude-native")
    })
    .clone()
}

/// The daemon keeps its private state (overlay, leveldb copy) next to its socket, so a test
/// daemon on another socket never touches the owner's files.
pub fn set_state_dir(p: PathBuf) {
    let _ = STATE_DIR_OVERRIDE.set(p);
}
static STATE_DIR_OVERRIDE: OnceLock<PathBuf> = OnceLock::new();
pub fn private_dir() -> PathBuf {
    dir()
}
fn dir() -> PathBuf {
    STATE_DIR_OVERRIDE.get().cloned().unwrap_or_else(state_dir)
}

fn claude_leveldb() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("/"))
        .join("Library/Application Support/Claude/Local Storage/leveldb")
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Section {
    pub id: String,
    pub kind: String,
    pub name: String,
    pub order: f64,
    pub collapsed: bool,
    pub shown: bool,
    #[serde(default)]
    pub sort_by: String,
    #[serde(default)]
    pub ascending: bool,
    /// none | date | status | folder (Claude.app `groupBy`; absent = flat list)
    #[serde(default)]
    pub group_by: String,
}

/// Per-section view choice made in the clone ("Group and sort" menu); wins per field.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SectionView {
    pub group_by: Option<String>,
    pub sort_by: Option<String>,
    pub ascending: Option<bool>,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct SidebarModel {
    pub scope: String,
    pub sidebar_width: Option<f64>,
    pub sections: Vec<Section>,
    pub pinned: Vec<String>,
    pub assignments: HashMap<String, String>,
    pub order: HashMap<String, Vec<String>>,
    pub filed_apart: Vec<String>,
    pub collapsed_families: Vec<String>,
    pub unread: Vec<String>,
    pub acked: HashMap<String, i64>,
    pub source: String,
    pub read_ms: f64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Overlay {
    #[serde(default)]
    pub pins: HashMap<String, bool>,
    #[serde(default)]
    pub assign: HashMap<String, String>,
    #[serde(default)]
    pub section_collapsed: HashMap<String, bool>,
    #[serde(default)]
    pub families: HashMap<String, bool>,
    #[serde(default)]
    pub unread: HashMap<String, bool>,
    #[serde(default)]
    pub filed: HashMap<String, bool>,
    #[serde(default)]
    pub acked: HashMap<String, i64>,
    #[serde(default)]
    pub new_sections: Vec<Section>,
    #[serde(default)]
    pub removed_sections: Vec<String>,
    #[serde(default)]
    pub renamed: HashMap<String, String>,
    #[serde(default)]
    pub section_view: HashMap<String, SectionView>,
    /// Dragged row order per section id (empty list = order reset)
    #[serde(default)]
    pub order: HashMap<String, Vec<String>>,
}

fn overlay_path() -> PathBuf {
    dir().join("sidebar-overlay.json")
}

pub fn load_overlay() -> Overlay {
    std::fs::read_to_string(overlay_path())
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_overlay(o: &Overlay) -> std::io::Result<()> {
    let p = overlay_path();
    if let Some(parent) = p.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = p.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_string_pretty(o).unwrap_or_default())?;
    std::fs::rename(tmp, p)
}

/// Parsed Claude.app state, cached against the LevelDB directory signature.
struct Cached {
    sig: u64,
    app: AppState,
}
#[derive(Clone, Default)]
struct AppState {
    scope: String,
    sidebar_width: Option<f64>,
    sections: Vec<Section>,
    pinned: Vec<String>,
    assignments: HashMap<String, String>,
    order: HashMap<String, Vec<String>>,
    filed_apart: Vec<String>,
    collapsed_families: Vec<String>,
    collapsed_groups: Vec<String>,
    unread: Vec<String>,
    acked: HashMap<String, i64>,
    found: bool,
}
static CACHE: Mutex<Option<Cached>> = Mutex::new(None);

fn json_of(m: &HashMap<Vec<u8>, Vec<u8>>, name: &str) -> Option<Value> {
    let mut k = ORIGIN_PREFIX.to_vec();
    k.extend_from_slice(name.as_bytes());
    let s = leveldb::local_storage_string(m.get(&k)?)?;
    serde_json::from_str(&s).ok()
}

fn strings(v: Option<&Value>) -> Vec<String> {
    v.and_then(|x| x.as_array())
        .map(|a| a.iter().filter_map(|s| s.as_str().map(String::from)).collect())
        .unwrap_or_default()
}

fn read_app_state() -> AppState {
    let src = claude_leveldb();
    let copy = dir().join("cache").join("claude-leveldb");
    if leveldb::snapshot_dir(&src, &copy).is_err() {
        return AppState::default();
    }
    let want = |k: &[u8]| {
        k.starts_with(ORIGIN_PREFIX) && {
            let n = &k[ORIGIN_PREFIX.len()..];
            n == b"dframe-store"
                || n == b"epitaxy-unread-v1"
                || n == b"epitaxy-awaiting-ack-v1"
                || n.starts_with(b"LSS-persisted.dframe-")
        }
    };
    let m = leveldb::read_latest(&copy, &want);
    let store = json_of(&m, "dframe-store");
    let st = store.as_ref().and_then(|v| v.get("state"));
    // The LSS mirrors carry the same slices; use them when the master store is absent.
    let lss = |n: &str| json_of(&m, &format!("LSS-persisted.{n}")).and_then(|v| v.get("value").cloned());
    let sections_by_scope = st
        .and_then(|s| s.get("codeSidebarByScope").cloned())
        .or_else(|| lss("dframe-code-sections"));
    let groups_by_scope = st
        .and_then(|s| s.get("customGroupsByScope").cloned())
        .or_else(|| lss("dframe-group-scopes"));
    let local_slice = lss("dframe-local-slice");

    let scope = st
        .and_then(|s| s.get("lastSidebarScopeKey"))
        .and_then(|v| v.as_str())
        .map(String::from)
        .or_else(|| {
            sections_by_scope
                .as_ref()
                .and_then(|v| v.as_object())
                .and_then(|o| o.keys().next().cloned())
        })
        .unwrap_or_default();

    let mut out = AppState { scope: scope.clone(), found: sections_by_scope.is_some() || st.is_some(), ..Default::default() };
    out.sidebar_width = st.and_then(|s| s.get("sidebarWidth")).and_then(|v| v.as_f64());
    out.pinned = strings(
        st.and_then(|s| s.get("pinnedOrder"))
            .or_else(|| local_slice.as_ref().and_then(|v| v.get("pinnedOrder"))),
    );
    out.collapsed_families = strings(st.and_then(|s| s.get("collapsedFamilies")));
    out.collapsed_groups = strings(st.and_then(|s| s.get("collapsedGroups")));

    if let Some(secs) = sections_by_scope.as_ref().and_then(|v| v.get(&scope)).and_then(|v| v.get("sections")).and_then(|v| v.as_array()) {
        for s in secs {
            let g = |k: &str| s.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
            out.sections.push(Section {
                id: g("id"),
                kind: g("kind"),
                name: g("name"),
                order: s.get("order").and_then(|v| v.as_f64()).unwrap_or(0.0),
                collapsed: s.get("collapsed").and_then(|v| v.as_bool()).unwrap_or(false),
                shown: s.get("shown").and_then(|v| v.as_bool()).unwrap_or(true),
                sort_by: g("sortBy"),
                ascending: s.get("ascending").and_then(|v| v.as_bool()).unwrap_or(false),
                group_by: g("groupBy"),
            });
        }
    }
    if let Some(cg) = groups_by_scope.as_ref().and_then(|v| v.get(&scope)) {
        if let Some(a) = cg.get("assignments").and_then(|v| v.as_object()) {
            for (k, v) in a {
                if let Some(s) = v.as_str() {
                    out.assignments.insert(k.clone(), s.to_string());
                }
            }
        }
        if let Some(o) = cg.get("order").and_then(|v| v.as_object()) {
            for (k, v) in o {
                out.order.insert(k.clone(), strings(Some(v)));
            }
        }
        out.filed_apart = strings(cg.get("filedApart"));
        // groups that have no entry in sections[] still exist as manual sections
        if let Some(gs) = cg.get("groups").and_then(|v| v.as_array()) {
            for g in gs {
                let id = g.get("id").and_then(|v| v.as_str()).unwrap_or("");
                if id.is_empty() || out.sections.iter().any(|s| s.id == id) {
                    continue;
                }
                let order = out.sections.iter().map(|s| s.order).fold(0.0, f64::max) + 1.0;
                out.sections.push(Section {
                    id: id.to_string(),
                    kind: "manual".into(),
                    name: g.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    order,
                    shown: true,
                    ..Default::default()
                });
            }
        }
    }
    // unread / ack: ids are bare local ids; the sidebar keys are "code:<id>"
    let unread = json_of(&m, "epitaxy-unread-v1");
    out.unread = strings(unread.as_ref().and_then(|v| v.get("state")).and_then(|v| v.get("unreadIds")))
        .into_iter()
        .map(|i| if i.starts_with("code:") { i } else { format!("code:{i}") })
        .collect();
    let ack = json_of(&m, "epitaxy-awaiting-ack-v1");
    if let Some(o) = ack.as_ref().and_then(|v| v.get("state")).and_then(|v| v.get("ackedAt")).and_then(|v| v.as_object()) {
        for (k, v) in o {
            if let Some(ms) = v.as_i64() {
                let key = if k.starts_with("code:") { k.clone() } else { format!("code:{k}") };
                out.acked.insert(key, ms);
            }
        }
    }
    out
}

fn app_state() -> AppState {
    let src = claude_leveldb();
    let sig = leveldb::dir_signature(&src);
    let mut g = CACHE.lock().unwrap();
    if let Some(c) = g.as_ref() {
        if c.sig == sig {
            return c.app.clone();
        }
    }
    let app = read_app_state();
    *g = Some(Cached { sig, app: app.clone() });
    app
}

/// Claude.app's state merged with the overlay.
pub fn load_model() -> SidebarModel {
    let t0 = std::time::Instant::now();
    let app = app_state();
    let ov = load_overlay();
    let mut m = SidebarModel {
        scope: app.scope.clone(),
        sidebar_width: app.sidebar_width,
        source: if app.found { "claude-app".into() } else { "none".into() },
        ..Default::default()
    };

    // sections: built-ins fall back to defaults so a machine without Claude.app still works
    let mut sections = app.sections.clone();
    if !sections.iter().any(|s| s.kind == "pinned") {
        sections.push(Section { id: "pinned".into(), kind: "pinned".into(), order: 0.0, shown: true, ..Default::default() });
    }
    if !sections.iter().any(|s| s.kind == "sessions") {
        let o = sections.iter().map(|s| s.order).fold(0.0, f64::max) + 1.0;
        sections.push(Section { id: "sessions".into(), kind: "sessions".into(), order: o, shown: true, ..Default::default() });
    }
    // "Recents" header fold lives in collapsedGroups
    for s in sections.iter_mut() {
        if s.kind == "sessions" && app.collapsed_groups.iter().any(|g| g == "recents") {
            s.collapsed = true;
        }
    }
    for n in &ov.new_sections {
        if !sections.iter().any(|s| s.id == n.id) {
            let mut n = n.clone();
            // new sections land just above Recents
            if let Some(rec) = sections.iter().find(|s| s.kind == "sessions").map(|s| s.order) {
                n.order = rec - 0.5;
            }
            sections.push(n);
        }
    }
    sections.retain(|s| !ov.removed_sections.contains(&s.id));
    for s in sections.iter_mut() {
        if let Some(n) = ov.renamed.get(&s.id) {
            s.name = n.clone();
        }
        if let Some(c) = ov.section_collapsed.get(&s.id) {
            s.collapsed = *c;
        }
        if let Some(v) = ov.section_view.get(&s.id) {
            if let Some(g) = &v.group_by { s.group_by = g.clone(); }
            if let Some(b) = &v.sort_by { s.sort_by = b.clone(); }
            if let Some(a) = v.ascending { s.ascending = a; }
        }
    }
    sections.sort_by(|a, b| a.order.partial_cmp(&b.order).unwrap_or(std::cmp::Ordering::Equal));
    m.sections = sections;

    // pins: Claude.app order, minus overlay removals, plus overlay additions appended
    let mut pinned: Vec<String> = app.pinned.iter().filter(|k| ov.pins.get(*k) != Some(&false)).cloned().collect();
    let mut added: Vec<&String> = ov.pins.iter().filter(|(k, v)| **v && !pinned.contains(k)).map(|(k, _)| k).collect();
    added.sort();
    pinned.extend(added.into_iter().cloned());
    // a dragged Pinned order (overlay `order["pinned"]`) puts those keys first, in that order
    if let Some(o) = ov.order.get("pinned").filter(|o| !o.is_empty()) {
        pinned.sort_by_key(|k| o.iter().position(|x| x == k).unwrap_or(usize::MAX));
    }
    m.pinned = pinned;

    let mut assignments = app.assignments.clone();
    for (k, v) in &ov.assign {
        if v.is_empty() {
            assignments.remove(k);
        } else {
            assignments.insert(k.clone(), v.clone());
        }
    }
    assignments.retain(|_, sec| m.sections.iter().any(|s| &s.id == sec));
    m.assignments = assignments;
    m.order = app.order.clone();
    for (k, v) in &ov.order {
        if v.is_empty() { m.order.remove(k); } else { m.order.insert(k.clone(), v.clone()); }
    }
    let mut filed = app.filed_apart.clone();
    for (k, f) in &ov.filed {
        filed.retain(|x| x != k);
        if *f {
            filed.push(k.clone());
        }
    }
    m.filed_apart = filed;

    let mut fam = app.collapsed_families.clone();
    for (k, c) in &ov.families {
        fam.retain(|x| x != k);
        if *c {
            fam.push(k.clone());
        }
    }
    m.collapsed_families = fam;

    let mut unread = app.unread.clone();
    for (k, u) in &ov.unread {
        unread.retain(|x| x != k);
        if *u {
            unread.push(k.clone());
        }
    }
    m.unread = unread;
    m.acked = app.acked.clone();
    for (k, v) in &ov.acked {
        m.acked.insert(k.clone(), *v);
    }
    m.read_ms = t0.elapsed().as_secs_f64() * 1000.0;
    m
}

/// One edit from the clone UI, applied to the overlay only.
pub fn edit(action: &str, key: Option<&str>, name: Option<&str>, flag: Option<bool>) -> Result<SidebarModel, String> {
    let mut ov = load_overlay();
    let model = load_model();
    let need_key = || key.filter(|k| !k.is_empty()).ok_or_else(|| "key required".to_string());
    match action {
        "pin" => {
            ov.pins.insert(need_key()?.to_string(), flag.unwrap_or(true));
        }
        "unread" => {
            let k = need_key()?.to_string();
            ov.unread.insert(k, flag.unwrap_or(true));
        }
        "ack" => {
            ov.acked.insert(need_key()?.to_string(), chrono::Utc::now().timestamp_millis());
        }
        "detach" => {
            // "Detach to top level": the session leaves its parent and stands on its own
            ov.filed.insert(need_key()?.to_string(), flag.unwrap_or(true));
        }
        "family_collapsed" => {
            ov.families.insert(need_key()?.to_string(), flag.unwrap_or(true));
        }
        "section_collapsed" => {
            ov.section_collapsed.insert(need_key()?.to_string(), flag.unwrap_or(true));
        }
        "assign" => {
            // key = session key, name = section name ("" = remove from its section). Filing a
            // pinned session into a section unpins it (same rule as Claude.app).
            let k = need_key()?.to_string();
            let nm = name.unwrap_or("").trim();
            if nm.is_empty() {
                ov.assign.insert(k, String::new());
            } else {
                let id = match model.sections.iter().find(|s| s.kind == "manual" && s.name == nm) {
                    Some(s) => s.id.clone(),
                    None => create_section(&mut ov, nm),
                };
                ov.assign.insert(k.clone(), id);
                if model.pinned.contains(&k) {
                    ov.pins.insert(k, false);
                }
            }
        }
        "create_section" => {
            let nm = name.unwrap_or("").trim();
            if nm.is_empty() || nm.len() > 200 {
                return Err("bad section name".into());
            }
            if !model.sections.iter().any(|s| s.kind == "manual" && s.name == nm) {
                create_section(&mut ov, nm);
            }
        }
        "delete_section" => {
            let id = need_key()?.to_string();
            ov.removed_sections.push(id.clone());
            ov.new_sections.retain(|s| s.id != id);
        }
        "rename_section" => {
            ov.renamed.insert(need_key()?.to_string(), name.unwrap_or("").trim().to_string());
        }
        "section_view" => {
            // key = section id, name = "group_by=date" | "sort_by=alpha" | "ascending=true";
            // choosing a sort drops the dragged order, like Claude.app's menu does
            let id = need_key()?.to_string();
            let (field, val) = name.unwrap_or("").split_once('=').ok_or("bad section_view")?;
            let e = ov.section_view.entry(id.clone()).or_default();
            match field {
                "group_by" => e.group_by = Some(val.to_string()),
                "sort_by" => {
                    e.sort_by = Some(val.to_string());
                    ov.order.insert(id, Vec::new());
                }
                "ascending" => e.ascending = Some(val == "true"),
                _ => return Err(format!("unknown section_view field {field}")),
            }
        }
        "reorder" => {
            // key = section id, name = row keys in the new order, comma separated
            let id = need_key()?.to_string();
            let keys: Vec<String> = name.unwrap_or("").split(',').filter(|k| !k.is_empty()).map(String::from).collect();
            ov.order.insert(id, keys);
        }
        "reset_section_view" => {
            let id = need_key()?.to_string();
            ov.section_view.insert(id.clone(), SectionView { group_by: Some("none".into()), sort_by: Some("recency".into()), ascending: Some(false) });
            ov.order.insert(id, Vec::new());
        }
        other => return Err(format!("unknown sidebar action {other}")),
    }
    save_overlay(&ov).map_err(|e| e.to_string())?;
    Ok(load_model())
}

fn create_section(ov: &mut Overlay, name: &str) -> String {
    let id = format!("cg-{}", uuid::Uuid::new_v4());
    ov.new_sections.push(Section {
        id: id.clone(),
        kind: "manual".into(),
        name: name.to_string(),
        order: 0.0,
        shown: true,
        sort_by: "recency".into(),
        ..Default::default()
    });
    id
}
