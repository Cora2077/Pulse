import SwiftUI

/// Press feedback for custom-label buttons: `.plain` on macOS shows nothing on
/// press, so pressables using it confirm the click with a subtle scale + dim.
/// Feedback lands on mouse-down (isPressed), not on release.
struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var springs = false

    func makeBody(configuration: Configuration) -> some View {
        let compresses = configuration.isPressed && !reduceMotion
        return configuration.label
            .scaleEffect(x: compresses ? (springs ? 1.08 : 0.96) : 1,
                         y: compresses ? (springs ? 0.90 : 0.96) : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(springs && !reduceMotion ? .spring(duration: 0.25, bounce: 0.30) : .easeOut(duration: 0.14),
                       value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { .init() }
}
