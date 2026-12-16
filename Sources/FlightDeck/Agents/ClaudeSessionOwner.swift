import Foundation

/// The login a claude conversation was started under, as claude itself records it, and the one a
/// home is signed in as. Read only: Flight Deck never writes either.
///
/// Why it matters: from 2.1.339 claude stops a terminal resume under a different login on a
/// dialog, "This session belongs to another account". Its only way on is "Copy to … and
/// continue", which starts a NEW conversation id named "<name> (Branch)". `/switch-account`
/// moves a conversation between the user's own logins on purpose, so every move ended there
/// (2026-12-16), and the tab lost its name if the copy was accepted.
struct ClaudeSessionOwner: Equatable {
    var account: String
    /// Part of the identity: one login in two organizations is two owners to claude.
    var organization: String?

    /// claude's own switch for that dialog (its changelog, 2.1.339). `--fork-session` does not
    /// skip it in a terminal (probed, 2.1.349), and with the switch the conversation keeps its id.
    static let dialogSwitch = "CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"

    /// Whether a conversation started by `owner`, resumed in the account home `home`, was moved
    /// there from another of the user's `homes`. Only that turns the dialog off: an owner that
    /// is none of their logins is somebody else's conversation, which is what claude is asking
    /// about. The other homes are read only when the owner is not `home`'s own login.
    static func isMoved(_ owner: ClaudeSessionOwner?, into home: URL, among homes: [URL]) -> Bool {
        guard let owner, let current = signedIn(atHome: home), current != owner else { return false }
        return homes.contains { signedIn(atHome: $0) == owner }
    }

    /// `<home>/.claude.json` → `oauthAccount`.
    static func signedIn(atHome home: URL) -> ClaudeSessionOwner? {
        guard let data = try? Data(contentsOf: home.appendingPathComponent(AccountDirectory.marker(for: .claude))),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let login = root["oauthAccount"] as? [String: Any]
        else { return nil }
        return ClaudeSessionOwner(record: login)
    }

    /// The transcript's newest `session-owner` record. claude repeats the record as the file
    /// grows, so the tail nearly always holds one; the head covers a long conversation claude has
    /// only just copied, which carries a single record on its first line. Both reads are bounded:
    /// this runs on the main actor for every claude launch.
    static func ofTranscript(_ url: URL) -> ClaudeSessionOwner? {
        CodexRolloutFile.tail(url).flatMap(newest) ?? head(url).flatMap(newest)
    }

    private static func head(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 64 * 1024)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Parsed per line, with the substring only as a cheap filter: a conversation about these
    /// records quotes them inside other rows.
    private static func newest(in text: String) -> ClaudeSessionOwner? {
        for line in text.split(separator: "\n").reversed() where line.contains("\"session-owner\"") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  row["type"] as? String == "session-owner", let owner = ClaudeSessionOwner(record: row)
            else { continue }
            return owner
        }
        return nil
    }

    init(account: String, organization: String?) {
        self.account = account
        self.organization = organization
    }

    private init?(record: [String: Any]) {
        guard let account = record["accountUuid"] as? String else { return nil }
        self.init(account: account, organization: record["organizationUuid"] as? String)
    }
}
