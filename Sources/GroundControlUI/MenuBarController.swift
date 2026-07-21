import AppKit
import Combine
import GroundControlModel
import OSLog
import SwiftUI

@MainActor
public final class MenuBarController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let model: AppModel
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let terminateApplication: @MainActor () -> Void
    private let signposter = OSSignposter(
        subsystem: "io.github.hangglider5.agent-ground-control",
        category: "popover"
    )
    private var inspectorController: NSWindowController?
    private var popoverInteractiveInterval: OSSignpostIntervalState?
    private var subscriptions: Set<AnyCancellable> = []

    public init(
        model: AppModel,
        terminateApplication: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.model = model
        self.terminateApplication = terminateApplication
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        popover = NSPopover()
        super.init()

        configureStatusItem()
        configurePopover()
        observeModel()
    }

    public func showInspector(runID: RunID? = nil) {
        if let runID {
            model.selectRun(runID)
        }
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)

        let controller = inspectorController ?? makeInspectorController()
        inspectorController = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    public func stop() {
        subscriptions.removeAll()
        model.stop()
    }

    var inspectorWindowIdentity: ObjectIdentifier? {
        inspectorController.map(ObjectIdentifier.init)
    }

    func closeInspector() {
        inspectorController?.close()
    }

    func quit() {
        terminateApplication()
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            Task { await model.refresh() }
            popoverInteractiveInterval = signposter.beginInterval("PopoverInteractive")
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.image = NSImage(
            systemSymbolName: "scope",
            accessibilityDescription: "Agent Ground Control"
        )
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(togglePopover(_:))
        updateStatusItem()
    }

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let controller = NSHostingController(
            rootView: PopoverView(
                model: model,
                onOpenInspector: { [weak self] runID in
                    self?.showInspector(runID: runID)
                },
                onInspectFinding: { [weak self] finding in
                    guard let self else { return }
                    self.model.inspectFinding(finding)
                    self.showInspector()
                },
                onQuit: { [weak self] in
                    self?.quit()
                }
            )
        )
        controller.loadView()
        controller.view.frame = NSRect(x: 0, y: 0, width: 390, height: 620)
        controller.view.layoutSubtreeIfNeeded()
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: 390, height: 620)
    }

    public func popoverDidShow(_ notification: Notification) {
        guard let interval = popoverInteractiveInterval else { return }
        signposter.endInterval("PopoverInteractive", interval)
        popoverInteractiveInterval = nil
    }

    private func observeModel() {
        model.$snapshot
            .combineLatest(model.$connectionState)
            .sink { [weak self] _, _ in
                self?.updateStatusItem()
            }
            .store(in: &subscriptions)
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        button.title = model.attentionCount > 0 ? " \(model.attentionCount)" : ""
        let attention =
            model.attentionCount == 1
            ? "1 finding needs attention"
            : "\(model.attentionCount) findings need attention"
        button.toolTip = "Agent Ground Control, \(attention)"
        button.setAccessibilityLabel("Agent Ground Control, \(attention)")
    }

    private func makeInspectorController() -> NSWindowController {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Ground Control Inspector"
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: InspectorView(model: model))
        return NSWindowController(window: window)
    }
}
