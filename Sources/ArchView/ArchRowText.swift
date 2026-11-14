import FleetKit
import SwiftUI

/// The name or signature of one row as styled text (spec §3): a move's old side struck through and
/// grey, a changed type's Old struck and New orange, a function's signature with its parameter
/// changes folded in (added green, removed red and struck, modified orange), a removed entry red
/// and struck, and the filter's matches highlighted. A name wraps at `/` and `.` before it wraps
/// mid-word: a zero-width space follows each of them (and `(` and `, `), so the text a person selects is never
/// altered where it is drawn but the line breaker has somewhere to break.
enum ArchRowText {
    /// One styled run of the row, before highlighting.
    struct Piece: Equatable {
        enum Tone: Equatable { case plain, old, added, removed, changed, arrow }
        var text: String
        var tone: Tone = .plain
    }

    /// The runs of `e`'s name or signature.
    static func pieces(_ e: ArchOutline.Entry) -> [Piece] {
        if let signature = e.signature {
            var out = signature.segments.map { segment -> Piece in
                switch segment {
                case .text(let s): Piece(text: s)
                case .param(let s, let mark): Piece(text: s, tone: mark == .added ? .added : mark == .removed ? .removed : .changed)
                }
            }
            if let change = signature.returnChange {
                out.append(Piece(text: " \u{2192} ", tone: .arrow))
                if !change.old.isEmpty {
                    out.append(Piece(text: change.old, tone: .old))
                    out.append(Piece(text: " "))
                }
                out.append(Piece(text: change.new, tone: .changed))
            }
            return out
        }
        if let move = e.move, !move.old.isEmpty {
            return [Piece(text: move.old, tone: .old), Piece(text: " \u{2192} ", tone: .arrow), Piece(text: move.new)]
        }
        if let change = e.typeChange {
            return [Piece(text: change.prefix), Piece(text: change.old, tone: .old), Piece(text: " \u{2192} ", tone: .arrow),
                    Piece(text: change.new, tone: .changed)]
        }
        return [Piece(text: e.text)]
    }

    /// The comment as shown: the entry's, then its `returns:` line's.
    static func comment(_ e: ArchOutline.Entry) -> String? {
        let parts = [e.comment, e.returnChange?.comment].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{2014} ")
    }

    /// `text` with a break opportunity after every `/`, `.` and `(`, and after a `, ` (so a narrow
    /// line breaks between parameters, never before the comma).
    static func breakable(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        var previous: Character?
        for ch in text {
            out.append(ch)
            if ch == "/" || ch == "." || ch == "(" || (ch == " " && previous == ",") { out.append("\u{200B}") }
            previous = ch
        }
        return out
    }

    /// The row's name or signature, styled. `dim` greys it (context rows, ancestors of matches).
    static func attributed(_ e: ArchOutline.Entry, query: String, dim: Bool) -> AttributedString {
        var out = AttributedString()
        let removed = e.mark == .removed
        for piece in pieces(e) {
            for (chunk, hit) in chunks(piece.text, query: query) {
                var run = AttributedString(breakable(chunk))
                switch piece.tone {
                case .plain:
                    if removed { run.foregroundColor = ArchPalette.removed; run.strikethroughStyle = .single }
                    else if dim { run.foregroundColor = .secondary }
                case .old:
                    run.foregroundColor = Color.secondary.opacity(0.7); run.strikethroughStyle = .single
                case .arrow:
                    run.foregroundColor = Color.secondary.opacity(0.7)
                case .added: run.foregroundColor = ArchPalette.added
                case .removed: run.foregroundColor = ArchPalette.removed; run.strikethroughStyle = .single
                case .changed: run.foregroundColor = ArchPalette.modified
                }
                if hit { run.backgroundColor = Color.yellow.opacity(0.4) }
                out.append(run)
            }
        }
        return out
    }

    /// The comment, italic and secondary, with the filter's matches highlighted.
    static func attributedComment(_ text: String, query: String) -> AttributedString {
        var out = AttributedString()
        for (chunk, hit) in chunks(text, query: query) {
            var run = AttributedString(breakable(chunk))
            if hit { run.backgroundColor = Color.yellow.opacity(0.4) }
            out.append(run)
        }
        return out
    }

    /// `text` cut at the query's matches: each piece, and whether it is a match.
    static func chunks(_ text: String, query: String) -> [(String, Bool)] {
        let hits = ArchOutline.ranges(of: query, in: text)
        guard !hits.isEmpty else { return [(text, false)] }
        var out: [(String, Bool)] = []
        var at = text.startIndex
        for hit in hits {
            if at < hit.lowerBound { out.append((String(text[at..<hit.lowerBound]), false)) }
            out.append((String(text[hit]), true))
            at = hit.upperBound
        }
        if at < text.endIndex { out.append((String(text[at...]), false)) }
        return out
    }
}
