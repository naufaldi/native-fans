#if DEBUG
import SwiftUI
import AppKit
import FanCore
import ThermalSensors

/// Debug-only offscreen/window capture helper for visual verification.
/// Compiled out of Release builds so build/NativeFans.app ships zero test/capture paths.
@MainActor
enum DebugCaptureRunner {
    static var isEnabled: Bool {
        guard let dir = ProcessInfo.processInfo.environment["NATIVEFANS_CAPTURE_DIR"], !dir.isEmpty else {
            return false
        }
        return true
    }

    static func runIfRequested(model: NativeFansModel) {
        let env = ProcessInfo.processInfo.environment
        guard let dirPath = env["NATIVEFANS_CAPTURE_DIR"], !dirPath.isEmpty,
              let name = env["NATIVEFANS_CAPTURE_NAME"], !name.isEmpty,
              let route = env["NATIVEFANS_CAPTURE_ROUTE"], !route.isEmpty
        else { return }

        let appearanceMode = env["NATIVEFANS_APPEARANCE"]?.lowercased()
        let appearance: NSAppearance? = {
            if appearanceMode == "dark" { return NSAppearance(named: .darkAqua) }
            if appearanceMode == "light" { return NSAppearance(named: .aqua) }
            return NSAppearance(named: .aqua)
        }()

        Task { @MainActor in
            // Wait for 2 real live refreshes from SMC + IOHID
            await model.refreshOnce()
            try? await Task.sleep(for: .milliseconds(350))
            await model.refreshOnce()

            let outputURL = URL(fileURLWithPath: dirPath, isDirectory: true)
                .appendingPathComponent("\(name)__mbp13-window__after.png")

            let rendered: NSImage?
            if route == "menubar" {
                let view = MenuBarContentView(
                    model: model,
                    onOpenMainWindow: {},
                    onQuit: {}
                )
                .environment(\.colorScheme, appearanceMode == "dark" ? .dark : .light)
                let host = NSHostingView(rootView: view)
                host.appearance = appearance
                let ideal = host.fittingSize
                let fitting = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: ideal.width, height: 0))
                let size = NSSize(width: ideal.width, height: max(1, fitting.height))
                rendered = renderMenuView(view, size: size, appearance: appearance)
            } else {
                var pendingDelete: FanProfile?
                var showSheet = false

                if route == "sensors" {
                    model.selectedTab = .sensors
                } else if route == "profiles" {
                    model.selectedTab = .profiles
                } else if route.hasPrefix("profiles?confirmDelete=") {
                    model.selectedTab = .profiles
                    pendingDelete = model.profilesDocument.profiles.first { !$0.isBuiltIn }
                } else if route.hasPrefix("dashboard?sheet=helper-setup") {
                    model.selectedTab = .dashboard
                    showSheet = true
                } else if route.hasPrefix("dashboard/fan/0/editor?mode=fixed") {
                    model.selectedTab = .dashboard
                    if let fan = model.fans.first {
                        let mid = ((fan.minRPM + fan.maxRPM) * 0.4 / 50).rounded() * 50
                        model.setDraftMode(.fixed(rpm: mid), forFanIndex: fan.index)
                    }
                } else if route.hasPrefix("dashboard/fan/0/editor?mode=sensor") {
                    model.selectedTab = .dashboard
                    if let fan = model.fans.first {
                        let sensorID = ThermalSensorAggregator.cpuPerformanceAverageID
                        model.setDraftMode(.sensor(sensorId: sensorID, startTemp: 45, fullTemp: 85), forFanIndex: fan.index)
                    }
                } else {
                    model.selectedTab = .dashboard
                }

                let baseView = ZStack {
                    MainContentView(model: model, pendingDeleteProfile: nil)
                    if showSheet {
                        Color.black.opacity(0.28)
                        ControlAccessSheet(model: model)
                            .background(Theme.canvasBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.border, lineWidth: 1))
                            .shadow(color: .black.opacity(0.25), radius: 22, y: 10)
                    } else if let delProfile = pendingDelete {
                        Color.black.opacity(0.28)
                        ProfileDeleteConfirmView(
                            profile: delProfile,
                            onCancel: {},
                            onConfirmDelete: {}
                        )
                        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.border, lineWidth: 1))
                        .shadow(color: .black.opacity(0.25), radius: 22, y: 10)
                    }
                }
                .frame(width: 980, height: 640)
                .environment(\.colorScheme, appearanceMode == "dark" ? .dark : .light)

                rendered = renderView(baseView, size: NSSize(width: 980, height: 640), appearance: appearance)
            }

            if let image = rendered,
               let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:])
            {
                try? FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? png.write(to: outputURL, options: .atomic)
                exit(0)
            } else {
                fputs("DebugCaptureRunner: failed to render \(name)\n", stderr)
                exit(1)
            }
        }
    }

    private static func renderMenuView<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> NSImage? {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = appearance

        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        visualEffect.material = .popover
        visualEffect.blendingMode = .withinWindow
        visualEffect.state = .active
        visualEffect.appearance = appearance
        hosting.autoresizingMask = [.width, .height]
        visualEffect.addSubview(hosting)

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.isOpaque = false
        window.backgroundColor = .windowBackgroundColor
        window.contentView = visualEffect
        window.layoutIfNeeded()
        visualEffect.layoutSubtreeIfNeeded()

        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        guard let rep = visualEffect.bitmapImageRepForCachingDisplay(in: visualEffect.bounds) else {
            return nil
        }
        visualEffect.cacheDisplay(in: visualEffect.bounds, to: rep)
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        return img
    }

    private static func renderView<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> NSImage? {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = appearance

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        // Allow one runloop turn for CoreAnimation layers to draw
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return nil
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        return img
    }
}
#endif
