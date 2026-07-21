import Darwin
import Foundation

public enum ExecutableLocation {
    public static var current: URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)

        guard size > 0 else { return unavailableURL }

        var buffer = [CChar](repeating: 0, count: Int(size))
        let result = buffer.withUnsafeMutableBufferPointer { pointer in
            _NSGetExecutablePath(pointer.baseAddress, &size)
        }
        guard result == 0 else { return unavailableURL }
        let path = String(
            decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
        return URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
    }

    private static let unavailableURL = URL(
        fileURLWithPath: "/invalid-agent-ground-control-executable",
        isDirectory: false
    )
}
