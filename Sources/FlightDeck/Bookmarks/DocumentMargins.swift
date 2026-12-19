import SwiftUI

/// The room either side of a Markdown document, as the person set it.
struct DocumentMargins: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        /// The same margin at every window size.
        case fixed
        /// A share of the window, so the margins grow with it.
        case flex
        /// The text runs the width of the window.
        case full
    }
    var mode: Mode = .flex
    /// Points, each side. Kept while another mode is on, as `share` is, so switching back and
    /// forth loses neither setting.
    var points: Double = 120
    /// Percent of the window's width, each side.
    var share: Double = 16

    static let pointsRange: ClosedRange<Double> = 24...320
    static let shareRange: ClosedRange<Double> = 2...35
    /// What full width keeps so the text does not touch the window's edge.
    static let edge = 28

    /// The margin as CSS. Clamped here, where a hand-edited or older value is used: no setting may
    /// squeeze the text to nothing.
    var css: String {
        switch mode {
        case .fixed: "min(\(Int(points.clamped(to: Self.pointsRange)))px, 35vw)"
        case .flex: "max(\(Self.edge)px, \(String(format: "%.1f", share.clamped(to: Self.shareRange)))vw)"
        case .full: "\(Self.edge)px"
        }
    }
}

/// The reader's margins control: what the margins follow, and how wide they are.
struct DocumentMarginsControl: View {
    @Binding var margins: DocumentMargins
    /// The slider let go, or a mode was picked: time to save. Not on every step of a drag, which
    /// would rewrite the whole preferences file dozens of times a second.
    let commit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Margins", selection: Binding(get: { margins.mode }, set: { margins.mode = $0; commit() })) {
                Text("Fixed").tag(DocumentMargins.Mode.fixed)
                Text("Flex").tag(DocumentMargins.Mode.flex)
                Text("Full Width").tag(DocumentMargins.Mode.full)
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("document-margins-mode")
            HStack(spacing: 10) {
                Text("Margins")
                slider
                Text(value).monospacedDigit().foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
            }
            .disabled(margins.mode == .full)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 320)
    }

    @ViewBuilder private var slider: some View {
        let done = { (editing: Bool) in if !editing { commit() } }
        if margins.mode == .fixed {
            Slider(value: $margins.points, in: DocumentMargins.pointsRange, onEditingChanged: done).accessibilityLabel("Margins")
        } else {
            Slider(value: $margins.share, in: DocumentMargins.shareRange, onEditingChanged: done).accessibilityLabel("Margins")
        }
    }

    private var value: String {
        switch margins.mode {
        case .fixed: "\(Int(margins.points)) pt"
        case .flex: "\(Int(margins.share.rounded()))%"
        case .full: "—"
        }
    }

    private var note: String {
        switch margins.mode {
        case .fixed: "The same margins at any window size."
        case .flex: "Margins grow and shrink with the window."
        case .full: "Text runs the full width of the window."
        }
    }
}
