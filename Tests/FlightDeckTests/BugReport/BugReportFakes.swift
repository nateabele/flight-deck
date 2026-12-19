import Foundation
@testable import FlightDeck

/// A collector that writes a real folder and archive, so discarding and copying are checked on disk.
/// `gate` holds a collection open until the test lets it go.
@MainActor
final class FakeBugReportCollector: BugReportCollecting {
    private(set) var asked: [BugReportDraft] = []
    private(set) var made: [BugReportBundle] = []
    private(set) var discarded: [BugReportBundle] = []
    private(set) var running = 0
    private(set) var mostAtOnce = 0
    private(set) var finishes = 0
    /// The person deleted or edited a file of the last bundle; the next one is true to that.
    var isChangedByHand = false
    var error: BugReportError?
    /// The next bundles are too big, for this file.
    var oversized: String?
    var files: [BugReportFile] = [BugReportFile(name: "about.json", bytes: 812, why: "The app and macOS versions.")]
    var isGated = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bug-report-\(UUID().uuidString)", isDirectory: true)

    /// What the redactor does, as far as the sheet can tell.
    var mask: (String) -> String = { $0 }

    func release() {
        isGated = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle {
        asked.append(draft)
        running += 1
        mostAtOnce = max(mostAtOnce, running)
        defer { running -= 1 }
        if isGated { await withCheckedContinuation { waiting.append($0) } }
        if let error { throw error }
        isChangedByHand = false
        let directory = root.appendingPathComponent("\(made.count)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let zip = root.appendingPathComponent("\(made.count).zip")
        try Data("zip \(made.count)".utf8).write(to: zip)
        let conversation = draft.includesTranscript
            ? [BugReportFile(name: "conversation.jsonl", bytes: 48_000, why: "The conversation you chose to include.", quotes: "the conversation")] : []
        let bundle = BugReportBundle(title: mask(draft.title), description: mask(draft.description), directory: directory, files: files + conversation, zip: zip, sha256: "sha-\(made.count)", oversized: oversized)
        made.append(bundle)
        return bundle
    }

    func wasChanged(_ bundle: BugReportBundle) -> Bool { isChangedByHand }
    func finish() { finishes += 1 }

    func discard(_ bundle: BugReportBundle) {
        discarded.append(bundle)
        try? FileManager.default.removeItem(at: bundle.directory)
        try? FileManager.default.removeItem(at: bundle.zip)
    }
}

/// Answers as the server does, down to the 409 for an id it holds with other files: after an error
/// it keeps the report, since a lost answer may have been a 201.
@MainActor
final class FakeBugReportSender: BugReportSending {
    struct Sent: Equatable { var bundle: BugReportBundle; var draft: BugReportDraft }
    private(set) var sent: [Sent] = []
    private var stored: [UUID: String] = [:]
    /// What each send answers, in turn; after the last, a receipt.
    var errors: [BugReportError] = []
    /// Holds each send open until `release`, or until it is cancelled.
    var isGated = false

    func release() { isGated = false }

    func send(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt {
        sent.append(Sent(bundle: bundle, draft: draft))
        if let held = stored[draft.id], held != bundle.sha256 { throw BugReportError.idUnusable }
        stored[draft.id] = bundle.sha256
        while isGated { try await Task.sleep(for: .milliseconds(5)) }
        if !errors.isEmpty { throw errors.removeFirst() }
        return BugReportReceipt(reference: "FD-K7M2XQ4R", expires: Date(timeIntervalSince1970: 1_800_000_000))
    }
}

@MainActor
func reached(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > end { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
