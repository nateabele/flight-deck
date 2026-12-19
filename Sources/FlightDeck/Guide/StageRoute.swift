import AppKit
import GuideKit
import SwiftUI

// The flight plan: a route across the sky. Each thing the person has settled is a stop the plane has
// reached. It was a sheet on a clipboard, with a dotted line for every part still open, and the person took
// it for a form and tried to type in it. So nothing here is blank, and nothing but "More below" can be clicked.

/// The colours of words on something: `day` is the paper the product's notices and the folded strip are on,
/// `sky` the night the route is drawn on, whatever the Mac's appearance.
struct StageInk: Equatable {
    let paper: Color, ink: Color, heading: Color, soft: Color, faint: Color, marker: Color, edge: Color

    static let day = StageInk(paper: Color(red: 1, green: 0.984, blue: 0.937), ink: Color(red: 0.133, green: 0.125, blue: 0.227),
                              heading: Color(red: 0.30, green: 0.25, blue: 0.85), soft: Color(red: 0.42, green: 0.40, blue: 0.52),
                              faint: Color(red: 0.52, green: 0.48, blue: 0.40),
                              marker: Color(red: 1, green: 0.88, blue: 0.50), edge: Color(red: 0.05, green: 0.06, blue: 0.25).opacity(0.42))
    static let sky = StageInk(paper: Color(red: 0.075, green: 0.055, blue: 0.24), ink: .white,
                              heading: Color(red: 1, green: 0.83, blue: 0.50), soft: Color(red: 0.78, green: 0.76, blue: 0.93),
                              faint: Color(red: 0.75, green: 0.72, blue: 0.94),
                              marker: Color(red: 1, green: 0.76, blue: 0.29), edge: .black.opacity(0.5))
}

struct StageRoute: View {
    @ObservedObject var stage: GuideStage
    let rows: [StageRow]
    let width: CGFloat
    @Binding var isOverflowing: Bool
    let scroll: StageScroll
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.stageScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var flight
    @State private var isAtEnd = false

    private let ink = StageInk.sky
    private var next: String? { StageRow.next(in: rows)?.id }

    var body: some View {
        HugsContent {
            ScrollView(.vertical) {
                page.background { StageScrollReader(scroll: scroll) { atEnd, overflows in
                    if isAtEnd != atEnd { isAtEnd = atEnd }
                    if isOverflowing != overflows { isOverflowing = overflows }
                } }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        // Words that scroll fade out at the edges. There is no paper for them to go under.
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 16)
                Color.black
                if isOverflowing, !isAtEnd { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 84) }
            }
        }
        .overlay(alignment: .bottom) { if isOverflowing, !isAtEnd { more } }
        // Stars, hills and the runway's lamps are behind the words, and at dawn the sky is as bright as they are.
        // It ends in a long fade, well below them, so that it has no edge.
        .background {
            VStack(spacing: 0) {
                ink.paper.opacity(0.6)
                LinearGradient(stops: [.init(color: ink.paper.opacity(0.6), location: 0), .init(color: ink.paper.opacity(0.22), location: 0.5),
                                       .init(color: ink.paper.opacity(0), location: 1)], startPoint: .top, endPoint: .bottom).frame(height: 150)
            }
            .padding(.horizontal, -30).padding(.top, -80).padding(.bottom, -130)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .background { if let reading = stage.reading { StageReadingWatch(reading: reading, isAtEnd: isAtEnd).id(ObjectIdentifier(reading)) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("guide-stage-plan")
    }

    /// Small enough that its longest word is whole: "Donaudampfschifffahrt" is a name too.
    private var nameSize: CGFloat {
        let stamp = stage.approval == .approved ? 106 * scale : 0
        return StageWords.size(stage.name ?? "", in: width - 12 - stamp, lines: 3, weight: .black, from: 25 * scale, to: 9)
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Text(stage.name ?? "Where to?")
                    .font(.system(size: nameSize, weight: .black).width(.expanded))
                    .tracking(-0.5)
                    .foregroundStyle(ink.ink)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if stage.approval == .approved { StageStamp(ink: ink).padding(.top, 2) }
            }
            .padding(.bottom, 14)
            ForEach(Array(rows.enumerated()), id: \.element.id) { at, row in
                StageStop(row: row, ink: ink, isNext: row.id == next, isLast: at == rows.count - 1, flight: flight, delay: Double(at) * 0.12)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .spring(duration: 0.9, bounce: 0.18), value: next)
    }

    private var more: some View {
        Button { act(.more) } label: {
            HStack(spacing: 6) {
                Text("More below")
                Image(systemName: "chevron.down")
            }
            .stageFont(12.5, .bold)
            .foregroundStyle(ink.paper)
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
    }
}

/// As tall as its content, up to the room there is. A scroll view alone takes all of it, and left no
/// room under a short plan for the plane to land in.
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

private struct StageStamp: View {
    let ink: StageInk

    var body: some View {
        let color = Color(red: 0.44, green: 0.95, blue: 0.82)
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

// MARK: - A stop on the route

/// Where the plane has been, is going next, or will go after that. Only a stop it has reached has words
/// beside it. The others are names on a map.
private struct StageStop: View {
    let row: StageRow
    let ink: StageInk
    let isNext: Bool
    let isLast: Bool
    let flight: Namespace.ID
    let delay: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.stageScale) private var scale
    /// 1 when the words have just come, 0 once they are part of the plan.
    @State private var fresh = 0.0

    private var isReached: Bool { !row.section.isEmpty || row.mark != nil }
    private var gutter: CGFloat { 40 * scale }
    /// The middle of the first line, where the stop's dot is.
    private var line: CGFloat { (isNext ? 12 : 9) * scale }

    var body: some View {
        words
            .padding(.leading, gutter)
            .padding(.bottom, (isReached ? 17 : 16) * scale)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .topLeading) { if !isLast { leg } }
            .overlay(alignment: .topLeading) { mark }
            .onChange(of: row.section.text) {
                guard !row.section.isEmpty, !reduceMotion else { return }
                fresh = 1
                withAnimation(.easeOut(duration: 1.1).delay(0.15 + delay)) { fresh = 0 }
            }
            .accessibilityElement(children: .ignore)
            // In the label and not as a value: macOS gives the value of such an element to nobody, and VoiceOver
            // read five titles and none of the plan.
            .accessibilityLabel("\(row.title). \(row.spoken)")
            .accessibilityIdentifier("guide-stage-section-\(row.id)")
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(row.title)
                    .stageFont(isNext ? 16 : 13.5, isReached || isNext ? .heavy : .semibold)
                    .foregroundStyle(isNext ? Color(red: 0.55, green: 0.94, blue: 1) : isReached ? ink.heading : ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
                if let mark = row.mark { tag(mark) }
            }
            if let before = row.before, !before.isEmpty {
                StageLines(text: before.text).strikethrough(true, color: ink.soft).foregroundStyle(ink.soft)
            }
            if !row.section.isEmpty {
                StageLines(text: row.section.text)
                    .foregroundStyle(ink.ink)
                    .background(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ink.marker.opacity(row.mark == nil ? fresh * 0.45 : 0.26))
                            .padding(.horizontal, -6).padding(.vertical, -2)
                    }
            }
        }
    }

    /// From this stop to the one after it, under that one's dot.
    private var leg: some View {
        Leg().stroke(isReached ? ink.marker : .white.opacity(0.36),
                     style: StrokeStyle(lineWidth: 3 * scale, lineCap: .round, dash: isReached ? [] : [1, 8 * scale]))
            .frame(width: 3 * scale)
            .padding(.leading, 12.5 * scale)
            .padding(.top, line)
            .padding(.bottom, -9 * scale)
    }

    @ViewBuilder
    private var mark: some View {
        if isNext {
            Canvas { context, size in
                var turned = context
                turned.translateBy(x: size.width / 2, y: size.height / 2)
                turned.rotate(by: .degrees(180))
                Airfield(sky: .night, takeoff: 0, clock: 0).drawPaperPlane(turned, at: .zero, scale: 0.21 * scale)
            }
            .frame(width: 34 * scale, height: 30 * scale)
            .matchedGeometryEffect(id: "plane", in: flight)
            .offset(x: -3 * scale, y: line - 15 * scale)
        } else {
            Circle().fill(isReached ? ink.marker : Color(red: 0.56, green: 0.52, blue: 0.86))
                .frame(width: 13 * scale, height: 13 * scale)
                .background { if isReached { Circle().fill(ink.marker.opacity(0.28)).padding(-4 * scale) } }
                .offset(x: 7.5 * scale, y: line - 6.5 * scale)
        }
    }

    private func tag(_ mark: StageRow.Mark) -> some View {
        Text(mark == .changed ? "Changed" : mark == .added ? "New" : "Taken out")
            .stageFont(11, .bold)
            .foregroundStyle(ink.paper)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(ink.heading))
    }

    private struct Leg: Shape {
        func path(in rect: CGRect) -> Path {
            Path { p in p.move(to: CGPoint(x: rect.midX, y: rect.minY)); p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY)) }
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

/// Pages the plan down, for "More below".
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
