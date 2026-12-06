import FleetKit
import Observation
import UIKit
import UniformTypeIdentifiers

/// The images waiting to go with the next message from the composer.
///
/// **Sent to the Mac when they are added, not when the message is.** An image is a second or
/// two over cellular; uploading as soon as it is pasted means that time passes while the
/// reader is still typing, and Send waits only for whatever is left. What the Mac answers is a
/// path, and the paths go into the message text (`PromptImages.message`) when it is sent.
///
/// **On the tab's model, not the composer.** The composer leaves the view tree while an
/// expanded question is up (`PromptCard.hidesComposer`), and its `@State` with it; images kept
/// there would vanish under a dialog the reader answered on the way to sending them.
@MainActor
@Observable
final class ComposerImages {
    struct Item: Identifiable {
        enum State: Equatable {
            case uploading
            case ready(path: String)
            case failed(String)
        }

        let id: UUID
        var thumbnail: UIImage?
        var state: State
    }

    typealias Upload = (PromptImages.Encoded) async -> Result<String, FleetRequestError>

    private(set) var items: [Item] = []

    @ObservationIgnored private var encoded: [UUID: PromptImages.Encoded] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    var isEmpty: Bool { items.isEmpty }
    var remaining: Int { max(0, PromptImageLimits.maxPerMessage - items.count) }

    /// Every image is on the Mac: nothing uploading, nothing failed. Send waits for this.
    var isSettled: Bool {
        items.allSatisfy { if case .ready = $0.state { true } else { false } }
    }

    /// The Mac's paths, in the order the images were added.
    var paths: [String] {
        items.compactMap { if case .ready(let path) = $0.state { path } else { nil } }
    }

    /// Encodes `data` and sends it. Ignored once the message holds `maxPerMessage` images.
    func add(_ data: Data, upload: @escaping Upload) {
        guard remaining > 0 else { return }
        let id = UUID()
        items.append(Item(id: id, thumbnail: nil, state: .uploading))
        tasks[id] = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> (PromptImages.Encoded, UIImage?)? in
                guard let image = PromptImages.encode(data) else { return nil }
                let thumbnail = UIImage(data: image.data)?.preparingThumbnail(of: CGSize(width: 168, height: 168))
                return (image, thumbnail)
            }.value
            guard let self, !Task.isCancelled else { return }
            guard let (image, thumbnail) = result else {
                return self.update(id) { $0.state = .failed("This isn't an image Flight Deck can send.") }
            }
            self.encoded[id] = image
            self.update(id) { $0.thumbnail = thumbnail }
            await self.send(id, upload: upload)
        }
    }

    /// Sends a failed image again.
    func retry(_ id: UUID, upload: @escaping Upload) {
        guard encoded[id] != nil else { return }
        update(id) { $0.state = .uploading }
        tasks[id] = Task { [weak self] in await self?.send(id, upload: upload) }
    }

    func remove(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        encoded.removeValue(forKey: id)
        items.removeAll { $0.id == id }
    }

    /// After a send: the paths are in the message, so the images are done with.
    func clear() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        encoded.removeAll()
        items.removeAll()
    }

    private func send(_ id: UUID, upload: Upload) async {
        guard let image = encoded[id] else { return }
        let result = await upload(image)
        guard !Task.isCancelled else { return }
        tasks.removeValue(forKey: id)
        switch result {
        case .success(let path): update(id) { $0.state = .ready(path: path) }
        case .failure(let error): update(id) { $0.state = .failed(Self.message(for: error)) }
        }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    static func message(for error: FleetRequestError) -> String {
        switch error {
        case .disconnected: return "Not connected to your Mac."
        case .server(let code):
            switch code {
            case "unsupported", "out_of_scope": return "Your Mac needs a newer Flight Deck to take images."
            case "image_too_large": return "This image is too large to send."
            case "not_an_image": return "Your Mac couldn't read this image."
            case "unknown_session": return "This session is no longer open on your Mac."
            default: return "Your Mac couldn't save this image (\(code))."
            }
        }
    }

    /// The images on `pasteboard`, in order, one per item that holds an image. Read at once,
    /// inside the Paste the reader chose (`ImagePastingTextView.paste`): that is the read iOS
    /// allows without asking.
    ///
    /// An item's own bytes, in the first image type it offers, so a PNG screenshot stays a
    /// PNG: `items` would hand back a re-encoded `UIImage` for every image type. An item that
    /// will not give its bytes falls back to its `UIImage`, as PNG. `PromptImages.encode`
    /// scales and re-encodes either way.
    static func images(on pasteboard: UIPasteboard) -> [Data] {
        guard pasteboard.numberOfItems > 0 else { return [] }
        let types = pasteboard.types(forItemSet: nil) ?? []
        return types.enumerated().compactMap { index, itemTypes in
            guard let type = itemTypes.first(where: { UTType($0)?.conforms(to: .image) == true }) else { return nil }
            let set = IndexSet(integer: index)
            if let data = pasteboard.data(forPasteboardType: type, inItemSet: set)?.first as? Data { return data }
            return (pasteboard.values(forPasteboardType: type, inItemSet: set)?.first as? UIImage)?.pngData()
        }
    }
}
