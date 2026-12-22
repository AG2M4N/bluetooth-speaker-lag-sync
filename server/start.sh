#!/usr/bin/env bash
# Starts Speaker Room on macOS or Linux. The first run installs two small Python packages into server/.venv.
set -euo pipefail
cd "$(dirname "$0")"
command -v python3 >/dev/null || { echo "Python 3 is needed. Get it from https://www.python.org/downloads/"; exit 1; }
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || { echo "Python 3.9 or newer is needed."; exit 1; }
if ! .venv/bin/python -c 'import aiohttp, segno' 2>/dev/null; then
    echo "Setting up (first run only)..."
    rm -rf .venv
    python3 -m venv .venv
    .venv/bin/python -m pip install --quiet --disable-pip-version-check -r requirements.txt
fi
exec .venv/bin/python room_server.py "$@"
