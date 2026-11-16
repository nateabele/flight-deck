import FleetKit
import SwiftUI

// The account picker `/switch-account` opens in a codex or grok tab.
//
// Claude Code lets a function hook draw its own pane (`switch-account.tsx`); neither codex's nor
// grok's TUI lets anyone draw in it. So the menu is Flight Deck's own window content, and the
// agent's blocking `UserPromptSubmit` hook only asks for it (`account.pick`,
// `AccountPromptHook`). `SessionAccountPopover` is the same switch from the sidebar badge; this
// lists everything the tab's agent can move to and reuses its usage wording.

/// Which tab the picker is for. `Identifiable` so `RootView` can present it with `.sheet(item:)`,
/// and a second `/switch-account` while one is up presents a fresh sheet rather than re-using it.
struct AccountPickRequest: Identifiable, Equatable {
    let id = UUID()
    let session: UUID
}

// MARK: - Rows

/// What the picker lists, as plain values: pools in Settings order with their members indented
/// beneath, then the accounts in no pool.
enum AccountPickerRows {
    struct Row: Equatable, Identifiable {
        /// Unique across the list: an account may be a member of two pools.
        var id: String
        /// What `account.switch` takes: an account's id, or a pool's.
        var target: String
        var label: String
        var detail: String?
        var indent: Int
        var isPool: Bool
        /// The account the tab runs as. Marked, and not a choice.
        var isCurrent: Bool
        /// Over its soft or hard limit: the detail is drawn in the warning colour.
        var isOver: Bool
    }

    static func rows(_ choices: WireAccountChoices) -> [Row] {
        func row(_ account: WireAccountChoice, in section: String, indent: Int) -> Row {
            Row(id: "\(section)/\(account.id)", target: account.id, label: account.displayName,
                detail: SessionAccountPopoverContent.usage(account), indent: indent, isPool: false,
                isCurrent: account.isCurrent, isOver: account.state == "overSoft" || account.state == "overHard")
        }
        var rows: [Row] = []
        for pool in choices.pools {
            let count = pool.members.count
            rows.append(Row(id: "pool/\(pool.id)", target: pool.id, label: pool.label,
                            detail: count == 1 ? "1 account" : "\(count) accounts", indent: 0,
                            isPool: true, isCurrent: false, isOver: false))
            rows += pool.members.map { row($0, in: pool.id, indent: 1) }
        }
        rows += choices.accounts.map { row($0, in: "account", indent: 0) }
        return rows
    }

    /// The account the tab runs as, for the line under the title. `currentAccount` first: it is
    /// set even when the account is outside the project's pool and so in no row.
    static func currentName(_ choices: WireAccountChoices) -> String? {
        if let named = choices.currentAccount?.displayName { return named }
        return (choices.pools.flatMap(\.members) + choices.accounts).first { $0.isCurrent }?.displayName
    }
}

// MARK: - View

/// The sheet as a pure function of its inputs, so tests render it without a store.
struct AccountPickerContent: View {
    let choices: WireAccountChoices?
    /// Why the tab cannot move right now. Shown in place of the rows.
    let refusal: String?
    let result: WireAccountSwitchResult?
    let onChoose: (String) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Move to another account").font(.headline)
                if let choices, let name = AccountPickerRows.currentName(choices) {
                    Text("This tab runs as \(name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("account-picker-current")
                }
            }
            if let refusal {
                Text(refusal)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account-picker-refusal")
            } else if let choices {
                let rows = AccountPickerRows.rows(choices)
                if rows.isEmpty {
                    Text("No other accounts. Add one in Settings.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("account-picker-empty")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(rows) { choiceRow($0) }
                        }
                    }
                    .frame(maxHeight: 320)
                }
            }
            if let result {
                Text(result.message)
                    .font(.caption)
                    .foregroundStyle(result.ok ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("account-picker-result")
            }
            HStack {
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("account-picker-close")
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("account-picker-sheet")
    }

    private func choiceRow(_ row: AccountPickerRows.Row) -> some View {
        Button { onChoose(row.target) } label: {
            HStack(spacing: 6) {
                Image(systemName: row.isPool ? "person.3" : (row.isCurrent ? "checkmark.circle.fill" : "person.crop.circle"))
                    .foregroundStyle(row.isCurrent ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(row.label).fontWeight(row.isPool ? .medium : .regular)
                Spacer()
                if let detail = row.detail {
                    Text(detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(row.isOver ? Color.orange : Color.secondary)
                }
            }
            .font(.callout)
            .padding(.leading, CGFloat(row.indent) * 18)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(row.isCurrent || result?.ok == true)
        .accessibilityLabel(row.isCurrent ? "\(row.label), current account" : row.label)
        .accessibilityIdentifier(row.isPool ? "account-picker-pool" : "account-picker-account")
    }
}

/// Loads its data when it opens; a sheet that is not presented resolves nothing.
struct AccountPickerSheet: View {
    @ObservedObject var store: SessionStore
    let request: AccountPickRequest
    let onClose: () -> Void

    @State private var choices: WireAccountChoices?
    @State private var refusal: String?
    @State private var result: WireAccountSwitchResult?

    var body: some View {
        AccountPickerContent(
            choices: choices, refusal: refusal, result: result,
            onChoose: { target in
                let answer = store.requestAccountSwitch(request.session, target: target)
                result = answer
                // A move retires this tab's agent: leave the answer up long enough to read.
                if answer.ok {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1200))
                        onClose()
                    }
                }
            },
            onClose: onClose)
            .onAppear {
                refusal = store.accountMoveRefusal(for: request.session)
                choices = store.accountChoices(for: request.session)
            }
    }
}
