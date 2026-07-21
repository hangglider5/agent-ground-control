import AppKit
import Foundation

struct HiddenApplication: Codable {
    let processIdentifier: pid_t
    let executablePath: String
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: restore-hidden-apps.swift <state.json>\n".utf8))
    exit(64)
}

let stateURL = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try Data(contentsOf: stateURL)
let hiddenApplications = try JSONDecoder().decode([HiddenApplication].self, from: data)
var restored = 0

for record in hiddenApplications {
    guard
        let application = NSRunningApplication(processIdentifier: record.processIdentifier),
        application.executableURL?.path == record.executablePath,
        application.unhide()
    else {
        continue
    }
    restored += 1
}

print("restored_regular_apps=\(restored)")
