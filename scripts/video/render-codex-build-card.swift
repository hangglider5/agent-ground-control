import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else { exit(64) }
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let width = 1600
let height = 900
guard
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )
else { exit(1) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
defer { NSGraphicsContext.restoreGraphicsState() }

NSGradient(colors: [
    NSColor(calibratedRed: 0.025, green: 0.035, blue: 0.065, alpha: 1),
    NSColor(calibratedRed: 0.055, green: 0.075, blue: 0.12, alpha: 1),
])!.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -15)

func draw(_ value: String, rect: NSRect, font: NSFont, color: NSColor) {
    (value as NSString).draw(
        in: rect,
        withAttributes: [.font: font, .foregroundColor: color]
    )
}

draw(
    "BUILT WITH CODEX + GPT-5.6",
    rect: NSRect(x: 100, y: 785, width: 1400, height: 40),
    font: .monospacedSystemFont(ofSize: 25, weight: .semibold),
    color: .systemTeal
)
draw(
    "From agent interfaces to a tested native release",
    rect: NSRect(x: 100, y: 690, width: 1400, height: 75),
    font: .systemFont(ofSize: 50, weight: .bold),
    color: .white
)

let cards: [(String, String, String, NSColor)] = [
    ("01", "Research", "Codex, OpenClaw, and Hermes\nidentity surfaces", .systemBlue),
    ("02", "Implement", "Swift 6 · test-first\nsubagent-driven build", .systemPurple),
    ("03", "Review", "Independent architecture,\nsafety, and release passes", .systemOrange),
    ("04", "Verify", "Packaged DMG · idle profile\nnetwork and privacy gates", .systemGreen),
]

for (index, card) in cards.enumerated() {
    let x = 100 + CGFloat(index) * 365
    let path = NSBezierPath(roundedRect: NSRect(x: x, y: 285, width: 330, height: 330), xRadius: 26, yRadius: 26)
    NSColor(calibratedWhite: 0.08, alpha: 0.92).setFill()
    path.fill()
    card.3.withAlphaComponent(0.55).setStroke()
    path.lineWidth = 2
    path.stroke()
    draw(
        card.0, rect: NSRect(x: x + 28, y: 535, width: 80, height: 38),
        font: .monospacedSystemFont(ofSize: 23, weight: .bold), color: card.3)
    draw(
        card.1, rect: NSRect(x: x + 28, y: 460, width: 270, height: 55), font: .systemFont(ofSize: 34, weight: .bold),
        color: .white)
    draw(
        card.2, rect: NSRect(x: x + 28, y: 335, width: 275, height: 105),
        font: .systemFont(ofSize: 23, weight: .medium), color: NSColor(calibratedWhite: 0.76, alpha: 1))
}

draw(
    "Codex helped build it. The shipped runtime calls no LLM.",
    rect: NSRect(x: 100, y: 155, width: 1400, height: 45),
    font: .systemFont(ofSize: 29, weight: .semibold),
    color: .white
)
draw(
    "Native · deterministic · local-first",
    rect: NSRect(x: 100, y: 105, width: 1400, height: 35),
    font: .monospacedSystemFont(ofSize: 22, weight: .medium),
    color: NSColor(calibratedWhite: 0.56, alpha: 1)
)

guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(2) }
try png.write(to: destination, options: .atomic)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
print(destination.path)
