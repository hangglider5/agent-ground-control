import CryptoKit
import Foundation
import GroundControlModel
import Security
import SystemSupport

public actor ConfirmationVault {
    private struct Record: Sendable {
        let planID: ActionPlanID
        let digest: SHA256.Digest
        let expiresAt: Date
    }

    private let clock: any Clock
    private let randomBytes: @Sendable () -> Data
    private var records: [Record] = []

    public init() {
        clock = SystemClock()
        randomBytes = Self.secureRandomBytes
    }

    init(clock: any Clock) {
        self.clock = clock
        randomBytes = Self.secureRandomBytes
    }

    init(
        clock: any Clock,
        randomBytes: @escaping @Sendable () -> Data
    ) {
        self.clock = clock
        self.randomBytes = randomBytes
    }

    public func issue(planID: ActionPlanID, expiresAt: Date) -> String {
        purgeExpired(now: clock.now)
        let bytes = randomBytes()
        precondition(bytes.count == 32, "confirmation tokens require exactly 32 random bytes")
        let token = Self.base64URL(bytes)
        if expiresAt > clock.now {
            records.append(
                Record(
                    planID: planID,
                    digest: SHA256.hash(data: Data(token.utf8)),
                    expiresAt: expiresAt
                ))
        }
        return token
    }

    public func consume(token: String, planID: ActionPlanID, now: Date) -> Bool {
        purgeExpired(now: now)
        let candidate = SHA256.hash(data: Data(token.utf8))
        guard
            let index = records.firstIndex(where: { record in
                record.planID == planID && Self.timingSafeCompare(record.digest, candidate)
            })
        else {
            return false
        }
        records.remove(at: index)
        return true
    }

    public func invalidateAll() { records.removeAll() }

    private func purgeExpired(now: Date) {
        records.removeAll { $0.expiresAt <= now }
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func secureRandomBytes() -> Data {
        var bytes = Data(repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        precondition(status == errSecSuccess, "secure random generation failed")
        return bytes
    }

    private static func timingSafeCompare(_ lhs: SHA256.Digest, _ rhs: SHA256.Digest) -> Bool {
        zip(lhs, rhs).reduce(UInt8(0)) { difference, pair in
            difference | (pair.0 ^ pair.1)
        } == 0
    }
}
