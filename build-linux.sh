#!/usr/bin/env bash
# Build the unsigned IPA on Linux (clang + ld64.lld + iPhoneOS SDK + ldid).
# The Mac build compiles WQShortcuts.swift with swiftc; without a Swift
# toolchain this one leaves the Shortcuts actions out and ships the rest.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
SDK=${SDK:-/opt/sdk/iPhoneOS26.4.sdk}
MIN=${MIN:-15.0}
OUT=${OUT:-$ROOT/build-linux}
APP=$OUT/Payload/WQFiles.app
ASSETS=$ROOT/build-assets

SOURCES="WQCore.m WQAccess.m WQHotdog.m WQScanTask.m WQLocalization.m WQLaunchServices.m
WQUI.m WQSharing.m WQApps.m WQCache.m WQPlistEditor.m WQHexViewer.m WQSQLiteViewer.m
WQSQLiteSave.m WQHealth.m WQTrash.m WQArchive.m WQSyntax.m WQMediaStream.m WQWebServer.m
WQTheme.m WQInspector.m WQShortcuts.m WQCrash.m WQWindows.m main.m"

fail() { echo "build: $*" >&2; exit 1; }
[[ -d "$SDK" ]] || fail "SDK not found at $SDK"
[[ -f "$ASSETS/Assets.car" ]] || fail "missing $ASSETS/Assets.car"

rm -rf "$OUT"
mkdir -p "$APP" "$OUT/obj"

SOURCES="$SOURCES build-support/availability.m"

for src in $SOURCES; do
    [[ -f "$ROOT/$src" ]] || fail "missing $src"
    clang -target "arm64-apple-ios$MIN" -fobjc-arc -fblocks -isysroot "$SDK" \
        -O2 -Wall -Wextra -Werror -Wno-unused-parameter \
        -iframework "$SDK/System/Library/PrivateFrameworks" \
        -iframework "$SDK/System/Library/SubFrameworks" \
        -c "$ROOT/$src" -o "$OUT/obj/$(echo "$src" | tr "/" "_" | sed "s/\.m$//").o" || fail "compile failed: $src"
done

clang -target "arm64-apple-ios$MIN" -isysroot "$SDK" -fuse-ld=lld \
    -Wl,-platform_version,ios,"$MIN",26.4 \
    -iframework "$SDK/System/Library/PrivateFrameworks" \
    -iframework "$SDK/System/Library/SubFrameworks" \
    "$OUT"/obj/*.o \
    -framework UIKit -framework Foundation -framework Security \
    -framework UniformTypeIdentifiers -framework JavaScriptCore \
    -framework AVFoundation -framework AVFAudio -framework QuartzCore \
    -framework CoreGraphics -framework CoreText -framework CoreImage -framework ImageIO \
    -framework CoreMedia -framework CoreVideo -framework CoreLocation -framework MediaPlayer -framework PhotosUI -framework AVKit \
    -framework AudioToolbox -framework CoreServices -weak_framework Symbols \
    -lsqlite3 -lz -o "$APP/WQFiles" || fail "link failed"

python3 - "$ROOT/Info.plist" "$APP/Info.plist" <<'PY'
import plistlib, sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, 'rb') as handle:
    data = plistlib.load(handle)
for key in ('CFBundleIcons', 'CFBundleIcons~ipad'):
    icon = data.get(key, {}).get('CFBundlePrimaryIcon')
    if isinstance(icon, dict):
        icon['CFBundleIconName'] = 'AppIcon'
with open(dst, 'wb') as handle:
    plistlib.dump(data, handle, fmt=plistlib.FMT_BINARY)
PY
cp "$ASSETS/Assets.car" "$APP/Assets.car"
if compgen -G "$ROOT/*.lproj" >/dev/null; then
    cp -R "$ROOT"/*.lproj "$APP"/
fi
cp "$ASSETS"/AppIcon*.png "$APP/" 2>/dev/null || true
printf 'APPL????' > "$APP/PkgInfo"
if [[ -d "$ROOT/themes" ]]; then mkdir -p "$APP/Themes" && cp "$ROOT"/themes/*.wqtheme "$APP/Themes/" 2>/dev/null || true; fi
if compgen -G "$ROOT/RELEASE_NOTES_*.md" >/dev/null; then
    mkdir -p "$APP/ReleaseNotes" && cp "$ROOT"/RELEASE_NOTES_*.md "$APP/ReleaseNotes/"
fi

ENTITLEMENTS=${ENTITLEMENTS:-$ROOT/entitlements-hotd0g.plist}
"${LDID:-ldid}" -S"$ENTITLEMENTS" "$APP/WQFiles" || fail "ldid signing failed"

(cd "$OUT" && zip -qry "$ROOT/WQFiles-linux.ipa" Payload)
echo "built: $ROOT/WQFiles-linux.ipa ($(du -h "$ROOT/WQFiles-linux.ipa" | cut -f1))"
