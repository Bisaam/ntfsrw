#!/bin/bash
# Installs ntfsrw as a background service that starts with the Mac.
# Run ./build.sh first. Asks for your password.
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"

LABEL=local.ntfsrw
PREFIX="/Library/Application Support/ntfsrw"
PLIST=/Library/LaunchDaemons/$LABEL.plist

[[ -x build/dist/ntfsrw && -x build/dist/ntfs-3g ]] || { echo "Run ./build.sh first." >&2; exit 1; }

# An older version is stopped first; it unmounts its drives cleanly.
launchctl bootout system/$LABEL 2>/dev/null || true

install -d -m 755 -o root -g wheel "$PREFIX"
install -m 755 -o root -g wheel build/dist/ntfsrw build/dist/ntfs-3g "$PREFIX/"
install -m 644 -o root -g wheel launchd/$LABEL.plist "$PLIST"
install -d -m 755 /usr/local/bin
ln -sf "$PREFIX/ntfsrw" /usr/local/bin/ntfsrw
# Keep the log small: rotate at 1 MB, keep 3.
echo '/var/log/ntfsrw.log  644  3  1024  *  J' > /etc/newsyslog.d/ntfsrw.conf

launchctl bootstrap system "$PLIST"
sleep 3

echo "ntfsrw is installed and running. NTFS drives now mount read-write."
echo
/usr/local/bin/ntfsrw status
