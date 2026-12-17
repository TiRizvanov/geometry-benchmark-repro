#!/usr/bin/env node

import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";
import { chromium } from "playwright";
import {installDeckProbe, waitForDeck} from "../lib/deck_render_probe.mjs";

function parseArgs(argv) {
  const out = {
    html: null,
    timeoutMs: 30000,
    width: 1280,
    height: 800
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
  const events = [];
  const pending = new Set();
  try {
    const served = await tryStartStaticServer(path.dirname(htmlPath), path.basename(htmlPath));
    const url = served?.url ?? pathToFileURL(htmlPath).href;
    const loadMode = served?.mode ?? "file";
    if (served?.server) {
      server = served.server;
    }

    browser = await chromium.launch({ headless: true });
    const page = await browser.newPage({
      viewport: {
        width: Math.max(200, Number(args.width) || 1280),
        height: Math.max(200, Number(args.height) || 800)
      }
    });
    page.on("request", r => {pending.add(r.url());});
    page.on("requestfinished", r => {pending.delete(r.url());});
    page.on("requestfailed", r => {pending.delete(r.url()); events.push({kind:"requestfailed",url:r.url(),error:r.failure()});});
    page.on("response", r => {events.push({kind:"response",url:r.url(),status:r.status()});});
    page.on("console", m => {events.push({kind:"console",type:m.type(),text:m.text(),location:m.location()});});
    page.on("pageerror", (err) => {
      pageErrors.push(String(err));
    });
    page.on("console", (msg) => {
      if (msg.type() === "error") {
        consoleErrors.push(msg.text());
      }
    });

    // Diagnostic-only fault injection; never used for benchmark measurements.
    const holdArg = process.argv.find(a => a.startsWith('--hold-parquet-ms='));
    if (holdArg) {
      const holdMs = Number(holdArg.split('=')[1]);
      if (!(holdMs > 0 && holdMs <= 65000)) throw new Error('hold must be <=65000 ms');
      await page.route('https://cdn.jsdelivr.net/npm/parquet-wasm@0.6.0/esm/parquet_wasm.js', async route => {
        await new Promise(resolve => setTimeout(resolve, holdMs));
        await route.continue();
      });
    }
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
    const diagnostic = await page.evaluate(() => {
      const s = window.__dbvizDeckProbe, d = s?.deck;
      return {attached:!!d, frames:s?.frames, frame_ms:s?.frameMs,
        widgetInstances:[...document.querySelectorAll('.deckgl.html-widget')].map(e=>({id:e.id,instance:!!e.__deckInstance})),
        layers:d?.layerManager?.getLayers().map(l=>({id:l.id,kind:l.constructor.layerName,loaded:l.isLoaded,rows:l.props.data?.numRows ?? l.props.data?.length,visible:l.props.visible})),
        contextLost:d?.canvas?.getContext('webgl2')?.isContextLost()};
    });
    console.log(JSON.stringify({diagnostic,payload,pending:[...pending],events}));
    const fatalErrors = consoleErrors.filter(message => !/favicon|status of 404/.test(message));
    const ok = payload.success && pageErrors.length === 0 && fatalErrors.length === 0;
    console.log(JSON.stringify({
      ok,
      first_frame_ms: ok ? payload.render_ms : null,
      detection: 'deckgl_semantic_frame',
      observed_rows: payload.rows ?? null,
      expected_rows: expectedRows,
      opaque_pixels: payload.opaque_pixels ?? null,
      load_mode: loadMode,
      nav_ms: payload.render_ms,
      page_errors: pageErrors.slice(0, 5),
      console_errors: consoleErrors.slice(0, 10),
      error: ok ? null : "No first frame detected"
    }));
    if (holdArg && !ok) {
      const recovery = await waitForDeck(page, expectedRows, 15000);
      console.log(JSON.stringify({diagnostic_only_recovery:recovery, events}));
    }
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
