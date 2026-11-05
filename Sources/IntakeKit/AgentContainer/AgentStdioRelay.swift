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
    /// A stream whose writes to the proxy are this far behind is cut (the relay buffers nothing
    /// on its own; this bounds what one stream can hold here).
    static let streamBacklog = 64 * 1024 * 1024

    /// The relay, run by the agent image's `/usr/bin/perl` (perl-base: IO::Select, IO::Socket).
    public static let script = #"""
        use strict; use warnings; use IO::Select; use IO::Socket::INET; use Socket;
        $SIG{PIPE} = 'IGNORE'; binmode STDIN; binmode STDOUT;
        my $l = IO::Socket::INET->new(LocalAddr => '0.0.0.0', LocalPort => 8080, Listen => 64, ReuseAddr => 1) or die "fd-relay: listen: $!\n";
        $l->blocking(0);
        my $r = IO::Select->new($l, \*STDIN);
        my (%sock, %id, %out, %fin, %shut, %done); my $next = 0; my $in = '';
        sub put { my $d = shift; my $o = 0; while ($o < length $d) { my $n = syswrite(STDOUT, $d, length($d) - $o, $o); die "fd-relay: stdout\n" unless defined $n; $o += $n } }
        sub frame { my ($t, $i, $p) = @_; $p = '' unless defined $p; put(pack('CNN', $t, $i, length $p) . $p) }
        sub drop { my $i = shift; $r->remove($sock{$i}) if $r->exists($sock{$i}); close $sock{$i}; delete $id{fileno $sock{$i}}; delete $_->{$i} for \%sock, \%out, \%fin, \%shut, \%done }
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
    private let lock = NSLock()
    private var streams: [UInt32: Stream] = [:]

    public init(proxy: AgentLoginProxy) { self.proxy = proxy }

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
        try? toRelay.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        lock.lock(); let all = Array(streams.values); streams.removeAll(); lock.unlock()
        // Each stream's reader sees the end and closes its own descriptor (never one closed under it).
        for stream in all { stream.queue.async { stream.end() } }
    }

    // MARK: - Frames

    private func send(_ type: UInt8, _ id: UInt32, _ payload: Data = Data()) -> Bool {
        var frame = Data([type])
        withUnsafeBytes(of: id.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        writeLock.lock(); defer { writeLock.unlock() }
        return AgentLoginProxy.writeAll(toRelay.fileHandleForWriting.fileDescriptor, frame)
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
                stream?.deliver(payload)
            case 3:
                lock.lock(); let stream = streams[id]; lock.unlock()
                stream?.queue.async { stream?.finishWriting() }
            default: break
            }
        }
        Self.log.info("the local-model relay ended")
        stop()
    }

    /// A new connection from the agent: one end of a socket pair to the proxy, the other pumped
    /// back to the relay.
    private func open(_ id: UInt32) {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { _ = send(3, id); return }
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
            stream.queue.async { stream.close() }
        }
    }

    /// Our end of one connection: writes to the proxy in order on its own queue, so one slow
    /// stream never holds up another.
    final class Stream: @unchecked Sendable {
        let fd: Int32
        let queue = DispatchQueue(label: "dev.flightdeck.agent-relay.stream")
        private let lock = NSLock()
        private var backlog = 0
        private var closed = false

        init(fd: Int32) { self.fd = fd }

        func deliver(_ data: Data) {
            lock.lock(); backlog += data.count; let over = backlog > AgentStdioRelay.streamBacklog; lock.unlock()
            if over { queue.async { self.finishWriting() }; return }
            queue.async {
                guard !self.closed else { return }
                _ = AgentLoginProxy.writeAll(self.fd, data)
                self.lock.lock(); self.backlog -= data.count; self.lock.unlock()
            }
        }

        /// The agent sent all it will: the proxy reads the end of the request.
        func finishWriting() { if !closed { shutdown(fd, SHUT_WR) } }

        /// Both ways at once (the relay ended): the reader then closes it.
        func end() { if !closed { shutdown(fd, SHUT_RDWR) } }

        /// On the queue, after every write already queued.
        func close() { if !closed { closed = true; Darwin.close(fd) } }
    }
}
