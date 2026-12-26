import SwiftUI
import SMCKit
import ThermalSensors
import FanCore

struct DashboardView: View {
    @Bindable var model: NativeFansModel
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private let rightColumnWidth: CGFloat = 266

    private var reduceMotion: Bool {
        Motion.isReduced(systemReduceMotion)
    }

    private var highlightSensors: [ThermalSensorReading] {
        let preferredIDs = [
            ThermalSensorAggregator.cpuPerformanceAverageID,
            ThermalSensorAggregator.cpuEfficiencyAverageID,
            ThermalSensorAggregator.cpuSuperAverageID,
            ThermalSensorAggregator.pmgrDieAverageID,
            "smc.tb0t",
        ]
        var picked: [ThermalSensorReading] = []
        for id in preferredIDs {
            if let s = model.sensors.first(where: { $0.id == id }) {
                picked.append(s)
            }
        }
        if picked.count < 6 {
            for group in [SensorGroup.gpu, .soc, .storage, .battery] {
                if let s = model.sensors.first(where: { $0.group == group && !picked.contains($0) }) {
                    picked.append(s)
                }
                if picked.count >= 6 { break }
            }
        }
        return Array(picked.prefix(6))
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                if model.competitorStatus.detected {
                    competitorBanner
                } else if let readOnlyReason = model.allFansReadOnlyReason {
                    monitoringOnlyBanner(reason: readOnlyReason)
                }

                ForEach(model.notices) { notice in
                    noticeBanner(notice)
                        .transition(
                            reduceMotion
                                ? .identity
                                : .modifier(active: NoticeCollapse(visible: false), identity: NoticeCollapse(visible: true))
                        )
                }

                if !model.hasCompletedInitialRead {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Reading fans and thermal sensors…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else if let hardwareError = model.hardwareError {
                    HStack(alignment: .top, spacing: 0) {
                        hardwareErrorState(hardwareError)
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .padding(.trailing, 18)
                        Divider()
                        keyTemperaturesColumn
                            .frame(width: rightColumnWidth, alignment: .topLeading)
                            .padding(.leading, 18)
                    }
                } else if model.hasNoFans {
                    HStack(alignment: .top, spacing: 0) {
                        emptyFansState
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .padding(.trailing, 18)
                        Divider()
                        keyTemperaturesColumn
                            .frame(width: rightColumnWidth, alignment: .topLeading)
                            .padding(.leading, 18)
                    }
                } else {
                    if model.fans.count > 1 {
                        Picker("Fan", selection: $model.selectedFanIndex) {
                            ForEach(model.fans) { fan in
                                Text("\(fan.name) (\(FanReading.safeRPMText(fan.actualRPM)) RPM)").tag(fan.index)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    if let fan = model.fans.first(where: { $0.index == model.selectedFanIndex }) ?? model.fans.first {
                        FanHeroCard(model: model, fan: fan, rightColumnWidth: rightColumnWidth)

                        Divider()

                        HStack(alignment: .top, spacing: 0) {
                            FanEditorCard(model: model, fan: fan)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(.trailing, 16)

                            Divider()

                            keyTemperaturesColumn
                                .frame(width: rightColumnWidth, alignment: .topLeading)
                                .padding(.leading, 16)
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // MARK: - Inline Banners (flat single tinted surface, no border stack)

    /// Clip the fading message at the edge of the space left by the rising fan controls.
    private struct NoticeCollapse: ViewModifier {
        let visible: Bool

        func body(content: Content) -> some View {
            content
                .opacity(visible ? 1 : 0)
                .mask { Rectangle().scaleEffect(x: 1, y: visible ? 1 : 0, anchor: .top) }
        }
    }

    private var competitorBanner: some View {
        let controllerName = model.competitorStatus.competitorName
        let headline: String
        let detail: String
        if model.hasKnownCompetitorApp, let name = controllerName {
            headline = "\(name) is running – read-only"
            detail = "Monitoring, drafts, and profiles stay available. Quit \(name) to apply speeds or run Test fan."
        } else {
            headline = "Manual mode detected"
            detail = "Native Fans can only monitor this fan. Return it to Auto before applying a profile or running a test."
        }
        return HStack(spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.title3)
                .foregroundStyle(Theme.warningText)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Control & Test…") {
                model.showControlAccessSheet = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func monitoringOnlyBanner(reason: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.title3)
                .foregroundStyle(Theme.warningText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Monitoring only on this Mac")
                    .font(.subheadline.weight(.semibold))
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func noticeBanner(_ notice: SafetyNotice) -> some View {
        let color: Color = notice.severity == .error ? .red : (notice.severity == .warning ? Theme.warningText : Theme.accentText)
        let icon = notice.severity == .error ? "xmark.octagon.fill" : (notice.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title)
                    .font(.callout.weight(.semibold))
                Text(notice.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Motion.animate(Motion.content, reduced: reduceMotion) {
                    model.dismissNotice(id: notice.id)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Key Temperatures Column (flat, aligned values)

    private var keyTemperaturesColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Key Temperatures")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("All \(model.sensors.count)") {
                    model.selectedTab = .sensors
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            if highlightSensors.isEmpty {
                Text("No temperature sensors available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 13) {
                    ForEach(highlightSensors) { sensor in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(sensor.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                                Text(String(format: "%.1f °C", sensor.celsius))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(Theme.temperatureTextColor(sensor.celsius))
                                    .frame(width: 58, alignment: .trailing)
                            }
                            GeometryReader { g in
                                let frac = min(max((sensor.celsius - 20) / 80, 0.05), 1.0)
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.secondary.opacity(0.15))
                                    Capsule()
                                        .fill(Theme.temperatureColor(sensor.celsius))
                                        .frame(width: g.size.width * frac)
                                }
                            }
                            .frame(height: 3.5)
                        }
                        .help("\(sensor.name) (\(sensor.rawName))")
                    }
                }
            }
        }
    }

    // MARK: - Edge States (ContentUnavailableView, no card frames)

    private func hardwareErrorState(_ errorMessage: String) -> some View {
        ContentUnavailableView {
            Label {
                Text("Unable to read fan telemetry")
            } icon: {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
            }
        } description: {
            Text("\(errorMessage)\nFan control is disabled while SMC fan readings are unavailable. Live temperature sensors remain active.")
        }
    }

    private var emptyFansState: some View {
        ContentUnavailableView {
            Label("No controllable fans found on this Mac", systemImage: "wind")
        } description: {
            Text("Fanless Macs such as MacBook Air do not expose SMC fan keys. Live temperature monitoring remains available.")
        }
    }
}
