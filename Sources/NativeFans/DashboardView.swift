import SwiftUI
import SMCKit
import ThermalSensors
import FanCore

struct DashboardView: View {
    @Bindable var model: NativeFansModel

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
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.competitorStatus.detected {
                    competitorBanner
                } else if let readOnlyReason = model.allFansReadOnlyReason {
                    monitoringOnlyBanner(reason: readOnlyReason)
                }

                ForEach(model.notices) { notice in
                    noticeBanner(notice)
                }

                if !model.hasCompletedInitialRead {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Reading fans and thermal sensors…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 160)
                } else if let hardwareError = model.hardwareError {
                    HStack(alignment: .top, spacing: 14) {
                        hardwareErrorState(hardwareError)
                            .frame(maxWidth: .infinity)
                        thermalSnapshotCard
                            .frame(width: 248)
                    }
                } else if model.hasNoFans {
                    HStack(alignment: .top, spacing: 14) {
                        emptyFansState
                            .frame(maxWidth: .infinity)
                        thermalSnapshotCard
                            .frame(width: 248)
                    }
                } else {
                    if model.fans.count > 1 {
                        Picker("Fan", selection: $model.selectedFanIndex) {
                            ForEach(model.fans) { fan in
                                Text("\(fan.name) (\(FanReading.safeRPMText(fan.actualRPM)) RPM)").tag(fan.index)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    if let fan = model.fans.first(where: { $0.index == model.selectedFanIndex }) ?? model.fans.first {
                        // Top architectural airflow hero card
                        FanHeroCard(model: model, fan: fan)

                        // Bottom asymmetric workspace: Control Composer (left) + Thermal Snapshot (right)
                        HStack(alignment: .top, spacing: 14) {
                            FanEditorCard(model: model, fan: fan)
                                .frame(maxWidth: .infinity)

                            thermalSnapshotCard
                                .frame(width: 248)
                        }
                    }
                }
            }
            .padding(18)
        }
        .background(Theme.canvasBackground)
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
                .foregroundStyle(.orange)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
        )
    }

    private func noticeBanner(_ notice: SafetyNotice) -> some View {
        let color: Color = notice.severity == .error ? .red : (notice.severity == .warning ? .orange : Theme.accent)
        let icon = notice.severity == .error ? "xmark.octagon.fill" : (notice.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill")
        return HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(notice.title)
                    .font(.caption.weight(.semibold))
                Text(notice.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.dismissNotice(id: notice.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var thermalSnapshotCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Thermal Snapshot")
                    .font(.headline)
                Spacer()
                Button("All \(model.sensors.count)") {
                    model.selectedTab = .sensors
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
            }

            if highlightSensors.isEmpty {
                Text("No temperature sensors available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 10) {
                    ForEach(highlightSensors) { sensor in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(sensor.name)
                                    .font(.caption.weight(sensor.isComputed ? .semibold : .regular))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 6)
                                Text(String(format: "%.1f °C", sensor.celsius))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(Theme.temperatureColor(sensor.celsius))
                            }
                            GeometryReader { g in
                                let frac = min(max((sensor.celsius - 20) / 80, 0.05), 1.0)
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.secondary.opacity(0.13))
                                    Capsule()
                                        .fill(Theme.temperatureColor(sensor.celsius))
                                        .frame(width: g.size.width * frac)
                                }
                            }
                            .frame(height: 4)
                        }
                        .help(sensor.rawName)
                    }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
    }

    private func monitoringOnlyBanner(reason: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Monitoring only on this Mac")
                    .font(.subheadline.weight(.semibold))
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
        )
    }

    private func hardwareErrorState(_ errorMessage: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 32))
                .foregroundStyle(.red)
            Text("Unable to read fan telemetry")
                .font(.headline)
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("Fan control is disabled while SMC fan readings are unavailable. Live temperature sensors remain active.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .padding(24)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.red.opacity(0.3), lineWidth: 1)
        )
    }

    private var emptyFansState: some View {
        VStack(spacing: 10) {
            Image(systemName: "wind")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("No controllable fans found on this Mac")
                .font(.headline)
            Text("Fanless Macs such as MacBook Air do not expose SMC fan keys. Live temperature monitoring remains available.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
        .padding(24)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
    }
}
