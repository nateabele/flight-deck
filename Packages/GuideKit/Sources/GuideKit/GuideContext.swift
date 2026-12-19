import Foundation

/// A project that has opted into guided mode: it holds a `.guide/` folder at its root.
public struct GuideProject: Equatable, Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    public var guideDirectory: URL { root.appendingPathComponent(".guide", isDirectory: true) }
    public var briefURL: URL { guideDirectory.appendingPathComponent("direction.md") }
    public var confirmationURL: URL { guideDirectory.appendingPathComponent("direction.confirmed.json") }
    public var decisionsURL: URL { guideDirectory.appendingPathComponent("decisions.md") }

    /// The variable that names a guided tab's project folder (`GuideLaunch.environment`).
    public static let rootKey = "FD_GUIDE_ROOT"

    /// The tab's project folder, as the app launched the tab. Nil for a folder that is gone: one
    /// renamed under a running tab would otherwise hide the brief that moved with it. "." is `cwd`,
    /// for a hook whose command cannot differ between projects (`CodexGuideHooks`).
    public static func ceiling(environment: [String: String], cwd: URL) -> URL? {
        let path = environment[rootKey] == "." ? cwd.path : environment[rootKey] ?? ""
        guard path.hasPrefix("/"), isFolder(path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The project a tab started with `environment` works for. Before its first brief that is the
    /// tab's own folder, where `.guide/` goes. Nil for a tab in the home folder (`locate`).
    public static func current(environment: [String: String], cwd: URL,
                               home: URL = FileManager.default.homeDirectoryForCurrentUser) -> GuideProject? {
        let ceiling = ceiling(environment: environment, cwd: cwd)
        return locate(from: cwd, ceiling: ceiling, home: home)
            ?? ceiling.flatMap { isSameFolder($0, home) ? nil : GuideProject(root: $0) }
    }

    /// The nearest folder holding `.guide/`, from `start` up to `ceiling` and never above it; nil if
    /// none. An agent's cwd is usually a subfolder, so matching only `start` would miss the project
    /// from `src/`. A walk without an end let a brief in the home folder govern every project in it.
    ///
    /// A `start` outside the ceiling is a git worktree, or an agent that stepped out of its project.
    /// A worktree of the ceiling's repository has its own copy of `.guide/`, which is used if it is
    /// there. Everything else outside is ignored, and the ceiling's own `.guide/` answers.
    ///
    /// With no ceiling the walk ends below `home` and `/`; the second counts only as the start itself.
    ///
    /// `home` is never a project, not even as the start or the ceiling. A person with two products and
    /// no folder for either had both briefs in `~/.guide`, the second over the first.
    public static func locate(from start: URL, ceiling: URL? = nil,
                              home: URL = FileManager.default.homeDirectoryForCurrentUser) -> GuideProject? {
        // Links are resolved first: the parent of a linked folder is not the parent of the real one.
        let folders = ancestry(of: start.resolvingSymlinksInPath())
        func nearest(_ folders: some Sequence<URL>) -> GuideProject? {
            folders.first { isFolder($0.appendingPathComponent(".guide").path) && !isSameFolder($0, home) }
                .map(GuideProject.init(root:))
        }
        guard let ceiling else {
            let below = folders.prefix { !isSameFolder($0, home) }
            return nearest(below.prefix(1) + below.dropFirst().prefix { $0.path != "/" })
        }
        var own: ArraySlice<URL> = []
        if let top = folders.firstIndex(where: { isSameFolder($0, ceiling) }) {
            own = folders[..<top]
        } else if let worktree = repository(holding: folders),
                  let project = repository(holding: ancestry(of: ceiling.resolvingSymlinksInPath())),
                  isSameFolder(worktree.store, project.store) {
            own = folders[...worktree.top]
        }
        // The ceiling itself last and as given, so a project keeps one spelling.
        return nearest(own) ?? nearest([ceiling])
    }

    /// Every folder that could be the project of an agent in `cwd`: `cwd` and those above it, for an
    /// agent is usually in a subfolder, but none above `ceiling`, where a project is another one. For a
    /// git worktree also the checkout it was made from, which is the one the person opened.
    static func folders(of cwd: URL, ceiling: URL?) -> [URL] {
        let all = ancestry(of: cwd.resolvingSymlinksInPath())
        let top = ceiling.flatMap { ceiling in all.firstIndex { isSameFolder($0, ceiling) } } ?? all.count - 1
        let own = Array(all[...top])
        guard let store = repository(holding: own)?.store.standardizedFileURL, store.lastPathComponent == ".git" else { return own }
        return own + [store.deletingLastPathComponent()]
    }

    /// `folder` and every folder above it, ending with "/".
    private static func ancestry(of folder: URL) -> [URL] {
        var folders = [folder.standardizedFileURL]
        while let last = folders.last, last.path != "/" {
            // Standardize: "/".deletingLastPathComponent() is "/..", which never equals "/", so
            // without it the walk never ends.
            folders.append(last.deletingLastPathComponent().standardizedFileURL)
        }
        return folders
    }

    /// The git checkout `folders` is in: the position of its top folder, and the `.git` folder it
    /// shares with its worktrees. Read from the files, because on a Mac without the developer tools
    /// running `git` opens an install dialog.
    private static func repository(holding folders: [URL]) -> (top: Int, store: URL)? {
        func text(_ url: URL) -> String? {
            (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let top = folders.firstIndex(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(".git").path)
        }) else { return nil }
        let git = folders[top].appendingPathComponent(".git")
        guard !isFolder(git.path) else { return (top, git) }
        guard let line = text(git), line.hasPrefix("gitdir: ") else { return nil }
        // Git writes either path as absolute or as relative to the folder that holds the file.
        func resolve(_ path: String, in folder: URL) -> URL {
            path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path)
        }
        let own = resolve(String(line.dropFirst(8)), in: folders[top])
        guard let shared = text(own.appendingPathComponent("commondir")) else { return (top, own) }
        return (top, resolve(shared, in: own))
    }

    private static func isFolder(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// By identity and not by path: one folder has many spellings (a link, another case).
    private static func isSameFolder(_ a: URL, _ b: URL) -> Bool {
        var x = stat(), y = stat()
        return stat(a.path, &x) == 0 && stat(b.path, &y) == 0 && x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }
}

/// What a hook knows about the tab it runs in, read from the environment the app launched the tab
/// with. Only the exact values count, so a stray `FD_GUIDED=true` cannot switch guidance on.
public struct GuideContext: Equatable, Sendable {
    public let guided: Bool
    public let explainMore: Bool
    public let isWorker: Bool
    public let project: GuideProject?

    /// The environment-only half, so a hook can rule a tab out before walking the filesystem.
    public static func isGuided(environment: [String: String]) -> Bool { environment["FD_GUIDED"] == "1" }
    public static func isWorker(environment: [String: String]) -> Bool { environment["FD_GUIDE_ROLE"] == "worker" }

    public static func current(environment: [String: String], cwd: URL) -> GuideContext {
        GuideContext(
            guided: isGuided(environment: environment) && !GuideOffMarker.isOff(environment: environment, cwd: cwd),
            explainMore: environment["FD_GUIDE_EXPLAIN"] == "more",
            isWorker: isWorker(environment: environment),
            project: GuideProject.locate(from: cwd, ceiling: GuideProject.ceiling(environment: environment, cwd: cwd)))
    }
}
