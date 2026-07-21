import AppKit

private struct TargetWindow: Codable {
    let id: Int
    let title: String
    let width: CGFloat
    let height: CGFloat
}

@MainActor
private final class BackdropDelegate: NSObject, NSApplicationDelegate {
    private let expectedExecutable =
        "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
    private let targetBundleIdentifier = "io.github.hangglider5.agent-ground-control"
    private let targetWindowInfoURL = URL(
        fileURLWithPath: "/private/tmp/agc-installed-window.json"
    )
    private var windows: [NSWindow] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard
            let imagePath = Bundle.main.path(
                forResource: "recording-backdrop",
                ofType: "png"
            ),
            let image = NSImage(contentsOfFile: imagePath)
        else {
            NSApp.terminate(nil)
            return
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            NSApp.terminate(nil)
            return
        }
        guard let targetWindow = targetWindow() else {
            NSApp.terminate(nil)
            return
        }
        do {
            let data = try JSONEncoder().encode(targetWindow)
            try data.write(to: targetWindowInfoURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: targetWindowInfoURL.path
            )
        } catch {
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.accessory)
        windows = [screen].map { screen in
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.level = NSWindow.Level(
                rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            )
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.ignoresMouseEvents = true
            window.isOpaque = true
            window.backgroundColor = .black

            let imageView = NSImageView(frame: window.contentView?.bounds ?? .zero)
            imageView.autoresizingMask = [.width, .height]
            imageView.image = image
            imageView.imageScaling = .scaleProportionallyUpOrDown
            window.contentView = imageView
            window.orderFrontRegardless()
            return window
        }
    }

    private func targetWindow() -> TargetWindow? {
        guard
            let application =
                NSRunningApplication
                .runningApplications(withBundleIdentifier: targetBundleIdentifier)
                .first(where: { $0.executableURL?.path == expectedExecutable }),
            let windowInfo = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[CFString: Any]]
        else {
            return nil
        }

        return windowInfo.compactMap { info -> TargetWindow? in
            guard
                let ownerPID = info[kCGWindowOwnerPID] as? NSNumber,
                ownerPID.int32Value == application.processIdentifier,
                let layer = info[kCGWindowLayer] as? NSNumber,
                layer.intValue == 0,
                let number = info[kCGWindowNumber] as? NSNumber,
                let boundsDictionary = info[kCGWindowBounds] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                bounds.width >= 500,
                bounds.height >= 400
            else {
                return nil
            }
            return TargetWindow(
                id: number.intValue,
                title: info[kCGWindowName] as? String ?? "",
                width: bounds.width,
                height: bounds.height
            )
        }
        .max(by: { $0.width * $0.height < $1.width * $1.height })
    }
}

@main
private enum RecordingBackdropApp {
    static func main() {
        let application = NSApplication.shared
        let delegate = BackdropDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
