import XCTest
@testable import FlightDeck

@MainActor
final class SidebarRowTests: XCTestCase {
    private func repo(_ path: String, sessions: Int) -> Repo {
        Repo(
            url: URL(fileURLWithPath: path, isDirectory: true),
            sessions: (0..<sessions).map {
                Session(title: "s\($0)", workingDirectory: path)
            }
        )
    }

    /// A row drawn as it was before its tab moved still names the old project. The tab must be
    /// found all the same, or the row draws empty and the tab vanishes from the sidebar.
    func testARowNamingItsTabsOldProjectStillFindsTheTab() {
        let from = repo("/from", sessions: 1), to = repo("/to", sessions: 0)
        let tab = from.sessions[0]
        let stale = SidebarRow.session(tab.id, project: from.id)
        let moved = [Repo(url: from.url, sessions: []), Repo(url: to.url, sessions: [tab])]

        guard case .session(let id, _) = stale else { return XCTFail() }
        XCTAssertEqual(SidebarRow.session(id, in: moved)?.id, tab.id)
        XCTAssertNil(SidebarRow.session(UUID(), in: moved))
    }

    func testExpandedProjectYieldsHeaderThenItsSessions() {
        let a = repo("/w/a", sessions: 2)

        let rows = SidebarRow.rows(for: [a])

        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0], .project(a.id))
        XCTAssertEqual(rows[1], .session(a.sessions[0].id, project: a.id))
        XCTAssertEqual(rows[2], .session(a.sessions[1].id, project: a.id))
    }

    func testEmptyProjectYieldsAPlaceholderRow() {
        let a = repo("/w/a", sessions: 0)

        let rows = SidebarRow.rows(for: [a])

        // Without the placeholder, an expanded empty project renders identically to a
        // collapsed one — the whole point of the row is to tell those two apart.
        XCTAssertEqual(rows, [.project(a.id), .empty(a.id)])
    }

    func testProjectsAppearInArrayOrder() {
        let a = repo("/w/a", sessions: 1)
        let b = repo("/w/b", sessions: 1)

        let rows = SidebarRow.rows(for: [b, a])

        XCTAssertEqual(rows.first, .project(b.id))
        XCTAssertEqual(rows.last, .session(a.sessions[0].id, project: a.id))
    }

    func testProjectIDIsReadableFromEveryCase() {
        let a = repo("/w/a", sessions: 1)

        XCTAssertEqual(SidebarRow.project(a.id).projectID, a.id)
        XCTAssertEqual(SidebarRow.session(a.sessions[0].id, project: a.id).projectID, a.id)
        XCTAssertEqual(SidebarRow.empty(a.id).projectID, a.id)
    }

    func testIDsAreUniqueAcrossCasesSharingAUUID() {
        // A project and its placeholder share a UUID. If `id` were just that UUID,
        // SwiftUI's ForEach would see duplicate identities and drop a row.
        let a = repo("/w/a", sessions: 0)

        XCTAssertNotEqual(SidebarRow.project(a.id).id, SidebarRow.empty(a.id).id)
    }

    func testAllThreeCasesSharingAUUIDHaveDistinctIDs() {
        let id = UUID()
        let ids: Set<SidebarRow.ID> = [
            SidebarRow.project(id).id, SidebarRow.empty(id).id, SidebarRow.session(id, project: id).id,
        ]

        XCTAssertEqual(ids.count, 3)
    }

    func testASessionKeepsItsIDWhenItMovesToAnotherProject() {
        let session = UUID()

        XCTAssertEqual(SidebarRow.session(session, project: UUID()).id,
                       SidebarRow.session(session, project: UUID()).id)
    }

    func testIdentityStringKeepsTheDocumentedPrefixes() {
        let id = UUID()

        XCTAssertEqual(SidebarRow.project(id).identityString, "p:\(id.uuidString)")
        XCTAssertEqual(SidebarRow.session(id, project: UUID()).identityString, "s:\(id.uuidString)")
        XCTAssertEqual(SidebarRow.empty(id).identityString, "e:\(id.uuidString)")
    }

    // MARK: - accountMismatched

    func testMatchingAccountsAreNotAMismatch() {
        let id = UUID()
        XCTAssertFalse(SidebarRow.accountMismatched(session: id, project: id))
    }

    func testNoAccountEitherSideIsNotAMismatch() {
        XCTAssertFalse(SidebarRow.accountMismatched(session: nil, project: nil))
    }

    func testDifferingAccountsAreAMismatch() {
        XCTAssertTrue(SidebarRow.accountMismatched(session: UUID(), project: UUID()))
    }

    /// A session pinned to a real account inside a project that resolves to none at all — the
    /// project's own settings changed out from under it — is still a mismatch worth flagging.
    func testAnAccountAgainstNoAccountIsAMismatch() {
        XCTAssertTrue(SidebarRow.accountMismatched(session: UUID(), project: nil))
    }
}
