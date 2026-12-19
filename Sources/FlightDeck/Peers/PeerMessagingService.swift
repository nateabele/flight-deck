import AppKit
import Combine
import FleetKit
import Foundation
import IntakeKit
import OSLog

/// What Claude inboxes have said of the app's notices, by message id; empty until one says something.
/// A notice is remembered long after its sender stopped listening: a receipt can come hours later, and
/// one that is not known here is shown to the tab, whose agent sent nothing.
struct NoticeReceipts {
    static let remembered = 256
    private var status: [String: String] = [:]
    private var oldestFirst: [String] = []

    subscript(id: String) -> String? { status[id] }

    mutating func expect(_ id: String) {
        status[id] = ""
        oldestFirst.append(id)
        if oldestFirst.count > Self.remembered { status[oldestFirst.removeFirst()] = nil }
    }
    mutating func record(_ said: String, for id: String) {
        if status[id] != nil { status[id] = said }
    }
}

/// Joins tab identity/lifecycle to Claude's native PID-addressed inboxes. The transport lives
/// in tiny helpers, not SessionStore: an upstream wire change must not destabilize terminals.
@MainActor
final class PeerMessagingService {
    private weak var store: SessionStore?
    private let preferences: PreferencesStore
    private let executable: URL, stateDirectory: URL
    private var helpers: [UUID: PeerHelperProcess] = [:]
    private var starts: [UUID: Task<PeerHelperProcess, Error>] = [:]
    private var labels: [UUID: String] = [:]
    private var subscription: AnyCancellable?
    private var activationSubscriptions: [AnyCancellable] = []
    private var quitSubscription: AnyCancellable?
    private var closed = false
    /// Done once, before the first helper starts: a helper left behind by an older build writes the
    /// same journal as the new one, and takes no lock on it.
    private let swept: Task<Void, Never>
    private var pendingDelivery: [UUID: [String: [String: Any]]] = [:]
    /// Message ids a codex inbox is delivering right now, so a flush on the next tick does not
    /// inject the same message twice while the first request is in flight.
    private var delivering = Set<String>()
    private var approvals: [(UUID, String)] = []
    private var presentingApproval = false
    private var installedSkills = Set<String>()
    private var managedRelays = Set<UUID>()
    /// How long `list` waits for helpers that are not running yet before it answers without them.
    var listStartTimeout: Duration = .seconds(3)
    /// Test seam: runs before a tab's helper process is launched, so a test can make one tab's
    /// start-up arbitrarily slow without a real slow machine.
    var beforeHelperStart: ((Session) async throws -> Void)?
    private var noticeReceipts = NoticeReceipts()
    /// The last notice started for each tab; the next one waits for it.
    private var lastNotice: [UUID: Task<Bool, Never>] = [:]
    /// How long `notify` listens for a Claude inbox to refuse a notice. It answers at once.
    var noticeReceiptWait: Duration = .seconds(1)
    private let sends: PeerSendDeduper
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "peer")

    static func bundledHelper(bundle: Bundle = .main) -> URL? {
        guard let directory = bundle.executableURL?.deletingLastPathComponent() else { return nil }
        let path = directory.appendingPathComponent("flightdeck-peer")
        return FileManager.default.isExecutableFile(atPath: path.path) ? path : nil
    }
    init(store: SessionStore, preferences: PreferencesStore, executable: URL, stateDirectory: URL,
         quitting: NotificationCenter = .default) {
        self.store = store; self.preferences = preferences; self.executable = executable; self.stateDirectory = stateDirectory
        sends = PeerSendDeduper(journal: PeerSendJournal(directory: stateDirectory))
        swept = Task.detached {
            await PeerOrphans.sweep(stateDirectory: stateDirectory, socketDirectory: Self.socketDirectory) {
                Self.logger.notice("\($0, privacy: .public)")
            }
        }
        // Tabs live on when the app quits, and their helpers must not.
        quitSubscription = quitting.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        // $statuses publishes in willSet; defer until the authoritative map and tab list have
        // committed. No timer, `flightdeck ls` subprocess, or fleet scan per helper.
        subscription = store.$statuses.sink { [weak self] _ in
            DispatchQueue.main.async { self?.synchronize() }
        }
        for notification in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeMainNotification] {
            activationSubscriptions.append(NotificationCenter.default.publisher(for: notification).sink { [weak self] _ in
                DispatchQueue.main.async { self?.showApproval() }
            })
        }
    }
    /// Debug can exercise the feature, but not in the folder where the release app's tabs are found.
    private nonisolated static let socketDirectory = SessionDaemon.isDebugBuild ? "/tmp/fd-peer-debug-\(getuid())" : PeerOrphans.defaultSocketDirectory
    private var tabs: [Session] { store?.repos.flatMap(\.sessions) ?? [] }
    /// Read-only diagnostics also let a loopback test address an unadvertised Claude relay
    /// without publishing synthetic Claude runtimes into the user's account registry.
    func endpointAddress(for tab: UUID) -> String? { helpers[tab]?.address }
    func stop() {
        closed = true
        subscription = nil; quitSubscription = nil
        activationSubscriptions.removeAll()
        for task in starts.values { task.cancel() }
        starts.removeAll()
        for helper in helpers.values { helper.stop() }
        helpers.removeAll()
        managedRelays.removeAll()
    }
    private func configDirectories() -> [String] {
        if SessionDaemon.isDebugBuild { return [stateDirectory.appendingPathComponent("debug-registry").path] }
        return Array(Set(PeerRegistry.configurations() + preferences.preferences.accounts(for: .claude).map { $0.home.path })).sorted()
    }

    func synchronize() {
        guard !closed else { return }
        let live = Set(tabs.map(\.id))
        managedRelays.formIntersection(live)
        approvals.removeAll { !live.contains($0.0) }
        for id in Array(helpers.keys) where !live.contains(id) {
            helpers.removeValue(forKey: id)?.stop(); labels[id] = nil; pendingDelivery[id] = nil
        }
        for id in Array(starts.keys) where !live.contains(id) { starts.removeValue(forKey: id)?.cancel() }
        for tab in tabs {
            installInstructions(for: tab)
            // Claude already publishes a genuine native endpoint. Creating a second advertised
            // identity would duplicate every Claude entry in its own ListAgents tool.
            if tab.agent != .claude || managedRelays.contains(tab.id),
               helpers[tab.id]?.address == nil, starts[tab.id] == nil {
                Task { [weak self] in
                    do { _ = try await self?.helper(for: tab) }
                    catch { Self.logger.error("peer start failed for \(tab.id): \(String(describing: error), privacy: .public)") }
                }
            }
            if let helper = helpers[tab.id] {
                let status = store?.status(for: tab.id)?.activity.rawValue ?? "busy"
                let label = tab.title + "\n" + status
                if labels[tab.id] != label {
                    labels[tab.id] = label
                    Task { _ = try? await helper.call("status", ["name": tab.title, "status": status]) }
                }
            }
            flush(tab.id)
        }
        showApproval()
    }
    func observe(_ batch: [SequencedEvent]) {
        for entry in batch {
            switch entry.event {
            case .promptTyped(let tab, let token), .promptExpired(let tab, let token):
                let id = token.uuidString.lowercased()
                guard pendingDelivery[tab]?[id] != nil, let helper = helpers[tab] else { continue }
                pendingDelivery[tab]?[id] = nil
                let method: String
                if case .promptTyped = entry.event { method = "host-accepted" } else { method = "host-failed" }
                Task { _ = try? await helper.call(method, ["message_id": id]) }
            default: break
            }
        }
        synchronize()
    }
    private func installInstructions(for tab: Session) {
        guard !SessionDaemon.isDebugBuild, tab.agent == .codex,
              let source = ClaudePluginLocation.directory(bundle: .main)?.appendingPathComponent("skills/peer-messaging/SKILL.md") else { return }
        let home = CodexDelegateSkill.resolvedHome(tab.accountID.flatMap { preferences.account(id: $0)?.home })
        guard installedSkills.insert(home.path).inserted else { return }
        Task.detached {
            do { try PeerMessagingSkill.install(source: source, home: home) }
            catch { Self.logger.error("could not install messaging instructions: \(String(describing: error), privacy: .public)") }
        }
    }
    private func permissionClass(_ tab: Session) -> String {
        // Never advertise bypass just because some other tab uses it. These are the resolved
        // launch options for this agent/project, not a request field an agent can claim.
        switch preferences.resolvedOptions(for: tab.agent, project: tab.workingDirectory) {
        case .claude(let flags):
            return flags.values["--dangerously-skip-permissions"] == .on
                || flags.values["--permission-mode"] == .value("bypassPermissions") ? "bypass" : "prompting"
        case .codex(let options):
            return options.approvalPolicy == "never" && options.sandbox == "danger-full-access" ? "bypass" : "prompting"
        case .grok, .gemini, .opencode: return "prompting"
        }
    }
    private func helper(for tab: Session) async throws -> PeerHelperProcess {
        if let helper = helpers[tab.id], helper.address != nil { return helper }
        if let task = starts[tab.id] { return try await task.value }
        let configs = configDirectories()
        let task = Task { @MainActor [weak self] () throws -> PeerHelperProcess in
            await self?.swept.value
            guard let self, !self.closed else { throw PeerFailure.invalid("peer service closed") }
            var args = ["serve", "--session", tab.id.uuidString, "--name", tab.title,
                "--agent", tab.agent.rawValue, "--mode", self.permissionClass(tab),
                "--state-dir", self.stateDirectory.appendingPathComponent(tab.id.uuidString.lowercased()).path,
                "--advertise", tab.agent == .claude ? "false" : "true"]
            for config in configs { args += ["--config", config] }
            if SessionDaemon.isDebugBuild {
                // Debug can exercise the feature, but it must not publish a second copy of
                // every live agent into release account registries.
                let root = self.stateDirectory.appendingPathComponent("debug-registry").path
                args = ["serve", "--session", tab.id.uuidString, "--name", tab.title,
                    "--agent", tab.agent.rawValue, "--mode", self.permissionClass(tab),
                    "--state-dir", self.stateDirectory.appendingPathComponent(tab.id.uuidString.lowercased()).path,
                    "--config", root, "--socket-dir", Self.socketDirectory]
            }
            let helper = PeerHelperProcess(executable: self.executable, arguments: args, directory: tab.transcriptDirectory)
            helper.onEvent = { [weak self] event in self?.event(event, tab: tab.id) }
            try await self.beforeHelperStart?(tab)
            try await helper.start()
            guard !Task.isCancelled, self.tabs.contains(where: { $0.id == tab.id }) else {
                helper.stop(); throw PeerFailure.invalid("tab closed while its peer endpoint was starting")
            }
            self.helpers[tab.id] = helper
            self.managedRelays.insert(tab.id)
            // Restart an unexpectedly lost endpoint even if its agent stays idle. A failed
            // initial start is not retried here, avoiding a spawn loop on a bad directory.
            helper.onExit = { [weak self] in
                guard let self else { return }
                self.helpers[tab.id] = nil; self.labels[tab.id] = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.synchronize() }
            }
            _ = try await helper.call("status", ["status": self.store?.status(for: tab.id)?.activity.rawValue ?? "busy"])
            if let pending = try await helper.call("pending") as? [String: Any] {
                for event in pending["messages"] as? [[String: Any]] ?? [] { self.event(event, tab: tab.id) }
                for id in pending["held"] as? [String] ?? [] {
                    if !self.approvals.contains(where: { $0.0 == tab.id && $0.1 == id }) { self.approvals.append((tab.id, id)) }
                }
            }
            self.flush(tab.id)
            self.showApproval()
            return helper
        }
        starts[tab.id] = task
        defer { starts[tab.id] = nil }
        return try await task.value
    }
    private func event(_ event: [String: Any], tab: UUID) {
        switch event["type"] as? String {
        case "message":
            guard let frame = event["frame"] as? [String: Any], let id = frame["msg_id"] as? String else { return }
            // The answer to a `peer ask` this tab is blocked on goes back through that call, not into the tab a second time.
            if answer(event: event, tab: tab) {
                Task { _ = try? await helpers[tab]?.call("host-accepted", ["message_id": id]) }
                return
            }
            pendingDelivery[tab, default: [:]][id] = event
            flush(tab)
        case "held":
            if let id = event["message_id"] as? String { approvals.append((tab, id)); showApproval() }
        case "receipt" where Self.receiptSubject(event).map { noticeReceipts[$0] != nil } == true:
            let status = (event["frame"] as? [String: Any])?["status"] as? String
            if let id = Self.receiptSubject(event), let status { noticeReceipts.record(status, for: id) }
        case "idle_notice", "receipt":
            if event["type"] as? String == "idle_notice", event["deliver"] as? Bool != true { return }
            guard let frame = event["frame"] as? [String: Any] else { return }
            // Notices carry status, not authority. Cross-class idle detail was stripped by the
            // helper; the main app never reconstructs it from the private journal.
            if let store, let text = try? String(data: PeerJSON.data(frame), encoding: .utf8) {
                let notice = PeerMessageEnvelope.transportNoticeHeader + "\n" + text
                let token = UUID(uuidString: frame["msg_id"] as? String ?? "") ?? UUID()
                if let inbox = store.codexPeerInbox(for: tab) {
                    Task { @MainActor in
                        if (try? await inbox.deliver(id: "notice-" + token.uuidString, text: notice)) == .notAttached {
                            _ = store.submitPrompt(notice, token: token, to: tab)
                        }
                    }
                } else {
                    _ = store.submitPrompt(notice, token: token, to: tab)
                }
            }
        case "error": Self.logger.error("\(event["message"] as? String ?? "peer error", privacy: .public)")
        default: break
        }
    }
    private func flush(_ tab: UUID) {
        guard let store else { return }
        let ordered = (pendingDelivery[tab] ?? [:]).sorted {
            ($0.value["seq"] as? Int ?? 0) < ($1.value["seq"] as? Int ?? 0)
        }
        for (id, event) in ordered {
            guard let text = event["text"] as? String else { continue }
            // A Claude tab's relay exists only because the tab sent through the CLI, and what
            // comes back to it is from a Claude on another account that cannot reach this tab's
            // native inbox. It goes into that inbox from the relay, never typed as the user.
            if tabs.first(where: { $0.id == tab })?.agent == .claude {
                guard delivering.insert(id).inserted else { continue }
                Task { @MainActor [weak self] in
                    defer { self?.delivering.remove(id) }
                    guard let self else { return }
                    let outcome = await self.relayToNativeClaude(tab: tab, event: event, text: text)
                    switch outcome {
                    case .delivered, .refused:
                        guard self.pendingDelivery[tab]?.removeValue(forKey: id) != nil else { return }
                        let method = outcome == .delivered ? "host-accepted" : "host-failed"
                        _ = try? await self.helpers[tab]?.call(method, ["message_id": id])
                    case .noNativeInbox:
                        _ = self.store?.submitPrompt(text, token: UUID(uuidString: id) ?? UUID(), to: tab)
                    }
                }
                continue
            }
            // A codex tab on its account's shared daemon takes the message as a tool result —
            // see `CodexPeerInbox` — and only falls back to a typed prompt if the daemon turns
            // out not to hold its thread.
            if let inbox = store.codexPeerInbox(for: tab) {
                guard delivering.insert(id).inserted else { continue }
                Task { @MainActor [weak self] in
                    defer { self?.delivering.remove(id) }
                    do {
                        switch try await inbox.deliver(id: id, text: text) {
                        case .delivered:
                            guard let self, self.pendingDelivery[tab]?.removeValue(forKey: id) != nil else { return }
                            _ = try? await self.helpers[tab]?.call("host-accepted", ["message_id": id])
                        case .notAttached:
                            _ = self?.store?.submitPrompt(text, token: UUID(uuidString: id) ?? UUID(), to: tab)
                        }
                    } catch {
                        Self.logger.error("peer inbox delivery failed for \(tab): \(String(describing: error), privacy: .public)")
                    }
                }
                continue
            }
            let result = store.submitPrompt(text, token: UUID(uuidString: id) ?? UUID(), to: tab)
            // A queued ack is not delivery. Keep the durable pending entry until the store
            // emits promptTyped; a crash while a permission dialog is up must not lose it.
            if let error = result.errorCode, error != "not_running" {
                Self.logger.error("peer input deferred for \(tab): \(error, privacy: .public)")
            }
        }
    }
    enum RelayOutcome: Equatable { case delivered, refused, noNativeInbox }

    /// Hands a message that reached a Claude tab's relay to that tab's own native inbox, sent
    /// by the relay as itself. It cannot be sent as the original peer: receivers check that a
    /// frame's sender address belongs to the connecting process (see `PeerSocket`). So the
    /// original `<cross-session-message>` travels inside, with who sent it and how to answer.
    ///
    /// A message whose sender is this tab's own native endpoint is refused rather than handed
    /// back: that is the tab answering its relay with `SendMessage`, and delivering it would
    /// echo the tab's own words to it.
    private func relayToNativeClaude(tab: UUID, event: [String: Any], text: String) async -> RelayOutcome {
        guard let helper = helpers[tab], let session = tabs.first(where: { $0.id == tab }),
              case let peers = await candidates(),
              let native = peers.first(where: { ($0["tabId"] as? String) == tab.uuidString.lowercased() }),
              let address = native["address"] as? String, address != helper.address
        else { return .noNativeInbox }
        if event["from"] as? String == address { return .refused }
        let name = Self.attribute("from-name", in: text) ?? "the sender"
        let note = """
            [Relayed by Flight Deck: \(name) replied to this tab's Flight Deck relay, the address \
            this tab's flightdeck peer send messages carry. Reply with flightdeck peer send \
            "\(name)" '...'; a SendMessage to the relay address would only come back to this tab.]
            """
        do {
            _ = try await helper.call("send", ["to": address, "message": text + "\n\n" + note,
                                               "session_id": session.pinnedConversationID.uuidString.lowercased()])
            return .delivered
        } catch {
            Self.logger.error("relay to native inbox failed for \(tab): \(String(describing: error), privacy: .public)")
            return .noNativeInbox
        }
    }

    // Canvas uses this narrow native-only route. Calling flush would also allow
    // three prompt/keystroke fallbacks and silently change the user's send authority.
    func canvasNativeEndpoint(tab: UUID, conversation: UUID) async -> String? {
        guard tabs.first(where: { $0.id == tab })?.pinnedConversationID == conversation else { return nil }
        let configs = configDirectories()
        let native = await Task.detached { PeerRegistry.sessions(configs: configs) }.value
        guard tabs.first(where: { $0.id == tab })?.pinnedConversationID == conversation else { return nil }
        let matches = native.filter { ($0["sessionId"] as? String)?.lowercased() == conversation.uuidString.lowercased() }
        return matches.count == 1 ? matches[0]["address"] as? String : nil
    }
    func deliverCanvasNative(tab: UUID, conversation: UUID, expectedGeneration: String,
                             generation: () -> String, text: String, enabled: () -> Bool) async throws -> CanvasDeliveryOutcome {
        guard enabled(), let session = tabs.first(where: { $0.id == tab && $0.agent == .claude && $0.pinnedConversationID == conversation }),
              let endpoint = await canvasNativeEndpoint(tab: tab, conversation: conversation), generation() == expectedGeneration else { return .unavailable }
        // Failing to start the helper happens before any send, so it is not a handoff.
        guard let source = try? await helper(for: session) else { return .unavailable }
        guard enabled(), tabs.first(where: { $0.id == tab })?.pinnedConversationID == conversation,
              let current = await canvasNativeEndpoint(tab: tab, conversation: conversation),
              current == endpoint, generation() == expectedGeneration else { return .unavailable }
        // The endpoint lookup above suspends; recheck native permission after it.
        guard enabled() else { return .unavailable }
        _ = try await source.call("send", ["to": current, "message": text, "session_id": conversation.uuidString.lowercased()])
        return .accepted
    }

    // MARK: - App notices

    /// Tells `tab`'s agent something from Flight Deck itself, which has no tab to send from.
    /// Returns whether the agent has it; on false the caller must say it another way.
    ///
    /// It goes where a peer message to that agent goes, so it interrupts no more than one does:
    /// Claude's native inbox, a codex thread's `CodexPeerInbox`, else typed. Claude is never typed
    /// into: what reaches it outside its inbox reads as its user.
    ///
    /// Nothing is sent to a frozen tab, or to an agent that waits for a person's answer
    /// (`SessionStore.isClosedToNotices`). Decided here, where every notice passes.
    ///
    /// One at a time for each tab, so that notices are read in the order they were given.
    func notify(tab: UUID, text: String) async -> Bool {
        let previous = lastNotice[tab]
        let task = Task { @MainActor in
            _ = await previous?.value
            return await sendNotice(tab: tab, text: text)
        }
        lastNotice[tab] = task
        let told = await task.value
        if lastNotice[tab] == task { lastNotice[tab] = nil }
        return told
    }

    private func sendNotice(tab: UUID, text: String) async -> Bool {
        guard let store, await !store.isClosedToNotices(tab),
              let session = tabs.first(where: { $0.id == tab }) else { return false }
        let text = DeliveryPlanner.asNotice(text)
        if session.agent == .claude { return await notifyNativeClaude(session, text) }
        if let inbox = store.codexPeerInbox(for: tab) {
            do {
                if try await inbox.deliver(id: "notice-" + UUID().uuidString, text: text) == .delivered { return true }
            } catch {
                // It may have landed, so it is not typed as well.
                Self.logger.error("app notice to \(tab) failed: \(String(describing: error), privacy: .public)")
                return false
            }
            guard await !store.isClosedToNotices(tab) else { return false }
        }
        let token = UUID()
        if await store.typeAppPrompt(text, token: token, to: tab) { return true }
        store.withdrawQueuedPrompt(token, from: tab)
        return false
    }

    /// Sent by the tab's own relay, as `deliverCanvasNative` is: no other sender is sure to share
    /// the tab's account and permission class.
    private func notifyNativeClaude(_ session: Session, _ text: String) async -> Bool {
        let tab = session.id, conversation = session.pinnedConversationID
        guard let endpoint = await canvasNativeEndpoint(tab: tab, conversation: conversation),
              let relay = try? await helper(for: session),
              // Starting the relay suspends; the tab may have moved to another conversation, or frozen.
              await canvasNativeEndpoint(tab: tab, conversation: conversation) == endpoint,
              await store?.isClosedToNotices(tab) == false else { return false }
        let id = UUID().uuidString.lowercased()
        noticeReceipts.expect(id)
        do {
            _ = try await relay.call("send", ["to": endpoint, "message": text, "msg_id": id,
                                              "session_id": conversation.uuidString.lowercased()])
        } catch {
            Self.logger.error("app notice to \(tab) failed: \(String(describing: error), privacy: .public)")
            return false
        }
        // An inbox that holds the message for a person, or turns it away, says so at once. Its
        // agent has not been told, and a hold can expire unread.
        let deadline = ContinuousClock.now + noticeReceiptWait
        while noticeReceipts[id] != "delivered" {
            if ["held", "denied", "expired"].contains(noticeReceipts[id]) { return false }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// The message a receipt is about.
    private nonisolated static func receiptSubject(_ event: [String: Any]) -> String? {
        (event["frame"] as? [String: Any])?["orig_msg_id"] as? String
    }

    /// The value of `name="…"` in a `<cross-session-message>` opening tag.
    static func attribute(_ name: String, in text: String) -> String? {
        guard let start = text.range(of: name + "=\""),
              let end = text[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(text[start.upperBound..<end])
    }

    private func showApproval() {
        guard !presentingApproval, !approvals.isEmpty, let window = NSApp.mainWindow else { return }
        let (tab, id) = approvals[0]
        guard let helper = helpers[tab] else { return }
        approvals.removeFirst()
        presentingApproval = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let frame = try await helper.call("held-body", ["message_id": id]) as? [String: Any] ?? [:]
                let body = (frame["message"] as? [String: Any])?["content"] as? String ?? ""
                let alert = NSAlert()
                alert.messageText = "Held message from another agent"
                alert.informativeText = "The sender and recipient use different permission classes. Deliver this message to \(self.tabs.first(where: { $0.id == tab })?.title ?? "the tab")?\n\n" + String(body.prefix(4000))
                alert.addButton(withTitle: "Deny")
                alert.addButton(withTitle: "Deliver this message")
                alert.beginSheetModal(for: window) { [weak self] response in
                    Task { @MainActor in
                        _ = try? await helper.call("approve", ["message_id": id, "accept": response == .alertSecondButtonReturn])
                        self?.presentingApproval = false; self?.showApproval()
                    }
                }
            } catch { self.presentingApproval = false; self.showApproval() }
        }
    }
    func request(_ request: WirePeerRequest, caller: ControlCaller) async throws -> String {
        guard ["list", "send", "ask", "receive", "whoami"].contains(request.operation), request.after >= 0 else {
            throw PeerFailure.invalid("invalid peer operation or cursor")
        }
        // The tab the caller runs in, as the app resolved it. A codex command cannot know this
        // itself: its environment is the shared daemon's (see `ControlCallerHello`), so the CLI
        // asks here before it can resolve `self`.
        if request.operation == "whoami" {
            guard case .session(let id) = caller else { throw PeerFailure.invalid("not running inside a Flight Deck tab") }
            return String(decoding: try PeerJSON.data(["tabId": id.uuidString]), as: UTF8.self)
        }
        let sourceID: UUID?
        switch caller {
        case .session(let id):
            guard request.source == nil || request.source == id else { throw PeerFailure.invalid("cannot impersonate another tab") }
            sourceID = id
        case .human: sourceID = request.source
        case .invalid: throw PeerFailure.invalid("invalid tab token")
        // A planning runner is no tab: it has no inbox and no one to speak as.
        case .intakeRunner: throw PeerFailure.invalid("a planning runner cannot message tabs")
        }
        synchronize()
        let result: Any
        // `id` is the same handle `flightdeck ls --json` prints, so a lookup written for one works on the other.
        if request.operation == "list" {
            result = await listing().map { peer in
                var peer = peer; peer["id"] = peer["tabId"] ?? peer["sessionId"]; return peer
            }
        } else {
            guard let sourceID, let tab = tabs.first(where: { $0.id == sourceID }) else {
                throw PeerFailure.invalid("run inside a Flight Deck tab, or use --from TAB_UUID from a human shell")
            }
            let source = try await helper(for: tab)
            if request.operation == "receive" { result = try await source.call("receive", ["after": request.after]) }
            else {
                guard let target = request.target, let message = request.message,
                      !message.isEmpty || (request.operation == "send" && request.notifyWhenIdle) else {
                    throw PeerFailure.invalid("provide a target and message")
                }
                // Candidates, not `listing()`: resolving a target must not start any other tab's helper.
                let peers = await candidates()
                let peer: [String: Any]
                if let match = try Self.resolve(target: target, in: peers) { peer = match }
                else { _ = try PeerJSON.path(target); peer = ["address": target] }
                guard peer["tabId"] as? String != sourceID.uuidString.lowercased(), let address = try await address(of: peer) else {
                    throw PeerFailure.invalid("cannot message this same tab")
                }
                if request.operation == "send", let answered = answer(from: tab, to: peer, text: message) {
                    result = ["status": "sent", "to": address, "answered": answered]
                } else {
                    var params: [String: Any] = ["to": address, "notify_when_idle": request.operation == "send" && request.notifyWhenIdle]
                    if let session = peer["sessionId"] { params["session_id"] = session }
                    if request.operation == "ask" {
                        result = try await ask(from: tab, source: source, peer: peer, params: params, message: message,
                                               timeout: max(1, min(request.timeout ?? 110, 3600)))
                    } else {
                        params["message"] = message
                        let sendParams = params
                        result = try await sends.send(.init(source: tab.id, target: peer["tabId"] as? String ?? address, message: message,
                                                            notifyWhenIdle: request.notifyWhenIdle)) { ids in
                            try await source.call("send", sendParams.merging(
                                ["msg_id": ids.message, "subscription_id": ids.subscription]) { $1 })
                        }
                    }
                }
            }
        }
        return String(decoding: try PeerJSON.data(result), as: UTF8.self)
    }

    // MARK: - target resolution

    /// The shortest id prefix accepted as a prefix search; the same floor `CLISessionResolver` uses.
    private nonisolated static let minimumPrefixLength = 4

    /// Resolves the TARGET of `peer send/ask` the way the session verbs resolve theirs, in order:
    /// an exact `uds:` address or full tab/session id; an exact title, then a case-insensitive
    /// one; then a unique 4+ character prefix of a tab or session id (hyphens allowed).
    /// Returns nil for an unlisted `uds:` address, which the caller may use directly.
    nonisolated static func resolve(target: String, in peers: [[String: Any]]) throws -> [String: Any]? {
        let lowered = target.lowercased()
        func ids(_ peer: [String: Any]) -> [String] {
            ["tabId", "sessionId"].compactMap { (peer[$0] as? String)?.lowercased() }
        }
        let stages: [([String: Any]) -> Bool] = [
            { ids($0).contains(lowered) || $0["address"] as? String == target },
            { $0["name"] as? String == target },
            { ($0["name"] as? String)?.lowercased() == lowered },
            { target.count >= minimumPrefixLength && ids($0).contains { $0.hasPrefix(lowered) } },
        ]
        for stage in stages {
            let matches = peers.filter(stage)
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 {
                let list = matches.map(describe).joined(separator: ", ")
                throw PeerFailure.invalid("ambiguous peer \(target); matches \(list). Use a longer id prefix or the full tab UUID")
            }
        }
        if target.hasPrefix("uds:") { return nil }
        let names = peers.compactMap { $0["name"] as? String }
        let shown = names.prefix(10).joined(separator: ", ")
        let more = names.count > 10 ? ", and \(names.count - 10) more" : ""
        throw PeerFailure.invalid("no reachable peer \(target)" + (names.isEmpty ? "" : "; reachable tabs: \(shown)\(more)"))
    }

    /// `name (short id)`, the form candidate lists use.
    private nonisolated static func describe(_ peer: [String: Any]) -> String {
        let id = (peer["tabId"] as? String ?? peer["sessionId"] as? String ?? "").prefix(8)
        return "\(peer["name"] as? String ?? "unnamed") (\(id))"
    }

    // MARK: - ask: one call that sends a question and returns its answer

    /// A question from `tab` that is still waiting for `peerTab` (or the raw `peerAddress`) to answer.
    private struct PendingAsk {
        let tab: UUID, peerTab: String?, peerAddress: String, peerName: String, startedAt: Date
        let continuation: CheckedContinuation<[String: Any]?, Error>
    }
    private var asks: [UUID: PendingAsk] = [:]

    /// Sends `message` and holds the caller until the peer answers or `timeout` seconds pass.
    ///
    /// The answer is caught on either route a peer replies by: `flightdeck peer send` naming the
    /// asking tab (`answer(from:to:text:)`), or a native `SendMessage` to the message's `from`
    /// address, the asking tab's relay (`event(_:tab:)`). A caught answer is returned here and is
    /// not delivered to the tab again. After a timeout nothing is held back: a late answer reaches
    /// the tab as an ordinary peer message.
    private func ask(from tab: Session, source: PeerHelperProcess, peer: [String: Any], params: [String: Any],
                     message: String, timeout: Int) async throws -> [String: Any] {
        let id = UUID(), started = Date()
        let peerName = peer["name"] as? String ?? peer["address"] as? String ?? "the peer"
        var params = params
        params["message"] = message + """


            [Flight Deck: "\(tab.title)" is waiting for your answer. Send it as ONE message: \
            flightdeck peer send \(tab.id.uuidString.lowercased()) '<answer>'. It is returned to the asker directly.]
            """
        let reply: [String: Any]? = try await withCheckedThrowingContinuation { continuation in
            asks[id] = PendingAsk(tab: tab.id, peerTab: peer["tabId"] as? String, peerAddress: peer["address"] as? String ?? "",
                                  peerName: peerName, startedAt: started, continuation: continuation)
            Task { @MainActor [weak self] in
                do { _ = try await source.call("send", params) }
                catch { self?.finishAsk(id, .failure(error)); return }
                try? await Task.sleep(for: .seconds(timeout))
                self?.finishAsk(id, .success(nil))
            }
        }
        guard let reply else {
            return ["status": "no_reply", "to": peerName, "waited": timeout,
                    "note": "No answer yet. It will reach this tab as an ordinary peer message; do not poll for it."]
        }
        return reply.merging(["status": "replied", "seconds": Int(Date().timeIntervalSince(started).rounded())]) { $1 }
    }

    private func finishAsk(_ id: UUID, _ result: Result<[String: Any]?, Error>) {
        asks.removeValue(forKey: id)?.continuation.resume(with: result)
    }

    /// A `flightdeck peer send` from `tab` to `peer` that answers a question `peer` is waiting on.
    /// Returns what the send reports in place of a delivery, or nil if no question matches.
    private func answer(from tab: Session, to peer: [String: Any], text: String) -> String? {
        guard let asker = (peer["tabId"] as? String).flatMap(UUID.init(uuidString:)),
              let match = asks.filter({ $0.value.tab == asker && $0.value.peerTab == tab.id.uuidString.lowercased() })
                .min(by: { $0.value.startedAt < $1.value.startedAt }) else { return nil }
        finishAsk(match.key, .success(["from": tab.title, "reply": text]))
        return "returned to \(peer["name"] as? String ?? "the asker")'s waiting flightdeck peer ask"
    }

    /// The question a message that reached `tab`'s relay answers, if `tab` is waiting on its sender.
    private func answer(event: [String: Any], tab: UUID) -> Bool {
        guard let from = event["from"] as? String,
              let content = ((event["frame"] as? [String: Any])?["message"] as? [String: Any])?["content"] as? String,
              let match = asks.filter({ entry in
                  entry.value.tab == tab && (entry.value.peerAddress == from
                      || entry.value.peerTab.flatMap(UUID.init(uuidString:)).flatMap { helpers[$0]?.address } == from)
              }).min(by: { $0.value.startedAt < $1.value.startedAt }) else { return false }
        finishAsk(match.key, .success(["from": match.value.peerName, "reply": Self.body(of: content)]))
        return true
    }

    /// The text inside a `<cross-session-message …>` envelope.
    nonisolated static func body(of content: String) -> String {
        guard content.hasPrefix("<cross-session-message"), let open = content.range(of: ">\n"),
              let close = content.range(of: "\n</cross-session-message>", options: .backwards),
              open.upperBound <= close.lowerBound else { return content }
        return String(content[open.upperBound..<close.lowerBound])
    }

    // MARK: - listing

    /// What `peer list` shows. Helpers that are not running yet are started concurrently and
    /// waited for at most `listStartTimeout`; a slow one keeps starting in the background and is
    /// complete on the next call. A tab still starting is listed with no `address` and status
    /// "starting", so `list` never blocks on the slowest helper and never hides a tab.
    private func listing() async -> [[String: Any]] {
        let missing = tabs.filter { $0.agent != .claude && helpers[$0.id]?.address == nil }
        await startHelpers(for: missing, within: listStartTimeout)
        return await candidates().map { peer in
            guard peer["address"] == nil else { return peer }
            var peer = peer; peer["status"] = "starting"; return peer
        }
    }

    /// Every tab and native Claude endpoint a message could go to, without starting anything.
    /// A non-Claude tab whose helper is not running is still a candidate, by name and tab id,
    /// but has no `address` until `address(of:)` starts its helper.
    private func candidates() async -> [[String: Any]] {
        // Registry reads include UTC PID fingerprints and potentially many ps calls. Never
        // put that work on the UI actor, especially while the app has dozens of tabs open.
        let configs = configDirectories()
        let native = await Task.detached { PeerRegistry.sessions(configs: configs) }.value
        var result: [[String: Any]] = []
        var used = Set<String>()
        for tab in tabs {
            if tab.agent == .claude {
                let matches = native.filter { ($0["sessionId"] as? String)?.lowercased() == tab.pinnedConversationID.uuidString.lowercased() }
                // Duplicate native runtimes are not silently chosen; that is precisely how a
                // stale debug app can send a task to the wrong live copy of a conversation.
                guard matches.count == 1, var peer = matches.first else { continue }
                peer["name"] = tab.title; peer["tabId"] = tab.id.uuidString.lowercased()
                result.append(peer); used.insert(peer["address"] as? String ?? "")
            } else {
                var peer: [String: Any] = ["name": tab.title, "tabId": tab.id.uuidString.lowercased(),
                    "sessionId": tab.id.uuidString.lowercased(), "agent": tab.agent.rawValue,
                    "status": store?.status(for: tab.id)?.activity.rawValue ?? "unknown"]
                if let address = helpers[tab.id]?.address { peer["address"] = address; used.insert(address) }
                result.append(peer)
            }
        }
        for peer in native where !used.contains(peer["address"] as? String ?? "") { result.append(peer) }
        return result
    }

    /// The address to send `peer` to. Starts (or joins the start of) only that tab's own helper.
    private func address(of peer: [String: Any]) async throws -> String? {
        if let address = peer["address"] as? String { return address }
        guard let id = (peer["tabId"] as? String).flatMap(UUID.init(uuidString:)),
              let tab = tabs.first(where: { $0.id == id }) else { return nil }
        return try await helper(for: tab).address
    }

    /// Starts `tabs`' helpers concurrently and returns when all are ready, or after `timeout`.
    /// The starts are not cancelled on timeout: `helper(for:)` shares one start task per tab.
    private func startHelpers(for tabs: [Session], within timeout: Duration) async {
        guard !tabs.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var remaining = tabs.count, finished = false
            var timer: Task<Void, Never>?
            func finish() {
                guard !finished else { return }
                finished = true; timer?.cancel(); continuation.resume()
            }
            timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                finish()
            }
            for tab in tabs {
                Task { @MainActor [weak self] in
                    do { _ = try await self?.helper(for: tab) }
                    catch { Self.logger.error("peer start failed for \(tab.id): \(String(describing: error), privacy: .public)") }
                    remaining -= 1
                    if remaining == 0 { finish() }
                }
            }
        }
    }
}
