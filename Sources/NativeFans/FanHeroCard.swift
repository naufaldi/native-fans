import SwiftUI
import SMCKit
import FanCore

/// Flat live fan readout pairing AirflowDialView with a single truthful status line,
/// an aligned telemetry Grid, and a right-aligned Profile menu + Test Fan group.
struct FanHeroCard: View {
    @Bindable var model: NativeFansModel
    let fan: FanReading
    var rightColumnWidth: CGFloat = 266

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

    private var statusText: String {
        if isTestingThisFan { return "Testing Fan" }
        if isUnconfirmed { return "Restore Pending" }
        if fan.mode == .systemReserved { return "System Reserved" }
        if !fan.isValid { return "Unavailable" }
        if !fan.isControllable { return "Monitoring Only" }
        if isOwnedByUs { return appliedMode.shortDescription }
        return fan.mode == .manual ? "External Manual" : "macOS Auto"
    }

    private var statusIcon: String {
        if isTestingThisFan { return "waveform.path.ecg" }
        if isUnconfirmed { return "exclamationmark.triangle.fill" }
        if fan.mode == .systemReserved { return "lock.shield.fill" }
        if !fan.isValid { return "exclamationmark.octagon.fill" }
        if !fan.isControllable { return "eye.fill" }
        if isOwnedByUs { return "wind" }
        return fan.mode == .manual ? "lock.fill" : "checkmark.shield.fill"
    }

    private var statusColor: Color {
        if isTestingThisFan { return Theme.accentText }
        if isUnconfirmed || !fan.isValid { return .red }
        if fan.mode == .systemReserved || !fan.isControllable { return Theme.warningText }
        if isOwnedByUs { return Theme.accentText }
        return fan.mode == .manual ? Theme.warningText : .secondary
    }

    private var distinctActiveProfileName: String? {
        guard isOwnedByUs,
              !isTestingThisFan,
              !isUnconfirmed,
              fan.isValid,
              fan.isControllable,
              fan.mode != .systemReserved,
              !model.activeAppliedProfileID.isEmpty,
              let profile = model.profilesDocument.profiles.first(where: { $0.id == model.activeAppliedProfileID }),
              !profile.isBuiltIn,
              profile.name != statusText
        else {
            return nil
        }
        return profile.name
    }

    private var selectedProfileName: String {
        if !model.profilesDocument.selectedProfileID.isEmpty,
           let selected = model.profilesDocument.profiles.first(where: { $0.id == model.profilesDocument.selectedProfileID }) {
            return selected.name
        }
        return "Custom"
    }

    private func canApplyFromMenu(_ profile: FanProfile) -> Bool {
        !model.competitorStatus.detected && !model.hasUnverifiedRestore
            && model.allFansReadOnlyReason == nil && model.canApplyProfile(profile)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                AirflowDialView(
                    rpm: fan.actualRPM,
                    minRPM: fan.minRPM,
                    maxRPM: fan.maxRPM,
                    targetFraction: targetFraction,
                    isAnimating: model.isWindowVisible,
                    size: 128
                )

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(fan.name)
                            .font(.title3.weight(.semibold))

                        HStack(spacing: 6) {
                            Image(systemName: statusIcon)
                                .font(.caption)
                                .foregroundStyle(statusColor)
                            Text(statusText)
                                .font(.callout)
                                .foregroundStyle(statusColor)
                            if let activeProfile = distinctActiveProfileName {
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                Text(activeProfile)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help("Active profile: \(activeProfile)")
                            }
                        }
                    }

                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                        GridRow {
                            Text("Min")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 64, alignment: .leading)
                            Text("Target")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 64, alignment: .leading)
                            Text("Max")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 64, alignment: .leading)
                            if model.hottestCPUAverage != nil {
                                Text("CPU Peak Avg")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 72, alignment: .leading)
                            }
                        }

                        GridRow {
                            Text("\(FanReading.safeRPMText(fan.minRPM)) RPM")
                                .font(.callout.weight(.medium).monospacedDigit())
                                .frame(minWidth: 64, alignment: .leading)
                            Text("\(FanReading.safeRPMText(fan.targetRPM)) RPM")
                                .font(.callout.weight(.medium).monospacedDigit())
                                .frame(minWidth: 64, alignment: .leading)
                            Text("\(FanReading.safeRPMText(fan.maxRPM)) RPM")
                                .font(.callout.weight(.medium).monospacedDigit())
                                .frame(minWidth: 64, alignment: .leading)
                            if let cpu = model.hottestCPUAverage {
                                Text(String(format: "%.1f °C", cpu.celsius))
                                    .font(.callout.weight(.medium).monospacedDigit())
                                    .foregroundStyle(Theme.temperatureTextColor(cpu.celsius))
                                    .frame(minWidth: 72, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 16)

            // Right-hand controls aligned with the Key Temperatures column below
            VStack(alignment: .leading, spacing: 8) {
                let profiles = model.profilesDocument.profiles
                let draftsOnly = !profiles.contains { canApplyFromMenu($0) }

                VStack(alignment: .leading, spacing: 4) {
                    Text(draftsOnly && profiles.contains(where: { !$0.isBuiltIn }) ? "Load Draft" : "Profile")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Menu {
                        ForEach(profiles) { profile in
                            let isSelected = profile.id == model.profilesDocument.selectedProfileID
                            let willApply = canApplyFromMenu(profile)
                            let autoTitle = model.isRecheckAutoOnly ? "Recheck Auto" : "Restore Auto"
                            let applyTitle = profile.isBuiltIn ? autoTitle : "Apply \(profile.name)"
                            let action = willApply ? applyTitle : "Load \(profile.name) as Draft"
                            Button {
                                if willApply {
                                    Task { await model.selectAndApplyProfile(profile) }
                                } else {
                                    model.loadProfileIntoDraft(profile)
                                }
                            } label: {
                                if isSelected {
                                    Label(action, systemImage: "checkmark")
                                } else {
                                    Text(action)
                                }
                            }
                            .help(action)
                        }
                    } label: {
                        Text(selectedProfileName)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .menuStyle(.borderedButton)
                    .help(draftsOnly ? "Load a saved profile into the draft" : "Apply a profile or load it as a draft")
                }

                Button {
                    model.showControlAccessSheet = true
                } label: {
                    Label("Test Fan", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .frame(width: rightColumnWidth, alignment: .leading)
            .padding(.leading, 16)
        }
        .padding(.vertical, 2)
    }
}
