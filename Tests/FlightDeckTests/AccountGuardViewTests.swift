import AppKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The guard's UI states as pure values, the way `SessionAccountPopoverContent`'s tests do it:
/// every wording and every state is a function of plain inputs, so none needs a store, a window
/// or a screen. One test lays each state out in a hosting view to prove none crashes or
/// collapses; `FD_GUARD_RENDER_DIR` also writes PNGs for looking at them.
@MainActor
final class AccountGuardViewTests: XCTestCase {
    private func model(
        restore: AccountGuardAvailability = .available, keep: AccountGuardAvailability = .available,
        session: UUID? = nil, alternatives: [AccountGuardModel.Alternative] = [],
        agent: String = "Claude", org: String? = "Example Co"
    ) -> AccountGuardModel {
        AccountGuardModel(
            accountID: UUID(), accountName: "Work", agentName: agent, expected: "dana@work.example",
            found: "pat@home.example", foundOrganization: org,
            lead: SessionStore.guardLead(context: session == nil ? .settings : nil, found: "pat@home.example"),
            restore: restore, keepAsNew: keep,
            signBackInNote: SessionStore.signBackInNote(agent: .claude, expected: "dana@work.example"),
            session: session, alternatives: alternatives)
    }

    // MARK: - The Accounts row

    func testARowIsSignedOutSignedInOrMismatched() {
        var a = AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/tmp/w"))
        XCTAssertEqual(AccountsPaneModel.loginState(a), .signedOut)
        XCTAssertNil(AccountsPaneModel.mismatchCaption(a))

        a.cachedIdentity = AccountIdentity(email: "dana@work.example")
        a.pinnedIdentity = a.cachedIdentity
        XCTAssertEqual(AccountsPaneModel.loginState(a), .signedIn)

        a.observedIdentity = AccountIdentity(email: "pat@home.example")
        XCTAssertEqual(AccountsPaneModel.loginState(a),
                       .mismatched(expected: "dana@work.example", found: "pat@home.example"))
        XCTAssertEqual(AccountsPaneModel.mismatchCaption(a),
                       "Signed in as pat@home.example, but set up as dana@work.example",
                       "names both emails")
        XCTAssertEqual(AccountsPaneModel.identityCaption(a), "dana@work.example",
                       "the row's own line still names the account by its pin")
    }

    func testTheRowIconAndAccessibilityLabelNameTheState() {
        XCTAssertEqual(AccountsSettingsTab.loginSymbol(.signedOut), "person.crop.circle.badge.questionmark")
        XCTAssertEqual(AccountsSettingsTab.loginSymbol(.signedIn), "person.crop.circle.fill")
        XCTAssertEqual(AccountsSettingsTab.loginSymbol(.mismatched(expected: "a", found: "b")), "exclamationmark.triangle.fill")
        XCTAssertEqual(AccountsSettingsTab.loginLabel(.signedOut), "Not signed in")
        XCTAssertEqual(AccountsSettingsTab.loginLabel(.signedIn), "Signed in")
        XCTAssertEqual(AccountsSettingsTab.loginLabel(.mismatched(expected: "a@x.com", found: "b@y.com")),
                       "Mismatched: signed in as b@y.com, set up as a@x.com")
    }

    /// Said in the pane, not left to read as "all is well" for the two agents it cannot watch.
    func testTheGroupFooterSaysWhichAgentsAreNotWatched() {
        for agent in [AgentID.gemini, .opencode] {
            XCTAssertTrue(AccountsPaneModel.credentialNote(for: agent)?.contains("won't warn") == true, "\(agent)")
        }
        for agent in [AgentID.claude, .codex, .grok] {
            XCTAssertNil(AccountsPaneModel.credentialNote(for: agent), "\(agent)")
        }
    }

    // MARK: - The badge

    func testTheBadgeHoverNamesBothEmailsForALoginMismatch() {
        var a = AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/tmp/w"),
                             pinnedIdentity: AccountIdentity(email: "dana@work.example"))
        a.observedIdentity = AccountIdentity(email: "pat@home.example")
        let help = SessionAccountBadge.help(a)
        XCTAssertTrue(help.contains("dana@work.example") && help.contains("pat@home.example") && help.contains("Work"), help)
        XCTAssertEqual(SessionAccountBadge.help(nil), "Running as a different account than this project uses",
                       "the older badge's wording is unchanged")
    }

    // MARK: - The sheet and popover content

    func testTheContentNamesBothLoginsAndOrganisation() {
        let m = model()
        XCTAssertEqual(AccountGuardContent.found(m), "pat@home.example · Example Co")
        XCTAssertEqual(AccountGuardContent.found(model(org: nil)), "pat@home.example")
    }

    func testWhichWaysOutAreOffered() {
        XCTAssertFalse(model().canUseAnother, "a settings sheet has no tab and no refused launch to redirect")
        XCTAssertTrue(model(session: UUID()).canUseAnother, "a tab can open the picker")
        XCTAssertTrue(model(alternatives: [.init(id: UUID(), name: "Personal")]).canUseAnother)
    }

    func testEveryStateOfTheContentLaysOut() throws {
        let states: [(String, AccountGuardModel?, AccountGuardResult?, Bool)] = [
            ("loading", nil, nil, false),
            ("all", model(), nil, false),
            ("tab", model(session: UUID()), nil, false),
            ("launch", model(alternatives: [.init(id: UUID(), name: "Personal"), .init(id: UUID(), name: "Client")]), nil, false),
            ("unsupported", model(restore: .unavailable("Codex keeps this login in the system keyring."),
                                  keep: .unavailable("Codex keeps this login in the system keyring.")), nil, false),
            ("busy", model(), nil, true),
            ("failed", model(), AccountGuardResult(ok: false, message: "The saved login will not work. Sign back in.",
                                                    suggestsSignIn: true), false),
            ("done", model(), AccountGuardResult(ok: true, message: "Put dana@work.example back."), false),
        ]
        for (name, model, result, busy) in states {
            let host = NSHostingView(rootView: AccountGuardContent(model: model, result: result, busy: busy,
                                                                   onAction: { _ in }, onClose: {}))
            XCTAssertGreaterThan(host.fittingSize.width, 300, name)
            XCTAssertGreaterThan(host.fittingSize.height, 40, name)
        }
    }

    /// Opt-in pictures of each state, light and dark: `FD_GUARD_RENDER_DIR=/some/dir`.
    func testRenderTheStates() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_GUARD_RENDER_DIR"] else {
            throw XCTSkip("set FD_GUARD_RENDER_DIR to render the guard PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let states: [(String, AccountGuardModel, AccountGuardResult?)] = [
            ("tab", model(session: UUID()), nil),
            ("launch", model(alternatives: [.init(id: UUID(), name: "Personal")]), nil),
            ("no-saved-login", model(restore: .unavailable("Flight Deck has no saved copy of dana@work.example's login. It keeps one while the folder is signed in as that login, and this account has not been since it started saving."),
                                     keep: .unavailable("Flight Deck has no saved copy of dana@work.example's login. It keeps one while the folder is signed in as that login, and this account has not been since it started saving.")), nil),
            ("dead-token", model(), AccountGuardResult(ok: false, message: "Put dana@work.example back, but it will not work: its refresh token was rotated. Sign back in.", suggestsSignIn: true)),
        ]
        for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (name, model, result) in states {
                try PlanningRender.write(
                    AccountGuardContent(model: model, result: result, busy: false, onAction: { _ in }, onClose: {}),
                    size: NSSize(width: 380, height: 560), to: out.appendingPathComponent("guard-\(name)-\(label).png"),
                    appearance: appearance)
            }
        }
    }
}
