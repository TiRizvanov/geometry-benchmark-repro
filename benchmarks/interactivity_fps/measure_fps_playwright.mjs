/**
 * measure_fps_playwright.mjs
 *
 * Measures browser-side FPS during a synthetic pan/zoom interaction
 * on an htmlwidget HTML file.
 *
 * Usage:
 *   node measure_fps_playwright.mjs <html_file> [duration_ms]
 *
 * Outputs a single JSON line to stdout with FPS statistics.
 *
 * Requirements:
 *   npm install playwright
 *   npx playwright install chromium
 */

import { chromium } from "playwright";
import { readFileSync } from "fs";
import { resolve } from "path";

const htmlPath = process.argv[2];
const durationMs = parseInt(process.argv[3] || "3000", 10);

if (!htmlPath) {
  console.error("Usage: node measure_fps_playwright.mjs <html_file> [duration_ms]");
  process.exit(1);
}

const absPath = resolve(htmlPath);

async function measureFPS() {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });

  await page.goto(`file://${absPath}`, { waitUntil: "networkidle" });

  // Wait for canvas/WebGL to initialize
  await page.waitForTimeout(2000);

  // Collect frame timestamps using requestAnimationFrame
  const fpsData = await page.evaluate(async (duration) => {
    return new Promise((resolve) => {
      const timestamps = [];
      const startTime = performance.now();

      function onFrame(ts) {
        timestamps.push(ts);
        if (performance.now() - startTime < duration) {
          requestAnimationFrame(onFrame);
        } else {
          // Calculate FPS from frame timestamps
          if (timestamps.length < 2) {
            resolve({ fps_mean: 0, fps_min: 0, fps_max: 0, frame_count: 0, duration_actual_ms: 0 });
            return;
          }

          const deltas = [];
          for (let i = 1; i < timestamps.length; i++) {
            deltas.push(timestamps[i] - timestamps[i - 1]);
          }

          const fpsValues = deltas.map((d) => (d > 0 ? 1000 / d : 0));
          const mean = fpsValues.reduce((a, b) => a + b, 0) / fpsValues.length;
          const min = Math.min(...fpsValues);
          const max = Math.max(...fpsValues);

          resolve({
            fps_mean: Math.round(mean * 100) / 100,
            fps_min: Math.round(min * 100) / 100,
            fps_max: Math.round(max * 100) / 100,
            frame_count: timestamps.length,
            duration_actual_ms: Math.round(timestamps[timestamps.length - 1] - timestamps[0]),
          });
        }
      }
      requestAnimationFrame(onFrame);
    });
  }, durationMs);

  // Now simulate pan/zoom interaction and measure FPS under load
  const interactiveFPS = await page.evaluate(async (duration) => {
    return new Promise((resolve) => {
      const timestamps = [];
      const startTime = performance.now();

      // Simulate continuous mouse movement to trigger re-renders
      let x = 640, y = 360;
      const moveInterval = setInterval(() => {
        x += (Math.random() - 0.5) * 20;
        y += (Math.random() - 0.5) * 20;
        // Dispatch synthetic mousemove events to trigger hover/tooltip/re-render
        const canvas = document.querySelector("canvas");
        if (canvas) {
          canvas.dispatchEvent(
            new MouseEvent("mousemove", {
              clientX: Math.round(x),
              clientY: Math.round(y),
              bubbles: true,
            })
          );
        }
      }, 16); // ~60fps target

      function onFrame(ts) {
        timestamps.push(ts);
        if (performance.now() - startTime < duration) {
          requestAnimationFrame(onFrame);
        } else {
          clearInterval(moveInterval);
          if (timestamps.length < 2) {
            resolve({ fps_mean: 0, fps_min: 0, fps_max: 0, frame_count: 0, duration_actual_ms: 0 });
            return;
          }
          const deltas = [];
          for (let i = 1; i < timestamps.length; i++) {
            deltas.push(timestamps[i] - timestamps[i - 1]);
          }
          const fpsValues = deltas.map((d) => (d > 0 ? 1000 / d : 0));
          const mean = fpsValues.reduce((a, b) => a + b, 0) / fpsValues.length;
          const min = Math.min(...fpsValues);
          const max = Math.max(...fpsValues);
          resolve({
            fps_mean: Math.round(mean * 100) / 100,
            fps_min: Math.round(min * 100) / 100,
            fps_max: Math.round(max * 100) / 100,
            frame_count: timestamps.length,
            duration_actual_ms: Math.round(timestamps[timestamps.length - 1] - timestamps[0]),
          });
        }
      }
      requestAnimationFrame(onFrame);
    });
  }, durationMs);

  await browser.close();

  // Report the interactive FPS (under simulated load)
  console.log(JSON.stringify(interactiveFPS));
}

measureFPS().catch((err) => {
  console.error(err.message);
  console.log(JSON.stringify({ fps_mean: null, fps_min: null, fps_max: null, frame_count: 0, duration_actual_ms: 0 }));
  process.exit(1);
});
