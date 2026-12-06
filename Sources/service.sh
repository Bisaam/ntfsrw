#!/bin/bash
# Installs or removes the ntfsrw service. ntfsrw.app runs this as root, after macOS asks for
# your password; it lives in the app's Resources, next to the files it installs.
#
#   service.sh install     put the service in place and start it (also updates it)
#   service.sh uninstall   stop it and remove it; drives go back to macOS's read-only driver
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "service.sh must run as root." >&2; exit 1; }

HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=local.ntfsrw
PREFIX="/Library/Application Support/ntfsrw"
PLIST=/Library/LaunchDaemons/$LABEL.plist
STATE=/var/run/ntfsrw.state

# The service unmounts its drives cleanly when it stops. launchctl bootout returns before it has
# finished, so wait until it's gone (up to 45 s).
stop_service() {
    launchctl bootout "system/$LABEL" 2>/dev/null || return 0
    for _ in $(seq 90); do launchctl print "system/$LABEL" >/dev/null 2>&1 || return 0; sleep 0.5; done
}

# Mount drives again after the service stopped (read-write if it's running, else read-only).
remount() {
    sleep 1
    for disk in "$@"; do diskutil mount "$disk" >/dev/null 2>&1 || true; done
}

# Before ntfsrw.app, a development build ran the menu from a system-wide launch agent.
remove_old_menu_agent() {
    local agent=/Library/LaunchAgents/$LABEL.menu.plist
    [[ -e $agent ]] || return 0
    launchctl bootout "gui/$(stat -f %u /dev/console)/$LABEL.menu" 2>/dev/null || true
    rm -f "$agent"
    rm -rf "$PREFIX/ntfsrw.app"
}

was_mounted=$(cut -f1 "$STATE" 2>/dev/null || true)

case ${1:-} in
install)
    stop_service
    install -d -m 755 -o root -g wheel "$PREFIX"
    # The service runs from this root-owned folder, not from the app, which any admin can change.
    install -m 755 -o root -g wheel "$HERE/ntfsrw" "$HERE/ntfs-3g" "$PREFIX/"
    install -m 644 -o root -g wheel "$HERE/$LABEL.plist" "$PLIST"
    install -d -m 755 /usr/local/bin
    ln -sf "$PREFIX/ntfsrw" /usr/local/bin/ntfsrw    # `ntfsrw status` in Terminal
    # Keep the log small: rotate at 1 MB, keep 3.
    echo '/var/log/ntfsrw.log  644  3  1024  *  J' > /etc/newsyslog.d/ntfsrw.conf
    launchctl bootstrap system "$PLIST"
    # shellcheck disable=SC2086
    remount $was_mounted
    remove_old_menu_agent
    ;;
uninstall)
    stop_service
    remove_old_menu_agent
    rm -f "$PLIST" /etc/newsyslog.d/ntfsrw.conf "$STATE" "$PREFIX/ntfsrw" "$PREFIX/ntfs-3g"
    rmdir "$PREFIX" 2>/dev/null || true
    if [[ -L /usr/local/bin/ntfsrw ]]; then rm -f /usr/local/bin/ntfsrw; fi
    # shellcheck disable=SC2086
    remount $was_mounted
    ;;
*)
    echo "usage: service.sh install | uninstall" >&2
    exit 64
    ;;
esac
