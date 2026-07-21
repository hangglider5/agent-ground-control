# Agent Ground Control

> **See what your agents left running.**

![Agent Ground Control ownership graph](assets/submission/devpost-thumbnail.png)

Agent Ground Control is a macOS-first developer tool for people who run Codex, OpenClaw, and
Hermes Agent heavily. The native menu bar app and `agentctl` CLI attribute local processes,
loopback ports, LaunchAgents, browsers, and worktrees to agent Runs. They surface actionable
leftovers and conflicts without becoming another task, subagent, approval, or transcript UI.

The MVP supports **macOS 14 or later on Apple Silicon**. Intel is outside the support promise.
It requires no root access, account, API key, model API, kernel extension, system extension, or
non-loopback network access.

## Install the Build Week evaluation DMG

The submitted DMG is an **ad-hoc signed evaluation build**, not a Developer ID-signed or
notarized production release. It is the exact package exercised by the final release gate. The
packaged service lifecycle also passed an installed register/run/unregister qualification smoke;
a clean-install smoke on a Mac with no prior Background Task Management history remains a
production follow-up. Verify the DMG's SHA-256 against the checksum published with the GitHub
Release before opening it.

1. Download `Agent-Ground-Control.dmg` and `SHA256SUMS` from the
   [Build Week GitHub Release](https://github.com/hangglider5/agent-ground-control/releases/tag/v0.1.0-build-week),
   then open the DMG.
2. Drag **Agent Ground Control.app** to `/Applications`.
3. Open the app from `/Applications`.
4. If macOS says that the developer cannot be verified, choose **Done**, open **System Settings →
   Privacy & Security**, scroll to **Security**, and choose **Open Anyway** for Agent Ground
   Control. Authenticate and confirm **Open**. Only do this after verifying the release checksum.
   This is [Apple's documented override path](https://support.apple.com/guide/mac-help/mh40616/mac)
   for software from an unidentified developer.
5. Open **Inspector → Settings**, choose **Enable automatic daemon startup**, and approve Agent
   Ground Control under **System Settings → General → Login Items** if macOS requests approval.
6. Return to Settings and confirm that the daemon status is Enabled before starting Demo Lab.

When replacing an earlier build, if Settings shows Enabled but the daemon remains unavailable,
choose **Disable automatic daemon startup** and then enable it again. Apple recommends
unregistering and re-registering an `SMAppService` when its helper executable changes.

The evaluation build requires no Apple Developer account and is supplied for free hackathon
testing. A future general-public release should be Developer ID signed, notarized, stapled, and
Gatekeeper-verified; those production-distribution credentials are not claimed here.

The shipped CLI is available at either path:

```bash
'/Applications/Agent Ground Control.app/Contents/Resources/agentctl' status --json
dist/bin/agentctl status --json
```

## Uninstall the evaluation build

1. In **Demo Lab**, choose **Stop simulated suite** if it is running.
2. In **Inspector → Settings**, choose **Disable automatic daemon startup** and confirm that the
   LaunchAgent is not registered.
3. To remove stored snapshots, findings, plans, and receipts, use **Settings → Reset local data**
   before deleting the app. This reset does not stop or delete unrelated agent processes or files.
4. Quit Agent Ground Control and move `/Applications/Agent Ground Control.app` to Trash.

Do not delete the app while its LaunchAgent is still registered.

## Exact CLI grammar

`--json` is accepted only in the final position shown below. Cleanup always requires a dry-run
plan followed by its single-use confirmation token.

```text
agentctl status [--json]
agentctl runs list [--json]
agentctl runs inspect <run-id> [--json]
agentctl findings list [--json]
agentctl receipts list [--json]
agentctl cleanup <finding-id> --dry-run [--json]
agentctl cleanup <finding-id> --confirm <token> [--json]
agentctl demo start [--json]
agentctl demo stop [--json]
agentctl demo status [--json]
agentctl data reset --confirm [--json]
```

## Demo Lab

Demo Lab needs no Codex, OpenClaw, or Hermes account. In **Inspector → Demo Lab**, choose
**Start simulated suite**. It creates inert local resources for:

- an orphan browser;
- two Runs claiming one loopback port;
- an orphan whose dirty worktree blocks cleanup;
- an Adapter timeout that preserves native observations.

Stop Demo Lab from the same screen when finished. The judge workflow is
[docs/testing/judge-guide.md](docs/testing/judge-guide.md).

![Real Demo Lab orphan-browser evidence in the Inspector](artifacts/task-9/agent-ground-control-inspector-dark.png)

## Architecture and safety boundary

```text
Menu bar App ─┐
              ├─ versioned NDJSON over a 0600 Unix socket ─ agentd
agentctl ─────┘                                      │
                                                    ├─ native observation
                                                    ├─ identity-only Adapters
                                                    ├─ ownership graph + rules
                                                    ├─ SQLite summaries/receipts
                                                    └─ preview/revalidate/SIGTERM
```

The app and CLI are projections of the same daemon snapshot and canonical Action Plan. They
cannot bypass the daemon safety gate. `Unknown`, active, shared, ambiguous, heuristic,
PID-reused, stale-plan, and dirty-worktree cases cannot mutate anything. Eligible cleanup uses a
fresh plan, a 30-second single-use token, identity revalidation, graceful `SIGTERM`, a post-action
scan, and an immutable receipt. Cleanup actions never use `SIGKILL`, delete user files or
worktrees, or edit agent configuration.

## Privacy: deliberately no runtime LLM

At runtime, classification is deterministic because the relevant facts are operating-system
facts. Adding an LLM would add a key/account dependency, nondeterminism, latency, cost, and a new
path by which local metadata could leave the Mac without improving the cleanup safety proof.

The product stores observation summaries for seven days and action receipts for thirty days. It
does **not** persist prompts, replies, reasoning, message history, token usage, environment
variables, secrets, file contents, stdout/stderr, confirmation tokens, or raw Adapter payloads.
HTTP probes accept only literal `127.0.0.1` or `::1`, an explicit port, and `/health`; all other
hosts, schemes, paths, credentials, queries, fragments, redirects, and peer mismatches fail
closed. Settings includes an explicit local-data reset.

## Adapter capability fallbacks

- **Codex:** validates a same-user, non-symlink control socket. The pinned observer interface does
  not expose the required supported identity protocol, so Codex enrichment reports Unavailable
  instead of reading undocumented payloads; native process/port observation continues.
- **OpenClaw:** correlates same-user process identity and an allow-listed
  `openclaw gateway status --no-probe --json` command under a deadline. Missing, changed, timed
  out, or untrusted status degrades only OpenClaw enrichment.
- **Hermes Agent:** correlates a revalidated direct process with a literal-loopback `/health`
  endpoint. Missing health, identity change, timeout, or untrusted JSON degrades only Hermes
  enrichment.

No Adapter failure disables native observation or another Adapter.

## Build, test, and package

Use the full Xcode toolchain:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun swift-format lint --strict --recursive Package.swift Sources Tests
swift test -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors
scripts/package-app.sh --configuration release --output dist
scripts/make-dmg.sh --app 'dist/Agent Ground Control.app' --output dist
scripts/check.sh
```

`scripts/check.sh` is the deterministic release gate for formatting, warning-free tests/builds,
package layout/signatures/plists, privacy and execution/network surfaces, real Demo performance,
runtime loopback evidence, and the 25 MiB DMG ceiling. Notarization remains an explicit release
credential step in `scripts/notarize.sh`.

## Build Week collaboration

Codex and GPT-5.6 were used to research the three supported agent products, refine the safety
architecture, implement tasks test-first with subagents, run independent spec/code reviews, and
close integration and packaging defects. Runtime behavior remains native and deterministic; the
development model is not shipped in the app.

The approved sources of truth are the
[design](docs/superpowers/specs/2026-07-15-agent-ground-control-design.md) and
[implementation plan](docs/superpowers/plans/2026-07-15-agent-ground-control-mvp.md).
The dated collaboration record is
[docs/build-week/codex-collaboration.md](docs/build-week/codex-collaboration.md).

## License

Agent Ground Control is available under the [Apache License 2.0](LICENSE).
