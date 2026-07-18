import OSLog

public struct RedactingLogger: Sendable {
    private let logger: Logger
    private let eventSink: (@Sendable (String) -> Void)?

    public init(
        category: String,
        eventSink: (@Sendable (String) -> Void)? = nil
    ) {
        logger = Logger(
            subsystem: "io.github.hangglider5.agent-ground-control",
            category: category
        )
        self.eventSink = eventSink
    }

    public func info(_ event: StaticString) {
        logger.info("\(event, privacy: .public)")
        eventSink?(String(describing: event))
    }

    public func error(_ event: StaticString) {
        logger.error("\(event, privacy: .public)")
        eventSink?(String(describing: event))
    }
}
