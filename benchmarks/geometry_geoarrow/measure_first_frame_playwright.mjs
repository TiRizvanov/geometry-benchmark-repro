#!/usr/bin/env node

import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";
import { chromium } from "playwright";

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
    page.on("pageerror", (err) => {
      pageErrors.push(String(err));
    });
    page.on("console", (msg) => {
      if (msg.type() === "error") {
        consoleErrors.push(msg.text());
      }
    });

    await page.addInitScript(() => {
      window.__dbviz_ff = {
        firstFrameMs: null,
        detection: null
      };
      const seen = { value: false };
      const mark = (mode) => {
        if (!seen.value) {
          seen.value = true;
          window.__dbviz_ff.firstFrameMs = performance.now();
          window.__dbviz_ff.detection = mode;
        }
      };
      const loop = () => {
        const canvas = document.querySelector("canvas");
        if (canvas && canvas.width > 0 && canvas.height > 0) {
          mark("canvas-present");
        }
        requestAnimationFrame(loop);
      };
      requestAnimationFrame(loop);
    });

    const timeout = Math.max(1000, Number(args.timeoutMs) || 30000);
    await page.goto(url, {
      waitUntil: "load",
      timeout
    });

    const framePromise = page.waitForFunction(
      () => window.__dbviz_ff && Number.isFinite(window.__dbviz_ff.firstFrameMs),
      undefined,
      { timeout }
    );

    let fatalTimer = null;
    const fatalConsolePromise = new Promise((_, reject) => {
      fatalTimer = setInterval(() => {
        const fatal = consoleErrors.find((msg) =>
          /\[deckgl\]\s*❌|Failed to parse|Uncaught|TypeError|ReferenceError|SyntaxError/i.test(msg)
        );
        if (fatal) {
          clearInterval(fatalTimer);
          reject(new Error(`Render console error: ${fatal}`));
        }
      }, 50);
    });

    try {
      await Promise.race([framePromise, fatalConsolePromise]);
    } finally {
      if (fatalTimer) {
        clearInterval(fatalTimer);
      }
    }

    // Stabilize by waiting two more RAF ticks after first detection.
    await page.evaluate(async () => {
      await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
      if (window.__dbviz_ff && window.__dbviz_ff.detection === "canvas-present") {
        window.__dbviz_ff.detection = "canvas-first-raf";
      }
    });

    const payload = await page.evaluate(() => ({
      first_frame_ms: window.__dbviz_ff?.firstFrameMs ?? null,
      detection: window.__dbviz_ff?.detection ?? null,
      nav_ms: performance.now()
    }));

    const ok = Number.isFinite(payload.first_frame_ms);
    console.log(JSON.stringify({
      ok,
      first_frame_ms: ok ? Number(payload.first_frame_ms) : null,
      detection: payload.detection ?? null,
      load_mode: loadMode,
      nav_ms: Number.isFinite(payload.nav_ms) ? Number(payload.nav_ms) : null,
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
