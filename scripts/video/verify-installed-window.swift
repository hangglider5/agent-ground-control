import AppKit
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"

guard CommandLine.arguments.count == 2,
    let requestedID = Int(CommandLine.arguments[1]),
    requestedID > 0
else {
    FileHandle.standardError.write(Data("usage: verify-installed-window.swift <window-id>\n".utf8))
    exit(64)
}

guard
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable }),
    let rawWindows = CGWindowListCopyWindowInfo(
        [.optionAll, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[CFString: Any]],
    let window = rawWindows.first(where: {
        ($0[kCGWindowNumber] as? NSNumber)?.intValue == requestedID
    }),
    let ownerPID = window[kCGWindowOwnerPID] as? NSNumber,
    ownerPID.int32Value == application.processIdentifier
else {
    FileHandle.standardError.write(
        Data("window does not belong to the exact installed Agent Ground Control process\n".utf8)
    )
    exit(65)
}

print("verified installed Agent Ground Control window \(requestedID)")
