#!/bin/bash
# Builds build/dist/ntfsrw.app, which holds everything:
#   Contents/MacOS/ntfsrw-menu    the menu bar app (Sources/app.swift)
#   Contents/Resources/ntfsrw     the background service that mounts NTFS drives (Sources/ntfsrw.swift)
#   Contents/Resources/ntfs-3g    the NTFS driver (Tuxera's ntfs-3g, patched, linked against OpenMacFUSE)
#   Contents/Resources/service.sh installs the service; the app runs it as root
#
# Needs the Xcode Command Line Tools and, from Homebrew: autoconf automake libtool pkgconf
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
BUILD=$ROOT/build
VENDOR=$BUILD/vendor
DIST=$BUILD/dist
JOBS=$(sysctl -n hw.ncpu)
# Oldest macOS the app runs on (SMAppService needs 13). clang reads this; swiftc gets it via -target.
export MACOSX_DEPLOYMENT_TARGET=13.0
SWIFTC=(swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos$MACOSX_DEPLOYMENT_TARGET")

# Pinned sources. Bump these deliberately and re-run the tests.
NTFS3G_REPO=https://github.com/tuxera/ntfs-3g.git
NTFS3G_REV=ff38bd642136e0ed96bf9e6627245dd054c16703       # edge, 2026-12-01 (release 2026.11.30 + fixes)
OPENMACFUSE_REPO=https://github.com/ntfstool/openmacfuse.git
OPENMACFUSE_REV=f3176af45881fbdc3fcb4de81769096806188d07  # v0.9 preview, 2026-11-18

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Requirements ------------------------------------------------------------
missing=()
command -v swiftc >/dev/null || die "Install the Xcode Command Line Tools first: xcode-select --install"
for tool in autoreconf automake pkg-config; do command -v $tool >/dev/null || missing+=("$tool"); done
command -v glibtoolize >/dev/null || command -v libtoolize >/dev/null || missing+=(libtoolize)
if ((${#missing[@]})); then
    die "missing ${missing[*]}. Install them with: brew install autoconf automake libtool pkgconf"
fi
# Homebrew's libtool installs libtoolize as glibtoolize.
if ! command -v libtoolize >/dev/null; then
    mkdir -p "$BUILD/bin" && ln -sf "$(command -v glibtoolize)" "$BUILD/bin/libtoolize"
    export PATH="$BUILD/bin:$PATH"
fi

# --- Sources -----------------------------------------------------------------
# Checks out a repository at a pinned commit (cloning it once).
fetch() {
    local repo=$1 rev=$2 dir=$3
    [[ -d $dir/.git ]] || git clone --quiet --filter=blob:none "$repo" "$dir"
    git -C "$dir" cat-file -e "$rev^{commit}" 2>/dev/null || git -C "$dir" fetch --quiet origin
    git -C "$dir" checkout --quiet --force "$rev"
    git -C "$dir" clean --quiet -fdx
}

step "Fetching OpenMacFUSE ${OPENMACFUSE_REV:0:12}"
fetch "$OPENMACFUSE_REPO" "$OPENMACFUSE_REV" "$VENDOR/openmacfuse"

step "Fetching ntfs-3g ${NTFS3G_REV:0:12}"
fetch "$NTFS3G_REPO" "$NTFS3G_REV" "$VENDOR/ntfs-3g"
for p in "$ROOT"/patches/*.patch; do
    echo "applying $(basename "$p")"
    git -C "$VENDOR/ntfs-3g" apply "$p"
done

# autotools and pkg-config break on paths with spaces, so build through a space-free alias.
B=$BUILD
if [[ $BUILD == *" "* ]]; then
    ALIAS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ntfsrw.XXXXXX")
    trap 'rm -f "$ALIAS_DIR/build"; rmdir "$ALIAS_DIR"' EXIT
    ln -s "$BUILD" "$ALIAS_DIR/build"
    B=$ALIAS_DIR/build
fi

# --- OpenMacFUSE ---------------------------------------------------------------
step "Building OpenMacFUSE"
make -C "$B/vendor/openmacfuse" -j"$JOBS" lib CFLAGS="-O2" >/dev/null

# Lets ntfs-3g's configure find OpenMacFUSE as its FUSE 2 library.
mkdir -p "$BUILD/pkgconfig"
cat > "$BUILD/pkgconfig/fuse.pc" <<EOF
prefix=$B/vendor/openmacfuse
Name: fuse
Description: OpenMacFUSE (FUSE 2 API over a local NFSv4 mount)
Version: 2.9.9
Libs: -L\${prefix}/build -lopenmacfuse -lpthread -framework CoreFoundation -framework IOKit
Cflags: -I\${prefix}/include -D_FILE_OFFSET_BITS=64
EOF

# --- ntfs-3g -------------------------------------------------------------------
step "Building ntfs-3g"
# ntfs-3g's configure.ac names libgcrypt's macro even with crypto disabled; a stub saves a dependency.
mkdir -p "$BUILD/m4"
echo 'AC_DEFUN([AM_PATH_LIBGCRYPT], [AC_MSG_ERROR([libgcrypt is not used by this build])])' > "$BUILD/m4/libgcrypt-stub.m4"
(
    cd "$B/vendor/ntfs-3g"
    ACLOCAL_PATH="$B/m4${ACLOCAL_PATH:+:$ACLOCAL_PATH}" ./autogen.sh >"$BUILD/autogen.log" 2>&1 \
        || die "autogen failed, see build/autogen.log"
    PKG_CONFIG_PATH="$B/pkgconfig" ./configure \
        --with-fuse=external --disable-fuse3 --disable-crypto --disable-plugins \
        --disable-shared --enable-static --disable-ldconfig --disable-mtab \
        CFLAGS="-O2" >"$BUILD/configure.log" 2>&1 \
        || die "configure failed, see build/configure.log"
    # lowntfs-3g is skipped: it needs the FUSE low-level API, which OpenMacFUSE doesn't have.
    # mkntfs and ntfsfix are only used by the tests.
    { make -C libntfs-3g -j"$JOBS" &&
      make -C src -j"$JOBS" ntfs-3g &&
      make -C ntfsprogs -j"$JOBS" mkntfs ntfsfix; } >"$BUILD/make.log" 2>&1 \
        || die "make failed, see build/make.log"
)

# --- ntfsrw.app ---------------------------------------------------------------
step "Building ntfsrw.app"
APP=$DIST/ntfsrw.app
RES=$APP/Contents/Resources
VERSION=$(sed -n 's/^let version = "\(.*\)"$/\1/p' "$ROOT/Sources/ntfsrw.swift")
rm -rf "$DIST" "$BUILD/icon.iconset"
mkdir -p "$APP/Contents/MacOS" "$RES" "$BUILD/tools"

"${SWIFTC[@]}" -o "$RES/ntfsrw" "$ROOT/Sources/ntfsrw.swift" \
    -framework DiskArbitration -framework SystemConfiguration
"${SWIFTC[@]}" -o "$APP/Contents/MacOS/ntfsrw-menu" "$ROOT/Sources/app.swift" \
    -framework AppKit -framework DiskArbitration -framework ServiceManagement
cp "$VENDOR/ntfs-3g/src/ntfs-3g" "$RES/"
install -m 755 "$ROOT/Sources/service.sh" "$RES/"
cp "$ROOT/launchd/local.ntfsrw.plist" "$RES/"
cp "$VENDOR/ntfs-3g/ntfsprogs/mkntfs" "$VENDOR/ntfs-3g/ntfsprogs/ntfsfix" "$BUILD/tools/"   # for tests

swiftc -O -o "$BUILD/icon" "$ROOT/Sources/icon.swift" -framework AppKit
"$BUILD/icon" "$BUILD/icon.iconset"
iconutil -c icns "$BUILD/icon.iconset" -o "$RES/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>ntfsrw-menu</string>
	<key>CFBundleIdentifier</key>
	<string>local.ntfsrw</string>
	<key>CFBundleName</key>
	<string>ntfsrw</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>LSMinimumSystemVersion</key>
	<string>$MACOSX_DEPLOYMENT_TARGET</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>MIT License. Includes ntfs-3g (GPL-2.0-or-later) and OpenMacFUSE (MIT).</string>
</dict>
</plist>
PLIST

# Ad-hoc signatures: enough to run locally. Inner code first, then the bundle.
codesign --force --sign - "$RES/ntfs-3g" "$RES/ntfsrw"
codesign --force --sign - "$APP"

step "Done"
echo "Built $APP (version $VERSION)"
echo
echo "Next: ./install.sh   (copies ntfsrw to Applications and opens it)"
