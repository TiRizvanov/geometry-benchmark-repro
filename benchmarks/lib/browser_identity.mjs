// Print the benchmark browser's identity as one JSON line, for run manifests:
// Chromium version, the WebGL renderer/vendor strings a fresh page reports, and
// any extra launch switches in force. Launched exactly as the probes launch it.
import {chromium} from 'playwright';
import {launchOptions, webglIdentity, extraChromiumArgs} from './browser_launch.mjs';

const browser = await chromium.launch(launchOptions());
try {
  const page = await browser.newPage({viewport: {width: 1280, height: 720}});
  await page.setContent('<!doctype html><title>identity</title>');
  const gl = await webglIdentity(page);
  console.log(JSON.stringify({
    browser_version: browser.version(),
    browser_renderer: gl.webgl_renderer,
    browser_vendor: gl.webgl_vendor,
    browser_webgl_version: gl.webgl_version,
    browser_extra_args: extraChromiumArgs().join(' '),
    browser_offline: process.env.BENCHMARK_OFFLINE === '1'
  }));
} finally {
  await browser.close();
}
