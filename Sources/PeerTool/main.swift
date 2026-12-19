import Darwin
import Dispatch
import Foundation

signal(SIGPIPE, SIG_IGN)
let parent = getppid()
var arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.first == "serve" else {
    FileHandle.standardError.write(Data("flightdeck-peer is managed by Flight Deck; use flightdeck peer --help\n".utf8)); exit(2)
}
arguments.removeFirst()
var values: [String: String] = [:], configs: [String] = []
while !arguments.isEmpty {
    let key = arguments.removeFirst()
    guard key.hasPrefix("--"), !arguments.isEmpty else { exit(2) }
    let value = arguments.removeFirst()
    if key == "--config" { configs.append(value) } else { values[key] = value }
}
func output(_ value: [String: Any]) {
    do { try FileHandle.standardOutput.write(contentsOf: PeerJSON.line(value)) }
    catch { exit(1) }
}
do {
    guard let session = values["--session"], let state = values["--state-dir"] else { exit(2) }
    let endpoint = try PeerEndpoint(sessionID: session, name: values["--name"] ?? "Flight Deck",
        agent: values["--agent"] ?? "codex", mode: values["--mode"] ?? "prompting", configs: configs,
        socketDirectory: values["--socket-dir"] ?? "/tmp/cc-socks", stateDirectory: state,
        advertised: values["--advertise"] != "false")
    endpoint.emit = output
    output(["type": "ready", "pid": getpid(), "socket": endpoint.socket.path, "sessionId": endpoint.sessionID])
    var decoder = PeerFrameDecoder()
    let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
    input.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 16384)
        let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
        if count <= 0 { input.cancel(); endpoint.stop { exit(0) }; return }
        do {
            for request in try decoder.push(Data(buffer.prefix(count))) {
                guard let id = request["id"], let method = request["method"] as? String else { continue }
                endpoint.request(method, request["params"] as? [String: Any] ?? [:]) { result in
                    switch result {
                    case .success(let value): output(["id": id, "result": value])
                    case .failure(let error):
                        var reply: [String: Any] = ["id": id, "error": String(describing: error)]
                        if case PeerFailure.unknown(let why, let once) = error { reply["unknown"] = why; reply["once"] = once }
                        if case PeerFailure.denied = error { reply["denied"] = true }
                        output(reply)
                    }
                }
            }
        } catch { input.cancel(); endpoint.stop { exit(1) } }
    }
    input.resume()
    var signals: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { endpoint.stop { exit(0) } }
        source.resume(); signals.append(source)
    }
    // Not the pipe alone: whatever the app starts can inherit the pipe and keep it open long after
    // the app. A helper without its app confirms messages that nobody hands on.
    let app = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    app.setEventHandler { input.cancel(); endpoint.stop { exit(0) } }
    app.resume()
    if parent == 1 || getppid() != parent { input.cancel(); endpoint.stop { exit(0) } }
    withExtendedLifetime((endpoint, input, signals, app)) { dispatchMain() }
} catch {
    // The app logs this: its own view of the exit is only a status.
    output(["type": "failed", "message": "\(error)"])
    FileHandle.standardError.write(Data("flightdeck-peer: \(error)\n".utf8)); exit(1)
}
