/**
 * measure_render_playwright.mjs
 *
 * Measures browser-side time from page load to first meaningful render.
 * Uses polling to detect dynamically inserted visual elements (canvas, svg, img).
 *
 * Usage:
 *   node measure_render_playwright.mjs <html_file> [max_wait_ms]
 *
 * Outputs a single JSON line to stdout:
 *   { render_ms, success, method }
 */

import { chromium } from "playwright";
import { resolve } from "path";

const htmlPath = process.argv[2];
const maxWaitMs = parseInt(process.argv[3] || "60000", 10);

if (!htmlPath) {
  console.error("Usage: node measure_render_playwright.mjs <html_file> [max_wait_ms]");
  process.exit(1);
}

const absPath = resolve(htmlPath);

async function measureRender() {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  const t0 = Date.now();
  await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });

  // Poll for visual content — handles both static and dynamically-injected elements
  const pollInterval = 200;
  const maxPolls = Math.ceil(maxWaitMs / pollInterval);
  let method = "timeout";

  for (let i = 0; i < maxPolls; i++) {
    const detected = await page.evaluate(() => {
      // Canvas (deck.gl WebGL, plotly scattergl)
      const canvas = document.querySelector("canvas");
      if (canvas && canvas.width > 0) return "canvas";

      // SVG with actual drawn content (Mosaic/Vega-Lite raster, plotly svg, axes)
      const svg = document.querySelector("svg");
      if (svg && svg.querySelectorAll("image, path, circle, rect, line").length > 2) return "svg";

      // Embedded image (ggplot2 static)
      const img = document.querySelector("img[src]");
      if (img) return "img";

      return null;
    });

    if (detected) {
      // Small settle time for final paint
      await page.waitForTimeout(200);
      method = detected;
      break;
    }

    await page.waitForTimeout(pollInterval);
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
    JSON.stringify({
      render_ms: null,
      success: false,
      method: "error",
      error: err.message,
    })
  );
  process.exit(1);
});
