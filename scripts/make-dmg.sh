#!/bin/bash
# Packs build/MTPdroid.app into a disk image whose window shows the app next to an Applications shortcut,
# so installing is one drag. Run scripts/build-app.sh first. Usage: scripts/make-dmg.sh [output.dmg]
# dmgbuild lays the window out by writing Finder's .DS_Store itself, so no Finder scripting (or permission
# prompt) is needed, and it works on build machines with nobody logged in.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-build/MTPdroid.dmg}"
[ -d build/MTPdroid.app ] || { echo "No build/MTPdroid.app: run scripts/build-app.sh first." >&2; exit 1; }

venv=build/dmgbuild-venv  # a private copy, so nothing is installed into the system's Python
if [ ! -x "$venv/bin/dmgbuild" ]; then
    python3 -m venv "$venv"
    "$venv/bin/pip" install --quiet --disable-pip-version-check dmgbuild==2.0.0  # needs Python 3.11+
fi
rm -f "$out"
"$venv/bin/dmgbuild" -s scripts/dmg-settings.py MTPdroid "$out"
echo "Built $out"
