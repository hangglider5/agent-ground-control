import Foundation
import GroundControlModel
import SwiftUI

public struct ResourceGraphNode: Identifiable, Equatable, Sendable {
    public let edge: OwnershipEdge
    public let resource: Resource

    public var id: String {
        "\(edge.runID.rawValue):\(edge.resourceID.rawValue):\(edge.kind)"
    }

    public var title: String {
        switch resource {
        case .process(let process):
            "Process \(process.commandName)"
        case .port(let port):
            "Port \(port.port)"
        case .service(let service):
            "Service \(service.label)"
        case .browser(let browser):
            "\(browser.family) browser"
        case .worktree(let worktree):
            "Worktree \(URL(fileURLWithPath: worktree.rootPath).lastPathComponent)"
        }
    }

    public var detail: String {
        switch resource {
        case .process(let process):
            "PID \(process.identity.pid)"
        case .port(let port):
            "\(port.transport.uppercased()) \(port.localAddress)"
        case .service(let service):
            service.status
        case .browser(let browser):
            browser.externalSessionID.map { "Session \($0)" } ?? "Observed process"
        case .worktree(let worktree):
            worktree.isDirty ? "Dirty" : "Clean"
        }
    }

    public var confidenceLabel: String {
        switch edge.confidence {
        case .unknown: "Unknown confidence"
        case .heuristic: "Heuristic confidence"
        case .corroborated: "Corroborated confidence"
        case .verified: "Verified confidence"
        }
    }

    public var accessibilityDescription: String {
        "\(title), \(edge.kind), \(confidenceLabel)"
    }
}

public struct ResourceGraphView: View {
    private let nodes: [ResourceGraphNode]
    private let columns = [
        GridItem(.adaptive(minimum: 220), spacing: 12),
        GridItem(.adaptive(minimum: 220), spacing: 12),
    ]

    public init(nodes: [ResourceGraphNode]) {
        self.nodes = nodes
    }

    public var body: some View {
        if nodes.isEmpty {
            ContentUnavailableView(
                "No resource evidence",
                systemImage: "point.3.connected.trianglepath.dotted",
                description: Text("Generic runtime data remains available.")
            )
            .frame(maxWidth: .infinity, minHeight: 140)
        } else {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(nodes) { node in
                    ResourceNodeView(node: node)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                "Resource ownership: "
                    + nodes.map(\.accessibilityDescription).joined(separator: "; ")
            )
        }
    }
}

private struct ResourceNodeView: View {
    let node: ResourceGraphNode

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(markerColor)
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 4) {
                Text(node.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(node.detail) · \(node.edge.kind)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(node.confidenceLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 82, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.accessibilityDescription)
    }

    private var markerColor: Color {
        switch node.edge.confidence {
        case .unknown: .secondary
        case .heuristic: .orange
        case .corroborated: .blue
        case .verified: .green
        }
    }
}
