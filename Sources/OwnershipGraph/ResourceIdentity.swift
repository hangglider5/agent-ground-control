import CryptoKit
import Foundation
import GroundControlModel

public enum ResourceIdentity {
    public static func process(_ identity: ProcessIdentity) -> ResourceID {
        ResourceID(
            "process:"
                + sha256(
                    "\(identity.uid)|\(identity.pid)|\(identity.startedAtMicroseconds)|\(identity.executablePath)"
                ))
    }

    public static func port(transport: String, address: String, port: UInt16) -> ResourceID {
        ResourceID(
            "port:\(transport.lowercased()):\(normalizedAddress(address)):\(port)"
        )
    }

    public static func service(label: String) -> ResourceID {
        ResourceID("service:\(label)")
    }

    public static func browser(processID: ResourceID) -> ResourceID {
        ResourceID("browser:\(processID.rawValue)")
    }

    public static func worktree(rootPath: String) -> ResourceID {
        ResourceID("worktree:" + sha256(standardizedPath(rootPath)))
    }

    static func standardizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    static func sha256(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        let digits = Array("0123456789abcdef".utf8)
        var encoded = [UInt8]()
        encoded.reserveCapacity(64)
        for byte in digest {
            encoded.append(digits[Int(byte >> 4)])
            encoded.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func normalizedAddress(_ address: String) -> String {
        var normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized.removeFirst()
            normalized.removeLast()
        }
        if normalized == "*" {
            return "0.0.0.0"
        }
        return normalized
    }
}
