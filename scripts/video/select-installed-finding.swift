import AppKit
import ApplicationServices
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"
let allowedTargets = [
    "orphan-eligible": "Orphan Browser, Eligible · Warning",
    "orphan-blocked": "Orphan Browser, Blocked · Warning",
    "dirty": "Dirty Worktree Risk, Blocked · Critical",
    "port-conflict": "Port Ownership Conflict, Blocked · Critical",
]
guard CommandLine.arguments.count == 2,
    let requestedLabel = allowedTargets[CommandLine.arguments[1]],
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
var matches: [AXUIElement] = []
var visited = 0
while !queue.isEmpty, visited < 1_500 {
    let (element, depth) = queue.removeFirst()
    visited += 1
    if [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
        .contains(where: { attribute($0, of: element) as? String == requestedLabel })
    {
        matches.append(element)
    }
    guard depth < 16,
        let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement]
    else { continue }
    queue.append(contentsOf: children.map { ($0, depth + 1) })
}
guard let initialMatch = matches.first else {
    FileHandle.standardError.write(Data("exact match count: 0\n".utf8))
    exit(2)
}

var candidate = initialMatch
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
        for _ in 0..<30 {
            usleep(100_000)
            if let windows = CGWindowListCopyWindowInfo(
                [.optionAll, .excludeDesktopElements], kCGNullWindowID
            ) as? [[CFString: Any]],
                windows.contains(where: {
                    ($0[kCGWindowOwnerPID] as? NSNumber)?.int32Value
                        == application.processIdentifier
                        && ($0[kCGWindowLayer] as? NSNumber)?.intValue == 0
                        && ($0[kCGWindowName] as? String) == "Ground Control Inspector"
                })
            {
                print("selected exact finding: \(requestedLabel)")
                exit(0)
            }
        }
        exit(4)
    }
    guard let parent = attribute(kAXParentAttribute, of: candidate),
        CFGetTypeID(parent) == AXUIElementGetTypeID()
    else { exit(3) }
    candidate = parent as! AXUIElement
}
exit(3)
