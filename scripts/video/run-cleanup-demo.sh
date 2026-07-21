#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 3 || "$1" != "--ack-authorized-demo-orphan-cleanup" ]]; then
  echo "usage: $0 --ack-authorized-demo-orphan-cleanup <finding-id> <output-directory>" >&2
  exit 64
fi

FINDING_ID="$2"
OUTPUT_DIRECTORY="$3"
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
[ ! -e "$OUTPUT_DIRECTORY" ] || {
  echo "refusing to reuse cleanup output directory" >&2
  exit 65
}

mkdir -p "$OUTPUT_DIRECTORY"
chmod 0700 "$OUTPUT_DIRECTORY"

preview_raw="$("$AGENTCTL" cleanup "$FINDING_ID" --dry-run --json)"
printf '%s' "$preview_raw" | /usr/bin/jq -e \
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
   and (.data.plan.operations[0].terminate.identity.startedAt | type) == "number"' \
  >/dev/null || {
    echo "dry-run plan escaped the authorized Demo Lab orphan scope" >&2
    exit 70
  }
token="$(printf '%s' "$preview_raw" | /usr/bin/jq -er '.data.confirmationToken')"
[[ -n "$token" ]] || {
  echo "dry-run returned no confirmation token" >&2
  exit 70
}

printf '%s\n' "$preview_raw" \
  | /usr/bin/jq '.data.confirmationToken = "[REDACTED]"' \
  >"$OUTPUT_DIRECTORY/preview-redacted.json"

confirm_raw="$("$AGENTCTL" cleanup "$FINDING_ID" --confirm "$token" --json)"
printf '%s' "$confirm_raw" | /usr/bin/jq -e \
  --arg findingID "$FINDING_ID" \
  '.command == "cleanup.confirm"
   and .data.findingID == $findingID
   and .data.outcome == "succeeded"
   and (.data.preconditionResults | length) == 0
   and (.data.operationResults | length) == 1
   and .data.operationResults[0].status == "completed"
   and (.data.postActionSnapshotID | type) == "string"' \
  >/dev/null || {
    echo "cleanup confirmation did not produce the expected successful receipt" >&2
    exit 71
  }
printf '%s\n' "$confirm_raw" \
  | /usr/bin/jq 'walk(if type == "object" and has("confirmationToken") then .confirmationToken = "[REDACTED]" else . end)' \
  >"$OUTPUT_DIRECTORY/confirm-redacted.json"

set +e
reuse_raw="$("$AGENTCTL" cleanup "$FINDING_ID" --confirm "$token" --json 2>&1)"
reuse_exit=$?
set -e
[[ "$reuse_exit" -eq 5 ]] || {
  echo "confirmation token reuse did not fail with stale_confirmation" >&2
  exit 72
}
/usr/bin/jq -n --argjson exitCode "$reuse_exit" \
  '{command:"cleanup.confirm", result:"stale_confirmation", exitCode:$exitCode}' \
  >"$OUTPUT_DIRECTORY/reuse-redacted.json"

chmod 0600 "$OUTPUT_DIRECTORY"/*.json
printf 'cleanup_demo=complete reuse_exit=%s\n' "$reuse_exit"
