import Foundation

public enum LockMode: String, Codable, Sendable { case exclusive, shared }

public struct LockHolder: Codable, Equatable, Hashable, Sendable {
    public var session: UUID
    public var agentName: String
    public var task: String?
    /// "main" in Phase 2.
    public var lane: String
    public init(session: UUID, agentName: String, task: String?, lane: String) {
        self.session = session; self.agentName = agentName; self.task = task; self.lane = lane
    }
}

public struct LockEntry: Codable, Equatable, Sendable {
    /// A checkout-relative path, a glob, or a token such as "stack:db".
    public var resource: String
    public var mode: LockMode
    public var holder: LockHolder
    public var since: Date
    public var touchedAt: Date
    public var sawDirty: Bool
    public var byHand: Bool
    /// When the path was first read clean, with no dirty reading or re-take after it.
    public var cleanSince: Date?
    public init(resource: String, mode: LockMode, holder: LockHolder, since: Date, touchedAt: Date, sawDirty: Bool, byHand: Bool,
                cleanSince: Date? = nil) {
        self.resource = resource; self.mode = mode; self.holder = holder; self.since = since
        self.touchedAt = touchedAt; self.sawDirty = sawDirty; self.byHand = byHand; self.cleanSince = cleanSince
    }
}

public enum LockOutcome: Equatable, Sendable { case granted([LockEntry]); case held([LockEntry]) }

public struct LockTable: Equatable, Sendable {
    /// How long after the last edit a file never read dirty may be freed.
    public static let cleanAfter: TimeInterval = 120
    /// How far apart the two clean readings that free a file must be. A stash, or a hook that
    /// stashes, makes every agent's files clean for a moment.
    public static let cleanGap: TimeInterval = 5

    public private(set) var entries: [LockEntry]
    public init(_ entries: [LockEntry] = []) { self.entries = entries }

    // Each lock is asked both of these for each file, so both first look for the byte, which is far
    // quicker. The byte alone is not the answer: in a keycap emoji it is part of another character.

    /// A token has a `:` and no `/` before it ("stack:db"). Tokens ignore lanes.
    static func isToken(_ r: String) -> Bool {
        guard r.utf8.contains(58), let colon = r.firstIndex(of: ":") else { return false }
        return !r[..<colon].contains("/")
    }
    static func isGlob(_ r: String) -> Bool {
        (r.utf8.contains(42) || r.utf8.contains(63)) && (r.contains("*") || r.contains("?"))
    }

    /// Whether two resources could name the same thing. Decided cheaply and on the safe side:
    /// - a token meets only an identical token;
    /// - equal strings meet; a glob meets a plain path it matches;
    /// - two globs cannot be compared exactly, so they meet unless their literal prefixes (the text
    ///   before the first `*` or `?`) differ in a way no path could satisfy, that is, neither prefix
    ///   starts with the other.
    static func overlap(_ x: String, _ y: String) -> Bool {
        if isToken(x) || isToken(y) { return x == y }
        if x == y { return true }
        switch (isGlob(x), isGlob(y)) {
        case (false, false): return false
        case (true, false): return Glob.matches(x, y)
        case (false, true): return Glob.matches(y, x)
        case (true, true):
            let px = literalPrefix(x), py = literalPrefix(y)
            return px.hasPrefix(py) || py.hasPrefix(px)
        }
    }

    private static func literalPrefix(_ g: String) -> String {
        String(g.prefix { $0 != "*" && $0 != "?" })
    }

    private func conflicts(_ e: LockEntry, _ resource: String, _ mode: LockMode, _ holder: LockHolder) -> Bool {
        if e.holder.session == holder.session { return false }
        if let t = holder.task, e.holder.task == t { return false }          // same task: takes over
        if e.mode == .shared && mode == .shared { return false }
        if e.holder.lane != holder.lane && !(Self.isToken(resource) || Self.isToken(e.resource)) { return false }
        return Self.overlap(e.resource, resource)
    }

    public func blocking(_ resources: [String], mode: LockMode, by holder: LockHolder) -> [LockEntry] {
        entries.filter { e in resources.contains { conflicts(e, $0, mode, holder) } }
    }

    public mutating func take(_ resources: [String], mode: LockMode, by holder: LockHolder, byHand: Bool, at: Date) -> LockOutcome {
        var wanted: [String] = []
        for r in resources where !wanted.contains(r) { wanted.append(r) }
        let blockers = blocking(wanted, mode: mode, by: holder)
        if !blockers.isEmpty { return .held(blockers) }
        var granted: [LockEntry] = []
        for r in wanted {
            // The caller's own entry, or its task's previous holder's entry, becomes the caller's.
            let idx = entries.firstIndex { $0.resource == r && $0.holder.session == holder.session }
                ?? entries.firstIndex { $0.resource == r && holder.task != nil && $0.holder.task == holder.task && $0.holder.lane == holder.lane }
            var entry: LockEntry
            if let i = idx {
                entry = entries[i]
                // A hand lock stays a hand lock, and a retake never weakens its mode.
                if !(entry.byHand && entry.mode == .exclusive) { entry.mode = mode }
                entry.holder = holder; entry.touchedAt = at; entry.sawDirty = false; entry.cleanSince = nil
                entry.byHand = entry.byHand || byHand
                entries[i] = entry
            } else {
                entry = LockEntry(resource: r, mode: mode, holder: holder, since: at, touchedAt: at, sawDirty: false, byHand: byHand)
                entries.append(entry)
            }
            granted.append(entry)
        }
        return .granted(granted)
    }

    public mutating func release(_ resources: [String]?, session: UUID) -> [LockEntry] {
        remove { $0.holder.session == session && (resources?.contains($0.resource) ?? true) }
    }

    public mutating func release(task: String) -> [LockEntry] {
        remove { $0.holder.task == task }
    }

    /// Moves every entry of `old` to `holder`. Where `holder` already holds the same resource the two
    /// merge into one: stronger mode, byHand if either, earlier `since`, later `touchedAt`, sawDirty if
    /// either. The clean readings start again, as for any new holder. Returns how many entries moved or merged; carrying to the same session moves none.
    public mutating func carry(from old: UUID, to holder: LockHolder) -> Int {
        guard old != holder.session else { return 0 }
        let incoming = entries.filter { $0.holder.session == old }
        var result = entries.filter { $0.holder.session != old }
        for var e in incoming {
            e.holder = holder
            e.cleanSince = nil
            if let i = result.firstIndex(where: { $0.resource == e.resource && $0.holder.session == holder.session }) {
                result[i] = Self.merged(result[i], e)
            } else {
                result.append(e)
            }
        }
        entries = result
        return incoming.count
    }

    private static func merged(_ x: LockEntry, _ y: LockEntry) -> LockEntry {
        var m = x
        if y.mode == .exclusive { m.mode = .exclusive }
        m.byHand = x.byHand || y.byHand
        m.since = min(x.since, y.since)
        m.touchedAt = max(x.touchedAt, y.touchedAt)
        m.sawDirty = x.sawDirty || y.sawDirty
        m.cleanSince = nil
        return m
    }

    /// Applies one reading of git, asked `at` and answered by `until` (the same moment by default).
    /// Marks dirty paths seen. Drops a path on its second clean reading, `cleanGap` after the first with
    /// nothing dirty between, if it was seen dirty since its last edit or that edit is `cleanAfter` old.
    /// Skips byHand entries, globs and tokens.
    public mutating func settle(dirty: Set<String>, at: Date, until: Date? = nil) -> [LockEntry] {
        var freed: [LockEntry] = []
        var kept: [LockEntry] = []
        for var e in entries {
            if e.byHand || Self.isGlob(e.resource) || Self.isToken(e.resource) { kept.append(e); continue }
            if dirty.contains(e.resource) { e.sawDirty = true; e.cleanSince = nil; kept.append(e); continue }
            // From the first answer to the second question: readings that overlap are not two.
            guard let first = e.cleanSince else { e.cleanSince = until ?? at; kept.append(e); continue }
            let committed = e.sawDirty || at.timeIntervalSince(e.touchedAt) >= Self.cleanAfter
            if committed && at.timeIntervalSince(first) >= Self.cleanGap { freed.append(e) } else { kept.append(e) }
        }
        entries = kept
        return freed
    }

    private mutating func remove(_ match: (LockEntry) -> Bool) -> [LockEntry] {
        let gone = entries.filter(match)
        entries.removeAll(where: match)
        return gone
    }
}
