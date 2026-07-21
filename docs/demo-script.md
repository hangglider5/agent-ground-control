# Three-minute demo script

## 0:00–0:20 — Problem and menu bar

“Agent UIs show tasks and logs well. They do not answer the machine-level question: what did all
my agents leave running?” Show the menu bar attention count and say: “See what your agents left
running.”

## 0:20–0:55 — Orphan browser detection

Select **Start simulated suite** in the no-account Demo Lab. Open the orphan browser Run and point to the real inert
process and its orphan Finding.

## 0:55–1:25 — Ownership evidence

Show the resource graph, verified process identity, parent relationship, evidence provenance, and
confidence. Emphasize that this is deterministic OS evidence, not generated prose.

## 1:25–1:50 — Dirty/Unknown cleanup refusal

Preview the dirty-worktree scenario: blocker present, no token, no mutation. Show the Adapter
timeout as Unknown/degraded, never a low-confidence Orphan.

## 1:50–2:20 — Preview, CLI parity, confirm, receipt

Put the UI plan beside `agentctl ... --dry-run --json`; point to identical IDs and operations.
Confirm once, show graceful termination and post-scan, then open the immutable receipt.

## 2:20–2:45 — Deterministic offline architecture

Show App/CLI → 0600 Unix socket → unprivileged daemon → native observers, identity-only
Adapters, graph/rules, SQLite, and the revalidation gate. State: no root, API key, runtime LLM, or
non-loopback traffic.

## 2:45–3:00 — Codex and GPT-5.6 contribution

“Codex and GPT-5.6 helped research, design, implement test-first, and independently review this
project. The shipped app remains a classical native tool: deterministic, offline, and small.”
