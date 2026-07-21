#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 7 || "$1" != "--ack-reviewed-region" ]]; then
  echo "usage: record-region.sh --ack-reviewed-region <x> <y> <width> <height> <seconds> <output.mov>" >&2
  echo "First create and visually inspect the same region with snapshot-region.sh." >&2
  exit 64
fi

X="$2"
Y="$3"
WIDTH="$4"
HEIGHT="$5"
SECONDS="$6"
OUTPUT="$7"

for value in "$X" "$Y" "$WIDTH" "$HEIGHT" "$SECONDS"; do
  [[ "$value" =~ ^[0-9]+$ ]] || {
    echo "region values and duration must be non-negative integers" >&2
    exit 64
  }
done
(( WIDTH >= 320 && HEIGHT >= 240 )) || {
  echo "capture region is too small" >&2
  exit 64
}
(( SECONDS >= 1 && SECONDS <= 120 )) || {
  echo "seconds must be from 1 through 120" >&2
  exit 64
}
[[ "$OUTPUT" == *.mov ]] || {
  echo "output must end in .mov" >&2
  exit 64
}

PARTIAL="${OUTPUT%.mov}.partial.mov"
[[ ! -e "$OUTPUT" && ! -e "$PARTIAL" ]] || {
  echo "refusing to overwrite an existing capture or partial: $OUTPUT" >&2
  exit 1
}

OUTPUT_DIR="$(dirname "$OUTPUT")"
if [[ ! -d "$OUTPUT_DIR" ]]; then
  mkdir -p "$OUTPUT_DIR"
  chmod 700 "$OUTPUT_DIR"
fi

echo "recording reviewed region $X,$Y,$WIDTH,$HEIGHT for $SECONDS seconds"
screencapture -v -R"$X,$Y,$WIDTH,$HEIGHT" -V"$SECONDS" -C -x "$PARTIAL"

ffprobe -v error \
  -select_streams v:0 \
  -show_entries stream=codec_name,width,height,r_frame_rate \
  -show_entries format=duration,size \
  -of default=noprint_wrappers=1 \
  "$PARTIAL"

chmod 600 "$PARTIAL"
mv "$PARTIAL" "$OUTPUT"
echo "$OUTPUT"
