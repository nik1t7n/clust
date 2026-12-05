// Extracts the lists Claude.app uses to give each app a computer-use tier (browsers, trading and
// remote-desktop apps are view-only, terminals and IDEs take left clicks only, the rest is full):
// bundle ids, bundle-id prefixes and the name words it matches when the bundle id is unknown.
//
// Why: Clust runs Claude.app's computer-use tools (ComputerUse.swift). A hand-written list missed
// most terminals and browsers (WezTerm, Alacritty, Chrome Canary, Windsurf ... got full typing
// rights). The lists live in Claude.app's bundle and change with it, so they are read from there on
// every update (tools/re/update.sh), like the tool definitions (extract_host_tools.cjs).
//
// How: each list is found by what it holds (a member it must contain), never by its minified name,
// which changes every build; when several literals hold the member, the largest is Claude.app's
// full list (the smaller ones are subsets used for other checks). The script fails, and the
// generated file is left alone, when a list is missing.
//
// Usage: node extract_cu_apps.cjs <app/.vite/build dir> app/Sources/ClaudeNative/Generated/ComputerUseApps.swift
const fs = require('fs');
const path = require('path');

const dir = process.argv[2];
const text = fs.readdirSync(dir).filter((f) => f.endsWith('.js')).map((f) => fs.readFileSync(path.join(dir, f), 'utf8')).join('\n');

const lists = [];
// new Set("a,b,c".split(",")) and "a.b.c".split(".")
for (const m of text.matchAll(/"([^"\\]{20,})"\.split\("([.,])"\)/g)) lists.push(m[1].split(m[2]));
// new Set(["a","b"]) and ["a","b"]
for (const m of text.matchAll(/\[((?:"[^"\\]*",?){3,})\]/g)) {
  try { lists.push(JSON.parse('[' + m[1].replace(/,$/, '') + ']')); } catch {}
}
const pick = (...members) => {
  const xs = lists.filter((l) => members.every((m) => l.includes(m))).sort((a, b) => b.length - a.length);
  return xs.length ? [...new Set(xs[0])] : null;
};

const out = {
  browserBundles: pick('com.apple.Safari', 'com.google.Chrome'),
  terminalBundles: pick('com.apple.Terminal', 'com.googlecode.iterm2'),
  tradingBundles: pick('com.webull.desktop.v1'),
  remoteBundles: pick('com.apple.ScreenSharing'),
  remotePrefixes: pick('com.splashtop.'),
  browserNames: pick('safari', 'chrome', 'firefox'),
  terminalNames: pick('terminal', 'iterm', 'wezterm'),
  tradingNames: pick('bloomberg', 'thinkorswim'),
  remoteNames: pick('remote desktop', 'teamviewer'),
};
// The macOS key combos that need the systemKeyCombos grant: the array of the "darwin" Set, built in
// the bundle from a few helper lists (spreads and constants); those definitions are found by name
// inside the same source and evaluated in an empty sandbox.
function darwinCombos() {
  // Minified names repeat across chunks: read the definitions in the chunk that holds the Set.
  const file = fs.readdirSync(dir).filter((f) => f.endsWith('.js')).find((f) => fs.readFileSync(path.join(dir, f), 'utf8').includes('darwin:new Set(['));
  if (!file) return null;
  const text = fs.readFileSync(path.join(dir, file), 'utf8');
  const at = text.indexOf('darwin:new Set([');
  if (at < 0) return null;
  const start = at + 'darwin:new Set('.length;
  let depth = 0, end = start, q = null;
  for (let i = start; i < text.length; i++) {
    const c = text[i];
    if (q) { if (c === '\\') i++; else if (c === q) q = null; continue; }
    if (c === '"' || c === "'" || c === '`') q = c;
    else if (c === '[' || c === '(') depth++;
    else if (c === ']' || c === ')') { depth--; if (depth === 0) { end = i + 1; break; } }
  }
  const defs = [];
  const seen = new Set();
  const defOf = (name) => {
    const m = new RegExp('[,{;\\s]' + name.replace(/\$/g, '\\$') + '=').exec(text);
    if (!m) return null;
    let i = m.index + m[0].length, d = 0, qq = null;
    const from = i;
    for (; i < text.length; i++) {
      const c = text[i];
      if (qq) { if (c === '\\') i++; else if (c === qq) qq = null; continue; }
      if (c === '"' || c === "'" || c === '`') qq = c;
      else if ('([{'.includes(c)) d++;
      else if (')]}'.includes(c)) { if (d === 0) break; d--; }
      else if ((c === ',' || c === ';') && d === 0) break;
    }
    return text.slice(from, i);
  };
  const idents = (src) => src.replace(/`(?:\\.|[^`])*`|"(?:\\.|[^"])*"|'(?:\\.|[^'])*'/g, '').replace(/=>|\.\.\./g, ' ').match(/(?<![.\w$])[A-Za-z_$][\w$]*/g) || [];
  const known = new Set(['Array', 'from', 'flatMap', 'map', 'e', 't', 'n', 'new', 'Set']);
  const resolve = (src) => {
    for (const id of idents(src)) {
      if (known.has(id) || seen.has(id)) continue;
      seen.add(id);
      const d = defOf(id);
      if (d == null) continue;
      resolve(d);
      defs.push(`var ${id}=${d};`);
    }
  };
  const arr = text.slice(start, end);
  resolve(arr);
  const vm = require('vm');
  try { return [...new Set(vm.runInNewContext(defs.join('\n') + arr, {}))]; } catch (e) { console.error('darwin combos: ' + e.message); return null; }
}
out.systemCombos = darwinCombos();

const missing = Object.entries(out).filter(([, v]) => !v || !v.length).map(([k]) => k);
if (missing.length) { console.error('missing computer-use app lists: ' + missing.join(', ')); process.exit(1); }

const sw = (xs) => '[\n' + xs.map((x) => '        ' + JSON.stringify(x) + ',').join('\n') + '\n    ]';
const swift = `// Generated by tools/re/extract_cu_apps.cjs from Claude.app's bundle. Do not edit.
// Claude.app's computer-use app categories: browsers, trading and remote-desktop apps are
// view-only ("read"), terminals and IDEs take left clicks only ("click"), the rest is "full".

enum ComputerUseApps {
${Object.entries(out).map(([k, v]) => `    static let ${k}: Set<String> = ${sw(v)}`).join('\n')}
}
`;
fs.writeFileSync(process.argv[3], swift);
process.stderr.write(`computer-use apps: ${Object.entries(out).map(([k, v]) => `${k} ${v.length}`).join(', ')}\n`);
