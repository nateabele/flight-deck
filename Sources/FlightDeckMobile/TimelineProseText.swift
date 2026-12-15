import SwiftUI
import UIKit

/// `TimelineMarkdown.theme`, rebuilt as an `NSAttributedString`.
///
/// **This is a second renderer for one design, which is a thing worth being uneasy about.** It
/// exists because a `UITextView` is the only view on this platform that can hand a custom edit
/// menu the range it was raised on, and a `UITextView` draws attributed text — so selectable
/// prose and MarkdownUI prose cannot be the same code. What keeps the two from drifting is that
/// they are drawn from the same numbers: every size here is the `em` multiplier the theme uses,
/// named after the style it came from, and a change to one is a change to the other.
///
/// **Lists and quotes are drawn here too**, since a long press selects text in every block of
/// the timeline: a list as hanging-indented paragraphs behind their bullet or number, a quote in
/// the secondary colour (its rule is drawn beside the text view, by `TimelineSegmentView`).
/// **What it does not handle** is fenced blocks and tables, which the segmenter never sends it:
/// a fence is its own `.code` block, and an attributed run cannot be a table.
@MainActor
enum TimelineProseText {

    /// Multipliers lifted from `TimelineMarkdown.theme`, so the two renderers scale together.
    private enum Em {
        static let code: CGFloat = 0.92
        static let lineSpacing: CGFloat = 0.12
        static let paragraphSpacing: CGFloat = 0.7
        /// A plan's, set for reading in the serif: about a 1.4 line pitch and a wider gap
        /// between paragraphs. Timeline prose keeps the numbers above.
        static let planLineSpacing: CGFloat = 0.45
        static let planParagraphSpacing: CGFloat = 0.8
        static let headingSpacingBefore: CGFloat = 0.8
        static let headingSpacingAfter: CGFloat = 0.25
        /// The theme's `listItem` top margin, the gap between two items.
        static let itemGap: CGFloat = 0.15
        static let planItemGap: CGFloat = 0.3
        /// How far a nested list steps in, and how much room a marker gets before its text.
        static let listIndent: CGFloat = 1.2
        static let listMarker: CGFloat = 1.5
        /// `.heading1` … `.heading6`, flattened exactly as the theme flattens them: below h3 a
        /// heading carries weight only, because a heading smaller than its own paragraph reads
        /// as a caption.
        static func heading(_ level: Int) -> CGFloat {
            switch level {
            case 1: return 1.28
            case 2: return 1.14
            default: return 1.0
            }
        }
    }

    /// Prose markdown as attributed text, sized off `base` so Dynamic Type reaches every run.
    ///
    /// **Parsed with `.full`, and the parse is the part that does the work.** The `em` sizing
    /// and the flattened headings are this file's; knowing that a line is a heading at all is
    /// `AttributedString`'s, which reports block structure as `presentationIntent` runs when
    /// asked for the full syntax. The theme's own doc comment notes that `.inlineOnly` leaves
    /// `# Heading` as a literal — that is the parse this one is not.
    ///
    /// A body that will not parse comes back as itself, unstyled. That is the same answer the
    /// row gave before any of this existed, and it is the right one: prose that cannot be
    /// interpreted is still prose, and refusing to draw it would lose the message.
    static func attributed(
        _ markdown: String,
        base: UIFont = .preferredFont(forTextStyle: .body),
        color: UIColor = .label,
        serif: Bool = false
    ) -> NSAttributedString {
        let parsed: AttributedString
        do {
            parsed = try AttributedString(
                markdown: markdown,
                options: .init(
                    allowsExtendedAttributes: true,
                    interpretedSyntax: .full,
                    failurePolicy: .returnPartiallyParsedIfPossible
                )
            )
        } catch {
            return NSAttributedString(string: markdown, attributes: [.font: base, .foregroundColor: color])
        }

        let output = NSMutableAttributedString()
        var previousBlock: Int?
        var previousItem: Int?
        var blockOpensItem = false

        for run in parsed.runs {
            let intents = run.presentationIntent?.components ?? []
            let heading = intents.compactMap { component -> Int? in
                if case .header(let level) = component.kind { return level }
                return nil
            }.first
            // A block's identity, so a paragraph break is inserted between two blocks and never
            // inside one. `AttributedString` numbers them for exactly this.
            let block = intents.first?.identity
            let list = ListPosition(intents)
            let quoted = intents.contains { $0.kind == .blockQuote }
            let inCodeBlock = intents.contains { if case .codeBlock = $0.kind { return true }; return false }

            if let block, block != previousBlock, output.length > 0 {
                output.append(NSAttributedString(string: "\n"))
            }

            let size = base.pointSize * Em.heading(heading ?? 0)
            let inline = run.inlinePresentationIntent ?? []
            let isCode = inline.contains(.code) || inCodeBlock
            let font = font(size: isCode ? base.pointSize * Em.code : size,
                            bold: heading != nil || inline.contains(.stronglyEmphasized),
                            italic: inline.contains(.emphasized),
                            monospaced: isCode,
                            serif: serif && heading == nil)
            let textColor = quoted ? UIColor.secondaryLabel : color

            if block != previousBlock {
                // The first paragraph of a list item carries its marker and hangs from it; a
                // second paragraph in the same item lines up with the first one's text.
                blockOpensItem = list != nil && list?.item != previousItem
                if let list, blockOpensItem {
                    let marker = list.marker + "\t"
                    output.append(NSAttributedString(string: marker, attributes: [
                        .font: Self.font(size: base.pointSize, bold: false, italic: false, monospaced: false, serif: serif),
                        .foregroundColor: textColor,
                        .paragraphStyle: paragraphStyle(base: base, heading: heading, serif: serif,
                                                        list: list, opensItem: true),
                    ]))
                }
                previousItem = list?.item
            }
            previousBlock = block

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isCode && !inCodeBlock ? UIColor(TimelineMarkdown.codeTint) : textColor,
                .paragraphStyle: paragraphStyle(base: base, heading: heading, serif: serif,
                                                list: list, opensItem: blockOpensItem),
            ]
            if isCode && !inCodeBlock { attributes[.backgroundColor] = UIColor(TimelineMarkdown.codeWash) }
            if inline.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            // A link keeps the accent colour the theme gives it, and stays tappable: a
            // `UITextView` that is selectable and not editable opens `.link` on a tap while a
            // press-and-drag still selects.
            if let url = run.link {
                attributes[.link] = url
                attributes[.foregroundColor] = UIColor.tintColor
            }
            output.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }

        linkifyBareURLs(in: output)
        return output
    }

    /// The bare-URL half of link handling. `run.link` above already turned every `[text](url)`
    /// into a `.link` run — this is for `https://…` typed with no brackets around it, which
    /// `AttributedString(markdown:)` parses as a literal run of text, `.link` attribute and all,
    /// unlike the MarkdownUI path this one is kept in lockstep with (see the preflight note on
    /// `MarkdownParser.swift`'s `autolink` extension).
    ///
    /// A match is skipped where it lands on `.link` (already a markdown link — no
    /// double-linking one). **A URL inside a code span is linked**, keeping its code face: an
    /// address in backticks is one an agent means literally, and the phone is where it has to
    /// be tapped rather than copied (`URLLinkDetection.linkingCodeSpans` does the same for the
    /// MarkdownUI rows, where cmark would never autolink inside a span).
    private static func linkifyBareURLs(in output: NSMutableAttributedString) {
        for (range, url) in URLLinkDetection.matches(in: output.string) {
            guard range.location != NSNotFound, NSMaxRange(range) <= output.length else { continue }
            var overlapsExisting = false
            output.enumerateAttributes(in: range, options: []) { attributes, _, stop in
                guard attributes[.link] != nil else { return }
                overlapsExisting = true
                stop.pointee = true
            }
            guard !overlapsExisting else { continue }
            output.addAttribute(.link, value: url, range: range)
            output.addAttribute(.foregroundColor, value: UIColor.tintColor, range: range)
        }
    }

    private static func font(size: CGFloat, bold: Bool, italic: Bool, monospaced: Bool, serif: Bool = false) -> UIFont {
        let weight: UIFont.Weight = bold ? .semibold : .regular
        var font = monospaced
            ? UIFont.monospacedSystemFont(ofSize: size, weight: weight)
            : UIFont.systemFont(ofSize: size, weight: weight)
        if serif, !monospaced, let descriptor = font.fontDescriptor.withDesign(.serif) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        if italic, let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return font
    }

    /// Where a run sits in a list: its innermost item, how deep that item is, and what its
    /// marker reads. `nil` outside every list.
    struct ListPosition {
        let item: Int
        let depth: Int
        let marker: String

        init?(_ intents: [PresentationIntent.IntentType]) {
            // Innermost first, as `components` are ordered. An item's list is the component
            // just outside it.
            var items: [(identity: Int, ordinal: Int, ordered: Bool)] = []
            for (index, component) in intents.enumerated() {
                guard case .listItem(let ordinal) = component.kind else { continue }
                let ordered = index + 1 < intents.count && intents[index + 1].kind == .orderedList
                items.append((component.identity, ordinal, ordered))
            }
            guard let innermost = items.first else { return nil }
            item = innermost.identity
            depth = items.count
            if innermost.ordered {
                marker = "\(innermost.ordinal)."
            } else {
                marker = ["•", "◦", "▪"][(items.count - 1) % 3]
            }
        }
    }

    /// Line spacing and the gap under a block, both relative to the base size so they track
    /// Dynamic Type — the rule docs/MOBILE.md item 29 exists to enforce.
    ///
    /// A list paragraph hangs from its marker: the first line of an item starts at its depth's
    /// indent with the marker, a tab carries the text to the hanging indent, and every other
    /// line starts there. Items sit `itemGap` apart, as the theme's `listItem` margin has them.
    private static func paragraphStyle(
        base: UIFont, heading: Int?, serif: Bool, list: ListPosition? = nil, opensItem: Bool = false
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = base.pointSize * (serif ? Em.planLineSpacing : Em.lineSpacing)
        style.paragraphSpacing = base.pointSize
            * (heading == nil ? (serif ? Em.planParagraphSpacing : Em.paragraphSpacing) : Em.headingSpacingAfter)
        if heading != nil { style.paragraphSpacingBefore = base.pointSize * Em.headingSpacingBefore }
        if let list {
            let step = base.pointSize * Em.listIndent
            let hanging = CGFloat(list.depth - 1) * step + base.pointSize * Em.listMarker
            style.firstLineHeadIndent = opensItem ? CGFloat(list.depth - 1) * step : hanging
            style.headIndent = hanging
            style.tabStops = [NSTextTab(textAlignment: .left, location: hanging)]
            style.defaultTabInterval = hanging
            style.paragraphSpacing = base.pointSize * (serif ? Em.planItemGap : Em.itemGap)
        }
        return style
    }
}
