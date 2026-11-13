import Foundation

/// Watches the cloud's metadata server for the notice that it is taking this machine back,
/// and reports each change of it. The Linux hostd runs one and hands every change to
/// `HostServerCore.announce`, which pushes it to the controllers.
///
/// - **EC2**: IMDSv2 only, as Flight Deck's machines (and most AMIs now) require: a token from
///   `PUT /latest/api/token`, then `GET /latest/meta-data/spot/instance-action`, which is 404
///   until AWS schedules the interruption and then `{"action":"terminate","time":"…Z"}`. On an
///   on-demand instance it is 404 for ever, which costs one local request per poll.
/// - **GCE**: `GET /computeMetadata/v1/instance/preempted` with `Metadata-Flavor: Google`,
///   "FALSE" until the preemption starts, then "TRUE". GCE gives no time; see `gcpNotice`.
///
/// Every `interval` (5 s), because EC2's notice comes two minutes ahead and GCE's thirty
/// seconds: a slower poll would spend most of GCE's warning not knowing. Each poll is one
/// request to a link-local server that answers in about a millisecond.
///
/// **On a machine that is not a cloud one, it stops.** Detection asks both clouds
/// `detectionAttempts` times, `interval` apart (a hostd started before the network was up
/// must not conclude "no cloud" from its first try), and then goes quiet for the life of the
/// process: no log, no further requests. Once a cloud has answered, a failed poll is a blip,
/// never a reason to stop — a machine whose metadata server hiccuped is still being reclaimed.
public final class InterruptionPoller: @unchecked Sendable {
    public enum Cloud: String, Sendable, Equatable { case aws, gcp }

    public static let interval: TimeInterval = 5
    public static let detectionAttempts = 3
    /// What GCE documents as the time between `preempted` turning TRUE and the stop.
    public static let gcpNoticeSeconds: TimeInterval = 30
    /// IMDSv2's maximum token life. The token is refreshed a minute before it would run out,
    /// or at once when a poll is refused 401.
    static let tokenTTL: TimeInterval = 21_600

    enum Phase: Equatable {
        case detecting(attempt: Int)
        case polling(Cloud)
        case stopped
    }

    private let fetch: MetadataFetching
    private let now: @Sendable () -> Date
    private let onChange: @Sendable (HostInterruption?) -> Void
    private let queue: DispatchQueue

    // Touched only on `queue` (or by a test calling `step()` directly, on one thread).
    private(set) var phase: Phase = .detecting(attempt: 0)
    private(set) var notice: HostInterruption?
    private var token: (value: String, expires: Date)?
    private var running = false

    public init(fetch: MetadataFetching = LinkLocalMetadataClient(),
                now: @escaping @Sendable () -> Date = { Date() },
                queue: DispatchQueue = DispatchQueue(label: "hostd.interruption-poller", qos: .utility),
                onChange: @escaping @Sendable (HostInterruption?) -> Void) {
        self.fetch = fetch
        self.now = now
        self.queue = queue
        self.onChange = onChange
    }

    /// The cloud this machine was found on; nil while detecting, and on a machine with none.
    var cloud: Cloud? {
        if case .polling(let cloud) = phase { return cloud }
        return nil
    }

    /// Polls until `stop()`, or until detection finds no cloud. The first poll is now.
    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            tick()
        }
    }

    public func stop() { queue.async { [self] in running = false } }

    private func tick() {
        guard running, let delay = step() else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.tick() }
    }

    /// One detection try or one poll. Returns the delay until the next, or nil once there is
    /// nothing more to do (no cloud here). Internal so a test drives it without a clock.
    @discardableResult
    func step() -> TimeInterval? {
        switch phase {
        case .stopped:
            return nil
        case .detecting(let attempt):
            if let found = detect() {
                phase = .polling(found)
                return poll(found)
            }
            guard attempt + 1 < Self.detectionAttempts else {
                phase = .stopped
                return nil
            }
            phase = .detecting(attempt: attempt + 1)
            return Self.interval
        case .polling(let cloud):
            return poll(cloud)
        }
    }

    // MARK: - Detection

    /// GCE first: its answer is unmistakable (the `Metadata-Flavor: Google` response header),
    /// while asking it for an EC2 token would only earn a 404. EC2 is whatever hands out a
    /// token.
    private func detect() -> Cloud? {
        if let reply = gcpPreempted(), reply.status == 200,
           reply.headers["metadata-flavor"] == "Google" {
            return .gcp
        }
        if refreshToken() != nil { return .aws }
        return nil
    }

    // MARK: - Polling

    private func poll(_ cloud: Cloud) -> TimeInterval {
        switch cloud {
        case .aws: pollAWS()
        case .gcp: pollGCP()
        }
        return Self.interval
    }

    private func pollAWS() {
        guard let token = currentToken() else { return }
        guard var reply = instanceAction(token) else { return }
        if reply.status == 401 {
            // The token died early (the metadata service restarted). Once more with a new one.
            guard let fresh = refreshToken(), let retry = instanceAction(fresh) else { return }
            reply = retry
        }
        switch reply.status {
        case 404: report(nil)
        case 200: if let notice = Self.awsNotice(reply.body) { report(notice) }
        default: break // A 5xx is a blip: keep what we had and ask again next tick.
        }
    }

    private func pollGCP() {
        guard let reply = gcpPreempted(), reply.status == 200 else { return }
        switch reply.body.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "TRUE":
            // Kept once set: the time is "first seen + 30 s", and re-deriving it every poll
            // would push the deadline later each time.
            if notice?.source != Cloud.gcp.rawValue { report(Self.gcpNotice(seenAt: now())) }
        case "FALSE":
            report(nil)
        default:
            break
        }
    }

    private func report(_ next: HostInterruption?) {
        guard next != notice else { return }
        notice = next
        onChange(next)
    }

    // MARK: - Requests

    private func gcpPreempted() -> MetadataResponse? {
        fetch.fetch(method: "GET", path: "/computeMetadata/v1/instance/preempted",
                    headers: [("Host", "metadata.google.internal"), ("Metadata-Flavor", "Google")])
    }

    private func instanceAction(_ token: String) -> MetadataResponse? {
        fetch.fetch(method: "GET", path: "/latest/meta-data/spot/instance-action",
                    headers: [("X-aws-ec2-metadata-token", token)])
    }

    private func currentToken() -> String? {
        if let token, token.expires > now() { return token.value }
        return refreshToken()
    }

    private func refreshToken() -> String? {
        guard let reply = fetch.fetch(method: "PUT", path: "/latest/api/token",
                                      headers: [("X-aws-ec2-metadata-token-ttl-seconds", String(Int(Self.tokenTTL)))]),
              reply.status == 200
        else { return nil }
        let value = reply.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        token = (value, now().addingTimeInterval(Self.tokenTTL - 60))
        return value
    }

    // MARK: - Notices

    /// EC2's `{"action":"terminate","time":"2026-11-09T08:22:00Z"}`. Nil when it does not
    /// read as that, so a reply this build cannot parse neither invents a notice nor clears
    /// a real one.
    static func awsNotice(_ body: String) -> HostInterruption? {
        struct Action: Decodable { let action: String; let time: String }
        guard let parsed = try? JSONDecoder().decode(Action.self, from: Data(body.utf8)),
              !parsed.action.isEmpty, HostInterruption.parse(parsed.time) != nil
        else { return nil }
        return HostInterruption(action: parsed.action, time: parsed.time, source: Cloud.aws.rawValue)
    }

    static func gcpNotice(seenAt: Date) -> HostInterruption {
        HostInterruption(action: "preempt", time: HostInterruption.format(seenAt.addingTimeInterval(gcpNoticeSeconds)),
                         source: Cloud.gcp.rawValue)
    }
}
