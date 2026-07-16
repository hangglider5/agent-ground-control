import Foundation
import SystemSupport

public actor AdapterCircuitBreaker {
    private let failureThreshold: Int
    private let failureWindow: TimeInterval
    private let openDuration: TimeInterval
    private let clock: any Clock
    private var failures: [Date] = []
    private var openUntil: Date?

    public init(
        failureThreshold: Int = 3,
        failureWindow: Duration = .seconds(60),
        openDuration: Duration = .seconds(60),
        clock: any Clock = SystemClock()
    ) {
        precondition(failureThreshold > 0)
        self.failureThreshold = failureThreshold
        self.failureWindow = failureWindow.timeInterval
        self.openDuration = openDuration.timeInterval
        self.clock = clock
    }

    public func shouldProbe() -> Bool {
        guard let openUntil else { return true }
        if clock.now >= openUntil {
            self.openUntil = nil
            failures.removeAll()
            return true
        }
        return false
    }

    public func recordFailure() {
        let now = clock.now
        failures.removeAll { now.timeIntervalSince($0) >= failureWindow }
        failures.append(now)
        if failures.count >= failureThreshold {
            openUntil = now.addingTimeInterval(openDuration)
        }
    }

    public func recordSuccess() {
        failures.removeAll()
        openUntil = nil
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
