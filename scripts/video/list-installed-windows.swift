import AppKit
import Foundation

struct WindowInfo: Codable {
    let id: Int
    let layer: Int
    let title: String
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat
}

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"

guard
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable }),
    let rawWindows = CGWindowListCopyWindowInfo(
        [.optionAll, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[CFString: Any]]
else {
    exit(1)
}

let windows = rawWindows.compactMap { info -> WindowInfo? in
    guard
        let ownerPID = info[kCGWindowOwnerPID] as? NSNumber,
        ownerPID.int32Value == application.processIdentifier,
        let number = info[kCGWindowNumber] as? NSNumber,
        let layer = info[kCGWindowLayer] as? NSNumber,
        let boundsDictionary = info[kCGWindowBounds] as? NSDictionary,
        let bounds = CGRect(dictionaryRepresentation: boundsDictionary)
    else {
        return nil
    }
    return WindowInfo(
        id: number.intValue,
        layer: layer.intValue,
        title: info[kCGWindowName] as? String ?? "",
        x: bounds.origin.x,
        y: bounds.origin.y,
        width: bounds.width,
        height: bounds.height
    )
}

let data = try JSONEncoder().encode(windows)
print(String(decoding: data, as: UTF8.self))
