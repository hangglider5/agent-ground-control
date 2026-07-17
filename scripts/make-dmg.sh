#!/bin/bash

set -euo pipefail
umask 077

usage() {
    echo "Usage: $0 --app <app-bundle> --output <directory>" >&2
}

APP_ARGUMENT=""
OUTPUT_ARGUMENT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --app)
            [ "$#" -ge 2 ] || {
                usage
                exit 64
            }
            APP_ARGUMENT="$2"
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] || {
                usage
                exit 64
            }
            OUTPUT_ARGUMENT="$2"
            shift 2
            ;;
        *)
            usage
            exit 64
            ;;
    esac
done

[ -n "$APP_ARGUMENT" ] && [ -n "$OUTPUT_ARGUMENT" ] || {
    usage
    exit 64
}

case "$APP_ARGUMENT" in
    /*) APP="$APP_ARGUMENT" ;;
    *) APP="$PWD/$APP_ARGUMENT" ;;
esac
case "$OUTPUT_ARGUMENT" in
    /*) OUTPUT="$OUTPUT_ARGUMENT" ;;
    *) OUTPUT="$PWD/$OUTPUT_ARGUMENT" ;;
esac

[ -d "$APP" ] || {
    echo "App bundle does not exist: $APP" >&2
    exit 66
}

APP_PARENT="$(cd "$(dirname "$APP")" && pwd -P)"
APP="$APP_PARENT/$(basename "$APP")"
/bin/mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd -P)"

STAGE_BASE="$OUTPUT"
case "$OUTPUT/" in
    "$APP/"*)
        STAGE_BASE="$APP_PARENT"
        ;;
esac

STAGE="$(/usr/bin/mktemp -d "$STAGE_BASE/.agc-dmg-stage.XXXXXX")"
TRANSACTION="$(/usr/bin/mktemp -d "$STAGE_BASE/.agc-dmg-output.XXXXXX")"
CANDIDATE="$TRANSACTION/Agent-Ground-Control.dmg"
FINAL_DMG="$OUTPUT/Agent-Ground-Control.dmg"

cleanup() {
    if [ -n "${STAGE:-}" ] && [ -d "$STAGE" ]; then
        /bin/rm -rf "$STAGE"
    fi
    if [ -n "${TRANSACTION:-}" ] && [ -d "$TRANSACTION" ]; then
        /bin/rm -rf "$TRANSACTION"
    fi
}
trap cleanup EXIT HUP INT TERM

/usr/bin/ditto "$APP" "$STAGE/Agent Ground Control.app"
/bin/ln -s /Applications "$STAGE/Applications"

/usr/bin/hdiutil create -quiet -fs HFS+ -volname "Agent Ground Control" \
    -srcfolder "$STAGE" -format UDZO "$CANDIDATE"

SIGN_IDENTITY="${AGC_SIGN_IDENTITY:--}"
if [ "$SIGN_IDENTITY" = "-" ]; then
    /usr/bin/codesign --force --timestamp=none --sign "$SIGN_IDENTITY" "$CANDIDATE"
else
    /usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$CANDIDATE"
fi
/usr/bin/codesign --verify --strict "$CANDIDATE"

DMG_SIZE="$(/usr/bin/stat -f%z "$CANDIDATE")"
if [ "$DMG_SIZE" -ge 26214400 ]; then
    echo "DMG exceeds the 25 MiB limit: $DMG_SIZE bytes" >&2
    exit 1
fi

/bin/chmod 0644 "$CANDIDATE"
/bin/mv -f "$CANDIDATE" "$FINAL_DMG"
if ! /bin/rm -rf "$TRANSACTION"; then
    echo "Warning: DMG transaction directory remains at $TRANSACTION" >&2
fi
TRANSACTION=""
echo "$FINAL_DMG"
