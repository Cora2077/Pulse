import SwiftUI

/// Draws the menu-bar watchlist chrome in its own window. Keep these surfaces
/// out of hit testing so the system buttons, menus and row gestures stay in charge.
struct WatchlistPopoverGlass: View {
    enum Style { case panel, toolbar, selection }

    let style: Style
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func selectionForeground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .white : Color(red: 0.04, green: 0.21, blue: 0.49)
    }

    var body: some View {
        Group {
            if style == .panel {
                Rectangle().fill(fill)
            } else {
                Capsule()
                    .fill(fill)
                    .overlay {
                        Capsule().strokeBorder(rim, lineWidth: 0.8)
                    }
                    .shadow(color: shadow, radius: 2, y: 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var isDark: Bool { colorScheme == .dark }

    private var fill: LinearGradient {
        let colors: [Color] = switch (style, isDark) {
        case (.panel, false): [Color(red: 0.86, green: 0.89, blue: 0.94), Color(red: 0.95, green: 0.96, blue: 0.98)]
        case (.panel, true): [Color(red: 0.17, green: 0.20, blue: 0.26), Color(red: 0.12, green: 0.14, blue: 0.18)]
        case (.toolbar, false): [.white.opacity(0.62), Color(red: 0.83, green: 0.87, blue: 0.93)]
        case (.toolbar, true): [.white.opacity(0.20), Color(red: 0.20, green: 0.24, blue: 0.32)]
        case (.selection, false): [Color(red: 0.79, green: 0.88, blue: 1), Color(red: 0.66, green: 0.80, blue: 0.99)]
        case (.selection, true): [Color(red: 0.29, green: 0.46, blue: 0.72), Color(red: 0.20, green: 0.33, blue: 0.55)]
        }
        return LinearGradient(colors: reduceTransparency ? Array(repeating: colors[1], count: 2) : colors,
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var rim: LinearGradient {
        LinearGradient(colors: [.white.opacity(isDark ? 0.34 : 0.94),
                                Color(red: 0.37, green: 0.49, blue: 0.69).opacity(style == .selection ? 0.58 : 0.28)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var shadow: Color { .black.opacity(isDark ? 0.24 : 0.12) }
}
