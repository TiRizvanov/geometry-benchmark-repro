/**
 * measure_fps.mjs  (v4 — renderer-specific forced re-render)
 *
 * Forces REAL per-frame re-renders using renderer-specific strategies:
 *   - plotly SVG/WebGL: Plotly.relayout() to shift axis range -> full re-render
 *   - deck.gl canvas:   wheel event + toDataURL() GPU sync
 *   - Mosaic:           wheel event on panZoom target + SVG readback
 *
 * Chromium launched with --disable-frame-rate-limit --disable-gpu-vsync
 * to remove the 60 FPS cap.
 *
 * Usage:
 *   node measure_fps.mjs <html_file> [n_frames] [max_wait_ms]
 *
 * Outputs JSON: { mean_fps, median_fps, p5_fps, frame_count, duration_ms, success }
 */

import { chromium } from "playwright";
import { resolve } from "path";

const htmlPath = process.argv[2];
const nFrames = parseInt(process.argv[3] || "60", 10);
const maxWaitMs = parseInt(process.argv[4] || "120000", 10);

if (!htmlPath) {
  console.error("Usage: node measure_fps.mjs <html_file> [n_frames] [max_wait_ms]");
  process.exit(1);
}

const absPath = resolve(htmlPath);

async function waitForContent(page) {
  const POLL = 300;
  for (let i = 0; i < Math.ceil(maxWaitMs / POLL); i++) {
    await page.waitForTimeout(POLL);
    const found = await page.evaluate(() => {
      if (document.querySelectorAll(".scatterlayer .trace path, .scatterlayer .trace .point").length > 0) return true;
      const c = document.querySelector("canvas");
      if (c && c.width > 0) {
        try {
          const t = document.createElement("canvas"); t.width=50; t.height=50;
          const ctx = t.getContext("2d");
          ctx.drawImage(c, c.width/2-25, c.height/2-25, 50, 50, 0, 0, 50, 50);
          const d = ctx.getImageData(0,0,50,50).data;
          let n=0; for(let j=0;j<d.length;j+=16) if(d[j]<240||d[j+1]<240||d[j+2]<240) n++;
          if (n > 3) return true;
        } catch(_){}
      }
      for (const s of document.querySelectorAll("svg")) {
        if (s.querySelectorAll("image").length > 0) return true;
        if (s.querySelectorAll("circle").length > 5) return true;
      }
      return false;
    });
    if (found) { await page.waitForTimeout(500); return true; }
  }
  return false;
}

async function measureFps() {
  const browser = await chromium.launch({
    headless: true,
    args: ["--disable-frame-rate-limit", "--disable-gpu-vsync"],
  });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });
  const ok = await waitForContent(page);
  if (!ok) {
    await browser.close();
    console.log(JSON.stringify({ mean_fps:0, median_fps:0, p5_fps:0, frame_count:0, duration_ms:0, success:false }));
    return;
  }

  // Detect renderer type and measure N forced-sync render cycles
  const frameTimes = await page.evaluate(async (nf) => {
    // Detect type
    const plotlyDiv = document.querySelector(".js-plotly-plot");
    const mosaicWidget = document.querySelector(".mosaic");
    const canvas = document.querySelector("canvas");

    let type = "unknown";
    if (plotlyDiv && plotlyDiv.data) type = "plotly";
    else if (mosaicWidget) type = "mosaic";
    else if (canvas) type = "canvas";

    const times = [];

    if (type === "plotly") {
      // Force Plotly.relayout with shifted axis range each frame
      let xr = plotlyDiv.layout?.xaxis?.range;
      let yr = plotlyDiv.layout?.yaxis?.range;
      if (!xr || !Array.isArray(xr) || xr.length < 2) xr = [-4, 4];
      if (!yr || !Array.isArray(yr) || yr.length < 2) yr = [-4, 4];
      const xSpan = xr[1] - xr[0];
      const ySpan = yr[1] - yr[0];

      for (let i = 0; i < nf; i++) {
        const shift = (i % 20 < 10 ? 1 : -1) * xSpan * 0.005;
        const t0 = performance.now();

        await Plotly.relayout(plotlyDiv, {
          "xaxis.range": [xr[0] + shift * (i+1), xr[1] + shift * (i+1)],
          "yaxis.range": [yr[0] + shift * (i+1), yr[1] + shift * (i+1)],
        });

        // Force synchronous render
        if (canvas) {
          try { canvas.toDataURL("image/png"); } catch(_) {}
        } else {
          plotlyDiv.getBoundingClientRect();
          getComputedStyle(plotlyDiv).transform;
        }

        await new Promise(r => requestAnimationFrame(r));
        times.push(performance.now() - t0);
      }
    } else if (type === "canvas") {
      // deck.gl or similar: wheel events + GPU sync
      for (let i = 0; i < nf; i++) {
        const delta = (i % 20 < 10) ? 50 : -50;
        const t0 = performance.now();

        canvas.dispatchEvent(new WheelEvent("wheel", {
          deltaY: delta, bubbles: true, cancelable: true,
          clientX: canvas.width/2, clientY: canvas.height/2,
        }));

        await new Promise(r => requestAnimationFrame(r));
        try { canvas.toDataURL("image/png"); } catch(_) {}

        times.push(performance.now() - t0);
      }
    } else if (type === "mosaic") {
      // Mosaic: dispatch wheel zoom and measure the cost of one interaction cycle.
      // We avoid "wait-until-changed" polling here because tiny zoom deltas can
      // keep fingerprints stable and artificially inflate frame times.
      const target = document.querySelector(".mosaic svg") || document.querySelector("svg") || mosaicWidget;
      const rect = target.getBoundingClientRect();
      const cx = rect.left + rect.width / 2;
      const cy = rect.top + rect.height / 2;

      for (let i = 0; i < nf; i++) {
        const delta = (i % 20 < 10) ? 120 : -120;
        const t0 = performance.now();

        target.dispatchEvent(new WheelEvent("wheel", {
          deltaY: delta, bubbles: true, cancelable: true,
          clientX: cx, clientY: cy,
        }));

        // Let one animation frame process the interaction, then force readback.
        await new Promise(r => requestAnimationFrame(r));

        target.getBoundingClientRect();
        for (const s of document.querySelectorAll("svg")) s.getBoundingClientRect();
        for (const c of document.querySelectorAll("svg circle")) c.getBoundingClientRect();
        for (const img of document.querySelectorAll("svg image")) img.getBoundingClientRect();

        times.push(performance.now() - t0);
      }
    }

    return times;
  }, nFrames);

  await browser.close();

  if (!frameTimes || frameTimes.length < 5) {
    console.log(JSON.stringify({ mean_fps:0, median_fps:0, p5_fps:0, frame_count:0, duration_ms:0, success:false }));
    return;
  }

  const sorted = [...frameTimes].sort((a, b) => a - b);
  const median_ms = sorted[Math.floor(sorted.length / 2)];
  const p95_ms = sorted[Math.floor(sorted.length * 0.95)];
  const mean_ms = frameTimes.reduce((a,b) => a+b, 0) / frameTimes.length;
  const total_ms = frameTimes.reduce((a,b) => a+b, 0);

  console.log(JSON.stringify({
    mean_fps: Math.round((1000/mean_ms)*10)/10,
    median_fps: Math.round((1000/median_ms)*10)/10,
    p5_fps: Math.round((1000/p95_ms)*10)/10,
    frame_count: frameTimes.length,
    duration_ms: Math.round(total_ms),
    success: true,
  }));
}

measureFps().catch((err) => {
  console.log(JSON.stringify({ mean_fps:0, median_fps:0, p5_fps:0, frame_count:0, duration_ms:0, success:false, error:err.message }));
  process.exit(1);
});
