import Testing
import Foundation
import Darwin
import os
import HelperProtocol
import SMCKit
import FanTestSupport

private func makeGuardianTestFan(
    index: Int = 0,
    actual: Double = 1200,
    min: Double = 1199,
    max: Double = 7199,
    target: Double = 1199,
    mode: FanHardwareMode = .auto,
    modeKeySpelling: FanModeKeySpelling? = .upperMd
) -> FanReading {
    FanReading(
        index: index,
        name: "Fan \(index)",
        actualRPM: actual,
        minRPM: min,
        maxRPM: max,
        targetRPM: target,
        mode: mode,
        modeKeySpelling: modeKeySpelling
    )
}

/// Wraps SimulatedSMC to timestamp every physical write on a shared VirtualClock across
/// both HelperSession and GuardianRecovery, plus optional hooks to simulate mid-write crashes.
private final class TimestampedBackend: FanHardwareBackend, @unchecked Sendable {
    struct TimedWrite: Sendable {
        let instant: ContinuousClock.Instant
        let fanIndex: Int
        let kind: String
        let modeKey: String?
    }

    let smc: SimulatedSMC
    let clock: VirtualClock
    private let lock = NSLock()
    private var writes: [TimedWrite] = []
    var manualModePreparation: Duration = .zero
    var onBeforeAutoWrite: (@Sendable (Int) -> Void)?
    var onAfterAutoWrite: (@Sendable (Int) -> Void)?

    init(smc: SimulatedSMC, clock: VirtualClock) {
        self.smc = smc
        self.clock = clock
    }

    func readFans() throws -> [FanReading] {
        try smc.readFans()
    }

    func readFan(index: Int) throws -> FanReading {
        try smc.readFan(index: index)
    }

    func setFanMode(
        index: Int,
        manual: Bool,
        spelling: FanModeKeySpelling,
        beforeSubmit: () throws -> Void
    ) throws {
        if manual {
            clock.advance(by: manualModePreparation)
            try beforeSubmit()
        } else {
            let hook = lock.withLock { onBeforeAutoWrite }
            hook?(index)
        }
        let now = clock.now()
        lock.withLock {
            writes.append(TimedWrite(
                instant: now,
                fanIndex: index,
                kind: manual ? "mode:manual" : "mode:auto",
                modeKey: spelling.key(forFanIndex: index)
            ))
        }
        try smc.setFanMode(index: index, manual: manual, spelling: spelling, beforeSubmit: {})
        if !manual {
            let hook = lock.withLock { onAfterAutoWrite }
            hook?(index)
        }
    }

    func setFanTargetRPM(
        index: Int,
        rpm: Double,
        beforeSubmit: () throws -> Void
    ) throws {
        try beforeSubmit()
        let now = clock.now()
        lock.withLock {
            writes.append(TimedWrite(
                instant: now,
                fanIndex: index,
                kind: "target",
                modeKey: "F\(index)Tg"
            ))
        }
        try smc.setFanTargetRPM(index: index, rpm: rpm, beforeSubmit: {})
    }

    func getTimedWrites() -> [TimedWrite] {
        lock.withLock { writes }
    }

    /// Returns the maximum number of physical writes to `fanIndex` inside any half-open 1-second window `[t, t+1s)`.
    func maxWritesInAnyOneSecondWindow(forFan fanIndex: Int) -> Int {
        let fanTimes = lock.withLock { writes.filter { $0.fanIndex == fanIndex }.map(\.instant) }
        var best = 0
        for i in 0..<fanTimes.count {
            let windowStart = fanTimes[i]
            var count = 0
            for j in i..<fanTimes.count {
                if windowStart.duration(to: fanTimes[j]) < .seconds(1) {
                    count += 1
                }
            }
            best = max(best, count)
        }
        return best
    }
}

private func makePipePair() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    guard Darwin.pipe(&fds) == 0 else {
        throw HelperError(.hardwareWriteFailed, "pipe() failed with errno \(errno)")
    }
    return (fds[0], fds[1])
}

@Suite("GuardianHandoffTests")
struct GuardianHandoffTests {
    @Test("Codec round-trips ownership, lowercase spelling, and per-fan counts; rejects bad magic, invalid masks, and incomplete frames")
    func codecAndIncompleteFrameBehavior() throws {
        // 1. Round-trip valid snapshot
        let snapshot = GuardianStateSnapshot(
            ownedFans: [0: .upperMd, 1: .lowerMd, 3: .lowerMd],
            recentWriteCounts: [0: 5, 1: 2, 3: 4]
        )
        let frame = GuardianStateFrame(snapshot: snapshot)
        let encoded = frame.encodeLittleEndian()
        #expect(encoded.count == GuardianStateFrame.byteCount)
        #expect(GuardianStateFrame.byteCount == 30)

        let decoded = GuardianStateFrame.decodeLittleEndian(encoded)
        #expect(decoded == frame)
        #expect(decoded?.snapshot == snapshot)

        // 2. Reject wrong length, bad magic, out-of-range ownedMask, lowerMdMask outside ownedMask
        #expect(GuardianStateFrame.decodeLittleEndian(Array(encoded.dropLast())) == nil)
        var badMagic = encoded
        badMagic[0] ^= 0xFF
        #expect(GuardianStateFrame.decodeLittleEndian(badMagic) == nil)

        var outOfRangeOwned = encoded
        outOfRangeOwned[11] = 0x80 // high bit beyond maxSupportedFans (10)
        #expect(GuardianStateFrame.decodeLittleEndian(outOfRangeOwned) == nil)

        var strayLower = encoded
        strayLower[12] |= 0x04 // fan 2 lowercase bit set while fan 2 not owned
        #expect(GuardianStateFrame.decodeLittleEndian(strayLower) == nil)

        // 3. Pipe stream: valid frame followed by incomplete trailing bytes keeps last valid complete snapshot
        do {
            let (readFD, writeFD) = try makePipePair()
            defer { Darwin.close(readFD) }
            #expect(GuardianPipeIO.writeFrame(frame, to: writeFD) == true)
            let partial = Array(encoded.prefix(12))
            _ = partial.withUnsafeBytes { ptr in
                Darwin.write(writeFD, ptr.baseAddress, ptr.count)
            }
            Darwin.close(writeFD)

            let lastValid = GuardianPipeIO.readLastValidFrame(from: readFD)
            #expect(lastValid == frame)
        }

        // 4. Pipe stream: valid frame followed by corrupt-magic full-length frame fails closed keeping last valid
        do {
            let (readFD, writeFD) = try makePipePair()
            defer { Darwin.close(readFD) }
            #expect(GuardianPipeIO.writeFrame(frame, to: writeFD) == true)
            _ = badMagic.withUnsafeBytes { ptr in
                Darwin.write(writeFD, ptr.baseAddress, ptr.count)
            }
            Darwin.close(writeFD)

            let lastValid = GuardianPipeIO.readLastValidFrame(from: readFD)
            #expect(lastValid == frame)
        }

        // 5. Empty pipe EOF yields empty frame
        do {
            let (readFD, writeFD) = try makePipePair()
            defer { Darwin.close(readFD) }
            Darwin.close(writeFD)
            #expect(GuardianPipeIO.readLastValidFrame(from: readFD) == .empty)
        }
    }

    @Test("After four manual writes and a failed Auto, the guardian delays the sixth write")
    func fourManualPlusFailedFifthAutoThenCrash() async throws {
        try await checkFifthWriteHandoff(delayed: false)
    }

    @Test("Slow submission cannot consume the rollback observation window or permit a late RPM target")
    func delayedModeSubmissionAndVisibility() async throws {
        // Exercise both an ambiguous failure and a delayed success. Each must stay
        // guarded even when preparation + propagation exceeds the settling window.
        for (preparation, visibility, throwsOnWrite, expectedWrites) in [
            (300, 1800, true, ["mode:manual", "mode:auto"]),
            (300, 1800, false, ["mode:manual", "mode:auto"]),
            // 8.1s preparation exceeds the 8s Test Fan deadline: beforeSubmit blocks the late manual submission.
            (8100, 0, false, []),
        ] {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan()], nowProvider: { clock.now() })
            smc.requireManualModeForTargetWrite = true
            smc.manualTakeoverDelay = .milliseconds(visibility)
            smc.ambiguousFailNextModeWrite = throwsOnWrite
            let backend = TimestampedBackend(smc: smc, clock: clock)
            backend.manualModePreparation = .milliseconds(preparation)
            let session = HelperSession(
                backend: backend, expectedToken: "tok",
                nowProvider: { clock.now() }, sleepProvider: { clock.advance(by: $0) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "client")
            let request: HelperRequest = throwsOnWrite
                ? .setManual(fanIndex: 0, rpm: 2000)
                : .testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8)
            let response = await session.handle(request, clientID: "client")
            switch response {
            case .error(let error) where throwsOnWrite:
                #expect(error.code == .hardwareWriteFailed)
            case .testFanResult(let result) where !throwsOnWrite:
                #expect(result.autoConfirmed && result.errorMessage != nil)
            default:
                Issue.record("Unexpected result from delayed takeover: \(response)")
            }
            #expect(backend.getTimedWrites().map(\.kind) == expectedWrites)
            #expect(await session.currentOwnedFans.isEmpty)
            clock.advance(by: .seconds(5))
            #expect(try smc.readFan(index: 0).mode == .auto)
        }
    }

    @Test("SMC preparation before a submission cannot expire that write early during recovery")
    func delayedSubmissionAcrossCrash() async throws {
        try await checkFifthWriteHandoff(delayed: true)
    }

    private func checkFifthWriteHandoff(delayed: Bool) async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .auto)])
        let backend = TimestampedBackend(smc: smc, clock: clock)
        let (readFD, writeFD) = try makePipePair()
        defer { Darwin.close(readFD) }
        let notifier = PipeGuardianNotifier(writeFD: writeFD)

        // Close the pipe and freeze the helper clock on the fifth write. Only recovery can advance time afterwards.
        let crashedFlag = OSAllocatedUnfairLock(initialState: false)
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                if crashedFlag.withLock({ $0 }) { return }
                clock.advance(by: dur)
            }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        // Mode discovery can delay submission after the helper reserves the slot.
        backend.manualModePreparation = delayed ? .milliseconds(20) : .zero
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        #expect(backend.getTimedWrites().count == 4)

        // At 1,001 ms the four attempts submitted at 20 ms are still in the window.
        let crash: @Sendable (Int) -> Void = { _ in
            crashedFlag.withLock { $0 = true }
            notifier.close(confirmedAllAuto: false)
            // The crashed session cannot issue retries while the guardian takes over.
            smc.failReadFanIndices = [0]
        }
        if delayed {
            #expect(backend.getTimedWrites().allSatisfy { start.duration(to: $0.instant) == .milliseconds(20) })
            clock.advance(by: .milliseconds(981))
            smc.failNextAutoRestore = true
            backend.onBeforeAutoWrite = crash
        } else {
            smc.ignoreAutoRestoreHardware = true
            backend.onAfterAutoWrite = crash
        }

        _ = await session.releaseOwnedFans()
        try #require(crashedFlag.withLock { $0 })
        smc.failReadFanIndices = []

        #expect(backend.getTimedWrites().count == 5)
        #expect(try smc.readFan(index: 0).mode == .manual)

        // The guardian receives the pre-submission reservation, even if the write threw.
        if delayed {
            #expect(start.duration(to: clock.now()) == .milliseconds(1001))
        }
        backend.onBeforeAutoWrite = nil
        backend.onAfterAutoWrite = nil
        let lastFrame = GuardianPipeIO.readLastValidFrame(from: readFD)
        #expect(lastFrame.snapshot.ownedFans == [0: .upperMd])
        #expect(lastFrame.snapshot.recentWriteCounts[0] == 5)

        smc.ignoreAutoRestoreHardware = false
        let outcome = await GuardianRecovery.recover(
            frame: lastFrame,
            backend: backend,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                // Before the 1s window expires, combined writes must NEVER exceed 5!
                if start.duration(to: clock.now()) < .seconds(1) {
                    #expect(backend.getTimedWrites().count <= HelperProtocolConstants.maxWritesPerSecondPerFan)
                }
                clock.advance(by: dur)
            }
        )

        #expect(outcome.allConfirmedAuto == true)
        #expect(outcome.restoredFans == [0])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(backend.getTimedWrites().count == 6)
        #expect(start.duration(to: clock.now()) >= .seconds(1))
        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
    }

    @Test("The guardian handles both possible outcomes of a crash during the first Auto attempt")
    func crashMidUncertainFirstAuto() async throws {
        // Case A: Crash occurs mid-Auto write and hardware stayed in manual -> guardian sees count=5, waits 1s, restores Auto
        do {
            let clock = VirtualClock()
            let start = clock.now()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .auto)])
            let backend = TimestampedBackend(smc: smc, clock: clock)
            let (readFD, writeFD) = try makePipePair()
            defer { Darwin.close(readFD) }
            let notifier = PipeGuardianNotifier(writeFD: writeFD)

            let crashed = OSAllocatedUnfairLock(initialState: false)
            let session = HelperSession(
                backend: backend,
                expectedToken: "tok",
                ownershipNotifier: notifier,
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    if crashed.withLock({ $0 }) { return }
                    clock.advance(by: dur)
                }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")

            // Crash right as the 5th Auto write begins (hardware throws / stays manual)
            smc.failNextAutoRestore = true
            backend.onBeforeAutoWrite = { _ in
                crashed.withLock { $0 = true }
                notifier.close(confirmedAllAuto: false)
            }

            _ = await session.releaseOwnedFans()
            try #require(crashed.withLock { $0 })

            backend.onBeforeAutoWrite = nil
            let lastFrame = GuardianPipeIO.readLastValidFrame(from: readFD)
            #expect(lastFrame.snapshot.ownedFans == [0: .upperMd])
            #expect(lastFrame.snapshot.recentWriteCounts[0] == 5)

            let outcome = await GuardianRecovery.recover(
                frame: lastFrame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            #expect(outcome.allConfirmedAuto == true)
            #expect(try smc.readFan(index: 0).mode == .auto)
            #expect(start.duration(to: clock.now()) >= .seconds(1))
            #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
        }

        // Case B: Crash occurs mid-Auto write after hardware actually flipped to Auto -> guardian verifies Auto with 0 extra writes
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .auto)])
            let backend = TimestampedBackend(smc: smc, clock: clock)
            let (readFD, writeFD) = try makePipePair()
            defer { Darwin.close(readFD) }
            let notifier = PipeGuardianNotifier(writeFD: writeFD)

            let session = HelperSession(
                backend: backend,
                expectedToken: "tok",
                ownershipNotifier: notifier,
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")

            // Pipe closes right when Auto write executes (before session can clear ownership after readback)
            backend.onAfterAutoWrite = { _ in
                notifier.close(confirmedAllAuto: false)
            }
            _ = await session.releaseOwnedFans()
            backend.onAfterAutoWrite = nil

            let writesBeforeGuardian = backend.getTimedWrites().count
            #expect(writesBeforeGuardian == 5)

            let lastFrame = GuardianPipeIO.readLastValidFrame(from: readFD)
            #expect(lastFrame.snapshot.ownedFans == [0: .upperMd])
            #expect(lastFrame.snapshot.recentWriteCounts[0] == 5)

            let outcome = await GuardianRecovery.recover(
                frame: lastFrame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            #expect(outcome.allConfirmedAuto == true)
            #expect(outcome.restoredFans == [0])
            #expect(backend.getTimedWrites().count == writesBeforeGuardian) // 0 extra writes
        }
    }

    @Test("The guardian immediately spends the reserved Auto slot and delays the retry")
    func reservedFirstAutoImmediateAndRetryGated() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .auto)])
        let backend = TimestampedBackend(smc: smc, clock: clock)
        let (readFD, writeFD) = try makePipePair()
        defer { Darwin.close(readFD) }
        let notifier = PipeGuardianNotifier(writeFD: writeFD)

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        #expect(backend.getTimedWrites().count == 4)

        // Session crashes before attempting Auto -> reserved 5th slot remains!
        notifier.close(confirmedAllAuto: false)

        let lastFrame = GuardianPipeIO.readLastValidFrame(from: readFD)
        #expect(lastFrame.snapshot.ownedFans == [0: .upperMd])
        #expect(lastFrame.snapshot.recentWriteCounts[0] == 4)

        // Firmware ignores the immediate first Auto; then succeeds after guardian waits for budget reset.
        smc.ignoreAutoRestoreHardware = true
        let firstAutoWasImmediate = OSAllocatedUnfairLock(initialState: false)
        let outcome = await GuardianRecovery.recover(
            frame: lastFrame,
            backend: backend,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                // At the moment guardian first sleeps, the 5th write must ALREADY have happened immediately at t=0!
                firstAutoWasImmediate.withLock { flag in
                    if !flag {
                        flag = (backend.getTimedWrites().count == 5 && start.duration(to: clock.now()) == .zero)
                    }
                }
                #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
                clock.advance(by: dur)
                smc.ignoreAutoRestoreHardware = false
            }
        )

        #expect(firstAutoWasImmediate.withLock { $0 } == true)
        #expect(outcome.allConfirmedAuto == true)
        #expect(outcome.restoredFans == [0])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(backend.getTimedWrites().count == 6)
        #expect(start.duration(to: clock.now()) >= .seconds(1))
        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
    }

    @Test("An exhausted fan does not delay Auto for another fan with a lowercase mode key")
    func differentFanBudgetsAndLowercaseSpelling() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(fans: [
            makeGuardianTestFan(index: 0, mode: .auto, modeKeySpelling: .upperMd),
            makeGuardianTestFan(index: 1, mode: .auto, modeKeySpelling: .lowerMd),
        ])
        let backend = TimestampedBackend(smc: smc, clock: clock)
        let (readFD, writeFD) = try makePipePair()
        defer { Darwin.close(readFD) }
        let notifier = PipeGuardianNotifier(writeFD: writeFD)

        let crashed = OSAllocatedUnfairLock(initialState: false)
        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                if crashed.withLock({ $0 }) { return }
                clock.advance(by: dur)
            }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        // Fan 0: 4 manual writes
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        // Fan 1 (.lowerMd): 2 manual writes (3 slots remaining!)
        _ = await session.handle(.setManual(fanIndex: 1, rpm: 2600), clientID: "c1")

        // Fan 0 attempts 5th write (ignored Auto) and session crashes immediately!
        smc.ignoreAutoRestoreHardware = true
        backend.onAfterAutoWrite = { idx in
            if idx == 0 {
                crashed.withLock { $0 = true }
                notifier.close(confirmedAllAuto: false)
            }
        }
        _ = await session.handle(.setAuto(fanIndex: 0), clientID: "c1")
        try #require(crashed.withLock { $0 })
        backend.onAfterAutoWrite = nil

        let lastFrame = GuardianPipeIO.readLastValidFrame(from: readFD)
        #expect(lastFrame.snapshot.ownedFans == [0: .upperMd, 1: .lowerMd])
        #expect(lastFrame.snapshot.recentWriteCounts[0] == 5)
        #expect(lastFrame.snapshot.recentWriteCounts[1] == 2)

        smc.ignoreAutoRestoreHardware = false
        let fan1RestoredBeforeFirstSleep = OSAllocatedUnfairLock(initialState: false)
        let outcome = await GuardianRecovery.recover(
            frame: lastFrame,
            backend: backend,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                // Before guardian sleeps for fan 0's budget reset, fan 1 MUST already be restored immediately at t=0!
                fan1RestoredBeforeFirstSleep.withLock { flag in
                    if !flag {
                        flag = ((try? smc.readFan(index: 1).mode) == .auto && start.duration(to: clock.now()) == .zero)
                    }
                }
                clock.advance(by: dur)
            }
        )

        #expect(fan1RestoredBeforeFirstSleep.withLock { $0 } == true)
        #expect(outcome.allConfirmedAuto == true)
        #expect(outcome.restoredFans == [0, 1])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(try smc.readFan(index: 1).mode == .auto)

        // Verify exact mode key spellings used by guardian
        let autoWrites = backend.getTimedWrites().filter { $0.kind == "mode:auto" }
        let fan1Auto = autoWrites.first { $0.fanIndex == 1 }
        let fan0LastAuto = autoWrites.last { $0.fanIndex == 0 }
        #expect(fan1Auto?.modeKey == "F1md")
        #expect(fan1Auto.map { start.duration(to: $0.instant) } == .zero)
        #expect(fan0LastAuto?.modeKey == "F0Md")
        #expect(fan0LastAuto.map { start.duration(to: $0.instant) >= .seconds(1) } == true)

        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 1) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
    }

    @Test("Guardian re-checks mode after budget wait: reserved/unknown never writable, already-Auto is verified no-op")
    func guardianRechecksAfterWaitReservedUnknownAndAutoNoOp() async throws {
        let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
            ownedFans: [0: .upperMd],
            recentWriteCounts: [0: 5]
        ))

        // 1. Transitions to system-reserved (mode 3) during budget wait -> 0 writes, unverified
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .manual)])
            let backend = TimestampedBackend(smc: smc, clock: clock)
            let outcome = await GuardianRecovery.recover(
                frame: frame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    clock.advance(by: dur)
                    smc.setFanState(index: 0, reading: makeGuardianTestFan(index: 0, mode: .systemReserved))
                }
            )
            #expect(outcome.allConfirmedAuto == false)
            #expect(outcome.unverifiedFans == [0])
            #expect(backend.getTimedWrites().isEmpty)
        }

        // 2. Transitions to unknown mode during budget wait -> 0 writes, unverified
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .manual)])
            let backend = TimestampedBackend(smc: smc, clock: clock)
            let outcome = await GuardianRecovery.recover(
                frame: frame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    clock.advance(by: dur)
                    smc.setFanState(index: 0, reading: makeGuardianTestFan(index: 0, mode: .unknown))
                }
            )
            #expect(outcome.allConfirmedAuto == false)
            #expect(outcome.unverifiedFans == [0])
            #expect(backend.getTimedWrites().isEmpty)
        }

        // 3. Firmware reclaims Auto during budget wait -> 0 writes, verified no-op
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .manual)])
            let backend = TimestampedBackend(smc: smc, clock: clock)
            let outcome = await GuardianRecovery.recover(
                frame: frame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    clock.advance(by: dur)
                    smc.setFanState(index: 0, reading: makeGuardianTestFan(index: 0, mode: .auto))
                }
            )
            #expect(outcome.allConfirmedAuto == true)
            #expect(outcome.restoredFans == [0])
            #expect(backend.getTimedWrites().isEmpty)
        }

        // 4. Stale / mismatched spelling after wait -> 0 writes, unverified
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .manual, modeKeySpelling: .upperMd)])
            let backend = TimestampedBackend(smc: smc, clock: clock)
            let outcome = await GuardianRecovery.recover(
                frame: frame,
                backend: backend,
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    clock.advance(by: dur)
                    smc.setFanState(index: 0, reading: makeGuardianTestFan(index: 0, mode: .manual, modeKeySpelling: .lowerMd))
                }
            )
            #expect(outcome.allConfirmedAuto == false)
            #expect(outcome.unverifiedFans == [0])
            #expect(backend.getTimedWrites().isEmpty)
        }
    }

    @Test("Normal manual requires a healthy guardian pipe, while safe Auto is never abandoned on a dead pipe")
    func deadPipeBlocksManualButNeverAbandonsSafeAuto() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, mode: .auto)])
        let backend = TimestampedBackend(smc: smc, clock: clock)
        let (readFD, writeFD) = try makePipePair()
        let notifier = PipeGuardianNotifier(writeFD: writeFD)

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        // Takeover succeeds while guardian pipe is alive
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1") {} else {
            Issue.record("Expected initial manual takeover to succeed")
        }
        let writesAfterTakeover = backend.getTimedWrites().count
        #expect(writesAfterTakeover == 2)

        // Kill the guardian read end -> pipe is now dead (EPIPE)
        Darwin.close(readFD)

        // Subsequent manual target update must fail closed with 0 hardware writes
        if case .error(let err) = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1") {
            #expect(err.code == .hardwareWriteFailed)
        } else {
            Issue.record("Expected manual target update to fail when guardian pipe is dead")
        }
        #expect(backend.getTimedWrites().count == writesAfterTakeover)

        // Safe Auto restore MUST STILL SUCCEED despite the dead guardian pipe!
        if case .ok = await session.handle(.setAuto(fanIndex: 0), clientID: "c1") {} else {
            Issue.record("Expected safe Auto restore to succeed even when guardian pipe is dead")
        }
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(backend.getTimedWrites().count == writesAfterTakeover + 1)
        notifier.close(confirmedAllAuto: true)
    }

    @Test("The guardian inherits the write count from an interrupted fan test")
    func interruptedTestFanCrashHandoffRespectsBudget() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(fans: [makeGuardianTestFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let backend = TimestampedBackend(smc: smc, clock: clock)
        let (readFD, writeFD) = try makePipePair()
        defer { Darwin.close(readFD) }
        let notifier = PipeGuardianNotifier(writeFD: writeFD)

        let peerAlive = OSAllocatedUnfairLock(initialState: true)
        let autoWriteCount = OSAllocatedUnfairLock(initialState: 0)
        let crashed = OSAllocatedUnfairLock(initialState: false)

        let session = HelperSession(
            backend: backend,
            expectedToken: "tok",
            ownershipNotifier: notifier,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                if crashed.withLock({ $0 }) { return }
                clock.advance(by: dur)
                // Interrupt Test Fan on first tick
                peerAlive.withLock { $0 = false }
            },
            peerIsAlive: { peerAlive.withLock { $0 } }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        smc.ignoreAutoRestoreHardware = true

        // After 2 takeover writes + 3 ignored Auto attempts (5 total writes within < 1s), simulate abrupt crash
        backend.onAfterAutoWrite = { _ in
            let count = autoWriteCount.withLock { c -> Int in
                c += 1
                return c
            }
            if count == 3 {
                crashed.withLock { $0 = true }
                notifier.close(confirmedAllAuto: false)
            }
        }

        _ = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 6), clientID: "c1")
        try #require(crashed.withLock { $0 })
        backend.onAfterAutoWrite = nil

        #expect(backend.getTimedWrites().count == 5)
        #expect(start.duration(to: clock.now()) < .seconds(1))

        let lastFrame = GuardianPipeIO.readLastValidFrame(from: readFD)
        #expect(lastFrame.snapshot.ownedFans == [0: .upperMd])
        #expect(lastFrame.snapshot.recentWriteCounts[0] == 5)

        // Guardian wakes on EOF; firmware now accepts Auto, but guardian must wait for the rolling 1s window!
        smc.ignoreAutoRestoreHardware = false
        let outcome = await GuardianRecovery.recover(
            frame: lastFrame,
            backend: backend,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        #expect(outcome.allConfirmedAuto == true)
        #expect(outcome.restoredFans == [0])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(backend.getTimedWrites().count == 6)
        #expect(backend.maxWritesInAnyOneSecondWindow(forFan: 0) <= HelperProtocolConstants.maxWritesPerSecondPerFan)
    }
}
