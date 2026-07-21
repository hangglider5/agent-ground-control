#!/usr/bin/env bash
set -euo pipefail

APP="/Applications/Agent Ground Control.app"
AGENTCTL="$APP/Contents/Resources/agentctl"

for command in screencapture ffprobe; do
  command -v "$command" >/dev/null || {
    echo "missing required command: $command" >&2
    exit 1
  }
done

test -d "$APP" || {
  echo "installed evaluation app not found: $APP" >&2
  exit 1
}
test -x "$AGENTCTL" || {
  echo "shipped agentctl not found or not executable: $AGENTCTL" >&2
  exit 1
}

if ! "$AGENTCTL" status --json; then
  echo "daemon is unavailable; enable automatic daemon startup before recording" >&2
  exit 2
fi

echo "capture preflight complete"
