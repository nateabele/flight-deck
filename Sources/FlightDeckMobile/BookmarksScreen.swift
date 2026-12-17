import FleetKit
import QuickLook
import SwiftUI

/// Where the bookmarks button goes.
enum BookmarkRoute: Hashable {
    case list
    case document(UUID)
}

/// The documents agents made for the person, newest first. The Mac owns the list: every action is
/// a command to it and the row changes when its event comes back.
struct BookmarksScreen: View {
    let model: FleetModel
    @State private var query = ""

    var body: some View {
        let now = Date()
        let rows = model.fleet.bookmarks ?? []
        let shown = rows.filter { $0.matches(query) }
        List {
            ForEach(BookmarkAge.grouped(shown, now: now), id: \.age) { group in
                Section(group.age.rawValue) {
                    ForEach(group.rows) { row in
                        NavigationLink(value: BookmarkRoute.document(row.id)) { BookmarkPhoneRow(row: row, now: now) }
                            .swipeActions(edge: .trailing) {
                                Button { model.removeBookmark(row.id) } label: { Label("Remove", systemImage: "trash") }
                                    .tint(.red)
                                Button { model.actOnBookmark(row.id, row.isKept ? .unkeep : .keep) } label: {
                                    Label(row.isKept ? "Unkeep" : "Keep", systemImage: row.isKept ? "pin.slash" : "pin")
                                }
                                .tint(.accentColor)
                            }
                    }
                }
            }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView("No bookmarks yet", systemImage: "bookmark",
                                       description: Text("Reports, specs and pages that agents make for you appear here."))
            } else if shown.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a bookmark")
        .navigationTitle("Bookmarks")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if let removed = model.removedBookmark {
                HStack(spacing: 16) {
                    Text("Removed. The file is untouched.")
                    Button("Undo") { model.restoreBookmark(removed) }.fontWeight(.semibold)
                }
                .font(.subheadline)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: model.removedBookmark)
    }
}

/// The Sessions screen's way in, counting what has not been opened.
struct BookmarksButton: View {
    let new: Int
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Image(systemName: "bookmark")
                .overlay(alignment: .topTrailing) {
                    if new > 0 {
                        Text(new > 99 ? "99+" : "\(new)")
                            .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                            .background(Color.accentColor, in: Capsule())
                            .fixedSize()
                            .offset(x: 8, y: -3)
                    }
                }
        }
        .accessibilityLabel(new > 0 ? "Bookmarks, \(new) new" : "Bookmarks")
        .accessibilityIdentifier("bookmarks")
    }
}

struct BookmarkPhoneRow: View {
    let row: WireBookmark
    let now: Date

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Self.symbol(row.files.first ?? ""))
                .font(.title3).foregroundStyle(.secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).fontWeight(row.isNew ? .semibold : .regular).lineLimit(2)
                detail.font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if row.isKept { Image(systemName: "pin.fill").font(.caption).foregroundStyle(Color.accentColor).accessibilityLabel("Kept") }
            Text(BookmarkAge.stamp(row.producedAt, now: now)).font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(row.isNew ? "New" : "")
    }

    private var detail: Text {
        if let days = row.daysLeft(now: now) {
            return Text(days <= 1 ? "Falls off today" : "Falls off in \(days) days").foregroundStyle(.orange) + Text(" · " + row.projectName)
        }
        let parts = [row.isSavedCopy ? "Saved copy" : nil, row.projectName, row.sessionTitle.isEmpty ? nil : row.sessionTitle]
        return Text(parts.compactMap { $0 }.joined(separator: " · "))
    }

    static func symbol(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": "doc.richtext"
        case "md", "mdx", "markdown", "txt", "rtf": "doc.text"
        case "png", "jpg", "jpeg", "svg": "photo"
        case "csv", "tsv", "xls", "xlsx", "numbers": "tablecells"
        case "ppt", "pptx", "key": "rectangle.on.rectangle"
        default: "doc"
        }
    }
}

/// One bookmarked document: the file viewer every transcript link opens, over `bookmark.read`.
struct BookmarkScreen: View {
    let id: UUID
    let model: FleetModel
    /// Held from the first draw, so the Mac dropping the row does not blank what is being read.
    @State private var opened: WireBookmark?
    @State private var file: String?
    @State private var reader: BookmarkFileReader
    @State private var shared: SharedFile?
    @State private var isBusy = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    init(id: UUID, model: FleetModel) {
        self.id = id
        self.model = model
        _opened = State(initialValue: model.bookmark(id))
        _reader = State(initialValue: BookmarkFileReader(id: id, model: model))
    }

    var body: some View {
        if let row = model.bookmark(id) ?? opened, let path = file ?? row.files.first {
            VStack(spacing: 0) {
                if row.isSavedCopy {
                    Text("The original file is gone. This is the copy your Mac saved.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 7).padding(.horizontal, 16)
                        .background(.quaternary.opacity(0.5))
                }
                document(path, title: row.title).id(path)
            }
            .environment(\.fileReader, reader)
            .toolbar {
                if row.files.count > 1 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Picker("Format", selection: Binding(get: { path }, set: { file = $0 })) {
                            ForEach(row.files, id: \.self) { Text(($0 as NSString).pathExtension.uppercased()).tag($0) }
                        }
                    }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { goToSession(row) } label: { Label("Go to session", systemImage: "terminal") }
                        .disabled(row.conversationID.isEmpty)
                    Spacer()
                    Button { Task { await share(path) } } label: { Label("Share", systemImage: "square.and.arrow.up") }
                    Spacer()
                    Button { model.actOnBookmark(id, row.isKept ? .unkeep : .keep) } label: {
                        Label(row.isKept ? "Stop keeping" : "Keep", systemImage: row.isKept ? "pin.fill" : "pin")
                    }
                    Spacer()
                    Button { model.removeBookmark(id); dismiss() } label: { Label("Remove bookmark", systemImage: "trash") }
                }
            }
            .disabled(isBusy)
            .onAppear { model.actOnBookmark(id, .opened) }
            .sheet(item: $shared) { ShareSheet(file: $0.url) }
            .alert(failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) { Button("OK") {} }
        } else {
            ContentUnavailableView("This bookmark is gone", systemImage: "bookmark.slash")
        }
    }

    @ViewBuilder private func document(_ path: String, title: String) -> some View {
        if let kind = LocalFileLink.kind(of: path) {
            FileViewerScreen(route: FileRoute(session: id, link: LocalFileLink(path: path, line: nil, kind: kind)),
                             reader: reader, title: title)
        } else {
            QuickLookFile(path: path, reader: reader)
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        }
    }

    private func goToSession(_ row: WireBookmark) {
        isBusy = true
        model.requestOpenConversation(conversationID: row.conversationID, projectPath: row.projectPath) { result in
            isBusy = false
            switch result {
            case .success(let session): model.path.append(session)
            case .failure(let error): failure = FleetListScreen.searchOpenFailureMessage(for: error, macName: model.macName)
            }
        }
    }

    private func share(_ path: String) async {
        isBusy = true
        defer { isBusy = false }
        switch await reader.download(path) {
        case .success(let url): shared = SharedFile(url: url)
        case .failure(let error): failure = error.message
        }
    }
}

private struct SharedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let file: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [file], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// `FileReading` for one bookmark. The viewer names a session; here that is the bookmark's id,
/// and nothing it asks for needs a tab to be open.
@MainActor
final class BookmarkFileReader: FileReading {
    struct Failure: Error { let message: String }

    let id: UUID
    private weak var model: FleetModel?

    init(id: UUID, model: FleetModel) {
        self.id = id
        self.model = model
    }

    func readFile(session: UUID, path: String, offset: Int64, limit: Int, maxPixel: Int?,
                  then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void) {
        guard let model else { return completion(.failure(.disconnected)) }
        model.readBookmark(id, path: path, offset: offset, limit: limit, maxPixel: maxPixel, then: completion)
    }

    func projectPath(of session: UUID) -> String? { model?.bookmark(id)?.projectPath }

    /// The whole file, under its own name, for Quick Look and the share sheet.
    func download(_ path: String) async -> Result<URL, Failure> {
        let scope = HTMLFileScope(entry: path, project: nil)
        switch await HTMLFileSchemeHandler(session: id, scope: scope, reader: self).read(path) {
        case .failure(.notFound): return .failure(Failure(message: "Couldn't find this file on your Mac."))
        case .failure(.tooLarge): return .failure(Failure(message: "This file is too large to open on the phone."))
        case .failure(.failed): return .failure(Failure(message: "Couldn't read this file from your Mac."))
        case .success(let data):
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-\(id.uuidString)", isDirectory: true)
            let url = folder.appendingPathComponent((path as NSString).lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                return .success(url)
            } catch { return .failure(Failure(message: "Couldn't save this file on the phone.")) }
        }
    }
}

/// A document only Quick Look can draw (PDF, Word, PowerPoint), downloaded whole first.
private struct QuickLookFile: View {
    let path: String
    let reader: BookmarkFileReader
    @State private var result: Result<URL, BookmarkFileReader.Failure>?

    var body: some View {
        Group {
            switch result {
            case nil: ProgressView()
            case .success(let url): QuickLookPreview(url: url)
            case .failure(let error):
                VStack(spacing: 12) {
                    Text(error.message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Retry") { result = nil; Task { result = await reader.download(path) } }.font(.subheadline)
                }
                .padding(40)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { result = await reader.download(path) }
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Source { Source(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { url as NSURL }
    }
}
