import Foundation
import WebKit

final class CanvasResourceHandler: NSObject, WKURLSchemeHandler {
    static let names: Set<String> = ["index.html", "preview.html", "shell.js", "preview.js", "canvas.css", "kit.css", "kit-catalog.json", "kit-manifest.json", "macOS-15-v2.json", "macOS-26-v2.json", "NOTICES.txt"]
    let root: URL
    let hashes: [String: String]
    init(root: URL) throws {
        self.root = root
        let data = try Data(contentsOf: root.appendingPathComponent("manifest.json"))
        struct Manifest: Decodable { let version: Int; let files: [String: String] }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.version == 1, Set(manifest.files.keys) == Self.names,
              manifest.files.values.allSatisfy(CanvasBlobStore.validHash) else { throw CanvasStorageError.invalid("Canvas asset manifest") }
        hashes = manifest.files
    }
    func resource(_ url: URL) throws -> (Data, String) {
        guard url.scheme == "canvas", url.host == "app", url.port == nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              Self.names.contains(String(url.path.dropFirst())), url.path == "/" + String(url.path.dropFirst()) else { throw CanvasStorageError.authority }
        let name = String(url.path.dropFirst()), file = root.appendingPathComponent(String(url.path.dropFirst()))
        guard !(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink ?? false) else { throw CanvasStorageError.authority }
        let bytes = try Data(contentsOf: file)
        guard CanvasBlobStore.hash(bytes) == hashes[name] else { throw CanvasStorageError.invalid("Canvas asset hash") }
        let type: String
        switch file.pathExtension { case "html": type = "text/html"; case "js": type = "text/javascript"; case "css": type = "text/css"; default: type = "text/plain" }
        return (bytes, type)
    }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        do {
            guard let url = urlSchemeTask.request.url else { throw CanvasStorageError.authority }
            let (bytes, mime) = try resource(url)
            urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: bytes.count, textEncodingName: "utf-8"))
            urlSchemeTask.didReceive(bytes); urlSchemeTask.didFinish()
        } catch { urlSchemeTask.didFailWithError(error) }
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
