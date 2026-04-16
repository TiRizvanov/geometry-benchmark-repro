/**
 * measure_render_v2.mjs
 *
 * Measures time until actual DATA POINTS appear in the browser (not just
 * axes or empty containers). Uses DOM polling with data-specific detection:
 *
 *   - plotly SVG:    .scatterlayer .trace path elements (data points)
 *   - plotly WebGL:  canvas with non-white pixels in center
 *   - Mosaic SVG:    SVG <circle> elements (dot mark)
 *   - Mosaic Raster: SVG <image> element (rasterized bitmap)
 *   - deck.gl:       canvas with non-white pixels in center
 *   - ggplot2 img:   <img> element (static PNG)
 *
 * Once data is detected, waits 500ms more to confirm stability.
 *
 * Usage:
 *   node measure_render_v2.mjs <html_file> [max_wait_ms]
 *
 * Outputs JSON: { render_ms, success, method }
 */

import { chromium } from "playwright";
import { resolve } from "path";

const htmlPath = process.argv[2];
const maxWaitMs = parseInt(process.argv[3] || "120000", 10);

if (!htmlPath) {
  console.error("Usage: node measure_render_v2.mjs <html_file> [max_wait_ms]");
  process.exit(1);
}

const absPath = resolve(htmlPath);
const POLL_MS = 300;

async function measureRender() {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  const t0 = Date.now();
  await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });

  const maxPolls = Math.ceil(maxWaitMs / POLL_MS);
  let method = "timeout";

  for (let i = 0; i < maxPolls; i++) {
    await page.waitForTimeout(POLL_MS);

    const detected = await page.evaluate(() => {
      // 1. plotly SVG scatter: data points live in .scatterlayer .trace
      const plotlyPaths = document.querySelectorAll(
        ".scatterlayer .trace path, .scatterlayer .trace .point"
      );
      if (plotlyPaths.length > 0) return "plotly_svg";

      // 2. Canvas-based (deck.gl, plotly scattergl): check for drawn pixels
      const canvas = document.querySelector("canvas");
      if (canvas && canvas.width > 0 && canvas.height > 0) {
        try {
          const tmp = document.createElement("canvas");
          const w = Math.min(canvas.width, 200);
          const h = Math.min(canvas.height, 200);
          tmp.width = w;
          tmp.height = h;
          const ctx = tmp.getContext("2d");
          const cx = (canvas.width - w) / 2;
          const cy = (canvas.height - h) / 2;
          ctx.drawImage(canvas, cx, cy, w, h, 0, 0, w, h);
          const data = ctx.getImageData(0, 0, w, h).data;
          let nonWhite = 0;
          for (let j = 0; j < data.length; j += 16) {
            if (data[j] < 240 || data[j + 1] < 240 || data[j + 2] < 240)
              nonWhite++;
          }
          if (nonWhite > 5) return "canvas";
        } catch (_) {
          // WebGL toDataURL may fail with preserveDrawingBuffer=false
        }
      }

      // 3. Mosaic raster: <image> inside SVG (rasterized bitmap)
      const svgs = document.querySelectorAll("svg");
      for (const svg of svgs) {
        if (svg.querySelectorAll("image").length > 0) return "mosaic_raster";
      }

      // 4. Mosaic SVG / general SVG: many <circle> elements (data dots)
      for (const svg of svgs) {
        if (svg.querySelectorAll("circle").length > 5) return "mosaic_svg";
      }

      // 5. Embedded image (ggplot2 static PNG)
      const img = document.querySelector("img[src]");
      if (img && img.complete && img.naturalWidth > 0) return "img";

      return null;
    });

    if (detected) {
      // Stability pause: wait a bit more for rendering to fully settle
      await page.waitForTimeout(500);
      method = detected;
      break;
    }
  }

  const renderMs = Date.now() - t0;
  await browser.close();

  console.log(
    JSON.stringify({
      render_ms: renderMs,
      success: method !== "timeout",
      method,
    })
  );
}

measureRender().catch((err) => {
  console.log(
    JSON.stringify({ render_ms: null, success: false, method: "error", error: err.message })
  );
  process.exit(1);
});
