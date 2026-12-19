import Darwin
import Dispatch
import Foundation

/// Sends frames to other peers without ever waiting on the helper's one queue: two helpers that
/// write to each other must each go on reading.
///
/// A send to another Flight Deck helper ends when that helper confirms it on the same connection
/// (`PeerSocket.finish`). Until then the socket stays open, because the receiver can read who the
/// sender is only while the sender is there (`LOCAL_PEERPID`). A receiver that closes without a
/// word may have taken the message or not, so that is `.unknown`, as is no answer in time.
///
/// Claude's inbox never confirms, and closes the same way whether it took the message or dropped
/// it, so for it, as for any other program, a send ends when everything is written. The result says
/// which of the two it was: `true` is confirmed, `false` is only written.
///
/// One message at a time for each receiver, so that messages arrive in the order they were sent.
final class PeerOutbox {
    /// Less than the app waits for its helper (`PeerHelperProcess.callLimit`), so that the app
    /// hears what happened and does not have to guess.
    static let limit: TimeInterval = 6
    /// How long the connection stays open for a receiver that did not answer in time. Not how long the
    /// message can still arrive: a receiver that accepted it reads it whenever it wakes.
    static let afterlife: TimeInterval = 30
    /// An answer is one short line; a receiver that sends more is not a helper, whatever its name.
    static let answerLimit = 16 * 1024

    private final class Delivery {
        let address: String, frames: [[String: Any]], completion: (Result<Bool, PeerFailure>) -> Void
        var fd: Int32 = -1
        var bytes = Data(), written = 0
        var confirms = false, told = false
        /// Sources that have not finished cancelling.
        var openSources = 0
        var reading: DispatchSourceRead?, writing: DispatchSourceWrite?, timer: DispatchWorkItem?
        var answer = PeerFrameDecoder(), answered = 0
        /// Leaves once for each source that has finished. The descriptor must not be closed before
        /// that: its number can be in use again at once.
        let sources = DispatchGroup()
        init(_ address: String, _ frames: [[String: Any]], _ completion: @escaping (Result<Bool, PeerFailure>) -> Void) {
            self.address = address; self.frames = frames; self.completion = completion
        }
        func watch(_ source: DispatchSourceProtocol, _ handler: @escaping () -> Void) {
            sources.enter(); openSources += 1
            source.setEventHandler(handler: handler)
            source.setCancelHandler { [self] in openSources -= 1; sources.leave() }
            source.resume()
        }
        func tell(_ result: Result<Bool, PeerFailure>) {
            guard !told else { return }
            told = true; completion(result)
        }
    }
    private let configs: [String]
    private let confirms: (Int32) -> Bool
    private let limit: TimeInterval
    /// For each receiver, first the delivery under way and then those that wait for it.
    private var queues: [String: [Delivery]] = [:]
    private var whenEmpty: (() -> Void)?
    /// Test seam: called just before a descriptor is closed, with the sources that were still cancelling.
    var closing: ((Int32, Int) -> Void)?

    init(configs: [String], limit: TimeInterval = PeerOutbox.limit, confirms: @escaping (Int32) -> Bool = PeerSocket.isHelper) {
        self.configs = configs; self.limit = limit; self.confirms = confirms
    }

    func post(to address: String, frames: [[String: Any]], completion: @escaping (Result<Bool, PeerFailure>) -> Void) {
        let delivery = Delivery(address, frames, completion)
        let timer = DispatchWorkItem { [weak self] in self?.timeUp(delivery) }
        delivery.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: timer)
        queues[address, default: []].append(delivery)
        if queues[address]?.count == 1 { start(delivery) }
    }
    /// Calls `then` once nothing is under way, or after `limit` seconds.
    func drain(within limit: TimeInterval, then: @escaping () -> Void) {
        var pending: (() -> Void)? = then
        let once = { let then = pending; pending = nil; then?() }
        guard !queues.isEmpty else { return once() }
        whenEmpty = once
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: once)
    }

    private func start(_ delivery: Delivery) {
        do {
            try connect(delivery)
            if delivery.confirms {
                // From the start: a receiver that is full refuses before it has read anything.
                let source = DispatchSource.makeReadSource(fileDescriptor: delivery.fd, queue: .main)
                delivery.reading = source
                delivery.watch(source) { [weak self] in self?.readAnswer(delivery) }
            }
            write(delivery)
        } catch { end(delivery, .failure(error as? PeerFailure ?? .invalid(String(describing: error)))) }
    }
    private func connect(_ delivery: Delivery) throws {
        let path = try PeerJSON.path(delivery.address)
        try PeerRegistry.socket(path)
        var all: [[String: Any]] = []
        if let token = PeerRegistry.token(configs: configs, socket: path) { all.append(["type": "auth", "token": token]) }
        for frame in all + delivery.frames { delivery.bytes.append(try PeerJSON.line(frame)) }
        delivery.fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard delivery.fd >= 0 else { throw PeerFailure.invalid("cannot create outgoing peer socket") }
        var noSignal: Int32 = 1
        setsockopt(delivery.fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(delivery.fd, F_SETFL, O_NONBLOCK)
        guard try PeerSocket.withAddress(path, { Darwin.connect(delivery.fd, $0, $1) }) == 0 else {
            throw PeerFailure.invalid("peer connect failed: \(String(cString: strerror(errno)))")
        }
        // The process that listens, as the kernel knows it.
        var pid: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        delivery.confirms = getsockopt(delivery.fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && confirms(pid)
    }
    private func write(_ delivery: Delivery) {
        while delivery.fd >= 0, delivery.written < delivery.bytes.count {
            let count = delivery.bytes.withUnsafeBytes {
                Darwin.write(delivery.fd, $0.baseAddress! + delivery.written, $0.count - delivery.written)
            }
            if count > 0 { delivery.written += count; continue }
            if errno == EINTR { continue }
            if errno == EAGAIN {
                guard delivery.writing == nil else { return }
                let source = DispatchSource.makeWriteSource(fileDescriptor: delivery.fd, queue: .main)
                delivery.writing = source
                delivery.watch(source) { [weak self] in self?.write(delivery) }
                return
            }
            // The receiver is gone. If it gave a reason, that is still there to read.
            if delivery.confirms { readAnswer(delivery, gone: true) }
            else { end(delivery, .failure(.invalid("peer write failed or timed out"))) }
            return
        }
        guard delivery.fd >= 0 else { return }
        delivery.writing?.cancel(); delivery.writing = nil
        shutdown(delivery.fd, SHUT_WR)
        if !delivery.confirms { end(delivery, .success(false)) }
    }
    private func readAnswer(_ delivery: Delivery, gone: Bool = false) {
        var bytes = [UInt8](repeating: 0, count: 4096)
        while delivery.fd >= 0 {
            let count = Darwin.read(delivery.fd, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN, !gone { return }
            delivery.answered += max(0, count)
            for frame in (try? delivery.answer.push(Data(bytes.prefix(max(0, count))), eof: count <= 0)) ?? [] {
                switch frame["type"] as? String {
                case PeerSocket.taken:
                    let ids = Set(frame["msg_ids"] as? [String] ?? [])
                    let all = delivery.frames.allSatisfy { ($0["msg_id"] as? String).map(ids.contains) ?? false }
                    return end(delivery, all ? .success(true) : .failure(.invalid("not delivered: the receiver could not use the message")))
                case PeerSocket.refused:
                    let refusal = (frame["code"] as? String).flatMap(PeerRefusal.init(rawValue:))
                    let why = "not delivered: \(refusal?.sentence ?? "the receiver refused it")"
                    return end(delivery, .failure(refusal == .denied ? .denied(why) : .invalid(why)))
                default: break
                }
            }
            if delivery.answered > Self.answerLimit { return end(delivery, .failure(.unknown("the receiver's answer is too long", takesIDsOnce: true))) }
            if count <= 0 { return end(delivery, .failure(.unknown("the receiver closed without confirming the message", takesIDsOnce: true))) }
        }
    }
    private func timeUp(_ delivery: Delivery) {
        guard delivery.confirms, delivery.written > 0 else {
            return end(delivery, .failure(.invalid(delivery.fd < 0 ? "not sent: the receiver is busy with earlier messages"
                                                                  : "peer write failed or timed out")))
        }
        delivery.tell(.failure(.unknown("the receiver did not confirm the message within \(Int(limit)) s", takesIDsOnce: true)))
        // The socket stays open, so a receiver that was only late still gets it.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.afterlife) { [weak self] in
            self?.end(delivery, .failure(.unknown("")))
        }
        next(after: delivery)
    }
    private func end(_ delivery: Delivery, _ result: Result<Bool, PeerFailure>) {
        delivery.timer?.cancel(); delivery.timer = nil
        let fd = delivery.fd
        delivery.fd = -1
        delivery.reading?.cancel(); delivery.reading = nil
        delivery.writing?.cancel(); delivery.writing = nil
        if fd >= 0 { delivery.sources.notify(queue: .main) { [weak self] in self?.closing?(fd, delivery.openSources); close(fd) } }
        delivery.tell(result)
        next(after: delivery)
    }
    private func next(after delivery: Delivery) {
        guard var queue = queues[delivery.address], let index = queue.firstIndex(where: { $0 === delivery }) else { return }
        queue.remove(at: index)
        queues[delivery.address] = queue.isEmpty ? nil : queue
        if index == 0, let following = queue.first { start(following) }
        if queues.isEmpty { whenEmpty?() }
    }
}
