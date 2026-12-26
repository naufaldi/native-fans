import Testing
import Foundation
import Darwin
import os
import HelperProtocol
import SMCKit
import FanTestSupport

private func makeAuditFan(
    index: Int = 0,
    actual: Double = 1200,
    min: Double = 1199,
    max: Double = 7199,
    target: Double = 1199,
    mode: FanHardwareMode = .auto,
    modeKeySpelling: FanModeKeySpelling? = .upperMd,
    targetDataType: String? = "flt "
) -> FanReading {
    FanReading(
        index: index,
        name: "Fan \(index)",
        actualRPM: actual,
        minRPM: min,
        maxRPM: max,
        targetRPM: target,
        mode: mode,
        modeKeySpelling: modeKeySpelling,
        targetDataType: targetDataType
    )
}

private final class RecordingGuardianNotifier: OwnershipNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [GuardianStateSnapshot] = []

    func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws {
        lock.withLock {
            snapshots.append(snapshot)
        }
    }

    var latestSnapshot: GuardianStateSnapshot? {
        lock.withLock { snapshots.last }
    }

    var allSnapshots: [GuardianStateSnapshot] {
        lock.withLock { snapshots }
    }
}

/// Programmable test backend wrapping SimulatedSMC to reproduce:
/// - 4th-read contradictions after 3 consecutive Auto reads
/// - Slow preparation inside setFanMode / setFanTargetRPM (with virtual clock advance & peer-loss hooks)
/// - Repeated transient Auto -> Manual (+100ms) bounces after every accepted Auto write
private final class AuditBackend: FanHardwareBackend, @unchecked Sendable {
    struct TimedWrite: Sendable {
        let instant: ContinuousClock.Instant
        let fanIndex: Int
        let kind: String
    }

    let smc: SimulatedSMC
    let clock: VirtualClock
    private let lock = NSLock()
    private var writes: [TimedWrite] = []
    private var autoReadsSinceLastAutoWrite: Int = 0
    private var autoWriteCount: Int = 0

    /// When set, on the Nth Auto read after the 1st Auto write, mutate hardware mode (e.g. `.manual`, `.systemReserved`)
    /// or spelling before returning the reading.
    var contradictOnAutoReadNumber: Int? = nil
    var contradictionMode: FanHardwareMode? = nil
    var contradictionSpelling: FanModeKeySpelling? = nil
    var ignoreAutoAfterContradiction: Bool = false
    private var contradictionTriggered: Bool = false

    /// Slow preparation hooks executed BEFORE physical submission.
    var manualModePrepDelay: Duration = .zero
    var targetPrepDelay: Duration = .zero
    var onPrepareManualMode: (@Sendable () -> Void)? = nil
    var onPrepareTarget: (@Sendable () -> Void)? = nil
    /// Optional error thrown during manual mode preparation BEFORE `beforeSubmit` is invoked.
    var failBeforeManualSubmitError: (any Error)? = nil

    /// If > 0, for the first `bounceBackCount` accepted Auto writes, schedule a revert to `.manual` after `bounceBackDelay`.
    var bounceBackCount: Int = 0
    var bounceBackDelay: Duration = .milliseconds(100)

    /// If > 0, ignore the first `ignoreAutoWritesCount` Auto writes (hardware stays Manual).
    var ignoreAutoWritesCount: Int = 0

    init(smc: SimulatedSMC, clock: VirtualClock) {
        self.smc = smc
        self.clock = clock
    }

    private func maybeApplyContradiction(to reading: FanReading) -> FanReading {
        let shouldMutate: (FanHardwareMode?, FanModeKeySpelling?)? = lock.withLock {
            guard autoWriteCount >= 1, !contradictionTriggered, reading.mode == .auto else { return nil }
            autoReadsSinceLastAutoWrite += 1
            if let trigger = contradictOnAutoReadNumber, autoReadsSinceLastAutoWrite == trigger {
                contradictionTriggered = true
                if ignoreAutoAfterContradiction {
                    smc.ignoreAutoRestoreHardware = true
                }
                return (contradictionMode, contradictionSpelling)
            }
            return nil
        }
        guard let (newMode, newSpelling) = shouldMutate else { return reading }
        let mutated = FanReading(
            index: reading.index,
            name: reading.name,
            actualRPM: reading.actualRPM,
            minRPM: reading.minRPM,
            maxRPM: reading.maxRPM,
            targetRPM: reading.targetRPM,
            mode: newMode ?? reading.mode,
            modeKeySpelling: newSpelling ?? reading.modeKeySpelling,
            targetDataType: reading.targetDataType,
            controlUnsupportedReason: reading.controlUnsupportedReason,
            timestamp: Date()
        )
        smc.setFanState(index: reading.index, reading: mutated)
        return mutated
    }

    func readFans() throws -> [FanReading] {
        var fans = try smc.readFans()
        if !fans.isEmpty {
            fans[0] = maybeApplyContradiction(to: fans[0])
        }
        return fans
    }

    func readFan(index: Int) throws -> FanReading {
        let reading = try smc.readFan(index: index)
        return index == 0 ? maybeApplyContradiction(to: reading) : reading
    }

    func setFanMode(
        index: Int,
        manual: Bool,
        spelling: FanModeKeySpelling,
        beforeSubmit: () throws -> Void
    ) throws {
        if manual {
            if manualModePrepDelay > .zero {
                clock.advance(by: manualModePrepDelay)
            }
            let (hook, preError) = lock.withLock { (onPrepareManualMode, failBeforeManualSubmitError) }
            hook?()
            if let preError {
                throw preError
            }
            try beforeSubmit()
        }

        let now = clock.now()
        var shouldBounce = false
        var bounceDelay: Duration = .zero
        var shouldIgnoreThisAuto = false

        lock.withLock {
            writes.append(TimedWrite(instant: now, fanIndex: index, kind: manual ? "mode:manual" : "mode:auto"))
            if !manual {
                autoWriteCount += 1
                autoReadsSinceLastAutoWrite = 0
                if autoWriteCount <= ignoreAutoWritesCount {
                    shouldIgnoreThisAuto = true
                } else if autoWriteCount <= bounceBackCount {
                    shouldBounce = true
                    bounceDelay = bounceBackDelay
                }
            }
        }

        if shouldIgnoreThisAuto {
            let prev = smc.ignoreAutoRestoreHardware
            smc.ignoreAutoRestoreHardware = true
            defer { smc.ignoreAutoRestoreHardware = prev }
            try smc.setFanMode(index: index, manual: manual, spelling: spelling, beforeSubmit: {})
        } else {
            try smc.setFanMode(index: index, manual: manual, spelling: spelling, beforeSubmit: {})
        }

        if shouldBounce {
            smc.scheduleTransition(fanIndex: index, after: bounceDelay, mode: .manual)
        }
    }

    func setFanTargetRPM(
        index: Int,
        rpm: Double,
        beforeSubmit: () throws -> Void
    ) throws {
        if targetPrepDelay > .zero {
            clock.advance(by: targetPrepDelay)
        }
        let hook = lock.withLock { onPrepareTarget }
        hook?()
        try beforeSubmit()

        let now = clock.now()
        lock.withLock {
            writes.append(TimedWrite(instant: now, fanIndex: index, kind: "target"))
        }
        try smc.setFanTargetRPM(index: index, rpm: rpm, beforeSubmit: {})
    }

    func getTimedWrites() -> [TimedWrite] {
        lock.withLock { writes }
    }

    func maxWritesInAnyOneSecondWindow(forFan fanIndex: Int) -> Int {
        let fanTimes = lock.withLock { writes.filter { $0.fanIndex == fanIndex }.map(\.instant) }
        var best = 0
        for i in 0..<fanTimes.count {
            let start = fanTimes[i]
            var count = 0
            for j in i..<fanTimes.count {
                if start.duration(to: fanTimes[j]) < .seconds(1) {
                    count += 1
                }
            }
            best = max(best, count)
        }
        return best
    }
}

@Suite("RecoveryAuditRegressionTests")
struct RecoveryAuditRegressionTests {
    @Test("Cancelled takeover leaves a concurrent controller's Manual setting alone", arguments: [false, true])
    func cancelledTakeoverDoesNotRestoreForeignControl(testFan: Bool) async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeAuditFan()], nowProvider: { clock.now() })
        let backend = AuditBackend(smc: smc, clock: clock)
        let connected = OSAllocatedUnfairLock(initialState: true)
        backend.onPrepareManualMode = {
            smc.setFanState(index: 0, reading: makeAuditFan(target: 3350, mode: .manual))
            connected.withLock { $0 = false }
        }
        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend, expectedToken: "tok", ownershipNotifier: notifier,
            nowProvider: { clock.now() }, sleepProvider: { clock.advance(by: $0) },
            peerIsAlive: { connected.withLock { $0 } }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let command: HelperRequest = testFan
            ? .testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8)
            : .setManual(fanIndex: 0, rpm: 2400)
        let response = await session.handle(command, clientID: "c1")
        if case .testFanResult(let outcome) = response {
            #expect(!outcome.autoConfirmed)
            #expect(outcome.finalMode == .manual)
        } else if case .error(let error) = response {
            #expect(error.code == .disconnected)
        } else {
            Issue.record("A cancelled request cannot succeed.")
        }
        _ = await session.shutdown()
        #expect(backend.getTimedWrites().isEmpty)
        #expect(try smc.readFan(index: 0).mode == .manual)
        #expect(await session.currentOwnedFans.isEmpty)
        #expect(notifier.latestSnapshot?.ownedFans.isEmpty != false)
    }

    // MARK: - Ownership preserved through helper's LAST local verification

    @Test("Three Auto reads followed by fourth Manual in Test Fan is caught while owned and recovered to Auto")
    func fourthReadManualContradictionInTestFanIsCaughtAndRecovered() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.contradictOnAutoReadNumber = 4
        backend.contradictionMode = .manual

        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")

        guard case .testFanResult(let outcome) = resp else {
            Issue.record("Expected testFanResult, got \(resp)")
            return
        }

        let kinds = backend.getTimedWrites().map(\.kind)
        #expect(kinds == ["mode:manual", "target", "mode:auto", "mode:auto"], "Expected recovery Auto write after 4th-read Manual contradiction, got \(kinds)")
        #expect(outcome.autoConfirmed == true)
        #expect(outcome.finalMode == .auto)
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)
        #expect(notifier.latestSnapshot?.ownedFans.isEmpty == true)
    }

    @Test("Fourth-read Manual contradiction that cannot recover preserves ownership and guardian mask through shutdown")
    func fourthReadManualContradictionUnrecoverablePreservesGuardianMask() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.contradictOnAutoReadNumber = 4
        backend.contradictionMode = .manual
        backend.ignoreAutoAfterContradiction = true

        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")

        guard case .testFanResult(let outcome) = resp else {
            Issue.record("Expected testFanResult, got \(resp)")
            return
        }

        let autoWrites = backend.getTimedWrites().filter { $0.kind == "mode:auto" }
        #expect(outcome.autoConfirmed == false)
        #expect(outcome.finalMode == .manual)
        #expect(autoWrites.count == 4, "Expected bounded 4 total Auto attempts, got \(autoWrites.count)")
        #expect(await session.currentOwnedFans == [0], "Must retain ownership when unresolved")
        #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd], "Guardian mask must remain set when unresolved")

        // Subsequent shutdown must NOT clear the guardian mask when recovery still fails
        let shutdownOutcome = await session.shutdown()
        #expect(shutdownOutcome.allConfirmedAuto == false)
        #expect(shutdownOutcome.unverifiedFans == [0])
        #expect(await session.currentOwnedFans == [0])
        #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd])
    }

    @Test("Fourth-read systemReserved or changed spelling issues zero extra writes and preserves ownership")
    func fourthReadReservedOrChangedSpellingIssuesZeroWritesAndPreservesOwnership() async throws {
        // Case 1: systemReserved (mode 3)
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
                nowProvider: { clock.now() }
            )
            let backend = AuditBackend(smc: smc, clock: clock)
            backend.contradictOnAutoReadNumber = 4
            backend.contradictionMode = .systemReserved

            let notifier = RecordingGuardianNotifier()
            let session = HelperSession(
                backend: backend,
                expectedToken: "tok",
                ownershipNotifier: notifier,
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
            guard case .testFanResult(let outcome) = resp else {
                Issue.record("Expected testFanResult, got \(resp)")
                return
            }
            #expect(outcome.autoConfirmed == false)
            #expect(outcome.finalMode == .systemReserved)
            #expect(backend.getTimedWrites().map(\.kind) == ["mode:manual", "target", "mode:auto"])
            #expect(await session.currentOwnedFans == [0])
            #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd])
        }

        // Case 2: changed mode key spelling
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto, modeKeySpelling: .upperMd)],
                nowProvider: { clock.now() }
            )
            let backend = AuditBackend(smc: smc, clock: clock)
            backend.contradictOnAutoReadNumber = 4
            backend.contradictionSpelling = .lowerMd

            let notifier = RecordingGuardianNotifier()
            let session = HelperSession(
                backend: backend,
                expectedToken: "tok",
                ownershipNotifier: notifier,
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
            guard case .testFanResult(let outcome) = resp else {
                Issue.record("Expected testFanResult, got \(resp)")
                return
            }
            #expect(outcome.autoConfirmed == false)
            #expect(backend.getTimedWrites().map(\.kind) == ["mode:manual", "target", "mode:auto"])
            #expect(await session.currentOwnedFans == [0])
            #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd])
        }
    }

    // MARK: - Synchronous last-submission check before physical manual/target writes

    @Test("Slow target preparation of 8.1s for an 8s Test Fan prevents late target write and restores Auto")
    func slowTargetPreparationPastDeadlinePreventsLateTargetWrite() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.requireManualModeForTargetWrite = true
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.targetPrepDelay = .milliseconds(8100)

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")

        guard case .testFanResult(let outcome) = resp else {
            Issue.record("Expected testFanResult, got \(resp)")
            return
        }

        let kinds = backend.getTimedWrites().map(\.kind)
        #expect(kinds == ["mode:manual", "mode:auto"], "Must NOT submit target write after 8.1s prep past 8s deadline, got \(kinds)")
        #expect(outcome.autoConfirmed == true)
        #expect(outcome.finalMode == .auto)
        #expect(outcome.errorMessage != nil)
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(start.duration(to: clock.now()) < .seconds(14))
    }

    @Test("Slow mode preparation of 8.1s for an 8s Test Fan prevents late manual write")
    func slowModePreparationPastDeadlinePreventsLateManualWrite() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.manualModePrepDelay = .milliseconds(8100)

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")

        guard case .testFanResult(let outcome) = resp else {
            Issue.record("Expected testFanResult, got \(resp)")
            return
        }

        let kinds = backend.getTimedWrites().map(\.kind)
        #expect(kinds.isEmpty, "Must NOT submit manual write after 8.1s prep past 8s deadline, got \(kinds)")
        #expect(outcome.autoConfirmed == true)
        #expect(outcome.finalMode == .auto)
        #expect(outcome.errorMessage != nil)
        #expect(await session.currentOwnedFans.isEmpty)
    }

    @Test("Peer loss during target preparation aborts before submission and restores Auto")
    func peerLossDuringTargetPreparationAbortsBeforeSubmission() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let peerAlive = OSAllocatedUnfairLock(initialState: true)
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.onPrepareTarget = {
            peerAlive.withLock { $0 = false }
        }

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) },
            peerIsAlive: { peerAlive.withLock { $0 } }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")

        if case .error = resp {
            // Expected error
        } else {
            Issue.record("Expected error when peer disconnects during target preparation, got \(resp)")
        }

        let kinds = backend.getTimedWrites().map(\.kind)
        #expect(kinds == ["mode:manual", "mode:auto"], "Must NOT submit target write after peer loss during prep, got \(kinds)")
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)
    }

    // MARK: - Per-fan Auto attempt cap consumed once on every actual Auto attempt

    @Test("Repeated transient Auto -> Manual (+100ms) in HelperSession caps at 4 Auto attempts within client deadline")
    func repeatedTransientAutoRevertCapsAtFourInHelper() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.bounceBackCount = 100
        backend.bounceBackDelay = .milliseconds(100)

        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")

        guard case .testFanResult(let outcome) = resp else {
            Issue.record("Expected testFanResult, got \(resp)")
            return
        }

        let autoWrites = backend.getTimedWrites().filter { $0.kind == "mode:auto" }
        let elapsed = start.duration(to: clock.now())
        #expect(autoWrites.count == 4, "Expected exactly 4 Auto attempts in helper, got \(autoWrites.count) (elapsed \(elapsed))")
        #expect(outcome.autoConfirmed == false)
        #expect(outcome.finalMode == .manual)
        #expect(elapsed < .seconds(14), "Must finish within 14s Test Fan client deadline, elapsed \(elapsed)")
        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
        #expect(await session.currentOwnedFans == [0])
        #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd])
    }

    @Test("Repeated transient Auto -> Manual (+100ms) in GuardianRecovery caps at 4 Auto attempts")
    func repeatedTransientAutoRevertCapsAtFourInGuardian() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 2400, target: 2400, mode: .manual)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.bounceBackCount = 100
        backend.bounceBackDelay = .milliseconds(100)

        let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
            ownedFans: [0: .upperMd],
            recentWriteCounts: [0: 1]
        ))

        let outcome = await GuardianRecovery.recover(
            frame: frame,
            backend: backend,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        let autoWrites = backend.getTimedWrites().filter { $0.kind == "mode:auto" }
        let elapsed = start.duration(to: clock.now())
        #expect(autoWrites.count == 4, "Expected exactly 4 Auto attempts in guardian, got \(autoWrites.count) (elapsed \(elapsed))")
        #expect(outcome.allConfirmedAuto == false)
        #expect(outcome.unverifiedFans == [0])
        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
        #expect(elapsed < .seconds(4))
    }

    @Test("Fourth (final) allowed Auto attempt succeeds without early exit in both Helper and Guardian")
    func fourthAllowedAutoAttemptSucceedsInHelperAndGuardian() async throws {
        // Helper: 3 transient bounces, 4th stays Auto
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
                nowProvider: { clock.now() }
            )
            let backend = AuditBackend(smc: smc, clock: clock)
            backend.bounceBackCount = 3
            backend.bounceBackDelay = .milliseconds(100)

            let session = HelperSession(
                backend: backend,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
            let rel = await session.handle(.releaseAll, clientID: "c1")
            guard case .releaseResult(let outcome) = rel else {
                Issue.record("Expected releaseResult, got \(rel)")
                return
            }
            let autoWrites = backend.getTimedWrites().filter { $0.kind == "mode:auto" }
            #expect(autoWrites.count == 4)
            #expect(outcome.allConfirmedAuto == true)
            #expect(outcome.releasedFans == [0])
            #expect(await session.currentOwnedFans.isEmpty)
        }

        // Guardian: 3 ignored Auto writes, 4th succeeds
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeAuditFan(index: 0, actual: 2400, target: 2400, mode: .manual)],
                nowProvider: { clock.now() }
            )
            let backend = AuditBackend(smc: smc, clock: clock)
            backend.ignoreAutoWritesCount = 3

            let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
                ownedFans: [0: .upperMd],
                recentWriteCounts: [0: 0]
            ))
            let outcome = await GuardianRecovery.recover(
                frame: frame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            let autoWrites = backend.getTimedWrites().filter { $0.kind == "mode:auto" }
            #expect(autoWrites.count == 4)
            #expect(outcome.allConfirmedAuto == true)
            #expect(outcome.restoredFans == [0])
        }
    }

    @Test("Coalesced concurrent shutdown during failing restore does not clear pending guardian mask")
    func coalescedConcurrentShutdownPreservesPendingGuardianMask() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.ignoreAutoWritesCount = 10 // All Auto attempts ignored so recovery fails unverified

        let notifier = RecordingGuardianNotifier()
        let enteredRestoreSleep = OSAllocatedUnfairLock(initialState: false)
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                enteredRestoreSleep.withLock { $0 = true }
                await Task.yield()
                clock.advance(by: dur)
            }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        enteredRestoreSleep.withLock { $0 = false }

        let releaseTask = Task {
            await session.handle(.releaseAll, clientID: "c1")
        }
        while !enteredRestoreSleep.withLock({ $0 }) {
            await Task.yield()
        }
        // Coalesce concurrent shutdown() while releaseAll is actively restoring fan 0
        let shutdownOutcome = await session.shutdown()
        let releaseResp = await releaseTask.value

        #expect(shutdownOutcome.allConfirmedAuto == false)
        #expect(shutdownOutcome.unverifiedFans == [0])
        if case .releaseResult(let relOutcome) = releaseResp {
            #expect(relOutcome.allConfirmedAuto == false)
            #expect(relOutcome.unverifiedFans == [0])
        } else {
            Issue.record("Expected releaseResult, got \(releaseResp)")
        }
        #expect(await session.currentOwnedFans == [0])
        #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd], "Coalesced shutdown must never clear pending guardian mask")
    }

    @Test("Regular setAuto catches fourth-read Manual contradiction while owned and recovers")
    func regularSetAutoCatchesFourthReadManualContradiction() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.contradictOnAutoReadNumber = 4
        backend.contradictionMode = .manual

        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        let resp = await session.handle(.setAuto(fanIndex: 0), clientID: "c1")

        guard case .ok(let fans, _) = resp else {
            Issue.record("Expected setAuto to catch 4th-read Manual and recover to Auto, got \(resp)")
            return
        }
        #expect(fans?.first?.mode == .auto)
        #expect(backend.getTimedWrites().map(\.kind) == ["mode:manual", "target", "mode:auto", "mode:auto"])
        #expect(await session.currentOwnedFans.isEmpty)
        #expect(notifier.latestSnapshot?.ownedFans.isEmpty == true)
    }

    @Test("Peer loss during manual mode preparation aborts before submission with zero writes")
    func peerLossDuringModePreparationAbortsWithZeroWrites() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let peerAlive = OSAllocatedUnfairLock(initialState: true)
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.onPrepareManualMode = {
            peerAlive.withLock { $0 = false }
        }

        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) },
            peerIsAlive: { peerAlive.withLock { $0 } }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")

        if case .error(let err) = resp {
            #expect(err.code == .disconnected)
        } else {
            Issue.record("Expected disconnected error on peer loss during mode prep, got \(resp)")
        }
        #expect(backend.getTimedWrites().isEmpty)
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)
        #expect(notifier.allSnapshots.isEmpty)
        #expect(notifier.latestSnapshot?.ownedFans.isEmpty != false)
    }

    // MARK: - No provisional claim while preparing, pre-callback failure, blocking handoff & dead guardian

    @Test("No provisional guardian ownership is published while backend prepares manual mode", arguments: [false, true])
    func noProvisionalGuardianClaimWhilePreparing(testFan: Bool) async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeAuditFan()], nowProvider: { clock.now() })
        let backend = AuditBackend(smc: smc, clock: clock)
        let notifier = RecordingGuardianNotifier()
        let sawEmptyGuardianDuringPrep = OSAllocatedUnfairLock(initialState: false)
        backend.onPrepareManualMode = {
            let empty = notifier.allSnapshots.isEmpty
            sawEmptyGuardianDuringPrep.withLock { $0 = empty }
        }

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { clock.advance(by: $0) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let request: HelperRequest = testFan
            ? .testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8)
            : .setManual(fanIndex: 0, rpm: 2400)
        _ = await session.handle(request, clientID: "c1")

        #expect(sawEmptyGuardianDuringPrep.withLock { $0 } == true)
        #expect(notifier.allSnapshots.contains { $0.ownedFans == [0: .upperMd] })
    }

    @Test("Pre-callback backend failure (discovery or newly detected foreign Manual) issues zero writes and leaves foreign Manual untouched", arguments: [false, true])
    func preCallbackBackendFailureDoesNotClaimOwnershipOrRestoreForeignControl(testFan: Bool) async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeAuditFan()], nowProvider: { clock.now() })
        let backend = AuditBackend(smc: smc, clock: clock)
        backend.onPrepareManualMode = {
            smc.setFanState(index: 0, reading: makeAuditFan(target: 3500, mode: .manual))
        }
        backend.failBeforeManualSubmitError = HelperError(.foreignManualMode, "Fan 0 is already in manual mode.")

        let notifier = RecordingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { clock.advance(by: $0) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let request: HelperRequest = testFan
            ? .testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8)
            : .setManual(fanIndex: 0, rpm: 2400)
        let response = await session.handle(request, clientID: "c1")

        if testFan {
            guard case .testFanResult(let outcome) = response else {
                Issue.record("Expected testFanResult, got \(response)")
                return
            }
            #expect(!outcome.autoConfirmed)
            #expect(outcome.finalMode == .manual)
            #expect(outcome.errorMessage != nil)
        } else {
            guard case .error(let err) = response else {
                Issue.record("Expected error, got \(response)")
                return
            }
            #expect(err.code == .foreignManualMode)
        }

        _ = await session.shutdown()
        #expect(backend.getTimedWrites().isEmpty)
        #expect(try smc.readFan(index: 0).mode == .manual)
        #expect(await session.currentOwnedFans.isEmpty)
        #expect(notifier.allSnapshots.isEmpty)
    }

    @Test("Disconnect or deadline expiry during blocking guardian handoff clears tentative guardian state synchronously with zero writes", arguments: [false, true])
    func postGuardianHandoffAbortClearsTentativeGuardianSynchronously(testFan: Bool) async throws {
        final class HookedGuardianNotifier: OwnershipNotifier, @unchecked Sendable {
            private let lock = NSLock()
            private var snapshots: [GuardianStateSnapshot] = []
            private let onFirstSnapshot: @Sendable () -> Void

            init(onFirstSnapshot: @escaping @Sendable () -> Void) {
                self.onFirstSnapshot = onFirstSnapshot
            }

            func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws {
                let isFirst = lock.withLock {
                    snapshots.append(snapshot)
                    return snapshots.count == 1
                }
                if isFirst {
                    onFirstSnapshot()
                }
            }

            var allSnapshots: [GuardianStateSnapshot] {
                lock.withLock { snapshots }
            }
        }

        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeAuditFan()], nowProvider: { clock.now() })
        let backend = AuditBackend(smc: smc, clock: clock)
        let connected = OSAllocatedUnfairLock(initialState: true)
        let notifier = HookedGuardianNotifier {
            smc.setFanState(index: 0, reading: makeAuditFan(target: 3400, mode: .manual))
            if testFan {
                clock.advance(by: .milliseconds(8100))
            } else {
                connected.withLock { $0 = false }
            }
        }

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { clock.advance(by: $0) },
            peerIsAlive: { connected.withLock { $0 } }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let request: HelperRequest = testFan
            ? .testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8)
            : .setManual(fanIndex: 0, rpm: 2400)
        let response = await session.handle(request, clientID: "c1")

        if testFan {
            guard case .testFanResult(let outcome) = response else {
                Issue.record("Expected testFanResult, got \(response)")
                return
            }
            #expect(!outcome.autoConfirmed)
            #expect(outcome.finalMode == .manual)
            #expect(outcome.errorMessage != nil)
        } else {
            guard case .error(let err) = response else {
                Issue.record("Expected error, got \(response)")
                return
            }
            #expect(err.code == .disconnected)
        }

        #expect(notifier.allSnapshots.count == 2)
        #expect(notifier.allSnapshots.first?.ownedFans == [0: .upperMd])
        #expect(notifier.allSnapshots.last?.ownedFans.isEmpty == true)
        #expect(notifier.allSnapshots.last?.recentWriteCounts.isEmpty == true)
        _ = await session.shutdown()
        #expect(backend.getTimedWrites().isEmpty)
        #expect(try smc.readFan(index: 0).mode == .manual)
        #expect(await session.currentOwnedFans.isEmpty)
    }

    @Test("Dead guardian fails closed before any Manual write and keeps prior legitimately owned fans protected")
    func deadGuardianFailsClosedAndProtectsPriorOwnedFans() async throws {
        final class ToggleFailingGuardianNotifier: OwnershipNotifier, @unchecked Sendable {
            private let lock = NSLock()
            private var shouldFail = false
            private var snapshots: [GuardianStateSnapshot] = []

            func setShouldFail(_ fail: Bool) {
                lock.withLock { shouldFail = fail }
            }

            func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws {
                try lock.withLock {
                    if shouldFail {
                        throw HelperError(.hardwareWriteFailed, "Simulated dead guardian pipe.")
                    }
                    snapshots.append(snapshot)
                }
            }

            var latestSnapshot: GuardianStateSnapshot? {
                lock.withLock { snapshots.last }
            }
        }

        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [
                makeAuditFan(index: 0, actual: 1200, target: 1200, mode: .auto),
                makeAuditFan(index: 1, actual: 1200, target: 1200, mode: .auto)
            ],
            nowProvider: { clock.now() }
        )
        let backend = AuditBackend(smc: smc, clock: clock)
        let notifier = ToggleFailingGuardianNotifier()
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { clock.advance(by: $0) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        // Legitimately take over fan 0 while guardian is alive
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1") {
            // Expected
        } else {
            Issue.record("Expected initial setManual on fan 0 to succeed")
        }
        #expect(await session.currentOwnedFans == [0])

        // Guardian dies; attempt to take over fan 1 while a foreign controller puts fan 1 in Manual
        notifier.setShouldFail(true)
        backend.onPrepareManualMode = {
            smc.setFanState(index: 1, reading: makeAuditFan(index: 1, target: 3600, mode: .manual))
        }
        let resp = await session.handle(.setManual(fanIndex: 1, rpm: 2400), clientID: "c1")
        guard case .error(let err) = resp else {
            Issue.record("Expected error when guardian is dead, got \(resp)")
            return
        }
        #expect(err.code == .hardwareWriteFailed)
        #expect(backend.getTimedWrites().filter { $0.fanIndex == 1 }.isEmpty)
        #expect(try smc.readFan(index: 1).mode == .manual)
        #expect(await session.currentOwnedFans == [0])
        #expect(notifier.latestSnapshot?.ownedFans == [0: .upperMd])

        // Shutdown still restores legitimately owned fan 0 and leaves foreign fan 1 untouched
        let shutdownOutcome = await session.shutdown()
        #expect(shutdownOutcome.releasedFans == [0])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(try smc.readFan(index: 1).mode == .manual)
        #expect(backend.getTimedWrites().filter { $0.fanIndex == 1 }.isEmpty)
    }
}
