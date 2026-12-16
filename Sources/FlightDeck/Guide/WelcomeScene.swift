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
            let field = Airfield(sky: sky, takeoff: takeoff, clock: clock)
            field.drawSky(context, size, horizon)
            field.drawStars(context, size, horizon)
            field.drawSun(context, size, horizon)
            field.drawClouds(context, size, horizon)
            field.drawHills(context, size, horizon)
            field.drawTower(context, size, horizon)
            field.drawField(context, size, horizon)
            field.drawRunway(context, size, horizon)
            field.drawPlane(context, size, horizon)
        }
        .accessibilityHidden(true)
    }
}
