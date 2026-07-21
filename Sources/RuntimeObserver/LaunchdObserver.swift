import Darwin
import Foundation
import SystemSupport

public struct LaunchdObserver: LaunchdObserving {
    private let runner: any CommandRunning
    private let uid: uid_t

    public init(runner: any CommandRunning = CommandRunner(), uid: uid_t = getuid()) {
        self.runner = runner
        self.uid = uid
    }

    public func scan() async throws -> [ServiceObservation] {
        let result = try await runner.run(
            CommandRequest(
                executable: "/bin/launchctl",
                arguments: ["list"],
                environment: [:],
                timeout: .seconds(1),
                maximumOutputBytes: 512 * 1_024
            ))
        return Self.parsePrint(String(decoding: result.stdout, as: UTF8.self))
    }

    public static func parsePrint(
        _ output: String,
        onTokenizedLine: () -> Void = {}
    ) -> [ServiceObservation] {
        var servicesByLabel: [String: ServiceObservation] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard
                line.contains("ai.openclaw.")
                    || line.contains("io.github.hangglider5.agent-ground-control.agentd")
            else { continue }
            onTokenizedLine()
            let tokens = line.split(whereSeparator: \.isWhitespace).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'=,;{}>"))
            }
            guard let label = tokens.first(where: isSupportedLabel) else { continue }
            let pid = tokens.first.flatMap(Int32.init).flatMap { $0 > 0 ? $0 : nil }
            servicesByLabel[label] = ServiceObservation(
                label: label,
                status: pid == nil ? "loaded" : "running",
                ownerPID: pid
            )
        }
        return servicesByLabel.values.sorted { $0.label < $1.label }
    }

    private static func isSupportedLabel(_ label: String) -> Bool {
        if label == "ai.openclaw.gateway"
            || label == "io.github.hangglider5.agent-ground-control.agentd"
        {
            return true
        }
        let prefix = "ai.openclaw."
        guard label.hasPrefix(prefix) else { return false }
        let profile = label.dropFirst(prefix.count)
        return !profile.isEmpty
            && profile.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
    }
}
