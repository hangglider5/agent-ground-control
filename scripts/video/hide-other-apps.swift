import AppKit
import Foundation

struct HiddenApplication: Codable {
    let processIdentifier: pid_t
    let executablePath: String
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: hide-other-apps.swift <state.json>\n".utf8))
    exit(64)
}

let stateURL = URL(fileURLWithPath: CommandLine.arguments[1])
let groundControlExecutable =
    "/Applications/Agent Ground Control.app/Contents/MacOS/GroundControlApp"

var hiddenApplications: [HiddenApplication] = []
for application in NSWorkspace.shared.runningApplications {
    guard
        application.activationPolicy == .regular,
        !application.isHidden,
        let executablePath = application.executableURL?.path,
        executablePath != groundControlExecutable,
        application.hide()
    else {
        continue
    }
    hiddenApplications.append(
        HiddenApplication(
            processIdentifier: application.processIdentifier,
            executablePath: executablePath
        )
    )
}

let data = try JSONEncoder().encode(hiddenApplications)
try FileManager.default.createDirectory(
    at: stateURL.deletingLastPathComponent(),
    withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700]
)
try data.write(to: stateURL, options: .atomic)
try FileManager.default.setAttributes(
    [.posixPermissions: 0o600],
    ofItemAtPath: stateURL.path
)
print("hidden_regular_apps=\(hiddenApplications.count)")
