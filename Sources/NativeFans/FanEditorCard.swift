import SwiftUI
import SMCKit
import ThermalSensors
import FanCore

/// Draft/apply control editor for a fan (Auto, Fixed RPM, Sensor Curve).
/// Remains fully editable even when a competing controller is running.
struct FanEditorCard: View {
    @Bindable var model: NativeFansModel
    let fan: FanReading

    @State private var showSaveProfileSheet = false
    @State private var newProfileName = ""
    @State private var saveError: String?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        systemReduceMotion || Theme.isReduceMotionOverridden
    }

    private var draftMode: FanControlMode {
        model.controlDraft.draftMode(for: fan.index)
    }

    private var selectedKind: FanControlKind {
        draftMode.kind
    }

    private var defaultSensorID: String {
        if model.sensors.contains(where: { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }) {
            return ThermalSensorAggregator.cpuPerformanceAverageID
        }
        return model.sensors.first?.id ?? ThermalSensorAggregator.cpuPerformanceAverageID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header + Draft / Applied status badge
            HStack(alignment: .center) {
                Text("Fan Control")
                    .font(.headline)

                Spacer()

                Group {
                    if model.controlDraft.isDirty {
                        Label("Draft – not applied", systemImage: "pencil.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.13), in: Capsule())
                    } else if model.ownedFans.contains(fan.index) {
                        Label("Applied", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Theme.accent.opacity(0.13), in: Capsule())
                    } else {
                        Label("Idle (Read-Only)", systemImage: "eye.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Theme.subtleSurface, in: Capsule())
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.controlDraft.isDirty)
            }

            // Mode picker (always enabled for draft editing)
            Picker("Control Mode", selection: Binding(
                get: { selectedKind },
                set: { newKind in
                    let update = {
                        switch newKind {
                        case .auto:
                            model.setDraftMode(.auto, forFanIndex: fan.index)
                        case .fixed:
                            let safeMin = fan.isValid ? fan.minRPM : 1000
                            let safeMax = fan.isValid ? fan.maxRPM : 6000
                            let initialRPM = max(safeMin, min(safeMax, (safeMin + safeMax) * 0.35))
                            model.setDraftMode(.fixed(rpm: (initialRPM / 50).rounded() * 50), forFanIndex: fan.index)
                        case .sensor:
                            model.setDraftMode(
                                .sensor(sensorId: defaultSensorID, startTemp: 45, fullTemp: 85),
                                forFanIndex: fan.index
                            )
                        }
                    }
                    if reduceMotion {
                        update()
                    } else {
                        withAnimation(.spring(duration: 0.28, bounce: 0.15), update)
                    }
                }
            )) {
                ForEach(FanControlKind.allCases) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Fan control mode")

            // Mode-specific controls
            Group {
                switch draftMode {
                case .auto:
                    autoDescriptionView
                case .fixed(let rpm):
                    fixedEditorView(rpm: rpm)
                case .sensor(let sensorId, let startTemp, let fullTemp):
                    sensorEditorView(sensorId: sensorId, startTemp: startTemp, fullTemp: fullTemp)
                }
            }

            // Validation issues (if any)
            if let issue = model.validationIssues.first(where: { $0.fanIndex == fan.index }) {
                Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            // Action bar
            HStack(spacing: 10) {
                Button {
                    Task { await model.applyDraft() }
                } label: {
                    Label(model.isApplying ? "Applying…" : "Apply", systemImage: "checkmark.circle")
                        .frame(minWidth: 74)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(!model.canApplyDraft)
                .accessibilityLabel("Apply fan draft to hardware")

                Button("Revert") {
                    if reduceMotion {
                        model.revertDraft()
                    } else {
                        withAnimation(.spring(duration: 0.22)) {
                            model.revertDraft()
                        }
                    }
                }
                .disabled(!model.controlDraft.isDirty)

                Button {
                    newProfileName = ""
                    saveError = nil
                    showSaveProfileSheet = true
                } label: {
                    Label("Save Profile…", systemImage: "square.and.arrow.down")
                }

                Spacer()

                if model.canRestoreAuto {
                    Button {
                        Task { await model.restoreAllToAuto() }
                    } label: {
                        Label(
                            model.isRecheckAutoOnly ? "Recheck Auto" : "Restore Auto",
                            systemImage: model.isRecheckAutoOnly ? "arrow.clockwise" : "arrow.uturn.backward.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                }
            }

            // Concise disabled reason whenever Apply is blocked (avoid duplicating full top banner)
            if let reason = model.applyDisabledReason {
                let displayReason: String = {
                    if model.competitorStatus.detected {
                        if model.hasKnownCompetitorApp, let name = model.competitorStatus.competitorName {
                            return "Apply disabled while \(name) is running."
                        }
                        return "Apply is available when the fan returns to Auto."
                    }
                    return reason
                }()
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.secondary)
                    Text(displayReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
        .sheet(isPresented: $showSaveProfileSheet) {
            saveProfileSheet
        }
    }

    private var autoDescriptionView: some View {
        let icon: String
        let iconColor: Color
        let title: String
        let detail: String

        if model.hasUnverifiedRestore {
            icon = "exclamationmark.triangle.fill"
            iconColor = .red
            title = "Auto Restore Pending Verification"
            detail = model.isRecheckAutoOnly
                ? "Helper is disconnected. Use Recheck Auto to re-read hardware without writing until macOS Auto is confirmed."
                : "Hardware Auto has not been confirmed yet. Use Restore Auto to return owned fans to macOS Auto."
        } else if fan.mode == .systemReserved {
            icon = "lock.shield.fill"
            iconColor = .orange
            title = "System-Reserved Fan Control (Mode 3)"
            detail = fan.controlUnsupportedReason ?? "System firmware reserves control of this fan. Native Fans stays in read-only monitoring mode."
        } else if !fan.isValid {
            icon = "exclamationmark.octagon.fill"
            iconColor = .red
            title = "Hardware Mode Unavailable"
            detail = fan.controlUnsupportedReason ?? "Fan telemetry could not be read reliably. Manual control is paused until valid readings return."
        } else if !fan.isControllable {
            icon = "eye.fill"
            iconColor = .orange
            title = "Monitoring Only on This Mac"
            detail = fan.controlUnsupportedReason ?? "This fan does not expose a verified controllable SMC interface. Native Fans stays read-only."
        } else if model.hasForeignManualFan || model.competitorStatus.detected {
            icon = "lock.fill"
            iconColor = .orange
            if model.hasKnownCompetitorApp, let name = model.competitorStatus.competitorName {
                title = "Draft: Auto (\(name) Active)"
                detail = "\(name) is running. Native Fans stays passive and will not write to hardware."
            } else {
                title = "Auto selected in draft"
                detail = "The fan is still in Manual. Native Fans can only monitor it."
            }
        } else {
            icon = "checkmark.shield.fill"
            iconColor = Theme.accent
            title = "Managed by macOS Thermal Controller"
            detail = "Apple's built-in thermal curve controls fan speed automatically. Native Fans stays passive and never writes to hardware."
        }

        return HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.subtleSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func fixedEditorView(rpm: Double) -> some View {
        let safeMin = fan.isValid ? fan.minRPM : 1000.0
        let safeMax = fan.isValid ? max(fan.maxRPM, safeMin + 100.0) : 6000.0
        let safeRPM = FanCurveMath.clampRPM(rpm, minRPM: safeMin, maxRPM: safeMax)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Target Speed")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(FanReading.safeRPMText(safeRPM)) RPM")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.accent)
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }

            HStack(spacing: 12) {
                Slider(
                    value: Binding(
                        get: { safeRPM },
                        set: { val in
                            let snapped = (val / 50).rounded() * 50
                            model.setDraftMode(.fixed(rpm: snapped), forFanIndex: fan.index)
                        }
                    ),
                    in: safeMin...safeMax
                )
                .tint(Theme.accent)
                .disabled(!fan.isValid)
                .accessibilityLabel("Fixed target RPM")
                .accessibilityValue("\(FanReading.safeRPMText(safeRPM)) RPM")

                Stepper(
                    value: Binding(
                        get: { safeRPM },
                        set: { model.setDraftMode(.fixed(rpm: $0), forFanIndex: fan.index) }
                    ),
                    in: safeMin...safeMax,
                    step: 100
                ) {
                    EmptyView()
                }
                .labelsHidden()
                .disabled(!fan.isValid)
                .accessibilityLabel("Step target RPM by 100")
            }

            // Quick percentage chips
            HStack(spacing: 8) {
                ForEach([(0.0, "Min"), (0.25, "25%"), (0.5, "50%"), (0.75, "75%"), (1.0, "Max")], id: \.1) { frac, label in
                    let target = safeMin + frac * (safeMax - safeMin)
                    Button(label) {
                        model.setDraftMode(.fixed(rpm: (target / 50).rounded() * 50), forFanIndex: fan.index)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!fan.isValid)
                }
                Spacer()
                Text("\(FanReading.safeRPMText(fan.minRPM))–\(FanReading.safeRPMText(fan.maxRPM)) RPM")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func sensorEditorView(sensorId: String, startTemp: Double, fullTemp: Double) -> some View {
        let currentSensor = model.sensors.first { $0.id == sensorId }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("Sensor")
                    .font(.subheadline.weight(.medium))
                Picker("Sensor", selection: Binding(
                    get: { sensorId },
                    set: { newId in
                        model.setDraftMode(.sensor(sensorId: newId, startTemp: startTemp, fullTemp: fullTemp), forFanIndex: fan.index)
                    }
                )) {
                    ForEach(model.sensors) { sensor in
                        Text("\(sensor.name) (\(String(format: "%.0f", sensor.celsius)) °C)")
                            .tag(sensor.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Temperature sensor for fan curve")
            }

            HStack(spacing: 18) {
                HStack(spacing: 6) {
                    Text("Start ramp")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Stepper(
                        value: Binding(
                            get: { startTemp },
                            set: { val in
                                model.setDraftMode(.sensor(sensorId: sensorId, startTemp: val, fullTemp: fullTemp), forFanIndex: fan.index)
                            }
                        ),
                        in: SafetyPolicyConstants.minCurveTemp...SafetyPolicyConstants.maxCurveTemp,
                        step: 1
                    ) {
                        Text("\(FanReading.safeTempIntText(startTemp)) °C")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .frame(minWidth: 44, alignment: .trailing)
                    }
                    .accessibilityLabel("Ramp start temperature")
                    .accessibilityValue("\(FanReading.safeTempIntText(startTemp)) degrees Celsius")
                }

                HStack(spacing: 6) {
                    Text("Full speed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Stepper(
                        value: Binding(
                            get: { fullTemp },
                            set: { val in
                                model.setDraftMode(.sensor(sensorId: sensorId, startTemp: startTemp, fullTemp: val), forFanIndex: fan.index)
                            }
                        ),
                        in: SafetyPolicyConstants.minCurveTemp...SafetyPolicyConstants.maxCurveTemp,
                        step: 1
                    ) {
                        Text("\(FanReading.safeTempIntText(fullTemp)) °C")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .frame(minWidth: 44, alignment: .trailing)
                    }
                    .accessibilityLabel("Full speed temperature")
                    .accessibilityValue("\(FanReading.safeTempIntText(fullTemp)) degrees Celsius")
                }
                Spacer()
            }

            CurvePreviewChart(
                startTemp: startTemp,
                fullTemp: fullTemp,
                minRPM: fan.minRPM,
                maxRPM: fan.maxRPM,
                liveTemp: currentSensor?.celsius,
                sensorName: currentSensor?.name ?? sensorId
            )
        }
    }

    private var saveProfileSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Draft as Profile")
                .font(.headline)
            Text("Profiles store per-fan rules in portable JSON and can be switched in one click.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Profile name (e.g. Quiet Desk)", text: $newProfileName)
                .textFieldStyle(.roundedBorder)

            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { showSaveProfileSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        _ = try model.saveDraftAsNewProfile(name: newProfileName)
                        showSaveProfileSheet = false
                    } catch {
                        saveError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}
