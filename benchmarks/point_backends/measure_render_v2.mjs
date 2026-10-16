/**
 * measure_render_v2.mjs
 *
 * Measures time until actual DATA POINTS appear in the browser (not just
 * axes or empty containers). Uses frame-level checks with data-specific detection:
 *
 *   - deck.gl:       the live layer reports the expected instance count
 *   - plotly SVG:    .scatterlayer .trace path elements (data points)
 *   - Mosaic SVG:    SVG <circle> elements (dot mark)
 *   - Mosaic Raster: SVG <image> element with a non-empty href
 *   - plotly WebGL:  canvas with opaque pixels in the centre
 *   - ggplot2 img:   <img> element (static PNG)
 *   - vitessceR:     the scatterplot header reports the expected observation
 *                    count and its canvas has opaque pixels in the centre
 *
 * The canvas rule reads alpha. An empty WebGL canvas reads back as transparent
 * black (0,0,0,0), and an RGB-only "non-white" test scores that maximally — a
 * deck with zero rows was indistinguishable from a full one (NEW-02). Where the
 * backend exposes a row count, that count is the endpoint instead of pixels.
 *
 * Once meaningful content is detected on two consecutive animation frames,
 * the current navigation-relative performance clock is returned.
 *
 * Usage:
 *   node measure_render_v2.mjs <html_file> [max_wait_ms] [expected_rows]
 *
 * Outputs JSON: { render_ms, success, method, observed_rows, expected_rows, opaque, sampled,
 *                 webgl_renderer, webgl_vendor, browser_extra_args }
 */

import { chromium } from "playwright";
import { installBrowserAssets } from '../lib/browser_assets.mjs';
import fsSync from 'node:fs';
import { resolve, dirname, basename, extname, sep } from "path";
import { createServer } from "http";
import { readFile, realpath } from "fs/promises";
import {installDeckProbe, waitForDeck} from "../lib/deck_render_probe.mjs";
import {launchOptions, webglIdentity, extraChromiumArgs, installDirectoryRoute} from "../lib/browser_launch.mjs";

const positional = process.argv.slice(2).filter(a => !a.startsWith("--"));
const flags = new Set(process.argv.slice(2).filter(a => a.startsWith("--")));
const htmlPath = positional[0];
const maxWaitMs = parseInt(positional[1] || "120000", 10);
const expectedRows = Number(positional[2] || 0);
// --serve loads the page over a local HTTP server rooted at the HTML's
// directory, the same origin model as RStudio's Viewer and Shiny. Relative
// Arrow/Parquet data files cannot be fetched from a file:// page.
const serve = flags.has("--serve");

if (!htmlPath) {
  console.error("Usage: node measure_render_v2.mjs <html_file> [max_wait_ms] [expected_rows] [--serve]");
  process.exit(1);
}

const absPath = resolve(htmlPath);
const STABLE_FRAMES = 2;
const MIN_OPAQUE = 5;

async function serveDirectory(root) {
  const base = await realpath(root);
  const mime = {'.html':'text/html', '.js':'text/javascript', '.css':'text/css', '.wasm':'application/wasm',
    '.json':'application/json', '.arrows':'application/vnd.apache.arrow.stream', '.parquet':'application/octet-stream'};
  const server = createServer(async (req, res) => {
    try {
      const file = await realpath(resolve(base, '.' + decodeURIComponent(new URL(req.url, 'http://localhost').pathname)));
      if (!file.startsWith(base + sep)) { res.writeHead(403); res.end(); return; }
      const bytes = await readFile(file);
      res.setHeader('Content-Type', mime[extname(file)] || 'application/octet-stream');
      res.end(bytes);
    } catch { res.writeHead(404); res.end(); }
  });
  // A bind failure (EPERM in a restricted sandbox) resolves to null; the caller
  // falls back to request interception and records load_mode = "route".
  const bound = await new Promise(done => {
    server.once('error', () => done(false));
    server.listen(0, '127.0.0.1', () => done(true));
  });
  return bound ? server : null;
}

// Whether the file contains `needle`, read in 1 MiB chunks. A widget HTML with
// its data inline passes V8's 512 MiB string limit (plotly at 20M points), so
// readFileSync(..., 'utf8') throws before the page is ever opened.
function fileContains(path, needle) {
  const want = Buffer.from(needle);
  const chunk = Buffer.alloc(1 << 20);
  const fd = fsSync.openSync(path, 'r');
  try {
    let tail = Buffer.alloc(0);
    for (let n; (n = fsSync.readSync(fd, chunk, 0, chunk.length, null)) > 0;) {
      const seen = Buffer.concat([tail, chunk.subarray(0, n)]);
      if (seen.includes(want)) return true;
      tail = seen.subarray(Math.max(0, seen.length - want.length + 1));
    }
    return false;
  } finally {
    fsSync.closeSync(fd);
  }
}

async function measureRender() {
  const server = serve ? await serveDirectory(dirname(absPath)) : null;
  let url = server ? `http://127.0.0.1:${server.address().port}/${encodeURIComponent(basename(absPath))}` : `file://${absPath}`;
  let loadMode = server ? 'http' : 'file';
  // Launch recipe shared with the other probes (lib/browser_launch.mjs):
  // BENCHMARK_OFFLINE=1 points the browser at a dead proxy, so any attempt to
  // reach the network fails as it would with no connection at all.
  const browser = await chromium.launch(launchOptions());
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
    const assetRouting = await installBrowserAssets(page);
    // Registered after the asset router so it is matched first (Playwright
    // consults routes in reverse registration order).
    if (serve && !server) {
      ({url} = await installDirectoryRoute(page, dirname(absPath), basename(absPath)));
      loadMode = 'route';
    }
    const blockedExternal = () => (assetRouting.missing || []).map(u => 'unpinned external request blocked: ' + u);
    if (process.env.BENCHMARK_RECORD_REQUESTS) {
      const sink = process.env.BENCHMARK_RECORD_REQUESTS;
      page.on('request', r => {
        const u = r.url();
        if (!/^https?:\/\/(127\.0\.0\.1|localhost)/.test(u) && /^https?:/.test(u)) {
          try { fsSync.appendFileSync(sink, u + '\n'); } catch (e) {}
        }
      });
    }

  const isVitessce = fileContains(absPath, 'vitessceR');
  // Vitessce 3.4.6 logs one SVG layout error on every page it draws (a view
  // measured before layout); it does not affect the drawn points. Only that
  // message, and only on vitessceR pages, is set aside, and it is reported.
  const BENIGN = isVitessce ? [/^Error: <svg> attribute (height|width): Expected length, "NaN"\.$/] : [];
  const consoleErrors = [];
  const ignoredErrors = [];
  page.on("console", (msg) => {
    if (msg.type() !== "error") return;
    (BENIGN.some(re => re.test(msg.text())) ? ignoredErrors : consoleErrors).push(msg.text());
  });
  page.on("pageerror", (err) => consoleErrors.push(String(err)));
  await page.addInitScript(installDeckProbe);
  // Vitessce draws through deck.gl without preserveDrawingBuffer, so a canvas
  // read outside its own frame comes back cleared. Only vitessceR pages get
  // the buffer kept; every other backend is unchanged.
  // Vitessce also loads data through react-query 4, which pauses every fetch
  // while navigator.onLine is false, and Chromium reports false whenever macOS
  // has no network. The page reads only local files, so the machine's network
  // state is pinned out of the measurement (runs 20261015 and 20261016 lost
  // every vitessce observation to the browser timeout with Wi-Fi off).
  if (isVitessce) {
    await page.addInitScript(() => {
      const getContext = HTMLCanvasElement.prototype.getContext;
      HTMLCanvasElement.prototype.getContext = function (type, attrs) {
        if (/webgl/.test(type)) attrs = {...(attrs || {}), preserveDrawingBuffer: true};
        return getContext.call(this, type, attrs);
      };
      Object.defineProperty(Navigator.prototype, 'onLine', {configurable: true, get: () => true});
    });
  }

  await page.goto(url, { waitUntil: "domcontentloaded", timeout: maxWaitMs });
  const isDeck = await page.evaluate(() => Boolean(document.querySelector('.deckgl.html-widget') || document.querySelector('.mosaic_gl.html-widget')));
  if (isDeck) {
    const measured = await waitForDeck(page, expectedRows, maxWaitMs);
    // Read after the endpoint so the identity query is outside render_ms.
    const gl = await webglIdentity(page).catch(() => ({webgl_renderer: null, webgl_vendor: null}));
    consoleErrors.push(...blockedExternal());
    const success = measured.success && consoleErrors.length === 0;
    console.log(JSON.stringify({...measured, success, render_ms: success ? measured.render_ms : null,
      method: 'deckgl_semantic_frame', observed_rows: measured.rows ?? null,
      expected_rows: expectedRows, console_errors: consoleErrors, served: Boolean(server), load_mode: loadMode,
      ...gl, browser_extra_args: extraChromiumArgs().join(' ')}));
    await browser.close();
    if (server) server.close();
    return;
  }
  const result = await page.evaluate(
    async ({ maxWaitMs, stableFrames, expectedRows, minOpaque }) => {
      const nextFrame = () =>
        new Promise((resolve) => requestAnimationFrame(() => resolve()));

      // rDeckgl stores the Deck instance on the widget element (deckgl.js:1639).
      const deckRows = () => {
        for (const el of document.querySelectorAll("*")) {
          if (el.__deckInstance) {
            const layers = el.__deckInstance.layerManager?.getLayers() || [];
            const layer = layers[0];
            if (!layer) return null;
            return layer.getNumInstances ? layer.getNumInstances() : null;
          }
        }
        return null;
      };

      // Alpha-aware sampling of the same 200x200 centre crop as before.
      const samplePixels = (target) => {
        const canvas = target || document.querySelector("canvas");
        if (!canvas || !canvas.width || !canvas.height) return null;
        try {
          const tmp = document.createElement("canvas");
          const w = Math.min(canvas.width, 200);
          const h = Math.min(canvas.height, 200);
          tmp.width = w;
          tmp.height = h;
          const ctx = tmp.getContext("2d");
          const cx = Math.max(0, Math.floor((canvas.width - w) / 2));
          const cy = Math.max(0, Math.floor((canvas.height - h) / 2));
          ctx.drawImage(canvas, cx, cy, w, h, 0, 0, w, h);
          const d = ctx.getImageData(0, 0, w, h).data;
          let opaque = 0;
          let sampled = 0;
          for (let j = 0; j < d.length; j += 16) {
            sampled += 1;
            if (d[j + 3] > 0) opaque += 1;
          }
          return { opaque, sampled };
        } catch (_) {
          // WebGL readback can fail transiently while the canvas is not ready.
          return null;
        }
      };

      const rasterImages = new Map();
      const rasterReady = href => {
        if (!rasterImages.has(href)) {
          const img = new Image();
          rasterImages.set(href, {ready: false});
          img.onload = () => {
            try {
              const c = document.createElement('canvas'); c.width = c.height = 128;
              const ctx = c.getContext('2d'); ctx.drawImage(img, 0, 0, 128, 128);
              const px = ctx.getImageData(0, 0, 128, 128).data;
              rasterImages.get(href).ready = px.some((v, i) => i % 4 === 3 && v > 0);
            } catch (_) { /* undecodable or cross-origin images cannot pass */ }
          };
          img.src = href;
        }
        return rasterImages.get(href).ready;
      };
      const svgMarks = () => {
        const plotly = document.querySelectorAll(
          ".scatterlayer .trace path, .scatterlayer .trace .point"
        ).length;
        if (plotly > 0) return { method: "plotly_svg", count: plotly };

        for (const svg of document.querySelectorAll("svg")) {
          const images = svg.querySelectorAll("image");
          for (const image of images) {
            const href = image.getAttribute("href") || image.getAttribute("xlink:href") || "";
            if (href.length > 0 && rasterReady(href)) return { method: "mosaic_raster", count: null };
          }
        }

        for (const svg of document.querySelectorAll("svg")) {
          const circles = svg.querySelectorAll("circle").length;
          if (circles > 5) return { method: "mosaic_svg", count: circles };
        }

        return null;
      };

      // A row count is the strongest endpoint available; pixels are the fallback
      // for backends that expose none (plotly WebGL).
      // Vitessce's scatterplot header reads "<n> cells" (comma-grouped) once the
      // embedding is loaded; -1 marks a Vitessce page whose count is not shown yet.
      const vitessceRows = () => {
        if (!document.querySelector('.vitessceR')) return null;
        for (const el of document.querySelectorAll('.vitessceR *')) {
          if (el.children.length) continue;
          const m = (el.textContent || '').match(/^\s*([\d,]+)\s+cells?\s*$/);
          if (m) return Number(m[1].replace(/,/g, ''));
        }
        return -1;
      };
      const largestCanvas = () => [...document.querySelectorAll('canvas')]
        .sort((a, b) => b.width * b.height - a.width * a.height)[0];

      const detectContent = () => {
        const vrows = vitessceRows();
        if (vrows !== null) {
          if (vrows !== expectedRows) return null;
          const px = samplePixels(largestCanvas());
          return px && px.opaque > minOpaque ? { method: 'vitessce_scatterplot', rows: vrows } : null;
        }
        const rows = deckRows();
        if (rows !== null) {
          const enough = expectedRows > 0 ? rows >= expectedRows : rows > 0;
          return enough ? { method: "deckgl_rows", rows } : null;
        }

        const marks = svgMarks();
        if (marks && marks.count === null) return { method: marks.method, rows: null };
        if (marks) {
          const enough = expectedRows > 0 ? marks.count === expectedRows : marks.count > 5;
          if (enough) return { method: marks.method, rows: marks.count };
        }

        const px = samplePixels();
        const traces = document.querySelector('.js-plotly-plot')?._fullData;
        if (px && px.opaque > minOpaque && Array.isArray(traces)) {
          const rows = traces.reduce((n, trace) => n + (trace.x?.length || 0), 0);
          const valid = traces.every(t => t.visible !== false && t.opacity !== 0 &&
            t.x?.length === t.y?.length && [0, Math.floor(t.x.length/2), t.x.length-1].every(
              i => Number.isFinite(t.x[i]) && Number.isFinite(t.y[i])));
          if (valid && rows === expectedRows) return { method: 'plotly_webgl', rows };
        }

        const img = document.querySelector("img[src]");
        if (img && img.complete && img.naturalWidth > 0) return { method: "img", rows: null };

        return null;
      };

      let lastMethod = null;
      let stableCount = 0;
      const deadline = performance.now() + maxWaitMs;

      while (performance.now() < deadline) {
        const detected = detectContent();
        if (detected) {
          stableCount = detected.method === lastMethod ? stableCount + 1 : 1;
          lastMethod = detected.method;
          if (stableCount >= stableFrames) {
            return {
              render_ms: performance.now(),
              success: true,
              method: detected.method,
              observed_rows: detected.rows,
              expected_rows: expectedRows || null,
              pixels: samplePixels(),
            };
          }
        } else {
          lastMethod = null;
          stableCount = 0;
        }

        await nextFrame();
      }

      return {
        render_ms: performance.now(),
        success: false,
        method: "timeout",
        observed_rows: deckRows(),
        expected_rows: expectedRows || null,
        pixels: samplePixels(),
      };
    },
    { maxWaitMs, stableFrames: STABLE_FRAMES, expectedRows, minOpaque: MIN_OPAQUE }
  );

  // Read after the endpoint so the identity query is outside render_ms.
  const gl = await webglIdentity(page).catch(() => ({webgl_renderer: null, webgl_vendor: null}));
  await browser.close();
  if (server) server.close();

  if (consoleErrors.length > 0) {
    result.console_errors = consoleErrors.slice(0, 5);
    result.success = false; result.render_ms = null;
  }
  if (ignoredErrors.length) result.ignored_console_errors = [...new Set(ignoredErrors)];
  result.served = Boolean(server);
  result.load_mode = loadMode;
  Object.assign(result, gl, {browser_extra_args: extraChromiumArgs().join(' ')});
  console.log(JSON.stringify(result));
}

measureRender().catch((err) => {
  console.log(
    JSON.stringify({ render_ms: null, success: false, method: "error", error: err.message })
  );
  process.exit(1);
});
