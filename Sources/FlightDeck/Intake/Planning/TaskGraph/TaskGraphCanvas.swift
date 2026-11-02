import AppKit
import IntakeKit
import SwiftUI

/// The colours Task Changes marks a task with. Green and red are the plan editor's additions
/// and removals; changed is orange, the round-changed colour the board uses for an exception.
enum TaskChangeTone {
    static let added = Color.green
    static let removed = Color.red
    static let changed = Color.orange
    /// A task a Revise round changed.
    static let revised = Color.purple

    static func color(_ kind: TaskGraphDiff.Kind) -> Color {
        switch kind {
        case .added: added
        case .removed: removed
        case .changed: changed
        }
    }

    static func color(_ tone: TaskSet.Tone) -> Color? {
        switch tone {
        case .none: nil
        case .added: added
        case .removed: removed
        case .changed: changed
        case .revised: revised
        }
    }

    static func word(_ kind: TaskGraphDiff.Kind) -> String {
        switch kind {
        case .added: "Added"
        case .removed: "Removed"
        case .changed: "Changed"
        }
    }
}

/// The task graph: a band per wave, typed edges, a card per task, pan, zoom and a minimap.
/// Every drawn point goes through the one camera transform, so cards and lines cannot drift apart.
struct TaskGraphCanvas: View {
    let set: TaskSet
    let layout: TaskGraphLayout
    @Binding var state: TaskViewState
    /// A host increments this to ask for zoom-to-fit (the toolbar button).
    var fitRequest = 0

    /// Below this scale a card shows its title only.
    static let titleOnlyBelow: CGFloat = 0.55
    private static let scaleRange: ClosedRange<CGFloat> = 0.04...4
    private static let minimapSize = CGSize(width: 160, height: 100)
    /// Room above the bands for their "Wave n" labels.
    private static let labelHeight: CGFloat = 26

    @State private var camera = DAGCamera(scale: 1, center: .zero)
    @State private var fittedHash: Int?
    @State private var derived = Derived(dimmed: [], critical: [], chain: nil)
    @GestureState private var panTranslation: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let live = displayCamera(viewport: viewport)
            ZStack(alignment: .bottomTrailing) {
                Canvas { context, size in
                    Self.draw(set: set, layout: layout, state: state, dimmed: derived.dimmed, critical: derived.critical, chain: derived.chain,
                              camera: live, in: &context, size: size)
                }
                .contentShape(Rectangle())
                .gesture(panGesture)
                .gesture(magnifyGesture)
                .onTapGesture { location in
                    tap(at: live.graphPoint(fromViewPoint: location, viewport: viewport))
                }
                .accessibilityElement(children: .contain)
                .accessibilityChildren { accessibilityNodes(camera: live, viewport: viewport) }

                minimap(camera: live, viewport: viewport).padding(12)
            }
            .onAppear { fit(viewport) }
            .onChange(of: derivedKey, initial: true) { _, _ in derived = Derived(set, state: state) }
            .onChange(of: layout.topologyHash) { _, _ in fit(viewport) }
            .onChange(of: fitRequest) { _, _ in fit(viewport) }
            .onChange(of: viewport) { _, new in if fittedHash == nil { fit(new) } }
        }
        .accessibilityIdentifier("task-graph-canvas")
    }

    // MARK: - Derived

    /// What the picture's dimming, critical path and focus chain depend on, so they are worked
    /// out when one of these changes and not on every pan or zoom tick.
    private struct DerivedKey: Equatable {
        var topology: Int
        var focus: String?
        var selection: Set<String>
        var search: String
        var showCriticalPath: Bool
    }

    private var derivedKey: DerivedKey {
        DerivedKey(topology: layout.topologyHash, focus: state.focus, selection: state.selection,
                   search: state.search, showCriticalPath: state.showCriticalPath)
    }

    struct Derived {
        var dimmed: Set<String>
        var critical: Set<Set<String>>
        var chain: Set<String>?

        init(dimmed: Set<String>, critical: Set<Set<String>>, chain: Set<String>?) {
            self.dimmed = dimmed; self.critical = critical; self.chain = chain
        }

        init(_ set: TaskSet, state: TaskViewState) {
            self.init(dimmed: state.dimmed(set), critical: state.showCriticalPath ? TaskGraphCanvas.criticalEdges(set) : [],
                      chain: TaskGraphCanvas.focusChain(set, state: state))
        }
    }

    // MARK: - Camera

    private func displayCamera(viewport: CGSize) -> DAGCamera {
        var live = camera
        live.scale = min(max(live.scale * magnification, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
        live.center.x -= panTranslation.width / live.scale
        live.center.y -= panTranslation.height / live.scale
        return live
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($panTranslation) { value, state, _ in state = value.translation }
            .onEnded { value in
                camera.center.x -= value.translation.width / camera.scale
                camera.center.y -= value.translation.height / camera.scale
            }
    }

    private var magnifyGesture: some Gesture {
        MagnificationGesture()
            .updating($magnification) { value, state, _ in state = value }
            .onEnded { value in
                camera.scale = min(max(camera.scale * value, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
            }
    }

    /// The layout's bounds plus the wave labels above them.
    private var fitRect: CGRect {
        guard !layout.positions.isEmpty else { return .zero }
        var rect = layout.bounds
        rect.origin.y -= Self.labelHeight
        rect.size.height += Self.labelHeight
        return rect.union(layout.bands.map(\.rect).reduce(CGRect.null) { $0.union($1) }.offsetBy(dx: 0, dy: -Self.labelHeight))
    }

    /// A camera showing all of `rect`, or nil when there is nothing to fit or no room yet.
    static func fittedCamera(_ camera: DAGCamera, to rect: CGRect, viewport: CGSize) -> DAGCamera? {
        guard viewport.width > 0, viewport.height > 0, !rect.isEmpty, !rect.isNull else { return nil }
        var fitted = camera.fitting(rect, viewport: viewport, padding: 0.94)
        fitted.scale = min(fitted.scale, 1.25)
        return fitted
    }

    /// Only a real fit counts as fitted: at zero size `fittedHash` stays nil, so the first real size fits.
    private func fit(_ viewport: CGSize) {
        guard let fitted = Self.fittedCamera(camera, to: fitRect, viewport: viewport) else {
            fittedHash = nil
            if layout.positions.isEmpty { camera = DAGCamera(scale: 1, center: .zero) }
            return
        }
        fittedHash = layout.topologyHash
        camera = fitted
    }

    // MARK: - Interaction

    private func tap(at point: CGPoint) {
        guard let id = layout.node(at: point) else {
            state.selection = []
            state.focus = nil
            return
        }
        select(id, extend: NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift))
    }

    private func select(_ id: String, extend: Bool) {
        if extend {
            if state.selection.contains(id) { state.selection.remove(id) } else { state.selection.insert(id) }
            state.focus = state.selection.contains(id) ? id : state.selection.first
        } else {
            state.selection = [id]
            state.focus = id
        }
    }

    // MARK: - Accessibility

    /// One element per card, at the card's place under the live camera.
    private func accessibilityNodes(camera: DAGCamera, viewport: CGSize) -> some View {
        let transform = camera.transform(viewport: viewport)
        return ZStack {
            ForEach(set.nodes.filter { layout.positions[$0.id] != nil }) { node in
                let frame = layout.positions[node.id]!.applying(transform)
                Color.clear
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .accessibilityElement()
                    .accessibilityLabel(Self.accessibilityLabel(node))
                    .accessibilityAddTraits(state.selection.contains(node.id) ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { select(node.id, extend: false) }
            }
        }
    }

    /// "title, id, status, wave n" (1-based).
    static func accessibilityLabel(_ node: TaskSet.Node) -> String {
        "\(node.title), \(node.id), \(statusWord(node.status)), wave \(node.wave + 1)"
    }

    static func statusWord(_ status: TaskSet.Status) -> String {
        switch status {
        case .ready: "ready"
        case .blocked: "blocked"
        case .inProgress: "in progress"
        case .done: "done"
        case .deferred: "deferred"
        case .notReleased: "not released"
        }
    }

    // MARK: - Drawing

    /// The edges on the critical path: consecutive tasks of `criticalPath`, either direction.
    static func criticalEdges(_ set: TaskSet) -> Set<Set<String>> {
        let path = set.criticalPath
        return Set(zip(path, path.dropFirst()).map { [$0, $1] })
    }

    private static func statusColor(_ status: TaskSet.Status) -> Color {
        switch status {
        case .ready: .green
        case .blocked: .orange
        case .inProgress: .blue
        case .done: .gray
        case .deferred, .notReleased: .secondary
        }
    }

    private static func outlineColor(_ node: TaskSet.Node) -> Color? {
        if let tone = TaskChangeTone.color(node.tone) { return tone }
        switch node.origin {
        case .edit: return TaskChangeTone.changed
        case .reopen: return .indigo
        default: return nil
        }
    }

    private static func draw(set: TaskSet, layout: TaskGraphLayout, state: TaskViewState, dimmed: Set<String>,
                             critical: Set<Set<String>>, chain: Set<String>?, camera: DAGCamera, in context: inout GraphicsContext, size: CGSize) {
        let scale = camera.scale
        let px = 1 / scale   // one screen point, in graph units
        context.concatenate(camera.transform(viewport: size))
        let visible = CGRect(origin: .zero, size: size).applying(camera.transform(viewport: size).inverted()).insetBy(dx: -200, dy: -200)

        // Bands.
        for (index, band) in layout.bands.enumerated() {
            if index.isMultiple(of: 2) { context.fill(Path(band.rect), with: .color(.primary.opacity(0.045))) }
            // Kept readable when zoomed out: the label grows as the graph shrinks.
            let label = Text("Wave \(band.wave + 1)").font(.system(size: max(13, 11 * px), weight: .semibold)).foregroundStyle(.secondary)
            context.draw(label, at: CGPoint(x: band.rect.midX, y: band.rect.minY - 4), anchor: .bottom)
        }

        // Edges.
        for route in layout.routes where route.points.count >= 2 {
            let edge = route.edge
            if edge.kind == .related && !state.showRelated { continue }
            let path = smoothPath(route.points)
            if !path.boundingRect.insetBy(dx: -20, dy: -20).intersects(visible) { continue }
            let isCritical = edge.kind == .blocks && !edge.isDropped && critical.contains([edge.from, edge.to])
            var width: CGFloat = edge.kind == .parentChild ? 1 : 1.5
            var color: Color = edge.kind == .blocks ? .primary.opacity(0.55) : .gray.opacity(0.6)
            if isCritical { width = 2.5; color = .accentColor }
            if edge.isDropped { color = color.opacity(0.4) }
            if !isCritical {
                // Quiet by default; with a selection only the focus chain's edges stay full.
                if let chain { if !(chain.contains(edge.from) && chain.contains(edge.to)) { color = color.opacity(0.12) } }
                else { color = color.opacity(0.35) }
            }
            var style = StrokeStyle(lineWidth: width * px, lineCap: .round, lineJoin: .round)
            if edge.kind == .related { style.dash = [1 * px, 4 * px]; style.lineWidth = 1.5 * px }
            else if edge.isHeld { style.dash = [6 * px, 4 * px] }
            context.stroke(path, with: .color(color), style: style)
            if edge.kind == .blocks {
                // The arrow lands on the task depended on, which is where the route starts.
                let tip = route.points[0], next = route.points[1]
                context.fill(arrowhead(tip: tip, from: CGPoint(x: next.x, y: tip.y), size: 9 * px), with: .color(color))
            }
        }

        // Nodes.
        let titleOnly = scale < titleOnlyBelow
        for node in set.nodes {
            guard let rect = layout.positions[node.id], rect.intersects(visible) else { continue }
            drawNode(node, rect: rect, titleOnly: titleOnly, px: px, selected: state.selection.contains(node.id),
                     focused: state.focus == node.id, dimmed: dimmed.contains(node.id), in: &context)
        }
    }

    /// The focus plus everything it depends on and everything depending on it; nil with nothing selected.
    static func focusChain(_ set: TaskSet, state: TaskViewState) -> Set<String>? {
        let roots = state.focus.map { [$0] } ?? Array(state.selection)
        guard !roots.isEmpty else { return nil }
        return roots.reduce(into: Set<String>()) { $0.formUnion(set.upstream(of: $1).union(set.downstream(of: $1)).union([$1])) }
    }

    /// Cubic Béziers with horizontal tangents between consecutive points: lane segments stay
    /// flat and the turns between lanes are smooth.
    private static func smoothPath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for (p, q) in zip(points, points.dropFirst()) {
            let mid = (p.x + q.x) / 2
            path.addCurve(to: q, control1: CGPoint(x: mid, y: p.y), control2: CGPoint(x: mid, y: q.y))
        }
        return path
    }

    private static func arrowhead(tip: CGPoint, from other: CGPoint, size: CGFloat) -> Path {
        let angle = atan2(tip.y - other.y, tip.x - other.x)
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x - size * cos(angle - 0.4), y: tip.y - size * sin(angle - 0.4)))
        path.addLine(to: CGPoint(x: tip.x - size * cos(angle + 0.4), y: tip.y - size * sin(angle + 0.4)))
        path.closeSubpath()
        return path
    }

    private static func drawNode(_ node: TaskSet.Node, rect: CGRect, titleOnly: Bool, px: CGFloat, selected: Bool,
                                 focused: Bool, dimmed: Bool, in context: inout GraphicsContext) {
        var opacity = node.origin == .existing ? 0.45 : 1.0
        if node.isDropped || node.tone == .removed { opacity = min(opacity, 0.6) }
        if dimmed { opacity *= 0.25 }
        func paint(_ layer: inout GraphicsContext) {
            let shape = RoundedRectangle(cornerRadius: 8).path(in: rect)
            let tone = outlineColor(node)
            layer.fill(shape, with: .color(Color(nsColor: .controlBackgroundColor)))
            if let tone, node.tone != .none { layer.fill(shape, with: .color(tone.opacity(0.12))) }
            var outline = StrokeStyle(lineWidth: (tone == nil ? 1 : 2) * px)
            if node.origin == .existing { outline.dash = [5 * px, 3 * px] }
            layer.stroke(shape, with: .color(tone ?? .primary.opacity(0.3)), style: outline)

            let struck = node.isDropped || node.tone == .removed
            if titleOnly {
                let title = Text(node.title).font(.system(size: min(max(17, 9 * px), 22), weight: .medium)).foregroundStyle(.primary)
                layer.draw(layer.resolve(title), in: rect.insetBy(dx: 10, dy: 6))
                if struck { strike(rect.insetBy(dx: 10, dy: 0), y: rect.midY, px: px, in: &layer) }
            } else {
                layer.fill(Path(ellipseIn: CGRect(x: rect.minX + 9, y: rect.minY + 11, width: 8, height: 8)),
                           with: .color(statusColor(node.status)))
                let title = Text(node.title).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                layer.draw(layer.resolve(title), in: CGRect(x: rect.minX + 22, y: rect.minY + 6, width: rect.width - 30, height: 30))
                let sub = Text("\(node.id) · \(statusWord(node.status))").font(.system(size: 10)).foregroundStyle(.secondary)
                layer.draw(layer.resolve(sub), in: CGRect(x: rect.minX + 10, y: rect.maxY - 18, width: rect.width - 20, height: 14))
                if struck { strike(CGRect(x: rect.minX + 22, y: rect.minY, width: rect.width - 30, height: 0), y: rect.minY + 14, px: px, in: &layer) }
            }
        }
        if opacity == 1 { paint(&context) } else { context.drawLayer { layer in layer.opacity = opacity; paint(&layer) } }
        if selected || focused {
            let ring = RoundedRectangle(cornerRadius: 10).path(in: rect.insetBy(dx: -3, dy: -3))
            context.stroke(ring, with: .color(.accentColor), lineWidth: (focused ? 3 : 2) * px)
        }
    }

    private static func strike(_ span: CGRect, y: CGFloat, px: CGFloat, in context: inout GraphicsContext) {
        var line = Path()
        line.move(to: CGPoint(x: span.minX, y: y))
        line.addLine(to: CGPoint(x: span.maxX, y: y))
        context.stroke(line, with: .color(.primary.opacity(0.8)), lineWidth: 1.5 * px)
    }

    // MARK: - Minimap

    /// A fixed overview of the whole graph, with the part on screen outlined.
    private func minimap(camera live: DAGCamera, viewport: CGSize) -> some View {
        let bounds = layout.bounds
        let mini = bounds.isEmpty ? DAGCamera(scale: 1, center: .zero)
            : DAGCamera(scale: 1, center: .zero).fitting(bounds, viewport: Self.minimapSize, padding: 0.85)
        let shown = CGRect(origin: .zero, size: viewport).applying(live.transform(viewport: viewport).inverted())
        return Canvas { context, size in
            let transform = mini.transform(viewport: size)
            for (id, rect) in layout.positions {
                let color: Color = state.selection.contains(id) ? .accentColor : .secondary
                context.fill(Path(rect.applying(transform).insetBy(dx: -0.5, dy: -0.5)), with: .color(color))
            }
            context.stroke(Path(shown.applying(transform)), with: .color(.accentColor), lineWidth: 1)
        }
        .frame(width: Self.minimapSize.width, height: Self.minimapSize.height)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
        .opacity(layout.positions.isEmpty ? 0 : 1)
    }
}
