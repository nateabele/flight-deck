import AppKit
import Combine
import GuideKit
import UniformTypeIdentifiers

// What the person has brought: logos, photos, documents. Copied into the product's folder, and the agent
// is told their names. The belt (`StageBelt`) draws what this says.

/// One tab's files. The folder is the truth: what is in it is what the belt shows, also after a relaunch
/// or when the person tidies it in Finder.
@MainActor
final class StageCargo: ObservableObject {
    /// In the product's folder, beside its code and not in it: what they brought stays as they brought it,
    /// and the agent copies from here what it uses.
    static let folderName = "your-files"
    /// A file larger than this would not go into a web page, a git repository or an agent's context.
    static let largest: Int64 = 500 * 1_000_000

    struct Refusal: Equatable {
        let name: String, reason: String
        /// How many of the same drop went in.
        let added: Int
    }
    struct Removal: Equatable { let name: String, trashed: URL }
    struct Copying: Equatable { var count: Int, part: Double, name: String }

    /// Newest first. Files and folders, as they lie in the folder.
    @Published private(set) var files: [URL] = []
    @Published private(set) var copying: Copying?
    @Published private(set) var refusal: Refusal?
    @Published private(set) var removal: Removal?
    /// Added and not yet told to the agent, which is busy or has a question up.
    @Published private(set) var untold: [String] = []
    /// Just told, until the next thing happens: "Claude knows."
    @Published private(set) var told = 0

    /// Where the product lives, or nil where files must not go (the home folder).
    private(set) var root: URL?
    private var folder: URL? { root?.appendingPathComponent(Self.folderName, isDirectory: true) }
    private var stamp: Date?
    private var work: Task<Void, Never>?
    private let trash: (URL) throws -> URL

    init(trash: @escaping (URL) throws -> URL = StageCargo.moveToTrash) { self.trash = trash }

    var canTake: Bool { root != nil }

    // MARK: Looking

    /// On the app's beat. Reads the folder only when it has changed.
    func look(in root: URL?) {
        if root != self.root { (self.root, stamp) = (root, nil) }
        guard let folder else { if !files.isEmpty { files = [] }; return }
        let now = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date
        guard now != stamp || (now == nil && !files.isEmpty) else { return }
        stamp = now
        list()
    }

    private func list() {
        guard let folder else { return }
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey]
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        let dated = found.map { ($0, (try? $0.resourceValues(forKeys: keys))?.addedToDirectoryDate ?? .distantPast) }
        let next = dated.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lastPathComponent < $1.0.lastPathComponent }.map(\.0)
        if next != files { files = next }
    }

    // MARK: Adding

    /// Copies `sources` in. The originals stay where they are.
    func add(_ sources: [URL]) {
        guard let root, let folder, !sources.isEmpty, copying == nil else { return }
        // Dragged off the belt and back onto it.
        let sources = sources.filter { $0.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL }
        guard !sources.isEmpty else { return }
        (refusal, removal, told) = (nil, nil, 0)
        copying = Copying(count: sources.count, part: 0, name: sources[0].lastPathComponent)
        work = Task { [weak self] in
            var added: [String] = [], refused: (String, String)?
            for (at, source) in sources.enumerated() {
                guard !Task.isCancelled else { break }
                self?.copying?.name = source.lastPathComponent
                let result = await Task.detached(priority: .userInitiated) { Self.copy(source, into: folder, of: root) }.value
                switch result {
                case .success(let name):
                    // Called off while this one was on its way.
                    if Task.isCancelled { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } else { added.append(name) }
                case .failure(let problem): refused = refused ?? (source.lastPathComponent, problem.reason)
                }
                self?.copying?.part = Double(at + 1) / Double(sources.count)
            }
            guard let self else { return }
            copying = nil
            untold += added
            if let refused { refusal = Refusal(name: refused.0, reason: refused.1, added: added.count) }
            list()
        }
    }

    /// The files already in stay.
    func cancel() { work?.cancel() }
    func settle() async { await work?.value }

    struct Problem: Error { let reason: String }

    nonisolated static func copy(_ source: URL, into folder: URL, of root: URL) -> Result<String, Problem> {
        let files = FileManager.default
        do {
            let real = source.resolvingSymlinksInPath()
            // The product's own folder, or one around it, would be copied into itself without end.
            guard !(root.standardizedFileURL.path + "/").hasPrefix(real.standardizedFileURL.path + "/") else {
                return .failure(Problem(reason: "It holds this product."))
            }
            guard files.isReadableFile(atPath: real.path) else { return .failure(Problem(reason: "It could not be read.")) }
            guard size(of: real) <= largest else { return .failure(Problem(reason: "Files can be up to 500 MB.")) }
            // Somebody else's link here would send the copies anywhere.
            if let type = try? files.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType, type != .typeDirectory {
                return .failure(Problem(reason: "“\(folderName)” is not a folder."))
            }
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            // Under another name until it is whole: the agent and the belt never see half a file.
            let part = folder.appendingPathComponent(".\(UUID().uuidString).part")
            defer { try? files.removeItem(at: part) }
            try files.copyItem(at: real, to: part)
            let name = freeName(for: source.lastPathComponent, in: folder)
            try files.moveItem(at: part, to: folder.appendingPathComponent(name))
            return .success(name)
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            return .failure(Problem(reason: "This Mac is out of space."))
        } catch {
            return .failure(Problem(reason: "It could not be copied."))
        }
    }

    /// Stops counting once it is too much: a whole disk can be dropped here.
    nonisolated private static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]
        let values = try? url.resourceValues(forKeys: keys)
        guard values?.isDirectory == true else { return Int64(values?.fileSize ?? 0) }
        var total: Int64 = 0, count = 0
        for case let file as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) ?? .init() {
            total += Int64((try? file.resourceValues(forKeys: keys))?.fileSize ?? 0)
            count += 1
            if total > largest || count > 20_000 { return .max }
        }
        return total
    }

    /// "logo.png", or "logo 2.png" when there is one: nothing they brought is ever written over. The name
    /// goes into a sentence typed in the terminal, so it is one line of what can be seen.
    nonisolated static func freeName(for name: String, in folder: URL) -> String {
        var clean = String(name.map { $0.isNewline || $0 == "\t" || !VisibleText.isVisible(String($0)) ? " " : $0 }).trimmingCharacters(in: .whitespaces)
        while clean.hasPrefix(".") { clean.removeFirst() }
        if clean.isEmpty { clean = "file" }
        let dot = (clean as NSString).pathExtension, base = (clean as NSString).deletingPathExtension
        var next = clean, number = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(next).path) {
            next = dot.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(dot)"
            number += 1
        }
        return next
    }

    // MARK: Taking out

    /// To the Trash, so that "Undo" and the person themselves can have it back.
    func remove(_ file: URL) {
        guard let folder, file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL,
              let trashed = try? trash(file) else { return }
        let name = file.lastPathComponent
        (refusal, told, removal) = (nil, 0, Removal(name: name, trashed: trashed))
        untold.removeAll { $0 == name }
        list()
    }

    func undoRemoval() {
        guard let removal, let folder else { return }
        self.removal = nil
        let name = Self.freeName(for: removal.name, in: folder)
        guard (try? FileManager.default.moveItem(at: removal.trashed, to: folder.appendingPathComponent(name))) != nil else { return }
        list()
    }

    func dismiss() { (refusal, removal) = (nil, nil) }

    nonisolated static func moveToTrash(_ file: URL) throws -> URL {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        guard let trashed else { throw CocoaError(.fileNoSuchFile) }
        return trashed as URL
    }

    // MARK: Telling the agent

    /// What to say for the files it has not been told of, in the person's voice. Nil when there are none.
    var news: String? {
        let names = untold.filter { name in files.contains { $0.lastPathComponent == name } }
        guard copying == nil, !names.isEmpty else { return nil }
        let some = names.prefix(5).map { $0.count > 60 ? $0.prefix(57) + "…" : $0[...] }.map(String.init)
        let list = names.count > 5 ? "\(names.count) files, such as " + some.prefix(3).joined(separator: ", ") : some.formatted(.list(type: .and).locale(Locale(identifier: "en")))
        return "I added \(list). \(names.count == 1 ? "It is" : "They are") in the \(Self.folderName) folder."
    }

    func wereTold() { (told, untold) = (untold.count, []) }
    /// Something else is going on now.
    func quiet() { if told != 0 { told = 0 } }
}

/// Whether files are being dragged somewhere on this Mac, so that the belt can come up to meet them. The
/// terminal takes drops of its own, and a view only hears of drags that are over it.
@MainActor
final class StageDragWatch: ObservableObject {
    @Published private(set) var count = 0
    private var monitors: [Any] = []
    private var before = 0

    func start() {
        guard monitors.isEmpty else { return }
        before = NSPasteboard(name: .drag).changeCount
        let look: (NSEvent) -> Void = { [weak self] event in
            let isOver = event.type == .leftMouseUp
            MainActor.assumeIsolated { isOver ? self?.ended() : self?.moved() }
        }
        if let outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp], handler: look) { monitors.append(outside) }
        if let inside = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp], handler: { look($0); return $0 }) { monitors.append(inside) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        ended()
    }

    /// The drag pasteboard keeps the last drag's files for ever. Only one that changed since is a new drag.
    private func moved() {
        let board = NSPasteboard(name: .drag)
        guard board.changeCount != before, count == 0 else { return }
        before = board.changeCount
        let files = board.pasteboardItems?.filter { $0.types.contains(.fileURL) }.count ?? 0
        if files > 0 { count = files }
    }

    func ended() {
        before = NSPasteboard(name: .drag).changeCount
        if count != 0 { count = 0 }
    }
}

extension StageCargo {
    static let dropTypes: [UTType] = [.fileURL, .image, .pdf, .movie, .audio]

    /// Files from Finder, and pictures dragged out of a browser or Photos, which have no file yet.
    func take(_ providers: [NSItemProvider]) {
        Task {
            var urls: [URL] = [], made: [URL] = []
            for provider in providers {
                if let url = await Self.file(of: provider) { urls.append(url) }
                else if let url = await Self.written(provider) { urls.append(url); made.append(url.deletingLastPathComponent()) }
            }
            add(urls)
            await settle()
            made.forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }

    nonisolated private static func file(of provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        return await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url.flatMap { $0.isFileURL ? $0 : nil }) }
        }
    }

    nonisolated private static func written(_ provider: NSItemProvider) async -> URL? {
        guard let type = dropTypes.dropFirst().first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else { return nil }
        return await withCheckedContinuation { done in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                // Theirs is gone when this returns.
                guard let url else { return done.resume(returning: nil) }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-drop-\(UUID().uuidString)", isDirectory: true)
                let mine = folder.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                done.resume(returning: (try? FileManager.default.copyItem(at: url, to: mine)) == nil ? nil : mine)
            }
        }
    }
}
