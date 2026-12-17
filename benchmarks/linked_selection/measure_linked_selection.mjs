/**
 * measure_linked_selection.mjs
 *
 * Brush-to-linked-view latency. The page shows a histogram of x with an
 * interval brush, a histogram of y filtered by that brush and, where the
 * workflow has one, a spatial map of the points with the selection
 * highlighted. The probe drags a sequence of fixed brushes over the x
 * histogram and, for each, reports the time from the last pointer move of the
 * drag to the first frame in which the linked view shows the final state:
 *
 *   mosaic       (rMosaic, R or WASM DuckDB): the linked histogram's Mosaic
 *                client receives the final result and its plot is redrawn.
 *   mosaic_gl    (dbVisuals viewer): as mosaic, and the deck.gl map receives
 *                the final selection mask and renders a frame.
 *   shiny_ggplot (static baseline): the server's last redraw of the linked
 *                histogram and of the map has loaded in the page.
 *
 * "Final" is decided after the page has been quiet for --quiet-ms, so
 * superseded intermediate results never count as the endpoint. Counts (the
 * linked histogram's total, the map's selected points, the brush extent in
 * data units) are returned for the R driver to check against DuckDB.
 *
 *   node measure_linked_selection.mjs --kind=mosaic|mosaic_gl|shiny_ggplot
 *        (--html=<widget.html> | --url=<http://...>) --rows=<n> [--brushes=8]
 *        [--ready-timeout=600000] [--brush-timeout=120000] [--quiet-ms=1500]
 */
import { chromium } from 'playwright';
import fs from 'node:fs';
import path from 'node:path';
import { createServer } from 'node:http';
import { installBrowserAssets } from '../lib/browser_assets.mjs';
import { installDeckProbe, waitForDeck } from '../lib/deck_render_probe.mjs';
import { launchOptions, webglIdentity, extraChromiumArgs, installDirectoryRoute } from '../lib/browser_launch.mjs';

const opt = Object.fromEntries(process.argv.slice(2).filter(a => a.startsWith('--'))
  .map(a => { const [k, ...v] = a.slice(2).split('='); return [k, v.join('=')]; }));
const kind = opt.kind;
const rows = Number(opt.rows || 0);
const nBrushes = Number(opt.brushes || 8);
const readyTimeout = Number(opt['ready-timeout'] || 600000);
const brushTimeout = Number(opt['brush-timeout'] || 120000);
const quietMs = Number(opt['quiet-ms'] || 1500);
if (!['mosaic', 'mosaic_gl', 'shiny_ggplot'].includes(kind) || (!opt.html && !opt.url) || !rows) {
  console.error('Usage: node measure_linked_selection.mjs --kind=... (--html=... | --url=...) --rows=n');
  process.exit(1);
}
// Brush starts as fractions of the x histogram's plotted range; each brush is
// 25% wide and starts outside the previous one, so every drag draws a new brush
// instead of moving the old one.
const STARTS = [0.10, 0.45, 0.20, 0.55, 0.05, 0.40, 0.70, 0.15, 0.50, 0.25, 0.60, 0.30];
const WIDTH = 0.25;
const HOVER_MS = 200;

async function serveDirectory(root) {
  const base = fs.realpathSync(root);
  const mime = {'.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.wasm': 'application/wasm',
    '.json': 'application/json', '.arrows': 'application/vnd.apache.arrow.stream',
    '.arrow': 'application/vnd.apache.arrow.file', '.parquet': 'application/octet-stream', '.csv': 'text/csv'};
  const server = createServer((req, res) => {
    try {
      const file = fs.realpathSync(path.resolve(base, '.' + decodeURIComponent(new URL(req.url, 'http://x').pathname)));
      if (!file.startsWith(base + path.sep)) { res.writeHead(403); res.end(); return; }
      res.setHeader('Content-Type', mime[path.extname(file)] || 'application/octet-stream');
      res.end(fs.readFileSync(file));
    } catch { res.writeHead(404); res.end(); }
  });
  const bound = await new Promise(done => {
    server.once('error', () => done(false));
    server.listen(0, '127.0.0.1', () => done(true));
  });
  return bound ? server : null;
}

// Installed before navigation: pointer-move timestamps during a drag and a
// timestamp for every animation frame while a brush is being measured.
function instrument() {
  const ls = window.__ls = {dragging: false, lastMove: null, recording: false, frames: [],
    results: [], mutations: [], deckProps: [], deckRenders: [], shinyValues: [], imgLoads: []};
  for (const type of ['pointermove', 'mousemove']) {
    window.addEventListener(type, () => { if (ls.dragging) ls.lastMove = performance.now(); }, true);
  }
  document.addEventListener('load', e => {
    if (ls.recording && e.target?.tagName === 'IMG') {
      ls.imgLoads.push({t: performance.now(), id: e.target.closest('.shiny-plot-output')?.id || null});
    }
  }, true);
  const tick = () => { if (ls.recording) ls.frames.push(performance.now()); requestAnimationFrame(tick); };
  requestAnimationFrame(tick);
}

// Page-side helpers shared by readiness, hooks and endpoints.
function pageHelpers() {
  window.__lsHelpers = {
    coordinator() {
      const inst = window.__mosaic_glInstances && Object.values(window.__mosaic_glInstances)[0];
      if (inst?.coordinator) return inst.coordinator;
      try { return window.vgplot?.coordinator?.() || null; } catch { return null; }
    },
    histSvgs() {
      return [...document.querySelectorAll('svg')].filter(s => s.querySelector('g[aria-label="rect"] rect'));
    },
    fieldText(client) {
      try { return (client.channels || []).map(ch => String(ch.field ?? '')).join(' '); } catch { return ''; }
    },
    sumCounts(data) {
      const col = data?.getChild?.('y');
      if (col) { let s = 0; for (const v of col.toArray()) s += Number(v); return s; }
      const list = Array.isArray(data) ? data : data?.toArray?.();
      return Array.isArray(list) ? list.reduce((s, r) => s + Number(r?.y ?? 0), 0) : null;
    }
  };
}

async function waitFor(page, fn, arg, timeout) {
  const end = Date.now() + timeout;
  let last = null;
  while (Date.now() < end) {
    last = await page.evaluate(fn, arg).catch(e => ({error: String(e)}));
    if (last === true || last?.ok) return last;
    await page.waitForTimeout(100);
  }
  return {ok: false, timeout: true, last};
}

const consoleErrors = [];
let server = null;
let browser = null;
const out = {kind, rows, success: false, brushes: [], console_errors: consoleErrors,
  browser_extra_args: extraChromiumArgs().join(' ')};
try {
  let url = opt.url;
  out.load_mode = 'http';
  if (opt.html) {
    const html = path.resolve(opt.html);
    server = await serveDirectory(path.dirname(html));
    url = server ? `http://127.0.0.1:${server.address().port}/${encodeURIComponent(path.basename(html))}` : null;
  }
  browser = await chromium.launch(launchOptions());
  const page = await browser.newPage({viewport: {width: 1280, height: 720}});
  const assets = await installBrowserAssets(page);
  if (opt.html && !server) {
    ({url} = await installDirectoryRoute(page, path.dirname(path.resolve(opt.html)), path.basename(opt.html)));
    out.load_mode = 'route';
  }
  page.on('console', m => { if (m.type() === 'error') consoleErrors.push(m.text()); });
  page.on('pageerror', e => consoleErrors.push(String(e)));
  await page.addInitScript(instrument);
  await page.addInitScript(pageHelpers);
  if (kind === 'mosaic_gl') await page.addInitScript(installDeckProbe);
  const t0 = Date.now();
  await page.goto(url, {waitUntil: 'domcontentloaded', timeout: readyTimeout});

  // Initial state: both histograms drawn (and the map, for the viewer).
  const ready = kind === 'shiny_ggplot'
    ? await waitFor(page, () => ['xhist', 'yhist', 'map'].every(id => {
        const img = document.querySelector(`#${id} img`);
        return img && img.complete && img.naturalWidth > 0;
      }) && !document.documentElement.classList.contains('shiny-busy') && typeof window.$ === 'function', null, readyTimeout)
    : await waitFor(page, () => window.__lsHelpers.histSvgs().length >= 2 && !!window.__lsHelpers.coordinator(), null, readyTimeout);
  if (ready !== true && !ready?.ok) throw new Error(`initial views not ready: ${JSON.stringify(ready)}`);
  if (kind === 'mosaic_gl') {
    const deck = await waitForDeck(page, rows, readyTimeout);
    if (!deck.success) throw new Error(`deck.gl map not ready: ${deck.error || JSON.stringify(deck)}`);
  }
  out.ready_s = (Date.now() - t0) / 1000;
  out.webgl = await webglIdentity(page).catch(() => null);

  // Hooks on the linked views (installed after the initial render).
  const hooked = await page.evaluate(kind => {
    const ls = window.__ls;
    const h = window.__lsHelpers;
    if (kind === 'shiny_ggplot') {
      window.$(document).on('shiny:value', e => { if (ls.recording) ls.shinyValues.push({t: performance.now(), name: e.name}); });
      return {ok: true};
    }
    const coord = h.coordinator();
    const clients = [...(coord.clients || [])];
    const target = clients.find(c => /"y"/.test(h.fieldText(c)) && !/"x"/.test(h.fieldText(c)));
    if (!target) return {ok: false, error: 'linked histogram client not found', clients: clients.map(h.fieldText)};
    const queryResult = target.queryResult;
    target.queryResult = function (data) {
      if (ls.recording) ls.results.push({t: performance.now(), total: h.sumCounts(data)});
      return queryResult.call(this, data);
    };
    window.__lsTarget = target;
    // Observe the linked histogram's own subtree: the smallest ancestor of its
    // SVG that does not also hold the brushed histogram, whose brush overlay
    // changes during the drag.
    const [xsvg, ysvg] = h.histSvgs();
    let host = ysvg;
    while (host.parentElement && !host.parentElement.contains(xsvg)) host = host.parentElement;
    new MutationObserver(() => { if (ls.recording) ls.mutations.push(performance.now()); })
      .observe(host, {subtree: true, childList: true, attributes: true, characterData: true});
    if (kind === 'mosaic_gl') {
      const deck = window.__dbvizDeckProbe.deck;
      const setProps = deck.setProps.bind(deck);
      const previous = deck.props.onAfterRender;
      setProps({onAfterRender: (...a) => { previous?.(...a); if (ls.recording) ls.deckRenders.push(performance.now()); }});
      deck.setProps = props => { if (ls.recording && props?.layers) ls.deckProps.push(performance.now()); return setProps(props); };
    }
    return {ok: true};
  }, kind);
  if (!hooked.ok) throw new Error(JSON.stringify(hooked));

  const geom = await page.evaluate(kind => {
    if (kind === 'shiny_ggplot') {
      const r = document.querySelector('#xhist img').getBoundingClientRect();
      return {x0: r.left, x1: r.right, y: r.top + r.height / 2};
    }
    const bars = [...window.__lsHelpers.histSvgs()[0].querySelectorAll('g[aria-label="rect"] rect')]
      .map(r => r.getBoundingClientRect());
    return {x0: Math.min(...bars.map(r => r.left)), x1: Math.max(...bars.map(r => r.right)),
      y: (Math.min(...bars.map(r => r.top)) + Math.max(...bars.map(r => r.bottom))) / 2};
  }, kind);
  out.brush_px = geom;

  for (let k = 0; k < nBrushes; k++) {
    const start = STARTS[k % STARTS.length];
    const xs = geom.x0 + start * (geom.x1 - geom.x0);
    const xe = xs + WIDTH * (geom.x1 - geom.x0);
    await page.mouse.move(xs, geom.y);
    await page.waitForTimeout(HOVER_MS);
    await page.evaluate(() => {
      const ls = window.__ls;
      for (const key of ['frames', 'results', 'mutations', 'deckProps', 'deckRenders', 'shinyValues', 'imgLoads']) ls[key] = [];
      if (window.__bench) window.__bench.length = 0;
      ls.lastMove = null; ls.dragging = true; ls.recording = true;
    });
    await page.mouse.down();
    await page.mouse.move(xe, geom.y, {steps: 5});
    await page.mouse.up();
    const tInput = await page.evaluate(() => { window.__ls.dragging = false; return window.__ls.lastMove; });

    // Quiet: nothing new for quietMs, Shiny idle, and the linked view updated.
    const quiet = await waitFor(page, ({kind, tInput, quietMs}) => {
      const ls = window.__ls;
      const times = [...ls.results.map(r => r.t), ...ls.mutations, ...ls.deckProps, ...ls.deckRenders,
        ...ls.shinyValues.map(v => v.t), ...ls.imgLoads.map(v => v.t)];
      const last = times.length ? Math.max(...times) : -Infinity;
      const busy = document.documentElement.classList.contains('shiny-busy');
      const updated = kind === 'shiny_ggplot'
        ? ls.imgLoads.some(l => l.id === 'yhist' && l.t >= tInput)
        : ls.results.some(r => r.t >= tInput);
      return {ok: updated && !busy && performance.now() - last > quietMs};
    }, {kind, tInput, quietMs}, brushTimeout);
    const record = {index: k + 1, start, width: WIDTH, t_input: tInput};
    if (!quiet.ok) {
      out.brushes.push({...record, error: `no settled linked update within ${brushTimeout} ms`});
      break;
    }
    Object.assign(record, await page.evaluate(({kind, tInput}) => {
      const ls = window.__ls;
      const frameAfter = t => ls.frames.find(f => f >= t) ?? null;
      const r = {};
      if (kind === 'shiny_ggplot') {
        const loads = id => ls.imgLoads.filter(l => l.id === id && l.t >= tInput);
        const lastOf = id => { const l = loads(id); return l.length ? l[l.length - 1].t : null; };
        const msg = id => [...(window.__bench || [])].reverse().find(m => m.output === id) || null;
        const yh = lastOf('yhist'), mp = lastOf('map');
        r.hist_ms = yh == null ? null : frameAfter(yh) - tInput;
        r.map_ms = mp == null ? null : frameAfter(mp) - tInput;
        r.hist_total = msg('yhist')?.count ?? null;
        r.map_selected = msg('map')?.count ?? null;
        r.lo = msg('yhist')?.lo ?? null;
        r.hi = msg('yhist')?.hi ?? null;
        r.updates = loads('yhist').length;
        return r;
      }
      const after = ls.results.filter(x => x.t >= tInput);
      const final = after[after.length - 1].total;
      let i = after.length - 1;
      while (i > 0 && after[i - 1].total === final) i--;
      const tDom = ls.mutations.find(m => m >= after[i].t);
      r.hist_ms = tDom == null ? null : frameAfter(tDom) - tInput;
      r.hist_total = final;
      r.updates = after.length;
      const clauses = (window.__lsTarget.filterBy?.clauses || []).filter(c => c?.predicate != null);
      const clause = clauses.find(c => Array.isArray(c.value) && c.value.length === 2 && c.value.every(Number.isFinite));
      r.lo = clause ? Math.min(...clause.value) : null;
      r.hi = clause ? Math.max(...clause.value) : null;
      // The selection's own SQL: depending on the Mosaic version an interval
      // brush on a binned histogram selects raw values or whole bins, so the
      // R driver counts exactly this predicate rather than assuming one.
      r.predicate = clauses.length ? clauses.map(c => `(${String(c.predicate)})`).join(' AND ') : null;
      if (kind === 'mosaic_gl') {
        const sets = ls.deckProps.filter(t => t >= tInput);
        const tSet = sets[sets.length - 1];
        const tRender = tSet == null ? null : ls.deckRenders.find(t => t >= tSet);
        r.map_ms = tRender == null ? null : tRender - tInput;
        const deck = window.__dbvizDeckProbe.deck;
        const layer = deck.layerManager.getLayers().find(l => l.props?.data?.attributes?.getFillColor?.value);
        const fill = layer?.props.data.attributes.getFillColor;
        if (fill) {
          const size = fill.size || 4;
          let selected = 0;
          for (let j = size - 1; j < fill.value.length; j += size) if (fill.value[j] > 0) selected++;
          r.map_selected = selected;
        } else r.map_selected = null;
      }
      return r;
    }, {kind, tInput}));
    out.brushes.push(record);
    await page.evaluate(() => { window.__ls.recording = false; });
  }
  const complete = out.brushes.length === nBrushes && out.brushes.every(b => !b.error && b.hist_ms != null &&
    (kind === 'mosaic' || b.map_ms != null));
  out.success = complete && consoleErrors.length === 0;
  out.missing_assets = assets.missing || [];
  if (out.missing_assets.length) out.success = false;
} catch (e) {
  out.error = String(e?.message || e);
} finally {
  await browser?.close().catch(() => {});
  server?.close();
  console.log(JSON.stringify(out));
}
