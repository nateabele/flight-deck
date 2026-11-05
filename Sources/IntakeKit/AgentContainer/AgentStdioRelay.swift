import Darwin
import Foundation
import os

/// Docker's way to the user's local model (planning v2 wave 2, stream I). Measured 2026-11-05 on
/// OrbStack 2.2.5 (Docker 29.8.2): a unix socket on the Mac, bind-mounted into a container (the
/// folder or the socket itself, read-only or not, as root or uid 1000), refuses every connect
/// (`ECONNREFUSED`), and a socket a container makes is refused on the Mac the same way. So the
/// Mac's in-process login proxy (`AgentLoginProxy`, the micro-VM's) cannot be handed in as a
/// socket, and the sidecar must not reach the Mac's loopback (`host.docker.internal`).
///
/// Instead the turn's sidecar is a relay with no network but the turn's internal one: `docker run
/// -i` of the agent image's Perl, as uid 1001 with no capability, listening on `fd-proxy:8080`.
/// Every connection the agent makes is carried, framed, over that container's stdin and stdout to
/// this process, which hands each one to the proxy as one end of a socket pair. The proxy applies
/// the plan's rules (chat and models paths, no credential) and alone speaks to the model. The
/// relay is not a boundary: whatever reaches it reaches only the proxy. It exits when its stdin
/// closes, so it dies with the Flight Deck process that started it.
///
/// Frames, both ways: type (1 byte: 1 open, 2 data, 3 end of this side), stream id (4 bytes, big
/// endian), length (4 bytes, big endian), then that many bytes. The relay writes `FDRELAY1\n`
/// once it listens.
public final class AgentStdioRelay: @unchecked Sendable {
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentStdioRelay")
    static let ready = Data("FDRELAY1\n".utf8)
    /// Review I, M-1: backpressure. Bytes for the proxy that it hasn't read yet are held to about
    /// 1 MiB a stream and 8 MiB in all; past that the relay's frames wait (so the sidecar's stdout
    /// does), and a stream that stays over for `stallLimit` seconds is cut.
    static let streamBacklog = 1024 * 1024
    static let totalBacklog = 8 * 1024 * 1024

    /// The relay, run by the agent image's `/usr/bin/perl` (perl-base: IO::Select, IO::Socket).
    public static let script = #"""
        use strict; use warnings; use IO::Select; use IO::Socket::INET; use Socket;
        $SIG{PIPE} = 'IGNORE'; binmode STDIN; binmode STDOUT;
        my $l = IO::Socket::INET->new(LocalAddr => $ENV{FD_RELAY_ADDR} || '0.0.0.0', LocalPort => $ENV{FD_RELAY_PORT} || 8080, Listen => 64, ReuseAddr => 1) or die "fd-relay: listen: $!\n";
        $l->blocking(0);
        my $r = IO::Select->new($l, \*STDIN);
        my (%sock, %id, %out, %fin, %shut, %done); my $next = 0; my $in = '';
        sub put { my $d = shift; my $o = 0; while ($o < length $d) { my $n = syswrite(STDOUT, $d, length($d) - $o, $o); die "fd-relay: stdout\n" unless defined $n; $o += $n } }
        sub frame { my ($t, $i, $p) = @_; $p = '' unless defined $p; put(pack('CNN', $t, $i, length $p) . $p) }
        sub drop { my $i = shift; $r->remove($sock{$i}) if $r->exists($sock{$i}); delete $id{fileno $sock{$i}}; close $sock{$i}; delete $_->{$i} for \%sock, \%out, \%fin, \%shut, \%done }
        put("FDRELAY1\n");
        while (1) {
          my $w = IO::Select->new(map { $sock{$_} } grep { length $out{$_} } keys %sock);
          my ($rd, $wr) = IO::Select->select($r, $w->count ? $w : undef, undef);
          for my $h (@{ $rd || [] }) {
            if ($h == $l) {
              while (my $s = $l->accept) { $s->blocking(0); my $i = ++$next; $sock{$i} = $s; $id{fileno $s} = $i; $out{$i} = ''; $r->add($s); frame(1, $i) }
            } elsif (fileno($h) == fileno(STDIN)) {
              my $n = sysread(STDIN, $in, 1048576, length $in); exit 0 unless $n;
              while (length($in) >= 9) {
                my ($t, $i, $len) = unpack('CNN', $in); last if length($in) < 9 + $len;
                my $p = substr($in, 9, $len); substr($in, 0, 9 + $len, '');
                next unless $sock{$i};
                if ($t == 2) { $out{$i} .= $p } elsif ($t == 3) { $fin{$i} = 1 }
              }
            } else {
              my $i = $id{fileno $h}; next unless defined $i;
              my $n = sysread($h, my $buf, 65536);
              if ($n) { frame(2, $i, $buf) } else { frame(3, $i); $r->remove($h); $done{$i} = 1 }
            }
          }
          for my $h (@{ $wr || [] }) {
            my $i = $id{fileno $h}; next unless defined $i;
            my $n = syswrite($h, $out{$i});
            if (defined $n) { substr($out{$i}, 0, $n, '') } elsif (!$!{EAGAIN}) { $out{$i} = ''; $fin{$i} = 1; $done{$i} = 1 }
          }
          for my $i (keys %sock) {
            if ($fin{$i} && !length $out{$i} && !$shut{$i}) { shutdown($sock{$i}, 1); $shut{$i} = 1 }
            drop($i) if $shut{$i} && $done{$i};
          }
        }
        """#

    private let proxy: AgentLoginProxy
    private let process = Process()
    private let toRelay = Pipe(), fromRelay = Pipe()
    private let writeLock = NSLock()
    private var input: Int32 = -1
    private var inputClosed = false
    private let lock = NSLock()
    private var streams: [UInt32: Stream] = [:]
    private var lastID: UInt32 = 0
    /// Frames sent from the demux's side go through here, never from the demux thread itself:
    /// it must never block on the sidecar's stdin while the sidecar blocks on its stdout.
    private let control = DispatchQueue(label: "dev.flightdeck.agent-relay.control")
    private let room = NSCondition()
    private var backlog = 0
    private(set) var peakBacklog = 0
    var stallLimit: TimeInterval = 30

    public init(proxy: AgentLoginProxy) { self.proxy = proxy }

    var liveStreams: Int { lock.lock(); defer { lock.unlock() }; return streams.count }
    func hasStream(_ id: UInt32) -> Bool { lock.lock(); defer { lock.unlock() }; return streams[id] != nil }

    /// Starts `docker` with `arguments` (a `docker run -i` of the relay) and returns once the
    /// relay listens; throws if it doesn't within `timeout` seconds.
    public func start(docker: String, arguments: [String], environment: [String: String], timeout: TimeInterval = 60) throws(AgentContainerError) {
        process.executableURL = URL(fileURLWithPath: docker)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = toRelay
        process.standardOutput = fromRelay
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw .unavailable("the turn's local-model relay didn't start: \(error.localizedDescription)") }
        writeLock.lock(); input = toRelay.fileHandleForWriting.fileDescriptor; writeLock.unlock()
        let out = fromRelay.fileHandleForReading.fileDescriptor
        var seen = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var byte: UInt8 = 0
        while seen.count < Self.ready.count {
            var poller = pollfd(fd: out, events: Int16(POLLIN), revents: 0)
            let left = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
            guard left > 0, poll(&poller, 1, left) == 1, read(out, &byte, 1) == 1 else { stop(); throw .unavailable("the turn's local-model relay didn't start") }
            seen.append(byte)
        }
        guard seen == Self.ready else { stop(); throw .unavailable("the turn's local-model relay didn't start") }
        Thread.detachNewThread { [self] in demux(out) }
    }

    /// Ends the relay (its stdin closes, so it exits) and every stream.
    public func stop() {
        writeLock.lock()
        if !inputClosed { inputClosed = true; try? toRelay.fileHandleForWriting.close() }
        writeLock.unlock()
        if process.isRunning { process.terminate() }
        lock.lock(); let all = Array(streams.values); streams.removeAll(); lock.unlock()
        // Each stream's reader sees the end and closes its own descriptor (never one closed under it).
        for stream in all { stream.end() }
        room.lock(); room.broadcast(); room.unlock()
    }

    // MARK: - Frames

    private func send(_ type: UInt8, _ id: UInt32, _ payload: Data = Data()) -> Bool {
        var frame = Data([type])
        withUnsafeBytes(of: id.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        writeLock.lock(); defer { writeLock.unlock() }
        guard !inputClosed, input >= 0 else { return false }
        return AgentLoginProxy.writeAll(input, frame)
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count), got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            got += n
        }
        return data
    }

    /// The relay's frames to the proxy, until the relay ends.
    private func demux(_ fd: Int32) {
        while let head = readExactly(fd, 9) {
            let type = head[0]
            let id = head[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let length = Int(head[5..<9].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard length <= 1 << 20, let payload = readExactly(fd, length) else { break }
            switch type {
            case 1: open(id)
            case 2:
                lock.lock(); let stream = streams[id]; lock.unlock()
                guard let stream, !stream.isCut, !stream.isDiscarding else { continue }
                if waitForRoom(stream, payload.count) { deliver(payload, to: stream) } else { stream.cut() }
            case 3:
                lock.lock(); let stream = streams[id]; lock.unlock()
                stream?.queue.async { stream?.finishWriting() }
            default: break
            }
        }
        Self.log.info("the local-model relay ended")
        stop()
    }

    /// Waits until `stream` and the relay as a whole have room for `count` more bytes; false
    /// when they still don't after `stallLimit` seconds.
    private func waitForRoom(_ stream: Stream, _ count: Int) -> Bool {
        let deadline = Date().addingTimeInterval(stallLimit)
        room.lock(); defer { room.unlock() }
        while (stream.backlog > 0 && stream.backlog + count > Self.streamBacklog) || (backlog > 0 && backlog + count > Self.totalBacklog) {
            guard !stream.isCut, room.wait(until: deadline) || Date() < deadline else { return false }
        }
        stream.backlog += count; backlog += count
        peakBacklog = max(peakBacklog, backlog)
        return true
    }

    private func deliver(_ data: Data, to stream: Stream) {
        stream.queue.async { [self] in
            stream.write(data)
            room.lock(); stream.backlog -= data.count; backlog -= data.count; room.broadcast(); room.unlock()
        }
    }

    /// A new connection from the agent: one end of a socket pair to the proxy, the other pumped
    /// back to the relay. Review I: an id not above the last is ignored; over the proxy's limit an
    /// open is ended at once, before any socket pair (M-1).
    private func open(_ id: UInt32) {
        lock.lock()
        guard id > lastID else { lock.unlock(); return }
        lastID = id
        let full = streams.count >= proxy.limits.connections
        lock.unlock()
        if full { control.async { _ = self.send(3, id) }; return }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { control.async { _ = self.send(3, id) }; return }
        var one: Int32 = 1
        setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let stream = Stream(fd: pair[1])
        lock.lock(); streams[id] = stream; lock.unlock()
        proxy.serve(connection: pair[0])
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(stream.fd, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                guard n > 0, send(2, id, Data(buffer[0..<n])) else { break }
            }
            _ = send(3, id)
            lock.lock(); streams[id] = nil; lock.unlock()
            stream.cut()
            room.lock(); room.broadcast(); room.unlock()
            stream.queue.async { stream.close() }
        }
    }

    /// Our end of one connection: writes to the proxy in order on its own queue, so one slow
    /// stream never holds up another (until the relay's backlog is full).
    final class Stream: @unchecked Sendable {
        let fd: Int32
        let queue = DispatchQueue(label: "dev.flightdeck.agent-relay.stream")
        private let lock = NSLock()
        private var closed = false
        private var dropped = false
        /// Bytes queued for the proxy, under the relay's `room`.
        var backlog = 0

        init(fd: Int32) { self.fd = fd }

        var isCut: Bool { lock.lock(); defer { lock.unlock() }; return dropped }
        /// Re-review I, 3: the proxy reads no more of this connection (its request is read), so
        /// whatever else the agent sends on it is dropped here, holding no room.
        var isDiscarding: Bool { lock.lock(); defer { lock.unlock() }; return discarding }
        private var discarding = false

        /// On the queue.
        func write(_ data: Data) {
            lock.lock(); let skip = closed || dropped || discarding; lock.unlock()
            if !skip, !AgentLoginProxy.writeAll(fd, data) { lock.lock(); discarding = true; lock.unlock() }
        }

        /// The agent sent all it will: the proxy reads the end of the request.
        func finishWriting() { lock.lock(); if !closed { shutdown(fd, SHUT_WR) }; lock.unlock() }

        /// Ended both ways, now (a stalled stream, or the relay ended): a write blocked on it
        /// fails, the reader sees the end and closes it. Never closes the descriptor itself.
        func cut() { lock.lock(); dropped = true; if !closed { shutdown(fd, SHUT_RDWR) }; lock.unlock() }

        func end() { cut() }

        /// On the queue, after every write already queued.
        func close() { lock.lock(); if !closed { closed = true; Darwin.close(fd) }; lock.unlock() }
    }
}
