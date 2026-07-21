import AppKit
import GroundControlUI
import LocalProtocol
import SwiftUI
import SystemSupport

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            let paths = try GroundControlPaths.live()
            let client = DaemonClient(socketURL: paths.socketURL)
            let model = AppModel(client: client, databaseURL: paths.databaseURL)
            menuBarController = MenuBarController(model: model)
        } catch {
            NSApp.presentError(error)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarController?.stop()
    }
}

@main
struct GroundControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
