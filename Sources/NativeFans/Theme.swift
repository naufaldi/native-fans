import SwiftUI
import AppKit

enum Theme {
    /// Fresh mint/seafoam accent inspired by flowing air currents.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.28, green: 0.89, blue: 0.76, alpha: 1.0) // bright seafoam mint #47E3C2
            : NSColor(red: 0.05, green: 0.62, blue: 0.53, alpha: 1.0) // crisp deep seafoam #0D9E87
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

    static let sidebarBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.12, green: 0.135, blue: 0.145, alpha: 1.0)
            : NSColor(red: 0.94, green: 0.958, blue: 0.955, alpha: 1.0)
    })

    static let cardBackground = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(red: 0.145, green: 0.16, blue: 0.17, alpha: 0.96)
            : NSColor(white: 1.0, alpha: 0.96)
    })

    static let subtleSurface = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.055)
            : NSColor(red: 0.04, green: 0.32, blue: 0.28, alpha: 0.045)
    })

    static let border = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.085)
            : NSColor(red: 0.04, green: 0.25, blue: 0.22, alpha: 0.09)
    })

    static func temperatureColor(_ celsius: Double) -> Color {
        if celsius >= 80 { return Color(red: 0.92, green: 0.29, blue: 0.27) }
        if celsius >= 65 { return Color(red: 0.93, green: 0.56, blue: 0.18) }
        if celsius >= 50 { return Color(red: 0.85, green: 0.66, blue: 0.15) }
        return accent
    }

    static func temperatureLevelLabel(_ celsius: Double) -> String {
        if celsius >= 80 { return "Hot" }
        if celsius >= 65 { return "Warm" }
        if celsius >= 50 { return "Moderate" }
        return "Cool"
    }

    static var isReduceMotionOverridden: Bool {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "-NativeFansReduceMotion"), idx + 1 < args.count {
            let val = args[idx + 1].lowercased()
            return val == "yes" || val == "true" || val == "1"
        }
        return false
    }
}
