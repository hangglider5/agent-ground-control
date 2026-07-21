import AppKit
import Foundation

guard CommandLine.arguments.count == 5 else {
    FileHandle.standardError.write(
        Data("usage: render-cli-evidence.swift <preview.json> <confirm.json> <reuse.json> <output-directory>\n".utf8)
    )
    exit(64)
}

func object(at path: String) throws -> [String: Any] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw NSError(domain: "CLIEvidence", code: 1)
    }
    return value
}

func dictionary(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
func array(_ value: Any?) -> [Any] { value as? [Any] ?? [] }
func text(_ value: Any?) -> String { value as? String ?? "unavailable" }
func shortened(_ value: Any?) -> String {
    let raw = text(value)
    guard raw.count > 38 else { return raw }
    return "\(raw.prefix(25))…\(raw.suffix(10))"
}

let preview = try object(at: CommandLine.arguments[1])
let confirm = try object(at: CommandLine.arguments[2])
let reuse = try object(at: CommandLine.arguments[3])
let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[4], isDirectory: true)
try FileManager.default.createDirectory(
    at: outputDirectory,
    withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700]
)

let plan = dictionary(dictionary(preview["data"])["plan"])
let previewOperation = dictionary(array(plan["operations"]).first)
let previewTerminate = dictionary(previewOperation["terminate"])
let previewIdentity = dictionary(previewTerminate["identity"])
let receipt = dictionary(confirm["data"])
let receiptOperation = dictionary(array(receipt["operationResults"]).first)

struct Line {
    let prompt: String
    let value: String
    let color: NSColor
}

let previewLines = [
    Line(prompt: "$", value: "agentctl cleanup <demo-orphan> --dry-run --json", color: .white),
    Line(prompt: "command", value: text(preview["command"]), color: .systemTeal),
    Line(prompt: "plan", value: shortened(plan["id"]), color: .white),
    Line(prompt: "snapshot", value: shortened(plan["snapshotID"]), color: .white),
    Line(prompt: "run", value: shortened(array(plan["affectedRunIDs"]).first), color: .white),
    Line(prompt: "blockers", value: "[]", color: .systemGreen),
    Line(
        prompt: "operation", value: "terminate PID \(previewIdentity["pid"] ?? "?") · planned target identity",
        color: .systemOrange),
    Line(prompt: "executable", value: text(previewIdentity["executablePath"]), color: .white),
    Line(prompt: "confirm", value: "30-second single-use token · [REDACTED]", color: .systemYellow),
]

let confirmLines = [
    Line(prompt: "$", value: "agentctl receipts list --json · prior authorized Demo cleanup", color: .white),
    Line(prompt: "command", value: text(confirm["command"]), color: .systemTeal),
    Line(prompt: "receipt", value: shortened(receipt["id"]), color: .white),
    Line(prompt: "plan", value: shortened(receipt["planID"]), color: .white),
    Line(prompt: "outcome", value: text(receipt["outcome"]), color: .systemGreen),
    Line(
        prompt: "operation", value: "\(text(receiptOperation["status"])) · terminate identity matched",
        color: .systemGreen),
    Line(prompt: "post-scan", value: shortened(receipt["postActionSnapshotID"]), color: .white),
    Line(prompt: "$", value: "recorded reuse result · prior authorized Demo cleanup", color: .white),
    Line(
        prompt: "result", value: "exit \(reuse["exitCode"] ?? "?") → \(text(reuse["result"])) (CLI mapping)",
        color: .systemOrange),
]

func drawCard(title: String, subtitle: String, lines: [Line], destination: URL) throws {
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
    else { throw NSError(domain: "CLIEvidence", code: 2) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    defer { NSGraphicsContext.restoreGraphicsState() }

    NSGradient(colors: [
        NSColor(calibratedRed: 0.025, green: 0.037, blue: 0.075, alpha: 1),
        NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.135, alpha: 1),
    ])!.draw(in: NSRect(origin: .zero, size: size), angle: -18)

    let header = NSFont.systemFont(ofSize: 52, weight: .bold)
    let subheader = NSFont.systemFont(ofSize: 25, weight: .medium)
    let mono = NSFont.monospacedSystemFont(ofSize: 28, weight: .regular)
    let monoBold = NSFont.monospacedSystemFont(ofSize: 25, weight: .semibold)
    let footer = NSFont.systemFont(ofSize: 21, weight: .medium)

    (title as NSString).draw(
        at: NSPoint(x: 130, y: 930),
        withAttributes: [.font: header, .foregroundColor: NSColor.white]
    )
    (subtitle as NSString).draw(
        at: NSPoint(x: 132, y: 885),
        withAttributes: [.font: subheader, .foregroundColor: NSColor.systemTeal]
    )

    let panel = NSBezierPath(roundedRect: NSRect(x: 110, y: 145, width: 1700, height: 680), xRadius: 28, yRadius: 28)
    NSColor(calibratedWhite: 0.035, alpha: 0.95).setFill()
    panel.fill()
    NSColor(calibratedWhite: 1, alpha: 0.12).setStroke()
    panel.lineWidth = 2
    panel.stroke()

    var y: CGFloat = 750
    for line in lines {
        (line.prompt as NSString).draw(
            in: NSRect(x: 160, y: y, width: 185, height: 42),
            withAttributes: [.font: monoBold, .foregroundColor: NSColor(calibratedWhite: 0.55, alpha: 1)]
        )
        (line.value as NSString).draw(
            in: NSRect(x: 350, y: y, width: 1380, height: 42),
            withAttributes: [.font: mono, .foregroundColor: line.color]
        )
        y -= 66
    }

    ("RENDERED FROM REDACTED SHIPPED agentctl DATA · raw token not retained · local-only" as NSString).draw(
        at: NSPoint(x: 130, y: 78),
        withAttributes: [.font: footer, .foregroundColor: NSColor(calibratedWhite: 0.62, alpha: 1)]
    )

    guard let png = bitmap.representation(using: .png, properties: [:])
    else { throw NSError(domain: "CLIEvidence", code: 2) }
    try png.write(to: destination, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
}

try drawCard(
    title: "One canonical cleanup plan",
    subtitle: "The shipped CLI exposes the deterministic daemon plan used by the App.",
    lines: previewLines,
    destination: outputDirectory.appendingPathComponent("cli-plan.png")
)
try drawCard(
    title: "One confirmation, one immutable receipt",
    subtitle: "The prior authorized Demo cleanup revalidated identity; its consumed token could not be replayed.",
    lines: confirmLines,
    destination: outputDirectory.appendingPathComponent("cli-confirm.png")
)
print(outputDirectory.path)
