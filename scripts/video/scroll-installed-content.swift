import AppKit
import ApplicationServices
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"
guard CommandLine.arguments.count == 3,
    ["up", "down"].contains(CommandLine.arguments[1]),
    let lines = Int32(CommandLine.arguments[2]),
    (1...20).contains(lines),
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable }),
    let windows = CGWindowListCopyWindowInfo(
        [.optionAll, .excludeDesktopElements], kCGNullWindowID
    ) as? [[CFString: Any]],
    let info = windows.first(where: {
        ($0[kCGWindowOwnerPID] as? NSNumber)?.int32Value == application.processIdentifier
            && ($0[kCGWindowLayer] as? NSNumber)?.intValue == 0
    }),
    let dictionary = info[kCGWindowBounds] as? NSDictionary,
    let bounds = CGRect(dictionaryRepresentation: dictionary),
    abs(bounds.width - 880) <= 2,
    abs(bounds.height - 684) <= 2
else { exit(64) }

guard application.activate(options: [.activateAllWindows]) else { exit(1) }
usleep(300_000)
let point = CGPoint(x: bounds.minX + 620, y: bounds.minY + 360)
var element: AXUIElement?
guard
    AXUIElementCopyElementAtPosition(
        AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element
    ) == .success, let element
else { exit(2) }
var ownerPID: pid_t = 0
guard AXUIElementGetPid(element, &ownerPID) == .success,
    ownerPID == application.processIdentifier
else { exit(2) }

CGWarpMouseCursorPosition(point)
let delta = CommandLine.arguments[1] == "down" ? -lines : lines
guard
    let event = CGEvent(
        scrollWheelEvent2Source: nil,
        units: .line,
        wheelCount: 1,
        wheel1: delta,
        wheel2: 0,
        wheel3: 0
    )
else { exit(3) }
event.post(tap: .cghidEventTap)
print("scrolled exact installed content \(CommandLine.arguments[1]) \(lines) lines")
