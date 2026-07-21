#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 5 ]]; then
  echo "usage: review-region.sh <x> <y> <width> <height> <output.png>" >&2
  exit 64
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
"$SCRIPT_DIR/snapshot-region.sh" "$@"
"$SCRIPT_DIR/swift-tool.sh" "$SCRIPT_DIR/ocr-privacy-scan.swift" "$5"
echo "OCR passed; visually inspect the PNG before recording the matching region"
