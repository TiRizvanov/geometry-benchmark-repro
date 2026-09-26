#!/bin/sh
# Retain the existing command; the downloader also runs directly on Windows.
set -eu
exec python3 "$(dirname "$0")/fetch_browser_assets.py" "$@"
