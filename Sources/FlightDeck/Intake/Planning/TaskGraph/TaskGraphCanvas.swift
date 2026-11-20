import AppKit
import FleetKit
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

    static func color(_ tone: TaskSet.Tone) -> Color? {
        switch tone {
        case .none: nil
        case .added: added
        case .removed: removed
        case .changed: changed
        case .revised: revised
        }
    }
}

/// The task graph: a band per wave, typed edges, a card per task, pan, zoom and a minimap.
/// Every drawn point goes through the one camera transform, so cards and lines cannot drift apart.
///
/// In review (`editing`, spec §7.4) each card has a handle on its right edge: dragging it onto
/// another card makes the first depend on the second, and a refusal snaps back with the reason.
/// A click on a line selects that edge, which Delete removes (`TaskViews`).
struct TaskGraphCanvas: View {
    let set: TaskSet
    let layout: TaskGraphLayout
    @Binding var state: TaskViewState
    /// A host increments this to ask for zoom-to-fit (the toolbar button).
    var fitRequest = 0
    /// Review only.
    var editing: TaskEditActions? = nil
    /// The plan's ETA: each card's estimate badge and each band's wave span.
    var eta: TaskETA? = nil

    /// Below this scale a card shows its title only.
    static let titleOnlyBelow: CGFloat = 0.55
    static let scaleRange: ClosedRange<CGFloat> = 0.04...4
    private static let minimapSize = CGSize(width: 160, height: 100)
    /// Room above the bands for their "Wave n" labels, over the estimate capsules on the cards' top edge.
    private static let labelHeight: CGFloat = 34
    /// How near a click must land to a line to pick it, and to a handle to grab it, in screen points.
    static let edgeTolerance: CGFloat = 6
    static let handleRadius: CGFloat = 9
    /// How long a refused link's reason stays up.
    static let calloutDuration = Duration.seconds(3)
    /// How much one point of ⌘-scroll zooms: 100 points doubles or halves the scale about 2.7 times.
    static let scrollZoomRate: CGFloat = 0.01
    /// How far inside the edges a focused card must sit before the camera leaves it alone.
    static let followMargin: CGFloat = 24

    @State private var camera = DAGCamera(scale: 1, center: .zero)
    @State private var fittedHash: Int?
    @State private var derived = Derived(dimmed: [], critical: [], chain: nil)
    @GestureState private var panTranslation: CGSize = .zero
    @GestureState private var pinch: Pinch?
    /// The camera the accessibility frames use: the camera once it has stopped moving, so a pan
    /// or a scroll does not rebuild a frame per card on every tick. A fit or a follow is one
    /// jump, and sets it at once.
    @State private var restingCamera = DAGCamera(scale: 1, center: .zero)
    /// `searchKey(set)`, worked out when the set changes rather than on every gesture tick.
    @State private var searched = 0
    /// The last set change dropped a task in review: the Dropped filter turning on next is the
    /// review showing that ghost, not the user, and keeps the camera.
    @State private var droppedJustNow = false
    /// A dependency being dragged out of a card's handle, in view points.
    @GestureState private var link: LinkDrag?
    /// Why the last dragged dependency was refused, where it was let go.
    @State private var callout: Callout?

    /// A pinch in progress, anchored where it started.
    private struct Pinch: Equatable {
        var magnification: CGFloat
        var anchor: CGPoint
    }

    private struct LinkDrag: Equatable {
        var source: String
        var location: CGPoint
    }

    private struct Callout: Equatable {
        var id = UUID()
        var message: String
        var at: CGPoint
    }

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let live = displayCamera(viewport: viewport)
            ZStack(alignment: .bottomTrailing) {
                Canvas { context, size in
                    RenderProbe.hit("taskCanvasDraw")
                    TaskViews.signposter.withIntervalSignpost("TaskGraphCanvas.draw") {
                        Self.draw(set: set, layout: layout, state: state, derived: derived, eta: eta,
                                  handles: editing != nil, camera: live, in: &context, size: size)
                    }
                }
                .contentShape(Rectangle())
                .background(CanvasScrollCatcher { scroll($0, viewport: viewport) })
                .gesture(dragGesture(viewport: viewport))
                .gesture(magnifyGesture(viewport: viewport))
                .onTapGesture { location in
                    tap(at: live.graphPoint(fromViewPoint: location, viewport: viewport), scale: live.scale)
                }
                .contextMenu {
                    // A selected ghost edge whose tasks are both still in the plan.
                    if let editing, let edge = state.selectedEdge, let op = editing.restorableEdge(edge, in: set) {
                        Button("Restore \(TaskEditActions.noun(edge.kind))") {
                            editing.restoreEdge(op)
                            state.selectedEdge = nil
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityChildren { accessibilityNodes(camera: restingCamera, viewport: viewport) }

                if let link { rubberBand(link, camera: live, viewport: viewport) }
                if let callout { calloutView(callout) }

                minimap(camera: live, viewport: viewport).padding(12)
            }
            .popover(isPresented: dropBinding, attachmentAnchor: .rect(.rect(dropAnchor(camera: live, viewport: viewport))),
                     arrowEdge: .trailing) {
                if let editing, let node = state.pendingDrop.flatMap(set.node) {
                    TaskDropConfirmation(editing: editing, node: node) { state.pendingDrop = nil }
                }
            }
            .task(id: callout?.id) {
                guard let shown = callout?.id, (try? await Task.sleep(for: Self.calloutDuration)) != nil,
                      callout?.id == shown else { return }
                callout = nil
            }
            .task(id: camera) {
                guard (try? await Task.sleep(for: .milliseconds(150))) != nil else { return }
                restingCamera = camera
            }
            // In review a topology change keeps the camera, so coming back from Board or Outline
            // fits what this set lays out now, not the layout left over from the last Graph.
            .onAppear { fit(viewport, to: editing == nil ? layout : freshLayout) }
            .onChange(of: set, initial: true) { old, new in
                searched = Self.searchKey(new)
                droppedJustNow = editing != nil && TaskViews.droppedCount(new) > TaskViews.droppedCount(old)
            }
            .onChange(of: filters) { old, new in
                defer { droppedJustNow = false }
                // Outside review the new layout refits when it lands.
                guard editing != nil, Self.filterChangeRefits(from: old, to: new, afterDrop: droppedJustNow) else { return }
                fit(viewport, to: freshLayout)
            }
            .onChange(of: derivedKey, initial: true) { _, _ in derived = Derived(set, state: state) }
            .onChange(of: layout.topologyHash) { _, _ in
                if Self.shouldRefit(fitted: fittedHash, editing: editing != nil) { fit(viewport) }
            }
            .onChange(of: state.focus) { _, id in follow(id, viewport: viewport) }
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
        /// The searched text, only while there is a search: a rename can move a task in or out of it.
        var searched: Int
        var focus: String?
        var selection: Set<String>
        var search: String
        var showCriticalPath: Bool
    }

    private var derivedKey: DerivedKey {
        DerivedKey(topology: layout.topologyHash, searched: state.search.isEmpty ? 0 : searched,
                   focus: state.focus, selection: state.selection,
                   search: state.search, showCriticalPath: state.showCriticalPath)
    }

    /// What `TaskViewState.matches` reads from each task.
    static func searchKey(_ set: TaskSet) -> Int {
        var hasher = Hasher()
        for node in set.nodes {
            hasher.combine(node.id)
            hasher.combine(node.releasedID)
            hasher.combine(node.title)
            hasher.combine(node.labels)
        }
        return hasher.finalize()
    }

    struct Derived {
        var dimmed: Set<String>
        var critical: Set<Set<String>>
        var chain: Set<String>?
        /// The selection with what it waits on, and with what needs it: the two sides of the
        /// chain, whose lines light blue and purple as the phone's do.
        var upstream: Set<String> = []
        var downstream: Set<String> = []

        init(dimmed: Set<String>, critical: Set<Set<String>>, chain: Set<String>?) {
            self.dimmed = dimmed; self.critical = critical; self.chain = chain
        }

        init(_ set: TaskSet, state: TaskViewState) {
            self.init(dimmed: state.dimmed(set), critical: state.showCriticalPath ? TaskGraphCanvas.criticalEdges(set) : [],
                      chain: TaskGraphCanvas.focusChain(set, state: state))
            let roots = state.focus.map { [$0] } ?? Array(state.selection)
            for root in roots {
                upstream.formUnion(set.upstream(of: root)); upstream.insert(root)
                downstream.formUnion(set.downstream(of: root)); downstream.insert(root)
            }
        }
    }

    // MARK: - Camera

    private func displayCamera(viewport: CGSize) -> DAGCamera {
        var live = camera
        if let pinch { live = Self.zoomed(live, by: pinch.magnification, about: pinch.anchor, viewport: viewport) }
        return Self.panned(live, by: panTranslation)
    }

    /// The picture moved by `delta` screen points, as a drag or a scroll moves it.
    static func panned(_ camera: DAGCamera, by delta: CGSize) -> DAGCamera {
        var moved = camera
        moved.center.x -= delta.width / camera.scale
        moved.center.y -= delta.height / camera.scale
        return moved
    }

    /// The scale times `factor`, within `scaleRange`, with the graph point under `viewPoint`
    /// kept under it: a zoom goes toward the pointer, not the middle of the view.
    static func zoomed(_ camera: DAGCamera, by factor: CGFloat, about viewPoint: CGPoint, viewport: CGSize) -> DAGCamera {
        let anchor = camera.graphPoint(fromViewPoint: viewPoint, viewport: viewport)
        let scale = min(max(camera.scale * factor, scaleRange.lowerBound), scaleRange.upperBound)
        return DAGCamera(scale: scale, center: CGPoint(x: anchor.x - (viewPoint.x - viewport.width / 2) / scale,
                                                       y: anchor.y - (viewPoint.y - viewport.height / 2) / scale))
    }

    /// Scroll pans; ⌘-scroll zooms about the pointer, scrolling up to zoom in.
    private func scroll(_ scroll: CanvasScroll, viewport: CGSize) {
        camera = scroll.zooms
            ? Self.zoomed(camera, by: exp(scroll.delta.height * Self.scrollZoomRate), about: scroll.location, viewport: viewport)
            : Self.panned(camera, by: scroll.delta)
    }

    /// A camera at the same scale centred on `rect`, or nil when `rect` is already on screen
    /// (inside the viewport less `followMargin`).
    static func following(_ camera: DAGCamera, rect: CGRect, viewport: CGSize) -> DAGCamera? {
        let shown = CGRect(origin: .zero, size: viewport).insetBy(dx: followMargin, dy: followMargin)
        guard !shown.contains(rect.applying(camera.transform(viewport: viewport))) else { return nil }
        return DAGCamera(scale: camera.scale, center: CGPoint(x: rect.midX, y: rect.midY))
    }

    /// The arrow keys and the inspector's links can focus a task off screen: bring it into view.
    private func follow(_ id: String?, viewport: CGSize) {
        guard let id, let rect = layout.positions[id], let moved = Self.following(camera, rect: rect, viewport: viewport) else { return }
        camera = moved
        restingCamera = moved
    }

    /// A drag pans, unless it starts on a card's handle in review: then it draws a dependency.
    private func dragGesture(viewport: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($panTranslation) { value, pan, _ in
                if handle(at: value.startLocation, viewport: viewport) == nil { pan = value.translation }
            }
            .updating($link) { value, link, _ in
                if let source = handle(at: value.startLocation, viewport: viewport) {
                    link = LinkDrag(source: source, location: value.location)
                }
            }
            .onEnded { value in
                if let source = handle(at: value.startLocation, viewport: viewport) {
                    finishLink(from: source, at: value.location, viewport: viewport)
                } else {
                    camera = Self.panned(camera, by: value.translation)
                }
            }
    }

    /// A pinch zooms about where it started.
    private func magnifyGesture(viewport: CGSize) -> some Gesture {
        MagnifyGesture()
            .updating($pinch) { value, pinch, _ in pinch = Pinch(magnification: value.magnification, anchor: value.startLocation) }
            .onEnded { value in
                camera = Self.zoomed(camera, by: value.magnification, about: value.startLocation, viewport: viewport)
            }
    }

    /// The Related and Dropped filters, which change what the layout holds.
    struct Filters: Equatable {
        var related: Bool
        var dropped: Bool
    }

    private var filters: Filters { Filters(related: state.showRelated, dropped: state.showDropped) }

    /// In review, a filter the user changed refits, as a new layout outside review does. The one
    /// exception is the review turning Dropped on to show the ghost of a drop just made.
    static func filterChangeRefits(from old: Filters, to new: Filters, afterDrop: Bool) -> Bool {
        !(afterDrop && new == Filters(related: old.related, dropped: true) && !old.dropped)
    }

    /// The layout the host is about to hand in for the current set and filters (about 6 ms at
    /// 150 tasks), for a fit that must not wait for it.
    private var freshLayout: TaskGraphLayout {
        TaskGraphLayout.make(set, showRelated: state.showRelated, showDropped: state.showDropped)
    }

    /// The layout's bounds plus the wave labels above them.
    private static func fitRect(_ layout: TaskGraphLayout) -> CGRect {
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

    /// Whether a change of the layout's topology should zoom to fit. Before the first fit, always.
    /// After it, only outside review: there every change is the user's own (a link, a drop, a
    /// restore, an undo), and a refit would throw away the place they zoomed in to.
    static func shouldRefit(fitted: Int?, editing: Bool) -> Bool { fitted == nil || !editing }

    /// Only a real fit counts as fitted: at zero size `fittedHash` stays nil, so the first real size fits.
    private func fit(_ viewport: CGSize, to layout: TaskGraphLayout? = nil) {
        let layout = layout ?? self.layout
        guard let fitted = Self.fittedCamera(camera, to: Self.fitRect(layout), viewport: viewport) else {
            fittedHash = nil
            if layout.positions.isEmpty { camera = DAGCamera(scale: 1, center: .zero) }
            return
        }
        fittedHash = layout.topologyHash
        camera = fitted
        restingCamera = fitted
    }

    // MARK: - Interaction

    /// A card selects; off the cards, in review, a line within reach selects its edge.
    private func tap(at point: CGPoint, scale: CGFloat) {
        if let id = layout.node(at: point) {
            select(id, extend: NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift))
            return
        }
        state.selection = []
        state.focus = nil
        state.selectedEdge = editing == nil ? nil : layout.edge(near: point, tolerance: Self.edgeTolerance / scale)
    }

    private func select(_ id: String, extend: Bool) { state.select(id, extend: extend) }

    /// The card whose handle is under `viewPoint`, in review only, and only while cards are big
    /// enough to show their handles (`titleOnlyBelow`).
    private func handle(at viewPoint: CGPoint, viewport: CGSize) -> String? {
        guard editing != nil, Self.showsHandles(scale: camera.scale) else { return nil }
        return Self.handle(at: camera.graphPoint(fromViewPoint: viewPoint, viewport: viewport), in: set, layout: layout,
                           tolerance: Self.handleRadius / camera.scale)
    }

    /// The live card whose right-edge handle is within `tolerance` of `point` (graph units).
    static func handle(at point: CGPoint, in set: TaskSet, layout: TaskGraphLayout, tolerance: CGFloat) -> String? {
        set.nodes.first { node in
            guard !node.isDropped, let rect = layout.positions[node.id] else { return false }
            let h = handlePoint(rect)
            return hypot(point.x - h.x, point.y - h.y) <= tolerance
        }?.id
    }

    /// Zoomed out to titles only, a card is too small for a handle to be grabbed, or seen.
    static func showsHandles(scale: CGFloat) -> Bool { scale >= titleOnlyBelow }

    /// On the right edge, below the middle: the middle is where the lines into the card land.
    static func handlePoint(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.maxX, y: rect.maxY - 13) }

    /// The card a dependency dragged from `source` would land on: any other live card.
    private func linkTarget(_ source: String, at viewPoint: CGPoint, camera: DAGCamera, viewport: CGSize) -> TaskSet.Node? {
        guard let id = layout.node(at: camera.graphPoint(fromViewPoint: viewPoint, viewport: viewport)), id != source,
              let node = set.node(id), !node.isDropped else { return nil }
        return node
    }

    private func finishLink(from source: String, at viewPoint: CGPoint, viewport: CGSize) {
        guard let editing, let target = linkTarget(source, at: viewPoint, camera: camera, viewport: viewport) else { return }
        if let error = editing.addEdge(from: source, to: target.id, kind: .blocks) {
            callout = Callout(message: error.message, at: viewPoint)
        }
    }

    private var dropBinding: Binding<Bool> {
        Binding(get: { editing != nil && state.pendingDrop.flatMap(set.node) != nil },
                set: { if !$0 { state.pendingDrop = nil } })
    }

    /// The card waiting on its drop's answer, where the popover points.
    private func dropAnchor(camera: DAGCamera, viewport: CGSize) -> CGRect {
        guard let id = state.pendingDrop, let rect = layout.positions[id] else {
            return CGRect(x: viewport.width / 2, y: viewport.height / 2, width: 1, height: 1)
        }
        return rect.applying(camera.transform(viewport: viewport))
    }

    // MARK: - Dragging a dependency

    /// The band from the handle to the pointer, an arrow at the task depended on (as the edges
    /// draw it), that task ringed, and which way the dependency goes.
    private func rubberBand(_ link: LinkDrag, camera: DAGCamera, viewport: CGSize) -> some View {
        let transform = camera.transform(viewport: viewport)
        let start = layout.positions[link.source].map { Self.handlePoint($0).applying(transform) } ?? link.location
        let target = linkTarget(link.source, at: link.location, camera: camera, viewport: viewport)
        let ring = target.flatMap { layout.positions[$0.id] }?.applying(transform)
        return ZStack {
            Canvas { context, _ in
                var band = Path()
                band.move(to: start)
                band.addLine(to: link.location)
                context.stroke(band, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 4]))
                context.fill(Self.arrowhead(tip: link.location, from: start, size: 10), with: .color(.accentColor))
                if let ring {
                    context.stroke(RoundedRectangle(cornerRadius: 10).path(in: ring.insetBy(dx: -3, dy: -3)),
                                   with: .color(.accentColor), lineWidth: 2.5)
                }
            }
            Text(Self.linkLabel(target: target?.title))
                .font(.caption)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.regularMaterial, in: Capsule())
                .fixedSize()
                .position(x: link.location.x, y: link.location.y - 22)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func linkLabel(target: String?) -> String {
        target.map { "Depends on \($0)" } ?? "Drop on the task this one depends on"
    }

    private func calloutView(_ callout: Callout) -> some View {
        Text(callout.message)
            .font(.callout)
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: 320)
            .fixedSize(horizontal: false, vertical: true)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.6)))
            .position(x: callout.at.x, y: callout.at.y - 30)
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityIdentifier("task-graph-callout")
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
                    .accessibilityActions {
                        if editing != nil, node.opIndex != nil, !node.isDropped {
                            Button("Drop Task…") { state.pendingDrop = node.id }
                        }
                    }
            }
        }
    }

    /// "title, id, origin, status, wave n" (1-based), then its drift. No id for a task not yet
    /// created, and no origin for an existing task.
    static func accessibilityLabel(_ node: TaskSet.Node) -> String {
        let origin = originWord(node.origin)?.lowercased()
        return ([node.title, TaskItemStyle.shownID(node), origin, node.isAgentBlocked ? "blocked, waiting on you" : statusWord(node.status), "wave \(node.wave + 1)", driftBadge(node.drift)?.text.lowercased()]
            .compactMap { $0 }).joined(separator: ", ")
    }

    /// A card's short word for how the plan touches the task; nil for one it leaves alone.
    static func originWord(_ origin: TaskSet.Origin) -> String? {
        switch origin {
        case .new: "New"
        case .followUp: "Follow-up"
        case .edit: "Edit"
        case .reopen: "Reopen"
        case .existing: nil
        }
    }

    /// The Board's and Outline's drift badge, as the cards show it.
    static func driftBadge(_ drift: OpDrift?) -> (text: String, color: Color)? {
        switch drift {
        case nil, .holds?: nil
        case .drifted?: ("Drifted", .orange)
        case .impossible?: ("Can't apply", .red)
        }
    }

    /// The capsules on a full-size card's top edge (spec §6.1): its origin, then its drift, then
    /// its estimate, orange once the task has run past it.
    static func cardBadges(_ node: TaskSet.Node, eta: ETAFormat.Badge? = nil) -> [(text: String, color: Color)] {
        var out: [(text: String, color: Color)] = []
        if let origin = originWord(node.origin) { out.append((origin, outlineColor(node) ?? .secondary)) }
        if let drift = driftBadge(node.drift) { out.append(drift) }
        if node.isAgentBlocked { out.append(("Blocked", BlockedSection.tint)) }
        if let eta { out.append(etaBadge(eta)) }
        return out
    }

    /// An estimate's capsule: orange when overrun, else as quiet as the Board's.
    static func etaBadge(_ badge: ETAFormat.Badge) -> (text: String, color: Color) {
        (badge.text, badge.overrun ? .orange : .secondary)
    }

    /// A band's label: "Wave 2 · ~40m" with an ETA, else "Wave 2". `wave` is the raw `TaskSet` wave.
    static func bandLabel(_ wave: Int, eta: TaskETA?) -> String {
        eta?.waveLabel(wave) ?? "Wave \(wave + 1)"
    }

    /// The status dot: red while the task's agent waits on a person, else the status's colour.
    static func dotColor(_ node: TaskSet.Node) -> Color {
        node.isAgentBlocked ? BlockedSection.tint : statusColor(node.status)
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

    static func statusColor(_ status: TaskSet.Status) -> Color {
        switch status {
        case .ready: .green
        case .blocked: .orange
        case .inProgress: .blue
        case .done: .gray
        case .deferred, .notReleased: .secondary
        }
    }

    static func outlineColor(_ node: TaskSet.Node) -> Color? {
        if let tone = TaskChangeTone.color(node.tone) { return tone }
        switch node.origin {
        case .edit: return TaskChangeTone.changed
        case .reopen: return .indigo
        default: return nil
        }
    }

    private static func draw(set: TaskSet, layout: TaskGraphLayout, state: TaskViewState, derived: Derived, eta: TaskETA?,
                             handles: Bool, camera: DAGCamera, in context: inout GraphicsContext, size: CGSize) {
        let dimmed = derived.dimmed, critical = derived.critical, chain = derived.chain
        let scale = camera.scale
        let px = 1 / scale   // one screen point, in graph units
        context.concatenate(camera.transform(viewport: size))
        let visible = CGRect(origin: .zero, size: size).applying(camera.transform(viewport: size).inverted()).insetBy(dx: -200, dy: -200)

        // Bands.
        for (index, band) in layout.bands.enumerated() {
            if index.isMultiple(of: 2) { context.fill(Path(band.rect), with: .color(.primary.opacity(0.045))) }
            // Kept readable when zoomed out: the label grows as the graph shrinks.
            let label = Text(bandLabel(band.wave, eta: eta)).font(.system(size: max(13, 11 * px), weight: .semibold)).foregroundStyle(.secondary)
            context.draw(label, at: CGPoint(x: band.rect.midX, y: band.rect.minY - 12), anchor: .bottom)
        }

        // Edges, drawn as a subway map's lines: thick and coloured, a station dot where each
        // meets a card. Waves run left to right, so the side a line leaves from says its
        // direction. With a selection, what it waits on lights blue and what needs it purple,
        // as on the phone; everything else goes quiet.
        // Zoomed out, the plain lines thin and fade so a large graph's bundles do not set
        // solid, and only lit lines keep their stations.
        // Below 1x the lines and stations shrink with the cards (to a floor), so a zoomed-out
        // graph is not all line: `line(w)` is a w-point line at 1x, in graph units.
        let far = scale < titleOnlyBelow
        let weight = min(1, max(scale, 0.35))
        func line(_ w: CGFloat) -> CGFloat { max(w * weight, 0.75) * px }
        var stations: [Station.Key: Station] = [:]
        var lit: [(Path, Color, StrokeStyle)] = []
        for route in layout.routes where route.points.count >= 2 {
            let edge = route.edge
            if edge.kind == .related && !state.showRelated { continue }
            let path = smoothPath(route.points)
            if !path.boundingRect.insetBy(dx: -20, dy: -20).intersects(visible) { continue }
            let isCritical = edge.kind == .blocks && !edge.isDropped && critical.contains([edge.from, edge.to])
            var width: CGFloat = edge.kind == .parentChild ? 2 : 3
            var color: Color = edge.kind == .blocks ? Color(nsColor: .systemGray) : .gray.opacity(0.6)
            var rank = 1
            if chain != nil {
                if derived.upstream.contains(edge.from) && derived.upstream.contains(edge.to) {
                    color = .blue; width = 4; rank = 2
                } else if derived.downstream.contains(edge.from) && derived.downstream.contains(edge.to) {
                    color = .purple; width = 4; rank = 2
                } else {
                    color = color.opacity(0.18); rank = 0
                }
            } else if isCritical {
                color = .accentColor; width = 4; rank = 2
            } else {
                color = color.opacity(far ? 0.4 : 0.7)
            }
            if edge.isDropped { color = color.opacity(0.4) }
            if edge == state.selectedEdge { width = 5; color = .accentColor; rank = 3 }
            var style = StrokeStyle(lineWidth: line(width), lineCap: .round, lineJoin: .round)
            if edge.kind == .related { style.dash = [line(1), line(5)]; style.lineWidth = line(2) }
            else if edge.isHeld { style.dash = [line(8), line(5)] }
            // Lit lines go on top of the rest, so a bundle never buries them.
            if rank >= 2 { lit.append((path, color, style)) } else { context.stroke(path, with: .color(color), style: style) }
            if far && rank < 2 { continue }
            for end in [route.points[0], route.points[route.points.count - 1]] {
                let key = Station.Key(x: end.x, y: end.y)
                if (stations[key]?.rank ?? -1) < rank { stations[key] = Station(point: end, color: color, rank: rank) }
            }
        }
        for (path, color, style) in lit { context.stroke(path, with: .color(color), style: style) }

        // Nodes.
        let titleOnly = scale < titleOnlyBelow
        for node in set.nodes {
            guard let rect = layout.positions[node.id], rect.intersects(visible) else { continue }
            drawNode(node, rect: rect, titleOnly: titleOnly, px: px, selected: state.selection.contains(node.id),
                     focused: state.focus == node.id, dimmed: dimmed.contains(node.id), estimate: eta?.badge(node), in: &context)
        }

        // Stations, over the cards' edges: one per card side the lines meet, in the brightest
        // line's colour.
        let background = Color(nsColor: .controlBackgroundColor)
        for station in stations.values {
            let point = station.point
            let r = max(5 * weight, 2.5) * px
            let dot = CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r)
            context.fill(Path(ellipseIn: dot), with: .color(background))
            context.stroke(Path(ellipseIn: dot), with: .color(station.color), lineWidth: line(station.rank >= 2 ? 3 : 2.5))
        }

        for node in set.nodes {
            guard let rect = layout.positions[node.id], rect.intersects(visible) else { continue }
            if handles && !titleOnly && !node.isDropped {
                let h = handlePoint(rect)
                let dot = CGRect(x: h.x - 4.5 * px, y: h.y - 4.5 * px, width: 9 * px, height: 9 * px)
                context.fill(Path(ellipseIn: dot), with: .color(Color(nsColor: .controlBackgroundColor)))
                context.stroke(Path(ellipseIn: dot), with: .color(.accentColor), lineWidth: 1.5 * px)
            }
        }
    }

    /// A line's end on a card: the colour of the brightest line meeting there.
    private struct Station {
        struct Key: Hashable { var x: CGFloat; var y: CGFloat }
        var point: CGPoint; var color: Color; var rank: Int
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
                                 focused: Bool, dimmed: Bool, estimate: ETAFormat.Badge?, in context: inout GraphicsContext) {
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
                // Too small for the badges: a dot on the corner, a fixed size on screen, says it drifted.
                if let drift = node.isAgentBlocked ? (text: "Blocked", color: BlockedSection.tint) : driftBadge(node.drift) {
                    let dot = CGRect(x: rect.maxX - 6 * px, y: rect.minY - 6 * px, width: 12 * px, height: 12 * px)
                    layer.fill(Path(ellipseIn: dot), with: .color(drift.color))
                    layer.stroke(Path(ellipseIn: dot), with: .color(Color(nsColor: .controlBackgroundColor)), lineWidth: 1.5 * px)
                }
            } else {
                layer.fill(Path(ellipseIn: CGRect(x: rect.minX + 9, y: rect.minY + 11, width: 8, height: 8)),
                           with: .color(dotColor(node)))
                let title = Text(node.title).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                layer.draw(layer.resolve(title), in: CGRect(x: rect.minX + 22, y: rect.minY + 6, width: rect.width - 30, height: 30))
                let sub = Text(subline(node)).font(.system(size: 10)).foregroundStyle(.secondary)
                layer.draw(layer.resolve(sub), in: CGRect(x: rect.minX + 10, y: rect.maxY - 18, width: rect.width - 20, height: 14))
                if struck { strike(CGRect(x: rect.minX + 22, y: rect.minY, width: rect.width - 30, height: 0), y: rect.minY + 14, px: px, in: &layer) }
                drawBadges(cardBadges(node, eta: estimate), rightOf: rect, in: &layer)
            }
        }
        if opacity == 1 { paint(&context) } else { context.drawLayer { layer in layer.opacity = opacity; paint(&layer) } }
        if selected || focused {
            let ring = RoundedRectangle(cornerRadius: 10).path(in: rect.insetBy(dx: -3, dy: -3))
            context.stroke(ring, with: .color(.accentColor), lineWidth: (focused ? 3 : 2) * px)
        }
    }

    /// "id · P2 · task · status · holder", the holder cut short so a long name stays on the card's
    /// one line. No id for a task not yet created: its "New" badge says what it is.
    static func subline(_ node: TaskSet.Node) -> String {
        let holder = node.holder.map { $0.count > 14 ? String($0.prefix(13)) + "…" : $0 }
        return [TaskItemStyle.shownID(node), node.priority.map { "P\($0)" }, node.type,
                node.isAgentBlocked ? "blocked" : statusWord(node.status), holder]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Small capsules sitting on the card's top edge, right-aligned, like a tab.
    private static func drawBadges(_ badges: [(text: String, color: Color)], rightOf rect: CGRect, in context: inout GraphicsContext) {
        var maxX = rect.maxX - 10
        for badge in badges.reversed() {
            let text = context.resolve(Text(badge.text).font(.system(size: 9, weight: .semibold)).foregroundStyle(badge.color))
            let size = text.measure(in: CGSize(width: rect.width, height: 20))
            let capsule = CGRect(x: maxX - size.width - 10, y: rect.minY - 7, width: size.width + 10, height: 14)
            let shape = Capsule().path(in: capsule)
            context.fill(shape, with: .color(Color(nsColor: .controlBackgroundColor)))
            context.fill(shape, with: .color(badge.color.opacity(0.14)))
            context.stroke(shape, with: .color(badge.color.opacity(0.5)), lineWidth: 0.75)
            context.draw(text, at: CGPoint(x: capsule.midX, y: capsule.midY))
            maxX = capsule.minX - 4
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
