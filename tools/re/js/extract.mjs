// JS side of tools/re/snapshot.py: turn the minified ion chunks of Claude.app into build-independent
// units (anchors + normalized body). Parser only: acorn. Python does everything else.
//
// Usage: node extract.mjs <ion/assets/v1 dir> <out.jsonl> [--workers N] [--rename SEED OUTDIR]
//
// ENGINEERING RATIONALE (why this is built the way it is; the full note is in tools/re/snapshot.py)
// - A minified chunk renames every local, every module-level helper and the chunk file itself on each
//   build, so a text diff of two builds is noise. What survives a build is the *content*: i18n ids and
//   messages, Tailwind class strings, data-/aria-/role attributes, SVG paths, CSS custom properties,
//   bridge (IPC) names, snake_case flag/event names and product text.
// - A unit is a top-level statement (or, when one is bigger than CAP chars, its oversized children
//   split off recursively). It is keyed by the sorted set of anchors it contains (its fingerprint),
//   never by name or position. Units without any anchor are logic-only plumbing and are only counted.
// - The body hash is taken over a normalized body: every binding declared inside the unit becomes a
//   positional placeholder (a1, a2, ... in order of first appearance), every outside binding (module
//   helper, import) becomes g1, g2, ..., real globals and property names stay. Real scopes are
//   resolved (params, var hoisting, let/const blocks, catch, class and function-expression names), so a
//   shadowed name is not confused with an outer one. `!0` -> true, `!1` -> false, `void 0` ->
//   undefined. React-compiler memo-cache plumbing (`let $=H(2)`, `$[3]`, `X($,3,v)`) has its slot
//   count and indexes erased, because adding one memo slot renumbers the whole component.
// - Measured on 18.21953.0 (141 MB, 7150 chunks): parse of everything 7 s single thread, the whole
//   extraction with 8 workers well under a minute (numbers in snapshot.py).
// - Rejected: hashing the raw text (every build differs), diffing esbuild/terser output after a
//   beautifier (names still differ), a fuzzy token-shingle hash (a real change and a rename look alike,
//   and it is slower), matching by chunk file name (content hash, changes on every edit).
import * as acorn from "./node_modules/acorn/dist/acorn.mjs";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads";
import os from "node:os";

// CAP is a weight, not a char count: one per AST node plus the length of string content. Char counts
// would move with the length of minified names, so a unit could split differently in another build.
const CAP = 9000;
const sha = (s) => crypto.createHash("sha1").update(s).digest("hex").slice(0, 8);

// ---------------------------------------------------------------- scope analysis
class Scope {
  constructor(parent) { this.parent = parent; this.vars = new Map(); }
}
function declare(scope, id, kind) {
  if (!scope.vars.has(id.name)) scope.vars.set(id.name, { name: id.name, pos: id.start, kind, ns: null, cache: false });
}
function lookup(scope, name) {
  for (let s = scope; s; s = s.parent) { const b = s.vars.get(name); if (b) return b; }
  return null;
}
function patIds(p, cb) {
  if (!p) return;
  switch (p.type) {
    case "Identifier": cb(p); break;
    case "ObjectPattern": for (const q of p.properties) patIds(q.type === "RestElement" ? q.argument : q.value, cb); break;
    case "ArrayPattern": for (const q of p.elements) patIds(q, cb); break;
    case "AssignmentPattern": patIds(p.left, cb); break;
    case "RestElement": patIds(p.argument, cb); break;
  }
}
const isFn = (n) => n.type === "FunctionDeclaration" || n.type === "FunctionExpression" || n.type === "ArrowFunctionExpression";
function hoistVars(n, scope) {
  if (!n || typeof n.type !== "string") return;
  if (isFn(n)) return;
  if (n.type === "VariableDeclaration" && n.kind === "var") for (const d of n.declarations) patIds(d.id, (i) => declare(scope, i, "var"));
  for (const k in n) {
    if (k === "type" || k === "start" || k === "end") continue;
    const v = n[k];
    if (Array.isArray(v)) { for (const x of v) if (x && typeof x.type === "string") hoistVars(x, scope); }
    else if (v && typeof v.type === "string") hoistVars(v, scope);
  }
}
function hoistLexical(stmts, scope) {
  for (const s of stmts) {
    const d = s.type === "ExportNamedDeclaration" || s.type === "ExportDefaultDeclaration" ? s.declaration : s;
    if (!d) continue;
    if (d.type === "FunctionDeclaration" && d.id) declare(scope, d.id, "fn");
    else if (d.type === "ClassDeclaration" && d.id) declare(scope, d.id, "class");
    else if (d.type === "VariableDeclaration" && d.kind !== "var") for (const x of d.declarations) patIds(x.id, (i) => declare(scope, i, d.kind));
  }
}
const isGlobalBridge = (n) => {
  // globalThis["claude.web"]?.Ns...  -> "Ns..."  (the renderer's bridge into the host app)
  const path = [];
  while (n) {
    if (n.type === "ChainExpression") n = n.expression;
    else if (n.type === "MemberExpression") {
      const p = n.computed ? (n.property.type === "Literal" ? String(n.property.value) : null) : n.property.name;
      if (p === null) return null;
      path.unshift(p); n = n.object;
    } else break;
  }
  if (n && n.type === "Identifier" && n.name === "globalThis" && path[0] === "claude.web" && path.length > 1) return path.slice(1).join(".");
  return null;
};

function analyzeScopes(ast) {
  const refs = []; // {s,e,b,name,short,mem,par,idx}
  const parents = new Map();
  const moduleScope = new Scope(null);
  const topNames = []; // for imports/exports bookkeeping
  const imports = {}, exportsMap = {};

  function ref(node, scope, ctx) {
    const b = lookup(scope, node.name);
    const r = { s: node.start, e: node.end, b, name: node.name, short: ctx.short || false, exp: ctx.exp || false, mem: ctx.mem || null };
    refs.push(r);
    return r;
  }
  function visitPattern(p, scope, short) {
    if (!p) return;
    switch (p.type) {
      case "Identifier": ref(p, scope, { short }); break;
      case "ObjectPattern":
        for (const q of p.properties) {
          if (q.type === "RestElement") visitPattern(q.argument, scope);
          else {
            if (q.computed) visit(q.key, scope);
            visitPattern(q.value, scope, q.shorthand);
          }
        }
        break;
      case "ArrayPattern": for (const q of p.elements) visitPattern(q, scope); break;
      case "AssignmentPattern": visitPattern(p.left, scope, short); visit(p.right, scope); break;
      case "RestElement": visitPattern(p.argument, scope); break;
      default: visit(p, scope); // MemberExpression targets in assignment patterns
    }
  }
  function fnScope(n, scope) {
    const fs_ = new Scope(scope);
    if (n.type === "FunctionExpression" && n.id) fs_.vars.set(n.id.name, { name: n.id.name, pos: n.id.start, kind: "fnname", ns: null, cache: false });
    for (const p of n.params) patIds(p, (i) => declare(fs_, i, "param"));
    if (n.body.type === "BlockStatement") { hoistVars(n.body, fs_); hoistLexical(n.body.body, fs_); }
    if (n.id && n.type === "FunctionExpression") ref(n.id, fs_, {});
    for (const p of n.params) visitPattern(p, fs_);
    if (n.body.type === "BlockStatement") for (const s of n.body.body) visit(s, fs_);
    else visit(n.body, fs_);
    detectCache(n, fs_);
  }
  // React compiler memo cache: first statement `let $=H(<int>)`
  function detectCache(fn, scope) {
    if (fn.body.type !== "BlockStatement") return;
    const first = fn.body.body[0];
    if (!first || first.type !== "VariableDeclaration") return;
    const d = first.declarations[0];
    if (!d || d.id.type !== "Identifier" || !d.init || d.init.type !== "CallExpression") return;
    if (d.init.arguments.length !== 1 || d.init.arguments[0].type !== "Literal" || typeof d.init.arguments[0].value !== "number") return;
    if (d.init.callee.type !== "Identifier") return;
    const b = scope.vars.get(d.id.name);
    if (b) b.cacheInit = d.init.arguments[0];
  }
  function visit(n, scope, parent) {
    if (!n) return;
    switch (n.type) {
      case "Identifier": ref(n, scope, {}); return;
      case "Literal": case "TemplateElement": case "ThisExpression": case "Super": case "MetaProperty": case "EmptyStatement": case "DebuggerStatement": case "PrivateIdentifier": return;
      case "FunctionDeclaration": case "FunctionExpression": case "ArrowFunctionExpression":
        if (n.type === "FunctionDeclaration" && n.id) ref(n.id, scope, {});
        fnScope(n, scope); return;
      case "ClassDeclaration": case "ClassExpression": {
        const cs = new Scope(scope);
        if (n.id) { if (n.type === "ClassExpression") cs.vars.set(n.id.name, { name: n.id.name, pos: n.id.start, kind: "classname", ns: null, cache: false }); ref(n.id, n.type === "ClassExpression" ? cs : scope, {}); }
        if (n.superClass) visit(n.superClass, scope);
        for (const m of n.body.body) {
          if (m.type === "StaticBlock") { const ss = new Scope(cs); hoistVars({ type: "Block", body: m.body }, ss); hoistLexical(m.body, ss); for (const s of m.body) visit(s, ss); continue; }
          if (m.computed) visit(m.key, cs);
          if (m.value) visit(m.value, cs);
        }
        return;
      }
      case "BlockStatement": {
        const bs = new Scope(scope); hoistLexical(n.body, bs);
        for (const s of n.body) visit(s, bs); return;
      }
      case "ForStatement": {
        const fsx = new Scope(scope);
        if (n.init && n.init.type === "VariableDeclaration" && n.init.kind !== "var") for (const d of n.init.declarations) patIds(d.id, (i) => declare(fsx, i, n.init.kind));
        visit(n.init, fsx); visit(n.test, fsx); visit(n.update, fsx); visit(n.body, fsx); return;
      }
      case "ForInStatement": case "ForOfStatement": {
        const fsx = new Scope(scope);
        if (n.left.type === "VariableDeclaration" && n.left.kind !== "var") for (const d of n.left.declarations) patIds(d.id, (i) => declare(fsx, i, n.left.kind));
        visit(n.left, fsx); visit(n.right, fsx); visit(n.body, fsx); return;
      }
      case "CatchClause": {
        const cs = new Scope(scope);
        if (n.param) patIds(n.param, (i) => declare(cs, i, "catch"));
        visitPattern(n.param, cs);
        const bs = new Scope(cs); hoistLexical(n.body.body, bs);
        for (const s of n.body.body) visit(s, bs); return;
      }
      case "SwitchStatement": {
        visit(n.discriminant, scope);
        const ss = new Scope(scope);
        for (const c of n.cases) hoistLexical(c.consequent, ss);
        for (const c of n.cases) { visit(c.test, ss); for (const s of c.consequent) visit(s, ss); }
        return;
      }
      case "VariableDeclaration":
        for (const d of n.declarations) {
          visitPattern(d.id, scope);
          visit(d.init, scope);
          if (d.id.type === "Identifier" && d.init) {
            const b = lookup(scope, d.id.name);
            const ns = isGlobalBridge(d.init);
            if (b && ns) b.ns = ns;
          }
        }
        return;
      case "AssignmentExpression":
        if (n.left.type === "Identifier" || n.left.type === "ObjectPattern" || n.left.type === "ArrayPattern") visitPattern(n.left, scope); else visit(n.left, scope);
        visit(n.right, scope); return;
      case "MemberExpression": {
        if (n.object.type === "Identifier") {
          const r = ref(n.object, scope, { mem: !n.computed ? n.property.name : n.property.type === "Literal" ? String(n.property.value) : null });
        } else visit(n.object, scope);
        if (n.computed) visit(n.property, scope);
        return;
      }
      case "Property":
        if (n.computed) visit(n.key, scope);
        if (n.shorthand) visitPattern(n.value, scope, true); else visit(n.value, scope);
        return;
      case "LabeledStatement": visit(n.body, scope); return;
      case "BreakStatement": case "ContinueStatement": return;
      case "ImportDeclaration": return;
      case "ExportNamedDeclaration":
        if (n.declaration) visit(n.declaration, scope);
        else for (const s of n.specifiers) ref(s.local, scope, { exp: s.local.start === s.exported.start });
        return;
      case "ExportDefaultDeclaration": visit(n.declaration, scope); return;
      case "ExportAllDeclaration": return;
      default:
        for (const k in n) {
          if (k === "type" || k === "start" || k === "end") continue;
          const v = n[k];
          if (Array.isArray(v)) { for (const x of v) if (x && typeof x.type === "string") visit(x, scope, n); }
          else if (v && typeof v.type === "string") visit(v, scope, n);
        }
    }
  }

  // module scope: imports, then top-level declarations
  for (const s of ast.body) {
    if (s.type === "ImportDeclaration") {
      for (const sp of s.specifiers) {
        declare(moduleScope, sp.local, "import");
        imports[sp.local.name] = [s.source.value, sp.type === "ImportSpecifier" ? (sp.imported.name ?? sp.imported.value) : sp.type === "ImportDefaultSpecifier" ? "default" : "*"];
      }
    }
  }
  hoistVars({ type: "Program", body: ast.body }, moduleScope);
  hoistLexical(ast.body, moduleScope);
  for (const s of ast.body) {
    if (s.type === "ExportNamedDeclaration" && !s.declaration) for (const sp of s.specifiers) exportsMap[sp.exported.name ?? sp.exported.value] = sp.local.name;
    visit(s, moduleScope);
  }
  return { refs, imports, exportsMap, moduleScope };
}

// ---------------------------------------------------------------- anchors
const CLASS_KEYS = new Set(["className", "class", "classNames", "classList"]);
const TOKEN_CLASSY = /^[!@a-z\-\[][\w\-:\/\[\].%#,()&>*=@+'"~^$|!]*$/;
function classify(s, key) {
  // returns [kind, value] or null for a plain string literal
  if (s.length < 2 || s.length > 2000) return null;
  if (s.includes("data:image/svg+xml")) {
    let v = s; const i = s.indexOf("data:image/svg+xml");
    try { v = decodeURIComponent(s.slice(i)); } catch { v = s.slice(i); }
    const j = v.lastIndexOf("</svg>"); if (j > 0) v = v.slice(0, j + 6);
    return ["svg", v.replace(/\s+/g, " ")];
  }
  if (key === "d" && /^[MmLlHhVvCcSsQqTtAaZz0-9\s.,\-eE]{6,}$/.test(s) && /[A-Za-z]/.test(s)) return ["svg", s];
  if (/^--[\w-]+$/.test(s)) return ["cssvar", s];
  const toks = s.trim().split(/\s+/);
  if (CLASS_KEYS.has(key) && toks.every((t) => TOKEN_CLASSY.test(t))) return ["class", [...new Set(toks)].sort().join(" ")];
  if (toks.length >= 2 && toks.every((t) => TOKEN_CLASSY.test(t) && !/^[A-Z]/.test(t))) {
    const cl = toks.filter((t) => /[-:\[]/.test(t)).length;
    if (cl * 2 >= toks.length) return ["class", [...new Set(toks)].sort().join(" ")];
  }
  if (/^[a-z][a-z0-9]*(?:_[a-z0-9]+)+$/.test(s) && s.length <= 80) return ["id", s];
  if (toks.length >= 2 && /[A-Za-z]{2,}/.test(s) && s.length <= 400 && !/[{};=<>]/.test(s) && (/[A-Z]/.test(s[0]) || /[.?!:]$/.test(s) || toks.length >= 4)) return ["text", s.trim()];
  return null;
}
const strOf = (n) => (n.type === "Literal" && typeof n.value === "string" ? n.value : n.type === "TemplateLiteral" && n.expressions.length === 0 ? n.quasis[0].value.cooked : null);

// ---------------------------------------------------------------- unit extraction
function chunkId(file) {
  return file.replace(/\.js$/, "").replace(/-[A-Za-z0-9_-]{8}$/, "");
}

function analyze(src, file) {
  const ast = acorn.parse(src, { ecmaVersion: "latest", sourceType: "module" });
  const { refs, imports, exportsMap } = analyzeScopes(ast);
  refs.sort((a, b) => a.s - b.s);
  const idx = { lo: 0 };
  // cache-slot normalization data
  const cacheBindings = new Set();
  for (const r of refs) if (r.b && r.b.cacheInit) cacheBindings.add(r.b);
  const units = [];
  let skipped = 0;

  const weight = (n) => {
    if (n._w !== undefined) return n._w;
    let w = 1;
    if (n.type === "Literal" && typeof n.value === "string") w += n.value.length;
    else if (n.type === "TemplateElement") w += n.value.raw.length;
    for (const k in n) {
      if (k === "type" || k === "start" || k === "end" || k === "_w") continue;
      const v = n[k];
      if (Array.isArray(v)) { for (const x of v) if (x && typeof x.type === "string") w += weight(x); }
      else if (v && typeof v.type === "string") w += weight(v);
    }
    return (n._w = w);
  };
  function sizeOf(n) { return weight(n); }
  function children(n) {
    const out = [];
    for (const k in n) {
      if (k === "type" || k === "start" || k === "end") continue;
      const v = n[k];
      if (Array.isArray(v)) { for (const x of v) if (x && typeof x.type === "string") out.push(x); }
      else if (v && typeof v.type === "string") out.push(v);
    }
    return out;
  }
  // collect nodes of a unit: all descendants except those inside `cut` spans
  function emitUnit(node, cuts, declNames) {
    const s = node.start, e = node.end;
    const anchors = new Map(); // key kind\0value -> [kind,value]
    const add = (k, v) => anchors.set(k + "\0" + v, [k, v]);
    const inCut = (n) => cuts.some((c) => n.start >= c.start && n.end <= c.end);
    const consumed = new Set();
    const stack = [node];
    const nodes = [];
    while (stack.length) {
      const n = stack.pop();
      if (n !== node && cuts.some((c) => c === n)) continue;
      nodes.push(n);
      for (const c of children(n)) stack.push(c);
    }
    // object-level anchors
    for (const n of nodes) {
      if (n.type === "ObjectExpression") {
        let dm = null, id = null, desc = null;
        for (const p of n.properties) {
          if (p.type !== "Property" || p.computed) continue;
          const k = p.key.name ?? p.key.value;
          if (k === "defaultMessage") { dm = strOf(p.value); consumed.add(p.value); }
          else if (k === "id") { id = strOf(p.value); if (id !== null) consumed.add(p.value); }
          else if (k === "description") { desc = strOf(p.value); }
        }
        if (dm !== null && id !== null) { add("i18n", JSON.stringify([id, dm, desc])); }
        for (const p of n.properties) {
          if (p.type !== "Property" || p.computed) continue;
          const k = p.key.type === "Identifier" ? p.key.name : String(p.key.value);
          const sv = strOf(p.value);
          if (dm !== null && id !== null && (k === "defaultMessage" || k === "id" || k === "description")) continue;
          if (k === "role" || k.startsWith("data-") || k.startsWith("aria-")) { add("attr", sv !== null ? `${k}=${sv}` : k); if (sv !== null) consumed.add(p.value); }
          else if (sv !== null) { const c = classify(sv, k); if (c) { add(c[0], c[1]); consumed.add(p.value); } }
        }
      }
    }
    for (const n of nodes) {
      if (consumed.has(n)) continue;
      let sv = null;
      if (n.type === "Literal" && typeof n.value === "string") sv = [n.value];
      else if (n.type === "TemplateLiteral") sv = n.quasis.map((q) => q.value.cooked).filter((x) => x);
      if (sv) for (const v of sv) { const c = classify(v, null); if (c) add(c[0], c[1]); }
    }
    // ipc: bridge namespace usages and declarations
    const bodyRefs = [];
    let lo = 0, hi = refs.length;
    while (lo < hi) { const m = (lo + hi) >> 1; if (refs[m].s < s) lo = m + 1; else hi = m; }
    for (let i = lo; i < refs.length && refs[i].s < e; i++) {
      const r = refs[i];
      if (cuts.some((c) => r.s >= c.start && r.e <= c.end)) continue;
      bodyRefs.push(r);
      if (r.b && r.b.ns) { if (r.b.pos === r.s) add("ipc", r.b.ns); if (r.mem) add("ipc", `${r.b.ns}.${r.mem}`); }
    }
    if (anchors.size === 0) { skipped++; return; }

    // normalized body
    const edits = []; // [start,end,text]
    const local = new Map(), outer = new Map();
    for (const r of bodyRefs) {
      let ph;
      if (!r.b) continue; // real global
      if (r.b.pos >= s && r.b.pos < e) { if (!local.has(r.b)) local.set(r.b, "a" + (local.size + 1)); ph = local.get(r.b); }
      else { if (!outer.has(r.b)) outer.set(r.b, "g" + (outer.size + 1)); ph = outer.get(r.b); }
      edits.push([r.s, r.e, r.short ? `${r.name}:${ph}` : ph]);
    }
    const memberIdx = [];
    for (const n of nodes) {
      if (n.type === "UnaryExpression" && n.operator === "!" && n.argument.type === "Literal" && (n.argument.value === 0 || n.argument.value === 1) && typeof n.argument.value === "number") edits.push([n.start, n.end, n.argument.value === 0 ? "true" : "false"]);
      else if (n.type === "UnaryExpression" && n.operator === "void" && n.argument.type === "Literal" && n.argument.value === 0) edits.push([n.start, n.end, "undefined"]);
      else if (n.type === "MemberExpression" && n.computed && n.object.type === "Identifier" && n.property.type === "Literal" && typeof n.property.value === "number") memberIdx.push([n.object, n.property]);
      else if (n.type === "CallExpression" && n.arguments.length >= 2 && n.arguments[0].type === "Identifier" && n.arguments[1].type === "Literal" && typeof n.arguments[1].value === "number") memberIdx.push([n.arguments[0], n.arguments[1]]);
      else if (n.type === "VariableDeclarator" && n.id.type === "Identifier" && n.init && n.init.type === "CallExpression" && n.init.arguments.length === 1 && n.init.arguments[0].type === "Literal" && typeof n.init.arguments[0].value === "number") memberIdx.push([n.id, n.init.arguments[0]]);
    }
    const cacheNames = new Set();
    for (const r of bodyRefs) if (r.b && r.b.cacheInit) cacheNames.add(r.s);
    for (const [idn, lit] of memberIdx) if (cacheNames.has(idn.start)) edits.push([lit.start, lit.end, "#"]);
    for (const c of cuts) edits.push([c.start, c.end, "$$cut"]);
    edits.sort((a, b) => a[0] - b[0] || b[1] - a[1]);
    let out = "", pos = s;
    for (const [a, b, t] of edits) { if (a < pos) continue; out += src.slice(pos, a) + t; pos = b; }
    out += src.slice(pos, e);
    const list = [...anchors.values()].sort((x, y) => (x[0] < y[0] ? -1 : x[0] > y[0] ? 1 : x[1] < y[1] ? -1 : x[1] > y[1] ? 1 : 0));
    units.push({ a: list, b: out, h: sha(out), d: declNames, s });
  }

  function declNamesOf(st) {
    const names = [];
    const d = st.type === "ExportNamedDeclaration" || st.type === "ExportDefaultDeclaration" ? st.declaration : st;
    if (!d) return names;
    if ((d.type === "FunctionDeclaration" || d.type === "ClassDeclaration") && d.id) names.push(d.id.name);
    else if (d.type === "VariableDeclaration") for (const x of d.declarations) patIds(x.id, (i) => names.push(i.name));
    return names;
  }
  function split(node, names) {
    if (sizeOf(node) <= CAP) { emitUnit(node, [], names); return; }
    const cuts = [];
    // find maximal oversized descendants; if the node itself is oversized we cut its oversized children
    const walk = (n) => { for (const c of children(n)) { if (sizeOf(c) > CAP) { cuts.push(c); } else walk(c); } };
    walk(node);
    emitUnit(node, cuts, names);
    for (const c of cuts) split(c, []);
  }
  for (const st of ast.body) {
    if (st.type === "ImportDeclaration" || st.type === "ExportAllDeclaration") continue;
    if (st.type === "ExportNamedDeclaration" && !st.declaration) continue;
    split(st, declNamesOf(st));
  }
  return { units, skipped, imports, exportsMap, size: src.length };
}

// ---------------------------------------------------------------- driver
function processFiles(dir, files, renameSeed, renameOut) {
  const out = [];
  for (const f of files) {
    let src = fs.readFileSync(path.join(dir, f), "utf8");
    if (renameSeed !== null) {
      src = renameAll(src, renameSeed);
      fs.writeFileSync(path.join(renameOut, f), src);
    }
    let r;
    try { r = analyze(src, f); } catch (e) { throw new Error(f + ": " + e.message); }
    const c = chunkId(f);
    out.push(JSON.stringify({ t: "chunk", c, f, skipped: r.skipped, units: r.units.length, imports: r.imports, exports: r.exportsMap, size: r.size }));
    for (const u of r.units) out.push(JSON.stringify({ t: "unit", c, f, a: u.a, h: u.h, b: u.b, d: u.d }));
  }
  return out;
}

// Test helper: rename every binding (local, module-level, import/export local side) to random names
// chosen with a seeded PRNG, using the same scope data. Property names, globals and literals stay.
// The renamed chunk is then re-parsed and re-analyzed from scratch by the normal pipeline.
function renameAll(src, seed) {
  const ast = acorn.parse(src, { ecmaVersion: "latest", sourceType: "module" });
  const { refs, moduleScope } = analyzeScopes(ast);
  let x = (seed >>> 0) || 1;
  const rnd = () => { x ^= x << 13; x >>>= 0; x ^= x >>> 17; x ^= x << 5; x >>>= 0; return x / 4294967296; };
  const used = new Set(); const map = new Map();
  const alpha = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$";
  const fresh = () => { for (;;) { const n = alpha[(rnd() * alpha.length) | 0] + "Q" + ((rnd() * 1e6) | 0).toString(36); if (!used.has(n)) { used.add(n); return n; } } };
  const name = (b) => { if (!map.has(b)) map.set(b, fresh()); return map.get(b); };
  const edits = [];
  for (const r of refs) {
    if (!r.b) continue;
    const nm = name(r.b);
    edits.push([r.s, r.e, r.exp ? `${nm} as ${r.name}` : r.short ? `${r.name}:${nm}` : nm]);
  }
  for (const st of ast.body) if (st.type === "ImportDeclaration") for (const sp of st.specifiers) {
    const nm = name(moduleScope.vars.get(sp.local.name));
    if (sp.type === "ImportSpecifier") edits.push([sp.start, sp.end, `${sp.imported.name ?? JSON.stringify(sp.imported.value)} as ${nm}`]);
    else edits.push([sp.local.start, sp.local.end, nm]);
  }
  edits.sort((a, b) => a[0] - b[0]);
  let out = "", pos = 0;
  for (const [a, b, t] of edits) { if (a < pos) continue; out += src.slice(pos, a) + t; pos = b; }
  return out + src.slice(pos);
}

if (isMainThread) {
  const args = process.argv.slice(2);
  const dir = args[0], outFile = args[1];
  const wi = args.indexOf("--workers");
  const nw = wi >= 0 ? Number(args[wi + 1]) : Math.max(1, Math.min(8, os.cpus().length - 1));
  const ri = args.indexOf("--rename");
  const seed = ri >= 0 ? Number(args[ri + 1]) : null;
  const rout = ri >= 0 ? args[ri + 2] : null;
  const oi = args.indexOf("--only");
  let files = fs.readdirSync(dir).filter((f) => f.endsWith(".js")).sort();
  if (oi >= 0) { const pat = args[oi + 1].split(","); files = files.filter((f) => pat.some((p) => f.startsWith(p))); }
  // balance by size: sort big first, deal round robin
  const sized = files.map((f) => [f, fs.statSync(path.join(dir, f)).size]).sort((a, b) => b[1] - a[1]);
  const buckets = Array.from({ length: nw }, () => []);
  sized.forEach(([f], i) => buckets[i % nw].push(f));
  let pending = nw; const results = [];
  for (const b of buckets) {
    const w = new Worker(new URL(import.meta.url), { workerData: { dir, files: b, seed, rout } });
    w.on("message", (m) => { results.push(...m); });
    w.on("error", (e) => { console.error(e); process.exit(2); });
    w.on("exit", () => { if (--pending === 0) { fs.writeFileSync(outFile, results.join("\n") + "\n"); } });
  }
} else {
  parentPort.postMessage(processFiles(workerData.dir, workerData.files, workerData.seed, workerData.rout));
}
