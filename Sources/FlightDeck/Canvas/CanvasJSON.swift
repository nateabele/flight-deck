import Foundation
import CryptoKit

// Object pairs must never enter a Swift keyed dictionary: String equality normalizes Unicode.
indirect enum CanvasJSON {
    case null, bool(Bool), number(Double), string(String), array([CanvasJSON]), object([(String, CanvasJSON)])
    static func parse(_ bytes: Data, maxBytes: Int = 16 * 1024 * 1024) throws -> CanvasJSON {
        guard bytes.count <= maxBytes, String(data: bytes, encoding: .utf8) != nil else { throw CanvasStorageError.invalid("JSON size/encoding") }
        var parser = Parser(bytes: Array(bytes)); let value = try parser.value(0); parser.space()
        guard parser.i == parser.bytes.count else { throw CanvasStorageError.invalid("trailing JSON") }; return value
    }
    subscript(_ key: String) -> CanvasJSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.first { Array($0.0.utf16) == Array(key.utf16) }?.1
    }
    var text: String? { if case .string(let v) = self { return v }; return nil }
    var list: [CanvasJSON]? { if case .array(let v) = self { return v }; return nil }
    var integer: Int64? { if case .number(let v) = self, v >= 0, v <= 9007199254740991, v.rounded() == v { return Int64(v) }; return nil }
    var isNull: Bool { if case .null = self { return true }; return false }
    var canonical: String {
        switch self {
        case .null: return "n"
        case .bool(let b): return b ? "t" : "f"
        case .number(let d): return "d" + String(format: "%016llx", (d == 0 ? 0.0 : d).bitPattern)
        case .string(let s): return "s\(s.utf16.count):" + s.utf16.map { String(format: "%04x", $0) }.joined()
        case .array(let a): return "a\(a.count):" + a.map(\.canonical).joined()
        case .object(let p): return "o\(p.count):" + p.sorted { Array($0.0.utf16).lexicographicallyPrecedes(Array($1.0.utf16)) }.map { CanvasJSON.string($0.0).canonical + $0.1.canonical }.joined()
        }
    }
    var hash: String { CanvasBlobStore.hash(Data(canonical.utf8)) }
    var data: Data { Data(json.utf8) }
    var json: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let d): return String(d == 0 ? 0.0 : d)
        case .string(let s):
            // Base64 may consist almost entirely of '/'. Escaping each slash would double
            // a bounded 16MiB blob reply past the bridge's 24MiB frame budget.
            let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
            return String(data: try! encoder.encode(s), encoding: .utf8)!
        case .array(let a): return "[" + a.map(\.json).joined(separator: ",") + "]"
        case .object(let p): return "{" + p.map { CanvasJSON.string($0.0).json + ":" + $0.1.json }.joined(separator: ",") + "}"
        }
    }
    private struct Parser {
        let bytes: [UInt8]; var i = 0; var count = 0
        mutating func space() { while i < bytes.count && [9,10,13,32].contains(bytes[i]) { i += 1 } }
        mutating func take(_ b: UInt8) -> Bool { space(); if i < bytes.count && bytes[i] == b { i += 1; return true }; return false }
        mutating func string() throws -> String {
            space(); let start = i; guard i < bytes.count, bytes[i] == 34 else { throw CanvasStorageError.invalid("string") }; i += 1
            while i < bytes.count {
                let b = bytes[i]; i += 1
                if b == 34 { return try JSONDecoder().decode(String.self, from: Data(bytes[start..<i])) }
                if b == 92 { guard i < bytes.count else { break }; i += 1 }
                else if b < 32 { break }
            }
            throw CanvasStorageError.invalid("unterminated string")
        }
        mutating func value(_ depth: Int) throws -> CanvasJSON {
            count += 1; guard depth <= 64, count <= 200000 else { throw CanvasStorageError.invalid("JSON complexity") }; space()
            guard i < bytes.count else { throw CanvasStorageError.invalid("JSON EOF") }
            if bytes[i] == 34 { return .string(try string()) }
            if take(123) {
                var pairs: [(String, CanvasJSON)] = []; var seen = Set<[UInt16]>()
                if take(125) { return .object(pairs) }
                repeat { let key = try string(); guard seen.insert(Array(key.utf16)).inserted, take(58) else { throw CanvasStorageError.invalid("duplicate key/colon") }; pairs.append((key, try value(depth + 1))) } while take(44)
                guard take(125) else { throw CanvasStorageError.invalid("object") }; return .object(pairs)
            }
            if take(91) {
                var a: [CanvasJSON] = []; if take(93) { return .array(a) }
                repeat { a.append(try value(depth + 1)) } while take(44)
                guard take(93) else { throw CanvasStorageError.invalid("array") }; return .array(a)
            }
            let start = i
            while i < bytes.count && ![9,10,13,32,44,93,125].contains(bytes[i]) { i += 1 }
            let token = String(decoding: bytes[start..<i], as: UTF8.self)
            switch token { case "null": return .null; case "true": return .bool(true); case "false": return .bool(false); default: break }
            guard token.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil, let n = Double(token), n.isFinite else { throw CanvasStorageError.invalid("number/token") }
            return .number(n)
        }
    }
}
