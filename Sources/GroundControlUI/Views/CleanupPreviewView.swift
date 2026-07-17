import GroundControlModel
import SwiftUI

public struct CleanupPreviewView: View {
    @ObservedObject private var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        GroupBox("Cleanup preview") {
            VStack(alignment: .leading, spacing: 14) {
                switch model.actionState {
                case .idle:
                    Text("Choose Preview cleanup to request a fresh, read-only plan.")
                        .foregroundStyle(.secondary)
                case .loadingPreview:
                    ProgressView("Requesting a fresh plan…")
                case .preview(let envelope, let secondsRemaining):
                    preview(envelope: envelope, secondsRemaining: secondsRemaining)
                case .confirming:
                    if let plan = model.actionPlanEvidence {
                        preview(
                            envelope: PlanEnvelope(plan: plan, confirmationToken: nil),
                            secondsRemaining: 0,
                            confirmationInFlight: true
                        )
                    }
                    ProgressView("Applying the confirmed plan…")
                case .dismissing:
                    ProgressView("Dismissing until evidence changes…")
                case .completed(let receipt):
                    ReceiptsView(receipts: [receipt], compact: true)
                case .failed(let failure):
                    Label(failure.message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func preview(
        envelope: PlanEnvelope,
        secondsRemaining: Int,
        confirmationInFlight: Bool = false
    ) -> some View {
        let plan = envelope.plan
        LabeledContent("Snapshot", value: plan.snapshotID.rawValue)
        LabeledContent(
            confirmationInFlight ? "Confirmation" : "Expires",
            value: confirmationInFlight ? "In progress" : "\(secondsRemaining)s"
        )

        section("Affected resources") {
            if plan.affectedResourceIDs.isEmpty {
                Text("None")
            } else {
                ForEach(plan.affectedResourceIDs, id: \.self) { Text($0.rawValue) }
            }
        }

        section("Ordered operations") {
            if plan.operations.isEmpty {
                Text("No operations")
            } else {
                ForEach(Array(plan.operations.enumerated()), id: \.offset) { index, operation in
                    Text("\(index + 1). \(Self.operationDescription(operation))")
                }
            }
        }

        section("Blockers") {
            if plan.blockers.isEmpty {
                Label("No blockers in this snapshot", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            } else {
                ForEach(Array(plan.blockers.enumerated()), id: \.offset) { _, blocker in
                    Label(blocker.message, systemImage: "hand.raised.fill")
                        .foregroundStyle(.orange)
                }
            }
        }

        section("What is not changed") {
            Text("Worktree files, source code, credentials, and unrelated processes are not changed.")
                .foregroundStyle(.secondary)
        }

        if plan.blockers.isEmpty {
            Button("Confirm cleanup") {
                Task { await model.confirmCleanup() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canConfirmCleanup)
            .help(confirmHelp)
        }
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            content()
        }
    }

    private var confirmHelp: String {
        if case .confirming = model.actionState { return "Confirmation is in progress" }
        if model.connectionState != .connected { return "Daemon is disconnected" }
        if model.isSnapshotStale { return "Snapshot is stale" }
        if model.actionState.confirmationToken == nil { return "Confirmation expired" }
        return "Apply only the operations shown above"
    }

    static func operationDescription(_ operation: PlannedOperation) -> String {
        switch operation {
        case .agentControl(let agent, let action, let profile, let identity):
            return "\(agent.rawValue) \(action) · \(profile ?? "default") · PID \(identity.pid)"
        case .launchctl(let label, let action):
            return "launchctl \(action) · \(label)"
        case .terminate(let identity):
            return "Terminate PID \(identity.pid) (identity revalidated)"
        }
    }
}
