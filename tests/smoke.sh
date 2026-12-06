#!/bin/bash
# End-to-end test of the built ntfs-3g on a throwaway NTFS image (no root, no real disks).
# It formats an image, mounts it the way the service does, writes and checks data, remounts
# to prove everything reached the disk, and finally has ntfsfix check the volume.
#
#   ./build.sh && tests/smoke.sh
set -uo pipefail
cd "$(dirname "$0")/.."
NTFS3G=$PWD/build/dist/ntfsrw.app/Contents/Resources/ntfs-3g
TOOLS=$PWD/build/tools
[[ -x $NTFS3G && -x $TOOLS/mkntfs ]] || { echo "Run ./build.sh first." >&2; exit 1; }

WORK=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ntfsrw-test.XXXXXX")" && pwd -P)   # real path, as mount(8) shows it
IMG=$WORK/ntfs.img
MNT=$WORK/mnt
OPTS="volname=SmokeTest,umask=022,windows_names,streams_interface=openxattr,openmacfuse_xattr=adfile,openmacfuse_case=insensitive,noatime"
failures=0

pass() { printf '  \033[32mok\033[0m    %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; failures=$((failures + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }

mount_it() {
    "$NTFS3G" "$IMG" "$MNT" -o "$OPTS" || return 1
    for _ in $(seq 50); do mount | grep -q " on $MNT " && return 0; sleep 0.1; done
    return 1
}
unmount_it() {
    umount "$MNT" || return 1
    for _ in $(seq 100); do pgrep -f "ntfs-3g $IMG" >/dev/null || return 0; sleep 0.1; done
    return 1
}
cleanup() {
    mount | grep -q " on $MNT " && umount -f "$MNT" 2>/dev/null
    rm -f "$IMG" "$WORK/data.bin"
    rmdir "$MNT" "$WORK" 2>/dev/null
}
trap cleanup EXIT

echo "Formatting a 256 MB NTFS image"
mkfile -n 256m "$IMG" && mkdir "$MNT"
"$TOOLS/mkntfs" -q -F -f -L SmokeTest "$IMG" >/dev/null 2>&1 || { echo "mkntfs failed"; exit 1; }
dd if=/dev/urandom of="$WORK/data.bin" bs=1m count=64 2>/dev/null
SUM=$(shasum -a 256 "$WORK/data.bin" | cut -d' ' -f1)

echo "Mount 1: writing"
mount_it || { echo "mount failed"; exit 1; }
# mkntfs marks the root folder hidden, as Windows does; macOS must still show the volume.
check "volume isn't hidden from Finder" bash -c "! ls -lOd '$MNT' | grep -q hidden"
check "64 MB file copies intact" bash -c "cp '$WORK/data.bin' '$MNT/data.bin' && [[ \$(shasum -a 256 '$MNT/data.bin' | cut -d' ' -f1) == $SUM ]]"
check "300 small files"          bash -c "mkdir -p '$MNT/many' && for i in \$(seq 300); do echo \$i > '$MNT/many/f'\$i; done && [[ \$(ls '$MNT/many' | wc -l) -eq 300 ]]"
check "rename"                   bash -c "mv '$MNT/many/f1' '$MNT/renamed.txt' && [[ \$(cat '$MNT/renamed.txt') == 1 ]]"
check "delete"                   bash -c "rm '$MNT/many/f2' && [[ ! -e '$MNT/many/f2' ]]"
check "Unicode file name"        bash -c "echo hi > '$MNT/Café 日本語.txt'"
check "case-insensitive lookup"  bash -c "[[ \$(cat '$MNT/CAFÉ 日本語.TXT') == hi ]]"
check "extended attribute"       xattr -w com.example.smoke "kept" "$MNT/renamed.txt"
check "Finder hidden flag"       chflags hidden "$MNT/renamed.txt"
check "creation date"            SetFile -d "01/02/2010 03:04:05" "$MNT/renamed.txt"
check "no ._ files on the disk"  bash -c "[[ -z \$(find '$MNT' -name '._*') ]]"
check "Windows-illegal name refused" bash -c "! echo x > '$MNT/bad:name.txt' 2>/dev/null"
check "unmount"                  unmount_it

echo "Mount 2: everything reached the disk"
mount_it || { echo "remount failed"; exit 1; }
check "64 MB file still intact"  bash -c "[[ \$(shasum -a 256 '$MNT/data.bin' | cut -d' ' -f1) == $SUM ]]"
check "298 files left"           bash -c "[[ \$(ls '$MNT/many' | wc -l) -eq 298 ]]"
check "creation date kept"       bash -c "[[ \$(stat -f %SB -t '%F %T' '$MNT/renamed.txt') == '2010-01-02 03:04:05' ]]"
check "extended attribute kept"  bash -c "[[ \$(xattr -p com.example.smoke '$MNT/renamed.txt') == kept ]]"
check "hidden flag kept"         bash -c "ls -lO '$MNT/renamed.txt' | grep -q hidden"
check "unmount"                  unmount_it

echo "Volume check"
check "ntfsfix finds no problems" "$TOOLS/ntfsfix" -n "$IMG"

echo
if ((failures)); then echo "$failures check(s) failed."; exit 1; fi
echo "All checks passed."
