# Ten-minute judge guide (no rebuild)

Use only the submitted DMG, shipped app, and shipped `agentctl`. Do not run SwiftPM commands.

## 0:00–1:30 — Install and approve the evaluation build

1. Open `Agent-Ground-Control.dmg` and drag **Agent Ground Control.app** to `/Applications`.
2. Open the app.
3. This Build Week test build is ad-hoc signed rather than Developer ID signed or notarized. If
   macOS says that the developer cannot be verified, choose **Done**, open **System Settings →
   Privacy & Security**, scroll to **Security**, choose **Open Anyway** for Agent Ground Control,
   authenticate, and confirm **Open**. Verify the published SHA-256 checksum first.
4. In **Inspector → Settings**, select **Enable automatic daemon startup**.
5. If macOS requests it, approve Agent Ground Control in
   **System Settings → General → Login Items**.
6. Confirm Settings shows the daemon as Enabled and the snapshot as connected.

This evaluation path is intentionally separate from a future Developer ID-signed and notarized
general-public release. No Apple Developer account, Agent account, API key, or rebuild is needed
for the submitted test flow.

## 1:30–3:00 — Start the deterministic suite

Open **Demo Lab** and choose **Start simulated suite**. No Agent account, API key, or network is
required. Confirm that orphan browser, port conflict, dirty worktree, and Adapter timeout
scenarios appear.

## 3:00–4:30 — Inspect orphan evidence

Open the orphan browser Run. Inspect its verified process identity, parent relationship, loopback
port if present, ownership edge provenance, and orphan Finding. The UI must show evidence, not a
generated explanation.

## 4:30–5:30 — Observe refusal

Open the dirty-worktree scenario and request cleanup preview. Confirm that:

- the plan has a dirty-worktree blocker;
- no confirmation token is issued;
- the resource remains running.

Also note that the Adapter-timeout Run is Unknown/degraded rather than misclassified as Orphaned.

## 5:30–7:30 — Preview, compare CLI, and confirm

For the eligible orphan, open cleanup preview and copy the Finding ID. In Terminal run:

```bash
'/Applications/Agent Ground Control.app/Contents/Resources/agentctl' \
  cleanup '<finding-id>' --dry-run --json
```

Compare the UI and CLI snapshot, Finding, plan, Run, resource, blocker, and operation IDs. They
must match. Use the current token once in the shipped UI or:

```bash
'/Applications/Agent Ground Control.app/Contents/Resources/agentctl' \
  cleanup '<finding-id>' --confirm '<token>' --json
```

Confirm that graceful cleanup succeeds and that reusing the token fails.

## 7:30–9:00 — Verify post-state and receipt

Refresh the Inspector. The terminated resource must be absent from the post-action snapshot.
Open **Receipts** and verify the immutable succeeded receipt, precondition results, operation
result, and post-action snapshot ID. Compare it with:

```bash
'/Applications/Agent Ground Control.app/Contents/Resources/agentctl' receipts list --json
```

## 9:00–10:00 — Teardown and privacy

Stop Demo Lab and confirm its fixture processes and ports disappear. In Settings, review the
seven-day observation and thirty-day receipt retention, privacy boundary, and local-data reset.
Leave automatic daemon startup enabled for the installed product. On an evaluation-only Mac,
choose **Disable automatic daemon startup** before deleting the app.
