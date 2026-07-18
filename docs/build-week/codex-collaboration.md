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
  material changes return immediately to the two-second cadence. A five-minute packaged idle
  run measured agentd at 0.373667% average CPU and App + daemon at 99,303,424 bytes maximum RSS.
- **2026-07-18 — Privacy:** acceptance expanded to a real Demo workflow, socket
  preview/confirm/receipt, DB/WAL/SHM token audit, strict literal-loopback endpoint boundaries,
  continuous `lsof` sampling, and source-surface checks.
- **2026-07-18 — Review:** system-level `/Applications` + `SMAppService` UI smoke remained
  unverified after the UI automation could not attach; it stays explicitly unchecked.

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

**Session ID:** pending `/feedback`.
