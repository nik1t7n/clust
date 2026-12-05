// Extracts the instructions Claude.app appends to a Code-tab session's system prompt (how to start
// and propose sessions, the task list and wrap-up, the panes, the Terminal panel, pull requests,
// CI monitor events, a side session's own brief, the <side-sessions-event> note) from its bundle.
//
// Why: Clust serves Claude.app's host tools with its exact definitions (extract_host_tools.cjs), but
// the model learns *when* to use them from these sections; without them a session in Clust used
// start_session differently from the same session in Claude.app (docs/perf/host-mcp.md).
//
// How: the chunk that exports the "## Starting other sessions" section is loaded in plain node with
// electron stubbed, and each section is picked by what it is (its opening words), not by the
// minified export name, which changes every build. Where Claude.app keeps variants of one section
// for its feature flags, the fullest local-session variant is taken (the longest), which is the one
// Claude.app 18.44023 gives a local Code session.
//
// Usage: node extract_host_prompt.cjs <app/.vite/build dir> daemon/assets/host_prompt.json
const fs = require('fs');
const Module = require('module');

const dir = fs.realpathSync(process.argv[2]);
const stub = new Proxy(function () {}, {
  get: (t, k) => (k === '__esModule' ? false : k === Symbol.toPrimitive ? () => '' : k === 'then' ? undefined : stub),
  apply: () => stub,
  construct: () => stub,
});
const origLoad = Module._load;
Module._load = function (req) {
  if (req === 'electron') return { app: { isPackaged: true, getPath: () => '/tmp' } };
  try { return origLoad.apply(this, arguments); } catch { return stub; }
};
process.on('uncaughtException', () => {});
console.warn = console.info = console.log = () => {};

// The chunk whose exports hold the sections (others only quote them).
let target, c;
for (const f of fs.readdirSync(dir).filter((f) => f.endsWith('.js'))) {
  const s = fs.readFileSync(dir + '/' + f, 'utf8');
  if (!s.includes('## Starting other sessions') || !s.includes('Task list and wrap-up')) continue;
  let m;
  try { m = require(dir + '/' + f); } catch { continue; }
  if (Object.values(m || {}).some((v) => typeof v === 'string' && v.startsWith('\n\n## Starting other sessions\n\nWork'))) { target = dir + '/' + f; c = m; break; }
}
if (!target) { console.error('no chunk exports the session prompt sections'); process.exit(1); }
const strs = Object.values(c).filter((v) => typeof v === 'string');
const fns = Object.values(c).filter((v) => typeof v === 'function');
const call = (f, ...a) => { try { const r = f(...a); return typeof r === 'string' ? r : null; } catch { return null; } };

const one = (pred, pick = 'longest') => {
  const xs = strs.filter(pred).sort((a, b) => a.length - b.length);
  return xs.length ? (pick === 'longest' ? xs[xs.length - 1] : xs[0]) : null;
};
const viaFn = (args, pred) => {
  for (const f of fns) { const r = call(f, ...args); if (r && pred(r)) return { f, r }; }
  return null;
};

const sections = {
  files_links: one((s) => s.startsWith('\n\nWhen referencing files in your responses')),
  file_pane: one((s) => s.startsWith("\n\nThe app's file pane")),
  panes: (viaFn([{ terminal: true, pr: true, artifact: false }], (r) => r.startsWith("\n\nTo show the user this session's diff")) || {}).r,
  terminal_links: one((s) => s.startsWith('\n\nLink a Terminal panel tab')),
  sessions: one((s) => s.startsWith('\n\n## Starting other sessions\n\nWork')),
  decide_start: one((s) => s.startsWith('- Decide whether to offer')),
  no_cloud: one((s) => s.includes('cannot start cloud sessions')),
  pr: one((s) => s.startsWith('\n\nAfter opening a PR'), 'shortest'),
  ci_monitor: one((s) => s.startsWith('\n\nThe desktop app may send this session `<ci-monitor-event>`')),
  computer: one((s) => s.includes('mcp__computer-use__request_access')),
  task_list: (viaFn(['pr', true, true, 'none'], (r) => r.startsWith('\n\n# Task list and wrap-up')) || {}).r,
};
const childFn = viaFn(['local_PARENT', { canStartSessions: true, canListSessions: true }], (r) => r.startsWith('\n\n## You are a session started from another session'));
const out = {
  source: require('path').basename(target),
  sections,
  child: childFn ? childFn.r : null,
  side_event: one((s) => s.startsWith('<side-sessions-event>'), 'shortest'),
};
const missing = [...Object.entries(sections).filter(([, v]) => !v).map(([k]) => k), ...(out.child ? [] : ['child']), ...(out.side_event ? [] : ['side_event'])];
if (missing.length) { console.error('missing sections: ' + missing.join(', ')); process.exit(1); }
fs.writeFileSync(process.argv[3], JSON.stringify(out, null, 1) + '\n');
process.stderr.write(`host prompt: ${Object.keys(sections).length} sections, ${Object.values(sections).reduce((a, s) => a + s.length, 0)} chars\n`);
process.exit(0);
