import Darwin
import Dispatch
import Foundation

package final class SignalWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceSignal?
    private var continuation: CheckedContinuation<Void, Never>?
    private var receivedSignal = false

    package init(signalNumber: Int32 = SIGINT) {
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
        self.source = source
        source.setEventHandler { [weak self] in self?.receiveSignal() }
        source.resume()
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
                DispatchSourceSignal?, CheckedContinuation<Void, Never>?
            ) in
            guard !receivedSignal else { return (nil, nil) }
            receivedSignal = true
            let state = (source, continuation)
            source = nil
            continuation = nil
            return state
        }
        state.0?.cancel()
        state.1?.resume()
    }

    deinit {
        let source = lock.withLock { self.source }
        source?.cancel()
    }
}
