#!/bin/sh
# Retain the existing command; the downloader also runs directly on Windows.
set -eu
# System Python first: a python.org build on macOS ships without CA certificates.
export PATH=/usr/bin:/bin:$PATH
exec python3 "$(dirname "$0")/fetch_browser_assets.py" "$@"
