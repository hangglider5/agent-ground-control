import AppKit
import ApplicationServices
import Foundation

let expectedExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
let bundleIdentifier = "io.github.hangglider5.agent-ground-control"
let destinations = Set(["Overview", "All Findings", "Action Receipts", "Demo Lab", "Settings"])

guard CommandLine.arguments.count == 2,
    destinations.contains(CommandLine.arguments[1]),
    let application =
        NSRunningApplication
        .runningApplications(withBundleIdentifier: bundleIdentifier)
        .first(where: { $0.executableURL?.path == expectedExecutable })
else {
    FileHandle.standardError.write(Data("usage: select-installed-sidebar.swift <allowed destination>\n".utf8))
    exit(64)
}
let destination = CommandLine.arguments[1]

func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func findExactLabels(in root: AXUIElement, label: String) -> [AXUIElement] {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    var matches: [AXUIElement] = []
    while !queue.isEmpty, visited < 1_500 {
        let (element, depth) = queue.removeFirst()
        visited += 1
        for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if attribute(name, of: element) as? String == label {
                matches.append(element)
                break
            }
        }
        guard depth < 16,
            let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement]
        else { continue }
        queue.append(contentsOf: children.map { ($0, depth + 1) })
    }
    return matches
}

func verifiedWindowBounds() -> CGRect? {
    guard
        let rawWindows = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[CFString: Any]]
    else { return nil }
    return rawWindows.compactMap { info -> CGRect? in
        guard
            (info[kCGWindowOwnerPID] as? NSNumber)?.int32Value == application.processIdentifier,
            (info[kCGWindowLayer] as? NSNumber)?.intValue == 0,
            let dictionary = info[kCGWindowBounds] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: dictionary),
            abs(bounds.width - 880) <= 2,
            abs(bounds.height - 684) <= 2
        else { return nil }
        return bounds
    }.first
}

func pressOrClick(_ element: AXUIElement, allowedRect: CGRect) -> Bool {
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
                if allowedRect.contains(point),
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
                    return true
                }
            }
        }
        guard let parent = attribute(kAXParentAttribute, of: candidate),
            CFGetTypeID(parent) == AXUIElementGetTypeID()
        else { return false }
        candidate = parent as! AXUIElement
    }
    return false
}

guard application.activate(options: [.activateAllWindows]) else { exit(1) }
usleep(500_000)
let appElement = AXUIElementCreateApplication(application.processIdentifier)
guard let bounds = verifiedWindowBounds() else { exit(2) }
let sidebarRect = CGRect(x: bounds.minX, y: bounds.minY, width: 260, height: bounds.height)
guard
    findExactLabels(in: appElement, label: destination).contains(where: {
        pressOrClick($0, allowedRect: sidebarRect)
    })
else { exit(3) }

for _ in 0..<30 {
    usleep(100_000)
    guard
        let rawWindows = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[CFString: Any]]
    else { continue }
    if rawWindows.contains(where: {
        ($0[kCGWindowOwnerPID] as? NSNumber)?.int32Value == application.processIdentifier
            && ($0[kCGWindowLayer] as? NSNumber)?.intValue == 0
            && ($0[kCGWindowName] as? String) == destination
    }) {
        print("selected exact sidebar destination: \(destination)")
        exit(0)
    }
}
FileHandle.standardError.write(Data("destination did not become visible\n".utf8))
exit(4)
