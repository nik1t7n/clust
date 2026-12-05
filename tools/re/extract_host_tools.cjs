// Extracts the host MCP servers Claude.app gives its Code-tab sessions (ccd_session, ccd_session_mgmt,
// ccd_turn, ccd_view, ccd_window, ccd_sidebar, ccd_pr, ccd_host, ccd_directory, ccd_settings,
// ccd_connectors, scheduled-tasks, terminal, ...): every tool's name, description and input schema,
// plus each server's instructions, exactly as Claude.app builds them for a Code session.
//
// Why: a session the owner moves from Claude.app to Clust lost about 120 of these tools and kept 9
// with other schemas, so the model concluded that starting sessions was "turned off"
// (docs/perf/host-mcp.md). Retyping them would drift on every Claude.app update; this reads them.
//
// How: the main-process chunks load in plain node with electron stubbed. The chunk that holds the
// list of internal servers (the array that ends with the `get_roots` server) gets one line appended
// that exports that list; every server's static tools and getDynamicTools(ctx) are read with a
// context of a local Code session. Claude.app's own Code-session filter (servers marked "not in
// Code sessions") is applied the same way.
//
// Usage: node extract_host_tools.cjs <app/.vite/build dir> daemon/assets/host_tools.json
const fs = require('fs');
const Module = require('module');
const os = require('os');

const dir = fs.realpathSync(process.argv[2]);
const stub = new Proxy(function () {}, {
  get: (t, k) => (k === '__esModule' ? false : k === Symbol.toPrimitive ? () => '' : k === 'then' ? undefined : stub),
  apply: () => stub,
  construct: () => stub,
});
const TMP = os.tmpdir() + '/clust-re-stub';
fs.mkdirSync(TMP, { recursive: true });
const ELECTRON = {};
for (const k of ('app ipcMain BrowserWindow BaseWindow WebContentsView View shell dialog nativeTheme screen session ' +
  'systemPreferences Menu MenuItem Tray nativeImage protocol net powerMonitor webContents clipboard globalShortcut ' +
  'Notification crashReporter autoUpdater contentTracing desktopCapturer inAppPurchase MessageChannelMain ' +
  'utilityProcess safeStorage powerSaveBlocker TouchBar webFrameMain netLog pushNotifications').split(' ')) ELECTRON[k] = stub;
ELECTRON.app = new Proxy({
  isPackaged: true, getPath: () => TMP, getAppPath: () => TMP, getVersion: () => '0', getName: () => 'Claude', name: 'Claude',
  getLocale: () => 'en-US', getSystemLocale: () => 'en-US', getPreferredSystemLanguages: () => ['en-US'],
  whenReady: () => new Promise(() => {}), isReady: () => false, on() { return this; }, once() { return this; },
  commandLine: { hasSwitch: () => false, getSwitchValue: () => '', appendSwitch() {} },
}, { get: (t, k) => (k in t ? t[k] : stub) });
globalThis.__sentryElectronMain = stub;
if (!process.getSystemVersion) process.getSystemVersion = () => os.release();
process.type = 'browser';

const builtin = new Set(Module.builtinModules);
const origLoad = Module._load;
Module._load = function (req, parent, isMain) {
  if (req === 'electron' || req.startsWith('electron/')) return ELECTRON;
  const bare = req.replace(/^node:/, '');
  if (builtin.has(bare) || req.startsWith('.') || req.startsWith('/')) return origLoad.apply(this, arguments);
  try { return origLoad.apply(this, arguments); } catch { return stub; }
};
process.on('uncaughtException', () => {});
process.on('unhandledRejection', () => {});
const log = console.log, info = console.info, warn = console.warn, debug = console.debug;
console.log = console.info = console.warn = console.debug = () => {};

let target, listVar;
for (const f of fs.readdirSync(dir).filter((f) => f.endsWith('.js'))) {
  const s = fs.readFileSync(dir + '/' + f, 'utf8');
  const m = s.match(/([\w$]+)=\[[\w$.,]+,\{serverName:[\w$]+,tools:\[\{name:"get_roots"/);
  if (m) { target = dir + '/' + f; listVar = m[1]; break; }
}
if (!target) { console.error('no chunk holds the internal server list (get_roots)'); process.exit(1); }
const src = fs.readFileSync(target, 'utf8');
// The async builder that returns every internal server for a session type ("ccd" = Code tab).
const builderVar = (src.match(new RegExp('async function ([\\w$]+)\\([^)]*\\)\\{[^]{0,200}?\\b' + listVar.replace(/\$/g, '\\$') + '\\.map\\(')) || [])[1];
const filterVar = (src.match(/function [\w$]+\(e\)\{let n=([\w$]+)\[e\.serverName\];if\(typeof n!="object"\|\|!e\.handleToolCall\)return e;/) || [])[1];
const origCompile = Module.prototype._compile;
Module.prototype._compile = function (content, filename) {
  if (filename === target) {
    content = content.replace(/\n\/\/# sourceMappingURL=[^\n]*\n/,
      `\n;exports.__servers=${listVar};${builderVar ? `exports.__build=${builderVar};` : ''}${filterVar ? `exports.__codeFilter=${filterVar};` : ''}\n`);
  }
  return origCompile.call(this, content, filename);
};
const chunk = require(target);
(async () => {
let servers = chunk.__servers;
if (chunk.__build) {
  try { servers = await Promise.race([chunk.__build(undefined, false, 'ccd', [], true, undefined, undefined, undefined, 'individual', false, false, false),
    new Promise((_, rej) => setTimeout(() => rej(new Error('timeout')), 20000))]); } catch (e) { console.error('builder failed, static list only:', e.stack.split('\n').slice(0,3).join(' / ')); }
}
if (process.env.RE_DEBUG) console.error('builder', !!chunk.__build, 'servers', servers.map(s => s && s.serverName).join(','));
if (!Array.isArray(servers) || servers.length < 5) { console.error('server list not found'); process.exit(1); }
const codeFilter = chunk.__codeFilter || {};

// A local Code-tab session on this Mac, as Claude.app describes it to its servers.
const ctx = new Proxy({
  sessionType: 'ccd', sessionId: 'local_00000000-0000-0000-0000-000000000000', isSSH: false, cliOnSshHost: false,
  setupToolsEnabled: false, offersArtifactPane: () => true, offersPrPane: () => true, isUnattendedSession: () => false,
  isKnownUnattendedSession: () => false, sessionViaHostCliLauncher: () => false, hasBrowserPane: true,
  sessionCwd: os.homedir(), model: 'claude-opus-5-5', platform: 'darwin',
}, { get: (t, k) => (k in t ? t[k] : undefined) });

const ctxHost = new Proxy({}, { get: (t, k) => (k === 'isSSH' || k === 'terminalsOnHost' ? true : ctx[k]) });

const plain = (v) => JSON.parse(JSON.stringify(v, (k, x) => (typeof x === 'function' ? undefined : x)));
const out = { servers: {} };
for (const s of servers) {
  const name = s && s.serverName;
  if (typeof name !== 'string' || !name) continue;
  if (codeFilter[name] === 'not in Code sessions') continue;
  let enabled = true;
  try { enabled = s.isEnabled ? !!s.isEnabled(ctx) : true; } catch { enabled = 'unknown'; }
  let tools = [];
  try { tools = [...(s.tools || [])]; } catch (e) { if (process.env.RE_DEBUG) console.error(name, 'tools', e.message); }
  try { if (s.getDynamicTools) tools.push(...s.getDynamicTools(ctx)); } catch (e) { if (process.env.RE_DEBUG) console.error(name, 'dynamic', e.stack.split('\n').slice(0,2).join(' / ')); }
  // Some tools depend on where the session's shell runs: the terminal server lists its tab tools
  // only when this host may run terminals for the session (an SSH session with terminals on the
  // host). Reading once more with that context and joining by name (first read wins) lists them.
  try { if (s.getDynamicTools) tools.push(...s.getDynamicTools(ctxHost)); } catch (e) {}
  if (process.env.RE_DEBUG) console.error('server', name, 'static', (s.tools || []).length, 'total', tools.length);
  const lists = codeFilter[name] && typeof codeFilter[name] === 'object' ? (codeFilter[name].lists || codeFilter[name].answers) : null;
  if (lists) tools = tools.filter((t) => { try { return lists(t.name); } catch { return true; } });
  const seen = new Set();
  const defs = [];
  for (const t of tools) {
    if (!t || typeof t.name !== 'string' || seen.has(t.name)) continue;
    seen.add(t.name);
    let description = t.description;
    if (typeof description !== 'string') description = '';
    defs.push(plain({ name: t.name, description, inputSchema: t.inputSchema || { type: 'object', properties: {} },
      annotations: t.annotations, alwaysLoad: t.alwaysLoad, searchHint: t.searchHint }));
  }
  if (!defs.length) continue;
  out.servers[name] = { enabledInCode: enabled, instructions: typeof s.instructions === 'string' ? s.instructions : undefined, tools: defs };
}
console.log = log; console.info = info; console.warn = warn; console.debug = debug;
// Clust serves these; a build of Claude.app that renamed or dropped one must not silently empty them.
const served = ['ccd_session', 'ccd_session_mgmt', 'ccd_turn', 'visualize'];
const lost = served.filter((n) => !(out.servers[n] && out.servers[n].tools.length));
if (lost.length) { console.error('extract_host_tools: no tools for ' + lost.join(', ') + '; host_tools.json left as it was'); process.exit(1); }
fs.writeFileSync(process.argv[3], JSON.stringify(out, null, 1) + '\n');
process.exit(0);
})();
