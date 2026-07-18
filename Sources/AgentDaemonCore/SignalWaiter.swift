import Darwin
import Dispatch
import Foundation

package final class SignalWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [DispatchSourceSignal]
    private var continuation: CheckedContinuation<Void, Never>?
    private var receivedSignal = false

    package convenience init(signalNumber: Int32) {
        self.init(signalNumbers: [signalNumber])
    }

    package init(signalNumbers: [Int32] = [SIGINT, SIGTERM]) {
        let signalNumbers = Array(Set(signalNumbers)).sorted()
        precondition(!signalNumbers.isEmpty)
        for signalNumber in signalNumbers {
            signal(signalNumber, SIG_IGN)
        }
        sources = signalNumbers.map {
            DispatchSource.makeSignalSource(signal: $0, queue: .global())
        }
        for source in sources {
            source.setEventHandler { [weak self] in self?.receiveSignal() }
            source.resume()
        }
    }

    package var hasReceivedSignal: Bool { lock.withLock { receivedSignal } }

    package func waitForInterrupt() async {
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock { () -> Bool in
                guard !receivedSignal else { return true }
                self.continuation = continuation
                return false
            }
            if shouldResume { continuation.resume() }
        }
    }

    private func receiveSignal() {
        let state = lock.withLock {
            () -> (
                [DispatchSourceSignal], CheckedContinuation<Void, Never>?
            ) in
            guard !receivedSignal else { return ([], nil) }
            receivedSignal = true
            let state = (sources, continuation)
            sources.removeAll()
            continuation = nil
            return state
        }
        state.0.forEach { $0.cancel() }
        state.1?.resume()
    }

    deinit {
        let sources = lock.withLock { self.sources }
        sources.forEach { $0.cancel() }
    }
}
