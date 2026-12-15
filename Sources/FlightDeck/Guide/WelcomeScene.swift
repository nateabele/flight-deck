import SwiftUI

/// The airfield behind the first-launch question. It is drawn, not shipped as an image, so that the
/// time of day can move with the answer the person is pointing at, and so that it stays sharp at any
/// scale. Nothing here holds state or meaning: the keys below it say everything in words.
struct WelcomeScene: View, Animatable {
    /// How much of each time of day is in the sky. They add up to 1.
    struct Sky: Equatable {
        var night: Double, dawn: Double, day: Double
        /// Before anything is pointed at: the last of the night, so all three answers change it.
        static let resting = Sky(night: 0.42, dawn: 0.58, day: 0)
        static let night = Sky(night: 1, dawn: 0, day: 0)
        static let dawn = Sky(night: 0, dawn: 1, day: 0)
        static let day = Sky(night: 0, dawn: 0, day: 1)
    }

    var sky: Sky
    /// 0 is parked on the runway, 1 is out of the top of the picture.
    var takeoff: Double
    /// Seconds, for the clouds, the lamps and the idling plane. Constant under Reduce Motion.
    var clock: Double

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> {
        get { .init(.init(sky.night, sky.dawn), .init(sky.day, takeoff)) }
        set {
            sky = Sky(night: newValue.first.first, dawn: newValue.first.second, day: newValue.second.first)
            takeoff = newValue.second.second
        }
    }

    var body: some View {
        Canvas { context, size in
            let horizon = size.height * 0.66
            drawSky(context, size, horizon)
            drawStars(context, size, horizon)
            drawSun(context, size, horizon)
            drawClouds(context, size, horizon)
            drawHills(context, size, horizon)
            drawTower(context, size, horizon)
            drawField(context, size, horizon)
            drawRunway(context, size, horizon)
            drawPlane(context, size, horizon)
        }
        .accessibilityHidden(true)
    }

    // MARK: Colour

    /// One colour for each time of day, mixed by how much of each is in the sky.
    private func mix(_ night: UInt32, _ dawn: UInt32, _ day: UInt32, _ opacity: Double = 1) -> Color {
        func channel(_ shift: UInt32) -> Double {
            func value(_ hex: UInt32) -> Double { Double(hex >> shift & 0xFF) / 255 }
            return value(night) * sky.night + value(dawn) * sky.dawn + value(day) * sky.day
        }
        return Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0), opacity: opacity)
    }

    private func blend(_ night: Double, _ dawn: Double, _ day: Double) -> Double {
        night * sky.night + dawn * sky.dawn + day * sky.day
    }

    // MARK: Sky

    private func drawSky(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let colors = [mix(0x0B1038, 0x3B2A80, 0x1287E8), mix(0x1B1F66, 0xC2417F, 0x3FB4F7),
                      mix(0x3A2F8F, 0xFF7A4D, 0x8EDCFB), mix(0x5B45A8, 0xFFC75A, 0xD8F6F2)]
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
            Gradient(colors: colors), startPoint: .zero, endPoint: CGPoint(x: 0, y: horizon)))
    }

    private func drawStars(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let strength = sky.night + sky.dawn * 0.12
        guard strength > 0.02 else { return }
        for index in 0..<70 {
            let x = Self.scatter(index, 1) * size.width, y = pow(Self.scatter(index, 2), 1.4) * horizon * 0.82
            let twinkle = 0.65 + 0.35 * sin(clock * (0.8 + Self.scatter(index, 3) * 1.6) + Double(index))
            let radius = index % 11 == 0 ? 1.9 : 0.6 + Self.scatter(index, 4) * 0.8
            let color = Color.white.opacity(strength * twinkle * 0.95)
            if index % 11 == 0 {
                context.fill(Self.sparkle(at: CGPoint(x: x, y: y), radius: radius * 2.6), with: .color(color))
            } else {
                context.fill(Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(color))
            }
        }
    }

    private func drawSun(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let center = CGPoint(x: size.width * blend(0.84, 0.5, 0.85), y: horizon * blend(0.60, 0.92, 0.60))
        let radius = blend(30, 84, 38)
        // Flat rings instead of a blur: a printed poster's glow, not a lens flare.
        for ring in (1...4).reversed() {
            let grown = radius + Double(ring) * blend(16, 46, 24)
            context.fill(Self.circle(center, grown), with: .color(mix(0x9FA8FF, 0xFFE07A, 0xFFFFFF, blend(0.05, 0.13, 0.11))))
        }
        context.fill(Self.circle(center, radius), with: .color(mix(0xF3EFFF, 0xFFE98C, 0xFFF6C2)))
        // The moon's craters, gone by dawn.
        for (dx, dy, r) in [(-9.0, -7.0, 6.0), (8.0, 4.0, 8.0), (-6.0, 12.0, 4.0)] {
            context.fill(Self.circle(CGPoint(x: center.x + dx, y: center.y + dy), r),
                         with: .color(Color(red: 0.80, green: 0.78, blue: 0.95).opacity(max(0, sky.night * 2 - 1))))
        }
    }

    private func drawClouds(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        // All below the title: a white cloud behind white letters hides both.
        let clouds: [(x: Double, y: Double, scale: Double, speed: Double)] = [
            (0.10, 0.50, 0.62, 3), (0.36, 0.60, 0.9, 5), (0.72, 0.47, 0.55, 2.4), (0.97, 0.70, 0.8, 4),
        ]
        for cloud in clouds {
            let width = 150 * cloud.scale, span = size.width + width * 2
            let x = (cloud.x * size.width + clock * cloud.speed).truncatingRemainder(dividingBy: span) - width
            let y = horizon * cloud.y
            // Stacked bars with round ends and a flat shadow under each: clouds cut out of paper.
            let bars: [(Double, Double, Double)] = [(0.22, 0, 0.46), (0.06, 1, 0.78), (0, 2, 1)]
            let height = 17 * cloud.scale
            for (inset, row, length) in bars {
                let rect = CGRect(x: x + width * inset, y: y + row * height * 0.82, width: width * length, height: height)
                context.fill(Path(roundedRect: rect.offsetBy(dx: 0, dy: 4 * cloud.scale), cornerRadius: height / 2),
                             with: .color(mix(0x2B2A78, 0xD4577A, 0x9AD9F5, 0.55)))
            }
            for (inset, row, length) in bars {
                let rect = CGRect(x: x + width * inset, y: y + row * height * 0.82, width: width * length, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: height / 2),
                             with: .color(mix(0x4D49A8, 0xFFB49A, 0xFFFFFF)))
            }
        }
    }

    // MARK: Ground

    private func drawHills(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let layers: [(height: Double, wave: Double, phase: Double, color: Color)] = [
            (66, 0.0105, 0.4, mix(0x332C80, 0xC9487F, 0x6CC6D8)),
            (42, 0.0150, 2.1, mix(0x252266, 0x8E2F74, 0x3BA99B)),
            (20, 0.0230, 4.4, mix(0x1A1A50, 0x5B2467, 0x25896F)),
        ]
        for layer in layers {
            var path = Path()
            path.move(to: CGPoint(x: 0, y: horizon + 2))
            for x in stride(from: 0.0, through: size.width + 6, by: 6) {
                let ridge = 0.62 + 0.38 * sin(x * layer.wave + layer.phase) * cos(x * layer.wave * 0.43 + layer.phase * 1.7)
                path.addLine(to: CGPoint(x: x, y: horizon - layer.height * ridge))
            }
            path.addLine(to: CGPoint(x: size.width + 6, y: horizon + 2))
            path.closeSubpath()
            context.fill(path, with: .color(layer.color))
        }
    }

    private func drawTower(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let x = size.width * 0.145, base = horizon + 6
        let wall = mix(0x11123C, 0x421A55, 0xF6F3EA), shade = mix(0x0B0C2B, 0x32123F, 0xD9D4C6)
        let glass = mix(0xFFD76B, 0xFFE9A6, 0x2E6E9E), trim = mix(0xFF5C7A, 0xFF5C4D, 0xFF5B4A)
        func quad(_ a: (Double, Double), _ b: (Double, Double), _ c: (Double, Double), _ d: (Double, Double)) -> Path {
            Path { p in
                p.addLines([a, b, c, d].map { CGPoint(x: x + $0.0, y: base - $0.1) })
                p.closeSubpath()
            }
        }
        // The hangar beside it, a half round with a lit door.
        context.fill(Path { p in
            p.addArc(center: CGPoint(x: x + 76, y: base), radius: 34, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            p.closeSubpath()
        }, with: .color(shade))
        context.fill(Path(CGRect(x: x + 58, y: base - 18, width: 36, height: 18)), with: .color(glass.opacity(0.9)))
        for line in 1..<4 {
            context.fill(Path(CGRect(x: x + 58 + Double(line) * 9 - 0.75, y: base - 18, width: 1.5, height: 18)), with: .color(shade))
        }
        context.fill(quad((-9, 0), (-6, 62), (6, 62), (9, 0)), with: .color(wall))
        context.fill(quad((2, 0), (2, 62), (6, 62), (9, 0)), with: .color(shade))
        context.fill(quad((-13, 62), (-19, 82), (19, 82), (13, 62)), with: .color(glass))
        for pane in [-6.5, 0, 6.5] {
            context.fill(quad((pane - 0.8, 62), (pane * 1.45 - 0.8, 82), (pane * 1.45 + 0.8, 82), (pane + 0.8, 62)), with: .color(wall))
        }
        context.fill(Path(roundedRect: CGRect(x: x - 22, y: base - 88, width: 44, height: 7), cornerRadius: 2), with: .color(trim))
        context.fill(Path(CGRect(x: x - 1, y: base - 102, width: 2, height: 14)), with: .color(wall))
        let blink = 0.35 + 0.65 * pow(max(0, sin(clock * 2.4)), 3)
        context.fill(Self.circle(CGPoint(x: x, y: base - 104), 9), with: .color(trim.opacity(blink * 0.3)))
        context.fill(Self.circle(CGPoint(x: x, y: base - 104), 3.2), with: .color(trim.opacity(0.5 + blink * 0.5)))
    }

    private func drawField(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        context.fill(Path(CGRect(x: 0, y: horizon, width: size.width, height: size.height - horizon)),
                     with: .color(mix(0x14143F, 0x43205C, 0x4DBB6B)))
        // Mown stripes, wider as they come closer.
        var y = horizon, band = 5.0, light = true
        while y < size.height {
            if light {
                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: band)),
                             with: .color(mix(0x1B1B52, 0x57286B, 0x5FCB78)))
            }
            y += band; band *= 1.45; light.toggle()
        }
    }

    private func drawRunway(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let middle = size.width / 2, depth = size.height - horizon
        /// Half the runway's width at `t`: 0 at the horizon, 1 at the bottom of the picture.
        func half(_ t: Double) -> Double { 9 + t * 205 }
        func strip(_ from: Double, _ to: Double, _ left: Double, _ right: Double) -> Path {
            Path { p in
                p.addLines([CGPoint(x: middle + half(from) * left, y: horizon + from * depth),
                            CGPoint(x: middle + half(from) * right, y: horizon + from * depth),
                            CGPoint(x: middle + half(to) * right, y: horizon + to * depth),
                            CGPoint(x: middle + half(to) * left, y: horizon + to * depth)])
                p.closeSubpath()
            }
        }
        context.fill(strip(0, 1, -1, 1), with: .color(mix(0x0B0C2C, 0x2A1540, 0x47566B)))
        let paint = mix(0xC9D2FF, 0xFFE3C2, 0xFFFFFF, 0.92)
        context.fill(strip(0, 1, -0.93, -0.88), with: .color(paint))
        context.fill(strip(0, 1, 0.88, 0.93), with: .color(paint))
        // The centre line, in perspective: each dash is longer and lower than the one behind it.
        var t = 0.03
        while t < 1 {
            context.fill(strip(t, min(1, t * 1.28 + 0.012), -0.035, 0.035), with: .color(paint))
            t = t * 1.62 + 0.024
        }
        // Edge lamps: they run toward the horizon, the way the plane will go.
        for index in 0..<9 {
            let t = pow(Double(index + 1) / 9, 2.1), y = horizon + t * depth
            let chase = 0.45 + 0.55 * max(0, sin(clock * 3.2 + Double(index) * 0.7))
            let radius = 1.1 + t * 4.6, color = mix(0xFFE27A, 0xFFF1A8, 0xFFD24A)
            for side in [-1.0, 1.0] {
                let spot = CGPoint(x: middle + side * half(t) * 1.07, y: y)
                context.fill(Self.circle(spot, radius * 2.7), with: .color(color.opacity(chase * blend(0.30, 0.24, 0.06))))
                context.fill(Self.circle(spot, radius), with: .color(color.opacity(0.55 + chase * 0.45)))
            }
        }
    }

    // MARK: Plane

    /// The arrow from the app's icon, folded down the middle so it reads as a paper plane.
    private func drawPlane(_ context: GraphicsContext, _ size: CGSize, _ horizon: Double) {
        let depth = size.height - horizon, middle = size.width / 2
        // It rolls to the far end first, then climbs. One eased run, two overlapping parts.
        let roll = min(1, takeoff / 0.55), climb = max(0, (takeoff - 0.38) / 0.62)
        let ground = horizon + depth * (0.64 - 0.48 * roll * roll)
        let lift = climb * climb * (horizon + 120)
        let scale = (1 - 0.62 * roll * roll) * (1 - 0.25 * climb)
        let idle = takeoff > 0 ? 0 : sin(clock * 2.1) * 1.6
        let center = CGPoint(x: middle, y: ground - 20 * scale - lift + idle)

        if climb < 1 {
            let spread = 1 - climb * 0.7
            context.fill(Path(ellipseIn: CGRect(x: middle - 62 * scale * spread, y: ground + 12 * scale,
                                                width: 124 * scale * spread, height: 17 * scale)),
                         with: .color(.black.opacity(0.34 * (1 - climb))))
        }
        if takeoff > 0 {
            // The trail is one solid wedge, like the splash art's exhaust.
            let length = (150 * roll + 190 * climb) * scale
            context.fill(Path { p in
                p.move(to: CGPoint(x: center.x - 9 * scale, y: center.y + 22 * scale))
                p.addLine(to: CGPoint(x: center.x + 9 * scale, y: center.y + 22 * scale))
                p.addLine(to: CGPoint(x: center.x + 26 * scale, y: center.y + 22 * scale + length))
                p.addLine(to: CGPoint(x: center.x - 26 * scale, y: center.y + 22 * scale + length))
                p.closeSubpath()
            }, with: .linearGradient(Gradient(colors: [.white.opacity(0.95), Color(red: 0.45, green: 0.95, blue: 1).opacity(0)]),
                                     startPoint: center, endPoint: CGPoint(x: center.x, y: center.y + 22 * scale + length)))
        }

        let nose = CGPoint(x: center.x, y: center.y - 40 * scale), notch = CGPoint(x: center.x, y: center.y + 22 * scale)
        let left = CGPoint(x: center.x - 66 * scale, y: center.y + 38 * scale)
        let right = CGPoint(x: center.x + 66 * scale, y: center.y + 38 * scale)
        func wing(_ tip: CGPoint, _ color: Color) {
            let path = Path { p in p.addLines([nose, tip, notch]); p.closeSubpath() }
            context.fill(path, with: .color(color))
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 9 * scale, lineJoin: .round))
        }
        // A dark edge below gives it thickness, as the icon's stacked layers do.
        var under = context
        under.translateBy(x: 0, y: 7 * scale)
        let outline = Path { p in p.addLines([nose, left, notch, right]); p.closeSubpath() }
        under.fill(outline, with: .color(Color(red: 0.03, green: 0.30, blue: 0.62)))
        under.stroke(outline, with: .color(Color(red: 0.03, green: 0.30, blue: 0.62)),
                     style: StrokeStyle(lineWidth: 9 * scale, lineJoin: .round))
        wing(right, Color(red: 0.09, green: 0.66, blue: 0.95))
        wing(left, Color(red: 0.40, green: 0.95, blue: 1))
    }

    // MARK: Shapes

    private static func circle(_ center: CGPoint, _ radius: Double) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }

    private static func sparkle(at center: CGPoint, radius: Double) -> Path {
        Path { p in
            for point in 0..<8 {
                let angle = Double(point) * .pi / 4 - .pi / 2, reach = point.isMultiple(of: 2) ? radius : radius * 0.28
                let spot = CGPoint(x: center.x + cos(angle) * reach, y: center.y + sin(angle) * reach)
                if point == 0 { p.move(to: spot) } else { p.addLine(to: spot) }
            }
            p.closeSubpath()
        }
    }

    /// A fixed scatter in 0..<1: the stars must not jump between frames or launches.
    private static func scatter(_ index: Int, _ salt: Int) -> Double {
        let value = sin(Double(index) * 12.9898 + Double(salt) * 78.233) * 43758.5453
        return value - value.rounded(.down)
    }
}
