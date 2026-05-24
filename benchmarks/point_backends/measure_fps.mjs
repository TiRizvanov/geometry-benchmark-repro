/**
 * measure_fps.mjs  (v5 — renderer-specific forced redraw cycles)
 *
 * Measures synthetic redraw throughput using renderer-specific update hooks:
 *   - plotly SVG/WebGL: Plotly.relayout() with shifted axis ranges
 *   - rDeckgl:          htmlwidget renderValue() with changed initialViewState
 *   - rMosaic SVG:      htmlwidget renderValue() with changed point radius
 *   - rMosaic Raster:   htmlwidget renderValue() with changed raster pixel size
 *
 * By default Chromium runs with normal frame pacing so the reported values are
 * closer to observable redraw rates. Set MEASURE_FPS_UNCAPPED=1 to restore
 * uncapped stress-test mode.
 *
 * Usage:
 *   node measure_fps.mjs <html_file> [n_frames] [max_wait_ms]
 *
 * Outputs JSON:
 *   { mean_fps, median_fps, p5_fps, frame_count, duration_ms, success }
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

async function waitForBackend(page) {
  await page.waitForFunction(() => {
    const plotlyDiv = document.querySelector(".js-plotly-plot");
    if (plotlyDiv?.data?.length) {
      return true;
    }
    const deckWidget = document.querySelector(".deckgl");
    if (deckWidget?.__deckInstance) {
      return true;
    }
    const mosaicSvg = document.querySelector(".mosaic svg") || document.querySelector("svg");
    if (document.querySelector(".mosaic") && mosaicSvg) {
      return true;
    }
    return false;
  }, { timeout: maxWaitMs, polling: 50 });

  return page.evaluate(() => {
    const plotlyDiv = document.querySelector(".js-plotly-plot");
    if (plotlyDiv?.data?.length) {
      const traceType = plotlyDiv.data[0]?.type;
      return traceType === "scattergl" ? "plotly_webgl" : "plotly_svg";
    }
    const deckWidget = document.querySelector(".deckgl");
    if (deckWidget?.__deckInstance) {
      return "rdeckgl";
    }
    const mosaicSvg = document.querySelector(".mosaic svg") || document.querySelector("svg");
    if (document.querySelector(".mosaic") && mosaicSvg) {
      return mosaicSvg.querySelector("image") ? "mosaic_raster" : "mosaic_svg";
    }
    return null;
  });
}

async function measureFps() {
  const uncapped = process.env.MEASURE_FPS_UNCAPPED === "1";
  const browser = await chromium.launch({
    headless: true,
    args: uncapped ? ["--disable-frame-rate-limit", "--disable-gpu-vsync"] : [],
  });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  try {
    await page.goto(`file://${absPath}`, { waitUntil: "domcontentloaded", timeout: maxWaitMs });
    const backend = await waitForBackend(page);
    if (!backend) {
      throw new Error("content_timeout");
    }

    const result = await page.evaluate(async ({ nf, backend }) => {
      const waitFrame = () => new Promise((resolve) => requestAnimationFrame(() => resolve()));
      const waitTick = async () => {
        await waitFrame();
        await new Promise((resolve) => setTimeout(resolve, 0));
      };
      const stableNumber = (value) => Number.isFinite(value) ? value.toFixed(2) : "NA";
      const deepClone = (value) => JSON.parse(JSON.stringify(value));

      const plotlyFingerprint = (el) => {
        const xr = el?.layout?.xaxis?.range || [];
        const yr = el?.layout?.yaxis?.range || [];
        return `${xr.join(",")}|${yr.join(",")}`;
      };

      const deckFingerprint = (widget) => {
        const state = widget?.__deckInstance?.viewState;
        return state ? JSON.stringify(state) : null;
      };

      const mosaicSvgFingerprint = () => {
        const svg = document.querySelector(".mosaic svg") || document.querySelector("svg");
        if (!svg) return null;
        const circles = Array.from(svg.querySelectorAll("circle")).slice(0, 8).map((node) => [
          stableNumber(parseFloat(node.getAttribute("cx"))),
          stableNumber(parseFloat(node.getAttribute("cy"))),
          stableNumber(parseFloat(node.getAttribute("r"))),
        ].join(","));
        const vb = svg.getAttribute("viewBox") || "";
        return `${vb}|${circles.join("|")}`;
      };

      const mosaicRasterFingerprint = () => {
        const svg = document.querySelector(".mosaic svg") || document.querySelector("svg");
        const image = svg?.querySelector("image");
        if (!image) return null;
        return [
          image.getAttribute("href") || image.getAttributeNS("http://www.w3.org/1999/xlink", "href") || "",
          stableNumber(parseFloat(image.getAttribute("x"))),
          stableNumber(parseFloat(image.getAttribute("y"))),
          stableNumber(parseFloat(image.getAttribute("width"))),
          stableNumber(parseFloat(image.getAttribute("height"))),
        ].join("|");
      };

      const getWidgetInfo = (selector) => {
        const widget = document.querySelector(selector);
        if (!widget) throw new Error(`missing_widget:${selector}`);
        const inst = window.HTMLWidgets?.find?.(`#${widget.id}`) || widget.htmlwidget_data_init_result;
        const script = document.querySelector(`script[data-for="${widget.id}"]`);
        if (!inst?.renderValue || !script?.textContent) {
          throw new Error(`missing_render_hook:${selector}`);
        }
        return {
          widget,
          inst,
          x: JSON.parse(script.textContent).x,
        };
      };

      const waitForChange = async (before, sample, tries = 20) => {
        const initial = sample();
        if (initial && initial !== before) {
          return true;
        }
        for (let i = 0; i < tries; i++) {
          await waitTick();
          const after = sample();
          if (after && after !== before) {
            return true;
          }
        }
        return false;
      };

      const times = [];

      if (backend === "plotly_svg" || backend === "plotly_webgl") {
        const plotlyDiv = document.querySelector(".js-plotly-plot");
        let xr = plotlyDiv?.layout?.xaxis?.range;
        let yr = plotlyDiv?.layout?.yaxis?.range;
        if (!xr || !Array.isArray(xr) || xr.length < 2) xr = [-4, 4];
        if (!yr || !Array.isArray(yr) || yr.length < 2) yr = [-4, 4];
        const xSpan = xr[1] - xr[0];
        const ySpan = yr[1] - yr[0];

        for (let i = 0; i < nf; i++) {
          const shift = (i % 2 === 0 ? 1 : -1) * xSpan * 0.01 * (Math.floor(i / 2) + 1);
          const before = plotlyFingerprint(plotlyDiv);
          const t0 = performance.now();
          await Plotly.relayout(plotlyDiv, {
            "xaxis.range": [xr[0] + shift, xr[1] + shift],
            "yaxis.range": [yr[0] + shift * (ySpan / xSpan), yr[1] + shift * (ySpan / xSpan)],
          });
          const changed = await waitForChange(before, () => plotlyFingerprint(plotlyDiv));
          if (!changed) continue;
          plotlyDiv.getBoundingClientRect();
          times.push(performance.now() - t0);
        }
      } else if (backend === "rdeckgl") {
        const { widget, inst, x } = getWidgetInfo(".deckgl");
        const baseZoom = x?.spec?.initialViewState?.zoom ?? widget.__deckInstance?.viewState?.zoom ?? 0;
        const baseTarget = x?.spec?.initialViewState?.target ?? widget.__deckInstance?.viewState?.target ?? [0, 0, 0];

        for (let i = 0; i < nf; i++) {
          const before = deckFingerprint(widget);
          const x2 = deepClone(x);
          const direction = i % 2 === 0 ? 1 : -1;
          x2.spec.initialViewState = {
            ...x2.spec.initialViewState,
            target: [
              baseTarget[0] + direction * 0.02 * (Math.floor(i / 2) + 1),
              baseTarget[1],
              baseTarget[2] ?? 0,
            ],
            zoom: baseZoom + direction * 0.15,
          };
          const t0 = performance.now();
          await inst.renderValue(x2);
          const changed = await waitForChange(before, () => deckFingerprint(widget));
          if (!changed) continue;
          widget.__deckInstance?.redraw?.(true);
          times.push(performance.now() - t0);
        }
      } else if (backend === "mosaic_svg") {
        const { inst, x } = getWidgetInfo(".mosaic");
        const baseRadius = x?.spec?.plot?.[0]?.r ?? 2;

        for (let i = 0; i < nf; i++) {
          const before = mosaicSvgFingerprint();
          const x2 = deepClone(x);
          x2.spec.plot[0].r = baseRadius + (i % 2 === 0 ? 1 : 2);
          const t0 = performance.now();
          await inst.renderValue(x2);
          const changed = await waitForChange(before, mosaicSvgFingerprint);
          if (!changed) continue;
          times.push(performance.now() - t0);
        }
      } else if (backend === "mosaic_raster") {
        const { inst, x } = getWidgetInfo(".mosaic");
        const basePixel = x?.spec?.params?.pixel ?? 2;

        for (let i = 0; i < nf; i++) {
          const before = mosaicRasterFingerprint();
          const x2 = deepClone(x);
          x2.spec.params = {
            ...(x2.spec.params || {}),
            pixel: basePixel + (i % 2 === 0 ? 1 : 2),
          };
          const t0 = performance.now();
          await inst.renderValue(x2);
          const changed = await waitForChange(before, mosaicRasterFingerprint, 40);
          if (!changed) continue;
          times.push(performance.now() - t0);
        }
      } else {
        throw new Error(`unsupported_backend:${backend}`);
      }

      if (times.length < 5) {
        return {
          mean_fps: 0,
          median_fps: 0,
          p5_fps: 0,
          frame_count: times.length,
          duration_ms: Math.round(times.reduce((a, b) => a + b, 0)),
          success: false,
          error: `insufficient_frames:${backend}:${times.length}`,
        };
      }

      const sorted = [...times].sort((a, b) => a - b);
      const medianMs = sorted[Math.floor(sorted.length / 2)];
      const p95Ms = sorted[Math.floor(sorted.length * 0.95)];
      const meanMs = times.reduce((a, b) => a + b, 0) / times.length;
      const totalMs = times.reduce((a, b) => a + b, 0);

      return {
        mean_fps: Math.round((1000 / meanMs) * 10) / 10,
        median_fps: Math.round((1000 / medianMs) * 10) / 10,
        p5_fps: Math.round((1000 / p95Ms) * 10) / 10,
        frame_count: times.length,
        duration_ms: Math.round(totalMs),
        success: true,
        backend,
      };
    }, { nf: nFrames, backend });

    await browser.close();
    console.log(JSON.stringify(result));
  } catch (err) {
    await browser.close();
    console.log(JSON.stringify({
      mean_fps: 0,
      median_fps: 0,
      p5_fps: 0,
      frame_count: 0,
      duration_ms: 0,
      success: false,
      error: err.message,
    }));
    process.exit(1);
  }
}

measureFps();
