/**
 * measure_render_v2.mjs
 *
 * Measures time until actual DATA POINTS appear in the browser (not just
 * axes or empty containers). Uses frame-level checks with data-specific detection:
 *
 *   - plotly SVG:    .scatterlayer .trace path elements (data points)
 *   - plotly WebGL:  canvas with non-white pixels in center
 *   - Mosaic SVG:    SVG <circle> elements (dot mark)
 *   - Mosaic Raster: SVG <image> element (rasterized bitmap)
 *   - deck.gl:       canvas with non-white pixels in center
 *   - ggplot2 img:   <img> element (static PNG)
 *
 * Once meaningful content is detected on two consecutive animation frames,
 * the current navigation-relative performance clock is returned.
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
const STABLE_FRAMES = 2;

async function measureRender() {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });
  const result = await page.evaluate(
    async ({ maxWaitMs, stableFrames }) => {
      const nextFrame = () =>
        new Promise((resolve) => requestAnimationFrame(() => resolve()));

      const detectContent = () => {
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
            const cx = Math.max(0, Math.floor((canvas.width - w) / 2));
            const cy = Math.max(0, Math.floor((canvas.height - h) / 2));
            ctx.drawImage(canvas, cx, cy, w, h, 0, 0, w, h);
            const data = ctx.getImageData(0, 0, w, h).data;
            let nonWhite = 0;
            for (let j = 0; j < data.length; j += 16) {
              if (data[j] < 240 || data[j + 1] < 240 || data[j + 2] < 240) {
                nonWhite++;
              }
            }
            if (nonWhite > 5) return "canvas";
          } catch (_) {
            // WebGL readback can fail transiently while the canvas is not ready.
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
      };

      let lastMethod = null;
      let stableCount = 0;
      const deadline = performance.now() + maxWaitMs;

      while (performance.now() < deadline) {
        const detected = detectContent();
        if (detected) {
          stableCount = detected === lastMethod ? stableCount + 1 : 1;
          lastMethod = detected;
          if (stableCount >= stableFrames) {
            return {
              render_ms: performance.now(),
              success: true,
              method: detected,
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
      };
    },
    { maxWaitMs, stableFrames: STABLE_FRAMES }
  );

  await browser.close();

  console.log(JSON.stringify(result));
}

measureRender().catch((err) => {
  console.log(
    JSON.stringify({ render_ms: null, success: false, method: "error", error: err.message })
  );
  process.exit(1);
});
