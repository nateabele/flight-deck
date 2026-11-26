import FleetKit
import SwiftUI

/// One inline diagram's card (`PlanDiagram`): what it is, whether it drew, and whether the human is
/// looking at the picture or the source. The Mac's `DiagramBlockOverlay` and the phone's plan
/// reader each hold one per block and fill `phase` from their own renderer.
@MainActor
final class DiagramCardModel: ObservableObject {
    enum Phase: Equatable {
        case drawing
        case drawn
        /// Mermaid's own message: the fence does not parse, or the library would not load.
        case failed(String)
    }

    @Published private(set) var diagram: PlanDiagram
    @Published var phase: Phase = .drawing
    @Published var showSource = false
    /// The card's laid-out height, reported from its layout pass (the Mac holds the block's lines to it).
    private(set) var height: CGFloat = 0
    var onHeight: ((CGFloat) -> Void)?

    init(diagram: PlanDiagram) { self.diagram = diagram }

    func reportHeight(_ h: CGFloat) {
        guard abs(h - height) > 0.5 else { return }
        height = h
        onHeight?(h)
    }
}

/// The card both apps draw an inline diagram in: the architecture block's chrome (`ArchMetrics`:
/// its corner, hairline and header), the diagram's type and what is in it, and Diagram | Source.
/// The picture itself is the platform's (`picture`): a still image on the Mac, a live page on the phone.
struct DiagramCardView<Picture: View>: View {
    @ObservedObject var model: DiagramCardModel
    /// Opens the diagram larger: the Mac's window, the phone's full-screen viewer. nil hides the button.
    var onExpand: (() -> Void)?
    /// Copies the source. nil hides the button (the phone, where Source shows it to select).
    var onCopy: (() -> Void)?
    /// The phone's card is narrow: no segmented switch, the viewer carries Source.
    var compact = false
    @ViewBuilder var picture: () -> Picture

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            content
        }
        .background(ArchMetrics.card, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ArchMetrics.line))
        .background(GeometryReader { Color.clear.preference(key: DiagramHeightKey.self, value: $0.size.height) })
        .onPreferenceChange(DiagramHeightKey.self) { h in MainActor.assumeIsolated { model.reportHeight(h) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagram-card")
    }

    private var failure: String? {
        if case .failed(let message) = model.phase { return message }
        return nil
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: model.diagram.symbol)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                Text(model.diagram.title).fontWeight(.semibold)
            }
            .font(ArchMetrics.title)
            if failure != nil {
                Text("couldn't draw").font(ArchMetrics.tally).foregroundStyle(.orange)
            } else if let tally = model.diagram.tally {
                // The phone's card is narrow: its first count only ("7 states").
                Text(compact ? String(tally.split(separator: "·").first ?? "").trimmingCharacters(in: .whitespaces) : tally)
                    .font(ArchMetrics.tally).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if !compact, failure == nil {
                Picker("Show", selection: $model.showSource) {
                    Text("Diagram").tag(false)
                    Text("Source").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .accessibilityIdentifier("diagram-mode")
            }
            if let onExpand, failure == nil {
                tool("arrow.up.left.and.arrow.down.right", help: "Open larger", id: "diagram-expand", action: onExpand)
            }
            if let onCopy { tool("doc.on.doc", help: "Copy source", id: "diagram-copy", action: onCopy) }
        }
        .padding(.horizontal, 12).padding(.vertical, compact ? 8 : 7)
        .overlay(alignment: .bottom) { ArchMetrics.line.frame(height: 0.5) }
    }

    private func tool(_ symbol: String, help: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11.5)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var content: some View {
        if let failure {
            Text(failure)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(5)
                .foregroundStyle(Color(red: 0.75, green: 0.18, blue: 0.22))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                .padding([.horizontal, .top], 10)
                .textSelection(.enabled)
            source
        } else if model.showSource {
            source
        } else {
            picture()
                .frame(maxWidth: .infinity)
                .padding(compact ? 8 : 10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                .padding(compact ? 8 : 10)
        }
    }

    private var source: some View {
        Text(model.diagram.source.trimmingCharacters(in: .newlines))
            .font(.system(size: compact ? 11 : 12, design: .monospaced))
            .foregroundStyle(.primary.opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            .padding(10)
            .textSelection(.enabled)
            .accessibilityIdentifier("diagram-source")
    }
}

private struct DiagramHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
