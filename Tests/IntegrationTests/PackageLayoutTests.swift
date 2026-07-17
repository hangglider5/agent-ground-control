import Foundation
import XCTest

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

        XCTAssertTrue(app.exists("Contents/MacOS/GroundControlApp"))
        XCTAssertTrue(app.exists("Contents/Resources/agentd"))
        XCTAssertTrue(app.exists("Contents/Resources/agentctl"))
        XCTAssertTrue(app.exists("Contents/Resources/agent-fixture"))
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
                script.path,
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

    func transactionResidue() throws -> [String] {
        let parent = root.deletingLastPathComponent()
        let prefixes = [
            ".\(root.lastPathComponent).stage.",
            ".\(repository.lastPathComponent).stage.",
        ]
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
        environment.removeValue(forKey: "AGC_DMG_TEST_DEVICE_RECORD")
        return environment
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
