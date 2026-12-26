import SwiftUI
import AppKit

enum Theme {
    /// Fresh mint/seafoam accent inspired by flowing air currents.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.06, green: 0.50, blue: 0.44, alpha: 1.0)
            : NSColor(red: 0.04, green: 0.50, blue: 0.43, alpha: 1.0) // deep seafoam #0A806E (AA on white text)
    })

    /// High-contrast seafoam for small text and status indicators on light and dark surfaces.
    static let accentText = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.28, green: 0.89, blue: 0.76, alpha: 1.0)
            : NSColor(red: 0.04, green: 0.44, blue: 0.38, alpha: 1.0)
    })

    /// High-contrast amber/orange for draft, read-only, and warning labels.
    static let warningText = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.98, green: 0.66, blue: 0.28, alpha: 1.0)
            : NSColor(red: 0.68, green: 0.32, blue: 0.02, alpha: 1.0)
    })

    static let seafoamBright = Color(red: 0.36, green: 0.92, blue: 0.79) // #5CEBC9
    static let seafoamMid = Color(red: 0.14, green: 0.78, blue: 0.68)    // #24C7AD
    static let seafoamDeep = Color(red: 0.05, green: 0.56, blue: 0.50)   // #0D8F80

    static let canvasBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.10, green: 0.11, blue: 0.12, alpha: 1.0)
            : NSColor(red: 0.965, green: 0.975, blue: 0.973, alpha: 1.0)
    })

    static let cardBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.145, green: 0.16, blue: 0.17, alpha: 0.96)
            : NSColor(white: 1.0, alpha: 0.96)
    })

    static let border = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.085)
            : NSColor(red: 0.04, green: 0.25, blue: 0.22, alpha: 0.09)
    })

    /// Solid pure white (#FFFFFF) surface fill in light mode; transparent in dark mode
    /// so macOS renders its standard dark window background and popover material.
    static let lightSurfaceOverride = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .clear : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })

    /// Surface-matching keyline color (pure white in light mode, system window
    /// background in dark mode) for small markers over the dashboard canvas.
    static let surfaceKeyline = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .windowBackgroundColor : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })

    static func temperatureColor(_ celsius: Double) -> Color {
        if celsius >= 80 {
            return Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return isDark
                    ? NSColor(red: 0.98, green: 0.42, blue: 0.40, alpha: 1.0)
                    : NSColor(red: 0.78, green: 0.16, blue: 0.16, alpha: 1.0)
            })
        }
        if celsius >= 65 { return warningText }
        if celsius >= 50 {
            return Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return isDark
                    ? NSColor(red: 0.92, green: 0.76, blue: 0.26, alpha: 1.0)
                    : NSColor(red: 0.58, green: 0.39, blue: 0.02, alpha: 1.0)
            })
        }
        return accent
    }

    /// Readable text color for temperature figures: primary text for normal/moderate
    /// temperatures, and high-contrast semantic warning/error colors when warm or hot.
    static func temperatureTextColor(_ celsius: Double) -> Color {
        if celsius >= 65 {
            return temperatureColor(celsius)
        }
        return .primary
    }

    static func temperatureLevelLabel(_ celsius: Double) -> String {
        if celsius >= 80 { return "Hot" }
        if celsius >= 65 { return "Warm" }
        if celsius >= 50 { return "Moderate" }
        return "Cool"
    }
}

/// Shared motion policy for Native Fans.
/// Every user-driven animation in the app routes through this policy so Reduce Motion
/// (system preference or `-NativeFansReduceMotion YES`) is enforced in one place,
/// and live sensor polling never triggers view animations.
enum Motion {
    /// Launch argument override for automated verification and accessibility testing.
    private static let isOverridden: Bool = {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "-NativeFansReduceMotion"), idx + 1 < args.count {
            let val = args[idx + 1].lowercased()
            return val == "yes" || val == "true" || val == "1"
        }
        return false
    }()

    static func isReduced(_ systemReduceMotion: Bool) -> Bool {
        systemReduceMotion || isOverridden
    }

    /// 110 ms ease-out for pointer press feedback (interruptible).
    static let press: Animation = .easeOut(duration: 0.11)

    /// 160 ms ease-out for crossfades, checkmark transitions, and slider chip jumps.
    static let swap: Animation = .easeOut(duration: 0.16)

    /// A fixed end time keeps the last few pixels from drifting after a mode switch.
    static let content: Animation = .easeOut(duration: 0.18)

    /// 200 ms ease-out for profile list row insert/remove.
    static let list: Animation = .easeOut(duration: 0.20)

    /// Capture this at activation. An async completion may see a different event.
    @MainActor
    static var isPointerActivation: Bool {
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp: true
        default: false
        }
    }

    @MainActor
    static func animation(_ anim: Animation, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        switch NSApp.currentEvent?.type {
        case .keyDown, .keyUp: return nil
        default: return anim
        }
    }

    @MainActor
    @discardableResult
    static func animate<Result>(
        _ anim: Animation,
        reduced: Bool,
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let effect = animation(anim, reduced: reduced) else { return try body() }
        return try withAnimation(effect, body)
    }
}

/// Give keyboard focus immediate feedback and animate only the pressed state.
struct MenuRowButtonStyle: ButtonStyle {
    static let height: CGFloat = 26
    let isHighlighted: Bool
    let isPending: Bool
    let reduceMotion: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let selected = (isEnabled || isPending) && (isHighlighted || configuration.isPressed)
        let foreground = selected ? Color(nsColor: .selectedMenuItemTextColor) : (isEnabled ? .primary : .secondary)
        configuration.label
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(selected ? Color(nsColor: .selectedContentBackgroundColor) : .clear)
                    .animation(Motion.animation(Motion.press, reduced: reduceMotion)) { fill in
                        fill.brightness(configuration.isPressed ? -0.12 : 0)
                    }
            }
            .contentShape(Rectangle())
    }
}
