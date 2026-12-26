import SwiftUI
import SMCKit
import FanCore

/// Architectural hero card pairing the mint/seafoam AirflowDialView with telemetry bounds,
/// hardware ownership truth, and one-click preset pills.
struct FanHeroCard: View {
    @Bindable var model: NativeFansModel
    let fan: FanReading

    private var isOwnedByUs: Bool {
        model.ownedFans.contains(fan.index)
    }

    private var isTestingThisFan: Bool {
        model.isTestingFan && model.testingFanIndex == fan.index
    }

    private var isUnconfirmed: Bool {
        model.unconfirmedFans.contains(fan.index)
    }

    private var appliedMode: FanControlMode {
        model.controlDraft.appliedMode(for: fan.index)
    }

    private var targetFraction: Double? {
        guard fan.isValid, fan.maxRPM > fan.minRPM else { return nil }
        let target = (isOwnedByUs || isTestingThisFan) ? fan.targetRPM : (fan.mode == .manual ? fan.targetRPM : nil)
        guard let target, target.isFinite else { return nil }
        return min(max((target - fan.minRPM) / (fan.maxRPM - fan.minRPM), 0), 1)
    }

    private var statusBadgeText: String {
        if isTestingThisFan { return "Testing Fan" }
        if isUnconfirmed { return "Restore Pending" }
        if fan.mode == .systemReserved { return "System Reserved" }
        if !fan.isValid { return "Unavailable" }
        if !fan.isControllable { return "Monitoring Only" }
        if isOwnedByUs { return appliedMode.shortDescription }
        return fan.mode == .manual ? "External Manual" : "macOS Auto"
    }

    private var statusBadgeIcon: String {
        if isTestingThisFan { return "waveform.path.ecg" }
        if isUnconfirmed { return "exclamationmark.triangle.fill" }
        if fan.mode == .systemReserved { return "lock.shield.fill" }
        if !fan.isValid { return "exclamationmark.octagon.fill" }
        if !fan.isControllable { return "eye.fill" }
        if isOwnedByUs { return "wind" }
        return fan.mode == .manual ? "lock.fill" : "checkmark.shield.fill"
    }

    private var statusBadgeColor: Color {
        if isTestingThisFan { return Theme.accent }
        if isUnconfirmed || !fan.isValid { return .red }
        if fan.mode == .systemReserved || !fan.isControllable { return .orange }
        if isOwnedByUs { return Theme.accent }
        return fan.mode == .manual ? .orange : .secondary
    }

    var body: some View {
        HStack(spacing: 24) {
            AirflowDialView(
                rpm: fan.actualRPM,
                minRPM: fan.minRPM,
                maxRPM: fan.maxRPM,
                targetFraction: targetFraction,
                isAnimating: model.isWindowVisible,
                size: 144
            )

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fan.name)
                            .font(.title3.weight(.semibold))
                        Text("Hardware \(fan.mode.label) • Active profile: \(model.appliedProfileName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Label(statusBadgeText, systemImage: statusBadgeIcon)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusBadgeColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(statusBadgeColor.opacity(0.12), in: Capsule())
                }

                // Telemetry bounds strip
                HStack(spacing: 10) {
                    statTile(label: "Min RPM", value: FanReading.safeRPMText(fan.minRPM))
                    statTile(label: "Target RPM", value: FanReading.safeRPMText(fan.targetRPM))
                    statTile(label: "Max RPM", value: FanReading.safeRPMText(fan.maxRPM))
                    if let cpu = model.hottestCPUAverage {
                        statTile(
                            label: "CPU Peak Avg",
                            value: String(format: "%.1f °C", cpu.celsius),
                            accent: Theme.temperatureColor(cpu.celsius)
                        )
                    }
                }

                // Quick profile switcher row
                HStack(spacing: 8) {
                    let isDraftOnlyMode = model.competitorStatus.detected || model.hasUnverifiedRestore || model.allFansReadOnlyReason != nil
                    Text(isDraftOnlyMode ? "Load Draft" : "Profiles")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(model.profilesDocument.profiles) { profile in
                                let isSelected = profile.id == model.profilesDocument.selectedProfileID
                                let willApply = !isDraftOnlyMode && model.canApplyProfile(profile)
                                Button {
                                    if willApply {
                                        Task { await model.selectAndApplyProfile(profile) }
                                    } else {
                                        model.loadProfileIntoDraft(profile)
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if profile.isBuiltIn {
                                            Image(systemName: "shield.lefthalf.filled")
                                                .font(.caption2)
                                        }
                                        Text(profile.name)
                                            .font(.caption.weight(isSelected ? .semibold : .regular))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule().fill(isSelected ? Theme.accent.opacity(0.16) : Theme.subtleSurface)
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(isSelected ? Theme.accent : Theme.border, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .help(willApply ? "Apply profile '\(profile.name)' to hardware" : "Load profile '\(profile.name)' into draft (read-only)")
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    Button {
                        model.showControlAccessSheet = true
                    } label: {
                        Label("Test Fan", systemImage: "waveform.path.ecg")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
    }

    private func statTile(label: String, value: String, accent: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(accent ?? .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.subtleSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
