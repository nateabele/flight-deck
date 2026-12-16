import AppKit
import GuideKit
import SwiftUI

// The flight plan: a sheet of paper that fills in as the person talks.

/// The paper's colours. In dark mode it is the same paper by lamplight, not a black one: it has to stay
/// the thing the person is writing, and the brightest thing beside a dark terminal hurts the eyes.
struct StageInk: Equatable {
    let paper: Color, ink: Color, heading: Color, soft: Color, faint: Color, rule: Color, marker: Color, edge: Color

    static let day = StageInk(paper: Color(red: 1, green: 0.984, blue: 0.937), ink: Color(red: 0.133, green: 0.125, blue: 0.227),
                              heading: Color(red: 0.30, green: 0.25, blue: 0.85), soft: Color(red: 0.42, green: 0.40, blue: 0.52),
                              faint: Color(red: 0.52, green: 0.48, blue: 0.40), rule: Color(red: 0.82, green: 0.77, blue: 0.64),
                              marker: Color(red: 1, green: 0.88, blue: 0.50), edge: Color(red: 0.05, green: 0.06, blue: 0.25).opacity(0.42))
    static let lamplight = StageInk(paper: Color(red: 0.914, green: 0.871, blue: 0.769), ink: Color(red: 0.125, green: 0.110, blue: 0.196),
                                    heading: Color(red: 0.25, green: 0.19, blue: 0.70), soft: Color(red: 0.36, green: 0.33, blue: 0.41),
                                    faint: Color(red: 0.42, green: 0.37, blue: 0.28), rule: Color(red: 0.68, green: 0.61, blue: 0.47),
                                    marker: Color(red: 0.97, green: 0.79, blue: 0.40), edge: Color.black.opacity(0.5))
}

struct StagePaper: View {
    @ObservedObject var stage: GuideStage
    let rows: [StageRow]
    let canTalk: Bool
    let width: CGFloat
    @Binding var isOverflowing: Bool
    let scroll: StageScroll
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.stageScale) private var scale
    @State private var isAtEnd = false

    private var ink: StageInk { colorScheme == .dark ? .lamplight : .day }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HugsContent {
            ScrollView(.vertical) {
                page.background { StageScrollReader(scroll: scroll) { atEnd, overflows in
                    if isAtEnd != atEnd { isAtEnd = atEnd }
                    if isOverflowing != overflows { isOverflowing = overflows }
                } }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        // Scrolled words pass under the clip, not through it.
        .overlay(alignment: .top) {
            LinearGradient(stops: [.init(color: ink.paper, location: 0.35), .init(color: ink.paper.opacity(0), location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: 24).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { if isOverflowing, !isAtEnd { more } }
        .background(ink.paper)
        .clipShape(shape)
        .background { shape.fill(ink.edge).offset(y: 7) }
        .overlay(alignment: .top) { StageClip().offset(y: -12) }
        .background { if let reading = stage.reading { StageReadingWatch(reading: reading, isAtEnd: isAtEnd).id(ObjectIdentifier(reading)) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("guide-stage-plan")
    }

    /// Small enough that its longest word is whole: "Donaudampfschifffahrt" is a name too.
    private var nameSize: CGFloat {
        let stamp = stage.approval == .approved ? 106 * scale : 0
        return StageWords.size(stage.name ?? "", in: width - 48 - stamp, lines: 3, weight: .black, from: 23 * scale, to: 9)
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(stage.name ?? "Untitled, for now")
                        .font(.system(size: nameSize, weight: .black).width(.expanded))
                        .tracking(-0.5)
                        .foregroundStyle(stage.name == nil ? ink.soft : ink.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text("Your flight plan").stageFont(13, .medium).foregroundStyle(ink.soft)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if stage.approval == .approved { StageStamp(ink: ink).padding(.top, 2) }
            }
            .padding(.bottom, 10)
            ForEach(Array(rows.enumerated()), id: \.element.id) { at, row in
                StageRowView(row: row, ink: ink, prompt: { StageRow.prompt(for: row, in: rows, isPointedAt: $0) },
                             canTalk: canTalk, isOn: cursor == .section(row.id), delay: Double(at) * 0.12) { act(.section(row.id)) }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var more: some View {
        Button { act(.more) } label: {
            HStack(spacing: 6) {
                Text("More below")
                Image(systemName: "chevron.down")
            }
            .stageFont(12.5, .bold)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Capsule().fill(ink.heading))
            .stageRing(cursor == .more, radius: 15, outset: 3)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("guide-stage-more")
        .padding(.top, 34)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        // Words fade out under it, so nobody takes the last one they see for the last one there is.
        .background {
            LinearGradient(stops: [.init(color: ink.paper.opacity(0), location: 0), .init(color: ink.paper, location: 0.55)],
                           startPoint: .top, endPoint: .bottom).allowsHitTesting(false)
        }
    }
}

/// As tall as its content, up to the room there is. A scroll view alone takes all of it, and left half a
/// sheet of empty paper under a short plan.
private struct HugsContent: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let whole = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? whole.width, height: min(whole.height, proposal.height ?? whole.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The clip of a pilot's kneeboard.
private struct StageClip: View {
    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(red: 0.07, green: 0.08, blue: 0.16)).frame(width: 104, height: 20).offset(y: 3)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.36, green: 0.40, blue: 0.58), Color(red: 0.24, green: 0.27, blue: 0.42)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.28), lineWidth: 1.5))
                .frame(width: 104, height: 20)
            Circle().fill(Color(red: 0.07, green: 0.08, blue: 0.16)).frame(width: 7, height: 7).offset(y: 6.5)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct StageStamp: View {
    let ink: StageInk

    var body: some View {
        let color = Color(red: 0.03, green: 0.50, blue: 0.45)
        Text("Approved")
            .stageFont(12.5, .black, wide: true)
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(color, lineWidth: 2.5))
            .rotationEffect(.degrees(-5))
            .fixedSize()
    }
}

// MARK: - A part of the plan

private struct StageRowView: View {
    let row: StageRow
    let ink: StageInk
    /// What an empty line says, pointed at or not.
    let prompt: (Bool) -> String?
    let canTalk: Bool
    let isOn: Bool
    let delay: Double
    let talk: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    /// 1 while the words are still wet, 0 once they are part of the page.
    @State private var wet = 0.0

    var body: some View {
        Group {
            if row.section.isEmpty, row.mark == nil { empty } else { filled }
        }
        .padding(.vertical, 8)
        .onChange(of: row.section.text) {
            guard !row.section.isEmpty, !reduceMotion else { return }
            wet = 1
            withAnimation(.easeOut(duration: 1.1).delay(0.15 + delay)) { wet = 0 }
        }
    }

    private var empty: some View {
        Button(action: talk) {
            VStack(alignment: .leading, spacing: 3) {
                title
                Text((canTalk ? prompt(isHovered || isOn) : nil) ?? " ")
                    .stageFont(14.5)
                    .foregroundStyle(ink.faint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 5)
                    .overlay(alignment: .bottom) {
                        Line().stroke(ink.rule, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.1, 5])).frame(height: 2)
                    }
            }
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ink.marker.opacity(isHovered && canTalk ? 0.42 : 0)).padding(-7)
            }
            .contentShape(Rectangle())
            .stageRing(isOn, radius: 8, outset: 6)
        }
        .buttonStyle(StageBareStyle())
        .disabled(!canTalk)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(row.title). Nothing yet")
        .accessibilityHint("Asks to talk about this next")
        .accessibilityIdentifier("guide-stage-section-\(row.id)")
    }

    private var filled: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                title
                if let mark = row.mark { tag(mark) }
            }
            if let before = row.before, !before.isEmpty {
                StageLines(text: before.text).strikethrough(true, color: ink.soft).foregroundStyle(ink.soft)
            }
            if !row.section.isEmpty {
                StageLines(text: row.section.text)
                    .foregroundStyle(ink.ink)
                    .opacity(1 - wet * 0.35)
                    .background(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ink.marker.opacity(row.mark == nil ? wet : 0.6))
                            .padding(.horizontal, -6).padding(.vertical, -2)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        // In the label and not as a value: macOS gives the value of such an element to nobody, and VoiceOver
        // read five titles and none of the plan.
        .accessibilityLabel("\(row.title). \(row.spoken)")
        .accessibilityIdentifier("guide-stage-section-\(row.id)")
    }

    private var title: some View {
        Text(row.title).stageFont(13.5, .heavy).foregroundStyle(ink.heading).fixedSize(horizontal: false, vertical: true)
    }

    private func tag(_ mark: StageRow.Mark) -> some View {
        Text(mark == .changed ? "Changed" : mark == .added ? "New" : "Taken out")
            .stageFont(11, .bold)
            .foregroundStyle(ink.paper)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(ink.heading))
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { p in p.move(to: CGPoint(x: 1, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }
}

/// The brief's words, line by line, list markers hanging. Not selectable: a click in selectable text takes
/// the keyboard from the terminal, and what the person types next would go nowhere.
private struct StageLines: View {
    let text: String
    @Environment(\.stageScale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(StageLine.lines(of: text).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if let marker = line.marker { Text(marker).stageFont(14.5, .bold).opacity(0.7) }
                    Text(line.text.isEmpty ? " " : line.text).stageFont(14.5).lineSpacing(1.5)
                }
                .padding(.leading, CGFloat(line.indent) * 14 * scale)
                .frame(height: line.text.isEmpty && line.marker == nil ? 6 * scale : nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Read to its end

/// Tells the brief card's rules what has been on screen. A view of its own because `reading` is an object
/// inside the model, whose changes redraw nothing else here.
private struct StageReadingWatch: View {
    @ObservedObject var reading: BriefCardState
    let isAtEnd: Bool

    private struct Seen: Equatable { let digest: String, isAtEnd: Bool }

    var body: some View {
        Color.clear
            .onAppear { reading.appeared() }
            // Behind the product, folded, hidden or in another tab: back on screen, it is held again, so that
            // a click meant for what was there before approves nothing.
            .onDisappear { reading.disappeared() }
            .task(id: Seen(digest: reading.shown.digest, isAtEnd: isAtEnd)) {
                guard isAtEnd else { return }
                // New words are up before they are laid out, and the old ones' end may still be what
                // was measured. If it was, this is cancelled.
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { reading.reachedEnd(of: reading.shown.digest) }
            }
    }
}

/// Pages the paper down, for "More below".
@MainActor
final class StageScroll {
    fileprivate weak var view: NSScrollView?

    /// A page down, less a line to keep the place.
    func showNextPage() {
        guard let view, let document = view.documentView else { return }
        let clip = view.contentView.bounds, last = max(0, document.frame.height - clip.height)
        let target = NSPoint(x: 0, y: min(clip.minY + max(clip.height - 60, clip.height * 0.6), last))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            view.contentView.scroll(to: target)
            view.reflectScrolledClipView(view.contentView)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                view.contentView.animator().setBoundsOrigin(target)
            } completionHandler: { view.reflectScrolledClipView(view.contentView) }
        }
    }
}

/// Reads off the real scroll view whether the end of the plan has been on screen. SwiftUI says where its
/// content is only from macOS 15 on.
private struct StageScrollReader: NSViewRepresentable {
    let scroll: StageScroll
    let changed: (_ isAtEnd: Bool, _ overflows: Bool) -> Void

    func makeNSView(context: Context) -> Reader { Reader() }

    func updateNSView(_ view: Reader, context: Context) {
        view.scroll = scroll
        view.changed = changed
        view.look()
    }

    final class Reader: NSView {
        weak var scroll: StageScroll?
        var changed: ((Bool, Bool) -> Void)?
        private var isLooking = false
        private weak var watched: NSClipView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            look()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            look()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// A turn later: this is called while SwiftUI lays the page out, when its state may not change and
        /// the sizes are not settled.
        @objc func look() {
            guard !isLooking else { return }
            isLooking = true
            DispatchQueue.main.async { [weak self] in
                self?.isLooking = false
                self?.report()
            }
        }

        private func report() {
            guard window != nil, let view = enclosingScrollView else { return }
            scroll?.view = view
            let clip = view.contentView
            if watched !== clip {
                watched = clip
                for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                    clip.postsBoundsChangedNotifications = true
                    clip.postsFrameChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(look), name: name, object: clip)
                }
            }
            guard clip.bounds.height > 0, bounds.height > 0 else { return }
            let seen = convert(clip.bounds, from: clip)
            // This view is as tall as the page. Which way up it is depends on SwiftUI, so measure both.
            let left = isFlipped ? bounds.height - seen.maxY : seen.minY
            changed?(left <= 2, bounds.height > clip.bounds.height + 2)
        }
    }
}
