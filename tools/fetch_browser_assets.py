#!/usr/bin/env python3
"""Fetch exact browser assets before timing; never regenerate evidence hashes."""
import hashlib
from pathlib import Path
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
GEOARROW = "https://cdn.jsdelivr.net/npm/@geoarrow/geoarrow-js@0.3.0/"


def fetch(path, url, expected):
    if path.exists():
        data = path.read_bytes()
    else:
        with urllib.request.urlopen(url, timeout=120) as response:
            data = response.read()
    actual = hashlib.sha256(data).hexdigest()
    if actual != expected:
        raise ValueError(f"Checksum mismatch for {path}: expected {expected}, got {actual}")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    print(f"verified {path.relative_to(ROOT)}")


def main():
    lock = ROOT / "benchmarks/lib/browser_assets.lock"
    for line in lock.read_text().splitlines():
        digest, url = line.split()
        # Same rule as vendorName() in benchmarks/lib/browser_assets.mjs; query
        # strings are kept because esm.sh serves different builds per query.
        name = url.replace("https://", "").replace("/", "_").replace("@", "_")
        for ch in "?&=":
            name = name.replace(ch, "~")
        fetch(ROOT / "vendor/browser-assets" / name, url, digest)
    # Same worker as the publication manifests: MD5 d0edab7b919e56d1545f7eac6384b9d4.
    vendor = ROOT / "benchmarks/lib/vendor"
    fetch(vendor / "earcut-worker.min.js", GEOARROW + "dist/earcut-worker.min.js",
          "ed6bf213d412ceb7ccd57cc478f4878a787e1c134418cbc7fd5371bb043cd45f")
    fetch(vendor / "geoarrow-LICENSE", GEOARROW + "LICENSE",
          "74f50848198cad576bfd3fc2e6d849c51b1146ec47ac2473dc68ebd90ec51bb1")


if __name__ == "__main__":
    main()
