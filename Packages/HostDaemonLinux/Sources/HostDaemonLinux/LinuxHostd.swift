import Foundation
import HostKit
import PairingCore

/// The defaults the CLI contract names (`hostd-install.sh` relies on both).
enum HostdPorts {
    static let serve = 47410
    static let pairing = 47411
}

/// Reported in `host.info`. Bumped by hand with the wire, not derived from git: the container
/// that builds this has no repository metadata to derive it from. 0.2.0: the cloud
/// interruption notice (`InterruptionPoller`, `hostEvent`, `host.info`'s `interruption`), so a
/// controller can tell a cloud machine that will report one from one too old to.
let hostdVersion = "0.2.0"

/// The machine's name as a controller shows it: the hostname without a trailing `.local`, the
/// same trim `HostInfoProbe` applies, so helloAck and host.info agree.
func localHostName() -> String {
    var name = ProcessInfo.processInfo.hostName
    if name.hasSuffix(".local") { name.removeLast(".local".count) }
    return name
}

/// One NIO connection as `HostServerCore` sees it.
///
/// `slot` is the PSK identity the TLS handshake authenticated — never anything the client
/// sends — because it is what revocation and naming are keyed on: a slot taken from a frame
/// would let one controller hello as another and survive the other's revoke.
final class NIOHostPeer: HostPeer, @unchecked Sendable {
    let slot: UUID
    let connection: PSKWebSocketServer.Connection
    /// The core's threading contract: serial per connection, and off the event loop, because
    /// `host.info` shells out and can take ~7 s — on the loop that would stall every other
    /// connection's TLS and pings with it.
    let queue: DispatchQueue

    init(slot: UUID, connection: PSKWebSocketServer.Connection) {
        self.slot = slot
        self.connection = connection
        queue = DispatchQueue(label: "hostd.peer.\(slot.uuidString)")
    }

    func send(text: String) { connection.send(text: text) }
    func close() { connection.close() }
}

/// `serve`: the host core, the controller store, the admin socket and the pairing window, on
/// the NIO TLS-PSK WebSocket listener and the SPAKE2 responder.
final class LinuxHostd: @unchecked Sendable {
    let root: URL
    let port: Int
    let hostName: String
    let store: ControllerStore
    /// Enrollment slots already redeemed, so a revoke cannot reopen one (`enroll`).
    private let spent: SpentEnrollments
    let core: HostServerCore
    /// Kept beside the core, which holds it privately, for the SIGTERM path's `shutdown`.
    private let delegation: DelegationHost
    private let window = PairingWindow()
    private let avahi = AvahiPublisher()
    /// The cloud's "taking this machine back" notice, polled from the metadata server and
    /// handed to the core, which pushes it to every controller. Stops itself on a machine
    /// that is not a cloud one.
    let interruptions: InterruptionPoller

    private let lock = NSLock()
    private var peers: [ObjectIdentifier: NIOHostPeer] = [:]
    /// The slots present at the last store change, so a change can name the ones that left.
    private var knownSlots: Set<UUID>
    private var responder: Task<Void, Never>?

    /// Held across a successful pairing's consume-then-add, and by `status`. Without it a
    /// `pair` poll landing between the two sees the window closed and the count unchanged, and
    /// reports "expired" for a controller that has just paired.
    private let pairingLock = NSLock()

    /// How long this box may sit idle before its controller may stop it, from the enrollment
    /// that created it; nil for a host paired by code. Kept in `<root>/idle.json` because the
    /// one-time enroll file is deleted, and idle reporting must survive a restart.
    var idleThreshold: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return _idleThreshold
    }
    private var _idleThreshold: TimeInterval?

    /// `delegation` defaults to the real router under `root` (runs, checkouts; no screen on
    /// Linux in v1); a test passes its own. The core reports the router's own idle tracker,
    /// so `host.info`'s `idleSince` counts exactly the runs, services and syncs it serves; on
    /// Linux there is no console session to count besides.
    ///
    /// `metadata` is the cloud metadata server the interruption poller asks; a test passes a fake.
    init(root: URL, port: Int, hostName: String, delegation: DelegationHost? = nil,
         metadata: MetadataFetching = LinkLocalMetadataClient()) {
        self.root = root
        self.port = port
        self.hostName = hostName
        store = ControllerStore(root: root)
        spent = SpentEnrollments(root: root)
        let delegation = delegation ?? .standard(root: root, screenSupported: false, idle: IdleTracker())
        self.delegation = delegation
        core = HostServerCore(hostName: { hostName },
                              probe: HostInfoProbe(stateRoot: root, hostdVersion: hostdVersion),
                              endpoints: { Self.advertisedEndpoints(from: HostEndpoints.enumerate(), port: port) },
                              delegation: delegation, idle: delegation.idle)
        interruptions = InterruptionPoller(fetch: metadata) { [core] notice in
            if let notice {
                FileHandle.standardError.write(Data("cloud interruption notice: \(notice.action) at \(notice.time) (\(notice.source))\n".utf8))
            }
            core.announce(notice)
        }
        knownSlots = Set(store.all().map(\.slot))
        _idleThreshold = IdleFile.load(root: root)
    }

    /// This box's `host:port` list for `helloAck`, from a `getifaddrs` walk: loopback and
    /// link-local dropped, a Tailscale (CGNAT) address kept and ranked first, on the port
    /// `serve` listens on. Without it a controller that paired by typing a LAN address never
    /// learns the tailnet one, and loses the host the moment it leaves the LAN.
    ///
    /// No primary interface, unlike the Mac's: Linux has no `SCDynamicStore`, and the tunnel
    /// still outranks the LAN by `IFF_POINTOPOINT` (`tailscale0` is a point-to-point TUN).
    /// Pure, so a test can pin the filter on a fixed interface list.
    static func advertisedEndpoints(from interfaces: [HostEndpoints.Interface], port: Int) -> [String] {
        HostEndpoints.advertised(interfaces, primary: nil, port: UInt16(port))
    }

    /// Binds everything, prints `listening on <port>` once the admin socket also answers (so a
    /// `pair` run straight after it cannot find hostd missing), and serves until killed.
    func run() async throws {
        store.onChange = { [weak self] in self?.storeChanged() }
        // A newly paired controller is stored as "controller"; its first hello names it.
        core.onControllerName = { [weak self] slot, name in self?.rename(slot: slot, to: name) }

        let server = PSKWebSocketServer(
            host: "0.0.0.0", port: port,
            keys: { [store] in
                // Read on every handshake, so a pairing works with no restart and a revoked
                // key is refused on the very next connection. Upper-cased because that is the
                // identity Darwin's `UUID.uuidString` sends, and identities compare as strings.
                Dictionary(store.all().map { ($0.slot.uuidString.uppercased(), [UInt8]($0.secret)) },
                           uniquingKeysWith: { first, _ in first })
            },
            onText: { [weak self] connection, text in self?.received(text, on: connection) },
            onClose: { [weak self] connection in self?.closed(connection) },
            onBinary: { [weak self] connection, data in self?.received(binary: data, on: connection) }
        )
        let channel = try server.start()
        let admin = try AdminSocketServer(path: root.appendingPathComponent("admin.sock").path) {
            [weak self] request in self?.handle(request) ?? .failed("hostd is shutting down")
        }
        let advert = avahi.publish(AvahiPublisher.serviceArguments(hostName: hostName, port: port))
        let signals = Self.onTermination { [avahi, delegation] in
            avahi.stop(advert)
            admin.stop()
            // Every run leads its own process group, so stopping hostd alone would leave them
            // running unowned, in slots the next hostd hands to new runs.
            let done = DispatchSemaphore(value: 0)
            Task {
                await delegation.shutdown()
                done.signal()
            }
            done.wait()
            exit(0)
        }
        // After the listener is up, so a notice found on the first poll has peers to reach
        // (the core replays it to each later hello either way).
        interruptions.start()
        FileHandle.standardOutput.write(Data("listening on \(port)\n".utf8))
        try await channel.closeFuture.get()
        withExtendedLifetime(signals) {}
        avahi.stop(advert)
        admin.stop()
    }

    /// SIGTERM/SIGINT run `body` instead of killing the process outright, so the admin socket
    /// file is unlinked, the avahi children (which would otherwise outlive hostd and keep
    /// advertising a dead port) are stopped, and delegated runs and services are ended.
    private static func onTermination(_ body: @escaping @Sendable () -> Void) -> [DispatchSourceSignal] {
        [SIGTERM, SIGINT].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler(handler: body)
            source.resume()
            return source
        }
    }

    // MARK: - Transport (internal for the router-behind-NIO test)

    func received(_ text: String, on connection: PSKWebSocketServer.Connection) {
        guard let peer = peer(for: connection) else { return connection.close() }
        peer.queue.async { [core] in core.receive(text: text, from: peer) }
    }

    /// Straight from the event loop, in arrival order, never through the peer's queue: a
    /// `sync.push` waiting there for these bytes would otherwise wait on itself. The core
    /// drops it for a connection with no mux (no hello yet).
    func received(binary data: Data, on connection: PSKWebSocketServer.Connection) {
        guard let peer = peer(for: connection) else { return connection.close() }
        core.receive(binary: data, from: peer)
    }

    func closed(_ connection: PSKWebSocketServer.Connection) {
        lock.lock()
        let peer = peers.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
        // Behind any receive still queued for it, which is what "serially per connection" means.
        guard let peer else { return }
        peer.queue.async { [core] in core.peerClosed(peer) }
    }

    /// nil only for an identity that is not a UUID, which the key closure cannot have accepted.
    private func peer(for connection: PSKWebSocketServer.Connection) -> NIOHostPeer? {
        lock.lock(); defer { lock.unlock() }
        if let peer = peers[ObjectIdentifier(connection)] { return peer }
        guard let slot = UUID(uuidString: connection.identity) else { return nil }
        let peer = NIOHostPeer(slot: slot, connection: connection)
        peers[ObjectIdentifier(connection)] = peer
        return peer
    }

    // MARK: - Store

    /// Every slot that left the store is cut off now, not at its next handshake. The core closes
    /// the peers that said hello; the transport's own list also catches a connection of that
    /// slot that has not spoken yet, which the core has never heard of.
    private func storeChanged() {
        lock.lock()
        // Read under this lock, so two changes racing cannot leave `knownSlots` naming a slot
        // that an older read still saw.
        let now = Set(store.all().map(\.slot))
        let gone = knownSlots.subtracting(now)
        knownSlots = now
        let silent = peers.values.filter { gone.contains($0.slot) }
        lock.unlock()
        for slot in gone { core.disconnect(slot: slot) }
        for peer in silent { peer.close() }
    }

    private func rename(slot: UUID, to name: String) {
        // Every hello carries the name, and an unchanged one is not worth a write of the
        // secrets file on each reconnect.
        guard !name.isEmpty, store.all().first(where: { $0.slot == slot })?.name != name else { return }
        do { _ = try store.rename(slot: slot, to: name) } catch {
            FileHandle.standardError.write(Data("could not rename \(slot): \(error)\n".utf8))
        }
    }

    // MARK: - Admin

    func handle(_ request: AdminRequest) -> AdminReply {
        switch request {
        case .status:
            pairingLock.lock(); defer { pairingLock.unlock() }
            return .status(paired: store.all().count, armedUntil: window.current?.expiresAt,
                           listeningPort: port, hostName: hostName)
        case .listControllers:
            return .controllers(store.all().map {
                AdminController(slot: $0.slot, name: $0.name, pairedAt: $0.pairedAt)
            })
        case .revoke(let slot):
            do {
                return try store.revoke(slot: slot) ? .ok : .failed("no controller is paired in slot \(slot)")
            } catch {
                return .failed("could not revoke \(slot): \(error)")
            }
        case .cancelArm:
            pairingLock.lock()
            window.cancel()
            pairingLock.unlock()
            lock.lock(); responder?.cancel(); lock.unlock()
            return .ok
        case .arm:
            return arm()
        case .keepAwake, .setKeepAwake:
            // A Linux host has no display session to keep from locking, and its runs already
            // hold their own systemd-inhibit sleep lock; the option is the macOS host's.
            return .failed("Keeping the host awake while plugged in is available on Mac hosts only.")
        case .enroll(let payload):
            return enroll(payload)
        }
    }

    /// Redeems a one-time enrollment file's payload. Under `pairingLock`, like a code pairing's
    /// add, so two enrolls of one payload racing cannot both pass the "already" checks.
    private func enroll(_ payload: EnrollmentPayload) -> AdminReply {
        let now = Date()
        let key: (slot: UUID, secret: Data)
        do { key = try payload.validate(now: now) }
        catch let error as EnrollmentError { return .failed("enrollment \(Self.describe(error))") }
        catch { return .failed("enrollment refused: \(error)") }
        pairingLock.lock(); defer { pairingLock.unlock() }
        // A reused payload is refused rather than re-added: the store would list the slot twice.
        guard !store.all().contains(where: { $0.slot == key.slot }) else { return .failed("slot already enrolled") }
        // The store check alone stops a reuse only until the slot is revoked: the payload stays
        // valid for `maxAge` and readable from the metadata service, so a revoked controller's
        // key could be enrolled straight back. The spent list survives the revoke and a restart.
        do {
            guard try spent.spend(slot: key.slot, issuedAt: payload.issuedAt, now: now) else {
                return .failed("enrollment already used: slot \(key.slot) was redeemed before, and a revoked "
                    + "controller cannot re-enroll from the same payload")
            }
        } catch SpentEnrollments.Failure.unreadable(let path) {
            return .failed("enrollment refused: cannot read \(path), so cannot tell whether this payload was "
                + "already used; move it aside to accept enrollments again")
        } catch {
            return .failed("could not record the enrollment as used: \(error)")
        }
        do {
            try store.add(PairedController(slot: key.slot, name: payload.controllerName, secret: key.secret,
                                           pairedAt: Date()))
        } catch {
            // Released again, so a disk error does not burn the machine's only enrollment file:
            // `enroll` keeps the file on a refusal, and a retry must be able to redeem it.
            try? spent.forget(key.slot)
            return .failed("could not store the enrolled controller: \(error)")
        }
        let threshold = TimeInterval(payload.idleSeconds)
        lock.lock(); _idleThreshold = threshold; lock.unlock()
        do { try IdleFile.save(threshold, root: root) } catch {
            // The controller is enrolled either way; only idle reporting after a restart is lost.
            FileHandle.standardError.write(Data("could not record the idle threshold: \(error)\n".utf8))
        }
        FileHandle.standardError.write(Data("enrolled controller in slot \(key.slot)\n".utf8))
        return .ok
    }

    static func describe(_ error: EnrollmentError) -> String {
        switch error {
        case .expired: "expired"
        case .notYetValid: "is not valid yet (this machine's clock is behind)"
        case .malformed: "malformed"
        case .wrongVersion: "has an unsupported version"
        }
    }

    /// A fresh code replaces any armed one (PairingWindow's rule), and the old responder is
    /// cancelled and awaited before the new one binds, because both want the pairing port.
    private func arm() -> AdminReply {
        let code = PairingCode.mint()
        pairingLock.lock()
        let expiresAt = window.arm(codeText: code.formatted)
        pairingLock.unlock()
        lock.lock()
        let previous = responder
        previous?.cancel()
        responder = Task { [self] in
            _ = await previous?.value
            await openWindow(code: code, expiresAt: expiresAt)
        }
        lock.unlock()
        return .armed(code: code.formatted, expiresAt: expiresAt)
    }

    private func openWindow(code: PairingCode, expiresAt: Date) async {
        let key = FleetDeviceKey.mint()
        let advert = avahi.publish(AvahiPublisher.pairingArguments(hostName: hostName,
                                                                   port: HostdPorts.pairing))
        defer { avahi.stop(advert) }
        do {
            try await NIOPairingResponder.run(
                code: code, key: key, hostName: hostName, port: HostdPorts.pairing,
                deadline: max(0, expiresAt.timeIntervalSinceNow))
        } catch is CancellationError {
            return   // re-armed or cancelled: the window already belongs to someone else
        } catch {
            FileHandle.standardError.write(Data("pairing window ended: \(error)\n".utf8))
            closeWindow(code: code)
            return
        }
        storePaired(key, code: code)
    }

    /// A burned or unbindable window must stop advertising itself through `status`, or `pair`
    /// would keep showing a code that can no longer pair. Only if it is still this code's.
    private func closeWindow(code: PairingCode) {
        pairingLock.lock(); defer { pairingLock.unlock() }
        if window.current?.code == code.formatted { window.cancel() }
    }

    private func storePaired(_ key: FleetDeviceKey, code: PairingCode) {
        pairingLock.lock(); defer { pairingLock.unlock() }
        // The window's own check, so a code that was superseded while its exchange was in
        // flight cannot add a controller behind the fresh code's back.
        guard window.consume(codeText: code.formatted) else {
            FileHandle.standardError.write(Data("pairing finished after its code was replaced; not stored\n".utf8))
            return
        }
        do {
            try store.add(PairedController(slot: key.slot, name: "controller",
                                           secret: key.secret, pairedAt: Date()))
            FileHandle.standardError.write(Data("paired controller in slot \(key.slot)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("paired, but could not store the controller: \(error)\n".utf8))
        }
    }
}

/// `<root>/idle.json`, `{"idleSeconds":N}`: the enrolled idle threshold. Missing or unreadable
/// reads as nil (no threshold), which only means the host does not report itself idle.
enum IdleFile {
    private struct Body: Codable { let idleSeconds: Int }

    static func load(root: URL) -> TimeInterval? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("idle.json")),
              let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        return TimeInterval(body.idleSeconds)
    }

    static func save(_ threshold: TimeInterval, root: URL) throws {
        try JSONEncoder().encode(Body(idleSeconds: Int(threshold)))
            .write(to: root.appendingPathComponent("idle.json"), options: .atomic)
    }
}
