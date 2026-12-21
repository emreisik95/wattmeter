#!/bin/bash
# Build the signed app's drag-and-drop disk image without scripting Finder.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -d Wattmeter.app && -f dmg_bg.png ]] || { echo "Missing app or background" >&2; exit 1; }
uvx --from 'dmgbuild==2.0.0' dmgbuild -s dmg_settings.py Wattmeter Wattmeter.dmg
hdiutil verify Wattmeter.dmg
