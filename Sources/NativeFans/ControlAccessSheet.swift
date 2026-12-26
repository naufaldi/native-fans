import SwiftUI
import SMCKit
import FanCore
import HelperProtocol

/// In-app Control Access, Safety Architecture & Bounded Test Fan sheet.
struct ControlAccessSheet: View {
    @Bindable var model: NativeFansModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Sheet header
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Control & Test")
                        .font(.headline)
                    Text("Session-only fan control with no background daemon")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            // Native grouped sections without nested cards
            VStack(alignment: .leading, spacing: 16) {
                // Safety protections section
                VStack(alignment: .leading, spacing: 10) {
                    Text("Safety protections")
                        .font(.subheadline.weight(.semibold))

                    safetyRow(
                        icon: "lock.shield",
                        title: "On-demand admin permission",
                        detail: "Prompts only when you apply a fan speed or run Test Fan. Nothing is installed in LaunchDaemons."
                    )
                    safetyRow(
                        icon: "checkmark.seal",
                        title: "Verified helper binary",
                        detail: "The helper is SHA-256 verified before launch and accepts commands only from this app session."
                    )
                    safetyRow(
                        icon: "timer",
                        title: "Automatic return to macOS Auto",
                        detail: "Requests Auto on quit, sleep, a crash, a 15 s timeout or a CPU average ≥ 95 °C."
                    )
                }

                Divider()

                // Bounded Test Fan section
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Test Fan")
                                .font(.subheadline.weight(.semibold))
                            Text("Requests up to \(Int(HelperProtocolConstants.defaultTestDeltaRPM)) extra RPM on Fan 0 for \(Int(HelperProtocolConstants.defaultTestDurationSeconds)) seconds, then checks that macOS has resumed control.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button {
                            Task {
                                await model.runTestFan(
                                    fanIndex: 0,
                                    deltaRPM: HelperProtocolConstants.defaultTestDeltaRPM,
                                    durationSeconds: HelperProtocolConstants.defaultTestDurationSeconds
                                )
                            }
                        } label: {
                            if model.isTestingFan {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Testing…")
                                }
                            } else {
                                Label("Test Fan", systemImage: "waveform.path.ecg")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .disabled(model.testFanDisabledReason != nil)
                    }

                    if let reason = model.testFanDisabledReason {
                        Label(reason, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let outcome = model.lastTestOutcome {
                        Divider()
                        testOutcomeSection(outcome)
                    }

                    if let err = model.lastTestError, shouldShowStandaloneTestError(err) {
                        Label(err, systemImage: "xmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(20)

            Divider()

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520)
    }

    private func safetyRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(Theme.accent)
                .frame(width: 18, alignment: .center)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func shouldShowStandaloneTestError(_ errorText: String) -> Bool {
        guard model.lastTestOutcome != nil else { return true }
        if case .unverified(let reason) = model.lastTestReleaseStatus, reason == errorText {
            return false
        }
        return true
    }

    private func testOutcomeSection(_ outcome: FanTestOutcome) -> some View {
        let status = model.lastTestReleaseStatus
        let noRPMRise = outcome.peakRPM <= outcome.beforeRPM
        let releaseLabel: String
        let statusIcon: String
        let statusColor: Color
        let messageColor: Color
        let statusMessage: String

        switch status {
        case .superseded:
            releaseLabel = "Superseded"
            statusIcon = "clock.arrow.circlepath"
            statusColor = .secondary
            messageColor = .secondary
            statusMessage = "A new control session started after this test."

        case .contradictedManual:
            releaseLabel = "Manual"
            statusIcon = "exclamationmark.triangle.fill"
            statusColor = .red
            messageColor = .red
            statusMessage = noRPMRise
                ? "Speed did not increase. Fan \(outcome.fanIndex) is still in Manual."
                : "Fan \(outcome.fanIndex) is in Manual after the test. Auto is unconfirmed."

        case .confirmedAuto:
            if outcome.errorMessage != nil {
                releaseLabel = "Auto (Error)"
                statusIcon = "exclamationmark.triangle.fill"
                statusColor = .orange
                messageColor = .primary
                statusMessage = noRPMRise
                    ? "The test failed to raise speed. Fan \(outcome.fanIndex) now reads Auto."
                    : "The test reported an error. Fan \(outcome.fanIndex) now reads Auto."
            } else if noRPMRise {
                releaseLabel = "Auto (No Rise)"
                statusIcon = "exclamationmark.triangle.fill"
                statusColor = .orange
                messageColor = .primary
                statusMessage = "Fan \(outcome.fanIndex) did not speed up. macOS has resumed control."
            } else {
                releaseLabel = "Auto Confirmed"
                statusIcon = "checkmark.shield.fill"
                statusColor = Theme.accent
                messageColor = .primary
                statusMessage = "Hardware Auto mode confirmed on Fan \(outcome.fanIndex) and helper session ended."
            }

        case .unverified(let reason):
            releaseLabel = "Unverified"
            statusIcon = "exclamationmark.triangle.fill"
            statusColor = .red
            messageColor = .red
            statusMessage = reason

        case nil:
            releaseLabel = "Unverified"
            statusIcon = "exclamationmark.triangle.fill"
            statusColor = .red
            messageColor = .red
            statusMessage = "Waiting for a fresh hardware read to confirm Auto on Fan \(outcome.fanIndex)."
        }

        return VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 2) {
                GridRow {
                    Text("Before").font(.caption2).foregroundStyle(.secondary)
                    Text("Target").font(.caption2).foregroundStyle(.secondary)
                    Text("Peak").font(.caption2).foregroundStyle(.secondary)
                    Text("Release").font(.caption2).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("\(FanReading.safeRPMText(outcome.beforeRPM)) RPM").font(.caption.weight(.semibold).monospacedDigit())
                    Text("\(FanReading.safeRPMText(outcome.targetRPM)) RPM").font(.caption.weight(.semibold).monospacedDigit())
                    Text("\(FanReading.safeRPMText(outcome.peakRPM)) RPM").font(.caption.weight(.semibold).monospacedDigit())
                    Text(releaseLabel).font(.caption.weight(.semibold)).foregroundStyle(statusColor)
                }
            }

            HStack(alignment: .top, spacing: 6) {
                Image(systemName: statusIcon)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(messageColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
