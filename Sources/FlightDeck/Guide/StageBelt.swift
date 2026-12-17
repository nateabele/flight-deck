import AppKit
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// What the belt says, for each state. No view here: the tests read it.
enum StageBeltFace: Equatable {
    case empty
    /// Files are being dragged somewhere on this Mac.
    case near
    /// Letting go adds them. Nil when they cannot be counted.
    case over(Int?)
    case copying(StageCargo.Copying)
    case refused(StageCargo.Refusal)
    case removed(String)
    case files(note: String?)

    @MainActor
    init(_ cargo: StageCargo, dragged: Int, isOver: Bool, overCount: Int?, isWorking: Bool, agent: String) {
        if isOver { self = .over(overCount) }
        else if let copying = cargo.copying { self = .copying(copying) }
        else if dragged > 0 { self = .near }
        else if let refusal = cargo.refusal { self = .refused(refusal) }
        else if let removal = cargo.removal { self = .removed(removal.name) }
        else if cargo.files.isEmpty { self = .empty }
        else if !cargo.untold.isEmpty { self = .files(note: isWorking ? "\(agent) gets \(cargo.untold.count == 1 ? "this" : "these") when it’s done." : "\(agent) gets \(cargo.untold.count == 1 ? "this" : "these") next.") }
        else if cargo.told > 0 { self = .files(note: "\(Self.files(cargo.told)) added. \(agent) knows.") }
        else { self = .files(note: nil) }
    }

    static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }

    /// How tall it is, at the usual text size.
    func height(isShort: Bool) -> CGFloat {
        switch self {
        case .near: isShort ? 72 : 100
        case .over: isShort ? 84 : 122
        default: isShort ? 54 : 62
        }
    }

    /// Folded there is no room for a belt that is always there. It comes up over the keys when it has
    /// something to say.
    var takesTheKeysPlace: Bool { switch self { case .empty, .files: false; default: true } }

    /// For VoiceOver, and announced when it changes.
    var spoken: String {
        switch self {
        case .empty: "No files added yet"
        case .near: "Drop files here"
        case .over(let count): "Let go to add \(count.map(Self.files) ?? "them")"
        case .copying(let copying): "Bringing in \(Self.files(copying.count))"
        case .refused(let refusal): Self.words(for: refusal)
        case .removed(let name): "\(name) is out of the project"
        case .files(let note): note ?? "Your files"
        }
    }

    static func words(for refusal: StageCargo.Refusal) -> String {
        "\(refusal.name) did not go in. \(refusal.reason)" + (refusal.added > 0 ? " The rest did." : "")
    }
}

/// The baggage belt, between the plan or the product and the keys: always there and always in the same
/// place, so that files can be dropped at any time.
struct StageBelt: View {
    @ObservedObject var cargo: StageCargo
    let face: StageBeltFace
    let isShort: Bool
    let width: CGFloat
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.stageScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isMoving: Bool { switch face { case .near, .over, .copying: true; default: false } }
    private var isOver: Bool { if case .over = face { true } else { false } }

    var body: some View {
        VStack(spacing: 0) {
            content.padding(.horizontal, 20).frame(maxWidth: .infinity, maxHeight: .infinity)
            rubber
        }
        .frame(height: face.height(isShort: isShort) * scale)
        .background(background)
        .overlay { if isOver { Rectangle().strokeBorder(StageColor.amber, lineWidth: 4) } }
        .overlay(alignment: .top) { Rectangle().fill(.black.opacity(0.55)).frame(height: 2) }
        .clipped()
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82), value: face)
        .onChange(of: face) { AccessibilityNotification.Announcement(face.spoken).post() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(face.spoken)
        .accessibilityIdentifier("guide-stage-belt")
    }

    private var background: Color {
        switch face {
        case .over: Color(red: 0.29, green: 0.25, blue: 0.84)
        case .near: Color(red: 0.17, green: 0.15, blue: 0.44)
        case .refused: Color(red: 0.31, green: 0.11, blue: 0.18)
        default: Color(red: 0.105, green: 0.12, blue: 0.22)
        }
    }

    /// The belt's edge with its ribs, which roll while something is on its way.
    private var rubber: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !isMoving)) { timeline in
            let step: CGFloat = 29, at = isMoving && !reduceMotion ? timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * step : 0
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.055, green: 0.063, blue: 0.125)))
                for x in stride(from: at - step, through: size.width, by: step) {
                    context.fill(Path(CGRect(x: x, y: 0, width: 3, height: size.height)), with: .color(Color(red: 0.18, green: 0.2, blue: 0.33)))
                }
            }
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var content: some View {
        switch face {
        case .empty:
            HStack { add("Add pictures or files"); Spacer(minLength: 0) }
        case .near:
            Text("Drop files on the belt").stageFont(17, .black, wide: true).foregroundStyle(.white)
        case .over(let count):
            Text("Let go to add \(count.map(StageBeltFace.files) ?? "them")").stageFont(21, .black, wide: true).foregroundStyle(.white)
        case .copying(let copying):
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(copying.count == 1 ? "Bringing in \(copying.name)" : "Bringing in \(StageBeltFace.files(copying.count))")
                        .stageFont(13, .medium).foregroundStyle(.white.opacity(0.9)).lineLimit(1).truncationMode(.middle)
                    GeometryReader { room in
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(StageColor.teal).frame(width: max(8, room.size.width * max(0.06, copying.part)))
                    }
                    .frame(height: 6)
                }
                link("Cancel", .cancelFiles)
            }
        case .refused(let refusal):
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StageColor.amber).accessibilityHidden(true)
                Text(StageBeltFace.words(for: refusal)).stageFont(12.5, .medium).foregroundStyle(.white).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                link("OK", .dismissFiles)
            }
        case .removed(let name):
            HStack(spacing: 12) {
                thumbs(2)
                Text("\(name) is in the Trash.").stageFont(13, .medium).foregroundStyle(.white.opacity(0.9)).lineLimit(2)
                link("Undo", .undoFile)
                Spacer(minLength: 0)
            }
        case .files(let note):
            let fits = max(1, Int((width - 40 - (note == nil ? 96 : 176) * scale) / (52 * scale)))
            let shown = min(fits, cargo.files.count), more = cargo.files.count - shown
            HStack(spacing: 12) {
                thumbs(shown)
                if let note { Text(note).stageFont(12.5, .medium).foregroundStyle(.white.opacity(0.85)).lineLimit(2) }
                else if more > 0 { link("\(more) more", .showFiles) }
                Spacer(minLength: 0)
                add(nil)
            }
        }
    }

    private func thumbs(_ count: Int) -> some View {
        HStack(spacing: 7) {
            ForEach(cargo.files.prefix(count), id: \.self) { file in
                StageThumb(file: file) { cargo.remove(file) }
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func add(_ words: String?) -> some View {
        Button { act(.addFiles) } label: {
            HStack(spacing: 9) {
                Image(systemName: "plus").font(.system(size: 13 * scale, weight: .heavy))
                    .frame(width: 24 * scale, height: 24 * scale)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.18)))
                if let words { Text(words).stageFont(13.5, .bold) }
            }
            .foregroundStyle(.white)
            .contentShape(Rectangle())
            .stageRing(cursor == .addFiles, radius: 7, outset: 4)
        }
        .buttonStyle(.plain)
        .help("Choose files, or drop them anywhere on this panel. They are copied; yours stay where they are.")
        .accessibilityLabel(words ?? "Add more files")
        .accessibilityIdentifier("guide-stage-add-files")
    }

    private func link(_ words: String, _ item: StageItem) -> some View {
        Button { act(item) } label: {
            Text(words).stageFont(13, .bold).foregroundStyle(Color(red: 0.66, green: 0.95, blue: 1)).contentShape(Rectangle())
                .stageRing(cursor == item, radius: 4, outset: 4)
        }
        .buttonStyle(.plain)
    }
}

/// One file on the belt: its picture, its name while pointed at, and the way to take it off.
struct StageThumb: View {
    let file: URL
    let remove: () -> Void

    @Environment(\.stageScale) private var scale
    @Environment(\.displayScale) private var displayScale
    @State private var picture: NSImage?
    @State private var isHovered = false

    var body: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 2, bottomTrailingRadius: 2, topTrailingRadius: 8, style: .continuous)
        Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: {
            Group {
                if let picture { Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill) }
                else { Image(nsImage: NSWorkspace.shared.icon(forFile: file.path)).resizable().aspectRatio(contentMode: .fit).padding(4) }
            }
            .frame(width: 44 * scale, height: 42 * scale)
            .background(.white)
            .clipShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if isHovered {
                Button(action: remove) {
                    Image(systemName: "xmark").font(.system(size: 8 * scale, weight: .black)).foregroundStyle(.white)
                        .frame(width: 17 * scale, height: 17 * scale).background(Circle().fill(.black.opacity(0.82)))
                }
                .buttonStyle(.plain).padding(2).help("Move to the Trash")
            }
        }
        .onHover { isHovered = $0 }
        .help(file.lastPathComponent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(file.lastPathComponent)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Move to the Trash", remove)
        .task(id: file) {
            // Pictures by ImageIO: Quick Look answers late, or with the icon of their kind.
            if let small = await Task.detached(operation: { Self.reduced(file) }).value { return picture = NSImage(cgImage: small, size: .zero) }
            let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 88, height: 84), scale: displayScale, representationTypes: .thumbnail)
            picture = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        }
    }
}

extension StageThumb {
    nonisolated static func reduced(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 176,
        ] as CFDictionary)
    }
}

/// Takes files dropped anywhere on the panel, so that nobody has to aim at the belt.
struct StageDrop: DropDelegate {
    let cargo: StageCargo
    @Binding var isOver: Bool
    @Binding var count: Int?

    func validateDrop(info: DropInfo) -> Bool { cargo.canTake && cargo.copying == nil && info.hasItemsConforming(to: StageCargo.dropTypes) }
    func dropEntered(info: DropInfo) { (isOver, count) = (true, info.itemProviders(for: StageCargo.dropTypes).count) }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func dropExited(info: DropInfo) { isOver = false }
    func performDrop(info: DropInfo) -> Bool {
        isOver = false
        cargo.take(info.itemProviders(for: StageCargo.dropTypes))
        return true
    }
}
