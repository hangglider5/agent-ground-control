import AppKit

@MainActor
private final class BackdropDelegate: NSObject, NSApplicationDelegate {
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

        NSApp.setActivationPolicy(.accessory)
        windows = NSScreen.screens.map { screen in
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
