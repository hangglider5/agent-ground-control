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

APP="$(cd "$APP" && pwd -P)"

case "$OUTPUT" in
    *"/../"* | *"/./"* | */.. | */.)
        echo "Output directory must not contain dot path components: $OUTPUT" >&2
        exit 65
        ;;
esac

canonicalize_future_directory() {
    local path="$1"
    local suffix=""
    local component
    local parent

    while [ ! -e "$path" ] && [ ! -L "$path" ]; do
        component="$(basename "$path")"
        parent="$(dirname "$path")"
        [ "$parent" != "$path" ] || {
            echo "Could not resolve output directory: $1" >&2
            return 1
        }
        suffix="/$component$suffix"
        path="$parent"
    done
    [ -d "$path" ] || {
        echo "Output ancestor is not a directory: $path" >&2
        return 1
    }
    path="$(cd "$path" && pwd -P)"
    echo "$path$suffix"
}

OUTPUT="$(canonicalize_future_directory "$OUTPUT")"
case "$OUTPUT" in
    "$APP" | "$APP/"*)
        echo "Output directory must be outside app bundle: $OUTPUT" >&2
        exit 65
        ;;
esac

/bin/mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd -P)"
case "$OUTPUT" in
    "$APP" | "$APP/"*)
        echo "Output directory must be outside app bundle: $OUTPUT" >&2
        exit 65
        ;;
esac

STAGE_BASE="$(dirname "$OUTPUT")"
[ "$STAGE_BASE" != "$OUTPUT" ] || {
    echo "Output directory must have an external staging parent: $OUTPUT" >&2
    exit 65
}

STAGE="$(/usr/bin/mktemp -d "$STAGE_BASE/.agc-dmg-stage.XXXXXX")"
TRANSACTION="$(/usr/bin/mktemp -d "$OUTPUT/.agc-dmg-output.XXXXXX")"
CANDIDATE="$TRANSACTION/Agent-Ground-Control.dmg"
FINAL_DMG="$OUTPUT/Agent-Ground-Control.dmg"

validate_final_destination() {
    if [ -L "$FINAL_DMG" ] || { [ -e "$FINAL_DMG" ] && [ ! -f "$FINAL_DMG" ]; }; then
        echo "DMG destination must be absent or a regular file: $FINAL_DMG" >&2
        exit 65
    fi
}

cleanup() {
    if [ -n "${STAGE:-}" ] && [ -d "$STAGE" ]; then
        /bin/rm -rf "$STAGE"
    fi
    if [ -n "${TRANSACTION:-}" ] && [ -d "$TRANSACTION" ]; then
        /bin/rm -rf "$TRANSACTION"
    fi
}
trap cleanup EXIT HUP INT TERM

validate_final_destination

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
validate_final_destination
if [ -n "${AGC_DMG_TEST_DEVICE_RECORD:-}" ]; then
    {
        /usr/bin/stat -f%d "$CANDIDATE"
        /usr/bin/stat -f%d "$OUTPUT"
    } >"$AGC_DMG_TEST_DEVICE_RECORD"
fi
/bin/mv -f "$CANDIDATE" "$FINAL_DMG"
if ! /bin/rm -rf "$TRANSACTION"; then
    echo "Warning: DMG transaction directory remains at $TRANSACTION" >&2
fi
TRANSACTION=""
echo "$FINAL_DMG"
