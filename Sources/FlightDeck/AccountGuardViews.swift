import IntakeKit
import SwiftUI

// What an account whose folder is signed in as someone else shows: the sheet for a refused
// launch, and the same content in the sidebar badge's popover. Both are `AccountGuardContent`,
// a pure function of an `AccountGuardModel`, so every state of it renders in a test.

// MARK: - Content

struct AccountGuardContent: View {
    let model: AccountGuardModel?
    let result: AccountGuardResult?
    /// A fix is running; every button waits.
    let busy: Bool
    let onAction: (AccountGuardAction) -> Void
    /// nil in the popover, which closes by clicking away.
    let onClose: (() -> Void)?

    @State private var acceptName = ""
    @State private var keepName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let model {
                header(model)
                Divider()
                fixes(model)
            } else {
                ProgressView().controlSize(.small)
            }
            if let result {
                Text(result.message)
                    .font(.caption)
                    .foregroundStyle(result.ok ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account-guard-result")
            }
            if let onClose {
                HStack {
                    Spacer()
                    Button("Close", action: onClose)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("account-guard-close")
                }
            }
        }
        .padding(16)
        .frame(width: 380, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account-guard")
        .onChange(of: model) { _, next in seed(next) }
        .onAppear { seed(model) }
    }

    private func seed(_ model: AccountGuardModel?) {
        guard let model else { return }
        if acceptName.isEmpty { acceptName = model.accountName }
        if keepName.isEmpty { keepName = model.found }
    }

    private func header(_ model: AccountGuardModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("“\(model.accountName)” is signed in as someone else", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("account-guard-title")
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
                GridRow {
                    Text("Set up as").foregroundStyle(.secondary)
                    Text(model.expected).fontWeight(.medium)
                        .accessibilityIdentifier("account-guard-expected")
                }
                GridRow {
                    Text("Folder holds").foregroundStyle(.secondary)
                    Text(AccountGuardContent.found(model)).fontWeight(.medium)
                        .accessibilityIdentifier("account-guard-found")
                }
            }
            .font(.callout)
            Text(model.lead)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("account-guard-lead")
        }
    }

    /// "b@y.com · Org".
    static func found(_ model: AccountGuardModel) -> String {
        [model.found, model.foundOrganization].compactMap { $0 }.joined(separator: " · ")
    }

    private func fixes(_ model: AccountGuardModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            fix("Restore previous login", id: "restore", availability: model.restore,
                caption: "Puts \(model.expected)'s saved login back in this folder.") {
                onAction(.restore)
            }
            fix("Sign back in as \(model.expected)", id: "sign-in", availability: .available,
                caption: model.signBackInNote) {
                onAction(.signBackIn)
            }
            if model.session != nil {
                fix("Use another account…", id: "use-another", availability: .available,
                    caption: "Moves this tab's conversation to a different account.") {
                    onAction(.useAnother)
                }
            } else if !model.alternatives.isEmpty {
                Menu("Start on another account") {
                    ForEach(model.alternatives) { alternative in
                        Button(alternative.name) { onAction(.startOn(alternative.id)) }
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("account-guard-start-on")
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                TextField("Name", text: $keepName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .disabled(!model.keepAsNew.isAvailable || busy)
                    .accessibilityIdentifier("account-guard-keep-name")
                fix("Keep \(model.found) as a new account", id: "keep", availability: model.keepAsNew,
                    caption: "Copies this login into a folder of its own, then puts \(model.expected) back here.") {
                    onAction(.keepAsNew(name: keepName))
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("Name", text: $acceptName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .disabled(busy)
                    .accessibilityIdentifier("account-guard-accept-name")
                fix("Accept \(model.found) as “\(model.accountName)”", id: "accept", availability: .available,
                    caption: "That is me. Its projects and pools follow this login from now on.") {
                    onAction(.accept(name: acceptName))
                }
            }
        }
    }

    /// One fix: its button, and under it either what it does or why it cannot.
    private func fix(_ title: String, id: String, availability: AccountGuardAvailability, caption: String,
                     action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(title, action: action)
                .disabled(!availability.isAvailable || busy)
                .accessibilityIdentifier("account-guard-\(id)")
            Text(availability.reason ?? caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("account-guard-\(id)-caption")
        }
    }
}

// MARK: - Loaders

/// The model and the running of a fix, shared by the sheet and the popover.
private struct AccountGuardLoader<Wrapper: View>: View {
    @ObservedObject var store: SessionStore
    let accountID: UUID
    let session: UUID?
    let context: AccountGuardRequest.Context?
    let onDone: () -> Void
    let wrap: (AccountGuardContent) -> Wrapper

    @State private var model: AccountGuardModel?
    @State private var result: AccountGuardResult?
    @State private var busy = false

    var body: some View {
        wrap(AccountGuardContent(model: model, result: result, busy: busy, onAction: run, onClose: nil))
            .task { await load() }
            // The account may be fixed from elsewhere (the Accounts pane, a sign-in tab): the
            // model is then nil, and the sheet has nothing left to offer.
            .onChange(of: store.preferences?.account(id: accountID)?.isMismatched) { _, still in
                if still != true, result == nil { onDone() }
            }
    }

    private func load() async {
        model = await store.accountGuardModel(accountID: accountID, session: session, context: context)
    }

    private func run(_ action: AccountGuardAction) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            let answer = await store.perform(action, accountID: accountID, session: session, project: project)
            result = answer
            busy = false
            if answer.ok, !answer.suggestsSignIn {
                try? await Task.sleep(for: .milliseconds(1400))
                onDone()
            } else {
                await load()
            }
        }
    }

    private var project: String? {
        if case .launchRefused(let project)? = context { return project }
        return nil
    }
}

/// The sheet `RootView` presents for a refused launch or resume.
struct AccountGuardSheet: View {
    @ObservedObject var store: SessionStore
    let request: AccountGuardRequest
    let onClose: () -> Void

    var body: some View {
        AccountGuardLoader(store: store, accountID: request.account, session: nil, context: request.context,
                           onDone: onClose) { content in
            VStack(alignment: .trailing, spacing: 0) {
                content
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .padding([.horizontal, .bottom], 16)
                    .accessibilityIdentifier("account-guard-close")
            }
        }
        .accessibilityIdentifier("account-guard-sheet")
    }
}

/// The same fixes from a tab's badge, for the tab that is already running.
struct AccountGuardPopover: View {
    @ObservedObject var store: SessionStore
    let accountID: UUID
    let sessionID: UUID
    var onDone: () -> Void = {}

    var body: some View {
        AccountGuardLoader(store: store, accountID: accountID, session: sessionID, context: nil,
                           onDone: onDone) { $0 }
    }
}
