import AppKit
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"

guard
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable })
else {
    FileHandle.standardError.write(Data("installed Agent Ground Control is not running\n".utf8))
    exit(1)
}

guard application.activate(options: [.activateAllWindows]) else {
    FileHandle.standardError.write(Data("could not activate Agent Ground Control\n".utf8))
    exit(1)
}

print("activated installed Agent Ground Control")
