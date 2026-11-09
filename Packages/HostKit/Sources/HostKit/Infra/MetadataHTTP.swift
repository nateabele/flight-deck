import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// One answer from a cloud metadata server. `headers` are keyed lower-case.
public struct MetadataResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: String

    public init(status: Int, headers: [String: String] = [:], body: String = "") {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// The seam `InterruptionPoller` asks through. Nil means nothing answered: no route, refused,
/// timed out, or an unreadable reply. Always the same thing to the poller: "not here (yet)".
public protocol MetadataFetching: Sendable {
    func fetch(method: String, path: String, headers: [(String, String)]) -> MetadataResponse?
}

/// A one-request-per-connection HTTP/1.1 client for the link-local metadata server, over plain
/// POSIX sockets.
///
/// Not `URLSession`: on Linux that is FoundationNetworking, which drags libcurl into a hostd
/// built with `--static-swift-stdlib` to run on any distro. And not SwiftNIO, which HostKit
/// may not import (it builds for the app too). The metadata server is plain HTTP on a
/// link-local address that answers in a millisecond, so a blocking socket with short timeouts,
/// on the poller's own queue, is all this needs.
///
/// `host` is an IPv4 literal: both clouds serve metadata at 169.254.169.254 (GCE's
/// `metadata.google.internal` resolves there), and a DNS lookup on a machine that is not a
/// cloud one would cost a resolver timeout on every probe.
public struct LinkLocalMetadataClient: MetadataFetching {
    public static let metadataAddress = "169.254.169.254"

    public let host: String
    public let port: UInt16
    /// Bounds the connect, and each send and receive. On a machine with no metadata server the
    /// connect is refused or unroutable at once, or else times out here.
    public let timeout: TimeInterval

    public init(host: String = Self.metadataAddress, port: UInt16 = 80, timeout: TimeInterval = 1) {
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    /// Replies above this are not metadata answers; reading stops and the reply is dropped.
    static let maxReplyBytes = 64 * 1024

    public func fetch(method: String, path: String, headers: [(String, String)]) -> MetadataResponse? {
        guard let fd = dial() else { return nil }
        defer { close(fd) }
        var request = "\(method) \(path) HTTP/1.1\r\n"
        // A caller's own Host (GCE's metadata.google.internal) replaces the literal.
        if !headers.contains(where: { $0.0.lowercased() == "host" }) { request += "Host: \(host)\r\n" }
        for (name, value) in headers { request += "\(name): \(value)\r\n" }
        // PUT needs a length (IMDSv2 answers a length-less PUT 411); `close` makes the end of
        // the reply the end of the stream, so no keep-alive framing has to be tracked.
        if method != "GET" { request += "Content-Length: 0\r\n" }
        request += "Connection: close\r\n\r\n"
        guard sendAll(fd, Array(request.utf8)) else { return nil }
        guard let raw = receiveAll(fd) else { return nil }
        return Self.parse(raw)
    }

    // MARK: - Socket

    private func dial() -> Int32? {
        var addr = sockaddr_in()
        #if !canImport(Glibc)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, sockStream, 0)
        guard fd >= 0 else { return nil }
        #if !canImport(Glibc)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        // Non-blocking for the connect alone, so an unanswered SYN costs `timeout` and not the
        // kernel's minute-plus retry schedule; blocking again, with timeouts, for the exchange.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let started = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if started != 0 {
            guard errno == EINPROGRESS else { close(fd); return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { close(fd); return nil }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { close(fd); return nil }
        }
        _ = fcntl(fd, F_SETFL, flags)
        setTimeout(fd, SO_RCVTIMEO)
        setTimeout(fd, SO_SNDTIMEO)
        return fd
    }

    private func setTimeout(_ fd: Int32, _ option: Int32) {
        // Fields assigned, not passed to the initializer: tv_usec is Int32 on Darwin, Int on Linux.
        var tv = timeval()
        tv.tv_sec = Int(timeout)
        tv.tv_usec = .init((timeout - timeout.rounded(.down)) * 1_000_000)
        setsockopt(fd, SOL_SOCKET, option, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        #if canImport(Glibc)
        let flags = Int32(MSG_NOSIGNAL)
        #else
        let flags: Int32 = 0
        #endif
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, flags) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }

    private func receiveAll(_ fd: Int32) -> [UInt8]? {
        var out: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { return out.isEmpty ? nil : out }
            if n == 0 { return out }
            out.append(contentsOf: buf[0..<n])
            guard out.count <= Self.maxReplyBytes else { return nil }
        }
    }

    // MARK: - Parsing

    /// Status line, headers, then a body framed by `Content-Length`, chunked encoding, or the
    /// end of the stream. Nil for anything that is not an HTTP/1.x reply.
    static func parse(_ raw: [UInt8]) -> MetadataResponse? {
        let separator: [UInt8] = [13, 10, 13, 10]
        guard let split = raw.firstRange(of: separator) else { return nil }
        let head = String(decoding: raw[..<split.lowerBound], as: UTF8.self)
        var bodyBytes = Array(raw[split.upperBound...])
        var lines = head.components(separatedBy: "\r\n")
        let status = lines.removeFirst().split(separator: " ")
        guard status.count >= 2, status[0].hasPrefix("HTTP/1."), let code = Int(status[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = dechunk(bodyBytes) else { return nil }
            bodyBytes = decoded
        } else if let length = headers["content-length"].flatMap(Int.init), length <= bodyBytes.count {
            bodyBytes = Array(bodyBytes.prefix(length))
        }
        return MetadataResponse(status: code, headers: headers, body: String(decoding: bodyBytes, as: UTF8.self))
    }

    private static func dechunk(_ bytes: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        var rest = bytes[...]
        let crlf: [UInt8] = [13, 10]
        while true {
            guard let end = rest.firstRange(of: crlf) else { return nil }
            let sizeText = String(decoding: rest[..<end.lowerBound], as: UTF8.self)
            guard let size = Int(sizeText.split(separator: ";").first ?? "", radix: 16) else { return nil }
            rest = rest[end.upperBound...]
            if size == 0 { return out }
            guard rest.count >= size else { return nil }
            out.append(contentsOf: rest.prefix(size))
            rest = rest.dropFirst(size)
            if rest.starts(with: crlf) { rest = rest.dropFirst(2) }
        }
    }
}
