// Serve the browser's third-party assets from disk instead of a CDN.
//
// DuckDB-WASM and Parquet-WASM load their worker and their WebAssembly module
// by absolute jsDelivr URL, so before this every measurement that used them
// pulled about 35 MB over the internet *inside the timed browser phase*. The
// timings therefore included network latency and bandwidth, which is neither
// reproducible nor comparable between runs, and the measurement could not run
// offline at all.
//
// installBrowserAssets() intercepts those requests and fulfils them from
// vendor/browser-assets, whose contents are pinned by sha256 in
// benchmarks/lib/browser_assets.lock and recorded in every run manifest. An
// external request that is NOT in the lockfile is failed deliberately and
// reported, so a new network dependency shows up as a failed observation rather
// than as silent variance in a timing.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..', '..');
const VENDOR = path.join(REPO, 'vendor', 'browser-assets');
const LOCK = path.join(HERE, 'browser_assets.lock');

const TYPES = {
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
  '.wasm': 'application/wasm',
  '.json': 'application/json'
};

export function pinnedAssets() {
  if (!fs.existsSync(LOCK)) return new Map();
  const map = new Map();
  for (const line of fs.readFileSync(LOCK, 'utf8').split('\n')) {
    const [sha, url] = line.trim().split(/\s+/);
    if (!sha || !url) continue;
    map.set(url, {
      sha,
      file: path.join(VENDOR, url.replace('https://', '').replace(/[/@]/g, '_'))
    });
  }
  return map;
}

// Returns the list of URLs that were served locally, for the caller to report.
export async function installBrowserAssets(page) {
  const assets = pinnedAssets();
  const served = [];
  const missing = [];
  if (!assets.size) return { served, missing, enabled: false };

  await page.route(url => {
    const href = typeof url === 'string' ? url : url.href;
    return /^https?:/.test(href) && !/^https?:\/\/(127\.0\.0\.1|localhost)/.test(href);
  }, async route => {
    const url = route.request().url().split('?')[0];
    const asset = assets.get(url);
    if (asset && fs.existsSync(asset.file)) {
      served.push(url);
      await route.fulfill({
        status: 200,
        contentType: TYPES[path.extname(asset.file)] || 'application/octet-stream',
        body: fs.readFileSync(asset.file)
      });
      return;
    }
    // Not pinned: fail it rather than reaching the network, so the run cannot
    // quietly depend on something that is not part of the recorded evidence.
    missing.push(url);
    await route.abort('blockedbyclient');
  });
  return { served, missing, enabled: true };
}
