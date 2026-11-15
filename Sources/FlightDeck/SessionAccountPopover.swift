import FleetKit
import IntakeKit
import SwiftUI

// MARK: - Model

/// Both sides of the comparison that drew a row's "different account" badge: the login the tab
/// runs as, and what its project would pick today. Plain values, so the popover renders in tests.
struct AccountMismatchSummary: Equatable {
    enum Side: Equatable {
        case account(id: String, name: String)
        case pool(id: String, label: String, members: [String])
        /// Nothing on file (the tab), or nothing the project resolves to.
        case none
    }

    var agent: AgentID
    var tabAccount: Side
    var projectName: String
    var project: Side

    /// The `account.switch` target that puts the tab back on its project's login: the account,
    /// or the pool (which leases its first member under its limit). nil when the project names
    /// nothing to move to.
    var projectTarget: String? {
        switch project {
        case .account(let id, _), .pool(let id, _, _): id
        case .none: nil
        }
    }

    /// The project side's label for its switch button.
    var projectTargetLabel: String? {
        switch project {
        case .account(_, let name): name
        case .pool(_, let label, _): "pool \(label)"
        case .none: nil
        }
    }
}

extension SessionStore {
    /// What the sidebar's account-mismatch popover says each side is. Reads the same inputs,
    /// against the same project path (`repo.url`), as `accountMismatchedSessionIDs`, so the
    /// popover describes exactly the comparison that drew the badge. nil for an unknown tab or
    /// with no `PreferencesStore`.
    func accountMismatchSummary(for id: UUID) -> AccountMismatchSummary? {
        guard let preferences,
              let repo = repos.first(where: { $0.sessions.contains { $0.id == id } }),
              let session = repo.sessions.first(where: { $0.id == id })
        else { return nil }
        let tab = preferences.resolvedAccountID(for: session.agent, in: session.accountID)
            .flatMap { preferences.account(id: $0) }
        let path = repo.url.path
        let project: AccountMismatchSummary.Side
        if case .pool(let poolID)? = preferences.effectiveAssignment(for: session.agent, project: path) {
            let pool = preferences.effectivePools.first { $0.id == poolID }
            let members = (pool?.accounts ?? []).compactMap { preferences.account(id: $0) }.filter { !$0.isRemoved }
            project = .pool(id: poolID.rawValue, label: pool?.label ?? poolID.rawValue,
                            members: members.map(\.displayName))
        } else if let account = preferences.account(for: session.agent, project: path) {
            project = .account(id: account.id.uuidString, name: account.displayName)
        } else {
            project = .none
        }
        return AccountMismatchSummary(
            agent: session.agent,
            tabAccount: tab.map { .account(id: $0.id.uuidString, name: $0.displayName) } ?? .none,
            projectName: repo.displayName,
            project: project)
    }

    /// Why this tab cannot be moved right now (a swarm agent, asleep, mid-move, no account on
    /// file), or nil when it can. The popover shows it in place of the switch controls.
    func accountSwitchRefusal(for id: UUID) -> String? {
        repos.lazy.flatMap(\.sessions).first { $0.id == id }.flatMap { accountSwitchRefusal(for: $0) }
    }
}

// MARK: - Badge

/// The row's "running as a different account" marker. Hovering opens a popover naming both
/// logins; clicking pins it. A borderless `Button`, like `SessionCloudIcon`, because that is
/// the one clickable construct a sidebar row tolerates (see `SessionRow`).
struct SessionAccountBadge: View {
    @ObservedObject var store: SessionStore
    let sessionID: UUID
    @StateObject private var presenter = SessionCloudPresenter()

    var body: some View {
        // A signed-in-as-someone-else folder outranks "not this project's account": it is the
        // worse fact, and a tab gets one badge. Both fixes are one click from its popover.
        let loginMismatch = store.mismatchedAccount(forSession: sessionID)
        Button { presenter.click() } label: {
            Image(systemName: loginMismatch == nil ? "person.crop.circle.badge.exclamationmark"
                                                   : "exclamationmark.triangle.fill")
                .foregroundStyle(loginMismatch == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        }
        .buttonStyle(.borderless)
        .onHover { presenter.hoverIcon($0) }
        .popover(isPresented: Binding(
            get: { presenter.isShown },
            set: { if !$0 { presenter.dismiss() } }
        ), arrowEdge: .trailing) {
            if let loginMismatch {
                AccountGuardPopover(store: store, accountID: loginMismatch.id, sessionID: sessionID,
                                    onDone: presenter.dismiss)
                    .onHover { presenter.hoverPopover($0) }
            } else {
                SessionAccountPopover(store: store, sessionID: sessionID, onPin: presenter.pin,
                                      onDone: presenter.dismiss)
                    .onHover { presenter.hoverPopover($0) }
            }
        }
        .help(Self.help(loginMismatch))
        .accessibilityLabel(loginMismatch == nil ? "Different account" : "Signed in as someone else")
        .accessibilityIdentifier(loginMismatch == nil ? "session-account-mismatch" : "session-account-login-mismatch")
    }

    /// The hover text: both logins by name when the folder is signed in as someone else.
    static func help(_ account: AgentAccount?) -> String {
        guard let account else { return "Running as a different account than this project uses" }
        return "“\(account.displayName)” is signed in as \(account.observedIdentity?.email ?? "someone else"); it was set up as \(account.pinnedIdentity?.email ?? "another login")"
    }
}

// MARK: - Popover

/// Loads its data when it opens; closed, nothing here exists, so nothing is resolved.
///
/// Loaded in `init`, not `onAppear`, so the popover opens at its final size instead of opening
/// on the header alone and then growing.
struct SessionAccountPopover: View {
    let store: SessionStore
    let sessionID: UUID
    var onPin: () -> Void = {}
    var onDone: () -> Void = {}

    @State private var summary: AccountMismatchSummary?
    @State private var choices: WireAccountChoices?
    @State private var refusal: String?
    @State private var result: WireAccountSwitchResult?

    init(store: SessionStore, sessionID: UUID, onPin: @escaping () -> Void = {}, onDone: @escaping () -> Void = {}) {
        self.store = store; self.sessionID = sessionID; self.onPin = onPin; self.onDone = onDone
        _summary = State(initialValue: store.accountMismatchSummary(for: sessionID))
        _choices = State(initialValue: store.accountChoices(for: sessionID))
        _refusal = State(initialValue: store.accountSwitchRefusal(for: sessionID))
    }

    var body: some View {
        SessionAccountPopoverContent(
            summary: summary, choices: choices, refusal: refusal, result: result,
            onSwitch: { target in
                onPin()
                let answer = store.requestAccountSwitch(sessionID, target: target)
                result = answer
                // A move retires this tab's agent and the badge with it: let it go.
                if answer.ok, answer.to != nil {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1200))
                        onDone()
                    }
                }
            })
    }
}

/// The popover as a pure function of its inputs, so tests render it without a store.
struct SessionAccountPopoverContent: View {
    let summary: AccountMismatchSummary?
    let choices: WireAccountChoices?
    /// Why the tab cannot move at all; replaces the switch controls.
    var refusal: String? = nil
    let result: WireAccountSwitchResult?
    let onSwitch: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Different account").font(.headline)
            if let summary { sides(summary) }
            // A refusal known up front (a swarm agent, an asleep tab) replaces the controls
            // rather than waiting for a click to fail, and the answer to a click replaces them
            // too, so nothing stays clickable once a move is under way.
            if let result {
                note(result.message, isError: !result.ok)
                    .accessibilityIdentifier("session-account-result")
            } else if let refusal {
                note(refusal, isError: false)
                    .accessibilityIdentifier("session-account-refusal")
            } else {
                controls
            }
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
        .accessibilityIdentifier("session-account-popover")
    }

    @ViewBuilder
    private var controls: some View {
        if let summary, let target = summary.projectTarget, let label = summary.projectTargetLabel {
            Button("Move to \(label)") { onSwitch(target) }
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("session-account-move-to-project")
        }
        if let choices, !Self.otherTargets(choices, summary: summary).isEmpty {
            Divider()
            Text("Or move to").font(.caption).foregroundStyle(.secondary)
            ForEach(Self.otherTargets(choices, summary: summary), id: \.id) { target in
                choiceRow(target)
            }
        }
    }

    private func note(_ text: String, isError: Bool) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(isError ? Color.red : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func sides(_ summary: AccountMismatchSummary) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
            GridRow {
                Text("This tab").foregroundStyle(.secondary)
                Text(Self.describe(summary.tabAccount, fallback: "No account on file"))
                    .fontWeight(.medium)
                    .accessibilityIdentifier("session-account-tab")
            }
            GridRow {
                Text(summary.projectName).foregroundStyle(.secondary).lineLimit(1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.describe(summary.project, fallback: "No account"))
                        .fontWeight(.medium)
                        .accessibilityIdentifier("session-account-project")
                    if case .pool(_, _, let members) = summary.project, !members.isEmpty {
                        Text(members.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .font(.callout)
    }

    private func choiceRow(_ target: Target) -> some View {
        Button { onSwitch(target.id) } label: {
            HStack(spacing: 6) {
                Image(systemName: target.isPool ? "person.3" : "person.crop.circle")
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(target.label)
                Spacer()
                if let detail = target.detail {
                    Text(detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(target.isOver ? Color.orange : Color.secondary)
                }
            }
            .font(.callout)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("session-account-choice")
    }

    // MARK: Words

    struct Target: Equatable {
        var id: String
        var label: String
        var detail: String?
        var isPool: Bool
        var isOver: Bool
    }

    static func describe(_ side: AccountMismatchSummary.Side, fallback: String) -> String {
        switch side {
        case .account(_, let name): name
        case .pool(_, let label, _): "Pool \(label)"
        case .none: fallback
        }
    }

    /// Every pool and account the tab can move to, minus the one it is on and the project's own
    /// (which has its own button above).
    static func otherTargets(_ choices: WireAccountChoices, summary: AccountMismatchSummary?) -> [Target] {
        let skip = Set([summary?.projectTarget, choices.current].compactMap { $0 })
        var targets: [Target] = []
        for pool in choices.pools where !skip.contains(pool.id) {
            targets.append(Target(id: pool.id, label: "Any in \(pool.label)", detail: nil, isPool: true, isOver: false))
        }
        let members = choices.pools.flatMap(\.members) + choices.accounts
        var seen = Set<String>()
        for account in members where !account.isCurrent && !skip.contains(account.id) && seen.insert(account.id).inserted {
            targets.append(Target(id: account.id, label: account.displayName, detail: usage(account),
                                  isPool: false, isOver: account.state == "overSoft" || account.state == "overHard"))
        }
        return targets
    }

    /// The account's fullest window, "5h 62%", or its headroom state when it has no reading.
    static func usage(_ account: WireAccountChoice) -> String? {
        if let fullest = (account.windows ?? []).max(by: { $0.utilization < $1.utilization }) {
            return "\(MeterFormatter.windowLabel(fullest.name)) \(Int((fullest.utilization * 100).rounded()))%"
        }
        return ["overSoft": "near limit", "overHard": "over limit"][account.state]
    }
}
