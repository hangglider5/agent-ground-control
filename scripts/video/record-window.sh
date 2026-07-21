#!/bin/bash

set -euo pipefail
umask 077

usage() {
    echo "usage: record-window.sh --ack-reviewed-window <window-id> <seconds> <output.mov>" >&2
}

[ "$#" -eq 4 ] && [ "$1" = "--ack-reviewed-window" ] || {
    usage
    exit 64
}

WINDOW_ID="$2"
SECONDS="$3"
OUTPUT="$4"
FFPROBE="$(command -v ffprobe)"
SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ "$WINDOW_ID" =~ ^[1-9][0-9]*$ ]] || {
    echo "window ID must be a positive integer" >&2
    exit 64
}
[[ "$SECONDS" =~ ^[1-9][0-9]*$ ]] || {
    echo "duration must be a positive integer" >&2
    exit 64
}
case "$OUTPUT" in
    *.mov) ;;
    *) echo "output must end in .mov" >&2; exit 64 ;;
esac
[ ! -e "$OUTPUT" ] || {
    echo "refusing to overwrite capture: $OUTPUT" >&2
    exit 65
}

"$SCRIPT_DIRECTORY/swift-tool.sh" \
    "$SCRIPT_DIRECTORY/verify-installed-window.swift" "$WINDOW_ID"

OUTPUT_DIRECTORY="$(dirname "$OUTPUT")"
if [ ! -d "$OUTPUT_DIRECTORY" ]; then
    /bin/mkdir -p "$OUTPUT_DIRECTORY"
    /bin/chmod 0700 "$OUTPUT_DIRECTORY"
fi
PARTIAL="${OUTPUT%.mov}.partial.mov"
[ ! -e "$PARTIAL" ] || {
    echo "partial capture already exists: $PARTIAL" >&2
    exit 65
}

cleanup() {
    local status=$?
    if [ "$status" -ne 0 ]; then
        /bin/rm -f "$PARTIAL"
    fi
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

/usr/sbin/screencapture -v -l"$WINDOW_ID" -o -V"$SECONDS" -x "$PARTIAL"
"$FFPROBE" -v error -select_streams v:0 \
    -show_entries stream=codec_name,width,height \
    -show_entries format=duration,size \
    -of json "$PARTIAL" >/dev/null
/bin/chmod 0600 "$PARTIAL"
/bin/mv "$PARTIAL" "$OUTPUT"
trap - EXIT HUP INT TERM
echo "$OUTPUT"
