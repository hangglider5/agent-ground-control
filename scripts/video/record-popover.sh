#!/bin/bash

set -euo pipefail

usage() {
    echo "usage: record-popover.sh <window-id> <seconds> <output.mov>" >&2
}

[ "$#" -eq 3 ] || {
    usage
    exit 64
}

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WINDOW_ID="$1"
SECONDS="$2"
OUTPUT="$3"

initial_state="$("$SCRIPT_DIRECTORY/swift-tool.sh" \
    "$SCRIPT_DIRECTORY/inspect-installed-popover.swift" "$WINDOW_ID")"
opened_for_recording=0
restore_state() {
    local result=$?
    if [ "$opened_for_recording" -eq 1 ]; then
        "$SCRIPT_DIRECTORY/swift-tool.sh" "$SCRIPT_DIRECTORY/toggle-status-item.swift" \
            >/dev/null 2>&1 || true
    fi
    exit "$result"
}
trap restore_state EXIT HUP INT TERM

if [ "$initial_state" = "hidden" ]; then
    "$SCRIPT_DIRECTORY/swift-tool.sh" "$SCRIPT_DIRECTORY/toggle-status-item.swift"
    opened_for_recording=1
    /bin/sleep 1
fi
[ "$("$SCRIPT_DIRECTORY/swift-tool.sh" \
    "$SCRIPT_DIRECTORY/inspect-installed-popover.swift" "$WINDOW_ID")" = "visible" ] || {
    echo "verified popover did not become visible" >&2
    exit 65
}

"$SCRIPT_DIRECTORY/record-window.sh" \
    --ack-reviewed-window "$WINDOW_ID" "$SECONDS" "$OUTPUT"

if [ "$opened_for_recording" -eq 1 ]; then
    "$SCRIPT_DIRECTORY/swift-tool.sh" "$SCRIPT_DIRECTORY/toggle-status-item.swift"
    opened_for_recording=0
    final_state=""
    for _ in {1..30}; do
        final_state="$("$SCRIPT_DIRECTORY/swift-tool.sh" \
            "$SCRIPT_DIRECTORY/inspect-installed-popover.swift" "$WINDOW_ID" 2>/dev/null || true)"
        [ "$final_state" = "hidden" ] && break
        /bin/sleep 0.1
    done
    [ "$final_state" = "hidden" ] || {
        echo "popover did not return to its initial hidden state" >&2
        exit 65
    }
fi
trap - EXIT HUP INT TERM
