import SwiftUI
import AppKit
import SMCKit
import ThermalSensors
import FanCore

struct MenuBarContentView: View {
    @Bindable var model: NativeFansModel
    let onOpenMainWindow: () -> Void
    let onQuit: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @FocusState private var isMenuFocused: Bool
    @State private var highlight: Item?
    @State private var usingKeyboard = false
    @State private var pointerSelection: String?

    private enum Item: Hashable {
        case profile(String)
        case manageProfiles
        case openMainWindow
        case restoreAuto
        case quit
    }

    private var reduceMotion: Bool { Motion.isReduced(systemReduceMotion) }
    private var profiles: [FanProfile] { model.profilesDocument.profiles }
    private var showManageProfiles: Bool { profiles.count <= 1 }

    private var topSensors: [ThermalSensorReading] {
        let ids = [
            ThermalSensorAggregator.cpuPerformanceAverageID,
            ThermalSensorAggregator.cpuEfficiencyAverageID,
            ThermalSensorAggregator.cpuSuperAverageID,
            "smc.tb0t",
        ]
        var readings = ids.compactMap { id in model.sensors.first { $0.id == id } }
        for group in [SensorGroup.gpu, .soc, .storage] where readings.count < 4 {
            if let sensor = model.sensors.first(where: { $0.group == group }) {
                readings.append(sensor)
            }
        }
        return readings
    }

    // A failed read does not clear an outstanding restore or an external owner.
    // Present those facts independently of the current telemetry.
    @ViewBuilder
    private var fanStatus: some View {
        if model.hasUnverifiedRestore {
            statusLine("Auto restore unverified", icon: "exclamationmark.octagon.fill", color: .red)
        }
        if let error = model.hardwareError {
            statusLine(error, icon: "exclamationmark.octagon.fill", color: .red)
        } else if !model.hasCompletedInitialRead {
            statusLine("Reading fans…", icon: "clock", color: .secondary)
        } else if model.isTestingFan {
            statusLine("Testing", icon: "waveform.path.ecg", color: Theme.accentText)
        } else if model.hasInvalidOrUnknownHardware {
            statusLine("Fan readings unavailable", icon: "exclamationmark.octagon.fill", color: .red)
        } else if model.fans.isEmpty {
            statusLine("No controllable fans detected", icon: "wind", color: .secondary)
        } else if model.hasSystemReservedFan {
            statusLine("System Reserved", icon: "lock.shield.fill")
        } else if let reason = model.allFansReadOnlyReason {
            statusLine("Monitoring Only · \(reason)", icon: "eye")
        }
        if model.competitorStatus.detected || model.hasForeignManualFan {
            let name = model.hasKnownCompetitorApp ? model.competitorStatus.competitorName : nil
            let reason = name.map { "\($0) is running" } ?? "Fan is in manual mode"
            statusLine("\(reason) · Read-only", icon: "exclamationmark.shield.fill")
        } else if !model.hasUnverifiedRestore, !model.hasInvalidOrUnknownHardware, !model.isApplying,
                  !model.isTestingFan, model.hasControllableFans, let reason = profileRestriction {
            statusLine(reason, icon: "exclamationmark.triangle.fill")
        }
    }

    // Disabled rows are skipped by the keyboard. Surface a shared block once,
    // using the model's reason even when all current fan readings look normal.
    private var profileRestriction: String? {
        let saved = profiles.filter { !$0.isBuiltIn }
        guard let first = saved.first, let reason = model.applyProfileDisabledReason(first),
              saved.dropFirst().allSatisfy({ model.applyProfileDisabledReason($0) == reason })
        else { return nil }
        return reason
    }

    private func statusLine(_ text: String, icon: String, color: Color = Theme.warningText) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                fanReadings
                let readings = topSensors
                if !readings.isEmpty {
                    separator
                    temperatures(readings)
                }
                separator
                profilesSection
                separator
                VStack(spacing: 1) {
                    row(.openMainWindow, title: "Open Native Fans…")
                    if model.canRestoreAuto {
                        row(.restoreAuto, title: model.isRecheckAutoOnly ? "Recheck Auto" : "Restore Auto")
                    }
                    row(.quit, title: "Quit Native Fans")
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .frame(width: 272)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.lightSurfaceOverride, ignoresSafeAreaEdges: .all)
            .focusable()
            .focusEffectDisabled()
            .focused($isMenuFocused)
            .onAppear {
                isMenuFocused = true
                highlight = nil
                usingKeyboard = false
                pointerSelection = nil
                revealProfile(model.activeAppliedProfileID, in: proxy)
            }
            .onChange(of: model.activeAppliedProfileID) { _, id in
                // The model clears the previous ID while it verifies the new profile.
                guard !id.isEmpty else { return }
                revealProfile(id, in: proxy)
                pointerSelection = nil
            }
            .onChange(of: model.isApplying) { _, applying in
                if !applying { pointerSelection = nil }
            }
            .onChange(of: model.canRestoreAuto) { _, canRestore in
                if !canRestore && highlight == .restoreAuto { highlight = nil }
            }
            .onKeyPress(.downArrow) {
                moveHighlight(by: 1, in: proxy)
                return .handled
            }
            .onKeyPress(.upArrow) {
                moveHighlight(by: -1, in: proxy)
                return .handled
            }
            .onKeyPress(.return, phases: .down) { _ in
                guard let highlight else { return .ignored }
                activate(highlight, fromPointer: false)
                return .handled
            }
            .onKeyPress(.escape) {
                closePopover()
                return .handled
            }
        }
    }

    private var separator: some View {
        Divider().padding(.horizontal, 8)
    }

    private var fanReadings: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.fans) { fan in
                let owned = model.ownedFans.contains(fan.index) && !model.hasUnverifiedRestore
                VStack(spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(fan.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(FanReading.safeRPMText(fan.actualRPM))
                            .font(.title2.weight(.semibold).monospacedDigit())
                        Text("RPM")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        Text("\(fan.mode.label) · \(FanReading.safeRPMText(fan.minRPM))–\(FanReading.safeRPMText(fan.maxRPM)) RPM")
                            .monospacedDigit()
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if owned {
                            Label("Active", systemImage: "wind")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }

            fanStatus
        }
        .padding(.horizontal, 8)
    }

    private func temperatures(_ readings: [ThermalSensorReading]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Temperatures")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                ForEach(readings) { sensor in
                    GridRow {
                        Image(systemName: sensorSymbol(for: sensor))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                            .accessibilityHidden(true)
                        Text(shortSensorLabel(for: sensor))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("\(sensor.name), \(sensor.celsius, specifier: "%.1f") degrees Celsius")
                        Text(String(format: "%.1f °C", sensor.celsius))
                            .monospacedDigit()
                            .foregroundStyle(Theme.temperatureTextColor(sensor.celsius))
                            .frame(minWidth: 58, alignment: .trailing)
                            .accessibilityHidden(true)
                    }
                    .help(sensor.name)
                }
            }
        }
        .padding(.horizontal, 8)
    }

    private static let visibleProfiles = 6
    private static let rowSpacing: CGFloat = 1

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(model.isApplying ? "Applying fan settings…" : "Profiles")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)

            // MenuBarExtra can propose a height of zero. A max-only ScrollView
            // would hide every profile, even when there is plenty of room.
            if profiles.count <= Self.visibleProfiles {
                profileRows
            } else {
                let count = CGFloat(Self.visibleProfiles)
                ScrollView(.vertical) { profileRows }
                    .frame(height: count * MenuRowButtonStyle.height + (count - 1) * Self.rowSpacing)
            }
            if showManageProfiles {
                row(.manageProfiles, title: "Manage Profiles…", inset: true)
            }
        }
    }

    private var profileRows: some View {
        VStack(spacing: Self.rowSpacing) {
            ForEach(profiles) { profile in
                let applied = profile.id == model.activeAppliedProfileID
                    && (profile.isBuiltIn ? model.hasCleanAutoHardware : model.isManualControlActive)
                let title = profile.isBuiltIn && model.isRecheckAutoOnly ? "Recheck Auto" : profile.name
                let enabled = model.canApplyProfile(profile)
                row(.profile(profile.id), title: title, inset: true, checked: applied, enabled: enabled)
                    .help(enabled ? profile.name : model.applyProfileDisabledReason(profile) ?? profile.name)
            }
        }
    }

    private func row(
        _ item: Item, title: String, inset: Bool = false, checked: Bool = false, enabled: Bool = true
    ) -> some View {
        Button {
            activate(item, fromPointer: NSApp.currentEvent?.type != .keyDown)
        } label: {
            HStack(spacing: 6) {
                if inset {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 14)
                        .opacity(checked ? 1 : 0)
                        .scaleEffect(checked || reduceMotion ? 1 : 0.9)
                        .animation(
                            pointerSelection == model.activeAppliedProfileID && !reduceMotion ? Motion.swap : nil,
                            value: checked
                        )
                        .accessibilityHidden(true)
                }
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
            }
        }
        .buttonStyle(MenuRowButtonStyle(
            isHighlighted: highlight == item,
            isPending: model.isApplying && pointerSelection.map { item == .profile($0) } == true,
            reduceMotion: reduceMotion
        ))
        .disabled(!enabled)
        .accessibilityAddTraits(checked ? .isSelected : [])
        .id(item)
        .onContinuousHover { phase in
            // Changing panel height and scrolling also send tracking-area
            // enter/exit events. Only pointer motion can take over the highlight.
            switch phase {
            case .active where NSApp.currentEvent?.type == .mouseMoved:
                usingKeyboard = false
                highlight = enabled ? item : nil
            case .ended where !usingKeyboard && highlight == item:
                highlight = nil
            default:
                break
            }
        }
    }

    private func revealProfile(_ id: String, in proxy: ScrollViewProxy) {
        guard profiles.count > Self.visibleProfiles, profiles.contains(where: { $0.id == id }) else { return }
        proxy.scrollTo(Item.profile(id))
    }

    private func moveHighlight(by step: Int, in proxy: ScrollViewProxy) {
        usingKeyboard = true
        var items = profiles.filter { model.canApplyProfile($0) }.map { Item.profile($0.id) }
        if showManageProfiles { items.append(.manageProfiles) }
        items.append(.openMainWindow)
        if model.canRestoreAuto { items.append(.restoreAuto) }
        items.append(.quit)
        if let highlight, let index = items.firstIndex(of: highlight) {
            self.highlight = items[(index + step + items.count) % items.count]
        } else {
            highlight = step > 0 ? items.first : items.last
        }
        if case .profile(let id) = highlight { revealProfile(id, in: proxy) }
    }

    private func activate(_ item: Item, fromPointer: Bool) {
        if fromPointer {
            highlight = item
            usingKeyboard = false
        }
        pointerSelection = nil
        switch item {
        case .profile(let id):
            guard let profile = profiles.first(where: { $0.id == id }), model.canApplyProfile(profile) else { return }
            if fromPointer { pointerSelection = id }
            Task { await model.selectAndApplyProfile(profile) }
        case .manageProfiles, .openMainWindow:
            if item == .manageProfiles { model.selectedTab = .profiles }
            closePopover()
            onOpenMainWindow()
        case .restoreAuto:
            guard model.canRestoreAuto else { return }
            if fromPointer { pointerSelection = FanProfile.builtInAutoID }
            Task { await model.restoreAllToAuto() }
        case .quit:
            onQuit()
        }
    }

    private func closePopover() {
        let panel = NSApp.keyWindow as? NSPanel
        dismiss()
        if let panel, !panel.canBecomeMain { panel.orderOut(nil) }
    }

    private func shortSensorLabel(for sensor: ThermalSensorReading) -> String {
        switch sensor.id {
        case ThermalSensorAggregator.cpuPerformanceAverageID: "CPU P-cores"
        case ThermalSensorAggregator.cpuEfficiencyAverageID: "CPU E-cores"
        case ThermalSensorAggregator.cpuSuperAverageID: "CPU S-cores"
        case "smc.tb0t": "Battery"
        default: sensor.group == .gpu ? "GPU" : sensor.name
        }
    }

    private func sensorSymbol(for sensor: ThermalSensorReading) -> String {
        switch sensor.group {
        case .cpu: "cpu"
        case .gpu: "rectangle.3.group"
        case .soc: "memorychip"
        case .power: "bolt.fill"
        case .battery: "battery.75"
        case .storage: "internaldrive"
        case .other: "thermometer.medium"
        }
    }
}
