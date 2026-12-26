import SwiftUI
import AppKit
import SMCKit
import FanCore

/// Root desktop window with a crisp left navigation rail and airy detail canvas.
struct MainContentView: View {
    @Bindable var model: NativeFansModel
    @State var pendingDeleteProfile: FanProfile?

    private static let sidebarAppIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: url)
        {
            return img
        }
        #if DEBUG
        let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/AppIcon.png")
        if let img = NSImage(contentsOf: devPath) {
            return img
        }
        #endif
        if let appIcon = NSApp?.applicationIconImage, appIcon.size.width > 0 {
            return appIcon
        }
        return nil
    }()

    var body: some View {
        HStack(spacing: 0) {
            // Left navigation rail
            VStack(alignment: .leading, spacing: 14) {
                // Brand header with original bundled mint app icon
                HStack(spacing: 9) {
                    if let icon = Self.sidebarAppIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 30, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [Theme.seafoamDeep, Theme.seafoamMid],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 28, height: 28)
                            Image(systemName: "wind")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Native Fans")
                            .font(.subheadline.weight(.semibold))
                        Text("Airflow Monitor")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 14)

                // Navigation tabs
                VStack(spacing: 4) {
                    navButton(.dashboard, icon: "gauge.with.dots.needle.33percent")
                    navButton(.sensors, icon: "thermometer.medium")
                    navButton(.profiles, icon: "slider.horizontal.3")
                }
                .padding(.horizontal, 8)

                Spacer()

                // Compact live telemetry & safety access footer
                VStack(alignment: .leading, spacing: 8) {
                    if let fan = model.primaryFan {
                        HStack {
                            Text("Fan 0")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(FanReading.safeRPMText(fan.actualRPM)) RPM")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    if let cpu = model.hottestCPUAverage {
                        HStack {
                            Text("CPU Avg")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.1f °C", cpu.celsius))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.temperatureColor(cpu.celsius))
                        }
                    }

                    Divider()

                    Button {
                        model.showControlAccessSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield")
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                            Text("Control & Test")
                                .font(.caption.weight(.medium))
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(11)
                .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Theme.border, lineWidth: 1)
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
            }
            .frame(width: 184)
            .background(Theme.sidebarBackground)

            Divider()

            // Main detail canvas
            Group {
                switch model.selectedTab {
                case .dashboard:
                    DashboardView(model: model)
                case .sensors:
                    SensorsView(model: model)
                case .profiles:
                    ProfilesView(model: model, pendingDeleteProfile: $pendingDeleteProfile)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 920, minHeight: 600)
        .sheet(isPresented: $model.showControlAccessSheet) {
            ControlAccessSheet(model: model)
        }
    }

    private func navButton(_ tab: AppNavigationTab, icon: String) -> some View {
        let isSelected = model.selectedTab == tab
        return Button {
            model.selectedTab = tab
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.subheadline)
                    .frame(width: 18)
                Text(tab.rawValue)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                Spacer()
            }
            .foregroundStyle(isSelected ? Theme.accent : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Theme.accent.opacity(0.14) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
