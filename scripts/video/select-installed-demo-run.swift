import AppKit
import ApplicationServices
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"
let allowedPrefixes = [
    "adapter-timeout": "demo:adapterTimeout:",
    "dirty-worktree": "demo:dirtyWorktree:",
    "orphan-browser": "demo:orphanBrowser:",
]
guard CommandLine.arguments.count == 2,
    let prefix = allowedPrefixes[CommandLine.arguments[1]],
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable })
else { exit(64) }

func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

var queue: [(AXUIElement, Int)] = [(AXUIElementCreateApplication(application.processIdentifier), 0)]
var target: AXUIElement?
var visited = 0
while !queue.isEmpty, visited < 1_500, target == nil {
    let (element, depth) = queue.removeFirst()
    visited += 1
    if [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
        .compactMap({ attribute($0, of: element) as? String })
        .contains(where: { $0.hasPrefix(prefix) })
    {
        target = element
        break
    }
    guard depth < 16,
        let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement]
    else { continue }
    queue.append(contentsOf: children.map { ($0, depth + 1) })
}
guard var candidate = target else { exit(2) }
guard
    let rawWindows = CGWindowListCopyWindowInfo(
        [.optionAll, .excludeDesktopElements], kCGNullWindowID
    ) as? [[CFString: Any]],
    let info = rawWindows.first(where: {
        ($0[kCGWindowOwnerPID] as? NSNumber)?.int32Value == application.processIdentifier
            && ($0[kCGWindowLayer] as? NSNumber)?.intValue == 0
    }),
    let dictionary = info[kCGWindowBounds] as? NSDictionary,
    let bounds = CGRect(dictionaryRepresentation: dictionary),
    abs(bounds.width - 880) <= 2,
    abs(bounds.height - 684) <= 2
else { exit(2) }
let sidebar = CGRect(x: bounds.minX, y: bounds.minY, width: 260, height: bounds.height)
for _ in 0..<8 {
    var ownerPID: pid_t = 0
    guard AXUIElementGetPid(candidate, &ownerPID) == .success,
        ownerPID == application.processIdentifier
    else { exit(3) }
    var actions: CFArray?
    if AXUIElementCopyActionNames(candidate, &actions) == .success,
        (actions as? [String])?.contains(kAXPressAction) == true,
        AXUIElementPerformAction(candidate, kAXPressAction as CFString) == .success
    {
        usleep(500_000)
        print("selected exact installed Demo run prefix: \(prefix)")
        exit(0)
    }
    if let rawPosition = attribute(kAXPositionAttribute, of: candidate),
        CFGetTypeID(rawPosition) == AXValueGetTypeID(),
        let rawSize = attribute(kAXSizeAttribute, of: candidate),
        CFGetTypeID(rawSize) == AXValueGetTypeID()
    {
        var position = CGPoint.zero
        var size = CGSize.zero
        if AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
            AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
            size.width > 0, size.height > 0
        {
            let point = CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
            if sidebar.contains(point),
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
            {
                down.post(tap: .cghidEventTap)
                usleep(50_000)
                up.post(tap: .cghidEventTap)
                usleep(500_000)
                print("selected exact installed Demo run prefix: \(prefix)")
                exit(0)
            }
        }
    }
    guard let parent = attribute(kAXParentAttribute, of: candidate),
        CFGetTypeID(parent) == AXUIElementGetTypeID()
    else { exit(3) }
    candidate = parent as! AXUIElement
}
exit(3)
