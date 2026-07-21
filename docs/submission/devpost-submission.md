# Devpost submission copy

This document is the submission-facing source of truth. Replace every bracketed placeholder
before publishing.

Editable Devpost draft: <https://devpost.com/software/agent-ground-control>

## Project title

Agent Ground Control

## Tagline (95 characters)

See what your coding agents left running—and clean it up safely from a native macOS app or CLI.

## Category

Developer Tools

## The problem

Heavy users of Codex, OpenClaw, Hermes Agent, and local automation accumulate more than chat
history. Agent runs can leave browsers, preview servers, port listeners, LaunchAgents, child
processes, and Git worktrees behind. Each agent UI can explain its own tasks, but none provides a
single machine-level answer to three questions: Which run owns this resource? Is it still needed?
Can I stop it without damaging shared work or a dirty worktree?

Today, answering those questions means reconstructing ownership by hand with Activity Monitor,
`ps`, `lsof`, `launchctl`, and Git. That is slow, error-prone, and particularly risky when several
agents are active at once.

## What it does

Agent Ground Control is a macOS-first menu bar app, inspector, CLI, and unprivileged per-user
daemon. It observes same-user local processes, loopback ports, LaunchAgents, browser helpers, and
Git worktrees, then correlates them into a deterministic Resource Ownership Graph organized by
agent run.

It surfaces evidence-backed findings such as:

- a browser process that outlived its run;
- two runs contending for the same loopback port;
- a stale local service;
- ambiguous or incomplete ownership evidence;
- a dirty worktree that must block cleanup.

The native app and `agentctl` CLI show the same snapshots, findings, plans, and receipts. Cleanup
is deliberately conservative: the daemon creates a preview, checks blockers, issues a 30-second
single-use confirmation token, revalidates process identity and ownership, sends graceful
`SIGTERM`, performs a post-action scan, and records an immutable receipt. Unknown, active,
shared, ambiguous, stale-plan, PID-reused, and dirty-worktree cases cannot mutate anything. The
product never uses `SIGKILL` and never deletes files or worktrees.

The included Demo Lab creates inert local scenarios so judges can exercise detection, refusal,
safe cleanup, UI/CLI parity, and receipts without installing or signing in to Codex, OpenClaw, or
Hermes.

## How we built it

The application is implemented as a lean native Swift system for macOS 14 or later on Apple
Silicon:

1. An unprivileged `agentd` observes macOS process identity, parent-child relationships,
   loopback listeners, user LaunchAgents, browsers, and Git worktrees.
2. Capability-limited Codex, OpenClaw, and Hermes adapters enrich identity when a supported,
   trusted local interface is available. Each adapter has a deadline and circuit breaker; its
   failure never disables native observation.
3. A provenance-bearing ownership graph feeds versioned deterministic rules.
4. The action planner creates immutable previews and blockers; the executor revalidates every
   identity before acting.
5. SQLite stores privacy-reduced snapshots, findings, plans, and receipts locally.
6. A SwiftUI/AppKit menu bar app and the `agentctl` CLI communicate with the daemon through
   versioned NDJSON over a user-private `0600` Unix-domain socket.

The package contains five small native executables and no Electron runtime, local web UI, cloud
backend, root helper, kernel extension, or system extension. A clean independent run completed
402 XCTest cases plus 66 Swift Testing cases with zero failures, including 22 package-layout
checks. The release gate also covers warning-free release builds, privacy/network surfaces, real
Demo Lab behavior, exact artifact modes, idle CPU/RSS, and the DMG size ceiling.

## How Codex and GPT-5.6 helped

Codex and GPT-5.6 were development collaborators rather than runtime dependencies. They helped
research the public behavior and supported local interfaces of the three agent products, compare
product directions, refine the safety architecture, divide the implementation into test-first
tasks, implement native modules, run independent spec and code-review passes, investigate
packaging and ServiceManagement failures, profile the daemon, and turn measured evidence into a
repeatable release gate.

The multi-agent workflow was especially useful for adversarial review: implementation agents,
spec reviewers, code-quality reviewers, performance auditors, and packaging reviewers worked
from the same explicit design and acceptance criteria. Findings were resolved and retested before
the final artifact was produced.

## Runtime AI and privacy clarification

Agent Ground Control intentionally calls no LLM at runtime. Resource attribution and cleanup
eligibility are operating-system facts, so deterministic versioned rules are safer, faster,
cheaper, inspectable, and reproducible. The shipped app requires no model API, API key, agent
account, cloud service, analytics service, or non-loopback network access.

It does not persist prompts, responses, reasoning, message history, token usage, environment
variables, secrets, file contents, stdout/stderr, confirmation tokens, or raw adapter payloads.
Observation summaries are retained for seven days and plans/receipts for thirty days, with an
explicit local-data reset.

## Challenges we ran into

### Proving ownership without reading conversations

The useful question is not merely which processes exist, but which run owns each process, port,
service, browser, or worktree. We had to combine process start identity, ancestry, loopback port
ownership, service state, workspace evidence, and narrowly scoped adapter identity while never
falling back to transcripts or generated guesses. This led to a first-class Unknown safety state:
insufficient evidence is visible, but never actionable.

### Making cleanup genuinely safe

A preview is not enough if the machine changes before confirmation. Plans therefore expire,
tokens are single-use, and confirmation performs fresh PID/start-time, ownership, port,
worktree, and run-state checks. Stale or changed evidence invalidates the action rather than
attempting a best guess.

### Shipping a real per-user daemon on macOS

`SMAppService`, Background Task Management records, app replacement, nested code signatures,
DMG permissions, and LaunchAgent lifecycle produced failures that unit tests alone could not
expose. One final-system test found a stale BTM/LWCR registration after the helper executable
changed; unregistering and registering the updated service fixed it. A separate review found a
private packaging `umask` leaking into public artifact modes. Both cases became documented,
repeatable checks.

### Staying lightweight while scanning real machine state

We profiled real packaged five-minute runs, eliminated redundant snapshot persistence, scoped
port discovery to observed candidate processes, and reused stable scan allocations. In the two
final measured runs, `agentd` averaged 0.374333% and 0.385667% CPU, combined app-plus-daemon peak
RSS was about 97–100 MB, and the DMG was about 3.71 MB.

## Accomplishments that we're proud of

- A working native menu bar app and CLI backed by one canonical daemon safety gate.
- Deterministic, provenance-bearing cross-agent resource attribution without ingesting agent
  conversations.
- Preview/revalidate/confirm/post-scan/receipt semantics that fail closed under ambiguity,
  PID reuse, worktree changes, and adapter failure.
- A no-account Demo Lab that exercises real observers, graph construction, rules, planning,
  execution, and persistence rather than injecting mock findings into the UI.
- A privacy boundary with no runtime LLM, cloud account, root access, analytics upload, or
  non-loopback traffic.
- Two complete final release-gate passes and a 3.71 MB evaluation DMG.

## What we learned

The most important lesson was that adding an LLM is not automatically the most responsible way
to build an AI-era developer tool. Codex and GPT-5.6 were powerful engineering collaborators,
while the shipped decision path remained classical native software because OS state benefits
from exact identities, explicit invariants, and reproducible results.

We also learned to treat Unknown as a product feature rather than a missing result; to design the
CLI and UI as equal projections of one safety authority; and to include installed-system smoke
tests, artifact permission checks, and long-running performance evidence in the definition of
done for a macOS utility.

## What's next

- Developer ID signing, notarization, stapling, and Gatekeeper verification for a normal public
  direct-download release.
- A clean-install smoke test on a Mac with no prior Background Task Management history.
- Broader hardware support and validation, including Intel only after it can be supported
  honestly.
- Carefully versioned adapter support as Codex, OpenClaw, and Hermes expose additional stable
  identity-only local interfaces.
- More evidence-backed findings and safe native control mechanisms, while preserving the rule
  that Unknown and shared resources are never automatically cleaned up.
- Community feedback on which abandoned local resources create the most friction in real
  multi-agent workflows.

## Built with

- Swift 6 and Swift Package Manager
- SwiftUI and AppKit
- macOS ServiceManagement (`SMAppService`)
- Unix-domain sockets and NDJSON
- SQLite
- macOS process, launchd, networking, and filesystem APIs
- XCTest and shell-based release gates
- Codex and GPT-5.6
- Git and GitHub

Suggested Devpost tags: `Swift`, `SwiftUI`, `AppKit`, `macOS`, `CLI`, `SQLite`, `Codex`,
`GPT-5.6`, `Developer Tools`, `Agent Tools`, `Privacy`, `Open Source`.

## Evaluation build and installation disclosure

The Build Week DMG contains an **ad-hoc-signed evaluation app**, not a Developer ID-signed or
Apple-notarized production release. It supports **macOS 14 or later on Apple Silicon**. Judges can
run the submitted DMG without rebuilding, but macOS may require an explicit confirmation in
**System Settings → Privacy & Security → Open Anyway** because the developer does not currently
have an Apple Developer Program subscription.

After opening the app from `/Applications`, select **Inspector → Settings → Enable automatic
daemon startup** and approve the Login Item if macOS asks. Demo Lab requires no agent account,
API key, model API, or internet connection. Full installation, Gatekeeper, demo, CLI, teardown,
and source-build instructions are provided in the repository.

## Submission links and required fields

- Public repository: <https://github.com/hangglider5/agent-ground-control>
- GitHub Release / evaluation DMG:
  <https://github.com/hangglider5/agent-ground-control/releases/tag/v0.1.0-build-week>
- Evaluation DMG SHA-256:
  `83d621ce867eb93faecb2632535ee3c79a7eda3e8fe7b6fe00c23823fdc14d0b`
- Demo video (public, under three minutes, with audio): publication pending the final real-screen
  recording and YouTube upload; add the public URL before submission.
- Installation and judge guide:
  <https://github.com/hangglider5/agent-ground-control/blob/main/docs/testing/judge-guide.md>
- Test and release evidence:
  <https://github.com/hangglider5/agent-ground-control/blob/main/docs/testing/release-checklist.md>
- Architecture image:
  <https://raw.githubusercontent.com/hangglider5/agent-ground-control/main/assets/design/agent-ground-control/architecture-v2.png>
- Codex collaboration record:
  <https://github.com/hangglider5/agent-ground-control/blob/main/docs/build-week/codex-collaboration.md>
- Codex `/feedback` Session ID: generate it from the primary implementation task and add it
  verbatim before submission.

Do not substitute a task UUID, thread URL, or invented value for the `/feedback` Session ID. Run
`/feedback` in the Codex task where the largest share of core functionality was implemented,
complete the flow, and paste the returned Session ID verbatim.

## Optional short descriptions

### 50-word project summary

Agent Ground Control is a macOS menu bar app and CLI that shows what Codex, OpenClaw, and Hermes
runs left running. It deterministically builds an evidence-backed resource ownership graph,
detects orphaned processes and port conflicts, blocks unsafe cleanup, and records confirmed
actions—without root
access, cloud services, or a runtime LLM.

### One-sentence technical summary

An unprivileged Swift daemon correlates native macOS observations and identity-only agent
adapters into a deterministic ownership graph, then serves one preview/revalidate/receipt safety
model to a SwiftUI/AppKit app and CLI over a private Unix socket.
