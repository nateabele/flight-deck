import FleetKit
import Foundation

/// Answers a phone's `session.image`: an image pasted or picked in the composer, written where
/// the tab's agent can open it.
///
/// **In the tab's own directory, under `.flightdeck/phone-images/`.** An agent reads a file
/// inside its working directory without asking, and one outside it (a temp directory, this
/// app's caches) makes claude stop on a permission dialog before it can look. The folder holds
/// a `.gitignore` of `*`, which ignores the folder and itself, so the images never show up in
/// `git status` or a commit.
///
/// **Kept a week.** A message can be read back from the transcript long after it was sent,
/// and the agent may open the image again on a later turn; a week covers that, and each save
/// clears what is older so the folder never grows without end.
///
/// Like `FileReadService`, the lookup is main-actor (it asks the store) and the I/O is not.
@MainActor
final class PromptImageService {
    nonisolated static let folder = ".flightdeck/phone-images"
    nonisolated static let keep: TimeInterval = 7 * 24 * 60 * 60

    private let store: SessionStore

    init(store: SessionStore) {
        self.store = store
    }

    func save(_ data: Data, for session: UUID) async -> Result<String, TimelineErrorCode> {
        guard let base = store.fileBases(of: session)?.first else { return .failure("unknown_session") }
        return await Task.detached(priority: .userInitiated) {
            Self.write(data, under: URL(fileURLWithPath: base, isDirectory: true), now: Date())
        }.value
    }

    /// Writes `data` into `base`'s image folder and answers its absolute path. Refuses bytes
    /// that are too large or are not an image, whatever the phone said they were: the phone
    /// is trusted to have encoded them, not to be the only check.
    nonisolated static func write(_ data: Data, under base: URL, now: Date) -> Result<String, TimelineErrorCode> {
        guard data.count <= PromptImageLimits.maxBytes else { return .failure("image_too_large") }
        guard let ext = PromptImages.fileExtension(of: data) else { return .failure("not_an_image") }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: base.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return .failure("not_found") }

        let folder = base.appendingPathComponent(folder, isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let ignore = folder.appendingPathComponent(".gitignore")
            if !fm.fileExists(atPath: ignore.path) {
                try Data("*\n".utf8).write(to: ignore, options: .atomic)
            }
            prune(folder, now: now)
            let url = folder.appendingPathComponent(name(at: now, ext: ext))
            try data.write(to: url, options: .withoutOverwriting)
            return .success(url.path)
        } catch {
            return .failure("unwritable")
        }
    }

    /// `20261204-153012-a1b2c3.png`: sortable by when it was sent, and unique without a check.
    nonisolated static func name(at date: Date, ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = UUID().uuidString.prefix(6).lowercased()
        return "\(formatter.string(from: date))-\(suffix).\(ext)"
    }

    /// Removes images older than `keep`. The `.gitignore` stays.
    nonisolated static func prune(_ folder: URL, now: Date) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries {
            guard let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) > keep else { continue }
            try? fm.removeItem(at: entry)
        }
    }
}
