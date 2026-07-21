# Codex collaboration record

## Dated decisions

- **2026-07-15 — Product:** chose a macOS-first menu bar app plus CLI for heavy Codex,
  OpenClaw, and Hermes users, with the promise “See what your agents left running.”
- **2026-07-15 — Boundary:** kept Agent product UIs responsible for tasks, subagents, approvals,
  and logs. Ground Control owns only local runtime attribution and control.
- **2026-07-15 — Architecture:** selected an unprivileged native daemon, versioned Unix socket,
  identity-only Adapters, deterministic ownership graph/rules, and SQLite summaries.
- **2026-07-15 — Safety:** required preview, 30-second single-use token, identity revalidation,
  graceful execution, post-scan, and immutable receipt; excluded `SIGKILL` and file deletion.
- **2026-07-16 — Implementation:** split the plan into independently reviewable, test-first tasks
  and used Codex subagents for implementation, spec review, code-quality review, and focused fixes.
- **2026-07-17 — Integration:** cumulative review found and closed LaunchAgent empty-argv startup,
  packaged browser-helper, and production retention wiring gaps.
- **2026-07-18 — Packaging:** hardened transactional app/DMG assembly, nested signing, exact
  layout, signal cleanup, and deterministic artifact replacement.
- **2026-07-18 — Performance:** a real cold popover layout exceeded 200 ms; the app now preloads
  the popover hierarchy and records click-to-`popoverDidShow` with Points of Interest. Stable
  scans use a deterministic material fingerprint to back off from two to four seconds while
  material changes return immediately to the two-second cadence. An intermediate five-minute
  run measured agentd at 0.373667% average CPU and App + daemon at 99,303,424 bytes maximum RSS.
- **2026-07-18 — Privacy:** acceptance expanded to a real Demo workflow, socket
  preview/confirm/receipt, DB/WAL/SHM token audit, strict literal-loopback endpoint boundaries,
  continuous `lsof` sampling, and source-surface checks.
- **2026-07-19 — System smoke:** the user exercised registration, verified Enabled, and then
  disabled automatic daemon startup from an installed pre-final package. The exact final package
  still needs the same clean-install smoke, so the distribution checklist remains unchecked.
- **2026-07-20 — Idle efficiency:** periodic scans skip redundant snapshot persistence, port
  discovery is scoped to observed candidate processes, stable process identities reuse resource
  IDs, and scan-local buffers/material snapshots are reused without heuristic process filtering.
- **2026-07-20 — Distribution modes:** an independent review found that the private packaging
  umask leaked into public artifacts. The packager now keeps its transaction private while
  emitting `0755` directories/executables and `0644` ordinary files; raw App and mounted-DMG
  modes are exact release-gate requirements.
- **2026-07-20 — Release qualification:** two fresh 300-sample, five-minute packaged runs passed
  against the then-current distribution candidate. `agentd` averaged 0.374333% and 0.385667% idle
  CPU; App + daemon peaked at 96,796,672 and 99,811,328 bytes RSS. Both DMGs were about 3.71 MB.
- **2026-07-20 — Packaged system smoke:** the qualification helper registered and ran from
  `/Applications`, exposed a private `0600` socket, and returned `connected: true` through the
  shipped CLI. An updated executable initially encountered a stale BTM/LWCR record; a deliberate
  unregister/re-register created a fresh record. The candidate package then repeated the full
  run/unregister proof with public distribution modes. Final unregister removed the job,
  process, and socket.
- **2026-07-21 — Final artifact:** fixed packaged Demo Lab sibling-executable discovery using the
  kernel-reported executable path, recorded and privacy-reviewed the 155.2-second demo, and passed
  the complete gate against the final DMG. Across 300 one-second samples, `agentd` averaged
  0.327000% idle CPU and App + daemon peaked at 95,895,552 bytes RSS. The 3,717,702-byte DMG has
  SHA-256 `f523cc657af49535b502fdfa5d52628bddfbe18e3ff26bcde02d96f70d80fe9c`.

## How Codex and GPT-5.6 contributed

Codex/GPT-5.6 helped research public agent behavior, create the design and implementation plan,
write tests before production changes, implement the native modules, run multiple independent
review waves, and produce release evidence. The app itself does not call an LLM or ship an API
key.

## Required `/feedback` Session ID

Do not copy a task UUID, thread URL, or invented value into the submission.

1. Open the Codex task in which the largest share of core functionality was implemented.
2. Run `/feedback` in that task.
3. Complete the feedback flow and wait for Codex to return the Session ID.
4. Copy the returned value verbatim into Devpost and mark the release-checklist item complete.
5. If `/feedback` returns no Session ID, keep the item unchecked and retry from the same task.

**Session ID:** `019f6025-e7d4-7861-9448-ee349acdfcfd`
