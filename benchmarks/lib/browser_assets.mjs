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
  '.json': 'application/json',
  '.css': 'text/css'
};
// ES-module CDNs serve JavaScript from extensionless paths (esm.sh/react@18.2.0,
// unpkg.com/dynamic-importmap@0.1.0); a module script served with a non-JS
// MIME type is refused by the browser.
const MODULE_HOSTS = /^https:\/\/(esm\.sh|unpkg\.com)\//;
// A CDN URL that redirects (unpkg.com/vitessce@3.4.6 -> .../dist/index.min.js).
// Serving the target's bytes at the redirecting URL would resolve the
// module's relative imports against the wrong base; see the re-export below.
// Lines: "<from-url> <to-url>".
const REDIRECTS = path.join(HERE, 'browser_redirects.lock');

// The vendor file name of a URL. Query strings are part of the identity on
// ES-module CDNs (esm.sh/react@18.2.0?dev is a different build from
// esm.sh/react@18.2.0), so they are kept, made filesystem-safe.
export function vendorName(url) {
  return url.replace('https://', '').replace(/[/@]/g, '_').replace(/[?&=]/g, '~');
}

export function pinnedAssets() {
  if (!fs.existsSync(LOCK)) return new Map();
  const map = new Map();
  for (const line of fs.readFileSync(LOCK, 'utf8').split('\n')) {
    const [sha, url] = line.trim().split(/\s+/);
    if (!sha || !url) continue;
    map.set(url, {sha, file: path.join(VENDOR, vendorName(url))});
  }
  return map;
}

export function pinnedRedirects() {
  const map = new Map();
  if (!fs.existsSync(REDIRECTS)) return map;
  for (const line of fs.readFileSync(REDIRECTS, 'utf8').split('\n')) {
    const [from, to] = line.trim().split(/\s+/);
    if (from && to) map.set(from, to);
  }
  return map;
}

function contentType(url, file) {
  const ext = path.extname(new URL(url).pathname);
  if (TYPES[ext]) return TYPES[ext];
  if (MODULE_HOSTS.test(url)) return 'text/javascript';
  return TYPES[path.extname(file)] || 'application/octet-stream';
}

// Returns the list of URLs that were served locally, for the caller to report.
export async function installBrowserAssets(page) {
  const assets = pinnedAssets();
  const redirects = pinnedRedirects();
  const served = [];
  const missing = [];
  if (!assets.size) return { served, missing, enabled: false };

  await page.route(url => {
    const href = typeof url === 'string' ? url : url.href;
    return /^https?:/.test(href) && !/^https?:\/\/(127\.0\.0\.1|localhost)/.test(href);
  }, async route => {
    const full = route.request().url();
    // The historical pins are keyed without their query string; ES-module CDN
    // pins are keyed with it (see vendorName).
    const url = assets.has(full) || redirects.has(full) ? full : full.split('?')[0];
    // Pages that fetch() module source (dynamic-importmap, used by vitessceR)
    // make cross-origin requests from the local server's origin.
    const headers = {'Access-Control-Allow-Origin': '*'};
    if (redirects.has(url)) {
      // A fulfilled 3xx is followed by the browser outside page.route, i.e. to
      // the network. The redirecting URL is a bare-package module entry, so
      // it is answered with a module that re-exports the pinned target by
      // absolute URL: the target keeps its own URL as the base of its
      // relative imports, and no request leaves the routed set.
      const target = redirects.get(url);
      const pinned = assets.get(target);
      const source = pinned && fs.existsSync(pinned.file) ? fs.readFileSync(pinned.file, 'utf8') : '';
      // Bundles end with one export clause (export{a as x,b as default});
      // keyword text elsewhere (e.g. inside an embedded lexer) must not count.
      const clause = source.match(/export\s*\{([^}]*)\}\s*;?\s*(\/\/[^\n]*\s*)?$/);
      const hasDefault = /^export\s+default\b/m.test(source) ||
        Boolean(clause && /(^|,)\s*(\w+\s+as\s+)?default\s*(,|$)/.test(clause[1]));
      served.push(url);
      await route.fulfill({status: 200, headers, contentType: 'text/javascript',
        body: `export * from ${JSON.stringify(target)};\n` +
          (hasDefault ? `export { default } from ${JSON.stringify(target)};\n` : '')});
      return;
    }
    const asset = assets.get(url);
    if (asset && fs.existsSync(asset.file)) {
      served.push(url);
      await route.fulfill({
        status: 200,
        headers,
        contentType: contentType(url, asset.file),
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
