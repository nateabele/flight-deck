import SwiftUI

// MARK: - The airfield behind the plan

/// The welcome screen's airfield seen past the paper, so the place stays the same.
struct StageScene: View, Animatable {
    var sky: WelcomeScene.Sky
    var takeoff: Double
    var clock: Double
    var hasPlane: Bool

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get { .init(.init(sky.night, sky.dawn), .init(sky.day, takeoff)) }
        set {
            sky = .init(night: newValue.first.first, dawn: newValue.first.second, day: newValue.second.first)
            takeoff = newValue.second.second
        }
    }

    /// The ground's height, from the bottom of the picture.
    static func ground(in height: CGFloat) -> CGFloat { min(132, height * 0.3) }

    var body: some View {
        Canvas { context, size in
            let horizon = size.height - Self.ground(in: size.height)
            var field = Airfield(sky: sky, takeoff: takeoff, clock: clock)
            field.runway = min(size.width * 0.27, 150)
            field.plane = 0.6
            field.sun = (0.86, nil)
            // Where the paper leaves them a margin to drift through.
            field.clouds = [(0.16, 0.03, 0.36, 2.2), (0.62, 0.90, 0.5, 3), (1.16, 0.80, 0.4, 2.4)]
            field.drawSky(context, size, horizon)
            field.drawStars(context, size, horizon)
            field.drawSun(context, size, horizon)
            field.drawClouds(context, size, horizon)
            field.drawHills(context, size, horizon)
            field.drawField(context, size, horizon)
            field.drawRunway(context, size, horizon)
            if hasPlane { field.drawPlane(context, size, horizon) }
        }
        .accessibilityHidden(true)
    }
}

/// The scene with the paper on it.
struct StageAirfield: View {
    @ObservedObject var stage: GuideStage
    let rows: [StageRow]
    let canTalk: Bool
    let hasProduct: Bool
    let sky: WelcomeScene.Sky
    let width: CGFloat
    @Binding var isOverflowing: Bool
    let scroll: StageScroll
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.stageScale) private var scale
    /// Where the paper ends, and the picture. The paper hugs its words, so this is measured.
    @State private var paper: CGFloat = 0
    @State private var floor: CGFloat = 0
    @State private var takeoff = 0.0

    var body: some View {
        ZStack(alignment: .top) {
            TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { timeline in
                StageScene(sky: sky, takeoff: takeoff,
                           clock: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600),
                           // Half a plane sticking out from under the paper is worse than none.
                           hasPlane: floor - paper > 104)
            }
            StagePaper(stage: stage, rows: rows, canTalk: canTalk, width: min(width - 44, 560 * scale),
                       isOverflowing: $isOverflowing, scroll: scroll, cursor: cursor, act: act)
                .frame(maxWidth: 560 * scale)
                .padding(.horizontal, 22)
                .padding(.top, hasProduct ? 62 : 30)
                .padding(.bottom, 24)
                .background { Measured(key: PaperBottom.self) { $0.maxY - 24 } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .top) { if hasProduct { toProduct } }
        .background { Measured(key: SceneBottom.self) { $0.maxY } }
        .coordinateSpace(name: "stage-scene")
        .onPreferenceChange(PaperBottom.self) { paper = $0 }
        .onPreferenceChange(SceneBottom.self) { floor = $0 }
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 1.2), value: sky)
        .onAppear { takeoff = hasLeft ? 1 : 0 }
        .onChange(of: hasLeft) {
            withAnimation(reduceMotion || !hasLeft ? nil : .easeIn(duration: FirstRunSheet.departure)) { takeoff = hasLeft ? 1 : 0 }
        }
    }

    private var hasLeft: Bool { stage.approval == .approved }

    private var toProduct: some View {
        StageBar {
            StageBarButton("See it running", symbol: "play.fill", isOn: cursor == .toPlan) { act(.toPlan) }
            Spacer()
        }
    }

    /// Day, as the answer "No" left it. In dark mode the night goes as the plan fills in.
    @MainActor
    static func sky(_ stage: GuideStage, isDark: Bool) -> WelcomeScene.Sky {
        guard isDark else { return .day }
        guard stage.approval != .approved else { return .dawn }
        let five = stage.plan.filter { $0.kind != .other }
        let done = Double(five.filter { !$0.isEmpty }.count) / Double(max(five.count, 1))
        return .init(night: 1 - 0.6 * done, dawn: 0.6 * done, day: 0)
    }
}

private protocol StageEdge: PreferenceKey where Value == CGFloat {}
extension StageEdge {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct PaperBottom: StageEdge {}
private struct SceneBottom: StageEdge {}

private struct Measured<Edge: StageEdge>: View {
    let key: Edge.Type
    let value: (CGRect) -> CGFloat

    var body: some View {
        GeometryReader { room in Color.clear.preference(key: key, value: value(room.frame(in: .named("stage-scene")))) }
    }
}

// MARK: - In flight

/// The plane on its way while the agent works, where the keys were: something is going on, and none of it
/// is for the person to do.
struct StageFlight: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
            let clock = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
            Canvas { context, size in
                let horizon = size.height + 4, bob = sin(clock * 1.7) * 2
                var field = Airfield(sky: colorScheme == .dark ? .resting : .day, takeoff: 0, clock: -clock)
                field.sun = (0.82, 0.5)
                field.drawSky(context, size, horizon)
                field.drawStars(context, size, horizon)
                // Clouds pass the plane, which is how it is seen to move: a lap is the strip and one cloud.
                for (start, y, scale, speed) in [(0.15, 0.16, 0.30, 26.0), (0.62, 0.50, 0.42, 40.0), (0.95, 0.10, 0.24, 18.0)] {
                    let lap = size.width + 150, x = (start * lap - clock * speed).truncatingRemainder(dividingBy: lap)
                    field.drawCloud(context, at: CGPoint(x: (x < 0 ? x + lap : x) - 90, y: y * size.height), scale: scale)
                }
                let plane = CGPoint(x: size.width * 0.46, y: size.height * 0.5 + bob)
                context.fill(Path { p in
                    p.move(to: CGPoint(x: plane.x - 6, y: plane.y - 2.5))
                    p.addLine(to: CGPoint(x: -4, y: plane.y + 4))
                    p.addLine(to: CGPoint(x: -4, y: plane.y + 10))
                    p.addLine(to: CGPoint(x: plane.x - 6, y: plane.y + 3.5))
                    p.closeSubpath()
                }, with: .linearGradient(Gradient(colors: [.white.opacity(0), .white.opacity(0.9)]), startPoint: .zero, endPoint: CGPoint(x: plane.x, y: 0)))
                var turned = context
                turned.translateBy(x: plane.x, y: plane.y)
                turned.rotate(by: .degrees(72))
                field.drawPaperPlane(turned, at: .zero, scale: 0.3)
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 1.5))
        .accessibilityHidden(true)
    }
}
