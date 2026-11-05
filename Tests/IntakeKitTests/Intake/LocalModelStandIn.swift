import Darwin
import Foundation

/// A loopback port nothing listens on: bound, then closed without ever listening. A stopped
/// listener is no such port: under heavy load (measured, load average over 200) a listener closed
/// while its thread is blocked in `accept` went on answering. For "the model is down" tests.
func closedLoopbackPort() -> UInt16 {
    let sock = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(sock) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
    return UInt16(bigEndian: addr.sin_port)
}

/// Stream I's stand-in for the user's local model (Ollama behind Headroom): an OpenAI-compatible
/// server on a random loopback port. It records every request it gets (method, path, headers,
/// body) and answers `POST …/chat/completions` with a streamed SSE reply in two chunks a little
/// apart, anything else with a small JSON body, so a request that should never have arrived is
/// seen. Shared by the integration tests of each runtime (sandbox, micro-VM, Docker).
final class LocalModelStandIn: @unchecked Sendable {
    struct Request: Sendable { let method: String; let path: String; let head: String; let body: String }

    let port: UInt16
    /// Split across the two SSE chunks, so a client that prints it whole read the whole stream.
    let answer: String
    private let fd: Int32
    private let lock = NSLock()
    private var seen: [Request] = []
    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return seen }
    var baseURL: String { "http://localhost:\(port)/v1" }

    init?(answer: String = "LOCAL-MODEL-ANSWER-\(UUID().uuidString.prefix(6))") {
        self.answer = answer
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 32) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(sock, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            let n = read(c, &buffer, buffer.count)
            if n <= 0 { return }
            data.append(contentsOf: buffer[0..<n])
            headEnd = data.range(of: Data("\r\n\r\n".utf8))
        }
        let head = String(decoding: data[..<headEnd!.lowerBound], as: UTF8.self)
        let length = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        var body = Data(data[headEnd!.upperBound...])
        while body.count < length {
            let n = read(c, &buffer, buffer.count)
            if n <= 0 { break }
            body.append(contentsOf: buffer[0..<n])
        }
        let words = head.split(separator: " ", maxSplits: 2)
        let request = Request(method: words.first.map(String.init) ?? "", path: words.count > 1 ? String(words[1]) : "",
                              head: head, body: String(decoding: body, as: UTF8.self))
        lock.lock(); seen.append(request); lock.unlock()
        func put(_ s: String) { _ = s.withCString { write(c, $0, strlen($0)) } }
        guard request.method == "POST", request.path.hasSuffix("/chat/completions") else {
            put("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 30\r\nConnection: close\r\n\r\n{\"reached\":\"local-model-1234\"}")
            return
        }
        put("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
        let half = answer.index(answer.startIndex, offsetBy: answer.count / 2)
        let chunks = [
            #"{"id":"c1","object":"chat.completion.chunk","created":1,"model":"llama3.2:latest","choices":[{"index":0,"delta":{"role":"assistant","content":"\#(answer[..<half])"},"finish_reason":null}]}"#,
            #"{"id":"c1","object":"chat.completion.chunk","created":1,"model":"llama3.2:latest","choices":[{"index":0,"delta":{"content":"\#(answer[half...])"},"finish_reason":null}]}"#,
            #"{"id":"c1","object":"chat.completion.chunk","created":1,"model":"llama3.2:latest","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}"#,
        ]
        for (i, chunk) in chunks.enumerated() {
            let event = "data: \(chunk)\n\n"
            put(String(event.utf8.count, radix: 16) + "\r\n" + event + "\r\n")
            if i == 0 { usleep(300_000) }
        }
        let done = "data: [DONE]\n\n"
        put(String(done.utf8.count, radix: 16) + "\r\n" + done + "\r\n0\r\n\r\n")
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
