import Foundation

/// A shell command as the person who approves it must read it: all of it, with each character that a screen
/// hides, or that moves the ones around it, written out. One text stands for one command only, so that no
/// command can pass for another.
public enum VisibleCommand {
    public struct Piece: Equatable, Sendable {
        public var text: String
        /// A mark that stands for a character, and not the command's own text.
        public var isNamed: Bool
        public init(_ text: String, isNamed: Bool = false) { self.text = text; self.isNamed = isNamed }
    }

    /// A line break is a mark and the break itself, so that a command of several lines is read as such.
    public static func pieces(of command: String) -> [Piece] {
        let scalars = Array(command.unicodeScalars)
        var pieces: [Piece] = []
        var plain = String.UnicodeScalarView(), marks = ""
        func flush() {
            if !plain.isEmpty { pieces.append(Piece(String(plain))); plain = .init() }
            if !marks.isEmpty { pieces.append(Piece(marks, isNamed: true)); marks = "" }
        }
        for (i, scalar) in scalars.enumerated() {
            if let mark = mark(for: scalar, at: i, in: scalars) {
                if marks.isEmpty { flush() }
                marks += mark
                if scalar == "\n" { flush(); plain.append("\n") }
            } else {
                if !marks.isEmpty { flush() }
                plain.append(scalar)
            }
        }
        flush()
        return pieces
    }

    public static func text(of command: String) -> String { pieces(of: command).map(\.text).joined() }

    private static let space: Unicode.Scalar = "·", lineBreak: Unicode.Scalar = "↵", opening: Unicode.Scalar = "⟨", closing: Unicode.Scalar = "⟩"

    private static func mark(for scalar: Unicode.Scalar, at i: Int, in all: [Unicode.Scalar]) -> String? {
        switch scalar {
        case "\n": return String(lineBreak)
        case "\t": return "\(opening)tab\(closing)"
        case " ":
            // One between two words shows by itself. More of them can push the rest out of sight.
            func isBlank(_ j: Int) -> Bool { !all.indices.contains(j) || all[j] == " " || all[j] == "\n" }
            return isBlank(i - 1) || isBlank(i + 1) ? String(space) : nil
        case space, lineBreak, opening, closing: return named(scalar)
        default: return scalar.isASCII && scalar.value > 0x20 && scalar.value < 0x7F ? nil : isDeceptive(scalar) ? named(scalar) : nil
        }
    }

    /// Unicode has no names for these. The others show their number.
    private static let controls: [UInt32: String] = [
        0x00: "null", 0x07: "bell", 0x08: "backspace", 0x0B: "line tabulation", 0x0C: "form feed", 0x0D: "carriage return",
        0x1B: "escape", 0x7F: "delete", 0x85: "next line",
    ]

    private static func named(_ scalar: Unicode.Scalar) -> String {
        let name = controls[scalar.value] ?? scalar.properties.name
        return "\(opening)U+\(String(format: "%04X", scalar.value))\(name.map { " " + $0.lowercased() } ?? "")\(closing)"
    }

    /// Draws nothing, draws on its neighbour, or is drawn out of order.
    private static func isDeceptive(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}" { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator, .spaceSeparator,
             .nonspacingMark, .enclosingMark: return true
        default: return isRightToLeft(scalar.value)
        }
    }

    /// The blocks of the scripts that are written from right to left: their letters turn round what is
    /// between them, also without a mark.
    private static func isRightToLeft(_ value: UInt32) -> Bool {
        switch value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}
