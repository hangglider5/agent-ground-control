import Darwin
import DemoLab
import Foundation
import GroundControlModel
import XCTest

@testable import AgentDaemonCore

final class PackageLayoutTests: XCTestCase {
    func testPackageScriptUsesAtomicRenameExchangeWithoutBackupWindow() throws {
        let script = try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/package-app.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(script.contains("renameatx_np"))
        XCTAssertTrue(script.contains("RENAME_SWAP"))
        XCTAssertTrue(script.contains("RENAME_EXCL"))
        XCTAssertFalse(script.contains("BACKUP_DIRECTORY"))
    }

    func testPackageScriptRejectsDotOutputNamesBeforeTransaction() throws {
        let script = try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/package-app.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(script.contains("Invalid output directory name"))
        XCTAssertTrue(script.contains("\".\" | \"..\" | \"/\""))
    }

    func testPackagingScriptsExposeDefaultInertSignalCheckpoints() throws {
        let packageScript = try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/package-app.sh"),
            encoding: .utf8
        )
        let dmgScript = try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/make-dmg.sh"),
            encoding: .utf8
        )
        let testSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                "Tests/IntegrationTests/PackageLayoutTests.swift"
            ),
            encoding: .utf8
        )
        let continueSignalToken = "SIG" + "CONT"

        XCTAssertTrue(packageScript.contains("AGC_PACKAGE_TEST_SIGNAL_READY_FILE"))
        XCTAssertTrue(dmgScript.contains("AGC_DMG_TEST_SIGNAL_READY_FILE"))
        XCTAssertTrue(packageScript.contains("/bin/kill -STOP \"$$\""))
        XCTAssertTrue(dmgScript.contains("/bin/kill -STOP \"$$\""))
        XCTAssertFalse(packageScript.contains("while :; do"))
        XCTAssertFalse(dmgScript.contains("while :; do"))
        XCTAssertTrue(testSource.contains(continueSignalToken))
    }

    func testPackagePreflightRejectsRepositoryRootBeforePlistOrTransaction() throws {
        let fixture = try PackagePreflightFixture.make()
        defer { fixture.remove() }

        let result = try fixture.run(output: fixture.repository)

        XCTAssertEqual(result.status, 65, result.error)
        XCTAssertTrue(result.error.contains("Output must not contain repository root"))
        try fixture.assertMarkersUnchanged()
        XCTAssertEqual(try fixture.transactionResidue(), [])
    }

    func testPackagePreflightRejectsSymlinkSpelledAncestorBeforePlistOrTransaction() throws {
        let fixture = try PackagePreflightFixture.make()
        defer { fixture.remove() }

        let parentAlias = fixture.root.appendingPathComponent("parent alias")
        try FileManager.default.createSymbolicLink(
            at: parentAlias,
            withDestinationURL: fixture.root.deletingLastPathComponent()
        )
        let aliasedAncestor = parentAlias.appendingPathComponent(fixture.root.lastPathComponent)
        let result = try fixture.run(output: aliasedAncestor)

        XCTAssertEqual(result.status, 65, result.error)
        XCTAssertTrue(result.error.contains("Output must not contain repository root"))
        try fixture.assertMarkersUnchanged()
        XCTAssertTrue(
            try parentAlias.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
        )
        XCTAssertEqual(try fixture.transactionResidue(), [])
    }

    func testPackagePreflightRejectsFinalSymlinkToRepositoryBeforePlistOrTransaction() throws {
        let fixture = try PackagePreflightFixture.make()
        defer { fixture.remove() }

        let alias = fixture.root.appendingPathComponent("repository alias")
        try FileManager.default.createSymbolicLink(
            at: alias,
            withDestinationURL: fixture.repository
        )
        let result = try fixture.run(output: alias)

        XCTAssertEqual(result.status, 65, result.error)
        XCTAssertTrue(result.error.contains("Output must not contain repository root"))
        try fixture.assertMarkersUnchanged()
        XCTAssertTrue(
            try alias.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: alias.path),
            fixture.repository.path
        )
        XCTAssertEqual(try fixture.transactionResidue(outputName: alias.lastPathComponent), [])
    }

    func testPackagePreflightAllowsOrdinaryRepositoryDescendant() throws {
        let fixture = try PackagePreflightFixture.make()
        defer { fixture.remove() }

        let result = try fixture.run(
            output: fixture.repository.appendingPathComponent("dist", isDirectory: true)
        )

        XCTAssertNotEqual(result.status, 65)
        XCTAssertFalse(result.error.contains("Output must not contain repository root"))
        XCTAssertTrue(result.error.contains("Info.plist"))
        try fixture.assertMarkersUnchanged()
        XCTAssertEqual(try fixture.transactionResidue(), [])
    }

    func testPackagedAppContainsServiceManagementLayout() throws {
        let app = try PackageFixture.build()
        defer { app.removeOutput() }

        for directory in [
            "",
            "Contents",
            "Contents/MacOS",
            "Contents/Resources",
            "Contents/Library",
            "Contents/Library/LaunchAgents",
            "Contents/_CodeSignature",
        ] {
            XCTAssertEqual(try app.mode(directory), 0o755, directory)
        }
        for file in [
            "Contents/Info.plist",
            "Contents/Library/LaunchAgents/"
                + "io.github.hangglider5.agent-ground-control.agentd.plist",
            "Contents/_CodeSignature/CodeResources",
        ] {
            XCTAssertEqual(try app.mode(file), 0o644, file)
        }
        for executable in [
            "Contents/MacOS/GroundControlApp",
            "Contents/Resources/agentd",
            "Contents/Resources/agentctl",
            "Contents/Resources/agent-fixture",
            "Contents/Resources/agent-browser",
        ] {
            XCTAssertEqual(try app.mode(executable), 0o755, executable)
        }
        XCTAssertEqual(try app.outputMode(""), 0o755)
        XCTAssertEqual(try app.outputMode("bin"), 0o755)
        XCTAssertEqual(try app.outputMode("bin/agentctl"), 0o755)

        XCTAssertTrue(app.exists("Contents/MacOS/GroundControlApp"))
        XCTAssertTrue(app.exists("Contents/Resources/agentd"))
        XCTAssertTrue(app.exists("Contents/Resources/agentctl"))
        XCTAssertTrue(app.exists("Contents/Resources/agent-fixture"))
        XCTAssertTrue(app.exists("Contents/Resources/agent-browser"))
        XCTAssertTrue(
            app.exists(
                "Contents/Library/LaunchAgents/"
                    + "io.github.hangglider5.agent-ground-control.agentd.plist"
            )
        )
        XCTAssertEqual(try app.plistBool("LSUIElement"), true)
        XCTAssertEqual(try app.plistString("LSMinimumSystemVersion"), "14.0")
        XCTAssertEqual(try app.launchAgentString("BundleProgram"), "Contents/Resources/agentd")
        XCTAssertFalse(try app.launchAgentContainsKey("Program"))
        XCTAssertFalse(try app.launchAgentContainsKey("ProgramArguments"))
        XCTAssertNil(try AgentDaemonOptions.parse([]).dataDirectory)
        try app.assertExecutableAndSigned("Contents/Resources/agent-browser")
        XCTAssertEqual(
            try app.data("Contents/Resources/agent-browser"),
            try app.data("Contents/Resources/agent-fixture")
        )
        try app.assertBrowserAliasRegistersAndTerminates()
    }

    func testPackagingReplacesExistingOutputOnlyAfterVerification() throws {
        let app = try PackageFixture.build(withExistingOutput: true)
        defer { app.removeOutput() }

        XCTAssertFalse(app.outputExists("old-output-marker"))
        XCTAssertTrue(app.exists("Contents/MacOS/GroundControlApp"))
    }

    func testPostCommitProcessExitLeavesCompleteNewOutputVisible() throws {
        let result = try PackageFixture.run(
            withExistingOutput: true,
            commandEnvironmentOverrides: ["AGC_PACKAGE_TEST_EXIT_AFTER_COMMIT": "1"]
        )
        defer { result.app.removeOutput() }

        XCTAssertEqual(result.status, 86, result.error)
        XCTAssertFalse(result.app.outputExists("old-output-marker"))
        XCTAssertTrue(result.app.exists("Contents/MacOS/GroundControlApp"))
        XCTAssertTrue(result.app.exists("Contents/Resources/agentd"))
        XCTAssertTrue(result.app.outputExists("bin/agentctl"))
    }

    func testFailedImmediateCleanupRetriesThroughExitTrap() throws {
        let result = try PackageFixture.run(
            commandEnvironmentOverrides: ["AGC_PACKAGE_TEST_FAIL_IMMEDIATE_CLEANUP": "1"]
        )
        defer { result.app.removeOutput() }

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertTrue(result.error.contains("retrying transaction cleanup at exit"))
        XCTAssertTrue(result.app.exists("Contents/MacOS/GroundControlApp"))
        XCTAssertEqual(try result.app.transactionResidue(), [])
    }

    func testPackageSignalsExitConventionallyAndPreserveExistingOutput() throws {
        for signal in ScriptSignal.stress {
            try {
                let fixture = try PackageSignalFixture.make(signalName: signal.name)
                defer { fixture.remove() }

                let result = try fixture.run(signal: signal)

                XCTAssertTrue(result.readyObserved, signal.name)
                XCTAssertTrue(result.stoppedObserved, signal.name)
                XCTAssertEqual(result.targetSignalResult, 0, signal.name)
                XCTAssertTrue(result.continueSucceeded, signal.name)
                XCTAssertFalse(result.usedFailSafeKill, signal.name)
                XCTAssertTrue(result.exitedPromptly, signal.name)
                XCTAssertEqual(result.command.status, signal.expectedStatus, result.command.error)
                XCTAssertEqual(result.terminationReason, .exit)
                XCTAssertEqual(
                    try Data(contentsOf: fixture.output.appendingPathComponent("old-output-marker")),
                    Data("old output".utf8)
                )
                XCTAssertFalse(
                    FileManager.default.fileExists(
                        atPath: fixture.output.appendingPathComponent(
                            "Agent Ground Control.app"
                        ).path
                    )
                )
                XCTAssertEqual(try fixture.residue(), [])
            }()
        }
    }

    func testSigningFailurePreservesExistingOutput() throws {
        let result = try PackageFixture.run(
            withExistingOutput: true,
            signIdentity: "missing-test-signing-identity"
        )
        defer { result.app.removeOutput() }

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.app.outputExists("old-output-marker"))
        XCTAssertFalse(result.app.exists("Contents/MacOS/GroundControlApp"))
    }

    func testDanglingOutputSymlinkIsRejectedAndPreserved() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc dangling output \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let output = root.appendingPathComponent("dist", isDirectory: true)
        let missingTarget = root.appendingPathComponent("missing-target", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: output,
            withDestinationURL: missingTarget
        )

        let result = try PackageFixture.run(output: output)

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(try output.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: output.path),
            missingTarget.path
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path))
    }

    func testPackageFixtureOverridesPollutedSigningAndNotaryEnvironment() throws {
        let result = try PackageFixture.run(
            ambientEnvironmentOverrides: [
                "AGC_SIGN_IDENTITY": "ambient-invalid-developer-id",
                "AGC_NOTARY_PROFILE": "ambient-invalid-notary-profile",
                "AGC_PACKAGE_TEST_EXIT_AFTER_COMMIT": "1",
                "AGC_PACKAGE_TEST_FAIL_IMMEDIATE_CLEANUP": "1",
            ]
        )
        defer { result.app.removeOutput() }

        XCTAssertEqual(result.status, 0, result.error)
        let signature = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["-dvv", result.app.root.path],
            currentDirectory: repositoryRoot
        )
        XCTAssertEqual(signature.status, 0, signature.error)
        XCTAssertTrue(signature.error.contains("Signature=adhoc"))
    }

    func testDiskImageBuildsFromPackagedAppUnderOutputDirectory() throws {
        let app = try PackageFixture.build()
        defer { app.removeOutput() }

        let result = try PackageFixture.makeDMG(for: app)
        let image = app.output.appendingPathComponent("Agent-Ground-Control.dmg")

        XCTAssertEqual(result.status, 0, result.error)
        try DMGVerifier.verify(image)
    }

    func testDiskImageRejectsOutputInsideAppWithoutMutation() throws {
        let fixture = try DMGFixture.makeSignedApp()
        defer { fixture.remove() }

        let output = fixture.app
            .appendingPathComponent("Contents/Resources/generated output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("prior payload".utf8).write(
            to: output.appendingPathComponent("prior-Agent-Ground-Control.dmg")
        )
        try Data("must not be copied".utf8).write(
            to: output.appendingPathComponent("nested-output-marker")
        )

        let result = try PackageFixture.makeDMG(app: fixture.app, output: output)
        let image = output.appendingPathComponent("Agent-Ground-Control.dmg")

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.error.contains("Output directory must be outside app bundle"))
        XCTAssertEqual(
            try Data(
                contentsOf: output.appendingPathComponent("prior-Agent-Ground-Control.dmg")
            ),
            Data("prior payload".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: output.appendingPathComponent("nested-output-marker")),
            Data("must not be copied".utf8)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: output.path).sorted(),
            ["nested-output-marker", "prior-Agent-Ground-Control.dmg"]
        )
    }

    func testDiskImageResolvesAppSymlinkAndRejectsContainedOutputWithoutMutation() throws {
        let fixture = try DMGFixture.makeSignedApp()
        defer { fixture.remove() }

        let appAlias = fixture.root.appendingPathComponent("App Alias.app")
        try FileManager.default.createSymbolicLink(
            at: appAlias,
            withDestinationURL: fixture.app
        )
        let output = fixture.app
            .appendingPathComponent("Contents/Resources/symlinked output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("must not be copied".utf8).write(
            to: output.appendingPathComponent("symlink-output-marker")
        )

        let result = try PackageFixture.makeDMG(app: appAlias, output: output)
        let image = output.appendingPathComponent("Agent-Ground-Control.dmg")

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.error.contains("Output directory must be outside app bundle"))
        XCTAssertEqual(
            try Data(contentsOf: output.appendingPathComponent("symlink-output-marker")),
            Data("must not be copied".utf8)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: output.path),
            ["symlink-output-marker"]
        )
    }

    func testDiskImageRejectsExistingDirectoryDestinationUntouchedBeforeImageWork() throws {
        let fixture = try DMGFixture.makeSignedApp()
        defer { fixture.remove() }

        let output = fixture.root.appendingPathComponent("dmg output", isDirectory: true)
        let destination = output.appendingPathComponent(
            "Agent-Ground-Control.dmg",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("directory marker".utf8).write(
            to: destination.appendingPathComponent("marker")
        )

        let result = try PackageFixture.makeDMG(app: fixture.app, output: output)

        XCTAssertEqual(result.status, 65, result.error)
        XCTAssertTrue(result.error.contains("DMG destination must be absent or a regular file"))
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("marker")),
            Data("directory marker".utf8)
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: destination.path),
            ["marker"]
        )
        XCTAssertEqual(try dmgTransactionResidue(in: output), [])
    }

    func testDiskImageRejectsExistingSymlinkDestinationUntouchedBeforeImageWork() throws {
        let fixture = try DMGFixture.makeSignedApp()
        defer { fixture.remove() }

        let output = fixture.root.appendingPathComponent("dmg output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let target = fixture.root.appendingPathComponent("outside target")
        try Data("outside target".utf8).write(to: target)
        let destination = output.appendingPathComponent("Agent-Ground-Control.dmg")
        try FileManager.default.createSymbolicLink(
            at: destination,
            withDestinationURL: target
        )

        let result = try PackageFixture.makeDMG(app: fixture.app, output: output)

        XCTAssertEqual(result.status, 65, result.error)
        XCTAssertTrue(result.error.contains("DMG destination must be absent or a regular file"))
        XCTAssertTrue(
            try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: destination.path),
            target.path
        )
        XCTAssertEqual(try Data(contentsOf: target), Data("outside target".utf8))
        XCTAssertEqual(try dmgTransactionResidue(in: output), [])
    }

    func testDiskImageCandidateAndFinalDestinationUseOutputFilesystem() throws {
        let fixture = try DMGFixture.makeSignedApp()
        defer { fixture.remove() }

        let output = fixture.root.appendingPathComponent("dmg output", isDirectory: true)
        let deviceRecord = fixture.root.appendingPathComponent("device record")
        let result = try PackageFixture.makeDMG(
            app: fixture.app,
            output: output,
            commandEnvironmentOverrides: [
                "AGC_DMG_TEST_DEVICE_RECORD": deviceRecord.path
            ]
        )

        XCTAssertEqual(result.status, 0, result.error)
        let devices = try String(contentsOf: deviceRecord, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0], devices[1])
        XCTAssertEqual(try dmgTransactionResidue(in: output), [])

        let script = try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/make-dmg.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(script.contains("\"$OUTPUT/.agc-dmg-output.XXXXXX\""))
        XCTAssertTrue(script.contains("/bin/mv -f \"$CANDIDATE\" \"$FINAL_DMG\""))
    }

    func testDiskImageSignalsExitConventionallyAndPreserveExistingImage() throws {
        for signal in ScriptSignal.stress {
            try {
                let fixture = try DMGSignalFixture.make(signalName: signal.name)
                defer { fixture.remove() }

                let result = try fixture.run(signal: signal)

                XCTAssertTrue(result.readyObserved)
                XCTAssertTrue(result.stoppedObserved, signal.name)
                XCTAssertEqual(result.targetSignalResult, 0, signal.name)
                XCTAssertTrue(result.continueSucceeded, signal.name)
                XCTAssertFalse(result.usedFailSafeKill, signal.name)
                XCTAssertTrue(result.exitedPromptly)
                XCTAssertEqual(result.command.status, signal.expectedStatus, result.command.error)
                XCTAssertEqual(result.terminationReason, .exit)
                XCTAssertEqual(
                    try Data(contentsOf: fixture.image),
                    Data("existing image".utf8)
                )
                XCTAssertEqual(try fixture.residue(), [])
                let mounts = try ScriptRunner.run(
                    executable: URL(fileURLWithPath: "/sbin/mount"),
                    arguments: [],
                    currentDirectory: fixture.root,
                    environment: PackageEnvironment.sanitized()
                )
                XCTAssertEqual(mounts.status, 0, mounts.error)
                XCTAssertFalse(mounts.output.contains(fixture.root.lastPathComponent))
            }()
        }
    }

    private func dmgTransactionResidue(in output: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: output.path) else {
            return []
        }
        return try FileManager.default.contentsOfDirectory(atPath: output.path)
            .filter {
                $0.hasPrefix(".agc-dmg-stage.") || $0.hasPrefix(".agc-dmg-output.")
            }
            .sorted()
    }

    private var repositoryRoot: URL {
        URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
    }
}

private enum PackageFixture {
    static func build(withExistingOutput: Bool = false) throws -> PackagedApp {
        let result = try run(withExistingOutput: withExistingOutput)
        guard result.status == 0 else {
            result.app.removeOutput()
            throw PackageFixtureError.packagingFailed(
                status: result.status,
                output: result.output,
                error: result.error
            )
        }
        return result.app
    }

    static func run(
        withExistingOutput: Bool = false,
        signIdentity: String? = nil,
        output explicitOutput: URL? = nil,
        ambientEnvironmentOverrides: [String: String] = [:],
        commandEnvironmentOverrides: [String: String] = [:]
    ) throws -> PackageCommandResult {
        let repository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        let output =
            explicitOutput
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
                "agc package test \(UUID().uuidString)",
                isDirectory: true
            )
        let script = repository.appendingPathComponent("scripts/package-app.sh")

        if withExistingOutput {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Data().write(to: output.appendingPathComponent("old-output-marker"))
        }

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in ambientEnvironmentOverrides {
            environment[key] = value
        }
        environment = PackageEnvironment.sanitized(environment)
        for (key, value) in commandEnvironmentOverrides {
            environment[key] = value
        }
        if let signIdentity {
            environment["AGC_SIGN_IDENTITY"] = signIdentity
        }
        let result = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                "-c", "umask 077; exec \"$@\"", "agc-package-test", script.path,
                "--configuration", "debug",
                "--output", output.path,
            ],
            currentDirectory: repository,
            environment: environment
        )

        return PackageCommandResult(
            app: PackagedApp(
                root: output.appendingPathComponent(
                    "Agent Ground Control.app",
                    isDirectory: true
                ),
                output: output
            ),
            status: result.status,
            output: result.output,
            error: result.error
        )
    }

    static func makeDMG(for app: PackagedApp) throws -> ScriptCommandResult {
        try makeDMG(app: app.root, output: app.output)
    }

    static func makeDMG(
        app: URL,
        output: URL,
        commandEnvironmentOverrides: [String: String] = [:]
    ) throws -> ScriptCommandResult {
        let repository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        var environment = PackageEnvironment.sanitized()
        for (key, value) in commandEnvironmentOverrides {
            environment[key] = value
        }
        return try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                repository.appendingPathComponent("scripts/make-dmg.sh").path,
                "--app", app.path,
                "--output", output.path,
            ],
            currentDirectory: repository,
            environment: environment
        )
    }
}

private struct PackageSignalFixture {
    let root: URL
    let output: URL
    let readyFile: URL

    static func make(signalName: String) throws -> PackageSignalFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "agc package signal \(signalName) \(UUID().uuidString)",
            isDirectory: true
        )
        let output = root.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("old output".utf8).write(
            to: output.appendingPathComponent("old-output-marker")
        )
        return PackageSignalFixture(
            root: root,
            output: output,
            readyFile: root.appendingPathComponent("ready")
        )
    }

    func run(signal: ScriptSignal) throws -> SignalCommandResult {
        let repository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        var environment = PackageEnvironment.sanitized()
        environment["AGC_PACKAGE_TEST_SIGNAL_READY_FILE"] = readyFile.path
        return try SignalScriptRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                repository.appendingPathComponent("scripts/package-app.sh").path,
                "--configuration", "debug",
                "--output", output.path,
            ],
            currentDirectory: repository,
            environment: environment,
            readyFile: readyFile,
            signal: signal.value
        )
    }

    func residue() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter {
                $0.hasPrefix(".dist.stage.") || $0.hasPrefix(".agc-package-")
            }
            .sorted()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private enum PackagePreflightFixture {
    static func make() throws -> PreflightFixture {
        let sourceRepository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc package preflight \(UUID().uuidString)", isDirectory: true)
        let repository = root.appendingPathComponent("repository", isDirectory: true)
        let scripts = repository.appendingPathComponent("scripts", isDirectory: true)
        let launchAgents = repository.appendingPathComponent(
            "Packaging/LaunchAgents",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: launchAgents,
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(
            at: sourceRepository.appendingPathComponent("scripts/package-app.sh"),
            to: scripts.appendingPathComponent("package-app.sh")
        )
        try FileManager.default.copyItem(
            at: sourceRepository.appendingPathComponent(
                "Packaging/LaunchAgents/"
                    + "io.github.hangglider5.agent-ground-control.agentd.plist"
            ),
            to: launchAgents.appendingPathComponent(
                "io.github.hangglider5.agent-ground-control.agentd.plist"
            )
        )
        try FileManager.default.copyItem(
            at: sourceRepository.appendingPathComponent(
                "Packaging/AgentGroundControl.entitlements"
            ),
            to: repository.appendingPathComponent(
                "Packaging/AgentGroundControl.entitlements"
            )
        )
        try Data("deliberately invalid plist".utf8).write(
            to: repository.appendingPathComponent("Packaging/Info.plist")
        )
        try Data("repository marker".utf8).write(
            to: repository.appendingPathComponent("repository-marker")
        )
        try Data("ancestor marker".utf8).write(
            to: root.appendingPathComponent("ancestor-marker")
        )
        return PreflightFixture(root: root, repository: repository)
    }
}

private struct PreflightFixture {
    let root: URL
    let repository: URL

    func run(output: URL) throws -> ScriptCommandResult {
        try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                repository.appendingPathComponent("scripts/package-app.sh").path,
                "--configuration", "debug",
                "--output", output.path,
            ],
            currentDirectory: repository,
            environment: PackageEnvironment.sanitized()
        )
    }

    func assertMarkersUnchanged() throws {
        XCTAssertEqual(
            try Data(contentsOf: repository.appendingPathComponent("repository-marker")),
            Data("repository marker".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: root.appendingPathComponent("ancestor-marker")),
            Data("ancestor marker".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: repository.appendingPathComponent("Packaging/Info.plist")),
            Data("deliberately invalid plist".utf8)
        )
    }

    func transactionResidue(outputName: String? = nil) throws -> [String] {
        let parent = root.deletingLastPathComponent()
        var prefixes = [
            ".\(root.lastPathComponent).stage.",
            ".\(repository.lastPathComponent).stage.",
        ]
        if let outputName {
            prefixes.append(".\(outputName).stage.")
        }
        let candidates =
            try FileManager.default.contentsOfDirectory(atPath: root.path)
            + FileManager.default.contentsOfDirectory(atPath: parent.path)
        return candidates.filter { candidate in
            prefixes.contains { candidate.hasPrefix($0) }
        }.sorted()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private enum DMGFixture {
    static func makeSignedApp() throws -> SignedAppFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc dmg fixture \(UUID().uuidString)", isDirectory: true)
        let app = root.appendingPathComponent("Real Agent Ground Control.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let executableDirectory = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(
            at: executableDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let executable = executableDirectory.appendingPathComponent("GroundControlApp")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "/usr/bin/true"),
            to: executable
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        let plist: [String: Any] = [
            "CFBundleExecutable": "GroundControlApp",
            "CFBundleIdentifier": "io.github.hangglider5.agent-ground-control.dmg-fixture",
            "CFBundleName": "Agent Ground Control",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
        ]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        let signing = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: [
                "--force", "--options", "runtime", "--timestamp=none", "--sign", "-", app.path,
            ],
            currentDirectory: root,
            environment: PackageEnvironment.sanitized()
        )
        guard signing.status == 0 else {
            try? FileManager.default.removeItem(at: root)
            throw PackageFixtureError.signingFailed(
                status: signing.status,
                output: signing.output,
                error: signing.error
            )
        }
        return SignedAppFixture(root: root, app: app)
    }
}

private struct SignedAppFixture {
    let root: URL
    let app: URL

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private struct DMGSignalFixture {
    let signedApp: SignedAppFixture
    let output: URL
    let image: URL
    let readyFile: URL

    var root: URL {
        signedApp.root
    }

    static func make(signalName: String) throws -> DMGSignalFixture {
        let signedApp = try DMGFixture.makeSignedApp()
        let output = signedApp.root.appendingPathComponent("dmg output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let image = output.appendingPathComponent("Agent-Ground-Control.dmg")
        try Data("existing image".utf8).write(to: image)
        return DMGSignalFixture(
            signedApp: signedApp,
            output: output,
            image: image,
            readyFile: signedApp.root.appendingPathComponent("ready \(signalName)")
        )
    }

    func run(signal: ScriptSignal) throws -> SignalCommandResult {
        let repository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        var environment = PackageEnvironment.sanitized()
        environment["AGC_DMG_TEST_SIGNAL_READY_FILE"] = readyFile.path
        return try SignalScriptRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                repository.appendingPathComponent("scripts/make-dmg.sh").path,
                "--app", signedApp.app.path,
                "--output", output.path,
            ],
            currentDirectory: repository,
            environment: environment,
            readyFile: readyFile,
            signal: signal.value
        )
    }

    func residue() throws -> [String] {
        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let outputEntries = try FileManager.default.contentsOfDirectory(atPath: output.path)
        return (rootEntries + outputEntries)
            .filter {
                $0.hasPrefix(".agc-dmg-stage.") || $0.hasPrefix(".agc-dmg-output.")
            }
            .sorted()
    }

    func remove() {
        signedApp.remove()
    }
}

private enum DMGVerifier {
    static func verify(_ image: URL) throws {
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue)
        XCTAssertTrue(
            try image.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
        let size = try XCTUnwrap(attributes[.size] as? NSNumber).uint64Value
        XCTAssertLessThan(size, 25 * 1_024 * 1_024)

        let imageSignature = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--strict", image.path],
            currentDirectory: image.deletingLastPathComponent(),
            environment: PackageEnvironment.sanitized()
        )
        XCTAssertEqual(imageSignature.status, 0, imageSignature.error)

        let mountPoint = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc dmg mount \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        let mountIdentifier = mountPoint.lastPathComponent
        let attach = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
            arguments: [
                "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mountPoint.path,
                image.path,
            ],
            currentDirectory: image.deletingLastPathComponent(),
            environment: PackageEnvironment.sanitized()
        )
        XCTAssertEqual(attach.status, 0, attach.error)
        guard attach.status == 0 else {
            try? FileManager.default.removeItem(at: mountPoint)
            return
        }
        defer {
            let detach = try? ScriptRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                arguments: ["detach", "-quiet", mountPoint.path],
                currentDirectory: image.deletingLastPathComponent(),
                environment: PackageEnvironment.sanitized()
            )
            XCTAssertEqual(detach?.status, 0, detach?.error ?? "hdiutil detach did not run")
            try? FileManager.default.removeItem(at: mountPoint)
            XCTAssertFalse(FileManager.default.fileExists(atPath: mountPoint.path))
            let residualMounts = try? ScriptRunner.run(
                executable: URL(fileURLWithPath: "/sbin/mount"),
                arguments: [],
                currentDirectory: image.deletingLastPathComponent(),
                environment: PackageEnvironment.sanitized()
            )
            XCTAssertEqual(
                residualMounts?.status,
                0,
                residualMounts?.error ?? "mount inspection did not run"
            )
            XCTAssertFalse(residualMounts?.output.contains(mountIdentifier) == true)
        }

        let mounts = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/sbin/mount"),
            arguments: [],
            currentDirectory: image.deletingLastPathComponent(),
            environment: PackageEnvironment.sanitized()
        )
        XCTAssertEqual(mounts.status, 0, mounts.error)
        let mountedImageLine = try XCTUnwrap(
            mounts.output.split(separator: "\n").first {
                $0.contains(mountIdentifier)
            }
        )
        XCTAssertTrue(mountedImageLine.contains("read-only"))

        let topLevel = try FileManager.default.contentsOfDirectory(atPath: mountPoint.path).sorted()
        XCTAssertEqual(topLevel, ["Agent Ground Control.app", "Applications"])
        let applications = mountPoint.appendingPathComponent("Applications")
        XCTAssertTrue(
            try applications.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: applications.path),
            "/Applications"
        )

        let mountedApp = mountPoint.appendingPathComponent(
            "Agent Ground Control.app",
            isDirectory: true
        )
        for directory in [
            "",
            "Contents",
            "Contents/MacOS",
            "Contents/Resources",
            "Contents/Library",
            "Contents/Library/LaunchAgents",
            "Contents/_CodeSignature",
        ] {
            let url = directory.isEmpty ? mountedApp : mountedApp.appendingPathComponent(directory)
            XCTAssertEqual(try posixMode(at: url), 0o755, directory)
        }
        for file in [
            "Contents/Info.plist",
            "Contents/Library/LaunchAgents/"
                + "io.github.hangglider5.agent-ground-control.agentd.plist",
            "Contents/_CodeSignature/CodeResources",
        ] {
            XCTAssertEqual(
                try posixMode(at: mountedApp.appendingPathComponent(file)),
                0o644,
                file
            )
        }
        for executable in [
            "Contents/MacOS/GroundControlApp",
            "Contents/Resources/agentd",
            "Contents/Resources/agentctl",
            "Contents/Resources/agent-fixture",
            "Contents/Resources/agent-browser",
        ] {
            XCTAssertEqual(
                try posixMode(at: mountedApp.appendingPathComponent(executable)),
                0o755,
                executable
            )
        }
        let appSignature = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--deep", "--strict", mountedApp.path],
            currentDirectory: mountPoint,
            environment: PackageEnvironment.sanitized()
        )
        XCTAssertEqual(appSignature.status, 0, appSignature.error)
    }
}

private enum PackageEnvironment {
    static func sanitized(
        _ base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        environment["AGC_SIGN_IDENTITY"] = "-"
        environment.removeValue(forKey: "AGC_NOTARY_PROFILE")
        environment.removeValue(forKey: "AGC_KEYCHAIN_PROFILE")
        environment.removeValue(forKey: "AGC_NOTARY_TEAM_ID")
        environment.removeValue(forKey: "AGC_PACKAGE_TEST_EXIT_AFTER_COMMIT")
        environment.removeValue(forKey: "AGC_PACKAGE_TEST_FAIL_IMMEDIATE_CLEANUP")
        environment.removeValue(forKey: "AGC_PACKAGE_TEST_SIGNAL_READY_FILE")
        environment.removeValue(forKey: "AGC_DMG_TEST_DEVICE_RECORD")
        environment.removeValue(forKey: "AGC_DMG_TEST_SIGNAL_READY_FILE")
        return environment
    }
}

private enum SignalScriptRunner {
    static func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL,
        environment: [String: String],
        readyFile: URL,
        signal: Int32
    ) throws -> SignalCommandResult {
        let captureDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc signal capture \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captureDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: captureDirectory) }

        let standardOutputURL = captureDirectory.appendingPathComponent("stdout")
        let standardErrorURL = captureDirectory.appendingPathComponent("stderr")
        try Data().write(to: standardOutputURL)
        try Data().write(to: standardErrorURL)
        let standardOutput = try FileHandle(forWritingTo: standardOutputURL)
        let standardError = try FileHandle(forWritingTo: standardErrorURL)
        let standardInput = Pipe()

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.environment = environment
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = standardError
        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            terminated.signal()
        }

        try process.run()
        let initialReady = waitForFile(readyFile, timeout: 5)
        if initialReady {
            try Data().write(to: URL(fileURLWithPath: readyFile.path + ".continue"))
            try standardInput.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        }
        let readyObserved =
            initialReady
            && waitForFile(URL(fileURLWithPath: readyFile.path + ".armed"), timeout: 5)
        let stoppedObserved =
            readyObserved && waitForStoppedProcess(process.processIdentifier)
        var targetSignalResult: Int32 = -1
        var continueSignalResult: Int32 = -1
        var continueSignalErrno: Int32 = 0
        var exitedBeforeContinue = false
        var usedFailSafeKill = false
        if stoppedObserved {
            targetSignalResult = Darwin.kill(process.processIdentifier, signal)
            exitedBeforeContinue = !process.isRunning
            errno = 0
            continueSignalResult = Darwin.kill(process.processIdentifier, SIGCONT)
            continueSignalErrno = errno
        } else {
            usedFailSafeKill = true
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
        try? standardInput.fileHandleForWriting.close()
        let exitedPromptly = terminated.wait(timeout: .now() + 5) == .success
        if !exitedPromptly {
            usedFailSafeKill = true
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            _ = terminated.wait(timeout: .now() + 5)
        }
        process.waitUntilExit()
        try standardOutput.close()
        try standardError.close()

        return SignalCommandResult(
            command: ScriptCommandResult(
                status: process.terminationStatus,
                output: String(
                    data: try Data(contentsOf: standardOutputURL),
                    encoding: .utf8
                ) ?? "",
                error: String(
                    data: try Data(contentsOf: standardErrorURL),
                    encoding: .utf8
                ) ?? ""
            ),
            terminationReason: process.terminationReason,
            readyObserved: readyObserved,
            stoppedObserved: stoppedObserved,
            exitedPromptly: exitedPromptly,
            targetSignalResult: targetSignalResult,
            continueSignalResult: continueSignalResult,
            continueSignalErrno: continueSignalErrno,
            exitedBeforeContinue: exitedBeforeContinue,
            usedFailSafeKill: usedFailSafeKill
        )
    }

    private static func waitForFile(_ file: URL, timeout: TimeInterval) -> Bool {
        if FileManager.default.fileExists(atPath: file.path) {
            return true
        }
        let descriptor = Darwin.open(file.deletingLastPathComponent().path, O_EVTONLY)
        guard descriptor >= 0 else {
            return false
        }
        let ready = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .attrib, .rename],
            queue: DispatchQueue.global()
        )
        source.setEventHandler {
            if FileManager.default.fileExists(atPath: file.path) {
                ready.signal()
            }
        }
        source.setCancelHandler {
            Darwin.close(descriptor)
        }
        source.resume()
        if FileManager.default.fileExists(atPath: file.path) {
            ready.signal()
        }
        let observed = ready.wait(timeout: .now() + timeout) == .success
        source.cancel()
        return observed
    }

    private static func waitForStoppedProcess(_ processIdentifier: Int32) -> Bool {
        var status: Int32 = 0
        while true {
            let result = Darwin.waitpid(processIdentifier, &status, WUNTRACED)
            if result == processIdentifier {
                return status & 0xFF == 0x7F
            }
            if result < 0 && errno == EINTR {
                continue
            }
            return false
        }
    }
}

private enum ScriptRunner {
    static func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL,
        environment: [String: String]? = nil
    ) throws -> ScriptCommandResult {
        let captureDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc script capture \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captureDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: captureDirectory) }

        let standardOutputURL = captureDirectory.appendingPathComponent("stdout")
        let standardErrorURL = captureDirectory.appendingPathComponent("stderr")
        try Data().write(to: standardOutputURL)
        try Data().write(to: standardErrorURL)
        let standardOutput = try FileHandle(forWritingTo: standardOutputURL)
        let standardError = try FileHandle(forWritingTo: standardErrorURL)
        defer {
            try? standardOutput.close()
            try? standardError.close()
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.standardOutput = standardOutput
        process.standardError = standardError
        if let environment {
            process.environment = environment
        }

        try process.run()
        process.waitUntilExit()
        try standardOutput.close()
        try standardError.close()

        return ScriptCommandResult(
            status: process.terminationStatus,
            output: String(data: try Data(contentsOf: standardOutputURL), encoding: .utf8) ?? "",
            error: String(data: try Data(contentsOf: standardErrorURL), encoding: .utf8) ?? ""
        )
    }
}

private struct ScriptSignal {
    let name: String
    let value: Int32
    let expectedStatus: Int32

    static let all = [
        ScriptSignal(name: "HUP", value: SIGHUP, expectedStatus: 129),
        ScriptSignal(name: "INT", value: SIGINT, expectedStatus: 130),
        ScriptSignal(name: "TERM", value: SIGTERM, expectedStatus: 143),
    ]

    static let stress = all + Array(repeating: all[2], count: 4)
}

private struct SignalCommandResult {
    let command: ScriptCommandResult
    let terminationReason: Process.TerminationReason
    let readyObserved: Bool
    let stoppedObserved: Bool
    let exitedPromptly: Bool
    let targetSignalResult: Int32
    let continueSignalResult: Int32
    let continueSignalErrno: Int32
    let exitedBeforeContinue: Bool
    let usedFailSafeKill: Bool

    var continueSucceeded: Bool {
        continueSignalResult == 0 || (continueSignalErrno == ESRCH && exitedBeforeContinue)
    }
}

private struct ScriptCommandResult {
    let status: Int32
    let output: String
    let error: String
}

private struct PackageCommandResult {
    let app: PackagedApp
    let status: Int32
    let output: String
    let error: String
}

private struct PackagedApp {
    let root: URL
    let output: URL

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    func outputExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: output.appendingPathComponent(path).path)
    }

    func mode(_ path: String) throws -> Int {
        try mode(at: path.isEmpty ? root : root.appendingPathComponent(path))
    }

    func outputMode(_ path: String) throws -> Int {
        try mode(at: path.isEmpty ? output : output.appendingPathComponent(path))
    }

    func transactionResidue() throws -> [String] {
        let prefix = ".\(output.lastPathComponent).stage."
        return try FileManager.default.contentsOfDirectory(
            atPath: output.deletingLastPathComponent().path
        )
        .filter { $0.hasPrefix(prefix) }
        .sorted()
    }

    func plistBool(_ key: String) throws -> Bool {
        try XCTUnwrap(try infoPlist()[key] as? Bool)
    }

    func plistString(_ key: String) throws -> String {
        try XCTUnwrap(try infoPlist()[key] as? String)
    }

    func launchAgentString(_ key: String) throws -> String {
        try XCTUnwrap(try launchAgentPlist()[key] as? String)
    }

    func launchAgentContainsKey(_ key: String) throws -> Bool {
        try launchAgentPlist()[key] != nil
    }

    func data(_ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }

    func assertExecutableAndSigned(_ path: String) throws {
        let executable = root.appendingPathComponent(path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))
        let verification = try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--strict", executable.path],
            currentDirectory: root,
            environment: PackageEnvironment.sanitized()
        )
        XCTAssertEqual(verification.status, 0, verification.error)
    }

    func assertBrowserAliasRegistersAndTerminates() throws {
        let testRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "agc packaged browser \(UUID().uuidString)",
            isDirectory: true
        )
        let registry = testRoot.appendingPathComponent("registry.json")
        let port = try availableLoopbackPort()
        let process = Process()
        process.executableURL = root.appendingPathComponent(
            "Contents/Resources/agent-browser"
        )
        process.arguments = [
            "browser",
            "--run-id", "demo:packaged-browser",
            "--registry", registry.path,
            "--listen", "\(port)",
        ]
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: testRoot)
        }

        try process.run()
        let deadline = Date().addingTimeInterval(5)
        var registered = false
        repeat {
            if let value = try? DemoRegistryStore(url: registry).read(),
                value.runs.contains(where: {
                    $0.runID == RunID("demo:packaged-browser")
                        && $0.ports == [port]
                        && $0.fixtureProcessIdentities.contains(where: {
                            $0.pid == process.processIdentifier
                                && URL(fileURLWithPath: $0.executablePath).lastPathComponent
                                    == "agent-browser"
                        })
                })
            {
                registered = true
                break
            }
            usleep(10_000)
        } while Date() < deadline

        XCTAssertTrue(registered)
        process.terminate()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertFalse(process.isRunning)
    }

    func removeOutput() {
        try? FileManager.default.removeItem(at: output)
    }

    private func infoPlist() throws -> [String: Any] {
        try plist(at: root.appendingPathComponent("Contents/Info.plist"))
    }

    private func launchAgentPlist() throws -> [String: Any] {
        try plist(
            at: root.appendingPathComponent(
                "Contents/Library/LaunchAgents/"
                    + "io.github.hangglider5.agent-ground-control.agentd.plist"
            )
        )
    }

    private func plist(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let object = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        return try XCTUnwrap(object as? [String: Any])
    }

    private func mode(at url: URL) throws -> Int {
        try posixMode(at: url)
    }
}

private func posixMode(at url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o7777
}

private func availableLoopbackPort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { Darwin.close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bindStatus = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindStatus == 0 else { throw POSIXError(.EADDRINUSE) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameStatus = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(descriptor, $0, &length)
        }
    }
    guard nameStatus == 0 else { throw POSIXError(.EIO) }
    return UInt16(bigEndian: address.sin_port)
}

private enum PackageFixtureError: Error, CustomStringConvertible {
    case packagingFailed(status: Int32, output: String, error: String)
    case signingFailed(status: Int32, output: String, error: String)

    var description: String {
        switch self {
        case .packagingFailed(let status, let output, let error),
            .signingFailed(let status, let output, let error):
            return """
                packaging fixture command exited with status \(status)
                stdout:
                \(output)
                stderr:
                \(error)
                """
        }
    }
}
