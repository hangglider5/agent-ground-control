#!/bin/bash

set -euo pipefail

usage() {
    echo "Usage: $0 [--app <app-bundle>] [--dmg <disk-image>]" >&2
}

APP_ARGUMENT="dist/Agent Ground Control.app"
DMG_ARGUMENT="dist/Agent-Ground-Control.dmg"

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
        --dmg)
            [ "$#" -ge 2 ] || {
                usage
                exit 64
            }
            DMG_ARGUMENT="$2"
            shift 2
            ;;
        *)
            usage
            exit 64
            ;;
    esac
done

[ -n "${AGC_NOTARY_PROFILE:-}" ] || {
    echo "AGC_NOTARY_PROFILE must name an existing notarytool keychain profile." >&2
    exit 64
}

case "$APP_ARGUMENT" in
    /*) APP="$APP_ARGUMENT" ;;
    *) APP="$PWD/$APP_ARGUMENT" ;;
esac
case "$DMG_ARGUMENT" in
    /*) DMG="$DMG_ARGUMENT" ;;
    *) DMG="$PWD/$DMG_ARGUMENT" ;;
esac

[ -d "$APP" ] || {
    echo "App bundle does not exist: $APP" >&2
    exit 66
}
[ -f "$DMG" ] || {
    echo "Disk image does not exist: $DMG" >&2
    exit 66
}

require_developer_id_signature() {
    local artifact="$1"
    local details

    if [ -d "$artifact" ]; then
        /usr/bin/codesign --verify --deep --strict "$artifact"
    else
        /usr/bin/codesign --verify --strict "$artifact"
    fi
    details="$(/usr/bin/codesign -dvvv "$artifact" 2>&1)"
    if ! /usr/bin/grep -q '^Authority=Developer ID Application:' <<<"$details"; then
        echo "Artifact is not signed with a Developer ID Application identity: $artifact" >&2
        exit 65
    fi
}

require_developer_id_signature "$APP"
require_developer_id_signature "$DMG"

# This validates that the named keychain profile resolves and authenticates
# before a new submission is created. notarytool never prints stored credentials.
/usr/bin/xcrun notarytool history --keychain-profile "$AGC_NOTARY_PROFILE" >/dev/null

/usr/bin/xcrun notarytool submit "$DMG" \
    --keychain-profile "$AGC_NOTARY_PROFILE" \
    --wait
/usr/bin/xcrun stapler staple "$APP"
/usr/bin/xcrun stapler staple "$DMG"
/usr/sbin/spctl --assess --type execute --verbose=4 "$APP"
/usr/sbin/spctl --assess --type open --context context:primary-signature "$DMG"
