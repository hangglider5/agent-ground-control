import Darwin
import Foundation

enum LoopbackHTTPError: Error, Equatable {
    case invalidEndpoint
    case connectionFailed
    case timedOut
    case invalidResponse
    case responseTooLarge
    case peerMismatch
}

struct LoopbackHTTPResponse: Sendable {
    let statusCode: Int
    let body: Data
    let peerHost: String
}

protocol LoopbackHTTPTransporting: Sendable {
    func get(host: String, port: UInt16, path: String, timeout: Duration) async throws
        -> LoopbackHTTPResponse
}

protocol LoopbackHTTPGetting: Sendable {
    func get(_ url: URL) async throws -> Data
}

protocol DeadlineAwareLoopbackHTTPGetting: LoopbackHTTPGetting {
    func get(_ url: URL, timeout: Duration) async throws -> Data
}

public struct LoopbackHTTPClient: LoopbackHTTPGetting, Sendable {
    public struct EndpointPolicy: Sendable {
        public init() {}

        public func validate(_ url: URL) throws {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            guard url.scheme == "http",
                let host = url.host,
                let port = url.port,
                (1...65_535).contains(port),
                host == "127.0.0.1" || host == "::1",
                url.user == nil,
                url.password == nil,
                url.fragment == nil,
                url.query == nil,
                !url.absoluteString.contains("%25"),
                url.path == "/health",
                components?.percentEncodedPath == "/health",
                !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw LoopbackHTTPError.invalidEndpoint }
        }
    }

    private let transport: any LoopbackHTTPTransporting
    private let policy: EndpointPolicy

    public init() {
        transport = POSIXLoopbackHTTPTransport()
        policy = EndpointPolicy()
    }

    init(
        transport: any LoopbackHTTPTransporting,
        policy: EndpointPolicy = EndpointPolicy()
    ) {
        self.transport = transport
        self.policy = policy
    }

    public func get(_ url: URL) async throws -> Data {
        try await get(url, timeout: ProbeBudgets.hermesHTTP)
    }

    func get(_ url: URL, timeout: Duration) async throws -> Data {
        try policy.validate(url)
        guard let host = url.host, let integerPort = url.port,
            let port = UInt16(exactly: integerPort)
        else { throw LoopbackHTTPError.invalidEndpoint }
        let response = try await transport.get(
            host: host,
            port: port,
            path: url.path,
            timeout: timeout
        )
        guard response.peerHost == host else { throw LoopbackHTTPError.peerMismatch }
        guard response.statusCode == 200 else { throw LoopbackHTTPError.invalidResponse }
        guard response.body.count <= 1_048_576 else { throw LoopbackHTTPError.responseTooLarge }
        return response.body
    }
}

extension LoopbackHTTPClient: DeadlineAwareLoopbackHTTPGetting {}

private struct POSIXLoopbackHTTPTransport: LoopbackHTTPTransporting {
    func get(host: String, port: UInt16, path: String, timeout: Duration) async throws
        -> LoopbackHTTPResponse
    {
        let execution = POSIXLoopbackHTTPExecution(
            host: host,
            port: port,
            path: path,
            timeout: timeout,
            maximumBodyBytes: 1_048_576
        )
        return try await withTaskCancellationHandler {
            try await Task.detached { try execution.perform() }.value
        } onCancel: {
            execution.cancel()
        }
    }
}

private final class POSIXLoopbackHTTPExecution: @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let path: String
    private let timeoutNanoseconds: UInt64
    private let maximumBodyBytes: Int
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var cancelled = false

    init(host: String, port: UInt16, path: String, timeout: Duration, maximumBodyBytes: Int) {
        self.host = host
        self.port = port
        self.path = path
        let components = timeout.components
        let seconds = max(0, components.seconds)
        let attoseconds = max(0, components.attoseconds)
        timeoutNanoseconds =
            UInt64(seconds) * 1_000_000_000
            + UInt64(attoseconds / 1_000_000_000)
        self.maximumBodyBytes = maximumBodyBytes
    }

    func cancel() {
        let descriptor = lock.withLock { () -> Int32 in
            cancelled = true
            let current = self.descriptor
            self.descriptor = -1
            return current
        }
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func perform() throws -> LoopbackHTTPResponse {
        let family = host == "127.0.0.1" ? AF_INET : AF_INET6
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw LoopbackHTTPError.connectionFailed }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(descriptor)
            throw LoopbackHTTPError.connectionFailed
        }
        guard install(descriptor) else {
            Darwin.close(descriptor)
            throw CancellationError()
        }
        defer { closeIfOwned(descriptor) }

        var noSigPipe: Int32 = 1
        guard
            setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout.size(ofValue: noSigPipe))
            ) == 0,
            fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
        else { throw LoopbackHTTPError.connectionFailed }

        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        try connect(descriptor, deadline: deadline)
        let peerHost = try verifiedPeer(descriptor)
        let authority = host == "::1" ? "[::1]:\(port)" : "127.0.0.1:\(port)"
        let request = Data(
            "GET \(path) HTTP/1.1\r\nHost: \(authority)\r\nAccept: application/json\r\nConnection: close\r\n\r\n".utf8
        )
        try writeAll(request, to: descriptor, deadline: deadline)
        return try readResponse(from: descriptor, peerHost: peerHost, deadline: deadline)
    }

    private func install(_ descriptor: Int32) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.descriptor = descriptor
            return true
        }
    }

    private func closeIfOwned(_ descriptor: Int32) {
        let shouldClose = lock.withLock { () -> Bool in
            guard self.descriptor == descriptor else { return false }
            self.descriptor = -1
            return true
        }
        if shouldClose { Darwin.close(descriptor) }
    }

    private func connect(_ descriptor: Int32, deadline: UInt64) throws {
        let result: Int32
        if host == "127.0.0.1" {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
                throw LoopbackHTTPError.invalidEndpoint
            }
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        } else {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            guard inet_pton(AF_INET6, host, &address.sin6_addr) == 1 else {
                throw LoopbackHTTPError.invalidEndpoint
            }
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        if result == 0 { return }
        guard errno == EINPROGRESS else { throw LoopbackHTTPError.connectionFailed }
        try wait(descriptor, events: Int16(POLLOUT), deadline: deadline)
        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0,
            socketError == 0
        else { throw LoopbackHTTPError.connectionFailed }
    }

    private func verifiedPeer(_ descriptor: Int32) throws -> String {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(descriptor, $0, &length)
            }
        }
        guard result == 0 else { throw LoopbackHTTPError.peerMismatch }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let peer: String?
        if Int32(storage.ss_family) == AF_INET {
            var address = withUnsafePointer(to: storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            }
            peer = inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)).map { String(cString: $0) }
        } else if Int32(storage.ss_family) == AF_INET6 {
            var address = withUnsafePointer(to: storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            }
            peer = inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)).map { String(cString: $0) }
        } else {
            peer = nil
        }
        guard peer == host else { throw LoopbackHTTPError.peerMismatch }
        return host
    }

    private func writeAll(_ data: Data, to descriptor: Int32, deadline: UInt64) throws {
        var offset = 0
        while offset < data.count {
            try wait(descriptor, events: Int16(POLLOUT), deadline: deadline)
            let written = data.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EAGAIN || errno == EINTR {
                continue
            } else {
                throw LoopbackHTTPError.connectionFailed
            }
        }
    }

    private func readResponse(
        from descriptor: Int32,
        peerHost: String,
        deadline: UInt64
    ) throws -> LoopbackHTTPResponse {
        var data = Data()
        let maximumWireBytes = maximumBodyBytes + 16_384
        var expectedWireBytes: Int?
        while true {
            try wait(descriptor, events: Int16(POLLIN), deadline: deadline)
            var chunk = [UInt8](repeating: 0, count: 16_384)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count > 0 {
                guard data.count + count <= maximumWireBytes else {
                    throw LoopbackHTTPError.responseTooLarge
                }
                data.append(contentsOf: chunk.prefix(count))
                if expectedWireBytes == nil,
                    let separator = data.range(of: Data("\r\n\r\n".utf8))
                {
                    guard separator.lowerBound <= 16_384 else {
                        throw LoopbackHTTPError.invalidResponse
                    }
                    let headers = try parseHeaders(Data(data[..<separator.lowerBound]))
                    guard headers.contentLength <= maximumBodyBytes else {
                        throw LoopbackHTTPError.responseTooLarge
                    }
                    expectedWireBytes = separator.upperBound + headers.contentLength
                } else if expectedWireBytes == nil, data.count > 16_384 {
                    throw LoopbackHTTPError.invalidResponse
                }
                if let expectedWireBytes, data.count > expectedWireBytes {
                    throw LoopbackHTTPError.invalidResponse
                }
            } else if count == 0 {
                return try parseResponseAtEOF(data, peerHost: peerHost)
            } else if errno == EAGAIN || errno == EINTR {
                continue
            } else {
                throw LoopbackHTTPError.connectionFailed
            }
        }
    }

    private func parseResponseAtEOF(_ data: Data, peerHost: String) throws -> LoopbackHTTPResponse {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            throw LoopbackHTTPError.invalidResponse
        }
        guard separator.lowerBound <= 16_384 else { throw LoopbackHTTPError.invalidResponse }
        let headers = try parseHeaders(Data(data[..<separator.lowerBound]))
        let body = Data(data[separator.upperBound...])
        guard body.count <= maximumBodyBytes, headers.contentLength == body.count
        else { throw LoopbackHTTPError.invalidResponse }
        return LoopbackHTTPResponse(statusCode: headers.status, body: body, peerHost: peerHost)
    }

    private func parseHeaders(_ data: Data) throws -> (status: Int, contentLength: Int) {
        guard let text = String(data: data, encoding: .utf8) else {
            throw LoopbackHTTPError.invalidResponse
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw LoopbackHTTPError.invalidResponse }
        let statusParts = statusLine.split(separator: " ")
        guard statusParts.count >= 2, statusParts[0] == "HTTP/1.1",
            statusParts[1].count == 3, let status = Int(statusParts[1])
        else { throw LoopbackHTTPError.invalidResponse }
        var contentLength: Int?
        var contentType: String?
        var connection: String?
        var names = Set<String>()
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else {
                throw LoopbackHTTPError.invalidResponse
            }
            let name = line[..<separator].lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty,
                name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                names.insert(name).inserted
            else { throw LoopbackHTTPError.invalidResponse }
            if name == "transfer-encoding" || name == "location" {
                throw LoopbackHTTPError.invalidResponse
            }
            if name == "content-length" {
                guard !value.isEmpty,
                    value.utf8.allSatisfy({ (48...57).contains($0) }),
                    let parsed = Int(value), parsed >= 0
                else {
                    throw LoopbackHTTPError.invalidResponse
                }
                contentLength = parsed
            }
            if name == "content-type" { contentType = value }
            if name == "connection" { connection = value }
        }
        guard let contentLength,
            let contentType,
            Self.isAllowedJSONContentType(contentType),
            connection?.lowercased() == "close"
        else { throw LoopbackHTTPError.invalidResponse }
        return (status, contentLength)
    }

    private static func isAllowedJSONContentType(_ value: String) -> Bool {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard parts.first == "application/json" else { return false }
        if parts.count == 1 { return true }
        return parts.count == 2 && parts[1] == "charset=utf-8"
    }

    private func wait(_ descriptor: Int32, events: Int16, deadline: UInt64) throws {
        while true {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw LoopbackHTTPError.timedOut }
            let milliseconds = max(1, Int32(min((deadline - now) / 1_000_000, UInt64(Int32.max))))
            var item = pollfd(fd: descriptor, events: events, revents: 0)
            let result = poll(&item, 1, milliseconds)
            if result > 0 {
                if item.revents & events != 0 { return }
                if events & Int16(POLLIN) != 0, item.revents & Int16(POLLHUP) != 0 { return }
                guard item.revents & (Int16(POLLERR) | Int16(POLLHUP) | Int16(POLLNVAL)) == 0
                else { throw LoopbackHTTPError.connectionFailed }
            } else if result == 0 {
                throw LoopbackHTTPError.timedOut
            } else if errno != EINTR {
                throw LoopbackHTTPError.connectionFailed
            }
        }
    }
}
