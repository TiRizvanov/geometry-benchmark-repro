#!/usr/bin/env node

import fs from "node:fs";
import { installBrowserAssets } from '../lib/browser_assets.mjs';
import fsSync from 'node:fs';
import http from "node:http";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";
import { chromium } from "playwright";
import {installDeckProbe, waitForDeck} from "../lib/deck_render_probe.mjs";
import {launchOptions, webglIdentity, extraChromiumArgs, installDirectoryRoute} from "../lib/browser_launch.mjs";

function parseArgs(argv) {
  // Default viewport is the one the point probes use (measure_render_v2.mjs),
  // and the one benchmark_package_geometry.R fits its view to; pass --width /
  // --height to override both together.
  const out = {
    html: null,
    timeoutMs: 30000,
    width: 1280,
    height: 720
  };
  for (let i = 2; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--html" && i + 1 < argv.length) {
      out.html = argv[i + 1];
      i += 1;
    } else if (arg === "--timeout-ms" && i + 1 < argv.length) {
      out.timeoutMs = Number(argv[i + 1]);
      i += 1;
    } else if (arg === "--width" && i + 1 < argv.length) {
      out.width = Number(argv[i + 1]);
      i += 1;
    } else if (arg === "--height" && i + 1 < argv.length) {
      out.height = Number(argv[i + 1]);
      i += 1;
    }
  }
  return out;
}

function contentTypeFor(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  switch (ext) {
    case ".html":
      return "text/html; charset=utf-8";
    case ".js":
      return "application/javascript; charset=utf-8";
    case ".css":
      return "text/css; charset=utf-8";
    case ".json":
      return "application/json; charset=utf-8";
    case ".wasm":
      return "application/wasm";
    case ".png":
      return "image/png";
    case ".jpg":
    case ".jpeg":
      return "image/jpeg";
    case ".svg":
      return "image/svg+xml";
    case ".ico":
      return "image/x-icon";
    case ".map":
      return "application/json; charset=utf-8";
    default:
      return "application/octet-stream";
  }
}

function tryStartStaticServer(rootDir, htmlFilename) {
  return new Promise((resolve) => {
    const normalizedRoot = path.resolve(rootDir);
    const server = http.createServer((req, res) => {
      try {
        const reqUrl = new URL(req.url || "/", "http://127.0.0.1/");
        let reqPath = decodeURIComponent(reqUrl.pathname || "/");
        if (reqPath === "/") {
          reqPath = `/${htmlFilename}`;
        }
        const fsPath = path.resolve(normalizedRoot, `.${reqPath}`);
        if (!fsPath.startsWith(normalizedRoot) || !fs.existsSync(fsPath)) {
          res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
          res.end("Not found");
          return;
        }
        const stat = fs.statSync(fsPath);
        if (stat.isDirectory()) {
          res.writeHead(403, { "Content-Type": "text/plain; charset=utf-8" });
          res.end("Forbidden");
          return;
        }
        res.writeHead(200, { "Content-Type": contentTypeFor(fsPath) });
        fs.createReadStream(fsPath).pipe(res);
      } catch (error) {
        res.writeHead(500, { "Content-Type": "text/plain; charset=utf-8" });
        res.end(`Server error: ${String(error)}`);
      }
    });
    server.once("error", () => resolve(null));
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      resolve({
        server,
        url: `http://127.0.0.1:${address.port}/${encodeURIComponent(htmlFilename)}`,
        mode: "http"
      });
    });
  });
}

async function main() {
  const args = parseArgs(process.argv);
  if (!args.html) {
    console.log(JSON.stringify({
      ok: false,
      first_frame_ms: null,
      detection: null,
      error: "Missing required --html argument"
    }));
    return;
  }

  const htmlPath = path.resolve(args.html);
  if (!fs.existsSync(htmlPath)) {
    console.log(JSON.stringify({
      ok: false,
      first_frame_ms: null,
      detection: null,
      error: `HTML file not found: ${htmlPath}`
    }));
    return;
  }

  let browser = null;
  let server = null;
  const pageErrors = [];
  const consoleErrors = [];
  try {
    const served = await tryStartStaticServer(path.dirname(htmlPath), path.basename(htmlPath));
    let url = served?.url ?? pathToFileURL(htmlPath).href;
    let loadMode = served?.mode ?? "file";
    if (served?.server) {
      server = served.server;
    }

    // Launch recipe shared with the point probes (lib/browser_launch.mjs).
    // BENCHMARK_OFFLINE=1 points the browser at a dead proxy, so any attempt to
    // reach the network fails exactly as it would on a machine with no
    // connection. Used to prove the measurement needs nothing but local files.
    browser = await chromium.launch(launchOptions());
    const viewport = {
      width: Math.max(200, Number(args.width) || 1280),
      height: Math.max(200, Number(args.height) || 720)
    };
    const page = await browser.newPage({ viewport });
    const assetRouting = await installBrowserAssets(page);
    if (!server) {
      // No listening socket available: same-origin http:// through request
      // interception, recorded as load_mode "route" (not a publication mode).
      // Registered after the asset router so it is matched first.
      ({url, mode: loadMode} = await installDirectoryRoute(page, path.dirname(htmlPath), path.basename(htmlPath)));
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
    page.on("pageerror", (err) => {
      pageErrors.push(String(err));
    });
    page.on("console", (msg) => {
      if (msg.type() === "error") {
        consoleErrors.push(msg.text());
      }
    });

    await page.addInitScript(installDeckProbe);

    const timeout = Math.max(1000, Number(args.timeoutMs) || 30000);
    await page.goto(url, {
      waitUntil: "load",
      timeout
    });

    const expectedIndex = process.argv.indexOf('--expected-rows');
    const expectedRows = expectedIndex >= 0 ? Number(process.argv[expectedIndex + 1]) : NaN;
    if (!Number.isInteger(expectedRows) || expectedRows < 1) throw new Error('--expected-rows must be a positive integer');
    const payload = await waitForDeck(page, expectedRows, timeout);
    // After the endpoint, outside first_frame_ms: the WebGL device identity and
    // an opaque-pixel count in the central 25% of the canvas. The probe's own
    // endpoint samples the whole canvas; the central crop shows whether the
    // scene actually fills the viewport rather than a corner of it.
    const gl = await webglIdentity(page).catch(() => ({webgl_renderer: null, webgl_vendor: null}));
    const central = await page.evaluate(() => {
      const deck = window.__dbvizDeckProbe?.deck;
      const canvas = deck?.canvas;
      if (!canvas?.width || !canvas?.height) return null;
      const w = Math.floor(canvas.width / 2), h = Math.floor(canvas.height / 2);
      const sample = document.createElement('canvas');
      sample.width = 128; sample.height = 128;
      const ctx = sample.getContext('2d', {willReadFrequently: true});
      deck.redraw(true);
      ctx.drawImage(canvas, Math.floor(w / 2), Math.floor(h / 2), w, h, 0, 0, 128, 128);
      const px = ctx.getImageData(0, 0, 128, 128).data;
      let opaque = 0;
      for (let i = 3; i < px.length; i += 4) if (px[i] > 0) opaque++;
      return {opaque, sampled: px.length / 4, canvas_width: canvas.width, canvas_height: canvas.height};
    }).catch(() => null);
    const fatalErrors = consoleErrors.filter(message => !/favicon|status of 404/.test(message));
    fatalErrors.push(...blockedExternal());
    const ok = payload.success && pageErrors.length === 0 && fatalErrors.length === 0;
    console.log(JSON.stringify({
      ok,
      first_frame_ms: ok ? payload.render_ms : null,
      detection: 'deckgl_semantic_frame',
      observed_rows: payload.rows ?? null,
      expected_rows: expectedRows,
      opaque_pixels: payload.opaque_pixels ?? null,
      central_opaque_pixels: central?.opaque ?? null,
      central_sampled_pixels: central?.sampled ?? null,
      canvas_width: central?.canvas_width ?? null,
      canvas_height: central?.canvas_height ?? null,
      viewport_width: viewport.width,
      viewport_height: viewport.height,
      webgl_renderer: gl.webgl_renderer ?? null,
      webgl_vendor: gl.webgl_vendor ?? null,
      browser_extra_args: extraChromiumArgs().join(' '),
      load_mode: loadMode,
      nav_ms: payload.render_ms,
      page_errors: pageErrors.slice(0, 5),
      console_errors: consoleErrors.slice(0, 10),
      error: ok ? null : "No first frame detected"
    }));
  } catch (error) {
    console.log(JSON.stringify({
      ok: false,
      first_frame_ms: null,
      detection: null,
      page_errors: pageErrors.slice(0, 5),
      console_errors: consoleErrors.slice(0, 10),
      error: String(error)
    }));
  } finally {
    if (browser) {
      await browser.close().catch(() => {});
    }
    if (server) {
      await new Promise((resolve) => server.close(() => resolve()));
    }
  }
}

main();
