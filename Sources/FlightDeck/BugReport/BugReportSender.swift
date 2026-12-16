import CryptoKit
import Foundation

/// Uploads one report. **Only the person's press of Send in the sheet calls this**, once per press:
/// nothing here queues a report, and nothing sends one again after `send` has returned, whatever
/// failed. The retries below live and die inside that one call.
struct BugReportSender: BugReportSending {
    static let endpoint = URL(string: "https://flightdeckapp.dev/bug-report")!
    /// The contract's limits (`services/bug-report/README.md`).
    static let maxRequestBytes = BugReportSize.request, maxMetaBytes = BugReportSize.meta
    static let maxTitle = 200, maxDescription = 5000, maxContact = 200
    static let attempts = 3
    /// One press is over in this time whatever the network does, sleep included: a report that
    /// left half an hour after the press would be one nobody was looking at any more.
    static let limit: TimeInterval = 180

    /// Overridden only by tests, which talk to a stub on this Mac.
    var endpoint = Self.endpoint
    var limit = Self.limit
    var pause: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    func send(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt {
        let receipt = try await withThrowingTaskGroup(of: BugReportReceipt.self) { group in
            group.addTask { try await upload(bundle, for: draft) }
            group.addTask { [limit] in
                try await Task.sleep(for: .seconds(limit))
                throw BugReportError.refused("The report server did not answer in time, so Flight Deck stopped. The report may already have arrived.")
            }
            // Cancels the other one, and waits for it: no upload outlives this call.
            defer { group.cancelAll() }
            return try await group.next()!
        }
        BugReportFolder.remove(bundle)
        return receipt
    }

    private func upload(_ bundle: BugReportBundle, for draft: BugReportDraft) async throws -> BugReportReceipt {
        // Read once, checked, and those same bytes uploaded: the person agreed to the files they
        // were shown, and a check against the disk followed by a second read could send others.
        guard let zip = await Task.detached(operation: { try? Data(contentsOf: bundle.zip) }).value else { throw BugReportError.nothingToCollect }
        guard SHA256.hash(data: zip).map({ String(format: "%02x", $0) }).joined() == bundle.sha256 else {
            throw BugReportError.refused("The report's files changed after they were collected. Collect them again.")
        }
        let boundary = "flightdeck-\(UUID().uuidString)"
        let body = Self.body(meta: try meta(bundle, draft), zip: zip, boundary: boundary)
        guard body.count <= Self.maxRequestBytes else { throw BugReportError.tooLarge(bytes: body.count) }

        var request = URLRequest(url: endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        // Fails now rather than when a connection comes back, which would be after the person left.
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        // The same id and sha256 answer 200 if the report is there already, so a 5xx and a lost
        // connection are safe to repeat. A 4xx is an answer: 429 asks for a wait longer than this call.
        //
        // An answer without the contract's JSON, whatever its status, is not the Worker's: when that cannot
        // run, the website behind its address answers, and says 200 to everything.
        var failure = BugReportError.offline
        for attempt in 0..<Self.attempts {
            if attempt > 0 { await pause(attempt == 1 ? 1 : 4) }
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.upload(for: request, from: body)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 || status == 201 {
                    guard let receipt = Self.receipt(data, for: draft.id) else { throw BugReportError.uncertain }
                    return receipt
                }
                failure = .uncertain
                guard !(500...599).contains(status) else { continue }
                guard let message = Self.message(data) else { throw failure }
                throw status == 409 ? BugReportError.idUnusable : .refused(message)
            } catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
                // Nor does a lost connection settle what the answer before it left open.
                if failure != .uncertain { failure = .offline }
                if error.code == .notConnectedToInternet { throw failure }
            }
        }
        throw failure
    }

    // MARK: The request

    private struct Meta: Encodable {
        struct File: Encodable { var name: String; var bytes: Int }
        var v = 1
        var id, kind, area, title, description: String
        var contact: String?
        var appVersion, build, macOS, sha256: String
        var files: [File]
        private enum Keys: String, CodingKey { case v, id, kind, area, title, description, contact, appVersion, build, macOS, sha256, files }
        /// Hand-written for `contact`: the contract has the key always, null when there is none.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(v, forKey: .v); try c.encode(id, forKey: .id)
            try c.encode(kind, forKey: .kind); try c.encode(area, forKey: .area)
            try c.encode(title, forKey: .title); try c.encode(description, forKey: .description)
            try c.encode(contact, forKey: .contact)
            try c.encode(appVersion, forKey: .appVersion); try c.encode(build, forKey: .build); try c.encode(macOS, forKey: .macOS)
            try c.encode(sha256, forKey: .sha256); try c.encode(files, forKey: .files)
        }
    }

    /// The words are the bundle's, as the sheet showed them, never the draft's. The contact is the
    /// one field taken as typed: the person gave it to be written to.
    ///
    /// Their words are sent whole or not at all. Too long, and this refuses and says which to
    /// shorten; a quiet cut would lose the end of a report, which is where people say what happened.
    private func meta(_ bundle: BugReportBundle, _ draft: BugReportDraft) throws -> Data {
        let app = BugReportApp.current
        let contact = draft.contact?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = bundle.title, description = bundle.description
        guard !title.allSatisfy(\.isWhitespace) else { throw BugReportError.refused("The report has no title. Collect it again.") }
        // Counted as a person counts, which is how the server counts too.
        for (what, text, limit) in [("title", title, Self.maxTitle), ("description", description, Self.maxDescription), ("contact", contact ?? "", Self.maxContact)]
        where text.count > limit {
            throw BugReportError.refused("The \(what) is \(text.count) characters long, and \(limit) is the most that can be sent. Shorten it and send again.")
        }
        var meta = Meta(
            id: draft.id.uuidString.lowercased(), kind: draft.kind.rawValue, area: draft.area.rawValue, title: title, description: description,
            contact: contact?.isEmpty == false ? contact : nil, appVersion: Self.plain(app.version), build: Self.plain(app.build),
            macOS: BugReportApp.macOSVersion, sha256: bundle.sha256, files: bundle.files.map { .init(name: $0.name, bytes: $0.bytes) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // What gives way is the list of files, which `report.json` in the zip has in full, and the
        // last entry says that it did.
        var kept = bundle.files.count
        while true {
            let data = try encoder.encode(meta)
            if data.count <= Self.maxMetaBytes { return data }
            guard kept > 0 else { throw BugReportError.refused("The description is too long to send. Shorten it and send again.") }
            kept /= 2
            let rest = bundle.files.dropFirst(kept)
            meta.files = bundle.files.prefix(kept).map { .init(name: $0.name, bytes: $0.bytes) }
                + [.init(name: "\(rest.count) more files, listed in report.json", bytes: rest.reduce(0) { $0 + $1.bytes })]
        }
    }

    /// A version as the server takes it: one word of at most 32 characters, and never empty.
    static func plain(_ version: String) -> String {
        let kept = version.filter { $0.isASCII && ($0.isLetter || $0.isNumber || ".+_-".contains($0)) }
        return kept.first?.isNumber == true ? String(kept.prefix(32)) : "0"
    }

    private static func body(meta: Data, zip: Data, boundary: String) -> Data {
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"meta\"\r\nContent-Type: application/json\r\n\r\n".utf8))
        body.append(meta)
        body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"bundle\"; filename=\"bundle.zip\"\r\nContent-Type: application/zip\r\n\r\n".utf8))
        body.append(zip)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    // MARK: The answer

    /// Nil unless the answer is the contract's, and about this very report.
    private static func receipt(_ data: Data, for id: UUID) -> BugReportReceipt? {
        struct Stored: Decodable { var id, reference: String; var expires: String? }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), UUID(uuidString: stored.id) == id,
              stored.reference.range(of: "^FD-[0-9A-Z]{4,32}$", options: .regularExpression) != nil else { return nil }
        return BugReportReceipt(reference: stored.reference, expires: stored.expires.flatMap(date))
    }

    /// The contract's `2027-03-15` is a day, so it is read as that day here: as midnight in London
    /// it would show as the day before to anyone west of it.
    private static func date(_ text: String) -> Date? {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        day.isLenient = false
        return day.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func message(_ data: Data) -> String? {
        struct Refusal: Decodable { var error: String }
        let text = (try? JSONDecoder().decode(Refusal.self, from: data))?.error.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text.map { String($0.prefix(500)) } : nil
    }

    /// The person agreed to send this to one place.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
