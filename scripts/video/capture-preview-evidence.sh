#!/usr/bin/env bash

set -euo pipefail
set +x
umask 077

if [[ $# -ne 3 || "$1" != "--ack-read-only-demo-preview" ]]; then
  echo "usage: $0 --ack-read-only-demo-preview <finding-id> <output.json>" >&2
  exit 64
fi

FINDING_ID="$2"
OUTPUT="$3"
AGENTCTL="/Applications/Agent Ground Control.app/Contents/Resources/agentctl"
EXPECTED_EXECUTABLE="/Applications/Agent Ground Control.app/Contents/Resources/agent-browser"

[[ "$FINDING_ID" == finding:* ]] || {
  echo "finding id must use the finding: namespace" >&2
  exit 64
}
[[ -x "$AGENTCTL" ]] || {
  echo "shipped agentctl is unavailable" >&2
  exit 69
}
[ ! -e "$OUTPUT" ] || {
  echo "refusing to overwrite preview evidence: $OUTPUT" >&2
  exit 65
}

raw="$("$AGENTCTL" cleanup "$FINDING_ID" --dry-run --json)"
printf '%s' "$raw" | /usr/bin/jq -e \
  --arg findingID "$FINDING_ID" \
  --arg executable "$EXPECTED_EXECUTABLE" \
  --argjson uid "$(/usr/bin/id -u)" \
  '.command == "cleanup.dry-run"
   and .data.plan.findingID == $findingID
   and (.data.plan.blockers | length) == 0
   and (.data.plan.affectedRunIDs | length) == 1
   and (.data.plan.affectedRunIDs[0] | startswith("demo:orphanBrowser:"))
   and (.data.plan.operations | length) == 1
   and .data.plan.operations[0].terminate.identity.executablePath == $executable
   and .data.plan.operations[0].terminate.identity.uid == $uid
   and (.data.plan.operations[0].terminate.identity.pid | type) == "number"
   and .data.plan.operations[0].terminate.identity.pid > 1
   and (.data.plan.operations[0].terminate.identity.startedAt | type) == "number"
   and (.data.confirmationToken | type) == "string"
   and (.data.confirmationToken | length) > 0' >/dev/null || {
    unset raw
    echo "dry-run preview escaped the read-only Demo Lab orphan scope" >&2
    exit 70
  }

mkdir -p "$(dirname "$OUTPUT")"
printf '%s\n' "$raw" | /usr/bin/jq '
  .data.confirmationToken = "[REDACTED]"
  | .data.plan.affectedResourceIDs = ["[REDACTED RESOURCE IDS]"]
  | .data.plan.operations[0].terminate.identity.executablePath = "…/Agent Ground Control.app/Contents/Resources/agent-browser"
  | .data.plan.operations[0].terminate.identity.uid = "[LOCAL USER]"
  | .data.plan.operations[0].terminate.identity.pid = "[DEMO PID]"
  | .data.plan.operations[0].terminate.identity.startedAt = "[DEMO START TIME]"
  | .data.plan.affectedRunIDs = ["demo:orphanBrowser:[REDACTED]"]
  | .data.plan.id = "plan:[REDACTED]"
  | .data.plan.findingID = "finding:[REDACTED]"
  | .data.plan.snapshotID = "snapshot:[REDACTED]"' >"$OUTPUT"
unset raw
chmod 0600 "$OUTPUT"

# The daemon's preview token expires after 30 seconds. Keep this helper alive
# until the token is unusable, and never submit it to cleanup.confirm.
/bin/sleep 31
echo "read-only Demo preview captured, redacted, and expired"
