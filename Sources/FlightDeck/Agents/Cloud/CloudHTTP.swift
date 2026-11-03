import Foundation

/// The transport the cloud catalogs read through: one authenticated GET, so tests can answer
/// without a network.
protocol CloudHTTP: Sendable {
    /// The body and the HTTP status. Transport failures throw.
    func get(_ url: URL, headers: [String: String]) async throws -> (Data, Int)
}

/// The real transport: an ephemeral `URLSession`, so nothing a cloud API sets is persisted.
struct URLSessionCloudHTTP: CloudHTTP {
    var timeout: TimeInterval = 30

    func get(_ url: URL, headers: [String: String]) async throws -> (Data, Int) {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
