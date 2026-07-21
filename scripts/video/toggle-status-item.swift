import AppKit
import ApplicationServices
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
    FileHandle.standardError.write(Data("exact installed Agent Ground Control process is unavailable\n".utf8))
    exit(1)
}

func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
        return nil
    }
    return value
}

func stringAttribute(_ name: String, of element: AXUIElement) -> String? {
    attribute(name, of: element) as? String
}

func frame(of element: AXUIElement) -> CGRect? {
    guard let positionValue = attribute(kAXPositionAttribute, of: element),
        let sizeValue = attribute(kAXSizeAttribute, of: element),
        CFGetTypeID(positionValue) == AXValueGetTypeID(),
        CFGetTypeID(sizeValue) == AXValueGetTypeID()
    else { return nil }
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    else { return nil }
    return CGRect(origin: position, size: size)
}

let root = AXUIElementCreateApplication(application.processIdentifier)
var queue = [root]
var target: AXUIElement?
var inspected = 0
while !queue.isEmpty, inspected < 5_000, target == nil {
    let element = queue.removeFirst()
    inspected += 1
    let role = stringAttribute(kAXRoleAttribute, of: element)
    let subrole = stringAttribute(kAXSubroleAttribute, of: element)
    let labels = [
        stringAttribute(kAXTitleAttribute, of: element),
        stringAttribute(kAXDescriptionAttribute, of: element),
        stringAttribute(kAXHelpAttribute, of: element),
    ].compactMap { $0 }
    if role == kAXMenuBarItemRole,
        subrole == "AXMenuExtra",
        labels.contains(where: { $0.hasPrefix("Agent Ground Control,") }),
        let itemFrame = frame(of: element),
        itemFrame.minY >= 0,
        itemFrame.maxY <= 40,
        itemFrame.width > 0,
        itemFrame.width <= 80,
        itemFrame.height > 0,
        itemFrame.height <= 32
    {
        target = element
        break
    }
    if let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] {
        queue.append(contentsOf: children)
    }
}

guard let target else {
    FileHandle.standardError.write(Data("verified Agent Ground Control menu-extra item is unavailable\n".utf8))
    exit(2)
}

var actions: CFArray?
guard AXUIElementCopyActionNames(target, &actions) == .success,
    let actionNames = actions as? [String],
    actionNames.contains(kAXPressAction),
    AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
else {
    FileHandle.standardError.write(Data("could not press verified Agent Ground Control menu-extra item\n".utf8))
    exit(3)
}

FileHandle.standardOutput.write(Data("toggled verified Agent Ground Control status item\n".utf8))
