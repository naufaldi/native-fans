import Testing
import Foundation
import Darwin
import os
import HelperProtocol
import SMCKit
import FanTestSupport

private func makeDelayedFan(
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

@Suite("DelayedTransitionTests")
struct DelayedTransitionTests {
    @Test("Real M1 delayed takeover, delayed target readback, and delayed release succeed in setManual without premature Auto or duplicate writes")
    func delayedTakeoverTargetAndReleaseInSetManual() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, actual: 1204, min: 1199, max: 7199, target: 1199, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.requireManualModeForTargetWrite = true
        smc.manualTakeoverDelay = .milliseconds(450)
        smc.targetApplyDelay = .milliseconds(250)
        smc.autoReleaseDelay = .milliseconds(220)

        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        if case .ok(let fans, _) = resp {
            #expect(fans?.first?.mode == .manual)
            #expect(fans?.first?.targetRPM == 2400)
        } else {
            Issue.record("Expected setManual to wait for delayed manual latch and succeed, got \(resp)")
        }

        // Must NOT rewrite mode while polling! Exactly 1 mode:manual + 1 target write.
        let writesAfterSet = smc.getWriteLog()
        #expect(writesAfterSet.map(\.kind) == ["mode:manual", "target"])
        #expect(await session.currentOwnedFans == [0])

        // Release must observe delayed release without spamming duplicate mode:auto writes.
        let rel = await session.handle(.releaseAll, clientID: "c1")
        if case .releaseResult(let outcome) = rel {
            #expect(outcome.allConfirmedAuto == true)
            #expect(outcome.releasedFans == [0])
        } else {
            Issue.record("Expected releaseAll to confirm delayed Auto release, got \(rel)")
        }
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(smc.getWriteLog().map(\.kind) == ["mode:manual", "target", "mode:auto"])
        #expect(await session.currentOwnedFans.isEmpty)
    }

    @Test("Real M1 delayed takeover, delayed target readback, and delayed release succeed in Test Fan with 8s deadline anchored to first attempt")
    func delayedTakeoverInTestFan() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, actual: 1204, min: 1199, max: 7199, target: 1199, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.requireManualModeForTargetWrite = true
        smc.manualTakeoverDelay = .milliseconds(500)
        smc.targetApplyDelay = .milliseconds(250)
        smc.autoReleaseDelay = .milliseconds(220)

        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
        if case .testFanResult(let outcome) = resp {
            #expect(outcome.errorMessage == nil, "Unexpected Test Fan error: \(outcome.errorMessage ?? "")")
            #expect(outcome.autoConfirmed == true)
            #expect(outcome.finalMode == .auto)
            #expect(outcome.peakRPM >= 2000)
            // Deadline anchored to first attempt (8s) + bounded release/confirmation
            #expect(outcome.durationSeconds >= 8.0)
            #expect(outcome.durationSeconds <= 9.5)
        } else {
            Issue.record("Expected testFanResult, got \(resp)")
        }
        #expect(smc.getWriteLog().map(\.kind) == ["mode:manual", "target", "mode:auto"])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(start.duration(to: clock.now()) <= .milliseconds(9500))
    }

    @Test("Ambiguous delayed manual throw does not falsely confirm Auto on stale reads and restores once Manual latches")
    func ambiguousDelayedThrowCatchesLateManualAndRestores() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.requireManualModeForTargetWrite = true
        smc.ambiguousFailNextModeWrite = true
        smc.manualTakeoverDelay = .milliseconds(1200)
        smc.autoReleaseDelay = .milliseconds(200)

        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        if case .error(let err) = resp {
            #expect(err.code == .hardwareWriteFailed)
            #expect(err.message.contains("rolled back to Auto"))
        } else {
            Issue.record("Expected rollback error after ambiguous manual throw, got \(resp)")
        }

        // Advance clock past any possible delayed transition and verify hardware is genuinely Auto!
        clock.advance(by: .seconds(5))
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)
        // Must have observed delayed Manual and issued mode:auto (and NEVER written target!)
        #expect(smc.getWriteLog().map(\.kind) == ["mode:manual(ambiguous)", "mode:auto"])
    }

    @Test("Guardian EOF does not trust early stale Auto and recovers when delayed Manual latches")
    func guardianEOFCatchesDelayedManualAfterInitialAuto() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.autoReleaseDelay = .milliseconds(200)
        // Simulate helper crashed right after SMC accepted F0Md=1, which latches 900ms after EOF!
        smc.scheduleTransition(fanIndex: 0, after: .milliseconds(900), mode: .manual)

        let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
            ownedFans: [0: .upperMd],
            recentWriteCounts: [0: 1]
        ))

        let outcome = await GuardianRecovery.recover(
            frame: frame,
            backend: smc,
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )

        #expect(outcome.allConfirmedAuto == true)
        #expect(outcome.restoredFans == [0])
        // Advance clock past 900ms and confirm hardware was actually restored to Auto!
        clock.advance(by: .seconds(5))
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(smc.getWriteLog().map(\.kind) == ["mode:auto"])
    }

    @Test("Takeover timeout without early Manual catches late Manual at 1.8s during rollback without ever writing target")
    func takeoverTimeoutCatchesLateManualDuringRollback() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.requireManualModeForTargetWrite = true
        // Latches AFTER manualTakeoverTimeout (1.5s), BEFORE ambiguousTakeoverSettleDuration (2.0s)
        smc.manualTakeoverDelay = .milliseconds(1800)
        smc.autoReleaseDelay = .milliseconds(200)

        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2600), clientID: "c1")
        if case .error(let err) = resp {
            #expect(err.code == .hardwareWriteFailed)
            #expect(err.message.contains("rolled back to Auto"))
        } else {
            Issue.record("Expected rollback error when takeover timed out, got \(resp)")
        }

        // Never wrote target, caught late manual at 1.8s, restored Auto!
        #expect(smc.getWriteLog().map(\.kind) == ["mode:manual", "mode:auto"])
        #expect(start.duration(to: clock.now()) >= .milliseconds(1800))
        clock.advance(by: .seconds(5))
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)
    }

    @Test("Ambiguous takeover that genuinely never latches waits >= 2.0s before confirming Auto with zero Auto writes")
    func ambiguousTakeoverNeverLatchesWaitsFullSettlingWindow() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, mode: .auto)],
            nowProvider: { clock.now() }
        )
        smc.failNextModeWrite = true // Throws without ever latching manual

        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        if case .error(let err) = resp {
            #expect(err.code == .hardwareWriteFailed)
            #expect(err.message.contains("rolled back to Auto"))
        } else {
            Issue.record("Expected rolled back error, got \(resp)")
        }
        #expect(start.duration(to: clock.now()) >= HelperSession.ambiguousTakeoverSettleDuration)
        #expect(smc.getWriteLog().isEmpty)
        #expect(await session.currentOwnedFans.isEmpty)
    }

    @Test("Short-lived stale Auto followed by Manual during release stability check is caught and restored")
    func shortLivedStaleAutoFollowedByManualIsCaught() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")

        // After Auto write sets mode=.auto immediately, schedule a bounce back to .manual at +100ms
        // (within the 300ms stableAutoConfirmDuration window)!
        smc.scheduleTransition(fanIndex: 0, after: .milliseconds(100), mode: .manual)

        let rel = await session.handle(.releaseAll, clientID: "c1")
        if case .releaseResult(let outcome) = rel {
            #expect(outcome.allConfirmedAuto == true)
            #expect(outcome.releasedFans == [0])
        } else {
            Issue.record("Expected releaseAll to catch bounce back to Manual and restore Auto")
        }
        // Should have issued 2 Auto writes: initial release + recovery after catching bounce!
        let autoWrites = smc.getWriteLog().filter { $0.kind == "mode:auto" }
        #expect(autoWrites.count == 2)
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)
    }

    @Test("Interruption mid-takeover by peer disconnect or shutdown aborts without target write and recovers delayed Manual")
    func interruptionMidTakeoverNoTargetWriteAndRecovers() async throws {
        // Case 1: Peer disconnects mid-takeover in setManual
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto)],
                nowProvider: { clock.now() }
            )
            smc.requireManualModeForTargetWrite = true
            smc.manualTakeoverDelay = .milliseconds(700)
            smc.autoReleaseDelay = .milliseconds(200)

            let peerAlive = OSAllocatedUnfairLock(initialState: true)
            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    clock.advance(by: dur)
                    // Client disconnects at 200ms while manual is still latching!
                    peerAlive.withLock { $0 = false }
                },
                peerIsAlive: { peerAlive.withLock { $0 } }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
            if case .error(let err) = resp {
                #expect(err.code == .hardwareWriteFailed)
            } else {
                Issue.record("Expected error on mid-takeover disconnect, got \(resp)")
            }
            // No target write, caught delayed Manual at 700ms and restored Auto!
            #expect(smc.getWriteLog().map(\.kind) == ["mode:manual", "mode:auto"])
            clock.advance(by: .seconds(5))
            #expect(try smc.readFan(index: 0).mode == .auto)
            #expect(await session.currentOwnedFans.isEmpty)
        }

        // Case 2: Concurrent shutdown() while setManual is suspended mid-takeover -> no stale reapply or target write!
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto)],
                nowProvider: { clock.now() }
            )
            smc.requireManualModeForTargetWrite = true
            smc.manualTakeoverDelay = .milliseconds(400)
            smc.autoReleaseDelay = .milliseconds(150)

            let enteredSleep = OSAllocatedUnfairLock(initialState: false)
            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    enteredSleep.withLock { $0 = true }
                    await Task.yield()
                    clock.advance(by: dur)
                }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

            let setTask = Task {
                await session.handle(.setManual(fanIndex: 0, rpm: 2600), clientID: "c1")
            }
            // Wait until setManual suspends in takeover wait, then call shutdown()
            while !enteredSleep.withLock({ $0 }) {
                await Task.yield()
            }
            let shutdownOutcome = await session.shutdown()
            let setResp = await setTask.value

            #expect(shutdownOutcome.allConfirmedAuto == true)
            if case .error(let err) = setResp {
                #expect(err.code == .disconnected)
            } else {
                Issue.record("Expected disconnected error when shutdown preempts takeover, got \(setResp)")
            }
            // Zero target writes, exactly one mode:manual and one mode:auto!
            #expect(smc.getWriteLog().map(\.kind) == ["mode:manual", "mode:auto"])
            clock.advance(by: .seconds(5))
            #expect(try smc.readFan(index: 0).mode == .auto)
            #expect(await session.currentOwnedFans.isEmpty)
        }
    }

    @Test("Changed mode (mode 3 / unknown), spelling, or target format during takeover fails fast with zero unsafe writes")
    func changedModeSpellingOrFormatMidTakeoverNoUnsafeWrites() async throws {
        // 1. Fan transitions to system-reserved (mode 3) mid-takeover -> 0 target writes, 0 Auto writes, unverified
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto)],
                nowProvider: { clock.now() }
            )
            smc.requireManualModeForTargetWrite = true
            smc.manualTakeoverDelay = .milliseconds(800)
            smc.scheduleTransition(fanIndex: 0, after: .milliseconds(200), mode: .systemReserved)

            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
            if case .error(let err) = resp {
                #expect(err.code == .rollbackFailed)
            } else {
                Issue.record("Expected rollbackFailed when fan enters mode 3 during takeover, got \(resp)")
            }
            #expect(smc.getWriteLog().map(\.kind) == ["mode:manual"])
            #expect(await session.currentOwnedFans == [0])
        }

        // 2. Mode key spelling changes mid-takeover -> 0 target writes, 0 Auto writes, unverified
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto, modeKeySpelling: .upperMd)],
                nowProvider: { clock.now() }
            )
            smc.requireManualModeForTargetWrite = true
            smc.manualTakeoverDelay = .milliseconds(800)
            smc.scheduleTransition(fanIndex: 0, after: .milliseconds(200), modeKeySpelling: .some(.lowerMd))

            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
            if case .error(let err) = resp {
                #expect(err.code == .rollbackFailed)
            } else {
                Issue.record("Expected rollbackFailed when spelling changes mid-takeover, got \(resp)")
            }
            #expect(smc.getWriteLog().map(\.kind) == ["mode:manual"])
            #expect(await session.currentOwnedFans == [0])
        }

        // 3. Target dataType becomes invalid mid-takeover -> 0 target writes, rolls back safely once Manual latches
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto, targetDataType: "flt ")],
                nowProvider: { clock.now() }
            )
            smc.requireManualModeForTargetWrite = true
            smc.manualTakeoverDelay = .milliseconds(500)
            smc.scheduleTransition(fanIndex: 0, after: .milliseconds(200), targetDataType: .some(nil))

            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
            if case .error(let err) = resp {
                #expect(err.code == .hardwareWriteFailed)
            } else {
                Issue.record("Expected hardwareWriteFailed rollback when targetDataType invalidates mid-takeover, got \(resp)")
            }
            // No target write! Caught delayed Manual at 500ms and restored Auto!
            #expect(smc.getWriteLog().map(\.kind) == ["mode:manual", "mode:auto"])
            #expect(try smc.readFan(index: 0).mode == .auto)
        }
    }

    @Test("Multi-fan Guardian EOF and releaseOwnedFans do not wait on fan 0's ambiguous settling before fan 1's immediate Auto")
    func multiFanAmbiguousSettleDoesNotBlockImmediateAutoOnOtherFan() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let smc = SimulatedSMC(
            fans: [
                makeDelayedFan(index: 0, mode: .auto, modeKeySpelling: .upperMd),
                makeDelayedFan(index: 1, mode: .manual, modeKeySpelling: .lowerMd),
            ],
            nowProvider: { clock.now() }
        )
        // Fan 0 latches Manual late at 900ms; Fan 1 is ALREADY Manual at EOF!
        smc.scheduleTransition(fanIndex: 0, after: .milliseconds(900), mode: .manual)

        let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
            ownedFans: [0: .upperMd, 1: .lowerMd],
            recentWriteCounts: [0: 1, 1: 2]
        ))

        let fan1AutoImmediate = OSAllocatedUnfairLock(initialState: false)
        let outcome = await GuardianRecovery.recover(
            frame: frame,
            backend: smc,
            nowProvider: { clock.now() },
            sleepProvider: { dur in
                fan1AutoImmediate.withLock { flag in
                    if !flag {
                        // On the VERY FIRST sleep, Fan 1 MUST already have received its Auto write at t=0!
                        flag = (start.duration(to: clock.now()) == .zero && (try? smc.readFan(index: 1).mode) == .auto)
                    }
                }
                clock.advance(by: dur)
            }
        )

        #expect(fan1AutoImmediate.withLock { $0 } == true)
        #expect(outcome.allConfirmedAuto == true)
        #expect(outcome.restoredFans == [0, 1])
        #expect(try smc.readFan(index: 0).mode == .auto)
        #expect(try smc.readFan(index: 1).mode == .auto)
        let autoKeys = smc.getWriteLog().filter { $0.kind == "mode:auto" }.map(\.modeKey)
        #expect(autoKeys == ["F1md", "F0Md"])
    }

    @Test("Frozen clock never spins in HelperSession or GuardianRecovery and fails closed preserving ownership")
    func frozenClockFailsClosedWithoutSpinning() async throws {
        // 1. HelperSession with frozen clock during delayed takeover -> fails closed without spinning
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto)],
                nowProvider: { clock.now() }
            )
            smc.manualTakeoverDelay = .milliseconds(500)

            let sleepCalls = OSAllocatedUnfairLock(initialState: 0)
            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                nowProvider: { clock.now() },
                sleepProvider: { _ in
                    sleepCalls.withLock { $0 += 1 }
                    // Frozen clock: intentionally does NOT advance clock!
                }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
            if case .error(let err) = resp {
                #expect(err.code == .rollbackFailed)
            } else {
                Issue.record("Expected rollbackFailed under frozen clock, got \(resp)")
            }
            #expect(sleepCalls.withLock { $0 } <= 4)
            #expect(await session.currentOwnedFans == [0])
            #expect(smc.getWriteLog().map(\.kind) == ["mode:manual"])
        }

        // 2. GuardianRecovery with frozen clock on early Auto -> fails closed without spinning
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(
                fans: [makeDelayedFan(index: 0, mode: .auto)],
                nowProvider: { clock.now() }
            )
            let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
                ownedFans: [0: .upperMd],
                recentWriteCounts: [0: 1]
            ))
            let sleepCalls = OSAllocatedUnfairLock(initialState: 0)
            let outcome = await GuardianRecovery.recover(
                frame: frame,
                backend: smc,
                nowProvider: { clock.now() },
                sleepProvider: { _ in
                    sleepCalls.withLock { $0 += 1 }
                }
            )
            #expect(outcome.allConfirmedAuto == false)
            #expect(outcome.unverifiedFans == [0])
            #expect(sleepCalls.withLock { $0 } <= 2)
        }
    }

    @Test("Cancelled task during takeover or guardian recovery exits cleanly without spinning and fails closed")
    func cancelledTaskExitsCleanlyAndFailsClosed() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(
            fans: [makeDelayedFan(index: 0, mode: .auto)],
            nowProvider: { clock.now() }
        )
        let frame = GuardianStateFrame(snapshot: GuardianStateSnapshot(
            ownedFans: [0: .upperMd],
            recentWriteCounts: [0: 1]
        ))

        let task = Task {
            await GuardianRecovery.recover(
                frame: frame,
                backend: smc,
                nowProvider: { clock.now() },
                sleepProvider: { dur in
                    try await Task.sleep(for: .milliseconds(50))
                    clock.advance(by: dur)
                }
            )
        }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        let outcome = await task.value
        #expect(outcome.allConfirmedAuto == false)
        #expect(outcome.unverifiedFans == [0])
    }
}
