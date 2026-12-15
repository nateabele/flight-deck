import SwiftUI
import UIKit

/// What a `SelectableProseView` draws: the three kinds of text a timeline block holds.
///
/// **Equatable because the coordinator's cache is keyed on it.** SwiftUI asks a representable
/// for its size several times a frame; the comparison here is what lets all but the first of
/// those skip drawing the string again (`SelectableProseView.Coordinator.apply`).
enum SelectableContent: Equatable {
    /// Prose markdown, drawn by `TimelineProseText` in the timeline's sans or a plan's serif.
    case markdown(String, serif: Bool)
    /// Text in one face — a command, its output, a thinking block, a field value. Its links
    /// (`.link` runs, as `TimelineStyle.linkedPlainText` writes them) stay tappable.
    case plain(AttributedString, PlainTextStyle)
    /// A fenced block's contents, coloured by `ClaudeCodeHighlighter`'s engine in the Mac
    /// terminal's palette. The panel behind it is the caller's (`TimelineCodeBlock`).
    case code(String, language: String?)

    var maxLines: Int? {
        if case .plain(_, let style) = self { return style.maxLines }
        return nil
    }

    var lineBreakMode: NSLineBreakMode {
        if case .plain(_, let style) = self { return style.lineBreakMode }
        return .byWordWrapping
    }

    @MainActor
    func attributed() -> NSAttributedString {
        switch self {
        case .markdown(let markdown, let serif):
            return TimelineProseText.attributed(markdown, serif: serif)
        case .plain(let text, let style):
            return SelectableText.plain(text, style: style)
        case .code(let code, let language):
            return SelectableText.code(code, language: language)
        }
    }
}

/// The face of a `.plain` block, named the way the SwiftUI `Text` it replaced named it:
/// `.system(.footnote, design: .monospaced)` is `PlainTextStyle(.footnote, monospaced: true)`.
///
/// **A text style and a scale, never a point size,** so Dynamic Type reaches it exactly as it
/// reached the `Text`: the size is read off `UIFont.preferredFont` when the string is drawn, and
/// the coordinator draws it again when the text size changes.
struct PlainTextStyle: Equatable {
    var textStyle: UIFont.TextStyle
    var weight: UIFont.Weight = .regular
    var monospaced = false
    var italic = false
    var color: UIColor = .label
    /// `nil` draws every line. A number is SwiftUI's `.lineLimit`, ending in an ellipsis.
    var maxLines: Int?
    /// Where the ellipsis goes when `maxLines` cuts. `.byTruncatingMiddle` for a path, whose
    /// useful part is the filename on the end.
    var lineBreakMode: NSLineBreakMode = .byTruncatingTail
    /// A table cell's column alignment; everything else is `.natural`.
    var alignment: NSTextAlignment = .natural

    init(
        _ textStyle: UIFont.TextStyle,
        weight: UIFont.Weight = .regular,
        monospaced: Bool = false,
        italic: Bool = false,
        color: UIColor = .label,
        maxLines: Int? = nil,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail,
        alignment: NSTextAlignment = .natural
    ) {
        self.textStyle = textStyle
        self.weight = weight
        self.monospaced = monospaced
        self.italic = italic
        self.color = color
        self.maxLines = maxLines
        self.lineBreakMode = lineBreakMode
        self.alignment = alignment
    }

    func font(bold: Bool = false, italic extraItalic: Bool = false, code: Bool = false) -> UIFont {
        let size = UIFont.preferredFont(forTextStyle: textStyle).pointSize
        let weight: UIFont.Weight = bold ? .semibold : self.weight
        var font = monospaced || code
            ? UIFont.monospacedSystemFont(ofSize: size, weight: weight)
            : UIFont.systemFont(ofSize: size, weight: weight)
        if italic || extraItalic, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return font
    }
}

/// The attributed strings behind `.plain` and `.code`.
@MainActor
enum SelectableText {

    /// How much of a clamped body is handed to the text view at all.
    ///
    /// **A tool's output can be 64 KB, and six lines of it are shown.** `maxLines` stops the
    /// drawing, not the layout of what is in the storage, so the string is cut first: one line
    /// more than the limit (so the ellipsis still says there is more), each line capped at a
    /// length no phone row can show more of in that many lines.
    static func prefix(_ text: AttributedString, maxLines: Int?) -> AttributedString {
        guard let maxLines else { return text }
        let characters = text.characters
        let lineCap = (maxLines + 1) * 240
        var end = characters.startIndex
        var lines = 0
        var lineLength = 0
        while end < characters.endIndex {
            if characters[end] == "\n" {
                lines += 1
                lineLength = 0
                if lines > maxLines { break }
            } else {
                lineLength += 1
                if lineLength > lineCap { break }
            }
            end = characters.index(after: end)
        }
        guard end < characters.endIndex else { return text }
        return AttributedString(text[characters.startIndex..<end])
    }

    static func plain(_ text: AttributedString, style: PlainTextStyle) -> NSAttributedString {
        let text = prefix(text, maxLines: style.maxLines)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = style.alignment
        let output = NSMutableAttributedString()
        for run in text.runs {
            // Inline markdown, where the text carries it (a table cell's bold, italic and
            // `code`); plain machine text has none and draws in the style's face throughout.
            let inline = run.inlinePresentationIntent ?? []
            let isCode = inline.contains(.code)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: style.font(bold: inline.contains(.stronglyEmphasized),
                                  italic: inline.contains(.emphasized), code: isCode),
                .foregroundColor: isCode ? UIColor(TimelineMarkdown.codeTint) : style.color,
                .paragraphStyle: paragraph,
            ]
            if isCode { attributes[.backgroundColor] = UIColor(TimelineMarkdown.codeWash) }
            if let color = run.uiKit.foregroundColor { attributes[.foregroundColor] = color }
            if inline.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let url = run.link {
                attributes[.link] = url
                attributes[.foregroundColor] = UIColor.tintColor
            }
            output.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        return output
    }

    /// `TimelineMarkdown.theme`'s `codeBlock`: monospaced at 0.86 of the body size, a 0.15
    /// line gap, coloured run by run as `ClaudeCodeHighlighter.highlightCode` colours it.
    static func code(_ code: String, language: String?) -> NSAttributedString {
        let size = UIFont.preferredFont(forTextStyle: .body).pointSize * 0.86
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = size * 0.15
        let regular = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)

        guard let runs = ClaudeCodeHighlightEngine.shared.runs(for: code, language: language) else {
            // Unlabelled, or a language the engine does not know: the terminal's `permission`
            // colour, whole, as `highlightCode` draws it.
            return NSAttributedString(string: code, attributes: [
                .font: regular, .foregroundColor: UIColor(TerminalPalette.permission), .paragraphStyle: paragraph,
            ])
        }
        let output = NSMutableAttributedString()
        for run in runs {
            var color = run.paletteIndex.map { UIColor(TerminalPalette.ansi($0)) } ?? UIColor(TerminalPalette.foreground)
            if run.faint { color = color.withAlphaComponent(0.5) }
            var font = run.bold ? UIFont.monospacedSystemFont(ofSize: size, weight: .semibold) : regular
            if run.italic, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) {
                font = UIFont(descriptor: descriptor, size: size)
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
            ]
            if run.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            output.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return output
    }
}
