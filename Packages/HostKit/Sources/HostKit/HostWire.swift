import Foundation

// Wire table (JSON, one frame per message; keys are sorted on encode):
//
//   controller -> host
//     hello     {"t":"hello","v":{major,minor},"caps":[string],"name":string}
//     req       {"t":"req","id":int,"req":{"op":string}}
//   host -> controller
//     helloAck  {"t":"helloAck","v":{major,minor},"caps":[string],"name":string,
//                "endpoints":[string]?}
//     refused   {"t":"refused","reason":{"kind":"majorVersionMismatch","host":{major,minor}}}
//     reply     {"t":"reply","id":int,"rep":{"op":string,"info":{...}}}
//     err       {"t":"err","id":int,"code":string,"message":string}
//     event     {"t":"event","runID":string,"ev":{"kind":string,…}}       (1.1)
//     hostEvent {"t":"hostEvent","ev":{"kind":"interruption","interruption":{action,time,source}?}}
//
// `hostEvent` is about the host itself rather than a run, so it goes, unasked, to every
// helloed controller whose hello listed the `hostEvent` capability (a Linux hostd since 0.2.0
// sends it; no minor bump, since a controller that does not ask is sent nothing new).
// `interruption` absent means "no notice". The host sends its current state on each such
// hello, notice or not, then each change.
//
// The delegated-execution ops, replies and events (1.1) are tabled in
// Delegation/DelegationWire.swift; `HostRequest`/`HostReply` forward every `op` but
// `host.info` to it.
//
// `v` is an object, not a "1.0" string, so no peer ever parses a version out of text and a
// minor of 10 cannot sort before 9. Unknown capability strings are dropped on decode; an
// unknown frame tag or `op` throws.
//
// `endpoints` is the host's own `host:port` list (IPv6 bracketed), best first, so a controller
// learns a tailnet address it has never dialled. Without it a host paired over Bonjour is known
// only by the LAN address that won, and is lost the moment the controller leaves the LAN. It
// is optional both ways: omitted when empty, so a host with nothing to say sends what a build
// from before the field sent, and absent decodes to [], so an older host still acks.
//
// Hand-rolled `t`-tagged Codable, as in FleetKit's PairingFrames: the tag strings are the wire
// contract between a Linux hostd and a Mac controller built months apart, so they are spelled
// out here rather than derived from case names that a refactor could silently rename.

/// `major` is a compatibility break, `minor` an additive change. A host refuses a controller
/// whose major differs; a differing minor is tolerated.
public struct ProtocolVersion: Codable, Sendable, Equatable, Comparable {
    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    /// 1.1 added delegated execution: the `run`, `sync`, `service` and `screen` capabilities,
    /// their ops, and the `event` frame. Additive, so a 1.0 peer still connects; it simply
    /// never advertises the new capabilities, and nothing that needs them is sent to it.
    public static let current = ProtocolVersion(major: 1, minor: 1)

    // Explicit raw values: a Swift rename must not change the wire.
    enum CodingKeys: String, CodingKey {
        case major = "major"
        case minor = "minor"
    }

    public static func < (a: ProtocolVersion, b: ProtocolVersion) -> Bool {
        (a.major, a.minor) < (b.major, b.minor)
    }
}

public enum HostCapability: String, Codable, Sendable {
    case hostInfo = "host.info"
    /// `run.*`: start, attach, signal, cancel, results and artifacts (1.1).
    case run = "run"
    /// `sync.*`: the workspace store (1.1).
    case sync = "sync"
    /// `port.*` and `service.*`: services and their forwards (1.1).
    case service = "service"
    /// `screen.status` and `RunSpec.screen` (1.1). A Linux host never advertises it.
    case screen = "screen"
    /// `SnapshotRef.submodules`: the host brings each submodule to its pin after a checkout.
    /// A host without it ignores the pins, so a controller never sends it a snapshot that has
    /// any (`SnapshotRef.unsupported(on:capabilities:)`).
    case submodules = "submodules"
    /// `SnapshotRef.companions`: the host places each companion repo beside or inside the
    /// checkout. A host without it ignores them, so a controller never sends it a snapshot that
    /// has any (`SnapshotRef.unsupported(on:capabilities:)`).
    case includeRepo = "include-repo"
    /// `RunSpec.argv`: the host hands a run's words to its login shell as positional
    /// parameters instead of parsing them as shell text. A host without it only reads
    /// `RunSpec.command`, so a controller sends it both.
    case runArgv = "run.argv"
    /// `sync.seed`: the host fetches one branch of the repo's remote into its store with a
    /// deploy key the controller sends (`StoreSeed.swift`). A host without it is synced in full.
    case seed = "sync.seed"
    /// Controller → host only: this controller decodes `hostEvent` frames. A host sends them
    /// to no controller without it, so a controller built before them never logs one as an
    /// unreadable frame. Never in a host's `helloAck`.
    case hostEvent = "hostEvent"
}

extension KeyedDecodingContainer {
    /// Capabilities are the additive half of version skew: a newer peer may advertise one this
    /// build has never heard of. Decoding straight into the closed enum would throw and kill
    /// the whole hello, so read strings and drop the unknown ones.
    fileprivate func decodeCapabilities(forKey key: Key) throws -> [HostCapability] {
        try decode([String].self, forKey: key).compactMap(HostCapability.init(rawValue:))
    }
}

/// Controller → host.
public enum HostClientFrame: Codable, Sendable, Equatable {
    case hello(protocolVersion: ProtocolVersion, capabilities: [HostCapability], controllerName: String)
    case request(id: Int, HostRequest)

    enum CodingKeys: String, CodingKey { case t, v, caps, name, id, req }

    private enum Tag: String, Codable { case hello, req }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let v, let caps, let name):
            try c.encode(Tag.hello, forKey: .t)
            try c.encode(v, forKey: .v)
            try c.encode(caps, forKey: .caps)
            try c.encode(name, forKey: .name)
        case .request(let id, let req):
            try c.encode(Tag.req, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(req, forKey: .req)
        }
    }

    /// An unknown tag throws (`Tag` fails to decode) rather than trapping, so a newer peer's
    /// frame costs the receiver one error, not the connection.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Tag.self, forKey: .t) {
        case .hello:
            self = .hello(
                protocolVersion: try c.decode(ProtocolVersion.self, forKey: .v),
                capabilities: try c.decodeCapabilities(forKey: .caps),
                controllerName: try c.decode(String.self, forKey: .name)
            )
        case .req:
            self = .request(id: try c.decode(Int.self, forKey: .id),
                            try c.decode(HostRequest.self, forKey: .req))
        }
    }
}

/// `{"op":"host.info"}`. Keyed by `op` so later requests can add their own fields beside it.
public enum HostRequest: Codable, Sendable, Equatable {
    case hostInfo
    /// Every other op (1.1), encoded flat beside `op` by `DelegationRequest`.
    case delegation(DelegationRequest)

    enum CodingKeys: String, CodingKey { case op }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .hostInfo:
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(HostCapability.hostInfo, forKey: .op)
        case .delegation(let request):
            try request.encode(to: encoder)
        }
    }

    /// `op` is read as a string, not a `HostCapability`: the delegation ops are not
    /// capabilities, and an op this build lacks still throws, from `DelegationRequest`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if try c.decode(String.self, forKey: .op) == HostCapability.hostInfo.rawValue {
            self = .hostInfo
        } else {
            self = .delegation(try DelegationRequest(from: decoder))
        }
    }
}

/// Host → controller.
public enum HostServerFrame: Codable, Sendable, Equatable {
    case helloAck(protocolVersion: ProtocolVersion, capabilities: [HostCapability], hostName: String,
                  endpoints: [String] = [])
    case refused(reason: HostRefusal)
    case reply(id: Int, HostReply)
    case error(id: Int, code: String, message: String)
    /// Something happened to run `runID` (1.1). Unsolicited, so it carries no request `id`;
    /// sent only to a controller attached to that run.
    case event(runID: String, RunEvent)
    /// Something happened to the host itself. Unsolicited, to every helloed controller.
    case hostEvent(HostEvent)

    enum CodingKeys: String, CodingKey { case t, v, caps, name, endpoints, reason, id, rep, code, message, runID, ev }

    private enum Tag: String, Codable { case helloAck, refused, reply, err, event, hostEvent }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .helloAck(let v, let caps, let name, let endpoints):
            try c.encode(Tag.helloAck, forKey: .t)
            try c.encode(v, forKey: .v)
            try c.encode(caps, forKey: .caps)
            try c.encode(name, forKey: .name)
            if !endpoints.isEmpty { try c.encode(endpoints, forKey: .endpoints) }
        case .refused(let reason):
            try c.encode(Tag.refused, forKey: .t)
            try c.encode(reason, forKey: .reason)
        case .reply(let id, let rep):
            try c.encode(Tag.reply, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(rep, forKey: .rep)
        case .error(let id, let code, let message):
            try c.encode(Tag.err, forKey: .t)
            try c.encode(id, forKey: .id)
            try c.encode(code, forKey: .code)
            try c.encode(message, forKey: .message)
        case .event(let runID, let event):
            try c.encode(Tag.event, forKey: .t)
            try c.encode(runID, forKey: .runID)
            try c.encode(event, forKey: .ev)
        case .hostEvent(let event):
            try c.encode(Tag.hostEvent, forKey: .t)
            try c.encode(event, forKey: .ev)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Tag.self, forKey: .t) {
        case .helloAck:
            self = .helloAck(
                protocolVersion: try c.decode(ProtocolVersion.self, forKey: .v),
                capabilities: try c.decodeCapabilities(forKey: .caps),
                hostName: try c.decode(String.self, forKey: .name),
                endpoints: try c.decodeIfPresent([String].self, forKey: .endpoints) ?? []
            )
        case .refused:
            self = .refused(reason: try c.decode(HostRefusal.self, forKey: .reason))
        case .reply:
            self = .reply(id: try c.decode(Int.self, forKey: .id),
                          try c.decode(HostReply.self, forKey: .rep))
        case .err:
            self = .error(
                id: try c.decode(Int.self, forKey: .id),
                code: try c.decode(String.self, forKey: .code),
                message: try c.decode(String.self, forKey: .message)
            )
        case .event:
            self = .event(runID: try c.decode(String.self, forKey: .runID),
                          try c.decode(RunEvent.self, forKey: .ev))
        case .hostEvent:
            self = .hostEvent(try c.decode(HostEvent.self, forKey: .ev))
        }
    }
}

/// `hostEvent`'s `ev`. Keyed by `kind` so later host news can sit beside it; an unknown kind
/// throws, which costs the receiver that one frame.
public enum HostEvent: Codable, Sendable, Equatable {
    /// The host's interruption notice as it now stands: a notice, or nil once there is none.
    case interruption(HostInterruption?)

    enum CodingKeys: String, CodingKey { case kind, interruption }

    private enum Kind: String, Codable { case interruption }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .interruption(let notice):
            try c.encode(Kind.interruption, forKey: .kind)
            try c.encodeIfPresent(notice, forKey: .interruption)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .interruption:
            self = .interruption(try c.decodeIfPresent(HostInterruption.self, forKey: .interruption))
        }
    }
}

/// `{"op":"host.info","info":{…}}`; `op` echoes the request so a reply is self-describing.
public enum HostReply: Codable, Sendable, Equatable {
    case hostInfo(HostInfo)
    /// Every other op's reply (1.1), encoded flat beside `op` by `DelegationReply`.
    case delegation(DelegationReply)

    enum CodingKeys: String, CodingKey { case op, info }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .hostInfo(let info):
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(HostCapability.hostInfo, forKey: .op)
            try c.encode(info, forKey: .info)
        case .delegation(let reply):
            try reply.encode(to: encoder)
        }
    }

    /// As `HostRequest`'s: `op` as a string, and anything but `host.info` is a delegation reply.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if try c.decode(String.self, forKey: .op) == HostCapability.hostInfo.rawValue {
            self = .hostInfo(try c.decode(HostInfo.self, forKey: .info))
        } else {
            self = .delegation(try DelegationReply(from: decoder))
        }
    }
}

/// Why a host closed the door on `hello`. Carries the host's own version so the controller can
/// tell the user which side needs upgrading.
public enum HostRefusal: Codable, Sendable, Equatable {
    case majorVersionMismatch(host: ProtocolVersion)

    enum CodingKeys: String, CodingKey { case kind, host }

    private enum Kind: String, Codable { case majorVersionMismatch }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .majorVersionMismatch(let host):
            try c.encode(Kind.majorVersionMismatch, forKey: .kind)
            try c.encode(host, forKey: .host)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .majorVersionMismatch:
            self = .majorVersionMismatch(host: try c.decode(ProtocolVersion.self, forKey: .host))
        }
    }
}

public enum HostWire {
    /// Sorted keys so the bytes are deterministic (pinned in tests); unescaped slashes so paths
    /// in later frames stay readable on the wire.
    public static func encode<T: Encodable>(_ v: T) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try e.encode(v), as: UTF8.self)
    }

    public static func decode<T: Decodable>(_ t: T.Type, from text: String) throws -> T {
        try JSONDecoder().decode(t, from: Data(text.utf8))
    }
}
