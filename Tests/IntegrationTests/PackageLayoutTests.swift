import Foundation
import XCTest

final class PackageLayoutTests: XCTestCase {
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

    func testDiskImageBuildsFromPackagedAppUnderOutputDirectory() throws {
        let app = try PackageFixture.build()
        defer { app.removeOutput() }

        let result = try PackageFixture.makeDMG(for: app)

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertTrue(app.outputExists("Agent-Ground-Control.dmg"))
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
        signIdentity: String? = nil
    ) throws -> PackageCommandResult {
        let repository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("agc package test \(UUID().uuidString)", isDirectory: true)
        let script = repository.appendingPathComponent("scripts/package-app.sh")

        if withExistingOutput {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Data().write(to: output.appendingPathComponent("old-output-marker"))
        }

        var environment: [String: String]?
        if let signIdentity {
            var overriddenEnvironment = ProcessInfo.processInfo.environment
            overriddenEnvironment["AGC_SIGN_IDENTITY"] = signIdentity
            environment = overriddenEnvironment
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
        let repository = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        return try ScriptRunner.run(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                repository.appendingPathComponent("scripts/make-dmg.sh").path,
                "--app", app.root.path,
                "--output", app.output.path,
            ],
            currentDirectory: repository
        )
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

    var description: String {
        switch self {
        case .packagingFailed(let status, let output, let error):
            return """
                package-app.sh exited with status \(status)
                stdout:
                \(output)
                stderr:
                \(error)
                """
        }
    }
}
