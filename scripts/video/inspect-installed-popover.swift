import AppKit
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"
guard CommandLine.arguments.count == 2,
    let requestedID = Int(CommandLine.arguments[1]),
    requestedID > 0,
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable }),
    let allWindows = CGWindowListCopyWindowInfo(
        [.optionAll, .excludeDesktopElements], kCGNullWindowID
    ) as? [[CFString: Any]],
    let window = allWindows.first(where: {
        ($0[kCGWindowNumber] as? NSNumber)?.intValue == requestedID
    }),
    (window[kCGWindowOwnerPID] as? NSNumber)?.int32Value == application.processIdentifier
else { exit(65) }

let onScreenIDs: Set<Int> = Set(
    (CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
    ) as? [[CFString: Any]] ?? [])
    .compactMap { ($0[kCGWindowNumber] as? NSNumber)?.intValue }
)
guard onScreenIDs.contains(requestedID) else {
    print("hidden")
    exit(0)
}
guard (window[kCGWindowLayer] as? NSNumber)?.intValue == 25,
    let dictionary = window[kCGWindowBounds] as? NSDictionary,
    let bounds = CGRect(dictionaryRepresentation: dictionary),
    abs(bounds.width - 416) <= 2,
    abs(bounds.height - 646) <= 2,
    bounds.minY >= 20,
    bounds.maxY <= 800
else {
    FileHandle.standardError.write(Data("visible window does not match reviewed popover geometry\n".utf8))
    exit(66)
}
print("visible")
