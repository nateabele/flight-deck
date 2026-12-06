import SwiftUI
import UIKit

/// The composer's text box, whose own Paste takes an image as well as text.
///
/// **A `UITextView` and not a `TextField(axis: .vertical)`**, because that is the only way to
/// change what Paste does: SwiftUI's paste hooks (`pasteDestination`, `onPasteCommand`) are
/// macOS-only, and a `TextField` offers Paste only for text. The text view answers the edit
/// menu's Paste and ⌘V itself, so an image on the clipboard goes where the reader already
/// pastes, with no second control beside the field. iOS shows no "Allow Paste" prompt for
/// either, because the reader chose Paste.
///
/// It keeps what the `TextField` had: it grows from one line to `maxLines` and then scrolls,
/// uses Dynamic Type's body font, and switches off autocorrect while a command is being named.
/// The placeholder is drawn by the composer, in SwiftUI, over this view.
struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    /// Puts the keyboard up each time it changes. A counter and not a `Bool`, because the
    /// composer only ever asks for focus (on a Reply, on a completion) and never takes it away.
    var focusTicks: Int
    var isNamingCommand: Bool
    var maxLines = 6
    /// Takes the images that Paste found on the clipboard. Nil when the composer cannot take
    /// an image now (no Mac to send to, or the message already has as many as it may carry);
    /// Paste is then text only.
    var onPasteImages: (([Data]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ImagePastingTextView {
        let view = ImagePastingTextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        // Always on, and that is not about scrolling. With it off, the text view sizes its
        // text container to its own bounds and lays out only the lines that fit; when the
        // composer then grew the box from one line to two, the second line was never drawn
        // (the render showed it). On, the container is unbounded and every line is laid out;
        // the box is sized to the text below, so there is nothing to scroll until `maxLines`.
        view.isScrollEnabled = true
        view.alwaysBounceVertical = false
        view.showsVerticalScrollIndicator = false
        view.accessibilityIdentifier = "composer-field"
        view.accessibilityLabel = "Message"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: ImagePastingTextView, context: Context) {
        context.coordinator.parent = self
        // Only when the model changed it (Send cleared it, a Reply or a completion filled it):
        // the reader's own typing reaches here already equal, and setting it again would move
        // the caret and break an in-progress IME composition.
        if view.text != text { view.text = text }
        view.onPasteImages = onPasteImages
        let caps: UITextAutocapitalizationType = isNamingCommand ? .none : .sentences
        let correction: UITextAutocorrectionType = isNamingCommand ? .no : .default
        if view.autocapitalizationType != caps || view.autocorrectionType != correction {
            view.autocapitalizationType = caps
            view.autocorrectionType = correction
            // The keyboard reads these when it comes up; one already up needs telling.
            if view.isFirstResponder { view.reloadInputViews() }
        }
        if context.coordinator.focusTicks != focusTicks {
            context.coordinator.focusTicks = focusTicks
            DispatchQueue.main.async { view.becomeFirstResponder() }
        }
    }

    /// One line empty, the text's own height up to `maxLines`, then that height and scrolling.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: ImagePastingTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let measured = Self.height(of: view, width: width, maxLines: maxLines)
        // The indicator only once the text is taller than the box, so a box that fits shows
        // no bar when the reader drags it.
        if view.showsVerticalScrollIndicator != measured.scrolls {
            DispatchQueue.main.async { view.showsVerticalScrollIndicator = measured.scrolls }
        }
        return CGSize(width: width, height: measured.height)
    }

    static func height(of view: UITextView, width: CGFloat, maxLines: Int) -> (height: CGFloat, scrolls: Bool) {
        let fits = CGSize(width: width, height: .greatestFiniteMagnitude)
        let content = ceil(view.sizeThatFits(fits).height)
        let bounds = lineBounds(font: view.font ?? .preferredFont(forTextStyle: .body), width: width, maxLines: maxLines)
        return (min(max(content, bounds.one), bounds.cap), content > bounds.cap + 0.5)
    }

    /// The height of one line and of `maxLines` lines, measured on a text view laid out as
    /// the field is. Measured and not `font.lineHeight * n`: the text view's line advance is a
    /// couple of points more than `lineHeight`, which cut the sixth line in half.
    static func lineBounds(font: UIFont, width: CGFloat, maxLines: Int) -> (one: CGFloat, cap: CGFloat) {
        let fits = CGSize(width: width, height: .greatestFiniteMagnitude)
        ruler.font = font
        ruler.text = "X"
        let one = ceil(ruler.sizeThatFits(fits).height)
        ruler.text = Array(repeating: "X", count: maxLines).joined(separator: "\n")
        return (one, ceil(ruler.sizeThatFits(fits).height))
    }

    private static let ruler: UITextView = {
        let view = UITextView()
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        return view
    }()

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextView
        var focusTicks: Int

        init(_ parent: ComposerTextView) {
            self.parent = parent
            self.focusTicks = parent.focusTicks
        }

        func textViewDidChange(_ textView: UITextView) {
            if parent.text != textView.text { parent.text = textView.text }
            textView.invalidateIntrinsicContentSize()
        }
    }
}

/// A text view whose Paste takes the clipboard's images when there are any, and its text
/// otherwise.
///
/// **An image wins over text** when the clipboard holds both, as Messages does: an image
/// copied from Safari or Photos often brings its URL or file name along as text, and that is
/// not what the reader meant to paste.
final class ImagePastingTextView: UITextView {
    var onPasteImages: (([Data]) -> Void)?
    /// `.general` except in tests.
    var pasteboard: UIPasteboard = .general

    /// `hasImages` asks only the clipboard's types, so it shows no banner and needs no
    /// permission; it decides whether the edit menu offers Paste for an image alone.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteImages != nil, pasteboard.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if let onPasteImages, pasteboard.hasImages {
            let images = ComposerImages.images(on: pasteboard)
            if !images.isEmpty {
                onPasteImages(images)
                return
            }
        }
        super.paste(sender)
    }
}
