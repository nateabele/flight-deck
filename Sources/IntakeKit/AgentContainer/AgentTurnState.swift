import Darwin
import Foundation

/// What a turn's proxy container needs, and what the agent container gets instead of a login
/// (review F-1). `token` goes to the proxy alone; the agent gets `placeholders` (paths relative
/// to its home), `environment` and `arguments` that point its CLI at `fd-proxy`.
public struct AgentProxyPlan: Sendable, Equatable {
    /// The one API host the proxy passes to.
    public var upstream: String
    /// The bearer the proxy sets; nil sends no auth header (opencode's free models).
    public var token: String?
    public var environment: [String: String]
    /// Put before the CLI's own arguments (codex's `-c` setting is global).
    public var arguments: [String]
    public var placeholders: [String: Data]
    /// The only paths the proxy passes to `upstream` (re-review NEW-2), as anchored regexes; every
    /// other path gets a 403 at the proxy and is logged by method and path alone.
    public var allowedPaths: [String]
    /// Stream H, review H-1: the allowed paths (anchored regexes) where the CLI opens a WebSocket,
    /// the only requests the micro-VM's proxy tunnels, and only once the upstream answers 101.
    /// F's nginx proxy does not read it.
    public var upgradePaths: [String]
    /// Stream I: the user's local model on this Mac's loopback (opencode on a provider other than
    /// `opencode`). Then `upstream` is its address, `token` is nil, and the proxy speaks plain HTTP
    /// (or TLS, as the base URL says) to its port. Nil for every hosted API.
    public var local: AgentLocalUpstream?
    /// Hosts besides `upstream` the same login goes to, each with its own allow-list. agy alone:
    /// its sign-in check reads the account from `www.googleapis.com` (measured 2026-11-26: a turn
    /// with that refused ends "Eligibility check failed: … 401").
    public var otherHosts: [AgentProxyHost]
    /// The CLI reaches its hosts by their own names, for a CLI with no base-URL setting (agy). The
    /// proxy answers to each host's name on the turn's network, on 443 as well as 8443, with a
    /// certificate from its per-turn CA naming them; the agent trusts that CA (`SSL_CERT_FILE`).
    /// Every other name still resolves to nothing.
    public var byName: Bool
    /// When `token` expires, for a login whose CLI renews it on the Mac during the turn (agy): the
    /// turn's `AgentTokenRenewal` hands the proxy each newer token before this passes. Nil for a
    /// login the proxy keeps for the whole turn.
    public var renewsBefore: Date?

    public init(upstream: String, token: String?, environment: [String: String] = [:], arguments: [String] = [],
                placeholders: [String: Data] = [:], allowedPaths: [String] = [], upgradePaths: [String] = [],
                local: AgentLocalUpstream? = nil, otherHosts: [AgentProxyHost] = [], byName: Bool = false,
                renewsBefore: Date? = nil) {
        self.upstream = upstream; self.token = token; self.environment = environment
        self.arguments = arguments; self.placeholders = placeholders; self.allowedPaths = allowedPaths
        self.upgradePaths = upgradePaths; self.local = local; self.otherHosts = otherHosts; self.byName = byName
        self.renewsBefore = renewsBefore
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.upstream == b.upstream && a.token == b.token && a.environment == b.environment && a.arguments == b.arguments
            && a.placeholders == b.placeholders && a.allowedPaths == b.allowedPaths && a.upgradePaths == b.upgradePaths
            && a.local == b.local && a.otherHosts == b.otherHosts && a.byName == b.byName && a.renewsBefore == b.renewsBefore
    }

    /// The names the proxy joins the turn's network as: `fd-proxy`, and each host when the CLI
    /// reaches them by name.
    public var networkAliases: [String] {
        ["fd-proxy"] + (byName ? [upstream] + otherHosts.map(\.host) : [])
    }

    /// The proxy's input files: `token` (0600) and `upstream`, in a 0700 folder that
    /// `fd-proxy-init` empties as it starts. `upstream` is `<host> bearer|none` and its `allow`
    /// lines, then a `host <name>` line and its `allow` lines for each other host, and `byname`
    /// when the CLI reaches the hosts by name.
    func write(into folder: URL) throws(AgentContainerError) {
        guard mkdir(folder.path, 0o700) == 0 else { throw .unavailable("could not make the login folder: errno \(errno)") }
        if let token {
            guard SafeFiles.write(Data(token.utf8), to: folder.appendingPathComponent("token").path) else {
                throw .unavailable("could not write the login for the proxy")
            }
        }
        let spec = upstreamSpec
        guard SafeFiles.write(Data(spec.utf8), to: folder.appendingPathComponent("upstream").path) else {
            throw .unavailable("could not write the proxy's upstream")
        }
    }

    public var upstreamSpec: String {
        "\(upstream) \(token == nil ? "none" : "bearer")\n" + allowedPaths.map { "allow \($0)\n" }.joined()
            + otherHosts.map { "host \($0.host)\n" + $0.allowedPaths.map { "allow \($0)\n" }.joined() }.joined()
            + (byName ? "byname\n" : "")
    }
}

/// Another host a turn's proxy passes to (`AgentProxyPlan.otherHosts`), with the same login.
public struct AgentProxyHost: Sendable, Equatable {
    public var host: String
    /// As `AgentProxyPlan.allowedPaths`: `ANY <regex>` or `GET <regex>`.
    public var allowedPaths: [String]

    public init(host: String, allowedPaths: [String]) { self.host = host; self.allowedPaths = allowedPaths }
}

/// Session state for `--resume`, kept by Flight Deck outside every container (review F-2). Each
/// turn's home is a fresh tmpfs; before the turn only this CLI's transcript files are copied in,
/// and after it only transcript-shaped files come out: under the CLI's named folders, matching its
/// file names, regular files, 64 MB each at most, written 0600. Config, plugins, hooks,
/// `AGENTS*.md`, `bin/` and anything else never cross between turns.
public struct AgentSessions: Sendable {
    public struct Root: Sendable, Equatable {
        /// Relative to the home.
        public var path: String
        /// How deep below `path` a file may sit (1 = directly in it).
        public var depth: Int
        public var allows: @Sendable (String) -> Bool
        public static func == (a: Root, b: Root) -> Bool { a.path == b.path && a.depth == b.depth }
    }

    public static let fileLimit = 64 * 1024 * 1024
    public static let totalLimit = 512 * 1024 * 1024

    /// Where each CLI keeps the sessions it resumes, measured on the Mac's own homes. `cwd` is the
    /// turn's working folder (claude keeps one folder per project).
    public static func roots(_ agent: AgentID, cwd: String) -> [Root] {
        switch agent {
        case .claude:
            [Root(path: ".claude/projects/" + AgentRuntime.claudeProjectFolder(cwd), depth: 1) { $0.hasSuffix(".jsonl") }]
        case .codex:
            [Root(path: ".codex/sessions", depth: 4) { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }]
        case .grok:
            [Root(path: ".grok/sessions", depth: 3) { $0.hasSuffix(".jsonl") || $0.hasSuffix(".json") || $0 == "title_refresh_idx" }]
        case .opencode:
            [Root(path: ".local/share/opencode", depth: 1) { ["opencode.db", "opencode.db-wal", "opencode.db-shm"].contains($0) }]
        case .gemini:
            // One SQLite file per conversation, named by its id (`--conversation <id>`).
            [Root(path: ".gemini/antigravity-cli/conversations", depth: 1) { $0.hasSuffix(".db") || $0.hasSuffix(".db-wal") || $0.hasSuffix(".db-shm") }]
        }
    }

    /// Copies every allowed file under `roots` from `source` to `target` (both homes, or a home
    /// and the store), creating folders as needed. Follows no link at any step: each folder is
    /// opened `O_NOFOLLOW | O_DIRECTORY` relative to its parent, each file `O_NOFOLLOW` and
    /// checked to be a regular file. Anything else is skipped. Returns the bytes copied.
    @discardableResult
    public static func copy(_ roots: [Root], from source: URL, to target: URL) -> Int {
        var total = 0
        if mkdir(target.path, 0o700) != 0, errno != EEXIST { return 0 }
        for root in roots {
            guard let from = SafeFiles.openFolder(source.path, then: root.path, create: false),
                  let to = SafeFiles.openFolder(target.path, then: root.path, create: true) else { continue }
            defer { close(from); close(to) }
            total += copyTree(from, to, depth: root.depth, allows: root.allows, budget: totalLimit - total)
        }
        return total
    }

    private static func copyTree(_ from: Int32, _ to: Int32, depth: Int, allows: (String) -> Bool, budget: Int) -> Int {
        guard depth > 0, budget > 0 else { return 0 }
        var copied = 0
        for entry in SafeFiles.entries(from) {
            var info = stat()
            guard fstatat(from, entry, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR where depth > 1:
                let sub = openat(from, entry, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard sub >= 0 else { continue }
                defer { close(sub) }
                if mkdirat(to, entry, 0o700) != 0, errno != EEXIST { continue }
                let out = openat(to, entry, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard out >= 0 else { continue }
                defer { close(out) }
                copied += copyTree(sub, out, depth: depth - 1, allows: allows, budget: budget - copied)
            case S_IFREG where allows(entry) && Int(info.st_size) <= fileLimit && copied + Int(info.st_size) <= budget:
                if SafeFiles.copyFile(from, entry, to, entry) { copied += Int(info.st_size) }
            default:
                continue
            }
        }
        return copied
    }
}

/// Descriptor-relative file operations that follow no link (review F-3). Every name is one
/// path component; a folder is opened `O_NOFOLLOW | O_DIRECTORY` relative to its parent.
enum SafeFiles {
    /// A name a session or login file may have: one component, no `..`, nothing hidden but its own.
    static func plainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && name.utf8.count < 256
    }

    /// `base` (resolved by the caller, a folder Flight Deck owns), then each component of
    /// `relative` opened without following a link, made when `create`. Nil on any link or failure.
    static func openFolder(_ base: String, then relative: String, create: Bool) -> Int32? {
        var fd = open(base, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for part in relative.split(separator: "/").map(String.init) {
            guard plainName(part) else { close(fd); return nil }
            if create, mkdirat(fd, part, 0o700) != 0, errno != EEXIST { close(fd); return nil }
            let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }

    static func entries(_ folder: Int32) -> [String] {
        guard let listing = fdopendir(dup(folder)) else { return [] }
        defer { closedir(listing) }
        var names: [String] = []
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if plainName(name) { names.append(name) }
        }
        return names.sorted()
    }

    /// One regular file, read `O_NOFOLLOW` and re-checked with `fstat`, written 0600 (never
    /// executable) in place of whatever regular file was there; a link there is not followed.
    static func copyFile(_ fromFolder: Int32, _ name: String, _ toFolder: Int32, _ target: String) -> Bool {
        let input = openat(fromFolder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { return false }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) <= AgentSessions.fileLimit else { return false }
        let temporary = ".fd-copy-\(UUID().uuidString.prefix(8))"
        let output = openat(toFolder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { return false }
        var ok = true
        var buffer = [UInt8](repeating: 0, count: 65536)
        var total = 0
        while ok {
            let n = read(input, &buffer, buffer.count)
            if n == 0 { break }
            total += max(n, 0)
            ok = n > 0 && total <= AgentSessions.fileLimit && Darwin.write(output, buffer, n) == n
        }
        close(output)
        // `renameat` replaces a file or link named `target` without following it.
        guard ok, renameat(toFolder, temporary, toFolder, target) == 0 else { unlinkat(toFolder, temporary, 0); return false }
        return true
    }

    /// Writes `data` at `path` (a new file, 0600, no link followed).
    static func write(_ data: Data, to path: String) -> Bool {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == data.count
    }

    /// Writes `data` at `relative` under `base`, making its folders, following no link.
    static func write(_ data: Data, under base: URL, at relative: String) -> Bool {
        let parent = (relative as NSString).deletingLastPathComponent, name = (relative as NSString).lastPathComponent
        guard plainName(name), let folder = openFolder(base.path, then: parent, create: true) else { return false }
        defer { close(folder) }
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == data.count
    }

    /// Removes `folder` and everything in it, descriptor-relative: a link inside is unlinked,
    /// never followed, and nothing outside `folder` is touched.
    static func removeTree(_ folder: URL) {
        let parent = open(folder.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        removeEntry(parent, folder.lastPathComponent)
    }

    private static func removeEntry(_ parent: Int32, _ name: String) {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        if (info.st_mode & S_IFMT) == S_IFDIR {
            fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW)
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                for entry in entries(fd) { removeEntry(fd, entry) }
                close(fd)
            }
            unlinkat(parent, name, AT_REMOVEDIR)
        } else {
            unlinkat(parent, name, 0)
        }
    }
}

/// The runner's heartbeat (review F-5, re-review F-5): a counter Flight Deck rewrites every 5 s
/// while the turn runs (`beat`: in place, one fixed-width line). Each container's `fd-watchdog`
/// kills everything in it once the counter has not changed for 45 s, so a crashed or force-quit
/// Flight Deck leaves no agent or proxy running. A counter, not a time: the Mac's and the VM's
/// clocks need not agree.
final class AgentHeartbeat: @unchecked Sendable {
    let folder: URL
    var file: URL { folder.appendingPathComponent("beat") }
    private let timer: DispatchSourceTimer

    init(folder: URL) throws(AgentContainerError) {
        self.folder = folder
        guard mkdir(folder.path, 0o700) == 0, Self.beat(0, in: folder) else { throw .unavailable("could not make the turn's heartbeat") }
        timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        let counter = Counter()
        timer.setEventHandler { [folder] in _ = Self.beat(counter.next(), in: folder) }
        timer.resume()
    }

    /// Writes `n` over `beat` in place, as one line of fixed width (`line`), following no link.
    /// Not through a temporary file and a rename: over OrbStack's file sharing a container reads
    /// a file renamed into place as empty, or cut to the length of the file it replaced, for
    /// about half a second, and `fd-watchdog` stops the turn on the first read that fails.
    /// Measured 2026-12-03, polling every 20 ms: renames gave a failed read on 4 of 8 beats;
    /// this gave none in 1,687 reads. Every planning turn in a container died on the 9-to-10
    /// beat once container start-up took about 30 s. The same file and length every beat leave
    /// nothing stale to read.
    static func beat(_ n: Int, in folder: URL) -> Bool {
        let bytes = Array(line(n).utf8)
        let fd = open(folder.appendingPathComponent("beat").path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) } == bytes.count
    }

    /// `n` zero-padded to 19 digits (any `Int` that is not negative) and a newline.
    static func line(_ n: Int) -> String {
        let digits = String(max(n, 0))
        return String(repeating: "0", count: max(0, 19 - digits.count)) + digits + "\n"
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    }

    func stop() {
        timer.cancel()
        SafeFiles.removeTree(folder)
    }
}

/// Keeps a long turn's proxy on a live login (agy: Google's access token lasts an hour, a turn up
/// to three). Shortly before the token in use expires it asks `renew` for the login now on the
/// Mac (agy's own refresh, `AgentLogin.renewedToken`) and, when that one lasts longer, writes its
/// token as `token` in the proxy's login folder, through a temporary file and a rename so the
/// proxy reads one whole value. `fd-proxy-init` takes it from there, removes it and reloads nginx.
/// The value never goes to a log.
final class AgentTokenRenewal: @unchecked Sendable {
    let folder: URL
    private let timer: DispatchSourceTimer
    private let state: State

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var expiry: Date
        private var written = 0
        init(_ expiry: Date) { self.expiry = expiry }
        var current: Date { lock.lock(); defer { lock.unlock() }; return expiry }
        func nextWrite() -> Int { lock.lock(); defer { lock.unlock() }; written += 1; return written }
        func advance(to next: Date) { lock.lock(); defer { lock.unlock() }; expiry = next }
    }

    /// The expiry the proxy's login has now.
    var expiry: Date { state.current }

    /// Asks for a newer login once `lead` is left before `expiry`, checking every `tick` seconds.
    init(folder: URL, expiry: Date, lead: TimeInterval, tick: TimeInterval, now: @escaping @Sendable () -> Date = Date.init,
         renew: @escaping @Sendable () -> (token: String, expiry: Date)?) {
        self.folder = folder
        let state = State(expiry)
        self.state = state
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dev.flightdeck.agent.renewal", qos: .utility))
        timer.schedule(deadline: .now() + tick, repeating: tick)
        timer.setEventHandler { [folder] in
            guard state.current.timeIntervalSince(now()) <= lead, let next = renew(), next.expiry > state.current else { return }
            if Self.place(next.token, in: folder, n: state.nextWrite()) {
                state.advance(to: next.expiry)
                AgentContainer.log.notice("renewed the turn proxy's login")
            } else {
                AgentContainer.log.error("could not hand the turn's proxy its renewed login: errno \(errno)")
            }
        }
        timer.resume()
    }

    /// Writes `token` as `token` in `folder` through `.token-<n>` and a rename, following no link.
    static func place(_ token: String, in folder: URL, n: Int) -> Bool {
        let temporary = folder.appendingPathComponent(".token-\(n)").path
        unlink(temporary)
        guard SafeFiles.write(Data(token.utf8), to: temporary) else { return false }
        guard rename(temporary, folder.appendingPathComponent("token").path) == 0 else { unlink(temporary); return false }
        return true
    }

    func stop() { timer.cancel() }
}
