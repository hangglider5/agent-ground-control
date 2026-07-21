#!/bin/bash

set -euo pipefail

if /usr/bin/killall AGCBackdrop 2>/dev/null; then
    echo "Recording backdrop stopped."
else
    echo "Recording backdrop was not running."
fi
