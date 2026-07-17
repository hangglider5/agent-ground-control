import GroundControlModel
import SwiftUI

public struct ReceiptsView: View {
    private let receipts: [ActionReceipt]
    private let compact: Bool

    public init(receipts: [ActionReceipt], compact: Bool = false) {
        self.receipts = receipts
        self.compact = compact
    }

    public var body: some View {
        if receipts.isEmpty {
            ContentUnavailableView("No receipts", systemImage: "checkmark.seal")
        } else if compact {
            receipt(receipts[0])
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(receipts) { receipt($0) }
                }
                .padding(24)
            }
        }
    }

    private func receipt(_ receipt: ActionReceipt) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    receipt.outcome.rawValue.replacingOccurrences(of: "_", with: " ").capitalized,
                    systemImage: receipt.outcome == .succeeded ? "checkmark.seal.fill" : "exclamationmark.triangle"
                )
                .font(.headline)
                LabeledContent("Time", value: receipt.createdAt.formatted())
                LabeledContent("Finding", value: receipt.findingID.rawValue)
                LabeledContent("Plan", value: receipt.planID.rawValue)
                LabeledContent(
                    "Post-action snapshot",
                    value: receipt.postActionSnapshotID?.rawValue ?? "Unavailable"
                )
                Divider()
                Text("Operations").font(.headline)
                if receipt.operationResults.isEmpty {
                    Text("No operations were attempted.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(receipt.operationResults.enumerated()), id: \.offset) { _, result in
                        Label(
                            "\(Self.operationStatusLabel(result.status)): \(CleanupPreviewView.operationDescription(result.operation))"
                                + (result.errorCode.map { " · \($0)" } ?? ""),
                            systemImage: Self.operationStatusSymbol(result.status)
                        )
                    }
                }
                Text("Preconditions").font(.headline)
                if receipt.preconditionResults.isEmpty {
                    Text("All preconditions passed.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(receipt.preconditionResults.enumerated()), id: \.offset) { _, result in
                        Text(result.message)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func operationStatusLabel(_ status: OperationResultStatus) -> String {
        switch status {
        case .completed: "Completed"
        case .failed: "Failed"
        case .skipped: "Skipped"
        }
    }

    private static func operationStatusSymbol(_ status: OperationResultStatus) -> String {
        switch status {
        case .completed: "checkmark.circle"
        case .failed: "xmark.circle"
        case .skipped: "forward.end.circle"
        }
    }
}
