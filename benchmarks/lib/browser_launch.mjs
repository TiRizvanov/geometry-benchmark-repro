// One Chromium launch recipe for every probe, plus the WebGL identity.
//
// The three Playwright probes (point_backends/measure_render_v2.mjs,
// geometry_geoarrow/measure_first_frame_playwright.mjs and the manifest's
// browser-identity call) used to repeat the same launch block. Keeping it here
// means a run's browser configuration is one thing, recorded once.
//
// Environment:
//   PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH  explicit browser binary (optional)
//   BENCHMARK_OFFLINE=1                  dead proxy: any network request fails
//   BENCHMARK_CHROMIUM_ARGS              extra launch switches, comma separated.
//     Not used for publication runs (the result gate rejects a manifest that
//     records any); exists so a restricted sandbox can still smoke-test the
//     harness (e.g. --single-process,--in-process-gpu,--use-gl=angle,
//     --use-angle=swiftshader). Every result JSON and manifest records them.
export function extraChromiumArgs() {
  return (process.env.BENCHMARK_CHROMIUM_ARGS || '').split(',').map(s => s.trim()).filter(Boolean);
}

export function launchOptions() {
  const args = [];
  if (process.env.BENCHMARK_OFFLINE === '1') {
    args.push('--proxy-server=127.0.0.1:9', '--proxy-bypass-list=127.0.0.1:0');
  }
  args.push(...extraChromiumArgs());
  return {
    executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH || undefined,
    headless: true,
    args
  };
}

// WEBGL_debug_renderer_info on a fresh webgl2 context of the page: the string
// names the device that drew the frames (a GPU through ANGLE, or SwiftShader,
// Chromium's software rasterizer). Recorded in every browser observation so a
// claim about hardware acceleration can be checked against what actually ran.
export async function webglIdentity(page) {
  return page.evaluate(() => {
    const canvas = document.createElement('canvas');
    const gl = canvas.getContext('webgl2') || canvas.getContext('webgl');
    if (!gl) return {webgl_renderer: null, webgl_vendor: null, webgl_version: null};
    const info = gl.getExtension('WEBGL_debug_renderer_info');
    const out = {
      webgl_renderer: info ? gl.getParameter(info.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER),
      webgl_vendor: info ? gl.getParameter(info.UNMASKED_VENDOR_WEBGL) : gl.getParameter(gl.VENDOR),
      webgl_version: gl.getParameter(gl.VERSION)
    };
    gl.getExtension('WEBGL_lose_context')?.loseContext();
    return out;
  });
}

// Fallback for environments that cannot bind a listening socket (EPERM in a
// restricted sandbox): serve the widget's directory through Playwright request
// interception on a synthetic http:// origin, the same mechanism that serves the
// pinned third-party assets. Same-origin semantics are preserved (relative
// Arrow/Parquet URLs resolve, workers load), but bytes do not cross a real TCP
// connection, so a run that used it is not a publication measurement: the
// probes record load_mode = "route" and the result gate requires "http".
import fs from 'node:fs';
import path from 'node:path';

const ROUTE_ORIGIN = 'http://benchmark.invalid';
const ROUTE_TYPES = {'.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css',
  '.wasm': 'application/wasm', '.json': 'application/json', '.arrows': 'application/vnd.apache.arrow.stream',
  '.arrow': 'application/vnd.apache.arrow.file', '.parquet': 'application/octet-stream', '.png': 'image/png',
  '.svg': 'image/svg+xml', '.map': 'application/json'};

export async function installDirectoryRoute(page, rootDir, htmlName) {
  const root = path.resolve(rootDir);
  await page.route(`${ROUTE_ORIGIN}/**`, async route => {
    const url = new URL(route.request().url());
    const file = path.resolve(root, '.' + decodeURIComponent(url.pathname));
    if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
      return route.fulfill({status: 404, body: 'Not found'});
    }
    return route.fulfill({status: 200, contentType: ROUTE_TYPES[path.extname(file).toLowerCase()] || 'application/octet-stream',
      body: fs.readFileSync(file)});
  });
  return {url: `${ROUTE_ORIGIN}/${encodeURIComponent(htmlName)}`, mode: 'route'};
}
