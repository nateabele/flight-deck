import FleetKit
import SwiftUI
import UIKit
import WebKit

/// Whether a card's files are on the phone yet.
enum VisualBytes {
    case loading, ready, failed
}

/// What a card shows. Never a picture: a card is the revision live, or a neutral placeholder at its
/// shape while it waits (wave 2 stream B).
enum VisualCardState {
    /// The plan names a visual the Mac's list does not carry yet.
    case waiting
    /// Waiting for a web view from the pool, or for its bytes: the title and a spinner.
    case placeholder
    case live
    case failed
    /// The revision has nothing the phone can run.
    case unsupported
}

/// What a visual card decides before any bytes arrive, apart from SwiftUI so it can be tested.
enum VisualBlockStyle {
    /// Used when the Mac did not say (an older Mac, or a kind with no natural shape).
    static let defaultAspect: Double = 16.0 / 9.0
    /// Bounds on a width-over-height the Mac sends, so a one-pixel-tall strip or a skyscraper
    /// cannot make the card absurd.
    static let minAspect: Double = 0.5
    static let maxAspect: Double = 4.0

    /// The card's width over height, from `aspect`, so its frame is the right size before the
    /// page draws and nothing below it moves when it does.
    static func aspect(for ref: WireVisualRef?) -> Double {
        guard let a = ref?.aspect, a.isFinite, a > 0 else { return defaultAspect }
        return min(max(a, minAspect), maxAspect)
    }

    /// Sizes a phone is drawn at, best first: the Mac's names for a phone-width page
    /// (`VisualSize`), and `narrow`, which an agent may write.
    static let phoneSizes = ["phone", "compact", "narrow"]

    /// A phone opens the narrow size when there is one: the wide one is laid out for a desktop. A
    /// phone-width name if the visual has one, else the narrowest of the sizes it lists (by the
    /// width the Mac draws that name at), the first on a tie.
    static func size(for ref: WireVisualRef) -> String? {
        let sizes = ref.sizes ?? []
        if let named = phoneSizes.first(where: sizes.contains) { return named }
        return sizes.enumerated().min { a, b in
            let (wa, wb) = (VisualSizeWidth.width(a.element), VisualSizeWidth.width(b.element))
            return wa != wb ? wa < wb : a.offset < b.offset
        }?.element
    }

    /// An alternate as a ref the card and viewer can run, when the Mac listed its files; nil for a
    /// chip that has nothing to fetch. The wire does not carry an alternate's states and sizes, so
    /// they are those of the primary that its snapshot names say it was drawn at; nothing shows
    /// the snapshots themselves.
    static func ref(opening alternate: WireVisualAlternate, of ref: WireVisualRef) -> WireVisualRef? {
        guard let files = alternate.files, !files.isEmpty else { return nil }
        // Which (state, size) pairs were drawn: the file name is matched against the known names,
        // never split at a hyphen or matched by suffix, since a state or size may contain one.
        let names = Set(files.map(\.path))
        // A manifest that lists none draws as `default` (`VisualSnapshotPlan`).
        let states = ref.states.isEmpty ? ["default"] : ref.states
        let sizes = (ref.sizes ?? []).isEmpty ? ["default"] : ref.sizes!
        func pictured(_ state: String, _ size: String) -> Bool { names.contains("snapshot@\(state)-\(size).png") }
        let statesOut = states.filter { s in sizes.contains { pictured(s, $0) } }
        let sizesOut = sizes.filter { z in states.contains { pictured($0, z) } }
        return WireVisualRef(
            id: ref.id, revision: alternate.revision, kinds: [alternate.kind], alternates: [],
            states: ref.states.isEmpty ? [] : statesOut, sizes: ref.sizes == nil ? nil : sizesOut,
            aspect: ref.aspect, files: files)
    }

    /// The first state is the default (the manifest's own rule).
    static func state(for ref: WireVisualRef) -> String? { ref.states.first }

    /// What the card shows for `ref`, its bytes and whether the pool gave it a web view.
    static func cardState(ref: WireVisualRef?, bytes: VisualBytes, granted: Bool) -> VisualCardState {
        guard let ref else { return .waiting }
        guard ref.files.flatMap(VisualLiveEntry.of) != nil else { return .unsupported }
        switch bytes {
        case .failed: return .failed
        case .loading: return .placeholder
        case .ready: return granted ? .live : .placeholder
        }
    }

    /// Whether a card on screen holds a slot in the pool: only one that can run and has not
    /// failed. A card waiting for its visual, one that opens on the Mac, or a failed one leaves the
    /// slot to a card that will mount a web view.
    static func wantsSlot(ref: WireVisualRef?, bytes: VisualBytes) -> Bool {
        guard let ref, ref.files.flatMap(VisualLiveEntry.of) != nil else { return false }
        return bytes != .failed
    }

    /// The width a card lays a comp's page out at: the width its size names, never narrower than
    /// the card. The page is then scaled to the card, so a desktop comp is the desktop page in
    /// miniature and a phone page fills the card. A diagram's page fits its drawing to whatever box
    /// it is given (its size only caps the drawing's width), so it is laid out at the card's own
    /// width: shrinking a 1280-point page to a card drew a wide flowchart unreadably small.
    static func pageWidth(size: String?, card: CGFloat, diagram: Bool = false) -> CGFloat {
        diagram ? card : max(card, CGFloat(VisualSizeWidth.width(size ?? "default")))
    }
}

/// A plan's `fd-visual` block, inline in the reader: the revision live in a web view from the
/// shared pool, its state and size switches, a filmstrip of its representations, and the caption.
/// Tapping opens the full-screen viewer on what the card shows.
///
/// **The frame is laid out from `ref.aspect` alone.** The page arrives later and lands in space
/// that was already reserved, so the reader does not jump under a thumb. The switch and filmstrip
/// rows are there from the first layout whenever the ref says there is more than one state, size
/// or representation, for the same reason.
///
/// **Never a picture.** Until its view and bytes are ready, the card is a neutral placeholder with
/// the title and a spinner (`VisualCardState`).
struct VisualBlockCard: View {
    let intake: UUID
    let id: String
    let caption: String
    /// nil: the plan names a visual the Mac's list does not carry yet (a `pending` placeholder, or
    /// one that has not landed).
    let ref: WireVisualRef?

    @Environment(\.visualLoader) private var loader
    @Environment(\.visualComps) private var comps
    @Environment(\.visualLivePool) private var poolOverride
    /// This card's place in the pool.
    @State private var card = UUID()
    /// 0 is the primary; n is the n-th alternate.
    @State private var representation = 0
    @State private var selectedState: String?
    @State private var selectedSize: String?
    @State private var bytes: VisualBytes = .loading
    @State private var rules: WKContentRuleList?
    /// The page has loaded; until then the placeholder stays over it.
    @State private var drawn = false
    @State private var viewing = false
    @State private var onScreen = false
    /// The canvas player page of what the card runs, resolved once its files are on the phone (`VisualLoader.playerPage`).
    @State private var playerPage: String?

    private static let chipHeight: CGFloat = 28
    private var pool: VisualLivePool { poolOverride ?? .shared }

    /// What the card runs: the primary, or the alternate the filmstrip picked.
    private var shown: WireVisualRef? {
        guard let ref else { return nil }
        guard representation > 0, representation <= ref.alternates.count else { return ref }
        return VisualBlockStyle.ref(opening: ref.alternates[representation - 1], of: ref) ?? ref
    }

    private var state: String? { selectedState ?? shown.flatMap(VisualBlockStyle.state) }
    private var size: String? { selectedSize ?? shown.flatMap(VisualBlockStyle.size) }
    private var title: String { caption.isEmpty ? id : caption }
    private var cardState: VisualCardState { VisualBlockStyle.cardState(ref: shown, bytes: bytes, granted: pool.isLive(card)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            frame
            if let ref, let shown, hasSwitches(ref) { switches(shown) }
            if let ref, !ref.alternates.isEmpty { filmstrip(ref) }
            if !caption.isEmpty {
                Text(caption).font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { onScreen = true; syncSlot() }
        .onDisappear { onScreen = false; syncSlot() }
        // A visual that lands, or fails, while the card is showing: onAppear does not run again.
        .onChange(of: VisualBlockStyle.wantsSlot(ref: shown, bytes: bytes)) { syncSlot() }
        .task(id: shown.map { "\($0.id)/\($0.revision)" }) { await load() }
        .fullScreenCover(isPresented: $viewing) {
            if let shown { VisualViewerScreen(intake: intake, ref: shown, initialState: state, initialSize: size) }
        }
    }

    private func syncSlot() {
        if onScreen, VisualBlockStyle.wantsSlot(ref: shown, bytes: bytes) { pool.request(card) } else { pool.release(card) }
    }

    private func load() async {
        drawn = false
        bytes = .loading
        playerPage = nil
        guard let shown, let loader else { return }
        rules = await VisualWebConfig.compileRules()
        let ok = await loader.ensureLive(intake: intake, ref: shown)
        if ok { playerPage = await loader.playerPage(for: shown) }
        bytes = ok && rules != nil ? .ready : .failed
    }

    private var frame: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(VisualBlockStyle.aspect(for: ref), contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay { GeometryReader { geo in content(in: geo.size) } }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture {
                switch cardState {
                case .failed: Task { await load() }
                case .waiting: break
                default: viewing = true
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(caption.isEmpty ? "Visual \(id)" : caption)
            .accessibilityHint(ref == nil ? "Not available yet" : "Opens the visual full screen")
            .accessibilityAddTraits(ref == nil ? [] : .isButton)
    }

    @ViewBuilder private func content(in box: CGSize) -> some View {
        switch cardState {
        case .waiting:
            notice("hourglass", "Waiting for \(id)")
        case .placeholder:
            placeholder
        case .failed:
            notice("exclamationmark.triangle", "Couldn't load this visual. Tap to retry.")
        case .unsupported:
            notice("macwindow", "This visual opens on the Mac.")
        case .live:
            if let shown, let loader, let url = VisualLiveEntry.url(for: shown, state: state, size: size, comps: comps, player: playerPage),
               let files = VisualLoader.liveFiles(shown), box.width > 0 {
                let diagram = if case .diagram = VisualLiveEntry.of(files) { true } else { false }
                let width = VisualBlockStyle.pageWidth(size: size, card: box.width, diagram: diagram)
                let scale = box.width / width
                VisualWebView(url: url, handler: VisualSchemeHandler(cache: loader.cache, visualID: shown.id, revision: shown.revision, files: files),
                              rules: rules, interactive: false, onLoad: { drawn = true }, waitsForDrawing: diagram,
                              onReset: { drawn = false })
                    // A new representation is another revision with another handler: a new view.
                    .id(shown.revision)
                    .frame(width: width, height: box.height / scale)
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(width: box.width, height: box.height, alignment: .topLeading)
                    .overlay { if !drawn { placeholder } }
            }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text(title).font(.footnote).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
    }

    private func notice(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).imageScale(.large)
            Text(text).font(.footnote).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 12)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Switches and filmstrip

    private func hasSwitches(_ ref: WireVisualRef) -> Bool { ref.states.count > 1 || (ref.sizes ?? []).count > 1 }

    /// The states and sizes drive the live page, as the viewer's do: the state is the page's
    /// fragment and the size its query and layout width.
    private func switches(_ shown: WireVisualRef) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if shown.states.count > 1 {
                    ForEach(shown.states, id: \.self) { s in
                        chip(s, on: state == s) { selectedState = s }
                            .accessibilityLabel("State \(s)")
                    }
                }
                if shown.states.count > 1, (shown.sizes ?? []).count > 1 {
                    Divider().frame(height: Self.chipHeight - 8)
                }
                if (shown.sizes ?? []).count > 1 {
                    ForEach(shown.sizes ?? [], id: \.self) { z in
                        chip(z, symbol: "arrow.left.and.right", on: size == z) { selectedSize = z }
                            .accessibilityLabel("Size \(z)")
                    }
                }
            }
            .padding(1)
        }
        .frame(height: Self.chipHeight + 2)
    }

    /// Every representation, the primary first with ★, an alternate in amber. Picking one runs it
    /// in this card; an alternate whose files the Mac did not list is only named.
    private func filmstrip(_ ref: WireVisualRef) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip("★ " + (ref.kinds.first ?? "primary"), on: representation == 0) { pick(0) }
                    .accessibilityLabel("Primary: \(ref.kinds.first ?? id)")
                ForEach(Array(ref.alternates.enumerated()), id: \.offset) { i, alt in
                    let opens = VisualBlockStyle.ref(opening: alt, of: ref) != nil
                    chip(alt.kind, amber: true, on: representation == i + 1) { if opens { pick(i + 1) } }
                        .opacity(opens ? 1 : 0.5)
                        .accessibilityLabel("Alternate: \(alt.kind)\(alt.reason.map { ", \($0)" } ?? "")")
                        .accessibilityHint(opens ? "Shows this view in the card" : "Not available yet")
                }
            }
            .padding(1)
        }
        .frame(height: Self.chipHeight + 2)
    }

    private func pick(_ index: Int) {
        guard index != representation else { return }
        representation = index
        selectedState = nil
        selectedSize = nil
    }

    private func chip(_ text: String, symbol: String? = nil, amber: Bool = false, on: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol { Image(systemName: symbol).imageScale(.small) }
                Text(text)
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).frame(height: Self.chipHeight)
            .background(RoundedRectangle(cornerRadius: 4).fill(amber ? Color.orange.opacity(0.15) : Color(.secondarySystemBackground)))
            .overlay(RoundedRectangle(cornerRadius: 4)
                .stroke(on ? Color.accentColor : (amber ? Color.orange.opacity(0.6) : Color.secondary.opacity(0.25)), lineWidth: on ? 2 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
