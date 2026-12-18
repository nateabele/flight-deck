import Foundation
import IntakeKit

/// The tower's second model: an OpenAI-compatible server on this Mac (Ollama, LM Studio, llama.cpp).
/// The address has already passed `AgentLocalUpstream.parse`, so it is loopback only, and the one
/// path used is `POST <base>/chat/completions`.
struct LocalTowerModel: TowerModel {
    let endpoint: AgentLocalUpstream
    let model: String
    let session: URLSession

    init(endpoint: AgentLocalUpstream, model: String, session: URLSession = .shared) {
        self.endpoint = endpoint; self.model = model; self.session = session
    }

    func complete(system: String, user: String, schema: String) async throws -> Data {
        guard let url = URL(string: "\(endpoint.tls ? "https" : "http")://\(endpoint.hostHeader)\(endpoint.basePath)/chat/completions") else {
            throw TowerModelError.failed("the local model's address is not a URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // `json_object`, not a strict `json_schema`: servers differ on which schema keywords strict
        // mode accepts and reject the whole call over one, while json_object only asks for valid
        // JSON. The schema therefore travels as text in the system message instead.
        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "system", "content": system + "\n\nReply with one JSON object matching this JSON Schema, and nothing else:\n" + schema],
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw TowerModelError.failed("the local model answered HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first,
              let content = (choice["message"] as? [String: Any])?["content"] as? String else {
            throw TowerModelError.failed("the local model's reply had no message")
        }
        let reply = Data(content.utf8)
        guard (try? JSONSerialization.jsonObject(with: reply)) != nil else {
            throw TowerModelError.failed("the local model's answer was not JSON")
        }
        return reply
    }
}
