import OSLog

public struct RedactingLogger: Sendable {
    private let logger: Logger

    public init(category: String) {
        logger = Logger(
            subsystem: "io.github.hangglider5.agent-ground-control",
            category: category
        )
    }

    public func info(_ event: StaticString) {
        logger.info("\(event, privacy: .public)")
    }

    public func error(_ event: StaticString) {
        logger.error("\(event, privacy: .public)")
    }
}
