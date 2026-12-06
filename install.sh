#!/bin/bash
# Copies ntfsrw.app to Applications and opens it. The app does the rest: it asks for your
# password once to install its background service, and adds itself to your login items.
# (Same as dragging build/dist/ntfsrw.app to Applications and opening it.)
set -euo pipefail
cd "$(dirname "$0")"
[[ -d build/dist/ntfsrw.app ]] || { echo "Run ./build.sh first." >&2; exit 1; }

pkill -x ntfsrw-menu 2>/dev/null || true   # quit the app if it's running

rm -rf /Applications/ntfsrw.app
cp -R build/dist/ntfsrw.app /Applications/
open /Applications/ntfsrw.app
echo "ntfsrw is in Applications and running. Look for its icon in the menu bar."
