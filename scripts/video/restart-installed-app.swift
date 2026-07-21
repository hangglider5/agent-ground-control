import AppKit
import Foundation

let appURL = URL(fileURLWithPath: "/Applications/Agent Ground Control.app")
let expectedExecutable =
    appURL
    .appendingPathComponent("Contents/MacOS/GroundControlApp").path
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"

if let running =
    NSRunningApplication
    .runningApplications(withBundleIdentifier: bundleIdentifier)
    .first(where: { $0.executableURL?.path == expectedExecutable })
{
    guard running.terminate() else { exit(1) }
    let deadline = Date().addingTimeInterval(5)
    while !running.isTerminated, Date() < deadline { usleep(100_000) }
    guard running.isTerminated else { exit(2) }
}

let semaphore = DispatchSemaphore(value: 0)
var openError: Error?
NSWorkspace.shared.openApplication(
    at: appURL,
    configuration: NSWorkspace.OpenConfiguration()
) { _, error in
    openError = error
    semaphore.signal()
}
guard semaphore.wait(timeout: .now() + 10) == .success,
    openError == nil
else { exit(3) }
FileHandle.standardOutput.write(Data("restarted exact installed Agent Ground Control app\n".utf8))
