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
    @State private var presetRevision = 0
    @State private var draftEditRevision = 0
    @State private var applyFromPointer: Bool?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        Motion.isReduced(systemReduceMotion)
    }

    private var applyAnimation: Animation? {
        applyFromPointer == true && !reduceMotion ? Motion.swap : nil
    }

    // A thermal release can change isDirty without an edit. Only a pointer
    // action in the editor should start the badge fade.
    private func editDraft(_ mode: FanControlMode) {
        let wasDirty = model.controlDraft.isDirty
        model.setDraftMode(mode, forFanIndex: fan.index)
        if wasDirty != model.controlDraft.isDirty && Motion.isPointerActivation {
            draftEditRevision &+= 1
        }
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Control Mode")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Label("Draft – not applied", systemImage: "pencil.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.warningText)
                    .opacity(model.controlDraft.isDirty ? 1 : 0)
                    .accessibilityHidden(!model.controlDraft.isDirty)
                    .animation(reduceMotion ? nil : Motion.swap, value: draftEditRevision)
                    .animation(applyAnimation, value: model.isApplying)
            }

            // Mode picker (always enabled for draft editing)
            Picker("Control Mode", selection: Binding(
                get: { selectedKind },
                set: { newKind in
                    Motion.animate(Motion.content, reduced: reduceMotion) {
                        switch newKind {
                        case .auto:
                            editDraft(.auto)
                        case .fixed:
                            let safeMin = fan.isValid ? fan.minRPM : 1000
                            let safeMax = fan.isValid ? fan.maxRPM : 6000
                            let initialRPM = max(safeMin, min(safeMax, (safeMin + safeMax) * 0.35))
                            editDraft(.fixed(rpm: (initialRPM / 50).rounded() * 50))
                        case .sensor:
                            editDraft(.sensor(sensorId: defaultSensorID, startTemp: 45, fullTemp: 85))
                        }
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

            // Mode-specific controls in a stable height region so the action row stays anchored
            ZStack(alignment: .topLeading) {
                switch draftMode {
                case .auto:
                    autoDescriptionView
                        .id(FanControlKind.auto)
                        .transition(modeTransition)
                case .fixed(let rpm):
                    fixedEditorView(rpm: rpm)
                        .id(FanControlKind.fixed)
                        .transition(modeTransition)
                case .sensor(let sensorId, let startTemp, let fullTemp):
                    sensorEditorView(sensorId: sensorId, startTemp: startTemp, fullTemp: fullTemp)
                        .id(FanControlKind.sensor)
                        .transition(modeTransition)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 184, alignment: .topLeading)

            // Validation issues (if any)
            if let issue = model.validationIssues.first(where: { $0.fanIndex == fan.index }) {
                Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            // Anchored desktop-sheet action bar: secondary actions left, Revert & Apply right
            HStack(spacing: 8) {
                Button {
                    newProfileName = ""
                    saveError = nil
                    showSaveProfileSheet = true
                } label: {
                    Label("Save Profile…", systemImage: "square.and.arrow.down")
                }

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

                Spacer(minLength: 8)

                Button("Revert") {
                    Motion.animate(Motion.swap, reduced: reduceMotion) {
                        model.revertDraft()
                    }
                }
                .disabled(!model.controlDraft.isDirty)

                Button {
                    applyFromPointer = Motion.isPointerActivation
                    Task { await model.applyDraft() }
                } label: {
                    ZStack {
                        Label(model.isApplying ? "Applying…" : "Apply", systemImage: "checkmark.circle")
                            .id(model.isApplying)
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                    .frame(minWidth: 74)
                    .animation(applyAnimation, value: model.isApplying)
                }
                .onChange(of: model.isApplying) { _, applying in
                    if !applying { applyFromPointer = nil }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(!model.canApplyDraft)
                .accessibilityLabel("Apply fan draft to hardware")
            }

            // Concise disabled reason whenever Apply is blocked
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
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(displayReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .sheet(isPresented: $showSaveProfileSheet) {
            saveProfileSheet
        }
    }

    private var modeTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        // Remove the old controls immediately. A partially visible first frame
        // keeps the editor readable as AppKit lays out a long sensor picker.
        return .asymmetric(
            insertion: .modifier(active: EditorEntry(entering: true), identity: EditorEntry(entering: false)),
            removal: .identity
        )
    }

    private struct EditorEntry: ViewModifier {
        let entering: Bool

        func body(content: Content) -> some View {
            content
                .opacity(entering ? 0.55 : 1)
                .offset(y: entering ? 4 : 0)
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
            iconColor = Theme.warningText
            title = "System-Reserved Fan Control (Mode 3)"
            detail = fan.controlUnsupportedReason ?? "System firmware reserves control of this fan. Native Fans stays in read-only monitoring mode."
        } else if !fan.isValid {
            icon = "exclamationmark.octagon.fill"
            iconColor = .red
            title = "Hardware Mode Unavailable"
            detail = fan.controlUnsupportedReason ?? "Fan telemetry could not be read reliably. Manual control is paused until valid readings return."
        } else if !fan.isControllable {
            icon = "eye.fill"
            iconColor = Theme.warningText
            title = "Monitoring Only on This Mac"
            detail = fan.controlUnsupportedReason ?? "This fan does not expose a verified controllable SMC interface. Native Fans stays read-only."
        } else if model.hasForeignManualFan || model.competitorStatus.detected {
            icon = "lock.fill"
            iconColor = Theme.warningText
            if model.hasKnownCompetitorApp, let name = model.competitorStatus.competitorName {
                title = "Draft: Auto (\(name) Active)"
                detail = "\(name) is running. Native Fans stays passive and will not write to hardware."
            } else {
                title = "Auto selected in draft"
                detail = "The fan is still in Manual. Native Fans can only monitor it."
            }
        } else if model.ownedFans.contains(fan.index) {
            icon = "arrow.uturn.backward.circle.fill"
            iconColor = Theme.accentText
            title = "Auto selected in draft"
            detail = "Click Apply to return this fan to macOS thermal control. Hardware keeps its current speed until applied."
        } else {
            icon = "slider.horizontal.3"
            iconColor = .secondary
            title = "No manual override active"
            detail = "Choose Fixed RPM or Sensor Curve to prepare a draft. Changes take effect only after you click Apply."
        }

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(iconColor)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // AppKit otherwise uses its default thumb duration. Interpolate only the
    // slider's presentation value. The draft and its numeric readout are exact.
    private struct PresetSlider: View, Animatable {
        var value: Double
        let limits: ClosedRange<Double>
        let onEdit: @MainActor (Double) -> Void

        nonisolated var animatableData: Double {
            get { value }
            set { value = newValue }
        }

        var body: some View {
            Slider(value: Binding(get: { value }, set: { onEdit($0) }), in: limits)
                .transaction { $0.animation = nil }
        }
    }

    private func fixedEditorView(rpm: Double) -> some View {
        let safeMin = fan.isValid ? fan.minRPM : 1000.0
        let safeMax = fan.isValid ? fan.maxRPM : 6000.0
        let safeRPM = FanCurveMath.clampRPM(rpm, minRPM: safeMin, maxRPM: safeMax)

        // Preserve exact hardware limits even on fans with a range like 1199–7199.
        func targetRPM(_ value: Double) -> Double {
            if value <= safeMin { return safeMin }
            if value >= safeMax { return safeMax }
            return FanCurveMath.clampRPM((value / 50).rounded() * 50, minRPM: safeMin, maxRPM: safeMax)
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Target Speed")
                    .font(.callout.weight(.medium))
                Spacer()
                Text("\(FanReading.safeRPMText(safeRPM)) RPM")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.accentText)
            }

            HStack(spacing: 12) {
                PresetSlider(value: safeRPM, limits: safeMin...safeMax) { value in
                    editDraft(.fixed(rpm: targetRPM(value)))
                }
                .tint(Theme.accent)
                .disabled(!fan.isValid)
                .accessibilityLabel("Fixed target RPM")
                .accessibilityValue("\(FanReading.safeRPMText(safeRPM)) RPM")
                .animation(reduceMotion ? nil : Motion.swap, value: presetRevision)

                Stepper(
                    value: Binding(
                        get: { safeRPM },
                        set: { editDraft(.fixed(rpm: $0)) }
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

            // Quick percentage shortcuts
            HStack(spacing: 6) {
                ForEach([(0.0, "Min"), (0.25, "25%"), (0.5, "50%"), (0.75, "75%"), (1.0, "Max")], id: \.1) { frac, label in
                    let target = targetRPM(safeMin + frac * (safeMax - safeMin))
                    let isSelected = abs(safeRPM - target) < 1
                    Button {
                        if Motion.isPointerActivation { presetRevision &+= 1 }
                        editDraft(.fixed(rpm: target))
                    } label: {
                        Text(label)
                            .foregroundStyle(isSelected ? Theme.accentText : .primary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!fan.isValid)
                }
                Spacer(minLength: 4)
                Text("\(FanReading.safeRPMText(fan.minRPM))–\(FanReading.safeRPMText(fan.maxRPM)) RPM")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 2)
    }

    private func sensorEditorView(sensorId: String, startTemp: Double, fullTemp: Double) -> some View {
        let currentSensor = model.sensors.first { $0.id == sensorId }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Sensor")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Picker("Sensor", selection: Binding(
                    get: { sensorId },
                    set: { newId in
                        editDraft(.sensor(sensorId: newId, startTemp: startTemp, fullTemp: fullTemp))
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

            HStack(spacing: 20) {
                HStack(spacing: 6) {
                    Text("Start ramp")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Stepper(
                        value: Binding(
                            get: { startTemp },
                            set: { val in
                                editDraft(.sensor(sensorId: sensorId, startTemp: val, fullTemp: fullTemp))
                            }
                        ),
                        in: SafetyPolicyConstants.minCurveTemp...SafetyPolicyConstants.maxCurveTemp,
                        step: 1
                    ) {
                        Text("\(FanReading.safeTempIntText(startTemp)) °C")
                            .font(.callout.weight(.medium).monospacedDigit())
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
                                editDraft(.sensor(sensorId: sensorId, startTemp: startTemp, fullTemp: val))
                            }
                        ),
                        in: SafetyPolicyConstants.minCurveTemp...SafetyPolicyConstants.maxCurveTemp,
                        step: 1
                    ) {
                        Text("\(FanReading.safeTempIntText(fullTemp)) °C")
                            .font(.callout.weight(.medium).monospacedDigit())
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
        .padding(.top, 2)
    }

    private var saveProfileSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Save Draft as Profile")
                    .font(.headline)
                Text("Save the current fan settings so you can switch to them in one click.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Form {
                TextField("Profile name", text: $newProfileName, prompt: Text("e.g. Quiet Desk"))
                    .textFieldStyle(.roundedBorder)
            }
            .formStyle(.columns)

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
        .frame(width: 360)
    }
}
