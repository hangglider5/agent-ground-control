import Foundation

public protocol Clock: Sendable {
    var now: Date { get }
    func sleep(for duration: Duration) async throws
}

public struct SystemClock: Clock {
    public init() {}

    public var now: Date { Date() }

    public func sleep(for duration: Duration) async throws {
        try await ContinuousClock().sleep(for: duration)
    }
}

public final class TestClock: Clock, @unchecked Sendable {
    private struct Sleeper {
        let deadline: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var wallTime: Date
    private var sleepers: [Sleeper] = []

    public init(now: Date) {
        wallTime = now
    }

    public var now: Date {
        lock.withLock { wallTime }
    }

    var pendingSleeperCount: Int {
        lock.withLock { sleepers.count }
    }

    public func sleep(for duration: Duration) async throws {
        let interval = duration.timeInterval
        guard interval > 0 else { return }

        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                sleepers.append(
                    Sleeper(
                        deadline: wallTime.addingTimeInterval(interval),
                        continuation: continuation
                    ))
            }
        }
    }

    public func advance(by duration: Duration) {
        let ready = lock.withLock { () -> [Sleeper] in
            wallTime.addTimeInterval(duration.timeInterval)
            let ready = sleepers.filter { $0.deadline <= wallTime }
            sleepers.removeAll { $0.deadline <= wallTime }
            return ready
        }
        ready.forEach { $0.continuation.resume(returning: ()) }
    }
}

extension Duration {
    fileprivate var timeInterval: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
