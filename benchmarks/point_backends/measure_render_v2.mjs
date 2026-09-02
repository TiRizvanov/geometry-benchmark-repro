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
 * Outputs JSON: { render_ms, success, method, observed_rows, expected_rows, opaque, sampled }
 */

import { chromium } from "playwright";
import { resolve } from "path";

const htmlPath = process.argv[2];
const maxWaitMs = parseInt(process.argv[3] || "120000", 10);
const expectedRows = Number(process.argv[4] || 0);

if (!htmlPath) {
  console.error("Usage: node measure_render_v2.mjs <html_file> [max_wait_ms] [expected_rows]");
  process.exit(1);
}

const absPath = resolve(htmlPath);
const STABLE_FRAMES = 2;
const MIN_OPAQUE = 5;

async function measureRender() {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  const consoleErrors = [];
  page.on("console", (msg) => {
    if (msg.type() === "error") consoleErrors.push(msg.text());
  });
  page.on("pageerror", (err) => consoleErrors.push(String(err)));

  await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });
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
      const samplePixels = () => {
        const canvas = document.querySelector("canvas");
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

      const svgMarks = () => {
        const plotly = document.querySelectorAll(
          ".scatterlayer .trace path, .scatterlayer .trace .point"
        ).length;
        if (plotly > 0) return { method: "plotly_svg", count: plotly };

        for (const svg of document.querySelectorAll("svg")) {
          const images = svg.querySelectorAll("image");
          for (const image of images) {
            const href = image.getAttribute("href") || image.getAttribute("xlink:href") || "";
            if (href.length > 0) return { method: "mosaic_raster", count: null };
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
      const detectContent = () => {
        const rows = deckRows();
        if (rows !== null) {
          const enough = expectedRows > 0 ? rows >= expectedRows : rows > 0;
          return enough ? { method: "deckgl_rows", rows } : null;
        }

        const marks = svgMarks();
        if (marks && marks.count === null) return { method: marks.method, rows: null };
        if (marks) {
          const enough = expectedRows > 0 ? marks.count >= expectedRows : marks.count > 5;
          if (enough) return { method: marks.method, rows: marks.count };
        }

        const px = samplePixels();
        if (px && px.opaque > minOpaque) return { method: "canvas", rows: null };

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

  await browser.close();

  if (consoleErrors.length > 0) result.console_errors = consoleErrors.slice(0, 5);
  console.log(JSON.stringify(result));
}

measureRender().catch((err) => {
  console.log(
    JSON.stringify({ render_ms: null, success: false, method: "error", error: err.message })
  );
  process.exit(1);
});
