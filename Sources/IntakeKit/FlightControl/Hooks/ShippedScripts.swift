import CryptoKit
import Foundation

/// How to recognize a script that Flight Deck wrote, in this version or an earlier one, from a copy that
/// the user has edited since. Only the first may be replaced by a newer one.
public struct ShippedScripts: Equatable, Sendable {
    /// SHA-256 of each text, with what varies in a dispatcher replaced.
    var guards: Set<String>
    var runners: Set<String>
    var dispatchers: Set<String>

    /// **Never take one out.** When a script's text changes, add its new digest, here and in
    /// `ShippedScriptsTests`, which fails until then and says what it is.
    public static let all = ShippedScripts(
        guards: ["53c2b8efef888ef6df42194d01bddfb9a423b72c37b48e62e9bd2872c87e51d4"],
        // Each is pre-commit and pre-push; the first pair knew itself only by its second line.
        runners: [
            "db8b3508efef6daf1f6dae6ccd07d7b898453f75b207af7d00ed8cfcc30c8f8b", "55f2a821e936139a6baca8a297a1aec994233934ac748454f3f714ab6fb935b9",
            "ad4ef43630218d2d731e2cd2a0ad4fec74c302a888c12519af31506b43225c0a", "8c9d86debfda8572338df2f21b5d9c0286d838811643dce98da7122f528248b3",
        ],
        dispatchers: [
            "3d9d47178c84e71e66a2314ad0873e4a165cb76287d59bc79259e923c311c14d", // any hook but these two
            "e2207fe8e1d48e8957f9f036c0f0b080c9f29c29887648e8141b5def4b68c3e8", // pre-commit
            "094af163bb2eb24838176cf8f69805439d9af4e24d1f3682e436a1e7582dbda8", // post-checkout to a relative folder
            // The same three, with a mark in the code.
            "8d2ffd9e1668cba9a71d6195b53cbbda52a285661bd9a6ee24fab8e8f273ee87",
            "2b0bf49ffc036aeb95b1b8411d4ecfd98d3548644cf898804b748e804ca4aed5",
            "11699750c1d8712e4075c75158e84992f617a3f5a427e8802232bbf738888c37",
        ])

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// The same for every hook and folder. nil when it is not a dispatcher's text.
    static func dispatcherDigest(_ data: Data, hook: String) -> String? {
        guard HookScripts.isDispatcher(data), HookScripts.target(of: data, hook: hook) != nil else { return nil }
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            if i == 1 { lines[i] = line.replacingOccurrences(of: "passes \(hook) to", with: "passes @HOOK@ to") }
            else if line.hasPrefix("hook='") { lines[i] = "hook=@TARGET@" }
        }
        return digest(Data(lines.joined(separator: "\n").utf8))
    }

    func isGuard(_ data: Data) -> Bool { guards.contains(Self.digest(data)) }
    func isRunner(_ data: Data) -> Bool { runners.contains(Self.digest(data)) }
    func isDispatcher(_ data: Data, hook: String) -> Bool { Self.dispatcherDigest(data, hook: hook).map(dispatchers.contains) ?? false }
}
