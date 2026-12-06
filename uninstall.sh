#!/bin/bash
# Removes ntfsrw. NTFS drives go back to macOS's read-only driver.
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"

LABEL=local.ntfsrw

# Stopping the service unmounts its drives cleanly (it waits for ntfs-3g to save everything).
launchctl bootout system/$LABEL 2>/dev/null || true

rm -f "/Library/LaunchDaemons/$LABEL.plist" /etc/newsyslog.d/ntfsrw.conf /var/run/ntfsrw.state
rm -f "/Library/Application Support/ntfsrw/ntfsrw" "/Library/Application Support/ntfsrw/ntfs-3g"
rmdir "/Library/Application Support/ntfsrw" 2>/dev/null || true
[[ -L /usr/local/bin/ntfsrw ]] && rm -f /usr/local/bin/ntfsrw

echo "ntfsrw is uninstalled. Reconnect your NTFS drives to mount them (read-only) again."
echo "The log is kept at /var/log/ntfsrw.log."
