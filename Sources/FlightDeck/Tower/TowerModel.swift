import Foundation

/// One call to the model behind the control tower: a system prompt, the spoken request with the
/// fleet's context, and the schema the answer must fit.
protocol TowerModel: Sendable {
    /// Returns the model's JSON object as bytes. Throws on error or bad output.
    func complete(system: String, user: String, schema: String) async throws -> Data
}

enum TowerModelError: Error, Equatable {
    case timedOut
    /// A short reason with no model text, no stderr and no request text: errors get logged.
    case failed(String)
    /// Both models failed, so there is nothing to act on.
    case unavailable
}
