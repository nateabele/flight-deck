import Darwin
import Dispatch
import Foundation

/// A helper does its work on one serial executor and has no polling threads. Each connection is
/// bounded in bytes, lifetime, and count; otherwise an idle peer could hold the whole fleet's memory.
///
/// Connections are accepted on a queue of their own, because who the sender is can be read only
/// until it closes, and an older helper closes as soon as it has written. Accepted on a main queue
/// that was busy, its message was dropped.
final class PeerSocket {
    private struct Connection {
        let source: DispatchSourceRead
        let deadline: DispatchWorkItem
        let pid: Int32
        var decoder = PeerFrameDecoder()
        var first = true
        var taken: [String] = []
        /// Why the first frame that could not be used was not.
        var problem: String?
    }
    static let limit = 32
    /// The frames a helper answers another helper with, on the connection the message came on.
    static let taken = "peer_taken", refused = "peer_refused"
    private let fd: Int32
    private let source: DispatchSourceRead
    private var connections: [Int32: Connection] = [:]
    private let accepting = DispatchQueue(label: "peer.accept", qos: .userInitiated)
    /// Connections accepted and not closed yet; only `accepting` touches it.
    private var open = 0
    private var stopped = false
    let path: String
    var token = ""
    /// Takes a frame, or returns why it cannot.
    var onFrame: (([String: Any], Int32) -> String?)?
    /// One line for each connection that is dropped: the reason, never what was in it.
    var onDrop: ((String) -> Void)?

    /// Whether `pid` is a Flight Deck helper, which confirms what it takes and reads confirmations.
    /// By process name and not by path: an installed update replaces the file of a running helper.
    static func isHelper(_ pid: Int32) -> Bool {
        var name = [CChar](repeating: 0, count: 64)
        return proc_name(pid, &name, UInt32(name.count)) > 0 && String(cString: name) == "flightdeck-peer"
    }

    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        guard path.utf8.count < 104 else { throw PeerFailure.invalid("Unix socket path exceeds 103 bytes") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.utf8.enumerated() { buffer[index] = byte }
        }
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
    init(path: String) throws {
        self.path = path
        try PeerRegistry.privateDirectory((path as NSString).deletingLastPathComponent)
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PeerFailure.invalid("cannot create peer socket") }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: accepting)
        do {
            guard try Self.withAddress(path, { Darwin.bind(fd, $0, $1) }) == 0,
                  chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
                throw PeerFailure.invalid("cannot bind peer socket: \(String(cString: strerror(errno)))")
            }
        } catch { Darwin.close(fd); throw error }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        source.setEventHandler { [weak self] in self?.accept() }
        source.setCancelHandler { [fd] in Darwin.close(fd) }
        source.resume()
    }
    private func accept() {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 { return }
            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(client, F_SETFL, O_NONBLOCK)
            var uid: uid_t = 0, gid: gid_t = 0, pid: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            var reason: String?
            if getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) != 0 {
                let failure = String(cString: strerror(errno))
                var unread: Int32 = 0
                _ = ioctl(client, 0x4004_667f, &unread)  // FIONREAD, a macro that Swift does not import
                reason = "the sender closed before it could be identified, \(unread) bytes unread (\(failure))"
            } else if getpeereid(client, &uid, &gid) != 0 || uid != getuid() {
                reason = "the sender runs as another user"
            } else if open >= Self.limit {
                reason = "the receiver already has \(Self.limit) connections open"
            }
            if let reason {
                Self.answer(client, pid, ["type": Self.refused, "reason": reason])
                Darwin.close(client)
                DispatchQueue.main.async { [weak self] in self?.dropped(reason, pid) }
                continue
            }
            open += 1
            DispatchQueue.main.async { [weak self] in
                if let self, !self.stopped { self.adopt(client, pid) } else { Darwin.close(client) }
            }
        }
    }
    private func adopt(_ client: Int32, _ pid: Int32) {
        let read = DispatchSource.makeReadSource(fileDescriptor: client, queue: .main)
        let deadline = DispatchWorkItem { [weak self] in self?.refuse(client, "the message was not complete after 30 s") }
        connections[client] = Connection(source: read, deadline: deadline, pid: pid)
        read.setEventHandler { [weak self] in self?.read(client) }
        read.setCancelHandler { [weak self] in
            Darwin.close(client)
            self?.accepting.async { self?.open -= 1 }
        }
        read.resume()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: deadline)
    }
    private func read(_ fd: Int32) {
        guard var connection = connections[fd] else { return }
        var bytes = [UInt8](repeating: 0, count: 16384)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count < 0 {
            if errno != EAGAIN && errno != EINTR { refuse(fd, "reading failed: \(String(cString: strerror(errno)))") }
            return
        }
        let frames: [[String: Any]]
        do { frames = try connection.decoder.push(count > 0 ? Data(bytes.prefix(count)) : Data(), eof: count == 0) }
        catch { return refuse(fd, String(describing: error)) }
        for frame in frames {
            if connection.first, frame["type"] as? String == "auth" {
                connection.first = false
                guard let supplied = frame["token"] as? String,
                      supplied.utf8.count == token.utf8.count,
                      zip(supplied.utf8, token.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else {
                    return refuse(fd, "the sender's token is wrong")
                }
            } else {
                connection.first = false
                // Transport identity wins over the envelope's untrusted sender claim.
                guard let from = frame["from"] as? String, let path = try? PeerJSON.path(from),
                      Int32(((path as NSString).lastPathComponent as NSString).deletingPathExtension) == connection.pid,
                      (try? PeerRegistry.socket(path)) != nil else {
                    connection.problem = connection.problem ?? "the message does not come from the address it names"
                    continue
                }
                if let reason = onFrame?(frame, connection.pid) { connection.problem = connection.problem ?? reason }
                else if let id = frame["msg_id"] as? String { connection.taken.append(id) }
            }
        }
        connections[fd] = connection
        guard count == 0 else { return }
        if let problem = connection.problem { return refuse(fd, problem) }
        Self.answer(fd, connection.pid, ["type": Self.taken, "msg_ids": connection.taken])
        close(fd)
    }
    /// Tells a Flight Deck helper what became of its message. No other program expects bytes back.
    /// An older helper has closed by now, and the write fails without harm.
    private static func answer(_ fd: Int32, _ pid: Int32, _ frame: [String: Any]) {
        guard isHelper(pid), let bytes = try? PeerJSON.line(frame) else { return }
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
    }
    private func dropped(_ reason: String, _ pid: Int32) {
        onDrop?("dropped a peer connection from pid \(pid > 0 ? String(pid) : "unknown"): \(reason)")
    }
    private func refuse(_ fd: Int32, _ reason: String) {
        guard let pid = connections[fd]?.pid else { return }
        Self.answer(fd, pid, ["type": Self.refused, "reason": reason])
        dropped(reason, pid)
        close(fd)
    }
    private func close(_ fd: Int32) {
        guard let connection = connections.removeValue(forKey: fd) else { return }
        connection.deadline.cancel(); connection.source.cancel()
    }
    func stop() {
        stopped = true
        for fd in Array(connections.keys) { close(fd) }
        source.cancel()
        unlink(path)
    }
}
