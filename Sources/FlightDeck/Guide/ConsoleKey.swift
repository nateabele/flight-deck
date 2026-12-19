import SwiftUI

/// The colours of one console key: its face, the thick side under it, and the words on it.
struct KeyColors: Equatable {
    let face: Color, side: Color, ink: Color

    static let violet = KeyColors(face: Color(red: 0.43, green: 0.39, blue: 0.98), side: Color(red: 0.23, green: 0.19, blue: 0.66), ink: .white)
    static let orange = KeyColors(face: Color(red: 1, green: 0.60, blue: 0.24), side: Color(red: 0.74, green: 0.33, blue: 0.08),
                                  ink: Color(red: 0.23, green: 0.08, blue: 0.02))
    static let teal = KeyColors(face: Color(red: 0.22, green: 0.86, blue: 0.76), side: Color(red: 0.05, green: 0.52, blue: 0.47),
                                ink: Color(red: 0.01, green: 0.17, blue: 0.18))
    static let red = KeyColors(face: Color(red: 0.87, green: 0.22, blue: 0.27), side: Color(red: 0.52, green: 0.08, blue: 0.14), ink: .white)
    static let slate = KeyColors(face: Color(red: 0.27, green: 0.30, blue: 0.45), side: Color(red: 0.14, green: 0.16, blue: 0.27), ink: .white)
}

extension KeyColors {
    /// Switched off: still its own colour, sunk toward the metal, with words that can be read.
    var unlit: KeyColors {
        func sunk(_ color: Color) -> Color {
            let a = NSColor(color).usingColorSpace(.sRGB) ?? .black, part = 0.30
            return Color(red: a.redComponent * part + 0.11 * (1 - part), green: a.greenComponent * part + 0.13 * (1 - part),
                         blue: a.blueComponent * part + 0.21 * (1 - part))
        }
        return KeyColors(face: sunk(face), side: sunk(side), ink: .white.opacity(0.72))
    }
}

/// A chunky key: a face on a thick side, which the face sinks into when pressed. The words are the
/// caller's. `WelcomeKey` and `StageKey` are both this, so they cannot come to look like two sets.
struct ConsoleKeyCap<Label: View>: View {
    let colors: KeyColors
    var radius: CGFloat = 18
    /// How much of the side shows under the face.
    var depth: CGFloat = 10
    let isLit: Bool
    let isDown: Bool
    @ViewBuilder let label: Label

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        label
            .foregroundStyle(colors.ink)
            .background {
                shape.fill(colors.face)
                    .overlay(shape.strokeBorder(.white.opacity(isLit ? 0.85 : 0.28), lineWidth: isLit ? 2.5 : 1.5))
            }
            .offset(y: isDown ? depth * 0.8 : (isLit ? -2 : 0))
            .background { shape.fill(colors.side).offset(y: depth) }
            .padding(.bottom, depth)
            .contentShape(Rectangle())
    }
}

/// The metal the keys are set in: dark, with a groove along its top edge.
struct ConsoleMetal: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.13, green: 0.15, blue: 0.24), Color(red: 0.07, green: 0.08, blue: 0.14)],
                       startPoint: .top, endPoint: .bottom)
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    Rectangle().fill(.black.opacity(0.55)).frame(height: 3)
                    Rectangle().fill(.white.opacity(0.16)).frame(height: 1.5)
                }
            }
    }
}
