import Foundation

/// One bookmarked document, as both the Mac's list and the phone's draw it.
///
/// Facts, not words: the dates travel and each end phrases them, because "3h" rendered on the
/// Mac would be wrong on a phone that reads its cached snapshot an hour later.
public struct WireBookmark: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var title: String
    /// The document's files, the one to open first leading: a report written as both HTML and
    /// Markdown is one bookmark. Absolute paths on the Mac, for their names and kinds; a client
    /// reads them with `FleetRequest.bookmarkRead`.
    public var files: [String]
    public var projectName: String
    public var projectPath: String
    public var sessionTitle: String
    public var conversationID: String
    public var producedAt: Date
    /// Not opened since it was last produced.
    public var isNew: Bool
    /// Kept: never falls off.
    public var isKept: Bool
    /// When it falls off if nobody opens it; nil when it never does.
    public var expiresAt: Date?
    /// Every original is gone, so what opens is the copy Flight Deck kept.
    public var isSavedCopy: Bool

    public init(id: UUID, title: String, files: [String], projectName: String, projectPath: String,
                sessionTitle: String, conversationID: String, producedAt: Date, isNew: Bool, isKept: Bool,
                expiresAt: Date?, isSavedCopy: Bool) {
        self.id = id; self.title = title; self.files = files; self.projectName = projectName
        self.projectPath = projectPath; self.sessionTitle = sessionTitle; self.conversationID = conversationID
        self.producedAt = producedAt; self.isNew = isNew; self.isKept = isKept
        self.expiresAt = expiresAt; self.isSavedCopy = isSavedCopy
    }

    /// Whether a search for `query` finds it: every word, in the title, project, session or a file name.
    public func matches(_ query: String) -> Bool {
        let names = files.map { ($0 as NSString).lastPathComponent }
        let text = ([title, projectName, sessionTitle] + names).joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }

    /// Days until it falls off, when that is close enough to say (three or fewer).
    public func daysLeft(now: Date) -> Int? {
        guard let expiresAt else { return nil }
        let days = Int((expiresAt.timeIntervalSince(now) / 86_400).rounded(.up))
        return days <= 3 ? max(days, 0) : nil
    }
}

/// What `flightdeck bookmark add` asks for (`FleetRequest.bookmarkAdd`).
public struct WireBookmarkRequest: Codable, Equatable, Sendable {
    /// Absolute.
    public var path: String
    /// nil: the document's own title.
    public var title: String?
    /// The tab it came from; nil when none did.
    public var session: UUID?
    public var keep: Bool

    public init(path: String, title: String? = nil, session: UUID? = nil, keep: Bool = false) {
        self.path = path; self.title = title; self.session = session; self.keep = keep
    }
}

/// The answer: the bookmark that now holds the file. `added` is false when one already did.
public struct WireBookmarked: Codable, Equatable, Sendable {
    public var bookmark: WireBookmark
    public var added: Bool

    public init(bookmark: WireBookmark, added: Bool) { self.bookmark = bookmark; self.added = added }
}

/// What a client may do to a bookmark. Carries the target state rather than toggling, for
/// `FleetCommand.setProjectCollapsed`'s reason.
public enum BookmarkAction: String, Codable, Sendable, CaseIterable {
    case opened, keep, unkeep, remove
    /// Undo of `remove`, while the Mac still holds what was removed.
    case restore
}

/// The list's headings: when a document was produced, in the reader's own calendar.
public enum BookmarkAge: String, CaseIterable, Sendable {
    case today = "Today", thisWeek = "This week", earlier = "Earlier"

    public init(_ date: Date, now: Date, calendar: Calendar = .current) {
        if calendar.isDate(date, inSameDayAs: now) || date > now { self = .today }
        else if date > now.addingTimeInterval(-7 * 86_400) { self = .thisWeek }
        else { self = .earlier }
    }

    /// `bookmarks` under their headings, empty headings dropped, order kept.
    public static func grouped(_ bookmarks: [WireBookmark], now: Date) -> [(age: BookmarkAge, rows: [WireBookmark])] {
        allCases.compactMap { age in
            let rows = bookmarks.filter { BookmarkAge($0.producedAt, now: now) == age }
            return rows.isEmpty ? nil : (age, rows)
        }
    }

    /// "5m", "3h", "Mon", "Dec 4".
    public static func stamp(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if calendar.isDate(date, inSameDayAs: now) || seconds < 0 {
            if seconds < 60 { return "now" }
            return seconds < 3_600 ? "\(Int(seconds / 60))m" : "\(Int(seconds / 3_600))h"
        }
        return date.formatted(seconds < 6 * 86_400 ? .dateTime.weekday(.abbreviated) : .dateTime.month(.abbreviated).day())
    }
}
