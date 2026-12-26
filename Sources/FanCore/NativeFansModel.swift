import Foundation
import Observation
import SMCKit
import ThermalSensors
import HelperProtocol

public enum AppNavigationTab: String, CaseIterable, Identifiable, Sendable {
    case dashboard = "Dashboard"
    case sensors = "Sensors"
    case profiles = "Profiles"

    public var id: String { rawValue }
}

public enum ProfileImportMode: Sendable, Equatable {
    case merge
    case replace
}

/// Verified release status of the most recent Test Fan run against fresh hardware reads.
public enum TestFanReleaseStatus: Sendable, Equatable {
    case unverified(reason: String)
    case confirmedAuto
    case contradictedManual(reason: String)
    case superseded
}

/// Main application state and orchestration model.
/// Lives in FanCore so every rule is unit-tested deterministically.
@MainActor
@Observable
public final class NativeFansModel {
    // Hardware & telemetry state
    public var fans: [FanReading] = []
    public var sensors: [ThermalSensorReading] = []
    public var hasCompletedInitialRead: Bool = false
    public var hardwareError: String?

    // Competitor & helper session state
    public var competitorStatus: CompetitorStatus = .none
    public var helperSessionActive: Bool = false
    public var ownedFans: Set<Int> = []
    public var unconfirmedFans: Set<Int> = []
    public var hasUnverifiedRestore: Bool { !unconfirmedFans.isEmpty }

    // Control state (draft vs applied)
    public var controlDraft: ControlDraft = ControlDraft()
    public var isApplying: Bool = false
    public var isTestingFan: Bool = false
    public var testingFanIndex: Int? = nil
    public var lastTestOutcome: FanTestOutcome?
    public var lastTestError: String?
    public var lastTestReleaseStatus: TestFanReleaseStatus?

    // Profiles state
    public var profilesDocument: ProfilesDocument = ProfilesDocument()
    public var activeAppliedProfileID: String = FanProfile.builtInAutoID

    // Notices & UI state
    public var notices: [SafetyNotice] = []
    public var selectedTab: AppNavigationTab = .dashboard
    public var selectedFanIndex: Int = 0
    public var isWindowVisible: Bool = true
    public var showControlAccessSheet: Bool = false

    // Dependencies
    private let fanReader: any FanReadingProvider
    private let sensorReader: any SensorReadingProvider
    private let competitorDetector: any CompetitorDetecting
    private let profileStore: ProfileStore
    private let writerClient: any FanWriterClient
    private let nowProvider: @Sendable () -> Date
    private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState

    private var controlEngine = FanControlEngine()
    private var refreshTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var didHydrateInitialDraft: Bool = false
    private var activeCPUBaseline: CPUControlBaseline? = nil
    private var isTerminating: Bool = false
    private var lastTestWasContradictedByManual: Bool = false
    private var didEmitLastTestNotice: Bool = false
    private var lastTestSuccessNoticeID: UUID? = nil

    /// Synchronously interrupts any in-flight blocking helper socket I/O without needing MainActor.
    public nonisolated func interruptWriter() {
        writerClient.interrupt()
    }

    public init(
        fanReader: any FanReadingProvider,
        sensorReader: any SensorReadingProvider,
        competitorDetector: any CompetitorDetecting,
        profileStore: ProfileStore = ProfileStore(),
        writerClient: any FanWriterClient,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        thermalStateProvider: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    ) {
        self.fanReader = fanReader
        self.sensorReader = sensorReader
        self.competitorDetector = competitorDetector
        self.profileStore = profileStore
        self.writerClient = writerClient
        self.nowProvider = nowProvider
        self.thermalStateProvider = thermalStateProvider

        let loadResult = profileStore.load()
        self.profilesDocument = loadResult.document
        if let noticeText = loadResult.notice {
            self.notices.append(SafetyNotice(
                severity: .warning,
                title: "Profiles restored to default",
                detail: noticeText,
                timestamp: nowProvider()
            ))
        }
        // Never auto-apply on launch.
        self.activeAppliedProfileID = FanProfile.builtInAutoID
    }

    // MARK: - Computed Properties

    public var hasNoFans: Bool {
        hasCompletedInitialRead && fans.isEmpty && hardwareError == nil
    }

    public var hasInvalidOrUnknownHardware: Bool {
        hardwareError != nil || fans.contains { !$0.isValid }
    }

    public var hasSystemReservedFan: Bool {
        fans.contains { $0.mode == .systemReserved }
    }

    public var hasControllableFans: Bool {
        !fans.isEmpty && fans.contains(where: \.isControllable)
    }

    /// Non-nil when fans are present and readable, but none support safe manual control
    /// (e.g. system-reserved mode 3, ambiguous mode key spelling, or unsupported key format).
    public var allFansReadOnlyReason: String? {
        guard !fans.isEmpty, fans.allSatisfy({ !$0.isControllable }) else { return nil }
        return fans.compactMap(\.controlUnsupportedReason).first
            ?? "Fan control is not supported on this Mac – monitoring only."
    }

    public var validationIssues: [DraftValidationIssue] {
        controlDraft.validate(fans: fans, sensors: sensors)
    }

    public var hottestCPUAverage: ThermalSensorReading? {
        let candidates = sensors.filter {
            ThermalSensorAggregator.cpuAverageIDs.contains($0.id) && $0.celsius.isFinite
        }
        if let hottest = candidates.max(by: { $0.celsius < $1.celsius }) {
            return hottest
        }
        return sensors.first { $0.group == .cpu && $0.celsius.isFinite }
    }

    public var primaryFan: FanReading? {
        fans.first
    }

    public var isManualControlActive: Bool {
        !ownedFans.isEmpty
    }

    private var effectiveOwnedFansForDetection: Set<Int> {
        var set = ownedFans.union(unconfirmedFans)
        if let idx = testingFanIndex {
            set.insert(idx)
        }
        return set
    }

    public var hasForeignManualFan: Bool {
        fans.contains { $0.mode == .manual && !effectiveOwnedFansForDetection.contains($0.index) }
    }

    public var hasCleanAutoHardware: Bool {
        !fans.isEmpty
            && !hasInvalidOrUnknownHardware
            && fans.allSatisfy { $0.isControllable && $0.mode == .auto }
            && !isManualControlActive
            && !isTestingFan
            && !hasUnverifiedRestore
            && !competitorStatus.detected
    }

    public var canApplyDraft: Bool {
        applyDisabledReason == nil
    }

    /// Always leaves Auto accessible while we own control or restore is unconfirmed.
    public var canRestoreAuto: Bool {
        (!ownedFans.isEmpty || !unconfirmedFans.isEmpty) && !isTestingFan
    }

    /// True when Restore Auto can actively command a connected helper session for owned fans.
    public var canCommandRestoreAuto: Bool {
        helperSessionActive && !ownedFans.isEmpty && !isTestingFan
    }

    /// True when Auto recovery can only re-read hardware because no helper session owns fans.
    public var isRecheckAutoOnly: Bool {
        canRestoreAuto && !canCommandRestoreAuto
    }

    /// True only when a specific competing controller app (e.g. Macs Fan Control) is detected,
    /// as opposed to observing unowned manual hardware mode from an unknown source.
    public var hasKnownCompetitorApp: Bool {
        guard competitorStatus.detected, let name = competitorStatus.competitorName else { return false }
        return !name.isEmpty
    }

    private var competitorBlockedMessage: String {
        if hasKnownCompetitorApp, let name = competitorStatus.competitorName {
            return competitorStatus.reason ?? "\(name) is running – Native Fans is read-only"
        }
        return "A fan is in Manual. Native Fans can only monitor it until it returns to Auto."
    }

    /// True only when the last test outcome is currently confirmed in valid hardware Auto
    /// by a fresh post-test read (never when unverified, contradicted by Manual, or superseded).
    public var isLastTestAutoConfirmed: Bool {
        lastTestReleaseStatus == .confirmedAuto
    }

    /// True only when the last test passed cleanly with an observed RPM rise, no error,
    /// and a fresh matching hardware Auto confirmation.
    public var isLastTestGreenSuccess: Bool {
        guard let outcome = lastTestOutcome,
              lastTestReleaseStatus == .confirmedAuto,
              outcome.errorMessage == nil,
              outcome.peakRPM > outcome.beforeRPM
        else { return false }
        return true
    }

    private var thermalSafetyBlockReason: String? {
        let state = thermalStateProvider()
        if state == .serious || state == .critical {
            return "System thermal state is elevated; manual fan control is blocked."
        }
        let freshCPU = currentCPUAverages()
        guard !freshCPU.isEmpty else {
            return "Fresh CPU core average temperature is unavailable; manual fan control is blocked."
        }
        if let hottest = freshCPU.map(\.celsius).max(),
           hottest >= SafetyPolicyConstants.hotGuardCPUThreshold
        {
            return "CPU temperature is at or above \(Int(SafetyPolicyConstants.hotGuardCPUThreshold)) °C; manual fan control is blocked."
        }
        return nil
    }

    public var applyDisabledReason: String? {
        if hasNoFans {
            return "No controllable fans found on this Mac."
        }
        if isTestingFan {
            return "Fan test is currently in progress."
        }
        if isApplying {
            return "Applying fan settings…"
        }

        let isAllAutoDraft = !fans.isEmpty && fans.allSatisfy { controlDraft.draftMode(for: $0.index) == .auto }
        if isAllAutoDraft {
            // Auto must always stay selectable for owned or unconfirmed fans.
            if !ownedFans.isEmpty || !unconfirmedFans.isEmpty {
                return nil
            }
            if competitorStatus.detected {
                return competitorBlockedMessage
            }
            if hasInvalidOrUnknownHardware {
                return "Fan hardware readings are currently unavailable or invalid."
            }
            if let readOnlyReason = allFansReadOnlyReason {
                return readOnlyReason
            }
            return nil
        }

        if !unconfirmedFans.isEmpty {
            let list = unconfirmedFans.sorted().map(String.init).joined(separator: ", ")
            return "Auto restore is unconfirmed for fan(s) \(list). Verify Auto before applying manual control."
        }
        if competitorStatus.detected {
            return competitorBlockedMessage
        }
        if let readOnlyReason = allFansReadOnlyReason {
            return readOnlyReason
        }
        if hasInvalidOrUnknownHardware || fans.isEmpty {
            return "Fan hardware readings are currently unavailable or invalid."
        }
        if let thermalBlock = thermalSafetyBlockReason {
            return thermalBlock
        }
        if let firstIssue = validationIssues.first {
            return firstIssue.message
        }
        return nil
    }

    /// Evaluates whether a specific saved profile can be applied right now,
    /// independent of whether the user's current unsaved draft is valid.
    public func applyProfileDisabledReason(_ profile: FanProfile) -> String? {
        if profile.isBuiltIn {
            return canRestoreAuto ? nil : "Hardware is already in Auto or controlled externally."
        }
        if hasNoFans {
            return "No controllable fans found on this Mac."
        }
        if isTestingFan {
            return "Fan test is currently in progress."
        }
        if isApplying {
            return "Applying fan settings…"
        }
        if !unconfirmedFans.isEmpty {
            let list = unconfirmedFans.sorted().map(String.init).joined(separator: ", ")
            return "Auto restore is unconfirmed for fan(s) \(list). Verify Auto first."
        }
        if competitorStatus.detected {
            return competitorBlockedMessage
        }
        if let readOnlyReason = allFansReadOnlyReason {
            return readOnlyReason
        }
        if hasInvalidOrUnknownHardware || fans.isEmpty {
            return "Fan hardware readings are currently unavailable or invalid."
        }
        if let thermalBlock = thermalSafetyBlockReason {
            return thermalBlock
        }
        let effective = ProfilePortability.effectiveModes(profile: profile, fans: fans, sensors: sensors)
        let issues = ControlDraft(draftModes: effective).validate(fans: fans, sensors: sensors)
        if let first = issues.first {
            return first.message
        }
        return nil
    }

    public func canApplyProfile(_ profile: FanProfile) -> Bool {
        applyProfileDisabledReason(profile) == nil
    }

    public var testFanDisabledReason: String? {
        if hasNoFans {
            return "No controllable fans found on this Mac."
        }
        if isTestingFan {
            return "Fan test is already running."
        }
        if isApplying {
            return "Applying fan settings…"
        }
        if isManualControlActive || hasUnverifiedRestore {
            return "Switch to confirmed Auto (macOS) before running Test fan."
        }
        if competitorStatus.detected {
            return competitorBlockedMessage
        }
        if let readOnlyReason = allFansReadOnlyReason {
            return readOnlyReason
        }
        if hasInvalidOrUnknownHardware || fans.isEmpty {
            return "Fan readings are currently unavailable or invalid."
        }
        if let thermalBlock = thermalSafetyBlockReason {
            return thermalBlock
        }
        if let fan = fans.first {
            if !fan.isValid {
                return fan.controlUnsupportedReason ?? "Fan readings are currently invalid."
            }
            if !fan.isControllable {
                return fan.controlUnsupportedReason ?? "Fan \(fan.index) is monitoring-only on this Mac."
            }
            if fan.mode != .auto {
                return "Fan must be in macOS Auto mode before testing."
            }
            let baseline = max(fan.actualRPM, fan.targetRPM, fan.minRPM)
            if (fan.maxRPM - baseline) < HelperProtocolConstants.minTestHeadroomRPM {
                return "Fan is already near maximum RPM; insufficient upward headroom."
            }
        }
        return nil
    }

    public var selectedProfile: FanProfile? {
        profilesDocument.profiles.first(where: { $0.id == profilesDocument.selectedProfileID })
    }

    /// Truthfully distinguishes Testing, Unverified Restore, Unavailable Hardware,
    /// System Reserved, Monitoring Only, External Manual, macOS Auto, and Active Profile.
    public var appliedProfileName: String {
        if isTestingFan {
            return "Testing Fan"
        }
        if hasUnverifiedRestore {
            let list = unconfirmedFans.sorted().map(String.init).joined(separator: ", ")
            return "Unverified Restore (Fan \(list))"
        }
        if hasInvalidOrUnknownHardware {
            return "Hardware Reading Unavailable"
        }
        if !isManualControlActive {
            if hasSystemReservedFan {
                return "System Reserved"
            }
            if allFansReadOnlyReason != nil {
                return "Monitoring Only"
            }
            if competitorStatus.detected || hasForeignManualFan {
                return "External Manual"
            }
            if fans.isEmpty {
                return "No Fans"
            }
            return "Auto (macOS)"
        }
        if activeAppliedProfileID.isEmpty {
            return "Custom Active"
        }
        return profilesDocument.profiles.first(where: { $0.id == activeAppliedProfileID })?.name ?? "Custom Active"
    }

    // MARK: - Polling & Refresh (NEVER triggers admin prompts!)

    public func startPolling() {
        stopPolling()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshOnce()
                let isActive = self.isWindowVisible
                    || self.isManualControlActive
                    || self.helperSessionActive
                    || self.isTestingFan
                let interval = isActive
                    ? SafetyPolicyConstants.visibleRefreshSeconds
                    : SafetyPolicyConstants.backgroundRefreshSeconds
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    public func stopPolling() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    public func refreshOnce() async {
        guard !isTerminating else { return }
        let gen = sessionGeneration
        var fanReadFailed = false

        do {
            let newFans = try fanReader.readFans()
            guard gen == sessionGeneration else { return }
            self.fans = newFans
            self.hardwareError = nil
            if selectedFanIndex >= newFans.count {
                selectedFanIndex = 0
            }
        } catch {
            guard gen == sessionGeneration else { return }
            self.fans = []
            self.hardwareError = error.localizedDescription
            fanReadFailed = true
        }

        do {
            let newSensors = try sensorReader.readSensors()
            guard gen == sessionGeneration else { return }
            self.sensors = newSensors
        } catch {
            // A failed poll is a loss of telemetry. The stale-data window can last
            // longer than an entire fan test, so invalidate this sample immediately.
            self.sensors = []
        }

        self.hasCompletedInitialRead = true

        // Positively clear unconfirmed indices ONLY when re-read as valid Auto.
        if !fanReadFailed && !unconfirmedFans.isEmpty {
            reconcileUnconfirmedFans(with: fans)
        }

        // Hydrate persisted draft selection on first valid readings (never auto-apply).
        if !didHydrateInitialDraft && !fanReadFailed && !fans.isEmpty && fans.allSatisfy(\.isValid) {
            didHydrateInitialDraft = true
            if controlDraft.draftModes.isEmpty,
               let saved = profilesDocument.profiles.first(where: { $0.id == profilesDocument.selectedProfileID })
            {
                controlDraft.draftModes = ProfilePortability.effectiveModes(profile: saved, fans: fans, sensors: sensors)
            }
            syncSelectedProfileIDToDraft(persist: false)
        }

        self.competitorStatus = competitorDetector.detect(
            fans: fans,
            ownedFanIndices: effectiveOwnedFansForDetection
        )

        // Continuously enforce thermal, baseline CPU members/origin, telemetry validity,
        // and competitor bounds throughout an active Test Fan session!
        if isTestingFan {
            await evaluateInFlightTestFanSafety(fanReadFailed: fanReadFailed, generation: gen)
            return
        }

        // Reconcile the most recent Test Fan outcome against every fresh hardware read so stale
        // green successes are suppressed on missing/invalid reads or delayed Manual mode.
        reconcileLastTestOutcome(fanReadFailed: fanReadFailed)

        // The UI can refresh during a profile change without taking over its session.
        guard !isApplying else { return }
        let connected = await writerClient.isSessionActive
        guard gen == sessionGeneration, !isTestingFan, !isApplying, !isTerminating else { return }
        self.helperSessionActive = connected

        // If fan reads failed, any owned fan vanished, or any owned fan reported invalid/uncontrollable readings,
        // relinquish immediately and disconnect — do NOT keep heartbeating!
        let presentIndices = Set(fans.map(\.index))
        let ownedVanished = !ownedFans.subtracting(presentIndices).isEmpty
        let ownedInvalid = fans.contains { ownedFans.contains($0.index) && !$0.isControllable }
        if (fanReadFailed || ownedVanished || ownedInvalid) && (!ownedFans.isEmpty || helperSessionActive) {
            let reason = fanReadFailed
                ? "Fan telemetry read failed."
                : (ownedVanished ? "Owned fan vanished from telemetry." : "Owned fan reported invalid or unsupported readings.")
            await relinquishOnReadFailure(reason: reason)
            return
        }

        // If helper is connected but we no longer own any fans or have any manual intent, disconnect cleanly.
        if helperSessionActive && ownedFans.isEmpty && !controlDraft.appliedModes.values.contains(where: { $0 != .auto }) {
            await writerClient.disconnect()
            self.helperSessionActive = false
            self.activeCPUBaseline = nil
            return
        }

        // Send heartbeat only when helper session is active AND fans are present & valid
        if helperSessionActive && !fans.isEmpty {
            do {
                try await writerClient.heartbeat()
            } catch {
                guard gen == sessionGeneration else { return }
                let lostFans = ownedFans
                sessionGeneration &+= 1
                await writerClient.disconnect()
                self.helperSessionActive = false
                self.ownedFans.removeAll()
                self.controlDraft.appliedModes.removeAll()
                self.activeAppliedProfileID = ""
                self.controlEngine.reset()
                if !lostFans.isEmpty {
                    self.unconfirmedFans.formUnion(lostFans)
                    pushNotice(
                        .error,
                        "Helper connection lost (unverified)",
                        "Connection to the fan helper ended unexpectedly. Auto restoration could not be confirmed for fan(s): \(lostFans.sorted().map(String.init).joined(separator: ", "))."
                    )
                }
                return
            }
        }

        // Only evaluate control loop when helper session is ALREADY active (polls never prompt!)
        if gen == sessionGeneration, !isApplying, !isTestingFan,
           helperSessionActive && (!ownedFans.isEmpty || controlDraft.appliedModes.values.contains(where: { $0 != .auto })) {
            await evaluateControlLoop(generation: gen)
        }
    }

    // MARK: - Draft Editing (always enabled even when competitor is running)

    public func setDraftMode(_ mode: FanControlMode, forFanIndex index: Int) {
        var sanitized = mode
        if case .fixed(let rpm) = mode, let fan = fans.first(where: { $0.index == index }), fan.isValid {
            sanitized = .fixed(rpm: FanCurveMath.clampRPM(rpm, minRPM: fan.minRPM, maxRPM: fan.maxRPM))
        }
        controlDraft.draftModes[index] = sanitized
        if didHydrateInitialDraft || !fans.isEmpty {
            syncSelectedProfileIDToDraft(persist: true)
        }
    }

    public func revertDraft() {
        controlDraft.revert()
        syncSelectedProfileIDToDraft(persist: true)
    }

    // MARK: - Explicit Apply & Auto Restore

    public func applyDraft() async {
        guard !isTerminating, canApplyDraft else { return }
        isApplying = true
        defer { isApplying = false }

        let targetModes = controlDraft.draftModes
        let allAuto = fans.allSatisfy { (targetModes[$0.index] ?? .auto) == .auto }

        if allAuto {
            await restoreAllToAuto()
            return
        }

        // Pin baseline CPU average origin & constituent member identities BEFORE admin prompt
        // so loss or replacement of a member during authorization blocks control.
        let preAdminBaseline = activeCPUBaseline ?? CPUControlBaseline.capture(from: currentCPUAverages())
        guard let preAdminBaseline else {
            pushNotice(.warning, "Write cancelled", "Fresh CPU core average temperature is unavailable.")
            return
        }

        let gen = sessionGeneration
        do {
            try await writerClient.ensureSession()
            guard gen == sessionGeneration, !isTerminating else {
                writerClient.interrupt()
                await writerClient.disconnect()
                return
            }
            self.helperSessionActive = true
        } catch {
            pushNotice(.error, "Authorization required", error.localizedDescription)
            return
        }

        // Re-validate fresh telemetry, competitor status, baseline CPU members, and thermal state AFTER admin auth BEFORE first write!
        guard await revalidateFreshSafetyBeforeWrite(expectedBaseline: preAdminBaseline) else {
            // A failed safety check also invalidates the previous profile.
            await releaseAndDisconnect()
            return
        }

        supersedeLastTestOutcome()
        controlDraft.appliedModes = targetModes
        activeAppliedProfileID = ""
        controlEngine.reset()
        await evaluateControlLoop(generation: gen)

        // Only label a switch active if it succeeded cleanly without abort/unconfirmed fans
        guard gen == sessionGeneration, !hasUnverifiedRestore else { return }
        let intendedManualIndices = Set(fans.filter { (targetModes[$0.index] ?? .auto) != .auto }.map(\.index))
        if !intendedManualIndices.isEmpty && intendedManualIndices.isSubset(of: ownedFans) {
            activeAppliedProfileID = matchingProfileID(for: targetModes) ?? ""
        } else if ownedFans.isEmpty {
            controlDraft.appliedModes.removeAll()
            activeAppliedProfileID = FanProfile.builtInAutoID
            if helperSessionActive {
                await writerClient.disconnect()
                self.helperSessionActive = false
            }
        }
    }

    public func restoreAllToAuto() async {
        guard !isTestingFan else { return }
        isApplying = true
        defer { isApplying = false }

        sessionGeneration &+= 1
        activeCPUBaseline = nil
        let previousOwned = ownedFans
        let pendingCheck = previousOwned.union(unconfirmedFans)

        if await writerClient.isSessionActive {
            do {
                let outcome = try await writerClient.releaseAll()
                await writerClient.disconnect()
                self.helperSessionActive = false
                self.ownedFans.removeAll()
                self.controlDraft.appliedModes.removeAll()
                self.controlEngine.reset()

                if outcome.allConfirmedAuto {
                    if let freshFans = try? fanReader.readFans() {
                        self.fans = freshFans
                        self.hardwareError = nil
                        reconcileUnconfirmedFans(with: freshFans)
                        for idx in pendingCheck {
                            if let fan = freshFans.first(where: { $0.index == idx }), fan.isValid, fan.mode == .auto {
                                self.unconfirmedFans.remove(idx)
                            } else {
                                self.unconfirmedFans.insert(idx)
                            }
                        }
                    } else {
                        self.unconfirmedFans.formUnion(pendingCheck)
                    }
                    self.competitorStatus = competitorDetector.detect(
                        fans: fans,
                        ownedFanIndices: effectiveOwnedFansForDetection
                    )
                    if unconfirmedFans.isEmpty {
                        for fan in fans {
                            controlDraft.draftModes[fan.index] = .auto
                        }
                        activeAppliedProfileID = FanProfile.builtInAutoID
                        syncSelectedProfileIDToDraft(persist: true)
                    } else {
                        self.activeAppliedProfileID = ""
                        pushNotice(
                            .error,
                            "Auto restore unverified",
                            "Hardware Auto could not be confirmed for fan(s): \(unconfirmedFans.sorted().map(String.init).joined(separator: ", "))."
                        )
                    }
                } else {
                    self.unconfirmedFans.formUnion(outcome.unverifiedFans)
                    self.activeAppliedProfileID = ""
                    pushNotice(
                        .error,
                        "Auto restore unverified",
                        "Hardware Auto could not be confirmed for fan(s): \(outcome.unverifiedFans.sorted().map(String.init).joined(separator: ", "))."
                    )
                }
            } catch {
                await writerClient.disconnect()
                self.helperSessionActive = false
                self.ownedFans.removeAll()
                self.controlDraft.appliedModes.removeAll()
                self.controlEngine.reset()
                self.unconfirmedFans.formUnion(pendingCheck)
                self.activeAppliedProfileID = ""
                pushNotice(.error, "Failed to restore Auto", error.localizedDescription)
            }
        } else {
            // Re-read hardware to positively verify whether fans are actually in Auto before clearing unconfirmed state
            if let freshFans = try? fanReader.readFans() {
                self.fans = freshFans
                self.hardwareError = nil
                reconcileUnconfirmedFans(with: freshFans)
                for idx in previousOwned {
                    if let fan = freshFans.first(where: { $0.index == idx }), fan.isValid, fan.mode == .auto {
                        unconfirmedFans.remove(idx)
                    } else {
                        unconfirmedFans.insert(idx)
                    }
                }
            } else {
                // Fail closed on missing readbacks
                unconfirmedFans.formUnion(previousOwned)
            }

            ownedFans.removeAll()
            controlDraft.appliedModes.removeAll()
            controlEngine.reset()
            self.competitorStatus = competitorDetector.detect(
                fans: fans,
                ownedFanIndices: effectiveOwnedFansForDetection
            )

            if unconfirmedFans.isEmpty {
                for fan in fans {
                    controlDraft.draftModes[fan.index] = .auto
                }
                activeAppliedProfileID = FanProfile.builtInAutoID
                syncSelectedProfileIDToDraft(persist: true)
            } else {
                activeAppliedProfileID = ""
                pushNotice(
                    .error,
                    "Auto restore unverified",
                    "Helper is disconnected and Auto could not be confirmed for fan(s): \(unconfirmedFans.sorted().map(String.init).joined(separator: ", "))."
                )
            }
        }
    }

    // MARK: - Bounded Test Fan

    public func runTestFan(
        fanIndex: Int = 0,
        deltaRPM: Double = HelperProtocolConstants.defaultTestDeltaRPM,
        durationSeconds: Double = HelperProtocolConstants.defaultTestDurationSeconds
    ) async {
        guard !isTerminating else { return }
        guard testFanDisabledReason == nil else {
            lastTestError = testFanDisabledReason
            return
        }

        // Pin baseline CPU average origin & constituent member identities BEFORE admin prompt.
        guard let preAdminBaseline = CPUControlBaseline.capture(from: currentCPUAverages()) else {
            lastTestError = "Fresh CPU core average temperature is unavailable."
            return
        }

        var activeGeneration = sessionGeneration
        var didStartHardwareTest = false
        isTestingFan = true
        testingFanIndex = fanIndex
        activeCPUBaseline = preAdminBaseline
        lastTestError = nil
        lastTestOutcome = nil
        lastTestReleaseStatus = nil
        lastTestWasContradictedByManual = false
        didEmitLastTestNotice = false
        suppressStaleTestSuccessNotice()
        defer {
            if activeGeneration == sessionGeneration {
                isTestingFan = false
                testingFanIndex = nil
                activeCPUBaseline = nil
            }
        }

        do {
            try await writerClient.ensureSession()
            guard activeGeneration == sessionGeneration, !isTerminating else {
                writerClient.interrupt()
                await writerClient.disconnect()
                self.helperSessionActive = false
                return
            }
            self.helperSessionActive = true

            // Re-validate fresh telemetry, competitor, baseline CPU members, thermal state, clean Auto, and headroom AFTER admin auth BEFORE write!
            guard await revalidateFreshSafetyBeforeWrite(
                expectedBaseline: preAdminBaseline,
                requireCleanAutoForFan: fanIndex,
                testDeltaRPM: deltaRPM
            ) else {
                if activeGeneration == sessionGeneration {
                    lastTestError = "Safety preflight failed after authorization (competitor detected, non-Auto mode, insufficient headroom, or missing/degraded/hot CPU telemetry)."
                }
                await writerClient.disconnect()
                self.helperSessionActive = false
                return
            }

            didStartHardwareTest = true
            let outcome = try await writerClient.testFan(
                fanIndex: fanIndex,
                deltaRPM: deltaRPM,
                durationSeconds: durationSeconds
            )

            // Guard against racing an in-flight safety abort or quit/sleep with a stale response!
            guard activeGeneration == sessionGeneration, !isTerminating else { return }

            // Always end Test Fan privilege on both success and failure.
            await writerClient.disconnect()
            self.helperSessionActive = false

            guard activeGeneration == sessionGeneration, !isTerminating else { return }
            self.lastTestOutcome = outcome
            let helperClaimedAuto = outcome.autoConfirmed && outcome.finalMode == .auto
            if !helperClaimedAuto {
                self.unconfirmedFans.insert(fanIndex)
                self.lastTestError = outcome.errorMessage ?? "Auto restore could not be confirmed."
                self.didEmitLastTestNotice = true
                if outcome.finalMode == .manual {
                    self.lastTestWasContradictedByManual = true
                    self.lastTestReleaseStatus = .contradictedManual(
                        reason: "Fan \(fanIndex) ended in Manual mode instead of Auto."
                    )
                } else {
                    self.lastTestReleaseStatus = .unverified(
                        reason: self.lastTestError ?? "Auto restore could not be confirmed."
                    )
                }
                pushNotice(.error, "Test fan restore unverified", self.lastTestError ?? "")
            } else {
                if let err = outcome.errorMessage {
                    self.lastTestError = err
                }
                // Keep release unverified until the post-test fresh hardware read confirms Auto.
                self.lastTestReleaseStatus = .unverified(
                    reason: "Waiting for a fresh hardware read to confirm Auto on Fan \(fanIndex)."
                )
            }

            // End this generation before refresh suspends. A new operation can
            // start during that await and must not be cleared by our defer.
            sessionGeneration &+= 1
            isTestingFan = false
            testingFanIndex = nil
            activeCPUBaseline = nil
            await refreshOnce()
        } catch {
            // If an in-flight safety abort or lifecycle quit/sleep already bumped sessionGeneration,
            // do NOT race with a second abort or overwrite its notice/error!
            guard activeGeneration == sessionGeneration, !isTerminating else { return }
            self.lastTestError = error.localizedDescription
            // Track the generation owned by abortAndReleaseAll so our defer reliably ends
            // testing state once release completes, while yielding if a concurrent safety or
            // lifecycle event advances sessionGeneration further.
            activeGeneration = sessionGeneration &+ 1
            await abortAndReleaseAll(
                candidateUnconfirmed: didStartHardwareTest ? [fanIndex] : [],
                reasonTitle: "Fan test failed",
                reasonDetail: error.localizedDescription
            )
        }
    }

    // MARK: - Profile CRUD & Switching

    public func loadProfileIntoDraft(_ profile: FanProfile) {
        let effective = ProfilePortability.effectiveModes(profile: profile, fans: fans, sensors: sensors)
        controlDraft.draftModes = effective
        didHydrateInitialDraft = true
        if fans.isEmpty {
            profilesDocument.selectedProfileID = profile.id
            persistProfilesDocument()
        } else {
            syncSelectedProfileIDToDraft(persist: true)
        }
    }

    public func selectAndApplyProfile(_ profile: FanProfile) async {
        guard !isTerminating, !isTestingFan else { return }
        if profile.id == FanProfile.builtInAutoID {
            await restoreAllToAuto()
            return
        }
        guard canApplyProfile(profile) else { return }
        loadProfileIntoDraft(profile)
        guard canApplyDraft else { return }
        await applyDraft()
    }

    public func saveDraftAsNewProfile(name: String) throws -> FanProfile {
        let clean = try ProfileStore.validateProfileName(name)
        if profilesDocument.profiles.contains(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            throw ProfileStoreError.duplicateName(clean)
        }
        var modes: [String: FanControlMode] = [:]
        for (idx, mode) in controlDraft.draftModes {
            modes[String(idx)] = mode
        }
        let profile = FanProfile(name: clean, isBuiltIn: false, fanModes: modes)
        var nextDoc = profilesDocument
        nextDoc.profiles.append(profile)
        nextDoc.selectedProfileID = profile.id
        try profileStore.save(nextDoc)
        profilesDocument = nextDoc
        return profile
    }

    public func renameProfile(id: String, newName: String) throws {
        guard let idx = profilesDocument.profiles.firstIndex(where: { $0.id == id }) else {
            throw ProfileStoreError.notFound(id)
        }
        guard !profilesDocument.profiles[idx].isBuiltIn else {
            throw ProfileStoreError.builtInImmutable
        }
        let clean = try ProfileStore.validateProfileName(newName)
        if profilesDocument.profiles.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            throw ProfileStoreError.duplicateName(clean)
        }
        var nextDoc = profilesDocument
        nextDoc.profiles[idx].name = clean
        try profileStore.save(nextDoc)
        profilesDocument = nextDoc
    }

    public func updateProfileFromDraft(id: String) throws {
        guard let idx = profilesDocument.profiles.firstIndex(where: { $0.id == id }) else {
            throw ProfileStoreError.notFound(id)
        }
        guard !profilesDocument.profiles[idx].isBuiltIn else {
            throw ProfileStoreError.builtInImmutable
        }
        var modes: [String: FanControlMode] = [:]
        for (fanIdx, mode) in controlDraft.draftModes {
            modes[String(fanIdx)] = mode
        }
        var nextDoc = profilesDocument
        nextDoc.profiles[idx].fanModes = modes
        nextDoc.selectedProfileID = id
        try profileStore.save(nextDoc)
        profilesDocument = nextDoc
        // Preserve active hardware profile truth separately: if this edited profile was active on hardware,
        // applied state becomes Custom Active until explicitly re-applied.
        if isManualControlActive && activeAppliedProfileID == id {
            activeAppliedProfileID = ""
        }
    }

    public func deleteProfile(id: String) throws {
        guard let idx = profilesDocument.profiles.firstIndex(where: { $0.id == id }) else {
            throw ProfileStoreError.notFound(id)
        }
        guard !profilesDocument.profiles[idx].isBuiltIn else {
            throw ProfileStoreError.builtInImmutable
        }
        var nextDoc = profilesDocument
        nextDoc.profiles.remove(at: idx)
        if nextDoc.selectedProfileID == id {
            nextDoc.selectedProfileID = matchingProfileID(for: controlDraft.draftModes, in: nextDoc.profiles) ?? ""
        }
        try profileStore.save(nextDoc)
        profilesDocument = nextDoc
        // If the active preset is deleted while manual control is active, keep it as Custom Active.
        if activeAppliedProfileID == id {
            activeAppliedProfileID = isManualControlActive ? "" : FanProfile.builtInAutoID
        }
    }

    public func exportProfilesData() throws -> Data {
        try profileStore.exportJSON(profilesDocument)
    }

    public func importProfilesData(_ data: Data, mode: ProfileImportMode = .merge) throws {
        let imported = try profileStore.importJSON(data)
        let incomingCustom = imported.profiles.filter { !$0.isBuiltIn }

        var nextDoc: ProfilesDocument
        var addedCount = 0

        switch mode {
        case .replace:
            nextDoc = imported
            addedCount = incomingCustom.count
        case .merge:
            var merged = profilesDocument.profiles
            var existingIDs = Set(merged.map(\.id))
            var existingNamesLower = Set(merged.map { $0.name.lowercased() })

            for profile in incomingCustom {
                let finalID = existingIDs.contains(profile.id) ? UUID().uuidString : profile.id
                var finalName = profile.name
                if existingNamesLower.contains(finalName.lowercased()) {
                    var suffix = 2
                    while existingNamesLower.contains("\(profile.name) (\(suffix))".lowercased()) {
                        suffix += 1
                    }
                    let candidate = "\(profile.name) (\(suffix))"
                    if candidate.count <= SafetyPolicyConstants.maxProfileNameLength {
                        finalName = candidate
                    } else {
                        let prefixLen = max(1, SafetyPolicyConstants.maxProfileNameLength - " (\(suffix))".count)
                        finalName = String(profile.name.prefix(prefixLen)) + " (\(suffix))"
                    }
                }
                existingIDs.insert(finalID)
                existingNamesLower.insert(finalName.lowercased())
                merged.append(FanProfile(id: finalID, name: finalName, isBuiltIn: false, fanModes: profile.fanModes))
                addedCount += 1
            }
            nextDoc = ProfilesDocument(
                schemaVersion: SafetyPolicyConstants.currentProfileSchemaVersion,
                selectedProfileID: profilesDocument.selectedProfileID,
                profiles: merged
            )
        }

        // Sync draft selection with actual draft content (never auto-apply).
        if !fans.isEmpty {
            nextDoc.selectedProfileID = matchingProfileID(for: controlDraft.draftModes, in: nextDoc.profiles) ?? ""
        } else if !nextDoc.profiles.contains(where: { $0.id == nextDoc.selectedProfileID }) {
            nextDoc.selectedProfileID = FanProfile.builtInAutoID
        }

        try profileStore.save(nextDoc)
        self.profilesDocument = nextDoc

        // Preserve active profile truth separately on import.
        if isManualControlActive {
            if let existingActive = nextDoc.profiles.first(where: { $0.id == activeAppliedProfileID }) {
                let effective = ProfilePortability.effectiveModes(profile: existingActive, fans: fans, sensors: sensors)
                let stillMatches = fans.allSatisfy { fan in
                    (controlDraft.appliedModes[fan.index] ?? .auto) == (effective[fan.index] ?? .auto)
                }
                if !stillMatches {
                    activeAppliedProfileID = ""
                }
            } else {
                activeAppliedProfileID = ""
            }
        }

        let verb = mode == .replace ? "Replaced with" : "Imported"
        pushNotice(.info, "Profiles imported", "\(verb) \(addedCount) custom profile(s).")
    }

    public func dismissNotice(id: UUID) {
        notices.removeAll { $0.id == id }
    }

    public func reportError(title: String, detail: String) {
        pushNotice(.error, title, detail)
    }

    // MARK: - Lifecycle (Quit, Sleep, Wake)

    public func handleWillSleep() async {
        sessionGeneration &+= 1
        if isTestingFan {
            if let idx = testingFanIndex {
                unconfirmedFans.insert(idx)
            }
            isTestingFan = false
            testingFanIndex = nil
            activeCPUBaseline = nil
            writerClient.interrupt()
        }
        await releaseAndDisconnect()
    }

    /// Never auto-resume manual operation on wake.
    public func handleDidWake() async {
        guard !isTerminating else { return }
        sessionGeneration &+= 1
        ownedFans.removeAll()
        activeCPUBaseline = nil
        controlDraft.appliedModes.removeAll()
        activeAppliedProfileID = unconfirmedFans.isEmpty ? FanProfile.builtInAutoID : ""
        controlEngine.reset()
        await refreshOnce()
    }

    public func handleWillTerminate(budget: Duration = .milliseconds(1800)) async {
        isTerminating = true
        sessionGeneration &+= 1
        stopPolling()

        if isTestingFan {
            if let idx = testingFanIndex {
                unconfirmedFans.insert(idx)
            }
            isTestingFan = false
            testingFanIndex = nil
            writerClient.interrupt()
        }

        let client = self.writerClient
        let previouslyOwned = self.ownedFans

        // Race graceful release against an independent one-shot timer without awaiting uncooperative work.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let coordinator = BoundedShutdownCoordinator(
                budget: budget,
                queueLabel: "local.nativefans.model.terminate",
                onInterrupt: {
                    client.interrupt()
                },
                gracefulRelease: { [weak self] in
                    guard let self else { return }
                    await self.releaseAndDisconnect()
                },
                onFinish: { _ in
                    continuation.resume()
                }
            )
            coordinator.begin()
        }

        // Ensure local state is clean even if graceful release timed out
        if !previouslyOwned.isEmpty && helperSessionActive {
            unconfirmedFans.formUnion(previouslyOwned)
        }
        helperSessionActive = false
        ownedFans.removeAll()
        activeCPUBaseline = nil
        controlDraft.appliedModes.removeAll()
        activeAppliedProfileID = unconfirmedFans.isEmpty ? FanProfile.builtInAutoID : ""
        controlEngine.reset()
    }

    private func evaluateInFlightTestFanSafety(fanReadFailed: Bool, generation: UInt64) async {
        guard generation == sessionGeneration, isTestingFan, !isTerminating else { return }

        if competitorStatus.detected {
            await abortInFlightTestFan(
                fanReadFailed: fanReadFailed,
                reasonTitle: "Fan test aborted",
                reasonDetail: competitorStatus.reason ?? "Competing fan controller detected during Test Fan."
            )
            return
        }

        if fanReadFailed {
            await abortInFlightTestFan(
                fanReadFailed: true,
                reasonTitle: "Fan test aborted",
                reasonDetail: "Fan telemetry read failed during Test Fan."
            )
            return
        }

        if let idx = testingFanIndex {
            guard let testedFan = fans.first(where: { $0.index == idx }), testedFan.isControllable else {
                await abortInFlightTestFan(
                    fanReadFailed: false,
                    reasonTitle: "Fan test aborted",
                    reasonDetail: "Fan \(idx) telemetry became unavailable or non-controllable during Test Fan."
                )
                return
            }
        }

        let thermalState = thermalStateProvider()
        if thermalState == .serious || thermalState == .critical {
            let label = thermalState == .critical ? "critical" : "serious"
            await abortInFlightTestFan(
                fanReadFailed: false,
                reasonTitle: "Fan test aborted",
                reasonDetail: "System thermal state became \(label) during Test Fan."
            )
            return
        }

        let freshCPU = currentCPUAverages()
        guard !freshCPU.isEmpty else {
            await abortInFlightTestFan(
                fanReadFailed: false,
                reasonTitle: "Fan test aborted",
                reasonDetail: "Baseline CPU core average telemetry became missing, stale, or degraded during Test Fan."
            )
            return
        }

        if let hottest = freshCPU.map(\.celsius).max(),
           hottest >= SafetyPolicyConstants.hotGuardCPUThreshold
        {
            await abortInFlightTestFan(
                fanReadFailed: false,
                reasonTitle: "Fan test aborted",
                reasonDetail: String(format: "CPU average reached %.1f °C during Test Fan.", hottest)
            )
            return
        }
    }

    private func abortInFlightTestFan(
        fanReadFailed: Bool,
        reasonTitle: String,
        reasonDetail: String
    ) async {
        sessionGeneration &+= 1
        let abortedFan = testingFanIndex
        isTestingFan = false
        testingFanIndex = nil
        activeCPUBaseline = nil

        if let abortedFan {
            unconfirmedFans.insert(abortedFan)
        }

        // Synchronously interrupt any blocked socket I/O so the helper detects EOF immediately and restores Auto.
        writerClient.interrupt()
        await writerClient.disconnect()
        helperSessionActive = false
        lastTestError = reasonDetail
        lastTestReleaseStatus = nil
        suppressStaleTestSuccessNotice()

        // Only clear unconfirmed indices if hardware Auto is genuinely read now; otherwise preserve until confirmed.
        if !fanReadFailed, let freshFans = try? fanReader.readFans() {
            self.fans = freshFans
            self.hardwareError = nil
            reconcileUnconfirmedFans(with: freshFans)
        }

        pushNotice(.warning, reasonTitle, reasonDetail)
    }

    private func releaseAndDisconnect() async {
        let previouslyOwned = ownedFans
        if await writerClient.isSessionActive {
            if let outcome = try? await writerClient.releaseAll() {
                if !outcome.allConfirmedAuto {
                    unconfirmedFans.formUnion(outcome.unverifiedFans)
                } else {
                    unconfirmedFans.subtract(outcome.releasedFans)
                }
            } else {
                unconfirmedFans.formUnion(previouslyOwned)
            }
            await writerClient.disconnect()
        } else if !previouslyOwned.isEmpty {
            unconfirmedFans.formUnion(previouslyOwned)
        }
        helperSessionActive = false
        ownedFans.removeAll()
        activeCPUBaseline = nil
        controlDraft.appliedModes.removeAll()
        activeAppliedProfileID = unconfirmedFans.isEmpty ? FanProfile.builtInAutoID : ""
        controlEngine.reset()
    }

    private func relinquishOnReadFailure(reason: String) async {
        await abortAndReleaseAll(
            candidateUnconfirmed: ownedFans,
            reasonTitle: "Released control on telemetry error",
            reasonDetail: reason
        )
    }

    private func abortAndReleaseAll(
        candidateUnconfirmed: Set<Int>,
        reasonTitle: String,
        reasonDetail: String
    ) async {
        sessionGeneration &+= 1
        let allCandidates = ownedFans.union(candidateUnconfirmed)
        controlDraft.appliedModes.removeAll()
        controlEngine.reset()
        activeAppliedProfileID = ""

        if await writerClient.isSessionActive {
            do {
                let outcome = try await writerClient.releaseAll()
                if outcome.allConfirmedAuto {
                    // Positively cleared by helper; still check any candidates not in releasedFans
                    let remaining = allCandidates.subtracting(outcome.releasedFans)
                    unconfirmedFans.formUnion(remaining)
                } else {
                    unconfirmedFans.formUnion(outcome.unverifiedFans)
                }
            } catch {
                unconfirmedFans.formUnion(allCandidates)
            }
            // Always disconnect so guardian/lease can run and heartbeat stops!
            await writerClient.disconnect()
        } else {
            unconfirmedFans.formUnion(allCandidates)
        }

        helperSessionActive = false
        ownedFans.removeAll()
        activeCPUBaseline = nil

        // Re-read hardware once to positively clear any fan confirmed back in valid Auto.
        if let freshFans = try? fanReader.readFans() {
            self.fans = freshFans
            self.hardwareError = nil
            reconcileUnconfirmedFans(with: freshFans)
        }

        if unconfirmedFans.isEmpty {
            activeAppliedProfileID = FanProfile.builtInAutoID
        }

        pushNotice(.error, reasonTitle, reasonDetail)
    }

    private func reconcileUnconfirmedFans(with currentFans: [FanReading]) {
        for idx in unconfirmedFans {
            if let fan = currentFans.first(where: { $0.index == idx }),
               fan.isValid,
               fan.mode == .auto
            {
                unconfirmedFans.remove(idx)
            }
        }
    }

    private func suppressStaleTestSuccessNotice() {
        if let id = lastTestSuccessNoticeID {
            notices.removeAll { $0.id == id }
            lastTestSuccessNoticeID = nil
        }
    }

    private func supersedeLastTestOutcome() {
        suppressStaleTestSuccessNotice()
        if lastTestOutcome != nil {
            lastTestReleaseStatus = .superseded
        }
    }

    private func reconcileLastTestOutcome(fanReadFailed: Bool) {
        guard let outcome = lastTestOutcome else { return }
        if case .superseded = lastTestReleaseStatus { return }

        if isManualControlActive {
            supersedeLastTestOutcome()
            return
        }

        if fanReadFailed {
            suppressStaleTestSuccessNotice()
            lastTestReleaseStatus = .unverified(
                reason: "Hardware read failed; Auto could not be verified on Fan \(outcome.fanIndex)."
            )
            return
        }

        guard let fan = fans.first(where: { $0.index == outcome.fanIndex }) else {
            suppressStaleTestSuccessNotice()
            lastTestReleaseStatus = .unverified(
                reason: "Fan \(outcome.fanIndex) is missing from telemetry; Auto is unverified."
            )
            return
        }

        guard fan.isValid else {
            suppressStaleTestSuccessNotice()
            lastTestReleaseStatus = .unverified(
                reason: "Fan \(outcome.fanIndex) reported invalid telemetry; Auto is unverified."
            )
            return
        }

        if fan.mode == .manual {
            lastTestWasContradictedByManual = true
            suppressStaleTestSuccessNotice()
            lastTestReleaseStatus = .contradictedManual(
                reason: "Fan \(outcome.fanIndex) is in Manual after the test. Native Fans is monitoring it."
            )
            return
        }

        if fan.mode != .auto {
            suppressStaleTestSuccessNotice()
            lastTestReleaseStatus = .unverified(
                reason: "Fan \(outcome.fanIndex) reported \(fan.mode.label) instead of Auto."
            )
            return
        }

        guard outcome.autoConfirmed && outcome.finalMode == .auto else {
            lastTestReleaseStatus = .unverified(
                reason: "Fan \(outcome.fanIndex) now reads Auto, but the earlier test did not confirm Auto."
            )
            return
        }

        if lastTestWasContradictedByManual {
            lastTestReleaseStatus = .unverified(
                reason: "Fan \(outcome.fanIndex) now reads Auto, but this test was previously contradicted by Manual mode."
            )
            return
        }

        lastTestReleaseStatus = .confirmedAuto
        if !didEmitLastTestNotice {
            didEmitLastTestNotice = true
            if let err = outcome.errorMessage {
                pushNotice(.warning, "Test fan completed with error", err)
            } else if outcome.peakRPM <= outcome.beforeRPM {
                pushNotice(
                    .warning,
                    "Fan test observed no RPM increase",
                    "Fan \(outcome.fanIndex) stayed at \(FanReading.safeRPMText(outcome.beforeRPM)) RPM during the test."
                )
            } else {
                let notice = SafetyNotice(
                    severity: .info,
                    title: "Fan test passed",
                    detail: "Fan \(outcome.fanIndex): \(FanReading.safeRPMText(outcome.beforeRPM)) → peak \(FanReading.safeRPMText(outcome.peakRPM)) RPM, Auto confirmed.",
                    timestamp: nowProvider()
                )
                notices.append(notice)
                if notices.count > 5 {
                    notices.removeFirst(notices.count - 5)
                }
                lastTestSuccessNoticeID = notice.id
            }
        }
    }

    private func currentCPUAverages(baseline: CPUControlBaseline? = nil) -> [ThermalSensorReading] {
        let effectiveBaseline = baseline ?? ((!ownedFans.isEmpty || isTestingFan) ? activeCPUBaseline : nil)
        return FanControlEngine.freshCPUAverages(
            in: sensors,
            now: nowProvider(),
            baseline: effectiveBaseline
        )
    }

    private func revalidateFreshSafetyBeforeWrite(
        expectedBaseline: CPUControlBaseline? = nil,
        requireCleanAutoForFan testFanIndex: Int? = nil,
        testDeltaRPM: Double? = nil
    ) async -> Bool {
        do {
            self.fans = try fanReader.readFans()
            self.hardwareError = nil
            self.sensors = try sensorReader.readSensors()
        } catch {
            self.hardwareError = error.localizedDescription
            pushNotice(.error, "Preflight read failed", error.localizedDescription)
            return false
        }

        if fans.isEmpty || fans.contains(where: { !$0.isValid }) {
            pushNotice(.error, "Write cancelled", "Fan hardware readings are currently unavailable or invalid.")
            return false
        }

        self.competitorStatus = competitorDetector.detect(
            fans: fans,
            ownedFanIndices: effectiveOwnedFansForDetection
        )
        if competitorStatus.detected {
            pushNotice(.warning, "Write cancelled", competitorStatus.reason ?? "Competing fan controller detected.")
            return false
        }

        let thermalState = thermalStateProvider()
        if thermalState == .serious || thermalState == .critical {
            pushNotice(.warning, "Write cancelled", "System thermal state is elevated; staying on macOS Auto.")
            return false
        }

        let freshCPU = currentCPUAverages(baseline: expectedBaseline)
        guard !freshCPU.isEmpty, let verifiedBaseline = expectedBaseline ?? CPUControlBaseline.capture(from: freshCPU) else {
            pushNotice(.warning, "Write cancelled", "Fresh baseline CPU core average telemetry is unavailable or degraded.")
            return false
        }
        if let hottest = freshCPU.map(\.celsius).max(),
           hottest >= SafetyPolicyConstants.hotGuardCPUThreshold
        {
            pushNotice(.warning, "Write cancelled", "CPU temperature is at or above \(Int(SafetyPolicyConstants.hotGuardCPUThreshold)) °C.")
            return false
        }

        if let fanIdx = testFanIndex {
            guard let fan = fans.first(where: { $0.index == fanIdx }), fan.isControllable, fan.mode == .auto else {
                pushNotice(.warning, "Test cancelled", "Fan \(fanIdx) is not controllable in clean macOS Auto mode.")
                return false
            }
            let baseline = max(fan.actualRPM, fan.targetRPM, fan.minRPM)
            if (fan.maxRPM - baseline) < HelperProtocolConstants.minTestHeadroomRPM {
                pushNotice(.warning, "Test cancelled", "Fan \(fanIdx) has insufficient upward RPM headroom.")
                return false
            }
            if let delta = testDeltaRPM, !delta.isFinite {
                return false
            }
        }

        // Lock the verified CPU average origin and exact constituent identities for the active control/test session.
        activeCPUBaseline = verifiedBaseline
        return true
    }

    // MARK: - Control Loop Execution

    private func evaluateControlLoop(generation: UInt64) async {
        guard generation == sessionGeneration, !isTerminating else { return }
        let actions = controlEngine.evaluate(
            now: nowProvider(),
            fans: fans,
            sensors: sensors,
            appliedModes: controlDraft.appliedModes,
            ownedFans: ownedFans,
            competitor: competitorStatus,
            thermalState: thermalStateProvider(),
            cpuBaseline: activeCPUBaseline
        )

        for action in actions {
            guard generation == sessionGeneration else { return }
            switch action {
            case .setManual(let fanIndex, let rpm):
                do {
                    let updated = try await writerClient.setManual(fanIndex: fanIndex, rpm: rpm)
                    guard generation == sessionGeneration else { return }
                    ownedFans.insert(fanIndex)
                    unconfirmedFans.remove(fanIndex)
                    if !updated.isEmpty { self.fans = updated }
                } catch {
                    // Failed first or partial multi-fan manual command:
                    // cancel further intents, release ALL session-owned fans, and disconnect!
                    await abortAndReleaseAll(
                        candidateUnconfirmed: [fanIndex],
                        reasonTitle: "Fan control error",
                        reasonDetail: error.localizedDescription
                    )
                    return
                }

            case .setAuto(let fanIndex, let notice):
                do {
                    let updated = try await writerClient.setAuto(fanIndex: fanIndex)
                    guard generation == sessionGeneration else { return }
                    ownedFans.remove(fanIndex)
                    controlDraft.appliedModes[fanIndex] = .auto
                    if !updated.isEmpty {
                        self.fans = updated
                        if let fan = updated.first(where: { $0.index == fanIndex }), fan.isValid, fan.mode == .auto {
                            unconfirmedFans.remove(fanIndex)
                        } else {
                            unconfirmedFans.insert(fanIndex)
                        }
                    } else {
                        unconfirmedFans.remove(fanIndex)
                    }
                    if let notice {
                        activeAppliedProfileID = ""
                        notices.append(notice)
                    }
                } catch {
                    await abortAndReleaseAll(
                        candidateUnconfirmed: [fanIndex],
                        reasonTitle: "Auto restore failed",
                        reasonDetail: error.localizedDescription
                    )
                    return
                }

            case .releaseAll(let notice):
                do {
                    let previouslyOwned = ownedFans
                    let outcome = try await writerClient.releaseAll()
                    guard generation == sessionGeneration else { return }
                    await writerClient.disconnect()
                    self.helperSessionActive = false
                    self.ownedFans.removeAll()
                    self.activeCPUBaseline = nil
                    self.controlDraft.appliedModes.removeAll()
                    self.controlEngine.reset()

                    if outcome.allConfirmedAuto {
                        if let freshFans = try? fanReader.readFans() {
                            self.fans = freshFans
                            self.hardwareError = nil
                            reconcileUnconfirmedFans(with: freshFans)
                            for idx in previouslyOwned {
                                if let fan = freshFans.first(where: { $0.index == idx }), fan.isValid, fan.mode == .auto {
                                    self.unconfirmedFans.remove(idx)
                                } else {
                                    self.unconfirmedFans.insert(idx)
                                }
                            }
                        } else {
                            self.unconfirmedFans.formUnion(previouslyOwned)
                        }
                        if unconfirmedFans.isEmpty {
                            self.activeAppliedProfileID = FanProfile.builtInAutoID
                            notices.append(notice)
                        } else {
                            self.activeAppliedProfileID = ""
                            pushNotice(
                                .error,
                                "Auto restore unverified",
                                "Could not confirm Auto for fan(s): \(unconfirmedFans.sorted().map(String.init).joined(separator: ", "))."
                            )
                        }
                    } else {
                        self.unconfirmedFans.formUnion(outcome.unverifiedFans)
                        self.activeAppliedProfileID = ""
                        pushNotice(
                            .error,
                            "Auto restore unverified",
                            "Could not confirm Auto for fan(s): \(outcome.unverifiedFans.sorted().map(String.init).joined(separator: ", "))."
                        )
                    }
                    return
                } catch {
                    await abortAndReleaseAll(
                        candidateUnconfirmed: ownedFans,
                        reasonTitle: "Release failed",
                        reasonDetail: error.localizedDescription
                    )
                    return
                }
            }
        }

        // A profile can release fan 0 before acquiring fan 1. Finish the entire
        // change before deciding that the session is no longer needed.
        if generation == sessionGeneration, ownedFans.isEmpty, helperSessionActive {
            activeAppliedProfileID = FanProfile.builtInAutoID
            activeCPUBaseline = nil
            await writerClient.disconnect()
            helperSessionActive = false
        }
    }

    private func syncSelectedProfileIDToDraft(persist: Bool) {
        let matched = matchingProfileID(for: controlDraft.draftModes) ?? ""
        if profilesDocument.selectedProfileID != matched {
            profilesDocument.selectedProfileID = matched
            if persist {
                persistProfilesDocument()
            }
        }
    }

    private func persistProfilesDocument() {
        do {
            try profileStore.save(profilesDocument)
        } catch {
            pushNotice(.error, "Could not save profiles", error.localizedDescription)
        }
    }

    private func matchingProfileID(for modes: [Int: FanControlMode], in profiles: [FanProfile]? = nil) -> String? {
        let list = profiles ?? profilesDocument.profiles
        guard !fans.isEmpty else {
            let allAuto = modes.values.allSatisfy { $0 == .auto }
            return allAuto ? FanProfile.builtInAutoID : nil
        }
        for profile in list {
            let effective = ProfilePortability.effectiveModes(profile: profile, fans: fans, sensors: sensors)
            let matches = fans.allSatisfy { fan in
                (modes[fan.index] ?? .auto) == (effective[fan.index] ?? .auto)
            }
            if matches { return profile.id }
        }
        return nil
    }

    private func pushNotice(_ severity: NoticeSeverity, _ title: String, _ detail: String) {
        notices.append(SafetyNotice(severity: severity, title: title, detail: detail, timestamp: nowProvider()))
        if notices.count > 5 {
            notices.removeFirst(notices.count - 5)
        }
    }
}
