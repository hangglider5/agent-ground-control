import AppKit
import ApplicationServices
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
guard CommandLine.arguments == [CommandLine.arguments[0], "Open Inspector"],
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: "io.github.hangglider5.agent-ground-control")
        .first(where: { $0.executableURL?.path == expectedExecutable }),
    let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[CFString: Any]],
    let popover = windows.first(where: {
        ($0[kCGWindowOwnerPID] as? NSNumber)?.int32Value == application.processIdentifier
            && ($0[kCGWindowLayer] as? NSNumber)?.intValue == 25
    }),
    let boundsDictionary = popover[kCGWindowBounds] as? NSDictionary,
    let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
    abs(bounds.width - 416) <= 2,
    abs(bounds.height - 646) <= 2
else { exit(64) }

let point = CGPoint(x: bounds.minX + 326, y: bounds.minY + 608)
var element: AXUIElement?
guard
    AXUIElementCopyElementAtPosition(
        AXUIElementCreateSystemWide(),
        Float(point.x),
        Float(point.y),
        &element
    ) == .success, let element
else { exit(2) }
var ownerPID: pid_t = 0
guard AXUIElementGetPid(element, &ownerPID) == .success,
    ownerPID == application.processIdentifier
else { exit(2) }

guard
    let down = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseDown,
        mouseCursorPosition: point,
        mouseButton: .left
    ),
    let up = CGEvent(
        mouseEventSource: nil,
        mouseType: .leftMouseUp,
        mouseCursorPosition: point,
        mouseButton: .left
    )
else { exit(3) }
down.post(tap: .cghidEventTap)
usleep(50_000)
up.post(tap: .cghidEventTap)
FileHandle.standardOutput.write(Data("selected verified Open Inspector popover button\n".utf8))
