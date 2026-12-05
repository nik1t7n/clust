// Extracts Claude.app's visualize MCP server (show_widget / read_me) as data for clauded: the tool
// definitions and the read_me texts for the desktop platform, exactly as Claude.app serves them to its
// Code-tab sessions (getImagineServerDef("ccd")). The chunk is loaded in plain node with the electron
// side stubbed; only this server's own module runs. Why: Clust sessions had no show_widget at all, and
// copying the texts by hand would drift (docs/perf/host-mcp.md).
// Usage: node extract_visualize.cjs <app/.vite/build dir> > daemon/assets/visualize.json
const Module = require('module');
const orig = Module._load;
const mk = (over) => new Proxy({}, {get:(t,k)=> k in over ? over[k] : (k==='__esModule'?false:stub)});
const stub = new Proxy(function(){}, {get:(t,k)=> k==='__esModule'?false:(k===Symbol.toPrimitive?(()=>''):stub), apply:()=>stub, construct:()=>stub});
const noop = {info(){}, error(){}, warn(){}, debug(){}};
const fs = require('fs');
const dir = fs.realpathSync(process.argv[2]);
// The chunk's file name changes every build; it is the one that exports getImagineServerDef.
const chunk = fs.readdirSync(dir).filter(f => f.endsWith('.js')).map(f => dir + '/' + f)
  .find(f => fs.readFileSync(f, 'utf8').includes('exports.getImagineServerDef'));
if (!chunk) { console.error('no chunk exports getImagineServerDef'); process.exit(1); }
// Everything the chunk requires is the electron app; it needs only a logger, two policy gates
// (inline visualizations allowed, share-edits off) and a policy enum.
const host = mk({p8t: noop, zUt: () => false, VNt: {BlockedByPolicy: 'blocked'}, n: () => false, t: () => true});
Module._load = function(req, parent, isMain) {
  if (parent && parent.filename === chunk) return host;
  return orig.apply(this, arguments);
};
const m = require(chunk);
(async () => {
  const def = m.getImagineServerDef('ccd');
  const enumM = def.tools[1].inputSchema.properties.modules.items.enum;
  const plats = def.tools[1].inputSchema.properties.platform.enum;
  const out = {serverName: def.serverName, tools: def.tools.map(t => ({name: t.name, description: t.description, inputSchema: t.inputSchema})),
               showWidgetResult: (await def.handleToolCall('show_widget', {})).content[0].text, readMe: {}};
  for (const p of ['desktop']) {
    out.readMe[p] = {base: (await def.handleToolCall('read_me', {modules: [], platform: p})).content[0].text, modules: {}};
    for (const mod of enumM) out.readMe[p].modules[mod] = (await def.handleToolCall('read_me', {modules: [mod], platform: p})).content[0].text;
  }
  process.stdout.write(JSON.stringify(out));
})().catch(e => { console.error('ERR', e.stack); process.exit(1); });
