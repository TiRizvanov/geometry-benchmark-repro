// Pin the third-party browser assets a widget loads from the network.
//
// Run once, online, before a run set that adds a backend whose JavaScript comes
// from a CDN at runtime (vitessceR loads Vitessce, React and an import-map shim
// from unpkg.com and esm.sh). The page is loaded over the same local HTTP
// server as the timing probe; every external response is saved under
// vendor/browser-assets and appended to benchmarks/lib/browser_assets.lock
// (sha256) or, for redirects, to benchmarks/lib/browser_redirects.lock. Timed
// runs then serve these bytes from disk and fail any request that is not pinned.
//
// Existing pins are never rewritten: a URL already in a lock file must return
// the same bytes or the tool stops.
//
//   node tools/pin_browser_assets.mjs <widget.html> [settle_ms]
import { chromium } from 'playwright';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';
import { pinnedAssets, pinnedRedirects, vendorName } from '../benchmarks/lib/browser_assets.mjs';
import { launchOptions } from '../benchmarks/lib/browser_launch.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const VENDOR = path.join(REPO, 'vendor', 'browser-assets');
const LOCK = path.join(REPO, 'benchmarks', 'lib', 'browser_assets.lock');
const REDIRECTS = path.join(REPO, 'benchmarks', 'lib', 'browser_redirects.lock');
const html = path.resolve(process.argv[2] || '');
const settleMs = Number(process.argv[3] || 20000);
if (!fs.existsSync(html)) {
  console.error('Usage: node tools/pin_browser_assets.mjs <widget.html> [settle_ms]');
  process.exit(1);
}

const root = path.dirname(html);
const server = createServer((req, res) => {
  const file = path.resolve(root, '.' + decodeURIComponent(new URL(req.url, 'http://x').pathname));
  if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
    res.writeHead(404); res.end(); return;
  }
  res.end(fs.readFileSync(file));
});
await new Promise(done => server.listen(0, '127.0.0.1', done));

const known = pinnedAssets();
const knownRedirects = pinnedRedirects();
const bodies = new Map();
const redirects = new Map();
if (process.env.BENCHMARK_OFFLINE === '1') throw new Error('pinning needs the network; unset BENCHMARK_OFFLINE');
const browser = await chromium.launch(launchOptions());
const page = await browser.newPage({viewport: {width: 1280, height: 720}});
const pending = [];
page.on('response', response => {
  const url = response.url();
  if (!/^https:/.test(url)) return;
  const status = response.status();
  if (status >= 300 && status < 400) {
    const location = response.headers()['location'];
    if (location) redirects.set(url, new URL(location, url).href);
    return;
  }
  if (status !== 200) { console.error(`! ${status} ${url}`); return; }
  pending.push(response.body().then(body => bodies.set(url, body)).catch(e => console.error(`! body ${url}: ${e.message}`)));
});
page.on('pageerror', e => console.error('pageerror:', String(e)));
await page.goto(`http://127.0.0.1:${server.address().port}/${encodeURIComponent(path.basename(html))}`);
await page.waitForTimeout(settleMs);
await Promise.all(pending);
await browser.close();
server.close();

fs.mkdirSync(VENDOR, {recursive: true});
const lockLines = [];
for (const [url, body] of [...bodies].sort()) {
  const sha = crypto.createHash('sha256').update(body).digest('hex');
  if (known.has(url)) {
    if (known.get(url).sha !== sha) throw new Error(`pinned bytes changed upstream: ${url}`);
    continue;
  }
  fs.writeFileSync(path.join(VENDOR, vendorName(url)), body);
  lockLines.push(`${sha}  ${url}`);
}
const redirectLines = [];
for (const [from, to] of [...redirects].sort()) {
  if (knownRedirects.has(from)) {
    if (knownRedirects.get(from) !== to) throw new Error(`pinned redirect changed upstream: ${from}`);
    continue;
  }
  redirectLines.push(`${from} ${to}`);
}
if (lockLines.length) fs.appendFileSync(LOCK, lockLines.join('\n') + '\n');
if (redirectLines.length) fs.appendFileSync(REDIRECTS, redirectLines.join('\n') + '\n');
console.log(`pinned ${lockLines.length} new asset(s) and ${redirectLines.length} redirect(s); ` +
  `${bodies.size} asset(s) and ${redirects.size} redirect(s) observed`);
