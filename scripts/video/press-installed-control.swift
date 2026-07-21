import AppKit
import ApplicationServices
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"
let allowedLabels = Set([
    "Start simulated suite",
    "Stop simulated suite",
    "Refresh status",
    "Preview cleanup…",
])

guard CommandLine.arguments.count == 2,
    allowedLabels.contains(CommandLine.arguments[1]),
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable })
else { exit(64) }
let requestedLabel = CommandLine.arguments[1]

func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func exactMatches(in root: AXUIElement) -> [AXUIElement] {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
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
    return matches
}

func pressAppOwnedAncestor(_ element: AXUIElement) -> Bool {
    var candidate = element
    for _ in 0..<8 {
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(candidate, &ownerPID) == .success,
            ownerPID == application.processIdentifier
        else { return false }
        var actions: CFArray?
        if AXUIElementCopyActionNames(candidate, &actions) == .success,
            (actions as? [String])?.contains(kAXPressAction) == true,
            AXUIElementPerformAction(candidate, kAXPressAction as CFString) == .success
        {
            return true
        }
        guard let parent = attribute(kAXParentAttribute, of: candidate),
            CFGetTypeID(parent) == AXUIElementGetTypeID()
        else { return false }
        candidate = parent as! AXUIElement
    }
    return false
}

guard application.activate(options: [.activateAllWindows]) else { exit(1) }
usleep(400_000)
let app = AXUIElementCreateApplication(application.processIdentifier)
guard exactMatches(in: app).contains(where: pressAppOwnedAncestor) else {
    FileHandle.standardError.write(Data("exact enabled App-owned control is unavailable\n".utf8))
    exit(2)
}
print("pressed exact installed control: \(requestedLabel)")
