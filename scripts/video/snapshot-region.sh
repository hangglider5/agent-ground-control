#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 5 ]]; then
  echo "usage: snapshot-region.sh <x> <y> <width> <height> <output.png>" >&2
  exit 64
fi

X="$1"
Y="$2"
WIDTH="$3"
HEIGHT="$4"
OUTPUT="$5"

for value in "$X" "$Y" "$WIDTH" "$HEIGHT"; do
  [[ "$value" =~ ^[0-9]+$ ]] || {
    echo "region coordinates and dimensions must be non-negative integers" >&2
    exit 64
  }
done
(( WIDTH >= 320 && HEIGHT >= 240 )) || {
  echo "capture region is too small" >&2
  exit 64
}
[[ "$OUTPUT" == *.png ]] || {
  echo "output must end in .png" >&2
  exit 64
}
[[ ! -e "$OUTPUT" ]] || {
  echo "refusing to overwrite existing snapshot: $OUTPUT" >&2
  exit 1
}

OUTPUT_DIR="$(dirname "$OUTPUT")"
if [[ ! -d "$OUTPUT_DIR" ]]; then
  mkdir -p "$OUTPUT_DIR"
  chmod 700 "$OUTPUT_DIR"
fi
screencapture -R"$X,$Y,$WIDTH,$HEIGHT" -x "$OUTPUT"
chmod 600 "$OUTPUT"
echo "$OUTPUT"
