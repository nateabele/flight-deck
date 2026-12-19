import Foundation

/// Which characters a reader can see. The person agrees to text an agent wrote, and presses keys it
/// wrote, so a character that draws nothing or reorders its neighbours may not pass unseen.
public enum VisibleText {
    /// `line` with each character that draws nothing, or that reorders its neighbours, spelled out.
    public static func spelledOut(_ line: some StringProtocol) -> String {
        var out = String.UnicodeScalarView()
        for (scalar, isHidden) in marked(line) {
            if isHidden {
                out.append(contentsOf: "‹U+\(String(format: "%04X", scalar.value))›".unicodeScalars)
            } else { out.append(scalar) }
        }
        return String(out)
    }

    /// Whether everything in `line` is drawn. A tab is a space.
    public static func isVisible(_ line: some StringProtocol) -> Bool { !marked(line).contains { $0.1 } }

    private static func marked(_ line: some StringProtocol) -> [(Unicode.Scalar, Bool)] {
        let scalars = Array(line.unicodeScalars)
        return scalars.enumerated().map { ($1, isInvisible($1) && !picksAnEmojisLook($0, in: scalars)) }
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        // A tab is a space. A braille cell with no dots and the mark for an attached object are drawn
        // as nothing, though Unicode files both with the symbols.
        if scalar == "\t" { return false }
        if scalar == "\u{2800}" || scalar == "\u{FFFC}" { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .unassigned: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    /// The two variation selectors only pick how the emoji before them is drawn, and hide nothing there.
    /// A digit counts only in a keycap: alone it is an emoji to Unicode and plain text to a reader.
    private static func picksAnEmojisLook(_ at: Int, in scalars: [Unicode.Scalar]) -> Bool {
        guard ["\u{FE0E}", "\u{FE0F}"].contains(scalars[at]), at > 0, scalars[at - 1].properties.isEmoji else { return false }
        return !scalars[at - 1].isASCII || (at + 1 < scalars.count && scalars[at + 1] == "\u{20E3}")
    }
}
