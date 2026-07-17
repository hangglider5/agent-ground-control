#!/bin/bash

set -euo pipefail

usage() {
    echo "Usage: $0 --configuration debug|release --output <directory>" >&2
}

CONFIGURATION=""
OUTPUT_ARGUMENT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --configuration)
            [ "$#" -ge 2 ] || {
                usage
                exit 64
            }
            CONFIGURATION="$2"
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

case "$CONFIGURATION" in
    debug | release) ;;
    *)
        usage
        exit 64
        ;;
esac

[ -n "$OUTPUT_ARGUMENT" ] || {
    usage
    exit 64
}

SCRIPT_DIRECTORY="$(cd "$(dirname "$0")" && pwd -P)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIRECTORY/.." && pwd -P)"
case "$OUTPUT_ARGUMENT" in
    /*) OUTPUT="$OUTPUT_ARGUMENT" ;;
    *) OUTPUT="$PWD/$OUTPUT_ARGUMENT" ;;
esac
OUTPUT_PARENT="$(dirname "$OUTPUT")"
OUTPUT_NAME="$(basename "$OUTPUT")"
SIGN_IDENTITY="${AGC_SIGN_IDENTITY:--}"

cd "$REPOSITORY_ROOT"

/usr/bin/plutil -lint \
    Packaging/Info.plist \
    Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist \
    Packaging/AgentGroundControl.entitlements >/dev/null

/bin/mkdir -p "$OUTPUT_PARENT"
TRANSACTION_DIRECTORY="$(/usr/bin/mktemp -d "$OUTPUT_PARENT/.${OUTPUT_NAME}.stage.XXXXXX")"
STAGING_DIRECTORY="$TRANSACTION_DIRECTORY/output"
SCRATCH_DIRECTORY="$TRANSACTION_DIRECTORY/swift-build"
BACKUP_DIRECTORY=""

cleanup() {
    if [ -n "${TRANSACTION_DIRECTORY:-}" ] && [ -d "$TRANSACTION_DIRECTORY" ]; then
        /bin/chmod -R u+w "$TRANSACTION_DIRECTORY" 2>/dev/null || true
        /bin/rm -rf "$TRANSACTION_DIRECTORY"
    fi
    if [ -n "${BACKUP_DIRECTORY:-}" ] && [ -e "$BACKUP_DIRECTORY" ]; then
        if [ ! -e "$OUTPUT" ]; then
            /bin/mv "$BACKUP_DIRECTORY" "$OUTPUT" || true
        fi
    fi
}
trap cleanup EXIT HUP INT TERM

swift build -c "$CONFIGURATION" --product GroundControlApp \
    --scratch-path "$SCRATCH_DIRECTORY"
swift build -c "$CONFIGURATION" --product agentd \
    --scratch-path "$SCRATCH_DIRECTORY"
swift build -c "$CONFIGURATION" --product agentctl \
    --scratch-path "$SCRATCH_DIRECTORY"
swift build -c "$CONFIGURATION" --product agent-fixture \
    --scratch-path "$SCRATCH_DIRECTORY"

BIN_DIRECTORY="$(
    swift build -c "$CONFIGURATION" --show-bin-path \
        --scratch-path "$SCRATCH_DIRECTORY"
)"
for PRODUCT in GroundControlApp agentd agentctl agent-fixture; do
    [ -f "$BIN_DIRECTORY/$PRODUCT" ] || {
        echo "Missing required product: $BIN_DIRECTORY/$PRODUCT" >&2
        exit 1
    }
done

APP="$STAGING_DIRECTORY/Agent Ground Control.app"
/bin/mkdir -p \
    "$APP/Contents/MacOS" \
    "$APP/Contents/Resources" \
    "$APP/Contents/Library/LaunchAgents" \
    "$STAGING_DIRECTORY/bin"

/usr/bin/ditto "$BIN_DIRECTORY/GroundControlApp" "$APP/Contents/MacOS/GroundControlApp"
/usr/bin/ditto "$BIN_DIRECTORY/agentd" "$APP/Contents/Resources/agentd"
/usr/bin/ditto "$BIN_DIRECTORY/agentctl" "$APP/Contents/Resources/agentctl"
/usr/bin/ditto "$BIN_DIRECTORY/agent-fixture" "$APP/Contents/Resources/agent-fixture"
/usr/bin/ditto Packaging/Info.plist "$APP/Contents/Info.plist"
/usr/bin/ditto \
    Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist \
    "$APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist"

/bin/chmod 0755 \
    "$APP/Contents/MacOS/GroundControlApp" \
    "$APP/Contents/Resources/agentd" \
    "$APP/Contents/Resources/agentctl" \
    "$APP/Contents/Resources/agent-fixture"

if [ "$SIGN_IDENTITY" = "-" ]; then
    /usr/bin/codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentd"
    /usr/bin/codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentctl"
    /usr/bin/codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agent-fixture"
    /usr/bin/codesign --force --options runtime --timestamp=none \
        --entitlements Packaging/AgentGroundControl.entitlements --sign "$SIGN_IDENTITY" "$APP"
else
    /usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentd"
    /usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentctl"
    /usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agent-fixture"
    /usr/bin/codesign --force --options runtime \
        --entitlements Packaging/AgentGroundControl.entitlements --sign "$SIGN_IDENTITY" "$APP"
fi

/usr/bin/ditto "$APP/Contents/Resources/agentctl" "$STAGING_DIRECTORY/bin/agentctl"
/bin/chmod 0755 "$STAGING_DIRECTORY/bin/agentctl"

/usr/bin/plutil -lint \
    "$APP/Contents/Info.plist" \
    "$APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist" \
    >/dev/null
/usr/bin/codesign --verify --deep --strict "$APP"
/usr/bin/codesign --verify --strict "$STAGING_DIRECTORY/bin/agentctl"

if [ -e "$OUTPUT" ] || [ -L "$OUTPUT" ]; then
    BACKUP_DIRECTORY="$(/usr/bin/mktemp -d "$OUTPUT_PARENT/.${OUTPUT_NAME}.backup.XXXXXX")"
    /bin/rmdir "$BACKUP_DIRECTORY"
    /bin/mv "$OUTPUT" "$BACKUP_DIRECTORY"
fi

if ! /bin/mv "$STAGING_DIRECTORY" "$OUTPUT"; then
    if [ -n "$BACKUP_DIRECTORY" ]; then
        /bin/mv "$BACKUP_DIRECTORY" "$OUTPUT"
        BACKUP_DIRECTORY=""
    fi
    echo "Could not replace output directory: $OUTPUT" >&2
    exit 1
fi

if [ -n "$BACKUP_DIRECTORY" ]; then
    if ! /bin/rm -rf "$BACKUP_DIRECTORY"; then
        echo "Warning: old output backup remains at $BACKUP_DIRECTORY" >&2
    fi
    BACKUP_DIRECTORY=""
fi

if ! /bin/rm -rf "$TRANSACTION_DIRECTORY"; then
    echo "Warning: build scratch remains at $TRANSACTION_DIRECTORY" >&2
fi
TRANSACTION_DIRECTORY=""
echo "$OUTPUT/Agent Ground Control.app"
echo "$OUTPUT/bin/agentctl"
