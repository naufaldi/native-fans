import SwiftUI
import SMCKit
import ThermalSensors
import FanCore

/// Compact menu bar popover.
struct MenuBarContentView: View {
    @Bindable var model: NativeFansModel
    let onOpenMainWindow: () -> Void
    let onQuit: () -> Void

    private var topSensors: [ThermalSensorReading] {
        let ids = [
            ThermalSensorAggregator.cpuPerformanceAverageID,
            ThermalSensorAggregator.cpuEfficiencyAverageID,
            ThermalSensorAggregator.cpuSuperAverageID,
            "smc.tb0t",
        ]
        var list = ids.compactMap { id in model.sensors.first(where: { $0.id == id }) }
        if list.count < 4 {
            for s in model.sensors where !list.contains(s) && (s.group == .gpu || s.group == .soc || s.group == .storage) {
                list.append(s)
                if list.count >= 4 { break }
            }
        }
        return Array(list.prefix(4))
    }

    private var statusPillText: String {
        if model.isTestingFan { return "Testing" }
        if model.hasUnverifiedRestore { return "Unverified" }
        if model.hasInvalidOrUnknownHardware { return "Unavailable" }
        if model.isManualControlActive { return "Active" }
        if model.hasSystemReservedFan { return "System Reserved" }
        if model.allFansReadOnlyReason != nil { return "Monitoring Only" }
        if model.competitorStatus.detected || model.hasForeignManualFan { return "Read-Only" }
        if model.fans.isEmpty { return "No Fans" }
        return "macOS Auto"
    }

    private var statusPillColor: Color {
        if model.isTestingFan || model.isManualControlActive { return Theme.accent }
        if model.hasUnverifiedRestore || model.hasInvalidOrUnknownHardware { return .red }
        if model.hasSystemReservedFan || model.allFansReadOnlyReason != nil || model.competitorStatus.detected || model.hasForeignManualFan { return .orange }
        return .secondary
    }

    private var competitorLabel: String {
        if model.hasKnownCompetitorApp, let name = model.competitorStatus.competitorName {
            return "\(name) is running – read-only"
        }
        return "Fan hardware is in manual mode – read-only"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Label("Native Fans", systemImage: "wind")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                Spacer()
                Text(statusPillText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(statusPillColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Theme.subtleSurface, in: Capsule())
            }

            if model.competitorStatus.detected {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(competitorLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            // Fans summary
            VStack(spacing: 6) {
                if let hwErr = model.hardwareError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                        Text(hwErr)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if model.fans.isEmpty {
                    Text("No controllable fans detected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.fans) { fan in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(fan.name).font(.caption.weight(.medium))
                                Text("\(FanReading.safeRPMText(fan.minRPM))–\(FanReading.safeRPMText(fan.maxRPM)) RPM • \(fan.mode.label)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(FanReading.safeRPMText(fan.actualRPM)) RPM")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Theme.accent)
                        }
                        .padding(8)
                        .background(Theme.subtleSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }

            // Top sensors
            if !topSensors.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Key Temperatures")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(topSensors) { sensor in
                        HStack {
                            Text(sensor.name)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Text(String(format: "%.1f °C", sensor.celsius))
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(Theme.temperatureColor(sensor.celsius))
                        }
                    }
                }
            }

            Divider()

            // Profile switcher (scrollable when many profiles are saved)
            VStack(alignment: .leading, spacing: 4) {
                Text("Profiles")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.profilesDocument.profiles) { profile in
                            let isApplied = (profile.id == model.activeAppliedProfileID)
                                && (profile.isBuiltIn ? model.hasCleanAutoHardware : model.isManualControlActive)
                            Button {
                                Task { await model.selectAndApplyProfile(profile) }
                            } label: {
                                HStack {
                                    Image(systemName: isApplied ? "checkmark.circle.fill" : "circle")
                                        .font(.caption)
                                        .foregroundStyle(isApplied ? Theme.accent : .secondary)
                                    Text(profile.isBuiltIn && model.isRecheckAutoOnly ? "Recheck Auto" : profile.name)
                                        .font(.caption.weight(isApplied ? .semibold : .regular))
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(isApplied ? Theme.accent.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!model.canApplyProfile(profile))
                        }
                    }
                }
                .frame(maxHeight: min(CGFloat(max(1, model.profilesDocument.profiles.count)) * 28, 160))
            }

            Divider()

            // Footer actions
            HStack {
                Button("Open Native Fans") {
                    onOpenMainWindow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if model.canRestoreAuto {
                    Button(model.isRecheckAutoOnly ? "Recheck Auto" : "Restore Auto") {
                        Task { await model.restoreAllToAuto() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("Quit") {
                    onQuit()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 288)
        .background(Theme.canvasBackground)
    }
}
