#!/usr/bin/env node
/**
 * Acceptance test for POINT-02 / POLY-06 / POLY-07
 * ===============================================
 *
 * Loads one saved widget and reports three competing completion endpoints on
 * the same page load:
 *
 *   current  - the rule in measure_render_v2.mjs:68-74 (more than five sampled
 *              pixels whose R, G or B is below 240; alpha is never read)
 *   opaque   - the same sampling, but a pixel counts only when alpha > 0
 *   rows     - the live deck.gl layer reports exactly the expected instance count
 *
 * A deck that renders nothing satisfies `current` and neither of the others,
 * because an empty WebGL canvas reads back as transparent black (0,0,0,0) and
 * transparent black passes an RGB-only "non-white" test.
 *
 * Usage:
 *   node benchmarks/verify/verify_render_endpoint.mjs <html_file> <expected_rows> [max_wait_ms]
 *
 * Outputs JSON: { current_ms, opaque_ms, rows_ms, observed_rows, sample, console_errors }
 */

import { chromium } from "playwright";
import { resolve } from "path";

const htmlPath = process.argv[2];
const expectedRows = Number(process.argv[3]);
const maxWaitMs = Number(process.argv[4] || 20000);

if (!htmlPath || !Number.isFinite(expectedRows)) {
  console.error("Usage: node verify_render_endpoint.mjs <html_file> <expected_rows> [max_wait_ms]");
  process.exit(1);
}

const absPath = resolve(htmlPath);
const STABLE_FRAMES = 2;

const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
const consoleErrors = [];
page.on("console", (msg) => {
  if (msg.type() === "error") consoleErrors.push(msg.text());
});

await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });

const result = await page.evaluate(
  async ({ maxWaitMs, stableFrames, expectedRows }) => {
    const nextFrame = () => new Promise((r) => requestAnimationFrame(() => r()));

    // Same 200x200 centre crop and stride-16 sampling as measure_render_v2.mjs.
    const samplePixels = () => {
      const canvas = document.querySelector("canvas");
      if (!canvas || !canvas.width || !canvas.height) return null;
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
      let nonWhite = 0;
      let opaque = 0;
      let sampled = 0;
      for (let j = 0; j < d.length; j += 16) {
        sampled += 1;
        if (d[j] < 240 || d[j + 1] < 240 || d[j + 2] < 240) nonWhite += 1;
        if (d[j + 3] > 0) opaque += 1;
      }
      return { nonWhite, opaque, sampled };
    };

    // rDeckgl stores the Deck instance on the widget element (deckgl.js:1639).
    const observedRows = () => {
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

    const out = { current_ms: null, opaque_ms: null, rows_ms: null };
    let currentStable = 0;
    let opaqueStable = 0;
    let rowsStable = 0;
    const deadline = performance.now() + maxWaitMs;

    while (performance.now() < deadline) {
      const px = samplePixels();
      const rows = observedRows();

      if (px) {
        currentStable = px.nonWhite > 5 ? currentStable + 1 : 0;
        opaqueStable = px.opaque > 5 ? opaqueStable + 1 : 0;
        if (currentStable >= stableFrames && out.current_ms === null) out.current_ms = performance.now();
        if (opaqueStable >= stableFrames && out.opaque_ms === null) out.opaque_ms = performance.now();
      }
      rowsStable = rows === expectedRows ? rowsStable + 1 : 0;
      if (rowsStable >= stableFrames && out.rows_ms === null) out.rows_ms = performance.now();

      if (out.current_ms !== null && out.opaque_ms !== null && out.rows_ms !== null) break;
      await nextFrame();
    }

    out.observed_rows = observedRows();
    out.expected_rows = expectedRows;
    out.sample = samplePixels();
    return out;
  },
  { maxWaitMs, stableFrames: STABLE_FRAMES, expectedRows }
);

result.console_errors = consoleErrors.slice(0, 5);
console.log(JSON.stringify(result));

await browser.close();
