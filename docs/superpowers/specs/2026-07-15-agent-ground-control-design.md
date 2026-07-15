# Agent Ground Control — Design Specification

- **Date:** 2026-07-15
- **Status:** Design complete; awaiting written-spec review
- **Primary Build Week category:** Developer Tools
- **Initial platform:** macOS 14 or later on Apple Silicon; Intel is outside the MVP support promise
- **Product shape:** Native menu bar application + CLI + unprivileged user daemon

## 1. Executive summary

Agent Ground Control is a macOS-first operations utility for people who run several local AI coding and automation agents. It answers a machine-level question that Codex, OpenClaw, and Hermes product interfaces do not try to answer together:

> What did my agents leave running on this Mac, which Run owns it, and what can I safely do about it?

The application discovers local Agent Runs, correlates them with processes, ports, services, browsers, MCP servers, and Git worktrees, then exposes deterministic findings such as an orphaned browser process or a cross-Agent port conflict. A menu bar popover provides a fast overview. A native inspector shows the evidence behind each ownership edge and classification. The `agentctl` CLI exposes the same data and action plans for terminal users and automation.

The runtime core is deliberately classical software. It requires no model API, API key, account, cloud service, or transcript ingestion. Rules are versioned and testable; identical observations produce identical findings. GPT-5.6 and Codex are used to design, implement, test, profile, and review the project, but they are not inserted into the operational decision path.

## 2. Product position

### 2.1 Primary users

The first users are macOS developers who are heavy users of two or more of:

- Codex;
- OpenClaw;
- Hermes Agent;
- local MCP servers, browser automation, preview servers, and Git worktrees created around those tools.

These users already know Activity Monitor, `ps`, `lsof`, `launchctl`, and Git. The product does not replace those tools. It removes the repeated forensic work needed to answer which Agent Run owns a resource and whether the resource is safe to stop.

### 2.2 Product promise

The first-use promise is:

> Open the menu bar and identify an Agent-owned runtime problem in under 30 seconds. Resolve it through a previewed, evidence-backed action without reconstructing ownership by hand.

### 2.3 Differentiation

Agent product interfaces own their own task, subagent, approval, and log views. Ground Control owns cross-product machine runtime truth.

It is not:

- a replacement UI for Codex, OpenClaw, or Hermes;
- a task or subagent dashboard;
- a transcript, prompt, response, or token-usage viewer;
- a generic process cleaner with AI branding;
- an LLM observability or evaluation platform;
- a remote fleet manager;
- an autonomous remediation agent.

The differentiator is the **Resource Ownership Graph**: a deterministic, provenance-bearing mapping from an Agent Run to the local resources it created or still owns.

## 3. Goals and non-goals

### 3.1 MVP goals

1. Discover local Codex, OpenClaw, and Hermes runtime identities when their supported local interfaces are available.
2. Fall back honestly to generic process, port, service, browser, and worktree evidence when an Agent-specific interface is absent.
3. Group resources under an `AgentRun` rather than presenting a flat process list.
4. Classify Runs as `Active`, `Idle`, `Unhealthy`, `Orphaned`, or `Unknown` using deterministic rules.
5. Detect orphaned process trees, stale services, cross-Agent port conflicts, ambiguous ownership, and dirty-worktree cleanup risk.
6. Provide a menu bar overview and a native inspector with evidence for every actionable finding.
7. Provide safe, preview-first cleanup and restart actions for same-user resources.
8. Expose the same snapshots, findings, action plans, and receipts through `agentctl` with stable JSON output.
9. Store only the local metadata needed for runtime attribution and action receipts.
10. Ship a deterministic Demo Lab so judges can exercise detection and cleanup without installing or signing into all three Agent products.

### 3.2 Non-goals

- Windows or Linux GUI clients.
- Cross-machine synchronization, cloud accounts, or fleet operations.
- Reading or rendering Agent conversation history.
- Reproducing Agent task or subagent controls.
- Resuming arbitrary Agent sessions.
- Killing processes owned by another macOS user.
- Root privileges, kernel extensions, system extensions, or packet interception.
- Automatically deleting worktrees, files, or repositories.
- Background auto-remediation.
- `SIGKILL` from the MVP UI or CLI.
- An App Store sandboxed release; the first distribution is a signed and notarized direct-download build.

## 4. Product principles

### 4.1 Machine truth, not conversation truth

Ground Control may read a minimum stable identity such as a thread ID, session ID, profile, gateway identity, lifecycle status, or health result. It does not ingest prompts, replies, tool outputs, reasoning, full logs, or message history.

### 4.2 Deterministic core

No model participates in resource attribution, health classification, conflict detection, cleanup planning, or execution. Every result records the rule version and the observations that produced it.

### 4.3 Unknown is a safety state

`Unknown` is not a low-confidence version of `Orphaned`. It means the system lacks sufficient evidence. Unknown resources are visible but never eligible for cleanup.

### 4.4 Preview and revalidate

Every mutating action begins with a fresh snapshot and produces an immutable Action Plan. Confirmation triggers a second identity and precondition check before execution.

### 4.5 Partial visibility is honest

macOS permissions and Agent availability may limit evidence. A failed Adapter degrades only its own capability and never fabricates ownership or blocks unrelated Runs.

### 4.6 Lean native utility

The product favors Swift, macOS-native frameworks, a local Unix socket, SQLite, and small independently testable modules over Electron, a local web server, cloud infrastructure, or a runtime model dependency.

## 5. Primary experience

### 5.1 Menu bar overview

The menu bar item displays a quiet status when no actionable finding exists and a small attention count when deterministic findings require review. The count does not represent token usage, task count, or every warning.

Opening the popover shows:

- discovered Agent Runs with state, memory, process count, and one high-value context field such as worktree or gateway;
- an attention section ordered by actionability and risk;
- the age of the current snapshot;
- an entry point to the Inspector.

The popover is for triage. It does not show transcripts, long logs, or full process trees.

### 5.2 Run Inspector

Selecting a Run opens the native Inspector with:

- Run identity, state, start time, working directory, and Adapter capability;
- CPU, memory, process count, ports, services, browser resources, and worktree state;
- a Resource Ownership Graph;
- the exact evidence and rule that produced each finding;
- action history and receipts;
- `Copy agentctl command` and `Preview cleanup` actions.

### 5.3 Preview and confirmation

The cleanup preview lists:

- the target finding and current Run state;
- every process, service, or port affected;
- the preferred control mechanism and fallback;
- blocking preconditions;
- what will not be changed;
- the one-time confirmation token and expiry time.

The user cannot confirm a stale preview. A changed PID identity, ownership edge, Run state, port owner, or worktree state invalidates the plan and requires a new preview.

### 5.4 Demo Lab

Demo Lab launches inert same-user helper processes that model:

- an Agent Run with a child browser;
- a browser that outlives its Run and re-parents to `launchd`;
- two Runs contending for a local port;
- a clean and a dirty Git worktree;
- an Adapter that times out.

Demo Lab is clearly labeled and visually separated from live machine state. It uses the same observers, graph builder, rules, planner, executor, and receipt store as real Runs. It does not inject precomputed findings into the UI.

## 6. System architecture

![Approved architecture](../../../assets/design/agent-ground-control/architecture-v2.png)

### 6.1 Process topology

The product contains three executables and shared Swift packages:

```text
Ground Control.app                 agentctl
  NSStatusItem + SwiftUI UI           CLI commands + JSON output
            \                         /
             versioned Unix-domain socket
                         |
                      agentd
       observation · adapters · graph · rules
       action planning · execution · SQLite
```

`agentd` is an unprivileged per-user LaunchAgent. It owns observation cadence, Agent Adapters, the current graph, persistence, action serialization, and receipts. The App and CLI are clients; they cannot bypass the daemon's safety gate.

The packaged application registers the user LaunchAgent through supported macOS service-management APIs. Development builds may launch the daemon directly. Neither mode requests administrator privileges.

### 6.2 Native UI boundary

- AppKit provides the menu bar item, popover behavior, application activation, and narrow window integration.
- SwiftUI provides the popover content, Inspector, cleanup preview, receipts, settings, and Demo Lab UI.
- UI state is a projection of versioned daemon snapshots. It does not independently infer ownership or actionability.

### 6.3 Shared package boundaries

| Module | Responsibility | Depends on |
| --- | --- | --- |
| `GroundControlModel` | Versioned domain types and wire schemas | Foundation only |
| `RuntimeObserver` | Process, port, service, browser, and worktree observations | macOS APIs, Git command adapter |
| `AgentAdapters` | Identity-only Codex, OpenClaw, Hermes capability probes | Model + local protocols |
| `OwnershipGraph` | Resource nodes, edges, provenance, conflict representation | Model |
| `RuleEngine` | Run states and Findings from graph snapshots | Model + graph |
| `ActionPlanner` | Immutable plans, blockers, TTL, confirmation tokens | Model + rules |
| `NativeExecutor` | Approved control API, `launchctl`, and `SIGTERM` actions | Model |
| `Persistence` | SQLite snapshots, findings, plans, receipts, migrations | Model + SQLite |
| `LocalProtocol` | Unix-socket request/response and event messages | Model |

No Adapter imports UI or executor code. The Rule Engine consumes graph snapshots rather than raw operating-system APIs. The App and CLI share generated or hand-maintained protocol types from `GroundControlModel`.

## 7. Observation and Adapter model

### 7.1 macOS runtime observations

The initial observer records, where same-user permissions allow:

- PID, parent PID, process start time, executable path, and working directory;
- CPU and resident memory;
- child-process relationships;
- listening TCP ports and owning process identity;
- user LaunchAgent labels and lifecycle state;
- browser process identity and parent relationships;
- Git repository and worktree root, plus clean/dirty state;
- observation timestamp and capability/error metadata.

The observer does not persist environment variables, full command lines, standard output, standard error, open-file contents, or network payloads. Command-line arguments may be inspected transiently only when a narrowly scoped Adapter requires a non-secret identity marker; they are never persisted verbatim.

### 7.2 Identity-only Adapters

Adapters enrich system observations; they do not replace them.

**Codex Adapter**

- Detects an already available local Codex app-server control surface.
- Uses thread and turn lifecycle identity/status only.
- Does not subscribe to or persist item deltas, messages, reasoning, command output, diffs, or token usage.
- If the control surface is absent or incompatible, reports `identityUnavailable` and falls back to process/worktree evidence.

**OpenClaw Adapter**

- Uses the documented gateway status/probe interface and macOS LaunchAgent labels.
- Recognizes the default `ai.openclaw.gateway` and named-profile `ai.openclaw.<profile>` labels.
- Uses official gateway restart/stop operations when available instead of composing lifecycle commands from process signals.
- Does not read channel conversations, Agent messages, secrets, or account configuration.

**Hermes Adapter**

- Uses an already running TUI gateway JSON-RPC or documented health/run surface when available.
- Reads active session identity and lifecycle status, not `session.history` or message events.
- Does not open or query the Hermes message-history database in the MVP.
- Falls back to process, port, browser, and worktree observations when no gateway is reachable.

Every Adapter has a strict deadline and independent circuit breaker. Adapter failure changes capability and confidence; it cannot crash a scan cycle.

## 8. Resource Ownership Graph

### 8.1 Domain objects

An `AgentRun` is the primary user-visible unit. It contains:

- stable local Run ID;
- Agent kind and Adapter capability;
- external thread/session/profile identity when available;
- lifecycle state and observed timestamps;
- working directory or workspace root;
- references to owned resources and Findings.

When an official external Run identity exists, the local Run ID is scoped to the Agent kind and that external ID. Generic Runs use the root process identity `(user ID, PID, process start time, executable identity)`. A PID without its start time is never a stable identity.

Resource node kinds are:

- `ProcessResource`;
- `PortResource`;
- `ServiceResource`;
- `BrowserResource`;
- `WorktreeResource`.

Initial edge kinds are `spawnedBy`, `ownedBy`, `listensOn`, `managedBy`, `usesWorktree`, and `identityMatches`.

### 8.2 Provenance and confidence

Every node and edge records:

- source observer or Adapter;
- observed time;
- evidence key;
- confidence tier: `verified`, `corroborated`, `heuristic`, or `unknown`;
- expiry policy.

An edge is `verified` only when an official Agent identity or stable operating-system identity supports it. `Corroborated` requires at least two independent non-contradictory observations. Cleanup requires verified target process identities and ownership edges that are verified or corroborated. A heuristic name match can make a resource visible but cannot authorize cleanup.

### 8.3 Run states

- `Active`: the Agent identity is live and at least one owned resource shows current activity.
- `Idle`: the Agent identity remains live but its resources are below the rule's activity threshold.
- `Unhealthy`: the Run is live but a required service is failing, a required port is conflicted, or a verified resource violates a health rule.
- `Orphaned`: the owning Run is confirmed ended or absent while a verified or corroborated resource remains.
- `Unknown`: identity or lifecycle evidence is insufficient or contradictory.

State thresholds are versioned configuration shipped with the application. User preferences may change presentation thresholds, but never weaken cleanup blockers.

### 8.4 MVP Findings

- `orphan_process_tree`;
- `orphan_browser`;
- `port_ownership_conflict`;
- `stale_agent_service`;
- `ownership_ambiguous`;
- `dirty_worktree_risk`.

Findings include severity, actionability, affected resources, rule version, evidence references, first/last observed time, and dismissal state. Dismissal hides a finding until material evidence changes; it does not alter the graph.

## 9. Data flow

1. `agentd` runs a lightweight system scan and independent Adapter probes.
2. Observations are normalized into versioned resource records.
3. The graph builder resolves process ancestry, Agent identity, services, ports, browsers, and worktrees.
4. The Rule Engine creates Run states and Findings from the immutable snapshot.
5. The daemon persists the latest snapshot summary, Finding lifecycle, and capability errors in one transaction.
6. App and CLI clients receive the new snapshot version over the local socket.
7. A cleanup request forces a fresh scan before the Action Planner evaluates eligibility.
8. The planner creates a short-lived immutable plan and a one-time confirmation token.
9. Confirmation forces precondition revalidation, then the executor performs the least invasive approved operation.
10. A post-action scan records the result and closes or updates the Finding.

Only one mutating Action Plan may execute at a time. Read-only scans continue, but any graph change touching the plan invalidates it.

## 10. Safety and execution

### 10.1 Action eligibility

A resource is ineligible for cleanup when any of these is true:

- its Run is `Active` or `Unknown`;
- ownership is heuristic, ambiguous, or shared;
- PID start time or executable identity changed after planning;
- the worktree is dirty;
- an affected path is outside the observed workspace boundary;
- the plan depends on a stale or failed capability;
- the plan or confirmation token expired;
- the user identity differs from the resource owner.

### 10.2 Action order

The executor uses the first applicable mechanism:

1. documented Agent control operation;
2. user LaunchAgent lifecycle operation through `launchctl`;
3. `SIGTERM` to a verified same-user process tree.

The MVP does not use `SIGKILL`, remove files, delete worktrees, or edit Agent configuration. A failed graceful action produces a receipt with next-step guidance and leaves the Finding open.

### 10.3 Action Plan, confirmation token, and Action Receipt

An Action Plan records:

- plan and snapshot IDs;
- target Finding and resource identities;
- proposed operations in order;
- preconditions and blockers;
- creation and expiry timestamps;
- a one-time confirmation token bound to that plan and client-visible snapshot.

The default plan TTL is 30 seconds. The confirmation token is single-use and is not itself a receipt. Every confirmation attempt, including a blocked or failed attempt, creates an immutable local Action Receipt containing the precondition and execution result.

## 11. CLI contract

Initial commands are:

```text
agentctl status [--json]
agentctl runs list [--json]
agentctl runs inspect <run-id> [--json]
agentctl findings list [--json]
agentctl cleanup <finding-id> --dry-run [--json]
agentctl cleanup <finding-id> --confirm <confirmation-token> [--json]
agentctl receipts list [--json]
agentctl demo start|stop|status [--json]
agentctl data reset --confirm [--json]
```

Human output is concise and terminal-friendly. JSON output contains a top-level schema version and stable IDs. New optional fields may be added within a schema version; renaming, removal, or semantic changes require a version increment.

The CLI exits nonzero for daemon unavailable, invalid input, plan blocked, stale confirmation, action failure, or protocol incompatibility. It distinguishes these conditions with machine-readable error codes.

## 12. Persistence, privacy, and local protocol

### 12.1 SQLite store

The daemon stores:

- current and recent Run/resource summaries;
- Finding lifecycle;
- Adapter capability and error state;
- Action Plans and receipts;
- schema and rule versions.

Rolling observation summaries are retained for seven days. Action Receipts are retained for thirty days. The MVP provides `Reset local data` in Settings and `agentctl data reset --confirm`; reset removes observation history and receipts, recreates an empty database, and leaves application binaries and Agent-owned resources untouched.

The store never contains prompts, replies, reasoning, message history, token usage, environment variables, secrets, file contents, stdout/stderr, or network payloads. Raw Adapter responses are parsed in memory, reduced to the identity schema, and neither persisted nor written to diagnostic logs.

### 12.2 Local protocol

App and CLI communicate with `agentd` over a per-user Unix-domain socket. The protocol provides versioned JSON request/response messages plus snapshot-change notifications. It does not open a TCP listening port.

The socket resides in a user-owned runtime directory with restrictive permissions. Mutating requests require the unexpired one-time confirmation token created for the same client-visible Action Plan; possession of the socket alone cannot bypass plan validation.

### 12.3 Optional Codex handoff

A stretch action may copy or send a user-reviewed, sanitized Finding snapshot to an already installed Codex client. The payload contains only the displayed resource graph and rule evidence. Ground Control grants no execution capability; any later Codex action remains governed by Codex's own sandbox and approval policy. The handoff is never automatic and is not required for core operation or eligibility.

## 13. Error handling and degradation

- **Adapter unavailable:** show generic evidence and `Identity unavailable`; do not infer an Agent session.
- **Adapter timeout or protocol drift:** open the Adapter circuit breaker, preserve other scan results, and show the supported/detected version.
- **Permission-limited observation:** mark the missing capability and affected edges; do not request broad access without explaining the exact benefit.
- **Daemon unavailable:** App and CLI enter read-only disconnected state and offer a user-initiated restart.
- **Stale UI snapshot:** display age, reject mutating actions, and request a fresh snapshot.
- **SQLite migration or integrity failure:** disable actions, preserve the database for diagnosis, and offer an explicit rebuild of transient state.
- **Action precondition changed:** invalidate the plan, perform no mutation, and show the changed evidence.
- **Partial execution:** stop subsequent operations, rescan immediately, and write a receipt describing completed and skipped steps.

Errors are local operational facts. The product does not ask a model to reinterpret or repair them automatically.

## 14. Testing strategy

### 14.1 Unit and contract tests

- Resource identity normalization and PID-reuse handling.
- Graph edge construction and expiry.
- Every Run-state and Finding rule.
- Action eligibility invariants.
- Confirmation-token TTL and single-use behavior, plus Action Receipt immutability.
- JSON protocol and CLI golden fixtures.
- SQLite migrations and retention.

### 14.2 Deterministic integration fixtures

The test helper spawns controlled process trees, binds loopback ports, creates temporary Git worktrees, changes parent lifecycles, and exposes fake Adapter endpoints. Required cases include:

- Run ends while browser survives;
- parent PID is reused by another executable;
- two Runs claim one port;
- ownership changes between preview and confirmation;
- worktree becomes dirty after preview;
- one Adapter hangs while others succeed;
- a shared or Unknown resource is presented for cleanup;
- graceful termination fails.

### 14.3 UI and CLI tests

- Menu bar attention count matches actionable Findings only.
- Selecting a Run reveals the same evidence IDs returned by the CLI.
- UI and CLI create byte-equivalent canonical Action Plans for one snapshot.
- Accessibility labels expose state without relying on color.
- Disconnected and stale states never leave mutating controls enabled.

### 14.4 Performance and privacy tests

Release acceptance targets on a representative Apple Silicon Mac are:

- idle `agentd` CPU below 0.5% over five minutes;
- App and daemon combined resident memory below 100 MB at idle;
- initial machine scan completes within two seconds on the Demo Lab fixture;
- a material process/port change appears within five seconds;
- menu bar popover becomes interactive within 200 ms of opening;
- direct-download package remains below 25 MB;
- no non-loopback outbound network connections during scan, classification, preview, or cleanup;
- no prohibited transcript or secret fields appear in SQLite, receipts, logs, or sanitized export.

Performance thresholds are release gates, not marketing claims, until measured on the shipping build.

## 15. MVP acceptance criteria

The MVP is complete when:

1. A signed development or release build runs on macOS 14 or later on Apple Silicon without root access.
2. Live detection shows Codex, OpenClaw, and Hermes at the capability level available on the machine, with explicit fallback states.
3. Demo Lab deterministically creates an orphan browser, a port conflict, a dirty-worktree block, and an Adapter timeout.
4. Menu bar, Inspector, and `agentctl --json` agree on Run state, Finding IDs, and evidence.
5. An eligible orphan cleanup completes through preview, confirmation, revalidation, graceful execution, post-scan, and receipt.
6. Active, Unknown, ambiguous, shared, PID-reused, and dirty-worktree resources are blocked before mutation.
7. No prompt, response, transcript, full Agent log, token record, environment variable, or secret is persisted.
8. Core operation succeeds with network access disabled and no model credentials configured.
9. The performance and privacy release gates pass on a recorded representative run.
10. Judge instructions include a downloadable build, supported macOS versions, Demo Lab steps, CLI examples, and no-rebuild testing instructions.

## 16. Delivery sequence

The implementation plan should preserve this vertical order:

1. Versioned domain model and local protocol.
2. Demo Lab process/port/worktree fixtures.
3. macOS Runtime Observer and snapshot CLI.
4. Resource Ownership Graph and deterministic rules.
5. Safety planner, receipts, and no-op executor fixtures.
6. Real graceful executor with blocking invariants.
7. `agentd`, SQLite, Unix socket, and `agentctl` parity.
8. Menu bar popover and Inspector.
9. Codex, OpenClaw, and Hermes identity-only Adapters.
10. Packaging, performance, privacy audit, demo, and submission material.

This order produces a useful generic runtime tool before Agent-specific enrichment and keeps destructive operations behind tested invariants.

## 17. Build Week strategy

The official rules permit native Developer Tools and require the demonstration and README to explain how Codex and GPT-5.6 contributed. The submission story is therefore explicit:

- Codex and GPT-5.6 are used throughout architecture research, Swift implementation, macOS API exploration, test-fixture generation, adversarial safety review, performance analysis, and release preparation.
- The repository preserves dated commits, the principal Codex Project thread ID, test evidence, and a concise decision log.
- The runtime's lack of an LLM API is an intentional engineering result, not an omission: an AI-built tool can remain deterministic, offline, inspectable, and small.
- The optional sanitized Codex handoff is a secondary convenience, not a dependency or substitute for the deterministic core.

The three-minute demo should show:

1. a real or Demo Lab Run leaving a browser and port behind;
2. the menu bar detecting the problem;
3. Inspector evidence and ownership graph;
4. a blocked dirty-worktree or Unknown cleanup;
5. a successful previewed cleanup with CLI parity and receipt;
6. a brief explanation of how Codex and GPT-5.6 built and verified the system.

## 18. Research basis

Primary references checked on 2026-07-15:

- [OpenAI Build Week official rules](https://openai.devpost.com/rules)
- [Codex app-server protocol](https://github.com/openai/codex/blob/main/codex-rs/app-server/README.md)
- [OpenClaw Gateway runbook](https://docs.openclaw.ai/gateway)
- [Hermes Agent programmatic integration](https://github.com/nousresearch/hermes-agent/blob/main/website/docs/developer-guide/programmatic-integration.md)

Product precedents for a lean, useful macOS-native utility include [Stats](https://github.com/exelban/stats), [MonitorControl](https://github.com/MonitorControl/MonitorControl), and [Ice](https://github.com/jordanbaird/Ice). Agent Ground Control borrows their focus on immediate local utility, clear ownership of a narrow job, and low-friction native access; it does not copy their feature sets.

## 19. Approved visual direction

![Approved menu bar and Inspector interaction](../../../assets/design/agent-ground-control/interaction-v1.png)

The approved interaction sequence is:

```text
Notice actionable finding in menu bar
                 ↓
Inspect Run ownership and rule evidence
                 ↓
Preview action and blocking preconditions
                 ↓
Confirm with short-lived one-time token
                 ↓
Revalidate, execute gracefully, rescan, record receipt
```
