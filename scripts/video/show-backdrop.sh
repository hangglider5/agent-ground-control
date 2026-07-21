#!/bin/bash

set -euo pipefail
umask 077

SCRIPT_DIRECTORY="$(cd "$(dirname "$0")" && pwd -P)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIRECTORY/../.." && pwd -P)"
SOURCE="$SCRIPT_DIRECTORY/recording-backdrop.swift"
IMAGE="$REPOSITORY_ROOT/assets/submission/recording-backdrop.png"
BUILD_ROOT="$REPOSITORY_ROOT/.build/video-tools/backdrop"
APP="$BUILD_ROOT/AGCRecordingBackdrop.app"
EXECUTABLE="$APP/Contents/MacOS/AGCBackdrop"
RESOURCES="$APP/Contents/Resources"
INFO_PLIST="$SCRIPT_DIRECTORY/recording-backdrop-Info.plist"
WINDOW_INFO="/private/tmp/agc-installed-window.json"

[ -f "$IMAGE" ] || {
    echo "Missing recording backdrop: $IMAGE" >&2
    exit 66
}

if /usr/bin/pgrep -x AGCBackdrop >/dev/null 2>&1; then
    echo "Recording backdrop is already active."
    exit 0
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
/bin/rm -f "$WINDOW_INFO"
/bin/rm -rf "$APP"
/bin/mkdir -p "$APP/Contents/MacOS" "$RESOURCES" "$BUILD_ROOT/module-cache"

/usr/bin/xcrun swiftc \
    -module-cache-path "$BUILD_ROOT/module-cache" \
    -parse-as-library \
    "$SOURCE" \
    -o "$EXECUTABLE"
/bin/chmod 0700 "$EXECUTABLE"
/usr/bin/ditto "$IMAGE" "$RESOURCES/recording-backdrop.png"
/usr/bin/ditto "$INFO_PLIST" "$APP/Contents/Info.plist"
/usr/bin/codesign --force --timestamp=none --sign - "$APP" >/dev/null

/usr/bin/open -n "$APP"
for _ in {1..100}; do
    [ -f "$WINDOW_INFO" ] && break
    /bin/sleep 0.05
done
[ -f "$WINDOW_INFO" ] || {
    /usr/bin/killall AGCBackdrop 2>/dev/null || true
    echo "recording backdrop could not identify the installed App window" >&2
    exit 1
}
echo "Recording backdrop is active. Run scripts/video/hide-backdrop.sh when finished."
