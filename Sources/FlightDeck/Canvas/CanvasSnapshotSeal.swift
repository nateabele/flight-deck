import CryptoKit
import Foundation
import Security

// A snapshot is a starting state for recovery only if native can say it was written by an engine holding the lease.
// The engine cannot prove that to itself: the journal digest and state hash it checks are properties of the bytes, and
// anyone able to write the database could write matching ones. So when an authorized, leased append carries a snapshot
// reference, native computes an HMAC-SHA256 over what the engine claimed, with a key that never leaves this process's
// user account, and stores it beside the snapshot row. On load native recomputes it and tells the engine whether it held.
//
// Native does not decode the document here, or anywhere: the seal covers the reference's fields, and the snapshot's own
// bytes are tied to it by `hash` (the blob store already refuses bytes that do not hash to their name).

/// What a seal covers. Everything the engine will rely on when it starts from the snapshot: whose it is, where in the
/// journal it stands (`throughSeq`, `journalDigest`), which exact bytes (`snapshotHash`), and under which engine.
struct CanvasSnapshotSeal: Encodable, Equatable {
    /// Domain separation, so a record signed for another purpose with a copied key can never verify as a snapshot seal.
    let purpose = "flightdeck.canvas.snapshot-seal.v1"
    let canvasId: String
    let sessionId: String
    let throughSeq: Int64
    let snapshotHash: String
    let engineVersion: String
    let schemaVersion: Int
    let journalDigest: String
    private enum CodingKeys: String, CodingKey { case purpose, canvasId, sessionId, throughSeq, snapshotHash, engineVersion, schemaVersion, journalDigest }
    init(canvasId: String, sessionId: String, throughSeq: Int64, ref: CanvasSnapshotRef, journalDigest: String) {
        self.canvasId = canvasId; self.sessionId = sessionId; self.throughSeq = throughSeq
        snapshotHash = ref.hash; engineVersion = ref.engineVersion; schemaVersion = ref.schemaVersion; self.journalDigest = journalDigest
    }
}

/// Seals and verifies snapshots with a per-install key kept in its own file, never the export record's key.
struct CanvasSnapshotSealer {
    let keyURL: URL
    private func key() throws -> SymmetricKey {
        if let existing = try? Data(contentsOf: keyURL), existing.count == 32 { return SymmetricKey(data: existing) }
        try FileManager.default.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var bytes = Data(count: 32)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { throw CanvasStorageError.invalid("seal key") }
        try bytes.write(to: keyURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        return SymmetricKey(data: bytes)
    }
    private func body(_ seal: CanvasSnapshotSeal) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(seal)
    }
    /// The hex HMAC for `seal`. Throws only if there is no key to be had.
    func mac(_ seal: CanvasSnapshotSeal) throws -> String {
        HMAC<SHA256>.authenticationCode(for: try body(seal), using: try key()).map { String(format: "%02x", $0) }.joined()
    }
    /// Whether `stored` is exactly the seal for `seal`. A missing, malformed or wrong value, or an unreadable key, is simply false.
    /// The comparison is constant-time (CryptoKit's `isValidAuthenticationCode`).
    func verifies(_ stored: String?, for seal: CanvasSnapshotSeal) -> Bool {
        guard let stored, stored.utf8.count == 64, CanvasBlobStore.validHash(stored), let key = try? key(), let data = try? body(seal) else { return false }
        var tag = Data(); var index = stored.startIndex
        while index < stored.endIndex { let next = stored.index(index, offsetBy: 2); guard let byte = UInt8(stored[index..<next], radix: 16) else { return false }; tag.append(byte); index = next }
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: data, using: key)
    }
}
