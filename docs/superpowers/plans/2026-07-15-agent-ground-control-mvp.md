# Agent Ground Control MVP Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a deterministic, offline macOS menu bar application and `agentctl` CLI that attribute local Agent resources to Runs, detect actionable leftovers and conflicts, and execute only previewed, revalidated, graceful cleanup actions.

**Architecture:** A SwiftPM workspace produces a native menu bar app, an unprivileged per-user `agentd` LaunchAgent, `agentctl`, and a deterministic fixture helper. `agentd` owns observation, identity-only Adapters, the Resource Ownership Graph, rules, SQLite, action planning, execution, and a versioned newline-delimited JSON protocol over a Unix-domain socket; the App and CLI are presentation clients that cannot bypass the daemon safety gate.

**Tech Stack:** Swift 6.3 language mode, SwiftPM, SwiftUI, narrow AppKit interop, ServiceManagement, Foundation, OSLog, CryptoKit, Darwin/POSIX sockets and signals, system SQLite3, XCTest, macOS 14+ on Apple Silicon. No third-party runtime packages.

## Global Constraints

- Support macOS 14 or later on Apple Silicon; Intel is outside the MVP support promise.
- Require no root privileges, kernel extension, system extension, App Sandbox entitlement, model API, API key, account, or non-loopback network access.
- Persist no prompts, replies, reasoning, message history, token usage, environment variables, secrets, file contents, stdout/stderr, or raw Adapter payloads.
- Keep Agent product UIs responsible for tasks, subagents, approvals, and logs; Ground Control owns only machine runtime attribution and control.
- Treat `Unknown` as ineligible for cleanup, never as a low-confidence `Orphaned` state.
- Require verified target process identities and verified or corroborated ownership edges before cleanup.
- Block cleanup for `Active`, `Unknown`, ambiguous, shared, PID-reused, stale-plan, and dirty-worktree cases.
- Every mutation requires a fresh Action Plan, a single-use confirmation token with a 30-second TTL, precondition revalidation, graceful execution, a post-action scan, and an immutable Action Receipt.
- Execute only documented Agent controls, user `launchctl` operations, or `SIGTERM`; never use `SIGKILL`, delete worktrees/files, edit Agent configuration, or auto-remediate in the background.
- Keep UI and CLI as projections of the same snapshot and canonical Action Plan; neither may implement its own rule or safety decision.
- Retain observation summaries for seven days and Action Receipts for thirty days; provide explicit local-data reset.
- Run all development commands on this machine with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` because `xcode-select` currently points at Command Line Tools.
- Use TDD for every behavior, run `swift-format`, and commit after every independently reviewable task.

---

## File and Responsibility Map

### Root and packaging

- `Package.swift` — SwiftPM products, module boundaries, macOS floor, and zero third-party dependencies.
- `.swift-format` — repository formatting contract.
- `Packaging/Info.plist` — LSUIElement app metadata and macOS 14 deployment floor.
- `Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist` — bundled user LaunchAgent using `BundleProgram`.
- `Packaging/AgentGroundControl.entitlements` — minimal hardened-runtime entitlements; no App Sandbox.
- `scripts/check.sh` — format lint, tests, release build, and privacy scans.
- `scripts/package-app.sh` — assemble and ad-hoc/developer-ID sign the `.app` and CLI artifact.
- `scripts/make-dmg.sh` — deterministic DMG creation.
- `scripts/notarize.sh` — opt-in notary submission using a named Keychain profile.
- `README.md` — install, support, privacy, architecture, Demo Lab, CLI, and Build Week collaboration record.

### Shared domain and support

- `Sources/GroundControlModel/Identifiers.swift` — typed stable IDs and PID-reuse-safe process identity.
- `Sources/GroundControlModel/Run.swift` — Agent kind, lifecycle, capability, and Run state.
- `Sources/GroundControlModel/Resource.swift` — process, port, service, browser, and worktree resources.
- `Sources/GroundControlModel/Graph.swift` — ownership edges, provenance, and confidence.
- `Sources/GroundControlModel/Finding.swift` — versioned deterministic Finding contract.
- `Sources/GroundControlModel/Snapshot.swift` — immutable daemon snapshot and summary.
- `Sources/GroundControlModel/Action.swift` — plans, blockers, operations, confirmation envelope, and receipts.
- `Sources/GroundControlModel/Wire.swift` — versioned local request/response/event protocol and error codes.
- `Sources/SystemSupport/Clock.swift` — production and test clocks.
- `Sources/SystemSupport/CommandRunner.swift` — argv-only same-user command execution with deadlines and bounded output.
- `Sources/SystemSupport/Paths.swift` — application-support, database, runtime, socket, and Demo Lab paths.
- `Sources/SystemSupport/RedactingLogger.swift` — privacy-safe OSLog facade.

### Observation, Demo Lab, graph, and rules

- `Sources/RuntimeObserver/Observation.swift` — normalized observation batch and observer protocols.
- `Sources/RuntimeObserver/ProcessObserver.swift` — native libproc process identity, parent, CPU, RSS, executable, cwd, and candidate discovery.
- `Sources/RuntimeObserver/PortObserver.swift` — loopback listening-port ownership from bounded `lsof` output.
- `Sources/RuntimeObserver/LaunchdObserver.swift` — same-user LaunchAgent state.
- `Sources/RuntimeObserver/WorktreeObserver.swift` — argv-only Git worktree and dirty-state inspection.
- `Sources/RuntimeObserver/RuntimeScanner.swift` — concurrent partial scan with capability errors.
- `Sources/DemoLab/DemoRegistry.swift` — explicit, local Demo identity registry.
- `Sources/DemoLab/DemoController.swift` — start, stop, and inspect deterministic scenarios.
- `Sources/AgentFixture/main.swift` — inert helper process, browser child, port listener, and parent-exit modes.
- `Sources/OwnershipGraph/GraphBuilder.swift` — Run/resource correlation and stable ownership edges.
- `Sources/OwnershipGraph/ResourceIdentity.swift` — stable resource IDs and edge-expiry helpers.
- `Sources/RuleEngine/RuleEngine.swift` — rule orchestration and state resolution.
- `Sources/RuleEngine/Rules/OrphanRules.swift` — orphan process/browser findings.
- `Sources/RuleEngine/Rules/PortConflictRule.swift` — cross-Run port ownership conflicts.
- `Sources/RuleEngine/Rules/ServiceRule.swift` — stale Agent service findings.
- `Sources/RuleEngine/Rules/OwnershipRule.swift` — ambiguous/shared ownership findings.
- `Sources/RuleEngine/Rules/WorktreeRiskRule.swift` — dirty-worktree cleanup blockers.

### Safety, execution, persistence, and protocol

- `Sources/ActionPlanner/ActionPlanner.swift` — plan creation and canonical ordering.
- `Sources/ActionPlanner/ActionValidator.swift` — planning and confirmation invariants.
- `Sources/ActionPlanner/ConfirmationVault.swift` — hashed, single-use, in-memory 30-second tokens.
- `Sources/NativeExecutor/NativeExecutor.swift` — serial, least-invasive operation execution.
- `Sources/NativeExecutor/AgentControlExecutor.swift` — allow-listed official Agent lifecycle commands.
- `Sources/NativeExecutor/LaunchctlExecutor.swift` — same-user LaunchAgent operations.
- `Sources/NativeExecutor/SignalExecutor.swift` — identity-rechecked `SIGTERM` only.
- `Sources/CSQLite/module.modulemap` and `Sources/CSQLite/shim.h` — system SQLite3 import.
- `Sources/Persistence/SQLiteDatabase.swift` — actor-isolated SQLite wrapper and transactions.
- `Sources/Persistence/Migrations.swift` — schema versioning.
- `Sources/Persistence/GroundControlStore.swift` — snapshot, Finding, plan metadata, receipt, retention, and reset APIs.
- `Sources/LocalProtocol/FrameCodec.swift` — bounded newline-delimited JSON framing.
- `Sources/LocalProtocol/UnixSocket.swift` — 0600 client/server socket transport in a 0700 runtime directory.
- `Sources/LocalProtocol/DaemonClient.swift` — typed request/response and event subscription.
- `Sources/LocalProtocol/DaemonServer.swift` — typed connection handling and protocol-version rejection.

### Daemon, CLI, Adapters, and native App

- `Sources/AgentDaemon/main.swift` — daemon bootstrap and signal shutdown.
- `Sources/AgentDaemonCore/AgentDaemonService.swift` — dependency composition and RPC dispatch.
- `Sources/AgentDaemonCore/ScanCoordinator.swift` — periodic scans, Adapter probes, graph/rules, and snapshot publication.
- `Sources/AgentDaemonCore/ActionCoordinator.swift` — preview, confirmation, execution, rescan, and receipt pipeline.
- `Sources/AgentCtl/main.swift` — CLI entry point.
- `Sources/AgentCtlCore/CommandParser.swift` — dependency-free command grammar.
- `Sources/AgentCtlCore/Renderer.swift` — concise terminal and stable JSON output.
- `Sources/AgentAdapters/AgentAdapter.swift` — identity-only Adapter contract and result reduction.
- `Sources/AgentAdapters/AdapterCircuitBreaker.swift` — independent deadline/failure state.
- `Sources/AgentAdapters/CodexAdapter.swift` — metadata-only Codex app-server control-socket client.
- `Sources/AgentAdapters/OpenClawAdapter.swift` — gateway status/probe and LaunchAgent labels.
- `Sources/AgentAdapters/HermesAdapter.swift` — discovered loopback health/run or TUI-gateway metadata.
- `Sources/GroundControlApp/GroundControlApp.swift` — app entry, scenes, and lifecycle.
- `Sources/GroundControlUI/AppModel.swift` — MainActor daemon projection and commands.
- `Sources/GroundControlUI/MenuBarController.swift` — NSStatusItem, attention count, and popover.
- `Sources/GroundControlUI/LaunchAgentManager.swift` — `SMAppService.agent(plistName:)` registration and status.
- `Sources/GroundControlUI/Views/PopoverView.swift` — Run and attention overview.
- `Sources/GroundControlUI/Views/InspectorView.swift` — Run facts, navigation, and evidence.
- `Sources/GroundControlUI/Views/ResourceGraphView.swift` — accessible resource-ownership projection.
- `Sources/GroundControlUI/Views/CleanupPreviewView.swift` — blockers, operations, token expiry, and confirmation.
- `Sources/GroundControlUI/Views/ReceiptsView.swift` — immutable local action history.
- `Sources/GroundControlUI/Views/SettingsView.swift` — daemon status, retention, reset, and privacy.
- `Sources/GroundControlUI/Views/DemoLabView.swift` — deterministic judge scenario controls.

### Tests and release evidence

- `Tests/GroundControlModelTests/*` — Codable, ID, and wire-schema contracts.
- `Tests/RuntimeObserverTests/*` — parser fixtures, timeouts, partial capability, and secret non-persistence.
- `Tests/OwnershipGraphTests/*` — identity correlation, confidence, PID reuse, and expiry.
- `Tests/RuleEngineTests/*` — every state and Finding rule.
- `Tests/ActionPlannerTests/*` — blockers, canonical plans, TTL, and single use.
- `Tests/NativeExecutorTests/*` — allow list, `SIGTERM` identity recheck, and partial execution.
- `Tests/PersistenceTests/*` — migrations, retention, reset, and prohibited-field audit.
- `Tests/LocalProtocolTests/*` — framing, permissions, versioning, concurrent read clients, and subscriptions.
- `Tests/AgentDaemonTests/*` — complete preview/confirm/rescan/receipt pipeline.
- `Tests/AgentCtlTests/*` — grammar, exit codes, JSON schema, and UI/CLI plan parity fixture.
- `Tests/AgentAdaptersTests/*` — metadata reduction, protocol drift, deadlines, and circuit breakers.
- `Tests/GroundControlAppTests/*` — AppModel state, stale gating, attention count, and accessibility copy.
- `Tests/IntegrationTests/DemoLabEndToEndTests.swift` — orphan, conflict, dirty, timeout, cleanup, and receipt loop.
- `Tests/IntegrationTests/PerformancePrivacyTests.swift` — scan latency, memory/CPU harness hooks, no external sockets, and artifact scans.

---

## Phase A — Deterministic Core and Demo Evidence

### Task 1: SwiftPM Workspace and Versioned Domain Contracts

**Files:**
- Create: `Package.swift`
- Create: `.swift-format`
- Create: `Sources/GroundControlModel/Identifiers.swift`
- Create: `Sources/GroundControlModel/Run.swift`
- Create: `Sources/GroundControlModel/Resource.swift`
- Create: `Sources/GroundControlModel/Graph.swift`
- Create: `Sources/GroundControlModel/Finding.swift`
- Create: `Sources/GroundControlModel/Snapshot.swift`
- Create: `Sources/GroundControlModel/Action.swift`
- Create: `Sources/GroundControlModel/Wire.swift`
- Test: `Tests/GroundControlModelTests/ModelRoundTripTests.swift`
- Test: `Tests/GroundControlModelTests/WireContractTests.swift`

**Interfaces:**
- Produces: `RunID`, `ResourceID`, `FindingID`, `SnapshotID`, `ActionPlanID`, `ActionReceiptID`, and `ProcessIdentity`.
- Produces: `AgentRun`, `Resource`, `OwnershipEdge`, `Finding`, `RuntimeSnapshot`, `ActionPlan`, `PlanEnvelope`, `ActionReceipt`.
- Produces: `WireRequest`, `WireResponse`, `WireEvent`, `WireErrorCode`, all with `protocolVersion == 1`.
- Consumes: nothing.

- [ ] **Step 1: Write failing model and wire round-trip tests**

Create `Tests/GroundControlModelTests/ModelRoundTripTests.swift`:

```swift
import XCTest
@testable import GroundControlModel

final class ModelRoundTripTests: XCTestCase {
    func testSnapshotRoundTripsWithoutTranscriptFields() throws {
        let process = ProcessResource(
            id: ResourceID("process:501:42:2026-07-15T07:00:00Z"),
            identity: ProcessIdentity(uid: 501, pid: 42, startedAt: Date(timeIntervalSince1970: 1_768_000_000.123_456), executablePath: "/usr/local/bin/codex"),
            parentPID: 1,
            commandName: "codex",
            cpuPercent: 1.5,
            residentBytes: 64_000_000,
            workingDirectory: "/Users/test/Project"
        )
        let run = AgentRun(
            id: RunID("codex:thr_123"),
            agentKind: .codex,
            externalID: "thr_123",
            displayName: "Codex · Project",
            state: .active,
            startedAt: process.identity.startedAt,
            lastObservedAt: process.identity.startedAt,
            workingDirectory: process.workingDirectory,
            resourceIDs: [process.id],
            findingIDs: [],
            capability: .available
        )
        let snapshot = RuntimeSnapshot(
            id: SnapshotID("snapshot_1"),
            observedAt: process.identity.startedAt,
            runs: [run],
            resources: [.process(process)],
            edges: [],
            findings: [],
            capabilityErrors: []
        )

        let data = try JSONEncoder.groundControl.encode(snapshot)
        let decoded = try JSONDecoder.groundControl.decode(RuntimeSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.runs[0].startedAt!.timeIntervalSince1970, 1_768_000_000.123_456, accuracy: 0.000_001)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("prompt"))
        XCTAssertFalse(json.contains("messageHistory"))
        XCTAssertFalse(json.contains("environment"))
    }

    func testPIDReuseChangesStableProcessIdentity() {
        let first = ProcessIdentity(uid: 501, pid: 42, startedAt: Date(timeIntervalSince1970: 10), executablePath: "/bin/a")
        let reused = ProcessIdentity(uid: 501, pid: 42, startedAt: Date(timeIntervalSince1970: 20), executablePath: "/bin/b")
        XCTAssertNotEqual(first.stableKey, reused.stableKey)
    }
}
```

Create `Tests/GroundControlModelTests/WireContractTests.swift`:

```swift
import XCTest
@testable import GroundControlModel

final class WireContractTests: XCTestCase {
    func testListRunsRequestHasStableVersionAndBody() throws {
        let request = WireRequest(requestID: "req_1", body: .listRuns)
        let data = try JSONEncoder.groundControl.encode(request)
        let decoded = try JSONDecoder.groundControl.decode(WireRequest.self, from: data)
        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertEqual(decoded.body, .listRuns)
    }

    func testProtocolMismatchIsMachineReadable() {
        let error = WireFailure(code: .protocolMismatch, message: "client=2 server=1", retryable: false)
        XCTAssertEqual(error.code.rawValue, "protocol_mismatch")
        XCTAssertFalse(error.retryable)
    }
}
```

- [ ] **Step 2: Run the focused tests and verify the package is missing**

Run:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GroundControlModelTests
```

Expected: FAIL because `Package.swift` and `GroundControlModel` do not exist.

- [ ] **Step 3: Create the package manifest and formatting contract**

Create the smallest buildable `Package.swift`. Later tasks add their targets in the same reviewable commit as their first source files, so no task leaves SwiftPM declarations pointing at empty directories:

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentGroundControl",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GroundControlModel", targets: ["GroundControlModel"]),
    ],
    targets: [
        .target(name: "GroundControlModel"),
        .testTarget(name: "GroundControlModelTests", dependencies: ["GroundControlModel"]),
    ],
    swiftLanguageModes: [.v6]
)
```

Create `.swift-format`:

```json
{
  "version": 1,
  "lineLength": 120,
  "indentation": { "spaces": 4 },
  "respectsExistingLineBreaks": true,
  "rules": { "OrderedImports": true, "UseLetInEveryBoundCaseVariable": true }
}
```

- [ ] **Step 4: Implement typed identifiers and process identity**

In `Identifiers.swift`, define each string ID as a separate `RawRepresentable`, `Codable`, `Hashable`, `Sendable` struct with `init(_:)`; do not use bare `String` across module boundaries. Define `ProcessIdentity` exactly as:

```swift
import Foundation

public struct ProcessIdentity: Codable, Hashable, Sendable {
    public let uid: UInt32
    public let pid: Int32
    public let startedAt: Date
    public let executablePath: String

    public init(uid: UInt32, pid: Int32, startedAt: Date, executablePath: String) {
        self.uid = uid
        self.pid = pid
        self.startedAt = startedAt
        self.executablePath = executablePath
    }

    public var startedAtMicroseconds: Int64 {
        Int64((startedAt.timeIntervalSince1970 * 1_000_000).rounded())
    }

    public var stableKey: String {
        "\(uid):\(pid):\(startedAtMicroseconds):\(executablePath)"
    }
}
```

The ID declarations all follow this complete shape, changing only the type name:

```swift
public struct RunID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}
```

Create the same declaration for `ResourceID`, `FindingID`, `SnapshotID`, `ActionPlanID`, and `ActionReceiptID` in the same file.

- [ ] **Step 5: Implement Run, Resource, graph, Finding, and Snapshot contracts**

Use closed enums with explicit raw values. The minimum declarations are:

```swift
public enum AgentKind: String, Codable, CaseIterable, Sendable { case codex, openClaw, hermes, generic, demo }
public enum RunState: String, Codable, CaseIterable, Sendable { case active, idle, unhealthy, orphaned, unknown }
public enum ConfidenceTier: Int, Codable, Comparable, Sendable {
    case unknown = 0, heuristic = 1, corroborated = 2, verified = 3
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
public enum AdapterCapability: Codable, Equatable, Sendable {
    case available
    case degraded(reason: String)
    case unavailable(reason: String)
}
```

Implement `Resource` as a Codable enum with cases `.process(ProcessResource)`, `.port(PortResource)`, `.service(ServiceResource)`, `.browser(BrowserResource)`, and `.worktree(WorktreeResource)`. Every payload has an `id`; add a computed `Resource.id` switch. Also add `Resource.portNumber: UInt16?`, returning the payload port for `.port` and `nil` for every other case. Use these payload fields:

```swift
public struct ProcessResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let identity: ProcessIdentity
    public let parentPID: Int32
    public let commandName: String
    public let cpuPercent: Double
    public let residentBytes: UInt64
    public let workingDirectory: String?
}

public struct PortResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let transport: String
    public let localAddress: String
    public let port: UInt16
    public let ownerProcessID: ResourceID
}

public struct ServiceResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let label: String
    public let status: String
    public let ownerPID: Int32?
}

public struct BrowserResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let processID: ResourceID
    public let family: String
    public let externalSessionID: String?
}

public struct WorktreeResource: Codable, Equatable, Sendable {
    public let id: ResourceID
    public let rootPath: String
    public let isDirty: Bool
}
```

Define the remaining model contracts with explicit public initializers:

```swift
public enum RunLifecycle: String, Codable, Sendable { case live, ended, unavailable }
public enum FindingSeverity: String, Codable, Sendable { case info, warning, critical }
public enum FindingActionability: String, Codable, Sendable { case eligible, blocked, informational }
public enum FindingKind: String, Codable, Sendable {
    case orphanProcessTree = "orphan_process_tree"
    case orphanBrowser = "orphan_browser"
    case portOwnershipConflict = "port_ownership_conflict"
    case staleAgentService = "stale_agent_service"
    case ownershipAmbiguous = "ownership_ambiguous"
    case dirtyWorktreeRisk = "dirty_worktree_risk"
}

public struct CapabilityError: Codable, Equatable, Sendable {
    public let capability: String
    public let code: String
    public let message: String
}

public struct EvidenceReference: Codable, Equatable, Sendable {
    public let source: String
    public let key: String
    public let confidence: ConfidenceTier
    public let observedAt: Date
}

public struct OwnershipEdge: Codable, Equatable, Sendable {
    public let runID: RunID
    public let resourceID: ResourceID
    public let kind: String
    public let confidence: ConfidenceTier
    public let evidence: [EvidenceReference]
}

public struct Finding: Codable, Equatable, Sendable, Identifiable {
    public let id: FindingID
    public let kind: FindingKind
    public let severity: FindingSeverity
    public let actionability: FindingActionability
    public let runIDs: [RunID]
    public let resourceIDs: [ResourceID]
    public let ruleVersion: String
    public let evidence: [EvidenceReference]
    public let firstObservedAt: Date
    public let lastObservedAt: Date
    public var dismissed: Bool
}
```

Complete the graph/snapshot contracts as:

```swift
public struct AgentRun: Codable, Equatable, Sendable, Identifiable {
    public let id: RunID
    public let agentKind: AgentKind
    public let externalID: String?
    public let displayName: String
    public var state: RunState
    public let startedAt: Date?
    public let lastObservedAt: Date
    public let workingDirectory: String?
    public let resourceIDs: [ResourceID]
    public let findingIDs: [FindingID]
    public let capability: AdapterCapability
}

public struct ResourceOwnershipGraph: Codable, Equatable, Sendable {
    public let runs: [AgentRun]
    public let resources: [Resource]
    public let edges: [OwnershipEdge]
}

public struct RuntimeSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public let schemaVersion: Int
    public let id: SnapshotID
    public let observedAt: Date
    public let runs: [AgentRun]
    public let resources: [Resource]
    public let edges: [OwnershipEdge]
    public let findings: [Finding]
    public let capabilityErrors: [CapabilityError]
}
```

Give each public struct in `GroundControlModel` an explicit public initializer with parameters in declaration order. `RuntimeSnapshot.init` sets `schemaVersion = Self.currentSchemaVersion` rather than accepting a caller-supplied version. Sort Run/resource/edge/Finding/ID arrays before constructing public snapshots.

Add deterministic date encoding helpers:

```swift
public extension JSONEncoder {
    static var groundControl: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public extension JSONDecoder {
    static var groundControl: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
```

Use epoch seconds rather than the Foundation ISO-8601 strategy so the libproc microsecond start timestamp survives persistence and wire round trips; human-facing renderers format dates separately.

- [ ] **Step 6: Implement Action and wire contracts**

Define these exact safety-facing enums in `Action.swift`:

```swift
public enum PlanBlockerCode: String, Codable, Sendable {
    case activeRun = "active_run"
    case unknownRun = "unknown_run"
    case ambiguousOwnership = "ambiguous_ownership"
    case sharedResource = "shared_resource"
    case dirtyWorktree = "dirty_worktree"
    case staleSnapshot = "stale_snapshot"
    case processIdentityChanged = "process_identity_changed"
    case capabilityUnavailable = "capability_unavailable"
    case tokenExpired = "token_expired"
}

public enum PlannedOperation: Codable, Equatable, Sendable {
    case agentControl(agent: AgentKind, action: String, profile: String?)
    case launchctl(label: String, action: String)
    case terminate(identity: ProcessIdentity)
}

public enum ActionOutcome: String, Codable, Sendable { case blocked, succeeded, failed, partiallySucceeded }

public struct PlanBlocker: Codable, Equatable, Sendable {
    public let code: PlanBlockerCode
    public let message: String
    public let evidence: [EvidenceReference]
}

public struct OperationResult: Codable, Equatable, Sendable {
    public let operation: PlannedOperation
    public let succeeded: Bool
    public let errorCode: String?
}
```

`ActionPlan` stores `id`, `snapshotID`, `findingID`, `createdAt`, `expiresAt`, ordered `operations`, ordered `blockers`, and sorted `affectedResourceIDs`, but never stores the raw confirmation token. `PlanEnvelope` stores `plan` plus optional `confirmationToken`. `ActionReceipt` stores `id`, `planID`, `findingID`, `createdAt`, `outcome`, `preconditionResults`, `operationResults`, and optional `postActionSnapshotID`, never the token.

In `Wire.swift`, use these closed bodies; do not encode untyped `[String: Any]`:

```swift
public enum DemoCommand: String, Codable, Sendable { case start, stop, status }
public enum RequestBody: Codable, Equatable, Sendable {
    case status
    case listRuns
    case inspectRun(RunID)
    case listFindings
    case dismissFinding(FindingID)
    case planCleanup(FindingID)
    case confirmCleanup(findingID: FindingID, confirmationToken: String)
    case listReceipts(limit: Int)
    case demo(DemoCommand)
    case resetLocalData
    case subscribe
}

public struct DaemonStatus: Codable, Equatable, Sendable {
    public let connected: Bool
    public let snapshotID: SnapshotID?
    public let observedAt: Date?
    public let readOnlyReason: String?
    public static let empty = DaemonStatus(connected: true, snapshotID: nil, observedAt: nil, readOnlyReason: nil)
}

public enum ResponseBody: Codable, Equatable, Sendable {
    case status(DaemonStatus)
    case runs([AgentRun])
    case run(AgentRun?)
    case findings([Finding])
    case findingDismissed(FindingID)
    case plan(PlanEnvelope)
    case receipt(ActionReceipt)
    case receipts([ActionReceipt])
    case demoStatus(String)
    case resetAcknowledged
    case subscribed
}

public enum WireEvent: Codable, Equatable, Sendable {
    case snapshotChanged(SnapshotID)
    case daemonStatusChanged(DaemonStatus)
    case receiptCreated(ActionReceiptID)
}
```

`WireRequest` and `WireResponse` store `protocolVersion = 1`, request ID, and body or failure. `WireFailure` conforms to `Error`, `Codable`, `Equatable`, and `Sendable`, and stores `code`, `message`, and `retryable`. Include `WireErrorCode` raw values `daemon_unavailable`, `invalid_input`, `plan_blocked`, `stale_confirmation`, `action_failed`, `protocol_mismatch`, and `internal_error`.

- [ ] **Step 7: Run model tests, format, and commit**

Run:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Package.swift Sources/GroundControlModel Tests/GroundControlModelTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GroundControlModelTests
```

Expected: all model and wire tests PASS.

Commit:

```bash
git add Package.swift .swift-format Sources/GroundControlModel Tests/GroundControlModelTests
git commit -m "feat: define Ground Control domain contracts"
```

### Task 2: System Support, Runtime Observation, and Inert Demo Fixture

**Files:**
- Modify: `Package.swift`
- Create: `Sources/SystemSupport/Clock.swift`
- Create: `Sources/SystemSupport/CommandRunner.swift`
- Create: `Sources/SystemSupport/Paths.swift`
- Create: `Sources/SystemSupport/RedactingLogger.swift`
- Create: `Sources/RuntimeObserver/Observation.swift`
- Create: `Sources/RuntimeObserver/ProcessObserver.swift`
- Create: `Sources/RuntimeObserver/PortObserver.swift`
- Create: `Sources/RuntimeObserver/LaunchdObserver.swift`
- Create: `Sources/RuntimeObserver/WorktreeObserver.swift`
- Create: `Sources/RuntimeObserver/RuntimeScanner.swift`
- Create: `Sources/DemoLab/DemoRegistry.swift`
- Create: `Sources/DemoLab/DemoController.swift`
- Create: `Sources/AgentFixture/main.swift`
- Test: `Tests/RuntimeObserverTests/CommandRunnerTests.swift`
- Test: `Tests/RuntimeObserverTests/ProcessObserverTests.swift`
- Test: `Tests/RuntimeObserverTests/PortParserTests.swift`
- Test: `Tests/RuntimeObserverTests/PartialScanTests.swift`

**Interfaces:**
- Consumes: `ProcessIdentity`, `Resource`, `AgentKind`, `ConfidenceTier`, and `EvidenceReference` from Task 1.
- Produces: `Clock`, `CommandRunning`, `CommandRequest`, `CommandResult`, `GroundControlPaths`.
- Produces: `ObservationBatch`, `ProcessObservation`, `PortObservation`, `ServiceObservation`, `WorktreeObservation`, `AgentIdentityObservation`, and `RuntimeScanning.scan() async -> ObservationBatch`.
- Produces: `DemoController.start(_:)`, `stop()`, and `status()` plus `agent-fixture` modes used by integration tests.

- [ ] **Step 1: Write failing parser, timeout, and partial-scan tests**

Create a `FakeCommandRunner` in `Tests/RuntimeObserverTests/TestDoubles.swift` that keys results by executable plus arguments. Add exact parser cases:

```swift
func testProcessObserverUsesMicrosecondStartTimeAndNeverReadsArguments() async throws {
    let reader = FakeLibProcReader(records: [
        .init(uid: 501, pid: 42, parentPID: 1, startSeconds: 1_768_000_000, startMicroseconds: 123_456, executablePath: "/usr/local/bin/codex", commandName: "codex", residentBytes: 65_536, userNanos: 10, systemNanos: 4, workingDirectory: "/Users/test/Project")
    ])
    let rows = try await ProcessObserver(reader: reader).scan()
    XCTAssertEqual(rows[0].identity.startedAt.timeIntervalSince1970, 1_768_000_000.123_456, accuracy: 0.000_001)
    XCTAssertEqual(rows[0].identity.pid, 42)
    XCTAssertEqual(rows[0].commandName, "codex")
    XCTAssertEqual(reader.requestedFields, [.bsdInfo, .taskInfo, .executablePath, .workingDirectory])
}

func testPortParserReadsOnlyListeningTCPRows() throws {
    let output = "p42\ncnode\nn127.0.0.1:5173\np50\nchelper\nn*:9222\n"
    let rows = try PortObserver.parseLsof(output, processIDs: [42: ResourceID("p42"), 50: ResourceID("p50")])
    XCTAssertEqual(rows.map(\.port), [5173, 9222])
}

func testScannerReturnsProcessesWhenPortObserverTimesOut() async throws {
    let scanner = RuntimeScanner(processes: FakeProcessObserver.oneCodex, ports: FailingPortObserver.timeout, launchd: FakeLaunchdObserver.empty, worktrees: FakeWorktreeObserver.empty)
    let batch = await scanner.scan()
    XCTAssertEqual(batch.processes.count, 1)
    XCTAssertTrue(batch.capabilityErrors.contains { $0.capability == "ports" })
}
```

- [ ] **Step 2: Run focused tests and verify missing support modules**

Run:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter RuntimeObserverTests
```

Expected: FAIL because `SystemSupport` and `RuntimeObserver` implementations are absent.

- [ ] **Step 3: Implement bounded argv-only command execution and paths**

First add these exact entries to `Package.swift`:

```swift
// products
.library(name: "SystemSupport", targets: ["SystemSupport"]),
.library(name: "RuntimeObserver", targets: ["RuntimeObserver"]),
.library(name: "DemoLab", targets: ["DemoLab"]),
.executable(name: "agent-fixture", targets: ["AgentFixture"]),

// targets
.target(name: "SystemSupport", dependencies: ["GroundControlModel"]),
.target(name: "RuntimeObserver", dependencies: ["GroundControlModel", "SystemSupport"]),
.target(name: "DemoLab", dependencies: ["GroundControlModel", "SystemSupport"]),
.executableTarget(name: "AgentFixture", dependencies: ["DemoLab", "SystemSupport"]),
.testTarget(name: "RuntimeObserverTests", dependencies: ["RuntimeObserver", "SystemSupport", "GroundControlModel"]),
```

Implement `CommandRunning` as:

```swift
public struct CommandRequest: Sendable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let timeout: Duration
    public let maximumOutputBytes: Int
}

public struct CommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
}

public protocol CommandRunning: Sendable {
    func run(_ request: CommandRequest) async throws -> CommandResult
}
```

`CommandRunner` must use `Process.executableURL` and `Process.arguments`, never `/bin/sh -c`; set `LC_ALL=C`; read stdout/stderr concurrently; terminate on timeout; cap each stream at `maximumOutputBytes`; and never log arguments or output. Add `CommandRunnerError.timedOut`, `.outputLimitExceeded`, and `.nonZeroExit(Int32)`.

`Clock` is the shared deterministic time boundary:

```swift
public protocol Clock: Sendable {
    var now: Date { get }
    func sleep(for duration: Duration) async throws
}
```

`SystemClock` delegates to `Date()` and `ContinuousClock`; `TestClock` stores controllable wall time, resumes sleepers when `advance(by:)` crosses their deadline, and never sleeps a real test thread.

`GroundControlPaths.live()` returns:

```text
~/Library/Application Support/AgentGroundControl/ground-control.sqlite3
$TMPDIR/agent-ground-control-<uid>/agentd.sock
~/Library/Application Support/AgentGroundControl/demo/registry.json
```

Create the runtime directory with mode `0700`; reject a socket path whose UTF-8 length is greater than or equal to `MemoryLayout<sockaddr_un>.size - 2`.

- [ ] **Step 4: Implement normalized observation contracts and native process observation**

`Observation.swift` defines observer protocols and this immutable aggregate:

```swift
public struct ProcessObservation: Sendable, Equatable {
    public let identity: ProcessIdentity
    public let resourceID: ResourceID
    public let parentPID: Int32
    public let commandName: String
    public let cpuPercent: Double
    public let residentBytes: UInt64
    public let workingDirectory: String?
}

public struct PortObservation: Sendable, Equatable {
    public let transport: String
    public let localAddress: String
    public let port: UInt16
    public let ownerProcessID: ResourceID
}

public struct ServiceObservation: Sendable, Equatable {
    public let label: String
    public let status: String
    public let ownerPID: Int32?
}

public struct WorktreeObservation: Sendable, Equatable {
    public let rootPath: String
    public let isDirty: Bool
    public let sourceProcessIDs: [ResourceID]
}

public struct AgentIdentityObservation: Codable, Sendable, Equatable {
    public let agentKind: AgentKind
    public let externalID: String
    public let displayName: String
    public let lifecycle: RunLifecycle
    public let rootProcessIdentity: ProcessIdentity?
    public let workingDirectory: String?
    public let evidence: [EvidenceReference]
}

public struct ObservationBatch: Sendable, Equatable {
    public let observedAt: Date
    public let processes: [ProcessObservation]
    public let ports: [PortObservation]
    public let services: [ServiceObservation]
    public let worktrees: [WorktreeObservation]
    public let identities: [AgentIdentityObservation]
    public let capabilityErrors: [CapabilityError]
}
```

Define the injectable native process boundary so tests do not depend on the live process table:

```swift
public struct LibProcRecord: Sendable, Equatable {
    public let identity: ProcessIdentity
    public let parentPID: Int32
    public let commandName: String
    public let residentBytes: UInt64
    public let userSystemNanoseconds: UInt64
    public let workingDirectory: String?
}

public protocol LibProcReading: Sendable {
    func readAll() throws -> [LibProcRecord]
}
```

`DarwinLibProcReader` uses `proc_listallpids`, then `proc_pidinfo` with `PROC_PIDTBSDINFO`, `PROC_PIDTASKINFO`, and `PROC_PIDVNODEPATHINFO`, plus `proc_pidpath`. Construct start time from `pbi_start_tvsec` and `pbi_start_tvusec`, parent from `pbi_ppid`, UID from `pbi_uid`, RSS from `pti_resident_size`, CPU time from the task-info user/system counters, command name from `pbi_comm`, executable from `proc_pidpath`, and cwd from `pvi_cdir.vip_path`.

Never request process argv or environment. Treat `ESRCH` between list and detail reads as normal process exit. Treat permission failures as per-process omissions and a capability count, not a global failure. Compute CPU percent from the delta of user+system nanoseconds across scans divided by elapsed wall time; the first observation reports `0`. Create `ResourceID("process:" + SHA256(ProcessIdentity.stableKey))` using CryptoKit.

`PortObserver` executes:

```text
/usr/sbin/lsof -nP -iTCP -sTCP:LISTEN -Fpcn
```

with a two-second deadline and a 2 MiB output cap. Keep only rows whose PID exists in the process observation map. Parse bracketed IPv6, wildcard, and loopback endpoints without DNS resolution.

- [ ] **Step 5: Implement same-user LaunchAgent and worktree observation**

`LaunchdObserver` inspects `launchctl print gui/<uid>` with a one-second deadline and extracts only labels matching:

```text
ai.openclaw.gateway
ai.openclaw.<profile>
io.github.hangglider5.agent-ground-control.agentd
```

`WorktreeObserver` receives candidate working directories and runs only argv forms:

```text
/usr/bin/git -C <cwd> rev-parse --show-toplevel
/usr/bin/git -C <root> status --porcelain=v2 -z --untracked-files=normal
```

Deduplicate roots, mark nonzero/non-repository results as unavailable rather than dirty, and set `isDirty` only when porcelain output is nonempty.

- [ ] **Step 6: Implement partial concurrent scanning**

`RuntimeScanner.scan()` captures one `observedAt`, runs process discovery first, then ports, launchd, and candidate worktrees concurrently. Each observer returns `Result`; failures append a `CapabilityError` and contribute an empty partial result. A scan fails globally only when process discovery fails, because all graph identities depend on stable process identity.

Candidate processes are exact executable basenames or known child families: `codex`, `openclaw`, `hermes`, `node`, `python`, `chromium`, `chrome`, `agent-browser`, and `agent-fixture`. Do not match arbitrary command-line substrings.

- [ ] **Step 7: Implement the Demo registry and inert helper executable**

Define scenario IDs `orphanBrowser`, `portConflict`, `dirtyWorktree`, and `adapterTimeout`. `DemoRegistry` is a Codable file containing only demo Run IDs, fixture process identities, ports, worktree paths, and intended lifecycle; it contains no fake Findings.

`agent-fixture` supports:

```text
agent-fixture root --run-id <id> --registry <path> --child-port <port> [--exit-after <seconds>]
agent-fixture browser --run-id <id> --registry <path> --listen <port>
agent-fixture listener --run-id <id> --registry <path> --listen <port> [--reuse-port]
```

Use `NWListener` bound only to `127.0.0.1`, write the actual PID and process start time to the registry, and handle `SIGTERM` by cancelling listeners and exiting zero. `--reuse-port` sets `NWParameters.allowLocalEndpointReuse = true`; `DemoController` starts both sides of the `portConflict` scenario with that flag on one port allocated from a temporary port-zero listener. In `root --exit-after`, leave the browser child alive so macOS reparents it naturally. `DemoController.stop()` sends `SIGTERM` only to identities still matching the registry and removes only the temporary Demo directory it created.

- [ ] **Step 8: Run tests and a manual fixture smoke test**

Run:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter RuntimeObserverTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product agent-fixture
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer .build/debug/agent-fixture listener --run-id demo-smoke --registry /tmp/agc-demo-smoke.json --listen 49321
```

In a second shell, verify `lsof -nP -iTCP:49321 -sTCP:LISTEN` shows `agent-fixture`, then send `SIGTERM` and verify the port closes. Expected: parser/partial-scan tests PASS; fixture exits zero; no non-loopback socket opens.

- [ ] **Step 9: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/SystemSupport Sources/RuntimeObserver Sources/DemoLab Sources/AgentFixture Tests/RuntimeObserverTests
git add Package.swift Sources/SystemSupport Sources/RuntimeObserver Sources/DemoLab Sources/AgentFixture Tests/RuntimeObserverTests
git commit -m "feat: observe local runtime and provide demo fixtures"
```

### Task 3: Resource Ownership Graph and Deterministic Findings

**Files:**
- Modify: `Package.swift`
- Create: `Sources/OwnershipGraph/ResourceIdentity.swift`
- Create: `Sources/OwnershipGraph/GraphBuilder.swift`
- Create: `Sources/RuleEngine/RuleEngine.swift`
- Create: `Sources/RuleEngine/Rules/OrphanRules.swift`
- Create: `Sources/RuleEngine/Rules/PortConflictRule.swift`
- Create: `Sources/RuleEngine/Rules/ServiceRule.swift`
- Create: `Sources/RuleEngine/Rules/OwnershipRule.swift`
- Create: `Sources/RuleEngine/Rules/WorktreeRiskRule.swift`
- Test: `Tests/OwnershipGraphTests/GraphBuilderTests.swift`
- Test: `Tests/OwnershipGraphTests/PIDReuseTests.swift`
- Test: `Tests/RuleEngineTests/RunStateTests.swift`
- Test: `Tests/RuleEngineTests/FindingRuleTests.swift`

**Interfaces:**
- Consumes: `ObservationBatch` and `AgentIdentityObservation` from Task 2; all domain contracts from Task 1.
- Produces: `GraphBuilding.build(batch:previous:) -> ResourceOwnershipGraph`.
- Produces: `RuleEvaluating.evaluate(graph:previousFindings:now:) -> RuleEvaluation` containing Run states and Findings.
- Produces: deterministic Finding IDs from `ruleVersion + kind + sorted run/resource IDs`.

- [ ] **Step 1: Write failing ownership and rule tests**

Create fixtures using fixed dates and IDs. The required assertions are:

```swift
func testOfficialIdentityAndProcessAncestryCreateVerifiedOwnership() throws {
    let batch = ObservationFixtures.codexWithBrowser
    let graph = try GraphBuilder().build(batch: batch, previous: nil)
    let browser = try XCTUnwrap(graph.resources.first { $0.id == ResourceID("browser_1") })
    let edge = try XCTUnwrap(graph.edges.first { $0.resourceID == browser.id })
    XCTAssertEqual(edge.runID, RunID("codex:thr_123"))
    XCTAssertEqual(edge.confidence, .verified)
    XCTAssertEqual(edge.evidence.map(\.source), ["codex", "process_parent"])
}

func testSamePIDWithDifferentStartTimeDoesNotInheritOwnership() throws {
    let previous = GraphFixtures.process(pid: 42, startedAt: 10, run: "codex:old")
    let batch = ObservationFixtures.process(pid: 42, startedAt: 20, executable: "/bin/new")
    let graph = try GraphBuilder().build(batch: batch, previous: previous)
    XCTAssertFalse(graph.edges.contains { $0.runID == RunID("codex:old") })
}

func testEndedRunWithSurvivingCorroboratedBrowserIsOrphaned() throws {
    let graph = GraphFixtures.endedHermesWithBrowser
    let result = RuleEngine.default.evaluate(graph: graph, previousFindings: [], now: Fixtures.now)
    XCTAssertEqual(result.runStates[RunID("hermes:H-18")], .orphaned)
    XCTAssertEqual(result.findings.map(\.kind), [.orphanBrowser])
}

func testTwoRunsListeningOnSamePortCreateOneStableConflict() throws {
    let result = RuleEngine.default.evaluate(graph: GraphFixtures.portConflict, previousFindings: [], now: Fixtures.now)
    let finding = try XCTUnwrap(result.findings.first)
    XCTAssertEqual(finding.kind, .portOwnershipConflict)
    XCTAssertEqual(finding.runIDs, [RunID("codex:A"), RunID("hermes:B")])
    XCTAssertEqual(finding.resourceIDs, [ResourceID("port:tcp:127.0.0.1:3000")])
}

func testUnknownIdentityNeverBecomesOrphanedFromNameMatch() throws {
    let result = RuleEngine.default.evaluate(graph: GraphFixtures.heuristicChrome, previousFindings: [], now: Fixtures.now)
    XCTAssertEqual(result.runStates.values.first, .unknown)
    XCTAssertFalse(result.findings.contains { $0.actionability == .eligible })
}
```

- [ ] **Step 2: Run the focused tests and verify missing graph/rule modules**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter OwnershipGraphTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter RuleEngineTests
```

Expected: FAIL because `GraphBuilder` and `RuleEngine` do not exist.

- [ ] **Step 3: Implement stable IDs and graph construction**

Add these package entries in the same commit:

```swift
// products
.library(name: "OwnershipGraph", targets: ["OwnershipGraph"]),
.library(name: "RuleEngine", targets: ["RuleEngine"]),

// targets
.target(name: "OwnershipGraph", dependencies: ["GroundControlModel", "RuntimeObserver"]),
.target(name: "RuleEngine", dependencies: ["GroundControlModel", "OwnershipGraph"]),
.testTarget(name: "OwnershipGraphTests", dependencies: ["OwnershipGraph", "RuntimeObserver", "GroundControlModel"]),
.testTarget(name: "RuleEngineTests", dependencies: ["RuleEngine", "OwnershipGraph", "GroundControlModel"]),
```

`ResourceIdentity.swift` provides SHA-256 IDs with exact prefixes:

```swift
process:<sha256(uid|pid|start|executable)>
port:<transport>:<normalized-address>:<port>
service:<label>
browser:<process-resource-id>
worktree:<sha256(standardized-root-path)>
```

`GraphBuilder` must:

1. create one process node per stable `ProcessIdentity`;
2. attach ports by exact owner process ID;
3. attach browser nodes only for known browser executable families;
4. attach worktrees by standardized path containment, choosing the longest matching root;
5. create a Run from an official identity using `<agent-kind>:<external-id>`;
6. create a generic Run from the root candidate process stable key only when no official identity exists;
7. walk parent links only while every `(pid,start,executable)` identity remains present;
8. merge evidence in stable source/key order;
9. mark identity/OS-supported edges `verified`, two independent non-contradictory weak sources `corroborated`, one name/path match `heuristic`, and contradictions `unknown`;
10. never carry an edge across snapshots when the resource identity changes.

`ResourceOwnershipGraph` is immutable and sorts Runs, resources, and edges by ID before exposure so UI, CLI, and tests receive canonical order.

- [ ] **Step 4: Implement versioned rule protocol and Run-state resolution**

Define:

```swift
public protocol FindingRule: Sendable {
    var version: String { get }
    func evaluate(graph: ResourceOwnershipGraph, now: Date) -> [Finding]
}

public struct RuleEvaluation: Sendable, Equatable {
    public let runStates: [RunID: RunState]
    public let findings: [Finding]
}
```

Use these deterministic state priorities:

```text
Unknown evidence contradiction or missing lifecycle -> Unknown
Live Run with failed required service or port conflict -> Unhealthy
Confirmed ended Run with surviving corroborated/verified resource -> Orphaned
Live Run above CPU 0.5% or with an active port/service -> Active
Otherwise live Run -> Idle
```

The CPU threshold affects presentation only. It must never appear in cleanup eligibility.

- [ ] **Step 5: Implement the six MVP Finding kinds**

Implement rules with exact versions:

```text
orphan-process/v1
orphan-browser/v1
port-conflict/v1
stale-service/v1
ownership-ambiguous/v1
dirty-worktree-risk/v1
```

Each rule emits evidence references, first/last observed times, severity, and actionability. `RuleEngine` preserves `firstObservedAt` and dismissal only when the deterministic Finding ID matches a previous Finding; materially changed resource IDs produce a new Finding. `dirtyWorktreeRisk` is a safety Finding attached to cleanup candidates and is never itself executable.

Finding IDs use:

```swift
FindingID("finding:" + sha256("\(rule.version)|\(kind.rawValue)|\(sortedRunIDs)|\(sortedResourceIDs)"))
```

- [ ] **Step 6: Run all graph/rule tests and verify deterministic replay**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter OwnershipGraphTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter RuleEngineTests
for run in {1..20}; do
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter FindingRuleTests/testTwoRunsListeningOnSamePortCreateOneStableConflict || exit 1
done
```

Expected: all tests PASS and all 20 repetitions produce the same Finding ID and ordering.

- [ ] **Step 7: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/OwnershipGraph Sources/RuleEngine Tests/OwnershipGraphTests Tests/RuleEngineTests
git add Package.swift Sources/OwnershipGraph Sources/RuleEngine Tests/OwnershipGraphTests Tests/RuleEngineTests
git commit -m "feat: build ownership graph and deterministic findings"
```

### Task 4: Safety Planner, Single-Use Confirmation, and Graceful Executor

**Files:**
- Modify: `Package.swift`
- Create: `Sources/ActionPlanner/ActionPlanner.swift`
- Create: `Sources/ActionPlanner/ActionValidator.swift`
- Create: `Sources/ActionPlanner/ConfirmationVault.swift`
- Create: `Sources/NativeExecutor/NativeExecutor.swift`
- Create: `Sources/NativeExecutor/AgentControlExecutor.swift`
- Create: `Sources/NativeExecutor/LaunchctlExecutor.swift`
- Create: `Sources/NativeExecutor/SignalExecutor.swift`
- Test: `Tests/ActionPlannerTests/PlanningTests.swift`
- Test: `Tests/ActionPlannerTests/ConfirmationVaultTests.swift`
- Test: `Tests/ActionPlannerTests/RevalidationTests.swift`
- Test: `Tests/NativeExecutorTests/ExecutorTests.swift`

**Interfaces:**
- Consumes: canonical `RuntimeSnapshot`, graph confidence, Run states, Findings, and `Clock`.
- Produces: `ActionPlanning.plan(findingID:snapshot:) async -> PlanEnvelope`.
- Produces: `ConfirmationVault.issue(planID:expiresAt:) -> String` and `consume(token:planID:now:) -> Bool`.
- Produces: `ActionValidating.revalidate(plan:against:now:) -> [PlanBlocker]`.
- Produces: `OperationExecuting.execute(_:) async -> OperationResult` with no `SIGKILL` path.

- [ ] **Step 1: Write failing invariant and token tests**

Create one table-driven test over blockers and focused tests for token behavior:

```swift
func testPlannerBlocksEveryApprovedInvariant() async throws {
    let cases: [(RuntimeSnapshot, PlanBlockerCode)] = [
        (.fixture(runState: .active), .activeRun),
        (.fixture(runState: .unknown), .unknownRun),
        (.fixture(edgeConfidence: .heuristic), .ambiguousOwnership),
        (.fixture(sharedResource: true), .sharedResource),
        (.fixture(dirtyWorktree: true), .dirtyWorktree),
        (.fixture(snapshotAge: .seconds(6)), .staleSnapshot),
        (.fixture(capability: .unavailable(reason: "observer denied")), .capabilityUnavailable),
    ]
    for (snapshot, expected) in cases {
        let envelope = await ActionPlanner.test.plan(findingID: snapshot.findings[0].id, snapshot: snapshot)
        XCTAssertTrue(envelope.plan.blockers.contains { $0.code == expected })
        XCTAssertNil(envelope.confirmationToken)
    }
}

func testEligibleOrphanGetsThirtySecondSingleUseToken() async throws {
    let clock = TestClock(now: Date(timeIntervalSince1970: 100))
    let vault = ConfirmationVault(clock: clock, randomBytes: { Data(repeating: 7, count: 32) })
    let token = await vault.issue(planID: ActionPlanID("plan_1"), expiresAt: Date(timeIntervalSince1970: 130))
    XCTAssertTrue(await vault.consume(token: token, planID: ActionPlanID("plan_1"), now: clock.now))
    XCTAssertFalse(await vault.consume(token: token, planID: ActionPlanID("plan_1"), now: clock.now))
}

func testExpiredTokenCannotBeConsumed() async throws {
    let clock = TestClock(now: Date(timeIntervalSince1970: 100))
    let vault = ConfirmationVault(clock: clock, randomBytes: { Data(repeating: 9, count: 32) })
    let token = await vault.issue(planID: ActionPlanID("plan_2"), expiresAt: Date(timeIntervalSince1970: 130))
    XCTAssertFalse(await vault.consume(token: token, planID: ActionPlanID("plan_2"), now: Date(timeIntervalSince1970: 131)))
}

func testRevalidationRejectsPIDReuseAfterPreview() async throws {
    let plan = PlanFixtures.terminate(pid: 42, startedAt: 10)
    let changed = SnapshotFixtures.samePID(startedAt: 20, executable: "/bin/other")
    let blockers = ActionValidator().revalidate(plan: plan, against: changed, now: Fixtures.now)
    XCTAssertEqual(blockers.map(\.code), [.processIdentityChanged])
}
```

- [ ] **Step 2: Run tests and verify missing planner/executor**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter ActionPlannerTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter NativeExecutorTests
```

Expected: FAIL because safety modules do not exist.

- [ ] **Step 3: Implement canonical planning and blockers**

Add these package entries in the same commit:

```swift
// products
.library(name: "ActionPlanner", targets: ["ActionPlanner"]),
.library(name: "NativeExecutor", targets: ["NativeExecutor"]),

// targets
.target(name: "ActionPlanner", dependencies: ["GroundControlModel", "OwnershipGraph", "RuleEngine", "SystemSupport"]),
.target(name: "NativeExecutor", dependencies: ["GroundControlModel", "ActionPlanner", "SystemSupport"]),
.testTarget(name: "ActionPlannerTests", dependencies: ["ActionPlanner", "GroundControlModel", "SystemSupport"]),
.testTarget(name: "NativeExecutorTests", dependencies: ["NativeExecutor", "ActionPlanner", "GroundControlModel", "SystemSupport"]),
```

`ActionPlanner` accepts only Findings with actionability `.eligible`. It sorts affected resources by operation class and stable resource ID, then emits:

```text
documented Agent control
launchctl user operation
SIGTERM leaf processes before parents
```

It must never synthesize an arbitrary executable/argv operation. Official Agent operations are closed enum cases. For every affected resource, call `ActionValidator.planningBlockers`; if any blocker exists, return the plan with no token. An eligible plan uses `expiresAt = clock.now + 30 seconds` and a token from `ConfirmationVault`.

Canonical plan equality is byte equality of `JSONEncoder.groundControl.encode(plan)`; add a test showing two planners receive the same snapshot and emit identical bytes.

Derive `ActionPlanID` from SHA-256 of snapshot ID, Finding ID, sorted affected resource IDs, operations, blockers, and rule versions. With the same injected `Clock.now` and snapshot, plan bytes are identical; confirmation tokens remain independently random and are excluded from plan bytes.

- [ ] **Step 4: Implement token hashing and consumption**

`ConfirmationVault` is an actor. Generate 32 random bytes with `SecRandomCopyBytes`, encode with base64url, return the raw token once, and store only:

```swift
private struct Record: Sendable {
    let planID: ActionPlanID
    let digest: SHA256.Digest
    let expiresAt: Date
}
```

Compare digests with `timingSafeCompare`, remove the record before returning success, and purge expired records on every issue/consume call. Never persist or log raw tokens or token digests.

- [ ] **Step 5: Implement confirmation-time revalidation**

`ActionValidator.revalidate` must compare the plan against the new snapshot and return blockers in this stable order:

```text
stale_snapshot
token_expired
active_run
unknown_run
ambiguous_ownership
shared_resource
dirty_worktree
process_identity_changed
capability_unavailable
```

Revalidation compares full `ProcessIdentity`, Run state, edge confidence, owner set, affected port owner, service label/status, and worktree dirty state. Any missing planned resource is `process_identity_changed`, not success.

- [ ] **Step 6: Implement allow-listed graceful execution**

`OperationExecuting` is:

```swift
public protocol OperationExecuting: Sendable {
    func execute(_ operation: PlannedOperation) async -> OperationResult
}

public protocol ProcessIdentityReading: Sendable {
    func identity(for pid: Int32) async throws -> ProcessIdentity?
}
```

Implement only:

- OpenClaw `gateway restart` or `gateway stop` with an optional validated profile, using the discovered executable path and `CommandRunner`;
- `launchctl kickstart -k gui/<uid>/<label>` and `launchctl bootout gui/<uid>/<label>` for labels already present in the plan;
- `kill(identity.pid, SIGTERM)` after re-reading the process start time and executable from a `ProcessIdentityReading` dependency.

Reject every other Agent/action/label combination with `.notAllowListed`. `NativeExecutor` executes serially, stops on the first failure, and returns ordered operation results so the Action Receipt can distinguish `failed` from `partiallySucceeded`.

- [ ] **Step 7: Run safety and executor tests**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter ActionPlannerTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter NativeExecutorTests
```

Expected: all tests PASS; fake command runner records no shell invocation; no test or source file contains `SIGKILL` outside the explicit prohibition assertion.

- [ ] **Step 8: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/ActionPlanner Sources/NativeExecutor Tests/ActionPlannerTests Tests/NativeExecutorTests
git add Package.swift Sources/ActionPlanner Sources/NativeExecutor Tests/ActionPlannerTests Tests/NativeExecutorTests
git commit -m "feat: add preview-first graceful action safety"
```

## Phase B — Persistence, Local Service, CLI, and Closed Loop

### Task 5: SQLite Store, Retention, Privacy Audit, and Reset

**Files:**
- Modify: `Package.swift`
- Create: `Sources/CSQLite/module.modulemap`
- Create: `Sources/CSQLite/shim.h`
- Create: `Sources/Persistence/SQLiteDatabase.swift`
- Create: `Sources/Persistence/Migrations.swift`
- Create: `Sources/Persistence/GroundControlStore.swift`
- Test: `Tests/PersistenceTests/MigrationTests.swift`
- Test: `Tests/PersistenceTests/StoreTests.swift`
- Test: `Tests/PersistenceTests/RetentionTests.swift`
- Test: `Tests/PersistenceTests/PrivacyAuditTests.swift`

**Interfaces:**
- Consumes: `RuntimeSnapshot`, `Finding`, `ActionPlan`, `ActionReceipt`, `GroundControlPaths`, and `Clock`.
- Produces: `GroundControlStoring` with `saveSnapshot`, `latestSnapshot`, `savePlanMetadata`, `saveReceipt`, `listReceipts`, `applyRetention`, and `resetLocalData`.
- Produces: migration version `1`; all public methods are actor-isolated and transactional.

- [ ] **Step 1: Write failing persistence, retention, and prohibited-field tests**

Required tests:

```swift
func testLatestSnapshotRoundTripsCanonicalJSON() async throws {
    let store = try GroundControlStore.temporary()
    try await store.saveSnapshot(SnapshotFixtures.eligibleOrphan)
    XCTAssertEqual(try await store.latestSnapshot(), SnapshotFixtures.eligibleOrphan)
}

func testRetentionDeletesSevenDaySnapshotsAndThirtyDayReceipts() async throws {
    let clock = TestClock(now: Date(timeIntervalSince1970: 4_000_000))
    let store = try GroundControlStore.temporary(clock: clock)
    try await store.seed(snapshotAt: clock.now.addingTimeInterval(-8 * 86_400), receiptAt: clock.now.addingTimeInterval(-31 * 86_400))
    try await store.applyRetention()
    XCTAssertEqual(try await store.snapshotCount(), 0)
    XCTAssertEqual(try await store.receiptCount(), 0)
}

func testDatabaseNeverContainsProhibitedPayloadKeys() async throws {
    let store = try GroundControlStore.temporary()
    try await store.saveSnapshot(SnapshotFixtures.eligibleOrphan)
    try await store.checkpointForTesting()
    let text = try store.persistedSQLiteURLs()
        .filter { FileManager.default.fileExists(atPath: $0.path) }
        .map { try String(decoding: Data(contentsOf: $0), as: UTF8.self) }
        .joined(separator: "\n")
        .lowercased()
    for forbidden in ["prompt", "reasoning", "tokenusage", "messagehistory", "api_key", "environment"] {
        XCTAssertFalse(text.contains(forbidden), forbidden)
    }
}

func testResetRecreatesEmptyDatabaseWithoutTouchingDemoResources() async throws {
    let store = try GroundControlStore.temporary()
    try await store.saveSnapshot(SnapshotFixtures.eligibleOrphan)
    try await store.resetLocalData()
    XCTAssertNil(try await store.latestSnapshot())
    XCTAssertEqual(try await store.listReceipts(limit: 100), [])
}
```

- [ ] **Step 2: Run persistence tests and verify missing SQLite module**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter PersistenceTests
```

Expected: FAIL because `CSQLite` and `GroundControlStore` are absent.

- [ ] **Step 3: Add the system SQLite module and actor wrapper**

Add these package entries in the same commit:

```swift
// products
.library(name: "Persistence", targets: ["Persistence"]),

// targets
.systemLibrary(name: "CSQLite"),
.target(name: "Persistence", dependencies: ["GroundControlModel", "SystemSupport", "CSQLite"]),
.testTarget(name: "PersistenceTests", dependencies: ["Persistence", "GroundControlModel", "SystemSupport"]),
```

Create `Sources/CSQLite/shim.h`:

```c
#include <sqlite3.h>
```

Create `Sources/CSQLite/module.modulemap`:

```text
module CSQLite [system] {
  header "shim.h"
  link "sqlite3"
  export *
}
```

`SQLiteDatabase` opens with `SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX`, enables `PRAGMA journal_mode=WAL`, `PRAGMA foreign_keys=ON`, and `PRAGMA busy_timeout=1000`, and wraps `BEGIN IMMEDIATE` / `COMMIT` / `ROLLBACK`. Bind all values; never interpolate paths, IDs, or JSON into SQL.

On startup, run `PRAGMA quick_check`. A result other than `ok` throws `PersistenceError.integrityFailed` and leaves the original database, WAL, and SHM files untouched for diagnosis. Automatic startup never deletes or rebuilds a corrupt database.

- [ ] **Step 4: Implement migration v1**

Migration v1 creates:

```sql
CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE snapshots (
  id TEXT PRIMARY KEY,
  observed_at REAL NOT NULL,
  payload BLOB NOT NULL
);
CREATE INDEX snapshots_observed_at ON snapshots(observed_at);
CREATE TABLE plan_metadata (
  id TEXT PRIMARY KEY,
  snapshot_id TEXT NOT NULL,
  finding_id TEXT NOT NULL,
  created_at REAL NOT NULL,
  expires_at REAL NOT NULL,
  payload BLOB NOT NULL
);
CREATE TABLE action_receipts (
  id TEXT PRIMARY KEY,
  created_at REAL NOT NULL,
  payload BLOB NOT NULL
);
CREATE INDEX receipts_created_at ON action_receipts(created_at);
```

Store `schema_version=1` in metadata. Migrations are transactional and refuse a database with a newer version using `PersistenceError.unsupportedSchema`.

- [ ] **Step 5: Implement canonical JSON store and retention**

Encode domain values with `JSONEncoder.groundControl`; persist plan metadata without any confirmation token. `latestSnapshot()` orders by `observed_at DESC, id DESC`. Retention deletes snapshots older than exactly seven days and receipts/plans older than exactly thirty days relative to injected `Clock.now`. Test-only `checkpointForTesting()` performs `PRAGMA wal_checkpoint(TRUNCATE)` and `persistedSQLiteURLs()` returns the database, WAL, and SHM paths so the privacy test cannot pass by inspecting only one SQLite file.

`resetLocalData()` closes SQLite, renames the database and WAL/SHM files to a temporary quarantine inside the application-support directory, creates a clean v1 database, then removes the quarantine only after the new database passes `PRAGMA integrity_check`. It must not inspect or delete paths referenced by snapshots.

- [ ] **Step 6: Run persistence tests and integrity check**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter PersistenceTests
```

Expected: all tests PASS, `PRAGMA integrity_check` returns `ok`, and the prohibited-field audit passes.

- [ ] **Step 7: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/Persistence Tests/PersistenceTests
git add Package.swift Sources/CSQLite Sources/Persistence Tests/PersistenceTests
git commit -m "feat: persist local snapshots and action receipts"
```

### Task 6: Unix-Socket Protocol, Daemon Read Path, and Read-Only CLI

**Files:**
- Modify: `Package.swift`
- Create: `Sources/LocalProtocol/FrameCodec.swift`
- Create: `Sources/LocalProtocol/UnixSocket.swift`
- Create: `Sources/LocalProtocol/DaemonClient.swift`
- Create: `Sources/LocalProtocol/DaemonServer.swift`
- Create: `Sources/AgentDaemon/main.swift`
- Create: `Sources/AgentDaemonCore/AgentDaemonService.swift`
- Create: `Sources/AgentDaemonCore/ScanCoordinator.swift`
- Create: `Sources/AgentDaemonCore/ActionCoordinator.swift`
- Create: `Sources/AgentCtl/main.swift`
- Create: `Sources/AgentCtlCore/CommandParser.swift`
- Create: `Sources/AgentCtlCore/Renderer.swift`
- Test: `Tests/LocalProtocolTests/FrameCodecTests.swift`
- Test: `Tests/LocalProtocolTests/UnixSocketTests.swift`
- Test: `Tests/AgentDaemonTests/ScanServiceTests.swift`
- Test: `Tests/AgentCtlTests/CommandParserTests.swift`
- Test: `Tests/AgentCtlTests/RendererTests.swift`

**Interfaces:**
- Consumes: all previous core services and the Task 1 wire contract.
- Produces: `DaemonClientProtocol`, `DaemonServer.start(handler:)`, `DaemonClient.send(_:)`, and `DaemonClient.events() -> AsyncThrowingStream<WireEvent, Error>`.
- Produces: `AgentDaemonService.handle(_:) async -> WireResponse` and snapshot-change publication.
- Produces: read commands `status`, `runs list`, `runs inspect`, `findings list`, and `receipts list` with stable `--json` output.

- [ ] **Step 1: Write failing framing, permissions, daemon, and CLI tests**

Required cases:

```swift
func testFrameCodecRejectsMessagesOverOneMiB() throws {
    let codec = FrameCodec(maximumFrameBytes: 1_048_576)
    XCTAssertThrowsError(try codec.append(Data(repeating: 65, count: 1_048_577)))
}

func testSocketDirectoryAndFileArePrivate() async throws {
    let paths = try GroundControlPaths.temporary()
    let server = try DaemonServer(socketURL: paths.socketURL)
    try await server.start { _ in .success(requestID: "unused", body: .status(.empty)) }
    XCTAssertEqual(try paths.mode(of: paths.runtimeDirectory), 0o700)
    XCTAssertEqual(try paths.mode(of: paths.socketURL), 0o600)
    await server.stop()
}

func testProtocolMismatchReturnsTypedFailureWithoutDispatch() async throws {
    let request = WireRequest(protocolVersion: 2, requestID: "r", body: .status)
    let response = await AgentDaemonService.fixture.handle(request)
    XCTAssertEqual(response.failure?.code, .protocolMismatch)
}

func testCLIParsesJSONAfterSubcommand() throws {
    XCTAssertEqual(try CommandParser.parse(["runs", "list", "--json"]), .runsList(json: true))
    XCTAssertThrowsError(try CommandParser.parse(["cleanup", "x"]))
}
```

- [ ] **Step 2: Run tests and verify missing transport/daemon/CLI**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter LocalProtocolTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentDaemonTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentCtlTests
```

Expected: FAIL because the targets contain no sources.

- [ ] **Step 3: Implement bounded newline JSON framing and private Unix sockets**

Add these package entries in the same commit. `AgentDaemonCore` intentionally has no Agent Adapter dependency until Task 8:

```swift
// products
.library(name: "LocalProtocol", targets: ["LocalProtocol"]),
.library(name: "AgentDaemonCore", targets: ["AgentDaemonCore"]),
.library(name: "AgentCtlCore", targets: ["AgentCtlCore"]),
.executable(name: "agentd", targets: ["AgentDaemon"]),
.executable(name: "agentctl", targets: ["AgentCtl"]),

// targets
.target(name: "LocalProtocol", dependencies: ["GroundControlModel", "SystemSupport"]),
.target(name: "AgentDaemonCore", dependencies: ["GroundControlModel", "SystemSupport", "RuntimeObserver", "DemoLab", "OwnershipGraph", "RuleEngine", "ActionPlanner", "NativeExecutor", "Persistence", "LocalProtocol"]),
.executableTarget(name: "AgentDaemon", dependencies: ["AgentDaemonCore"]),
.target(name: "AgentCtlCore", dependencies: ["GroundControlModel", "SystemSupport", "LocalProtocol"]),
.executableTarget(name: "AgentCtl", dependencies: ["AgentCtlCore"]),
.testTarget(name: "LocalProtocolTests", dependencies: ["LocalProtocol", "GroundControlModel", "SystemSupport"]),
.testTarget(name: "AgentDaemonTests", dependencies: ["AgentDaemonCore", "GroundControlModel", "SystemSupport"]),
.testTarget(name: "AgentCtlTests", dependencies: ["AgentCtlCore", "GroundControlModel"]),
```

`FrameCodec` accepts arbitrary chunks, emits complete frames split on byte `0x0A`, rejects a zero-length frame, and rejects a buffered or complete frame over 1 MiB. Encoding appends exactly one newline.

`UnixSocket` uses `AF_UNIX`, `SOCK_STREAM`, non-inheritable descriptors, and `SO_NOSIGPIPE`. Before bind, validate that an existing path is a socket owned by the current UID; unlink only that stale owned socket. Set the runtime directory to `0700` and socket to `0600`. Never bind a TCP port.

The server gives each client a bounded outbound queue of 64 frames. A slow subscriber is disconnected rather than allowing unbounded daemon memory.

- [ ] **Step 4: Implement typed client/server dispatch and subscriptions**

Define the injectable client boundary used by CLI and UI tests:

```swift
public protocol DaemonClientProtocol: Sendable {
    func send(_ body: RequestBody) async throws -> WireResponse
    func events() -> AsyncThrowingStream<WireEvent, Error>
}
```

Use one request/response connection for CLI calls and one long-lived subscription connection for App events. On connect, the client first sends `.subscribe`; the server returns an acknowledgment, then emits `.snapshotChanged(snapshotID)` and `.daemonStatusChanged` events.

Reject protocol-version mismatch before invoking the handler. Decode failure returns `invalid_input` when the request ID can be recovered; otherwise close the connection. RedactingLogger logs only method, request ID, duration, and error code.

- [ ] **Step 5: Implement the scan coordinator and read-only daemon service**

`ScanCoordinator` is an actor with injected `RuntimeScanning`, identity sources, `GraphBuilding`, `RuleEvaluating`, `GroundControlStoring`, and `Clock`. It provides:

```swift
public enum ScanReason: String, Codable, Sendable {
    case periodic, manual, preview, confirmation, postAction, adapterEvent
}

func scanNow(reason: ScanReason) async throws -> RuntimeSnapshot
func startPeriodicScan(interval: Duration = .seconds(2))
func stopPeriodicScan()
func latestSnapshot() async throws -> RuntimeSnapshot?
```

Coalesce overlapping periodic scans; an explicit cleanup scan waits for the running scan and then starts a new one. Persist the complete canonical snapshot before publishing the event. `AgentDaemonService` implements only read requests in this task and returns `daemon_unavailable` until the first successful scan. If persistence startup reports `integrityFailed` or `unsupportedSchema`, expose `readOnlyReason`, disable every mutating request, preserve the database, and require the explicit Settings/CLI reset path from Task 7.

- [ ] **Step 6: Implement dependency-free CLI parsing, rendering, and exit codes**

`CommandParser` accepts exactly:

```text
status [--json]
runs list [--json]
runs inspect <run-id> [--json]
findings list [--json]
receipts list [--json]
```

Unknown flags, duplicate `--json`, missing IDs, or extra arguments are `invalid_input`. `Renderer` uses sorted domain order and a single JSON envelope:

```json
{"schemaVersion":1,"command":"runs.list","data":[]}
```

Map wire error codes to exits: invalid input `2`, daemon unavailable `3`, plan blocked `4`, stale confirmation `5`, action failed `6`, protocol mismatch `7`, internal error `70`.

- [ ] **Step 7: Run service and CLI tests plus a manual read smoke test**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter LocalProtocolTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentDaemonTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentCtlTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product agentd
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product agentctl
.build/debug/agentd --foreground --data-dir /tmp/agc-daemon-smoke
.build/debug/agentctl status --json
```

Run `agentd` in shell A and `agentctl` in shell B. Expected CLI output contains `"schemaVersion":1`; `lsof -nP -iTCP -sTCP:LISTEN -a -p <agentd-pid>` returns no rows; Ctrl-C stops the daemon cleanly and removes its socket.

- [ ] **Step 8: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/LocalProtocol Sources/AgentDaemonCore Sources/AgentDaemon Sources/AgentCtlCore Sources/AgentCtl Tests/LocalProtocolTests Tests/AgentDaemonTests Tests/AgentCtlTests
git add Package.swift Sources/LocalProtocol Sources/AgentDaemonCore Sources/AgentDaemon Sources/AgentCtlCore Sources/AgentCtl Tests/LocalProtocolTests Tests/AgentDaemonTests Tests/AgentCtlTests
git commit -m "feat: expose daemon snapshots through agentctl"
```

### Task 7: Preview, Confirm, Demo Control, Receipts, and CLI Parity

**Files:**
- Modify: `Package.swift`
- Modify: `Sources/AgentDaemonCore/AgentDaemonService.swift`
- Modify: `Sources/AgentDaemonCore/ActionCoordinator.swift`
- Modify: `Sources/AgentCtlCore/CommandParser.swift`
- Modify: `Sources/AgentCtlCore/Renderer.swift`
- Modify: `Sources/AgentCtl/main.swift`
- Test: `Tests/AgentDaemonTests/ActionPipelineTests.swift`
- Test: `Tests/AgentCtlTests/ActionCommandTests.swift`
- Test: `Tests/IntegrationTests/DemoLabEndToEndTests.swift`

**Interfaces:**
- Consumes: Task 4 planner/validator/vault/executor, Task 5 store, Task 6 service/client, and Task 2 DemoController.
- Produces: full `cleanup --dry-run`, `cleanup --confirm`, `demo`, and `data reset` wire/CLI paths.
- Produces: the first complete vertical slice from real Demo processes to Action Receipt.

- [ ] **Step 1: Write failing action-pipeline and CLI-parity tests**

```swift
func testPreviewAndConfirmRescanBeforeMutationAndWriteReceipt() async throws {
    let fixture = ActionServiceFixture.eligibleOrphan
    let preview = try await fixture.service.preview(findingID: fixture.findingID)
    let token = try XCTUnwrap(preview.confirmationToken)
    XCTAssertEqual(fixture.scanner.scanCount, 1)

    let response = try await fixture.service.confirm(findingID: fixture.findingID, token: token)
    XCTAssertEqual(fixture.scanner.scanCount, 3) // preview, pre-execution, post-action
    XCTAssertEqual(response.receipt.outcome, .succeeded)
    XCTAssertEqual(try await fixture.store.listReceipts(limit: 10).count, 1)
}

func testDaemonAndCLIRendererUseCanonicalPlanBytes() async throws {
    let fixture = ActionServiceFixture.eligibleOrphan
    let response = try await fixture.client.send(.planCleanup(fixture.findingID))
    let daemonBytes = try response.canonicalPlanData()
    let cliBytes = try Renderer.canonicalPlanData(from: response)
    XCTAssertEqual(daemonBytes, cliBytes)
}

func testDismissalPersistsUntilFindingEvidenceChanges() async throws {
    let fixture = ActionServiceFixture.eligibleOrphan
    _ = try await fixture.service.dismissFinding(fixture.findingID)
    let dismissed = try await fixture.service.latestSnapshot()
    XCTAssertTrue(try XCTUnwrap(dismissed.findings.first).dismissed)
    await fixture.scanner.rescanWithSameEvidence()
    let unchanged = try await fixture.service.latestSnapshot()
    XCTAssertTrue(try XCTUnwrap(unchanged.findings.first).dismissed)
    await fixture.scanner.rescanWithChangedResourceIdentity()
    let changed = try await fixture.service.latestSnapshot()
    XCTAssertFalse(try XCTUnwrap(changed.findings.first).dismissed)
}

func testDirtyWorktreeBecomingDirtyAfterPreviewMutatesNothing() async throws {
    let fixture = ActionServiceFixture.cleanThenDirty
    let preview = try await fixture.service.preview(findingID: fixture.findingID)
    await fixture.scanner.advance()
    do {
        _ = try await fixture.service.confirm(findingID: fixture.findingID, token: preview.confirmationToken!)
        XCTFail("confirmation should be blocked after the worktree becomes dirty")
    } catch let failure as WireFailure {
        XCTAssertEqual(failure.code, .planBlocked)
    }
    XCTAssertEqual(fixture.executor.operations, [])
    XCTAssertEqual((try await fixture.store.listReceipts(limit: 1))[0].outcome, .blocked)
}
```

- [ ] **Step 2: Run action and integration tests and verify the read-only gap**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter ActionPipelineTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter ActionCommandTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter DemoLabEndToEndTests
```

Expected: FAIL because mutating RPC dispatch is not implemented.

- [ ] **Step 3: Implement the daemon action transaction**

Add the integration-test target before implementing the vertical slice:

```swift
.testTarget(name: "IntegrationTests", dependencies: ["AgentDaemonCore", "AgentCtlCore", "DemoLab", "GroundControlModel"]),
```

`ActionCoordinator.preview(findingID:)` always calls `scanNow(reason: .preview)`, plans against that snapshot, persists plan metadata, and returns a token only when blockers are empty.

`AgentDaemonService.dismissFinding` creates and persists a new snapshot with that deterministic Finding ID marked dismissed, then publishes `snapshotChanged`. `RuleEngine` preserves dismissal only while the Finding ID and material evidence remain unchanged. Dismissal never changes graph ownership, Run state, blockers, or receipts.

`confirm(findingID:token:)` performs this exact order:

```text
consume token atomically
scanNow(.confirmation)
revalidate full plan
if blocked: write blocked receipt, publish receipt event, stop
execute ordered operations serially
scanNow(.postAction)
derive succeeded/failed/partiallySucceeded
write immutable receipt
publish receipt and snapshot events
return receipt
```

Serialize confirmation through one actor so two clients cannot execute plans concurrently. A token failure and a precondition failure both mutate no Agent resource.

- [ ] **Step 4: Add the remaining CLI grammar and stable output**

Add exact commands:

```text
cleanup <finding-id> --dry-run [--json]
cleanup <finding-id> --confirm <confirmation-token> [--json]
demo start|stop|status [--json]
data reset --confirm [--json]
```

Human preview output must list plan ID, expiry, blockers, affected resources, ordered operations, and the confirmation command. JSON output includes the token only in the dry-run response and never in receipt output. `data reset` rejects missing `--confirm` and invokes no runtime executor.

- [ ] **Step 5: Complete deterministic Demo Lab end-to-end cases**

The integration test launches real `agent-fixture` binaries and verifies:

1. parent exit leaves a browser that becomes `orphanBrowser`;
2. two fixture Runs produce one `portOwnershipConflict`;
3. a dirty worktree produces `dirtyWorktree` blocker and no token;
4. a fake Adapter timeout leaves process findings available;
5. an eligible orphan receives a token, terminates via `SIGTERM`, disappears after post-scan, and records a succeeded Action Receipt;
6. `Unknown` returns no token.

Use ports allocated by binding port zero and passing the selected values to the fixture; never hard-code shared CI ports.

- [ ] **Step 6: Run full core and end-to-end tests**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentDaemonTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentCtlTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter DemoLabEndToEndTests
```

Expected: all tests PASS; integration teardown leaves no `agent-fixture` process, port, socket, or temporary worktree.

- [ ] **Step 7: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/AgentDaemonCore Sources/AgentCtlCore Sources/AgentCtl Tests/AgentDaemonTests Tests/AgentCtlTests Tests/IntegrationTests
git add Package.swift Sources/AgentDaemonCore Sources/AgentCtlCore Sources/AgentCtl Tests/AgentDaemonTests Tests/AgentCtlTests Tests/IntegrationTests
git commit -m "feat: close preview-confirm-cleanup loop"
```

## Phase C — Identity Adapters and Native macOS Experience

### Task 8: Identity-Only Codex, OpenClaw, and Hermes Adapters

**Files:**
- Modify: `Package.swift`
- Create: `Sources/AgentAdapters/AgentAdapter.swift`
- Create: `Sources/AgentAdapters/AdapterCircuitBreaker.swift`
- Create: `Sources/AgentAdapters/CodexAdapter.swift`
- Create: `Sources/AgentAdapters/OpenClawAdapter.swift`
- Create: `Sources/AgentAdapters/LoopbackHTTPClient.swift`
- Create: `Sources/AgentAdapters/HermesAdapter.swift`
- Modify: `Sources/AgentDaemonCore/ScanCoordinator.swift`
- Test: `Tests/AgentAdaptersTests/CircuitBreakerTests.swift`
- Test: `Tests/AgentAdaptersTests/CodexAdapterTests.swift`
- Test: `Tests/AgentAdaptersTests/OpenClawAdapterTests.swift`
- Test: `Tests/AgentAdaptersTests/HermesAdapterTests.swift`
- Test: `Tests/AgentAdaptersTests/PrivacyReductionTests.swift`

**Interfaces:**
- Consumes: base `ObservationBatch`, `CommandRunning`, paths, and local protocol primitives.
- Produces: `AgentAdapter.probe(context:) async -> AdapterProbeResult` containing only `AgentIdentityObservation` and capability status.
- Produces: `AdapterCoordinator.probeAll(context:)` with independent 500 ms deadlines and circuit breakers.
- Modifies: `ScanCoordinator` merges reduced identity observations before graph construction.

**Pinned-source safety override (2026-07-16):**
- Evidence: `/Users/kennyliang/CodexProjects/OpenAI Build Week/agent-ground-control-references/UPSTREAM_COMPATIBILITY_AUDIT.md`.
- Pins: Codex `800715d201651a2a07c2706dca10400109dae3d3`; OpenClaw `a14fad5ff8091435a19c9fa2392ecd921f1bd19e`; Hermes Agent `f8b6d381e2f8e8b2cf84ac0e9e628ea062a173e3`.
- Codex app-server is not observer-safe at the pin: initialization auto-subscribes connections to new threads, content-bearing notifications/requests cannot be fully disabled, and ordinary `clientInfo.name` mutates process-global originator metadata. The MVP must not connect or initialize it.
- OpenClaw status JSON is nested. Only `gateway status --json --no-probe` is within the identity-only boundary, and only through a directly observed exact `openclaw` executable identity. Observed Node processes, wrappers, PATH-only candidates, general `gateway probe`, auth, SSH, and discovery are fail-closed.
- Hermes has no privacy-safe unauthenticated run/session listing. `/v1/runs` creates work. The MVP may emit process-runtime identity and optionally use public `/health` solely to corroborate an already proven Hermes API-server process/port.

- [ ] **Step 1: Write failing fail-closed Adapter, timeout, and privacy tests**

Use fake process, command, socket, and HTTP boundaries. Poison fixtures deliberately contain fields that must never reach results, logs, or persistence:

```swift
func testCodexPinnedProtocolNeverOpensSocket() async throws {
    let opener = RecordingSocketOpener()
    let result = try await CodexAdapter.fixture(socketExists: true, opener: opener)
        .probe(context: .fixture)
    XCTAssertEqual(result.capability, .unavailable(reason: "codex_observer_protocol_unsupported"))
    XCTAssertEqual(result.identities, [])
    XCTAssertEqual(await opener.openCount, 0)
}

func testOpenClawDecodesNestedNoProbeStatusOnlyAfterDirectProcessProof() async throws {
    let result = try await OpenClawAdapter.fixture(
        process: .directOpenClaw,
        statusJSON: nestedOpenClawStatusJSON
    ).probe(context: .fixture)
    XCTAssertEqual(result.identities[0].externalID, "personal")
    XCTAssertEqual(result.identities[0].evidence.map(\.key), ["ai.openclaw.personal", "pid:42", "port:18789"])
    XCTAssertEqual(result.fixtureRequests.single?.arguments, ["--profile", "personal", "gateway", "status", "--json", "--no-probe"])
}

func testHermesNeverCallsRunSessionOrDetailedStatusSurfaces() async throws {
    let adapter = HermesAdapter.fixture(process: .directHermesAPIServer, response: hermesHealthJSON)
    let result = try await adapter.probe(context: .fixture)
    XCTAssertEqual(result.identities.map(\.externalID), ["process:501:1234"])
    XCTAssertEqual(adapter.requestedPaths, ["/health"])
}

func testThreeFailuresOpenOnlyOneAdapterCircuitForSixtySeconds() async throws {
    let breaker = AdapterCircuitBreaker(failureThreshold: 3, openDuration: .seconds(60), clock: TestClock(now: .fixture))
    await breaker.recordFailure(); await breaker.recordFailure(); await breaker.recordFailure()
    XCTAssertFalse(await breaker.shouldProbe())
}
```

- [ ] **Step 2: Run Adapter tests and verify targets are missing**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentAdaptersTests
```

Expected: FAIL because Adapter implementations do not exist.

- [ ] **Step 3: Implement the common Adapter and circuit-breaker contract**

Add the Adapter product/targets and add `"AgentAdapters"` to the existing `AgentDaemonCore` dependency list:

```swift
// product
.library(name: "AgentAdapters", targets: ["AgentAdapters"]),

// targets
.target(name: "AgentAdapters", dependencies: ["GroundControlModel", "RuntimeObserver", "SystemSupport", "LocalProtocol"]),
.testTarget(name: "AgentAdaptersTests", dependencies: ["AgentAdapters", "GroundControlModel", "RuntimeObserver", "SystemSupport"]),
```

Define:

```swift
public struct AdapterProbeContext: Sendable {
    public let baseObservations: ObservationBatch
    public let observedAt: Date
}

public struct AdapterProbeResult: Codable, Equatable, Sendable {
    public let adapter: AgentKind
    public let capability: AdapterCapability
    public let identities: [AgentIdentityObservation]
    public let detectedVersion: String?
}

public protocol AgentAdapter: Sendable {
    var kind: AgentKind { get }
    func probe(context: AdapterProbeContext) async throws -> AdapterProbeResult
}
```

`AdapterCoordinator` calls each Adapter in a task group with an independent 500 ms deadline. One failure becomes that Adapter's degraded result. A circuit opens after three consecutive failures for sixty seconds and resets after one successful probe. Never combine circuit state across Agent kinds.

- [ ] **Step 4: Implement the pinned Codex observer-safety gate**

Locate `${CODEX_HOME:-~/.codex}/app-server-control/app-server-control.sock` without launching a daemon. The default app-server transport is stdio, so an absent socket is normal. If present, inspect it only with filesystem metadata: reject symlinks/non-sockets, wrong owner, a parent directory broader than `0700`, or a socket broader than `0600`.

At the pinned protocol, do not open the socket and do not send `initialize`. Return exactly one of:

```text
socket absent -> unavailable("codex_control_socket_not_present"), identities=[]
socket untrusted -> unavailable("codex_control_socket_untrusted"), identities=[]
trusted socket at pinned protocol -> unavailable("codex_observer_protocol_unsupported"), identities=[]
```

Generic Codex process/worktree detection must still complete. Adapter absence, errors, or empty identities never mean an existing run ended or became orphaned. Add a source-pin test that prevents enabling transport until an upstream non-originating `noAutoSubscribe` observer capability and projected content-free metadata RPC are explicitly recognized.

- [ ] **Step 5: Implement reduced OpenClaw nested-status corroboration**

Start only from a base process whose full `ProcessIdentity.executablePath` basename is exactly `openclaw`, owned by the current UID. The MVP does not capture full argv, so observed Node/Python processes and opaque wrappers are insufficient; PATH-only discovery is also insufficient. Corroborate the process with exact launchd PID and port-owner evidence before invoking anything.

Run one argv-only command with a 500 ms deadline, sanitized environment, 1 MiB streaming output cap, and process-group termination on timeout:

```text
openclaw [--profile <validated-candidate>] gateway status --json --no-probe
```

Decode the real nested schema under `service`, `gateway`, `port`, and optional `rpc`; whitelist only service label, runtime status/PID, `OPENCLAW_PROFILE`, gateway port, and version. Canonical labels are `ai.openclaw.gateway` and `ai.openclaw.<profile>`, but label override exists, so label/profile/PID/port must agree before emitting identity. Exit zero with `rpc.ok == false`, nonzero exit, timeout, truncation, old flat JSON, unknown schema, or conflicting evidence degrades only this Adapter and emits no identity.

Never invoke observed Node/wrappers, general `gateway probe`, auth resolution, SSH, Bonjour/discovery, or config-dump surfaces. Never log raw stdout/stderr.

- [ ] **Step 6: Implement Hermes process-runtime identity with optional public-health corroboration**

The current observation model does not capture full argv. Accept only a directly observed, current-UID Hermes standalone executable identity; Python/Node/wrapper ambiguity is fail-closed. Candidate ports must already be base port observations owned by that exact process. Revalidate PID/start time and port ownership immediately before and after a request.

Define and reuse the validation boundary:

```swift
public struct EndpointPolicy: Sendable {
    public init() {}
    public func validate(_ url: URL) throws
}
```

Expose it as `LoopbackHTTPClient.EndpointPolicy`. It accepts only `http` with a literal `127.0.0.1` or `::1` host and explicit port. Reject `localhost`, every non-loopback address, credentials, fragment, IPv6 zone ID, redirect, proxy, DNS resolution, or peer mismatch. Disable cookies/cache, apply a 500 ms deadline and 1 MiB streaming body cap, and never send credentials.

Optionally `GET /health` only on a port already proven to belong to a Hermes API-server candidate. Require `platform == "hermes-agent"`; decode only health status/platform/version and use it as corroboration, never sole identity. Emit a process-runtime external ID derived from the observed `ProcessIdentity`; do not claim a Hermes session/run ID.

Never call `/health/detailed`, `/v1/runs`, `/v1/runs/{id}`, dashboard `/api/status`, WebSocket `/api/ws`, `session.active_list`, `session.status`, `session.history`, or any message/tool method. Poison fixtures containing preview/title/path/model/token fields must prove that none reach reduced results, logs, or persistence.

- [ ] **Step 7: Integrate Adapters into scan ordering**

Update `ScanCoordinator.scanNow`:

```text
base RuntimeScanner
parallel AdapterCoordinator probes
append only reduced AgentIdentityObservation values
GraphBuilder
RuleEngine
persist/publish snapshot
```

Record Adapter capability and detected version in snapshot capability metadata. If every Adapter is unavailable, generic process/worktree detection still completes. Add a regression test where Hermes times out while generic Codex/OpenClaw process and worktree observations remain visible; no Adapter absence may promote lifecycle to ended/orphaned.

- [ ] **Step 8: Run Adapter and daemon regression tests**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter AgentAdaptersTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter ScanServiceTests
```

Expected: PASS; Codex opens no socket; OpenClaw issues only nested-status `--no-probe`; Hermes issues only an already-corroborated literal-loopback `/health`; privacy reduction finds no preview/title/path/model/token/transcript fields.

- [ ] **Step 9: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/AgentAdapters Sources/AgentDaemonCore Tests/AgentAdaptersTests Tests/AgentDaemonTests
git add Package.swift Sources/AgentAdapters Sources/AgentDaemonCore Tests/AgentAdaptersTests Tests/AgentDaemonTests
git commit -m "feat: enrich runs with identity-only agent adapters"
```

### Task 9: Native Menu Bar Overview and Run Inspector

**Files:**
- Modify: `Package.swift`
- Create: `Sources/GroundControlApp/GroundControlApp.swift`
- Create: `Sources/GroundControlUI/AppModel.swift`
- Create: `Sources/GroundControlUI/MenuBarController.swift`
- Create: `Sources/GroundControlUI/Views/PopoverView.swift`
- Create: `Sources/GroundControlUI/Views/InspectorView.swift`
- Create: `Sources/GroundControlUI/Views/ResourceGraphView.swift`
- Test: `Tests/GroundControlAppTests/AppModelTests.swift`
- Test: `Tests/GroundControlAppTests/AttentionCountTests.swift`
- Test: `Tests/GroundControlAppTests/StaleStateTests.swift`

**Interfaces:**
- Consumes: `DaemonClient`, `RuntimeSnapshot`, Run/resource/Finding types, and snapshot events.
- Produces: `@MainActor AppModel` as the only UI state source.
- Produces: `MenuBarController` with attention count and popover; one reusable Inspector window.
- Produces: approved `Notice -> Inspect evidence` interaction without logs or transcripts.

- [ ] **Step 1: Write failing AppModel projection and gating tests**

```swift
@MainActor
func testAttentionCountIncludesOnlyActionableUndismissedFindings() async throws {
    let client = FakeDaemonClient(snapshot: .fixture(findings: [
        .fixture(id: "a", actionability: .eligible, dismissed: false),
        .fixture(id: "b", actionability: .blocked, dismissed: false),
        .fixture(id: "c", actionability: .eligible, dismissed: true),
    ]))
    let model = AppModel(client: client, clock: TestClock(now: .fixture))
    await model.refresh()
    XCTAssertEqual(model.attentionCount, 1)
}

@MainActor
func testSnapshotOlderThanFiveSecondsDisablesMutationAndShowsAge() async throws {
    let clock = TestClock(now: Date(timeIntervalSince1970: 100))
    let model = AppModel(client: .fixture(snapshotAt: Date(timeIntervalSince1970: 94)), clock: clock)
    await model.refresh()
    XCTAssertTrue(model.isSnapshotStale)
    XCTAssertFalse(model.canPreviewCleanup)
}

@MainActor
func testUnknownRunHasAccessibleStateCopy() async throws {
    let model = AppModel.fixture(runState: .unknown)
    XCTAssertEqual(model.accessibilitySummary(for: model.runs[0]), "Hermes research, state Unknown, cleanup unavailable")
}
```

- [ ] **Step 2: Run UI model tests and verify missing target sources**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GroundControlAppTests
```

Expected: FAIL because `GroundControlUI` is empty.

- [ ] **Step 3: Implement MainActor AppModel and daemon event reconnection**

Add the UI library, executable, and test target:

```swift
// products
.library(name: "GroundControlUI", targets: ["GroundControlUI"]),
.executable(name: "GroundControlApp", targets: ["GroundControlApp"]),

// targets
.target(
    name: "GroundControlUI",
    dependencies: ["GroundControlModel", "SystemSupport", "LocalProtocol"],
    linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ServiceManagement")]
),
.executableTarget(name: "GroundControlApp", dependencies: ["GroundControlUI"]),
.testTarget(name: "GroundControlAppTests", dependencies: ["GroundControlUI", "GroundControlModel"]),
```

`AppModel` owns:

```swift
public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case disconnected(reason: String)
}

@Published private(set) var connectionState: ConnectionState
@Published private(set) var snapshot: RuntimeSnapshot?
@Published var selectedRunID: RunID?
@Published var presentedFindingID: FindingID?
@Published private(set) var actionState: ActionViewState
```

It starts one subscription task, refreshes immediately, reconnects with bounded delays `[0.25, 0.5, 1, 2, 5]` seconds, and never clears the last snapshot on disconnect; it marks it stale. `attentionCount` includes only undismissed `.eligible` Findings. `canPreviewCleanup` requires a connected client, a snapshot no older than five seconds, and an eligible selected Finding.

- [ ] **Step 4: Implement NSStatusItem and app lifecycle**

`GroundControlApp` uses `NSApplicationDelegateAdaptor` and sets accessory activation policy. `MenuBarController` owns one `NSStatusItem`, one `NSPopover` with `NSHostingController(rootView: PopoverView())`, and one Inspector `NSWindowController`. The item image uses an SF Symbol plus accessibility label; when attention count is nonzero, set the button title to the decimal count without rendering token/task counts.

When the popover opens, call `AppModel.refresh()`. `Open Inspector` or selecting a Run updates `selectedRunID`, closes the popover, activates the app, and reuses the existing Inspector window. Closing Inspector does not terminate `agentd`.

- [ ] **Step 5: Implement the approved popover hierarchy**

`PopoverView` uses one header, a Run list, one `Needs attention` list, and a footer. Each Run row shows state text plus color/shape, display name, one context line, memory, and process count. The menu bar count and attention list never include blocked-only information as actionable.

Required visible copy:

```text
Agent Ground Control
<N> runtimes on this Mac
Agent Runs
Needs attention
Updated <age> ago
Open Inspector
```

Do not add search, transcript, token, subagent, or generic dashboard cards.

- [ ] **Step 6: Implement Inspector and resource evidence projection**

`InspectorView` has Overview, Run list, All Findings, and Action Receipts navigation. A selected Run shows CPU, memory, process count, worktree state, canonical resources, and a `Why this is classified` evidence list.

`ResourceGraphView` renders a two-column adaptive grid of resource nodes with a leading confidence marker and an accessible linear fallback description. It uses the exact model order and never recomputes graph edges. Unknown/heuristic confidence is text-labeled; color is not the sole carrier.

Add low-emphasis `Dismiss until evidence changes` and `Copy agentctl command` actions. Dismiss sends the daemon request and never removes evidence locally. Copy emits the exact `agentctl runs inspect <run-id>` or `agentctl cleanup <finding-id> --dry-run` command for the selected context, with shell-safe single-argument ID quoting.

- [ ] **Step 7: Run UI model tests and build the app executable**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GroundControlAppTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product GroundControlApp
```

Expected: tests PASS and the app executable links AppKit/SwiftUI without introducing a web runtime.

- [ ] **Step 8: Compare against the approved interaction asset**

Run the app against Demo Lab and capture one light and one dark screenshot. Check against `assets/design/agent-ground-control/interaction-v1.png` for hierarchy, not pixel identity:

```text
menu bar attention count
Run list before Findings
one selected Run
resource ownership evidence
no task/subagent/log/token UI
```

Record deviations in the task commit body and fix any hierarchy mismatch before committing.

- [ ] **Step 9: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/GroundControlUI Sources/GroundControlApp Tests/GroundControlAppTests
git add Package.swift Sources/GroundControlUI Sources/GroundControlApp Tests/GroundControlAppTests
git commit -m "feat: add native menu bar and run inspector"
```

### Task 10: Cleanup Preview, Receipts, Settings, and Demo Lab UI

**Files:**
- Modify: `Package.swift`
- Create: `Sources/GroundControlUI/Views/CleanupPreviewView.swift`
- Create: `Sources/GroundControlUI/Views/ReceiptsView.swift`
- Create: `Sources/GroundControlUI/Views/SettingsView.swift`
- Create: `Sources/GroundControlUI/Views/DemoLabView.swift`
- Create: `Sources/GroundControlUI/LaunchAgentManager.swift`
- Modify: `Sources/GroundControlUI/AppModel.swift`
- Modify: `Sources/GroundControlUI/Views/InspectorView.swift`
- Test: `Tests/GroundControlAppTests/ActionStateTests.swift`
- Test: `Tests/GroundControlAppTests/SettingsTests.swift`

**Interfaces:**
- Consumes: full Task 7 wire commands and action/receipt models.
- Produces: `Preview cleanup -> confirm -> receipt` UI with countdown and stale invalidation.
- Produces: Demo Lab start/stop/status and explicit local-data reset.
- Produces: `LaunchAgentManager` registration status projection; Task 11 supplies the packaged plist/binary.

- [ ] **Step 1: Write failing UI action-state tests**

```swift
@MainActor
func testPreviewShowsBlockersAndNeverEnablesConfirmWithoutToken() async throws {
    let model = AppModel(client: .fixture(plan: .blocked(.dirtyWorktree)), clock: .fixture)
    await model.previewCleanup(findingID: FindingID("f1"))
    XCTAssertEqual(model.actionState.blockers.map(\.code), [.dirtyWorktree])
    XCTAssertFalse(model.actionState.canConfirm)
}

@MainActor
func testExpiredTokenClearsConfirmBeforeUserClicks() async throws {
    let clock = TestClock(now: Date(timeIntervalSince1970: 100))
    let model = AppModel(client: .fixture(planExpiresAt: Date(timeIntervalSince1970: 130)), clock: clock)
    await model.previewCleanup(findingID: FindingID("f1"))
    clock.advance(by: .seconds(31))
    await model.tick()
    XCTAssertFalse(model.actionState.canConfirm)
    XCTAssertNil(model.actionState.confirmationToken)
}

@MainActor
func testResetRequiresExactConfirmationPhrase() async throws {
    let model = AppModel.fixture
    XCTAssertFalse(model.canResetLocalData(typedPhrase: "reset"))
    XCTAssertTrue(model.canResetLocalData(typedPhrase: "RESET LOCAL DATA"))
}

@MainActor
func testAppAndCLIRendererExposeTheSameCanonicalPlan() async throws {
    let response = WireResponse.fixture(plan: .eligible)
    let model = AppModel(client: .fixture(response: response), clock: .fixture)
    await model.previewCleanup(findingID: FindingID("f1"))
    XCTAssertEqual(try model.actionState.canonicalPlanData(), try Renderer.canonicalPlanData(from: response))
}
```

- [ ] **Step 2: Run focused UI tests and verify missing action views**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter ActionStateTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter SettingsTests
```

Expected: FAIL because action/settings state is not implemented.

- [ ] **Step 3: Implement preview and confirmation state machine**

Add `"AgentCtlCore"` to the existing `GroundControlAppTests` dependency list so the parity test exercises the shipping CLI renderer rather than a duplicate test helper.

Use a closed enum:

```swift
public enum ActionViewState: Equatable {
    case idle
    case loadingPreview(FindingID)
    case preview(PlanEnvelope, secondsRemaining: Int)
    case confirming(ActionPlanID)
    case completed(ActionReceipt)
    case failed(WireFailure)
}
```

`AppModel.previewCleanup` requests a new plan and stores the token only in memory. A one-second clock task updates remaining time; zero clears the token. Any snapshot event whose ID differs from the plan snapshot invalidates the preview immediately. `confirmCleanup` clears the token before sending, so double-clicks cannot reuse it.

`ActionViewState.canonicalPlanData()` returns `JSONEncoder.groundControl.encode(envelope.plan)` only for `.preview`; other states throw `AppModelError.noPreview`. This is the UI side of the canonical plan parity test and contains no token.

- [ ] **Step 4: Implement cleanup preview and receipt UI**

`CleanupPreviewView` lists affected resources, ordered operations, blockers, what is not changed, snapshot ID, and countdown. The primary action is disabled for blockers, stale snapshot, disconnect, expired token, or in-flight confirmation. Copy never says “safe” without listing evidence.

`ReceiptsView` renders immutable outcome, time, Finding, operations completed/skipped, precondition results, and post-action snapshot ID. It never renders or copies a confirmation token.

- [ ] **Step 5: Implement Demo Lab and local-data reset UI**

`DemoLabView` labels every scenario as simulated and sends only Task 7 `demo` RPCs. Show actual fixture PIDs/ports returned by the daemon; do not inject Finding counts locally.

`SettingsView` shows daemon connection, LaunchAgent status, seven/thirty-day retention, no-cloud privacy statement, database path, and `Reset local data`. Reset requires typing `RESET LOCAL DATA`, sends the reset RPC, clears AppModel state, and then requests a fresh empty snapshot. It never stops or deletes Agent resources.

- [ ] **Step 6: Implement LaunchAgent status projection**

`LaunchAgentManager` wraps:

```swift
SMAppService.agent(plistName: "io.github.hangglider5.agent-ground-control.agentd.plist")
```

Expose `.notRegistered`, `.enabled`, `.requiresApproval`, and `.notFound`. `register()` and `unregister()` are user-initiated only. When approval is required, offer `SMAppService.openSystemSettingsLoginItems()`; do not fall back to copying a plist into `~/Library/LaunchAgents`.

- [ ] **Step 7: Run UI tests and perform stale/blocked manual checks**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter GroundControlAppTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --product GroundControlApp
```

Against Demo Lab, verify dirty worktree has no confirmation button, token expiry disables confirmation at 30 seconds, disconnect disables action while preserving evidence, and a successful cleanup appears identically in App and `agentctl receipts list --json`.

- [ ] **Step 8: Format and commit**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format format --in-place --recursive Sources/GroundControlUI Tests/GroundControlAppTests
git add Package.swift Sources/GroundControlUI Tests/GroundControlAppTests
git commit -m "feat: add preview confirmation and local receipts UI"
```

## Phase D — Packaging, Verification, and Submission Readiness

### Task 11: LaunchAgent Bundle, Signed App Assembly, CLI Artifact, and DMG

**Files:**
- Create: `Packaging/Info.plist`
- Create: `Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist`
- Create: `Packaging/AgentGroundControl.entitlements`
- Create: `scripts/package-app.sh`
- Create: `scripts/make-dmg.sh`
- Create: `scripts/notarize.sh`
- Test: `Tests/IntegrationTests/PackageLayoutTests.swift`

**Interfaces:**
- Consumes: release products `GroundControlApp`, `agentd`, `agentctl`, and `agent-fixture`; `LaunchAgentManager` from Task 10.
- Produces: `dist/Agent Ground Control.app`, `dist/bin/agentctl`, and `dist/Agent-Ground-Control.dmg`.
- Produces: bundled plist at `Contents/Library/LaunchAgents/` and helper binaries under `Contents/Resources/` for `SMAppService`.

- [ ] **Step 1: Write a failing package-layout test**

`PackageLayoutTests` invokes `scripts/package-app.sh --configuration debug --output <temporary-dir>` and asserts:

```swift
func testPackagedAppContainsServiceManagementLayout() throws {
    let app = try PackageFixture.build()
    XCTAssertTrue(app.exists("Contents/MacOS/GroundControlApp"))
    XCTAssertTrue(app.exists("Contents/Resources/agentd"))
    XCTAssertTrue(app.exists("Contents/Resources/agentctl"))
    XCTAssertTrue(app.exists("Contents/Resources/agent-fixture"))
    XCTAssertTrue(app.exists("Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist"))
    XCTAssertEqual(try app.plistBool("LSUIElement"), true)
    XCTAssertEqual(try app.plistString("LSMinimumSystemVersion"), "14.0")
    XCTAssertEqual(try app.launchAgentString("BundleProgram"), "Contents/Resources/agentd")
    XCTAssertFalse(try app.launchAgentContainsKey("Program"))
}
```

- [ ] **Step 2: Run the layout test and verify packaging is absent**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter PackageLayoutTests
```

Expected: FAIL because `Packaging` and packaging scripts do not exist.

- [ ] **Step 3: Create exact app, LaunchAgent, and entitlement plists**

`Packaging/Info.plist` contains:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDisplayName</key><string>Agent Ground Control</string>
  <key>CFBundleExecutable</key><string>GroundControlApp</string>
  <key>CFBundleIdentifier</key><string>io.github.hangglider5.agent-ground-control</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Agent Ground Control</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
```

`Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist` contains:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>io.github.hangglider5.agent-ground-control.agentd</string>
  <key>BundleProgram</key><string>Contents/Resources/agentd</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
```

The entitlements plist is an empty dictionary. Add no App Sandbox, network, automation, Full Disk Access, or temporary exception entitlement.

- [ ] **Step 4: Implement deterministic app assembly and nested signing**

`scripts/package-app.sh` must:

1. parse `--configuration debug|release` and `--output <dir>`;
2. run these four commands independently so every required artifact is explicit and one product failure cannot be hidden:

   ```bash
   swift build -c "$CONFIGURATION" --product GroundControlApp
   swift build -c "$CONFIGURATION" --product agentd
   swift build -c "$CONFIGURATION" --product agentctl
   swift build -c "$CONFIGURATION" --product agent-fixture
   ```
3. create `Agent Ground Control.app/Contents/{MacOS,Resources,Library/LaunchAgents}`;
4. copy `GroundControlApp` to `Contents/MacOS` and the three helpers to `Contents/Resources`;
5. copy the two plists and set executable modes to `0755`;
6. sign helper binaries first, then the app, with `${AGC_SIGN_IDENTITY:--}` and hardened runtime options;
7. copy `agentctl` separately to `<output>/bin/agentctl`;
8. use a temporary staging directory and atomically replace the output only after `codesign --verify --deep --strict` passes.

The signing commands are exactly:

```bash
/usr/bin/codesign --force --options runtime --timestamp=none --sign "$AGC_SIGN_IDENTITY" "$APP/Contents/Resources/agentd"
/usr/bin/codesign --force --options runtime --timestamp=none --sign "$AGC_SIGN_IDENTITY" "$APP/Contents/Resources/agentctl"
/usr/bin/codesign --force --options runtime --timestamp=none --sign "$AGC_SIGN_IDENTITY" "$APP/Contents/Resources/agent-fixture"
/usr/bin/codesign --force --options runtime --timestamp=none --entitlements Packaging/AgentGroundControl.entitlements --sign "$AGC_SIGN_IDENTITY" "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
```

When `AGC_SIGN_IDENTITY` is a Developer ID rather than `-`, omit `--timestamp=none` so Apple timestamps the signatures.

- [ ] **Step 5: Implement DMG and opt-in notarization scripts**

`scripts/make-dmg.sh` creates a temporary read-only staging directory containing the app and an `/Applications` symlink, then runs:

```bash
/usr/bin/hdiutil create -quiet -fs HFS+ -volname "Agent Ground Control" -srcfolder "$STAGE" -format UDZO "$OUTPUT/Agent-Ground-Control.dmg"
```

`scripts/notarize.sh` requires `AGC_NOTARY_PROFILE` and a Developer ID-signed DMG, runs `xcrun notarytool submit --keychain-profile "$AGC_NOTARY_PROFILE" --wait`, staples the app and DMG, then runs `spctl --assess --type execute --verbose=4` and `spctl --assess --type open --context context:primary-signature`.

- [ ] **Step 6: Run package tests and verify ServiceManagement registration**

```bash
/usr/bin/plutil -lint Packaging/Info.plist Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist Packaging/AgentGroundControl.entitlements
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter PackageLayoutTests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/package-app.sh --configuration release --output dist
/usr/bin/codesign --verify --deep --strict 'dist/Agent Ground Control.app'
```

Copy the ad-hoc build to `/Applications` for a local smoke test, open it, click the explicit daemon registration action, and verify System Settings shows Agent Ground Control under Login Items. Then verify `agentctl status --json` succeeds using the bundled `dist/bin/agentctl`. Unregister before deleting the smoke-test app.

- [ ] **Step 7: Build the DMG and enforce the 25 MB gate**

```bash
scripts/make-dmg.sh --app 'dist/Agent Ground Control.app' --output dist
test "$(stat -f%z dist/Agent-Ground-Control.dmg)" -lt 26214400
```

Expected: DMG exists and is smaller than 25 MiB. If the gate fails, inspect binary/resource sizes and remove accidental debug symbols or duplicate artifacts; do not raise the gate.

- [ ] **Step 8: Commit packaging**

```bash
git add Packaging scripts/package-app.sh scripts/make-dmg.sh scripts/notarize.sh Tests/IntegrationTests/PackageLayoutTests.swift
git commit -m "build: package native app daemon and cli"
```

### Task 12: Performance, Privacy, Documentation, and Judge-Ready Release Gate

**Files:**
- Create: `scripts/check.sh`
- Create: `Tests/IntegrationTests/PerformancePrivacyTests.swift`
- Create: `README.md`
- Create: `docs/testing/judge-guide.md`
- Create: `docs/testing/release-checklist.md`
- Create: `docs/build-week/codex-collaboration.md`
- Create: `docs/demo-script.md`
- Create: `artifacts/release/.gitignore`
- Modify: `.gitignore`

**Interfaces:**
- Consumes: the complete packaged product and every test target.
- Produces: one command release gate, measured performance/privacy evidence, no-rebuild judge instructions, and the sub-three-minute demo narrative.
- Produces: implementation readiness only after all deterministic gates pass.

- [ ] **Step 1: Write failing performance/privacy acceptance tests**

Create tests that run against isolated temporary paths and real Demo Lab fixtures:

```swift
func testInitialDemoScanCompletesUnderTwoSeconds() async throws {
    let fixture = try await IntegrationFixture.started()
    let start = ContinuousClock.now
    _ = try await fixture.service.scanNow(reason: .manual)
    XCTAssertLessThan(start.duration(to: .now), .seconds(2))
}

func testMaterialPortChangeAppearsWithinFiveSeconds() async throws {
    let fixture = try await IntegrationFixture.started()
    let port = try await fixture.demo.startListener()
    let finding = try await fixture.waitForSnapshot(timeout: .seconds(5)) { snapshot in
        snapshot.resources.contains { $0.portNumber == port }
    }
    XCTAssertNotNil(finding)
}

func testStoredAndLoggedArtifactsContainNoProhibitedFields() async throws {
    let fixture = try await IntegrationFixture.completedCleanup()
    let corpus = try fixture.readDatabaseReceiptsAndCapturedLogs().lowercased()
    for key in ["prompt", "reasoning", "messagehistory", "tokenusage", "api_key", "secret reply"] {
        XCTAssertFalse(corpus.contains(key), key)
    }
}

func testAllConfiguredHTTPProbesAreLoopback() throws {
    let policy = LoopbackHTTPClient.EndpointPolicy()
    XCTAssertNoThrow(try policy.validate(URL(string: "http://127.0.0.1:18789/health")!))
    XCTAssertNoThrow(try policy.validate(URL(string: "http://localhost:8080/v1/runs")!))
    XCTAssertThrowsError(try policy.validate(URL(string: "https://example.com/health")!))
}
```

- [ ] **Step 2: Run acceptance tests and record current failures**

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter PerformancePrivacyTests
```

Expected before optimization/audit: at least one test may FAIL or the test file is absent. Record measured values; do not relax the approved limits.

- [ ] **Step 3: Implement the one-command deterministic gate**

`scripts/check.sh` runs, in order:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift-format lint --strict --recursive Package.swift Sources Tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --parallel
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/package-app.sh --configuration release --output dist
/usr/bin/codesign --verify --deep --strict 'dist/Agent Ground Control.app'
/usr/bin/plutil -lint Packaging/*.plist Packaging/LaunchAgents/*.plist
```

Then scan source, database fixtures, captured logs, and receipts for prohibited persisted keys. Permit those words only in test assertions and documentation; fail when they appear in encoded runtime artifacts. Finally assert no source contains `SIGKILL`, `/bin/sh -c`, `Process.arguments` built from a single shell string, or an HTTP host not validated as loopback.

- [ ] **Step 4: Measure idle CPU, RSS, popover latency, and package size**

Run the release app and daemon with Demo Lab stopped for five minutes. Sample once per second using `ps -o %cpu=,rss= -p <pid>` and write measured median/max values to `artifacts/release/performance.json`. The gate is:

```text
agentd average idle CPU < 0.5%
GroundControlApp + agentd idle RSS < 104857600 bytes
initial Demo scan < 2 seconds
material change visible < 5 seconds
popover interactive < 200 milliseconds
DMG < 26214400 bytes
```

Instrument popover open-to-first-render with `os_signpost` and inspect using Instruments Points of Interest. If a limit fails, profile the failing component, make one focused change, rerun the same measurement, and retain before/after JSON evidence.

- [ ] **Step 5: Verify zero non-loopback runtime traffic**

With Codex, OpenClaw, and Hermes fixtures active, run scan, preview, blocked cleanup, successful cleanup, and data reset. During the sequence, inspect the App and daemon with:

```bash
/usr/sbin/lsof -nP -a -p "$APP_PID" -i
/usr/sbin/lsof -nP -a -p "$DAEMON_PID" -i
```

Expected: no non-loopback remote endpoint. Local loopback Adapter sockets may appear. Save sanitized command output under `artifacts/release/network-audit.txt`; fail the gate if any external address appears.

- [ ] **Step 6: Write the README and judge guide with exact runnable commands**

`README.md` must include:

- the promise “See what your agents left running”;
- macOS 14+ Apple Silicon support;
- DMG install and daemon approval steps;
- direct bundled and `dist/bin/agentctl` paths;
- the exact CLI grammar from Task 7;
- Demo Lab instructions requiring no Agent account;
- architecture and privacy boundaries;
- the no-runtime-LLM rationale;
- known capability fallbacks for Codex/OpenClaw/Hermes;
- build/test/package commands;
- how Codex and GPT-5.6 contributed during development;
- a pointer to the approved design and plan.

`docs/testing/judge-guide.md` is a ten-minute no-rebuild script: install DMG, approve `agentd`, start Demo Lab, inspect orphan evidence, observe dirty block, complete one cleanup, compare `agentctl --json`, and view receipt. Use only shipped UI and binaries.

- [ ] **Step 7: Write release checklist, collaboration record, and three-minute demo script**

`release-checklist.md` contains checkboxes for signed/notarized build, clean install, Login Items approval, all three Adapter capability labels, Demo Lab teardown, full check script, privacy/network evidence, DMG size, English UI/captions, repository accessibility, and submission links.

`codex-collaboration.md` records dated design, implementation, test, performance, and review decisions plus the procedure for obtaining the required `/feedback` Codex Session ID from the task where most core functionality is built. Do not invent a Session ID before `/feedback` returns one.

`docs/demo-script.md` budgets:

```text
0:00-0:20 problem and menu bar
0:20-0:55 orphan browser detection
0:55-1:25 ownership evidence
1:25-1:50 dirty/Unknown cleanup refusal
1:50-2:20 preview, CLI parity, confirm, receipt
2:20-2:45 deterministic offline architecture
2:45-3:00 Codex and GPT-5.6 contribution
```

- [ ] **Step 8: Run the complete release gate twice**

```bash
scripts/check.sh
scripts/check.sh
git status --short
```

Expected: both runs PASS with identical deterministic test results; the second run leaves no new tracked or untracked runtime artifact; Git status is clean except deliberately ignored `dist/` and local release evidence.

- [ ] **Step 9: Commit release evidence and documentation**

Commit sanitized, non-machine-secret evidence only:

```bash
git add .gitignore scripts/check.sh Tests/IntegrationTests/PerformancePrivacyTests.swift README.md docs/testing docs/build-week docs/demo-script.md artifacts/release/.gitignore
git commit -m "docs: add release gate and judge workflow"
```

---

## Spec Coverage Matrix

| Approved spec area | Implemented by |
| --- | --- |
| Product boundary and no transcript/task UI | Global constraints, Tasks 8-10, Task 12 privacy audit |
| Native App + CLI + unprivileged daemon | Tasks 6, 9, 11 |
| macOS runtime observations and partial capability | Task 2 |
| Codex/OpenClaw/Hermes identity-only enrichment | Task 8 |
| Resource Ownership Graph, provenance, confidence, PID reuse | Task 3 |
| Five Run states and six Finding kinds | Task 3 |
| Preview, blockers, 30-second token, revalidation, graceful execution | Tasks 4 and 7 |
| Dismissal until material evidence changes | Tasks 3, 7, and 9 |
| SQLite retention, receipts, corruption behavior, reset | Tasks 5-7 and 10 |
| Versioned Unix socket and stable JSON CLI | Tasks 1, 6, and 7 |
| Menu bar, Inspector, graph evidence, cleanup, receipts, settings | Tasks 9 and 10 |
| Deterministic no-account Demo Lab | Tasks 2 and 7 |
| LaunchAgent, signing, DMG, no-root packaging | Task 11 |
| Error degradation and stale/disconnected gating | Tasks 5, 6, 8, 9, and 10 |
| Performance, privacy, package-size, judge, and Build Week gates | Task 12 |

The optional sanitized Codex handoff is explicitly a stretch item in the approved spec and is not required for this MVP plan. Add it only through a separately reviewed follow-up spec after all gates above pass.

---

## Final Implementation Verification

After all task commits, run this final sequence from a clean checkout:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift package reset
scripts/check.sh
scripts/make-dmg.sh --app 'dist/Agent Ground Control.app' --output dist
test "$(stat -f%z dist/Agent-Ground-Control.dmg)" -lt 26214400
git status --short
```

Then perform the judge guide against the packaged app, not `.build/debug` binaries. Do not claim MVP completion unless:

- Demo Lab creates all four approved scenarios from real inert resources;
- UI and `agentctl --json` expose identical Run/Finding/evidence/plan IDs;
- Active, Unknown, heuristic, shared, PID-reused, stale, and dirty cases mutate nothing;
- an eligible orphan completes preview, token confirmation, revalidation, `SIGTERM`, post-scan, and immutable receipt;
- all Adapters degrade independently and persist only reduced identity metadata;
- the performance, package-size, persistence, and non-loopback network gates pass;
- the packaged LaunchAgent registers and unregisters through `SMAppService` without root.
