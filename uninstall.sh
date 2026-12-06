#!/bin/bash
# Removes ntfsrw: the background service (drives go back to macOS's read-only driver) and the app.
# (Same as choosing "Uninstall ntfsrw…" in its menu, then moving it to the Trash.)
set -euo pipefail
cd "$(dirname "$0")"

pkill -x ntfsrw-menu 2>/dev/null || true   # quit the app if it's running

sudo Sources/service.sh uninstall
rm -rf /Applications/ntfsrw.app
echo "ntfsrw is uninstalled."
echo "You can also remove it from System Settings > Privacy & Security > Full Disk Access,"
echo "and from General > Login Items. The log is kept at /var/log/ntfsrw.log."
