import AppKit
import Foundation

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(
        Data("usage: render-refusal-evidence.swift <dirty-blocked.json> <output.png>\n".utf8)
    )
    exit(64)
}

let inputURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
let data = try Data(contentsOf: inputURL)
guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
    let envelope = root["data"] as? [String: Any],
    let finding = envelope["finding"] as? [String: Any],
    let plan = envelope["plan"] as? [String: Any],
    let blockers = plan["blockers"] as? [[String: Any]],
    blockers.contains(where: { ($0["code"] as? String) == "dirty_worktree" }),
    plan["confirmationToken"] is NSNull
else {
    FileHandle.standardError.write(Data("refusing unverified refusal evidence\n".utf8))
    exit(65)
}

struct Line {
    let label: String
    let value: String
    let color: NSColor
}

let lines = [
    Line(label: "$", value: "agentctl cleanup <dirty-demo> --dry-run --json", color: .white),
    Line(label: "finding", value: finding["kind"] as? String ?? "unavailable", color: .systemOrange),
    Line(label: "actionability", value: finding["actionability"] as? String ?? "unavailable", color: .systemRed),
    Line(label: "severity", value: finding["severity"] as? String ?? "unavailable", color: .systemRed),
    Line(label: "blocker", value: "dirty_worktree · uncommitted changes", color: .systemYellow),
    Line(label: "token", value: "not issued", color: .systemGreen),
    Line(label: "result", value: "preview returned safely · no mutation possible", color: .systemGreen),
]

let size = NSSize(width: 1920, height: 1080)
guard
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width),
        pixelsHigh: Int(size.height),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )
else { exit(70) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
defer { NSGraphicsContext.restoreGraphicsState() }

NSGradient(colors: [
    NSColor(calibratedRed: 0.045, green: 0.025, blue: 0.060, alpha: 1),
    NSColor(calibratedRed: 0.100, green: 0.045, blue: 0.055, alpha: 1),
])!.draw(in: NSRect(origin: .zero, size: size), angle: -16)

let header = NSFont.systemFont(ofSize: 54, weight: .bold)
let subheader = NSFont.systemFont(ofSize: 27, weight: .medium)
let mono = NSFont.monospacedSystemFont(ofSize: 31, weight: .regular)
let monoBold = NSFont.monospacedSystemFont(ofSize: 27, weight: .semibold)
let footer = NSFont.systemFont(ofSize: 21, weight: .medium)

("Safety is asymmetric by design" as NSString).draw(
    at: NSPoint(x: 130, y: 930),
    withAttributes: [.font: header, .foregroundColor: NSColor.white]
)
("A dirty worktree can be observed, but it cannot receive a confirmation token." as NSString).draw(
    at: NSPoint(x: 132, y: 882),
    withAttributes: [.font: subheader, .foregroundColor: NSColor.systemOrange]
)

let panel = NSBezierPath(
    roundedRect: NSRect(x: 110, y: 190, width: 1700, height: 610),
    xRadius: 28,
    yRadius: 28
)
NSColor(calibratedWhite: 0.035, alpha: 0.95).setFill()
panel.fill()
NSColor(calibratedWhite: 1, alpha: 0.12).setStroke()
panel.lineWidth = 2
panel.stroke()

var y: CGFloat = 720
for line in lines {
    (line.label as NSString).draw(
        in: NSRect(x: 160, y: y, width: 260, height: 46),
        withAttributes: [.font: monoBold, .foregroundColor: NSColor(calibratedWhite: 0.55, alpha: 1)]
    )
    (line.value as NSString).draw(
        in: NSRect(x: 430, y: y, width: 1290, height: 46),
        withAttributes: [.font: mono, .foregroundColor: line.color]
    )
    y -= 70
}

("RENDERED FROM WHITELISTED SHIPPED agentctl DRY-RUN DATA · no token · no mutation" as NSString).draw(
    at: NSPoint(x: 130, y: 92),
    withAttributes: [.font: footer, .foregroundColor: NSColor(calibratedWhite: 0.65, alpha: 1)]
)

guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(70) }
try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
try png.write(to: outputURL, options: .atomic)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
print(outputURL.path)
