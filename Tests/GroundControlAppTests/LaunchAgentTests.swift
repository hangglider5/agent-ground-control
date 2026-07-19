import Foundation
import GroundControlModel
import LocalProtocol
import ServiceManagement
import Testing

@testable import GroundControlUI

@MainActor
struct LaunchAgentTests {
    @Test
    func systemNotFoundWithValidPackagedResourcesIsRecoverableRegistrationMissing() throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notFound)
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )

        #expect(manager.status == .registrationRecordMissing)
        #expect(manager.status.settingsPresentation.description == "Registration required")
        #expect(
            manager.status.settingsPresentation.registrationActionTitle
                == "Register automatic daemon startup"
        )
    }

    @Test
    func registeringMissingRecordRefreshesAppModelToApprovalRequired() throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notFound)
        service.statusAfterRegister = .requiresApproval
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )
        let snapshot = RuntimeSnapshot.fixture()
        let model = AppModel(
            client: FakeDaemonClient(snapshot: snapshot),
            launchAgentManager: manager,
            startsImmediately: false
        )

        model.registerLaunchAgent()

        #expect(service.registerCallCount == 1)
        #expect(model.launchAgentStatus == .requiresApproval)
        #expect(model.launchAgentFailure == nil)
        #expect(model.settingsFailure == nil)
    }

    @Test
    func registrationFailureSurfacesActualErrorAndRefreshesStatus() throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notFound)
        service.registrationError = RegistrationFailure.denied
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: .fixture()),
            launchAgentManager: manager,
            startsImmediately: false
        )

        model.registerLaunchAgent()

        #expect(service.registerCallCount == 1)
        #expect(model.launchAgentStatus == .registrationRecordMissing)
        #expect(model.launchAgentFailure?.message == "registration denied by system")
        #expect(model.settingsFailure == nil)
    }

    @Test
    func trulyMissingPackagedResourceIsNotRegistrableAndNeverCallsService() throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notFound)
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: .fixture()),
            launchAgentManager: manager,
            startsImmediately: false
        )

        #expect(manager.status == .registrationRecordMissing)
        try FileManager.default.removeItem(at: fixture.helperURL)
        model.registerLaunchAgent()

        #expect(service.registerCallCount == 0)
        #expect(model.launchAgentStatus == .notFound)
        #expect(
            model.launchAgentFailure?.message
                == "Packaged LaunchAgent resources are unavailable: agentd helper is missing."
        )
        #expect(model.settingsFailure == nil)
    }

    @Test
    func bundleValidationRejectsIntermediateDirectorySymlinks() throws {
        let resourcesSymlink = try LaunchAgentBundleFixture()
        defer { resourcesSymlink.remove() }
        try resourcesSymlink.replaceDirectoryWithOutsideSymlink(
            "Contents/Resources",
            outsideName: "outside-resources"
        )
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: resourcesSymlink.bundleURL)
                == .unavailable("Resources directory is unavailable.")
        )

        let launchAgentsSymlink = try LaunchAgentBundleFixture()
        defer { launchAgentsSymlink.remove() }
        try launchAgentsSymlink.replaceDirectoryWithOutsideSymlink(
            "Contents/Library/LaunchAgents",
            outsideName: "outside-launch-agents"
        )
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: launchAgentsSymlink.bundleURL)
                == .unavailable("LaunchAgents directory is unavailable.")
        )
    }

    @Test
    func bundleValidationRequiresExactLabelAndCompleteJobContract() throws {
        let missingLabel = try LaunchAgentBundleFixture(label: nil)
        defer { missingLabel.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: missingLabel.bundleURL)
                == .unavailable("LaunchAgent Label is invalid.")
        )

        let wrongLabel = try LaunchAgentBundleFixture(label: "wrong.service")
        defer { wrongLabel.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: wrongLabel.bundleURL)
                == .unavailable("LaunchAgent Label is invalid.")
        )

        let incompleteJob = try LaunchAgentBundleFixture(includeRequiredJobFields: false)
        defer { incompleteJob.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: incompleteJob.bundleURL)
                == .unavailable("LaunchAgent job configuration is invalid.")
        )

        let wrongField = try LaunchAgentBundleFixture(
            extraPlistValues: ["RunAtLoad": false]
        )
        defer { wrongField.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: wrongField.bundleURL)
                == .unavailable("LaunchAgent job configuration is invalid.")
        )

        let extraField = try LaunchAgentBundleFixture(
            extraPlistValues: ["Program": "/tmp/unapproved"]
        )
        defer { extraField.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: extraField.bundleURL)
                == .unavailable("LaunchAgent job configuration is invalid.")
        )

        let numericBoolean = try LaunchAgentBundleFixture(
            extraPlistValues: ["RunAtLoad": 1]
        )
        defer { numericBoolean.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: numericBoolean.bundleURL)
                == .unavailable("LaunchAgent job configuration is invalid.")
        )

        let booleanThrottle = try LaunchAgentBundleFixture(
            extraPlistValues: ["ThrottleInterval": true]
        )
        defer { booleanThrottle.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: booleanThrottle.bundleURL)
                == .unavailable("LaunchAgent job configuration is invalid.")
        )
    }

    @Test
    func bundleValidationRejectsBundleRootAndPlistSymlinks() throws {
        let bundleSymlink = try LaunchAgentBundleFixture()
        defer { bundleSymlink.remove() }
        try bundleSymlink.replaceBundleWithOutsideSymlink()
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: bundleSymlink.bundleURL)
                == .unavailable("App bundle directory is unavailable.")
        )

        let plistSymlink = try LaunchAgentBundleFixture()
        defer { plistSymlink.remove() }
        try plistSymlink.replacePlistWithOutsideSymlink()
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: plistSymlink.bundleURL)
                == .unavailable("LaunchAgent plist is not a trusted regular file.")
        )
    }

    @Test
    func bundleMetadataPolicyRejectsUnsafeOwnerModeAndLinkCount() {
        let currentUID = getuid()
        #expect(
            !LaunchAgentBundleValidator.isTrustedMetadata(
                LaunchAgentFileMetadata(
                    mode: S_IFDIR | 0o755,
                    ownerUID: currentUID + 1,
                    linkCount: 2
                ),
                kind: .directory,
                currentUID: currentUID
            )
        )
        #expect(
            !LaunchAgentBundleValidator.isTrustedMetadata(
                LaunchAgentFileMetadata(
                    mode: S_IFDIR | 0o775,
                    ownerUID: currentUID,
                    linkCount: 2
                ),
                kind: .directory,
                currentUID: currentUID
            )
        )
        #expect(
            !LaunchAgentBundleValidator.isTrustedMetadata(
                LaunchAgentFileMetadata(
                    mode: S_IFREG | 0o644,
                    ownerUID: currentUID,
                    linkCount: 2
                ),
                kind: .plist,
                currentUID: currentUID
            )
        )
        #expect(
            !LaunchAgentBundleValidator.isTrustedMetadata(
                LaunchAgentFileMetadata(
                    mode: S_IFREG | 0o644,
                    ownerUID: currentUID,
                    linkCount: 1
                ),
                kind: .helper,
                currentUID: currentUID
            )
        )
        #expect(
            LaunchAgentBundleValidator.isTrustedMetadata(
                LaunchAgentFileMetadata(
                    mode: S_IFREG | 0o755,
                    ownerUID: 0,
                    linkCount: 1
                ),
                kind: .helper,
                currentUID: currentUID
            )
        )
    }

    @Test
    func bundleValidationDetectsHelperSwapBeforeReturningAvailable() throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let displaced = fixture.rootURL.appendingPathComponent("original-agentd")

        let result = LaunchAgentBundleValidator.validate(
            bundleURL: fixture.bundleURL,
            hooks: LaunchAgentValidationHooks(
                beforeFinalIdentityCheck: {
                    try FileManager.default.moveItem(at: fixture.helperURL, to: displaced)
                    try Data("#!/bin/sh\n".utf8).write(to: fixture.helperURL)
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o755],
                        ofItemAtPath: fixture.helperURL.path
                    )
                }
            )
        )

        #expect(result == .unavailable("Packaged resource identity changed."))
    }

    @Test
    func bundleValidationRejectsWrongProgramSymlinkAndNonExecutableHelper() throws {
        let wrongProgram = try LaunchAgentBundleFixture(
            bundleProgram: "../outside/agentd"
        )
        defer { wrongProgram.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: wrongProgram.bundleURL)
                == .unavailable("BundleProgram is invalid.")
        )

        let symlink = try LaunchAgentBundleFixture()
        defer { symlink.remove() }
        try FileManager.default.removeItem(at: symlink.helperURL)
        try FileManager.default.createSymbolicLink(
            at: symlink.helperURL,
            withDestinationURL: URL(fileURLWithPath: "/bin/true")
        )
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: symlink.bundleURL)
                == .unavailable("agentd helper is not a regular executable.")
        )

        let nonExecutable = try LaunchAgentBundleFixture(helperMode: 0o600)
        defer { nonExecutable.remove() }
        #expect(
            LaunchAgentBundleValidator.validate(bundleURL: nonExecutable.bundleURL)
                == .unavailable("agentd helper is not a regular executable.")
        )
    }

    @Test
    func asynchronousSettingsRefreshReadsLatestServiceStatus() async throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notRegistered)
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: .fixture()),
            launchAgentManager: manager,
            startsImmediately: false
        )
        service.status = .enabled

        await model.refreshLaunchAgentStatus()

        #expect(model.launchAgentStatus == .enabled)
    }

    @Test
    func cancelledSettingsRefreshDoesNotPublishLateStatus() async throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notRegistered)
        let deferral = LaunchAgentRefreshDeferral()
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: .fixture()),
            launchAgentManager: manager,
            launchAgentRefreshDeferral: { await deferral.suspend() },
            startsImmediately: false
        )
        service.status = .enabled
        let refresh = Task { await model.refreshLaunchAgentStatus() }
        await deferral.waitUntilSuspended()

        refresh.cancel()
        deferral.release()
        await refresh.value

        #expect(model.launchAgentStatus == .notRegistered)
    }

    @Test
    func stoppedModelDoesNotPublishDeferredLaunchAgentStatus() async throws {
        let fixture = try LaunchAgentBundleFixture()
        defer { fixture.remove() }
        let service = LaunchAgentServiceDouble(status: .notRegistered)
        let deferral = LaunchAgentRefreshDeferral()
        let manager = LaunchAgentManager(
            bundleURL: fixture.bundleURL,
            serviceStatus: { service.status },
            registerService: { try service.register() },
            unregisterService: { service.unregister() },
            openApprovalSettings: {}
        )
        let model = AppModel(
            client: FakeDaemonClient(snapshot: .fixture()),
            launchAgentManager: manager,
            launchAgentRefreshDeferral: { await deferral.suspend() },
            startsImmediately: false
        )
        service.status = .enabled
        let refresh = Task { await model.refreshLaunchAgentStatus() }
        await deferral.waitUntilSuspended()

        model.stop()
        deferral.release()
        await refresh.value

        #expect(model.launchAgentStatus == .notRegistered)
    }
}

@MainActor
private final class LaunchAgentServiceDouble {
    var status: LaunchAgentServiceStatus
    var statusAfterRegister: LaunchAgentServiceStatus?
    var registrationError: (any Error)?
    private(set) var registerCallCount = 0

    init(status: LaunchAgentServiceStatus) {
        self.status = status
    }

    func register() throws {
        registerCallCount += 1
        if let registrationError { throw registrationError }
        if let statusAfterRegister { status = statusAfterRegister }
    }

    func unregister() {
        status = .notRegistered
    }
}

private enum RegistrationFailure: Error, CustomStringConvertible {
    case denied

    var description: String { "registration denied by system" }
}

@MainActor
private final class LaunchAgentRefreshDeferral {
    private var isSuspended = false
    private var suspensionWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func suspend() async {
        isSuspended = true
        suspensionWaiters.forEach { $0.resume() }
        suspensionWaiters.removeAll()
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilSuspended() async {
        guard !isSuspended else { return }
        await withCheckedContinuation { suspensionWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private struct LaunchAgentBundleFixture {
    let rootURL: URL
    let bundleURL: URL
    let helperURL: URL
    let plistURL: URL

    init(
        bundleProgram: String = "Contents/Resources/agentd",
        label: String? = "io.github.hangglider5.agent-ground-control.agentd",
        includeRequiredJobFields: Bool = true,
        extraPlistValues: [String: Any] = [:],
        helperMode: Int = 0o755
    ) throws {
        rootURL = URL(
            fileURLWithPath: "/tmp/agc-launch-agent-\(UUID().uuidString)",
            isDirectory: true
        )
        bundleURL = rootURL.appendingPathComponent("Ground Control.app", isDirectory: true)
        let launchAgentsURL = bundleURL.appendingPathComponent(
            "Contents/Library/LaunchAgents",
            isDirectory: true
        )
        let resourcesURL = bundleURL.appendingPathComponent(
            "Contents/Resources",
            isDirectory: true
        )
        helperURL = resourcesURL.appendingPathComponent("agentd")
        plistURL = launchAgentsURL.appendingPathComponent(LaunchAgentManager.plistName)
        try FileManager.default.createDirectory(
            at: launchAgentsURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: resourcesURL,
            withIntermediateDirectories: true
        )
        var plist: [String: Any] = ["BundleProgram": bundleProgram]
        if let label { plist["Label"] = label }
        if includeRequiredJobFields {
            plist["RunAtLoad"] = true
            plist["KeepAlive"] = true
            plist["ProcessType"] = "Background"
            plist["ThrottleInterval"] = 10
            plist["LimitLoadToSessionType"] = "Aqua"
        }
        plist.merge(extraPlistValues) { _, replacement in replacement }
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try plistData.write(to: plistURL)
        try Data("#!/bin/sh\n".utf8).write(to: helperURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: helperMode],
            ofItemAtPath: helperURL.path
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func replaceDirectoryWithOutsideSymlink(
        _ relativePath: String,
        outsideName: String
    ) throws {
        let directoryURL = bundleURL.appendingPathComponent(
            relativePath,
            isDirectory: true
        )
        let outsideURL = rootURL.appendingPathComponent(outsideName, isDirectory: true)
        try FileManager.default.moveItem(at: directoryURL, to: outsideURL)
        try FileManager.default.createSymbolicLink(
            at: directoryURL,
            withDestinationURL: outsideURL
        )
    }

    func replaceBundleWithOutsideSymlink() throws {
        let outsideURL = rootURL.appendingPathComponent("outside-bundle", isDirectory: true)
        try FileManager.default.moveItem(at: bundleURL, to: outsideURL)
        try FileManager.default.createSymbolicLink(
            at: bundleURL,
            withDestinationURL: outsideURL
        )
    }

    func replacePlistWithOutsideSymlink() throws {
        let outsideURL = rootURL.appendingPathComponent("outside-agentd.plist")
        try FileManager.default.moveItem(at: plistURL, to: outsideURL)
        try FileManager.default.createSymbolicLink(
            at: plistURL,
            withDestinationURL: outsideURL
        )
    }
}
