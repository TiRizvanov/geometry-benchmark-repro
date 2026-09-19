#!/bin/zsh
# Download the browser assets the measured pages would otherwise fetch from a
# CDN, and record their checksums.
#
# Until now every DuckDB-WASM and Parquet-WASM measurement downloaded its worker
# and its WebAssembly module from jsDelivr *inside the timed browser phase*, so
# those timings included an internet round-trip and varied with the network.
# The detectors now serve these files from disk instead (benchmarks/lib/browser_assets.mjs),
# which makes the measurement reproducible and lets it run with no network at all.
#
# The files are large (about 70 MB) and are deliberately kept out of the
# repository; this script recreates them, and the lockfile pins exactly what was
# served. Run it once on a machine with a network before an offline run.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH
cd "$(dirname "$0")/.."
dest=vendor/browser-assets
lock=benchmarks/lib/browser_assets.lock
mkdir -p "$dest"

python3 - "$dest" "$lock" <<'PY'
import hashlib, sys, urllib.request
from pathlib import Path

dest, lock = Path(sys.argv[1]), Path(sys.argv[2])
urls = [
    "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.30.0/dist/duckdb-browser-eh.worker.js",
    "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.30.0/dist/duckdb-eh.wasm",
    "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.33.1-dev45.0/dist/duckdb-browser-eh.worker.js",
    "https://cdn.jsdelivr.net/npm/@duckdb/duckdb-wasm@1.33.1-dev45.0/dist/duckdb-eh.wasm",
    "https://cdn.jsdelivr.net/npm/parquet-wasm@0.6.0/esm/parquet_wasm.js",
    "https://cdn.jsdelivr.net/npm/parquet-wasm@0.6.0/esm/parquet_wasm_bg.wasm",
]

def local_name(url):
    return url.replace("https://", "").replace("/", "_").replace("@", "_")

lines = []
for url in urls:
    path = dest / local_name(url)
    if not path.exists():
        print("fetching", url)
        with urllib.request.urlopen(url, timeout=120) as response:
            path.write_bytes(response.read())
    lines.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {url}")
lock.write_text("\n".join(sorted(lines)) + "\n")
print(f"pinned {len(lines)} assets in {lock}")
PY
du -sh "$dest"
