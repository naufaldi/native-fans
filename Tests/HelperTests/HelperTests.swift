import Testing
import Foundation
import HelperProtocol
import FanCore
import SMCKit
import FanTestSupport

private final class RecordingOwnershipNotifier: OwnershipNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var history: [Set<Int>] = []
    private var spellingHistory: [[Int: FanModeKeySpelling]] = []

    func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws {
        let owned = snapshot.ownedFans
        lock.lock()
        defer { lock.unlock() }
        history.append(Set(owned.keys))
        spellingHistory.append(owned)
    }

    func getHistory() -> [Set<Int>] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }

    func getSpellingHistory() -> [[Int: FanModeKeySpelling]] {
        lock.lock()
        defer { lock.unlock() }
        return spellingHistory
    }
}

private struct SyntheticSMCKeyTable: SMCKeyValueSource {
    var entries: [String: SMCKeyLookupResult]

    func lookupKey(_ key: String) -> SMCKeyLookupResult {
        entries[key] ?? .notFound
    }

    static func fltKey(_ key: String, value: Float) -> SMCRawValue {
        let bits = value.bitPattern
        let bytes: [UInt8] = [
            UInt8(bits & 0xFF),
            UInt8((bits >> 8) & 0xFF),
            UInt8((bits >> 16) & 0xFF),
            UInt8((bits >> 24) & 0xFF),
        ]
        return SMCRawValue(key: key, dataType: "flt ", dataSize: 4, bytes: bytes)
    }

    static func ui8Key(_ key: String, value: UInt8) -> SMCRawValue {
        SMCRawValue(key: key, dataType: "ui8 ", dataSize: 1, bytes: [value])
    }
}

private func makeFan(
    index: Int = 0,
    actual: Double = 1200,
    min: Double = 1199,
    max: Double = 7199,
    target: Double = 1199,
    mode: FanHardwareMode = .auto
) -> FanReading {
    FanReading(index: index, name: "Fan \(index)", actualRPM: actual, minRPM: min, maxRPM: max, targetRPM: target, mode: mode)
}

@Suite("HelperTests")
struct HelperTests {
    @Test("Rejects wrong protocol version, invalid token, NaN/Inf/negative/out-of-range RPM, unknown fan")
    func rejectsInvalidAndHostileInputs() async {
        let smc = SimulatedSMC(fans: [makeFan()])
        let session = HelperSession(backend: smc, expectedToken: "secret-token-1234567890")

        // Wrong protocol version
        let r1 = await session.handle(.hello(protocolVersion: 99, token: "secret-token-1234567890"), clientID: "c1")
        if case .error(let e) = r1 { #expect(e.code == .wrongProtocolVersion) } else { Issue.record("Expected wrongProtocolVersion") }

        // Wrong token
        let r2 = await session.handle(.hello(protocolVersion: 1, token: "wrong"), clientID: "c1")
        if case .error(let e) = r2 { #expect(e.code == .unauthorized) } else { Issue.record("Expected unauthorized") }

        // Valid auth
        let r3 = await session.handle(.hello(protocolVersion: 1, token: "secret-token-1234567890"), clientID: "c1")
        if case .ok = r3 {} else { Issue.record("Expected ok") }

        // Unknown fan index
        let r4 = await session.handle(.setManual(fanIndex: 3, rpm: 2000), clientID: "c1")
        if case .error(let e) = r4 { #expect(e.code == .invalidFanIndex) } else { Issue.record("Expected invalidFanIndex") }

        // NaN / Inf / negative / wildly out-of-range RPM
        for badRPM in [Double.nan, Double.infinity, -500.0, 50000.0, 100.0] {
            let r = await session.handle(.setManual(fanIndex: 0, rpm: badRPM), clientID: "c1")
            if case .error(let e) = r {
                #expect(e.code == .invalidRPM)
            } else {
                Issue.record("Expected invalidRPM for \(badRPM)")
            }
        }

        // Confirm zero SMC writes occurred
        #expect(smc.getWriteLog().isEmpty)
    }

    @Test("Single controlling client enforced (busy), rate-limited to <= 5 writes/s")
    func singleClientAndRateLimit() async {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeFan()])
        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let second = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c2")
        if case .error(let e) = second { #expect(e.code == .busy) } else { Issue.record("Expected busy") }

        // Initial takeover (mode+target = 2 writes) + 2 target updates (1 write each) = 4 physical writes within 1s
        // (reserving 1 slot for immediate Auto restore so total stays <= 5 physical writes/s).
        for i in 0..<3 {
            let r = await session.handle(.setManual(fanIndex: 0, rpm: 2000 + Double(i * 200)), clientID: "c1")
            if case .ok = r {} else { Issue.record("Write \(i) should succeed") }
        }
        #expect(smc.getWriteLog().count == 4)
        let fourth = await session.handle(.setManual(fanIndex: 0, rpm: 3500), clientID: "c1")
        if case .error(let e) = fourth { #expect(e.code == .rateLimited) } else { Issue.record("Expected rateLimited") }
        #expect(smc.getWriteLog().count == 4)

        // After advancing 1.1s, write succeeds again
        clock.advance(by: .milliseconds(1100))
        let afterWindow = await session.handle(.setManual(fanIndex: 0, rpm: 3500), clientID: "c1")
        if case .ok = afterWindow {} else { Issue.record("Write after rate window should succeed") }
        #expect(smc.getWriteLog().count == 5)
    }

    @Test("Restores ONLY owned fans on disconnect, timeout, sleep; never touches foreign manual fan")
    func restoreOnlyOwnedFansAndGuardianSync() async throws {
        let clock = VirtualClock()
        let guardian = RecordingOwnershipNotifier()
        let smc = SimulatedSMC(fans: [
            makeFan(index: 0, mode: .auto),
            makeFan(index: 1, mode: .manual), // foreign manual fan!
        ])
        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            ownershipNotifier: guardian,
            leaseTimeout: .seconds(15),
            nowProvider: { clock.now() },
            sleepProvider: { clock.advance(by: $0) }
        )

        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        // Attempting to take over foreign manual fan 1 is rejected
        let foreign = await session.handle(.setManual(fanIndex: 1, rpm: 3000), clientID: "c1")
        if case .error(let e) = foreign { #expect(e.code == .foreignManualMode) } else { Issue.record("Expected foreignManualMode") }

        // Taking over fan 0 succeeds and notifies guardian
        let own0 = await session.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
        if case .ok = own0 {} else { Issue.record("Expected ok on fan 0") }
        #expect(guardian.getHistory().last == [0])

        // Disconnect restores ONLY fan 0, leaving fan 1 untouched in manual mode
        let outcome = await session.clientDisconnected(clientID: "c1")
        #expect(outcome?.releasedFans == [0])
        #expect(outcome?.allConfirmedAuto == true)
        #expect(guardian.getHistory().last == [])

        let fansAfter = try smc.readFans()
        #expect(fansAfter[0].mode == .auto)
        #expect(fansAfter[1].mode == .manual)

        // Advance past the 1s physical write rate-limit window before the second client connects
        clock.advance(by: .seconds(2))

        // Verify monotonic lease timeout triggers expiration after 15s
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c2")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2800), clientID: "c2")
        #expect(await session.isLeaseExpired() == false)
        clock.advance(by: .seconds(16))
        #expect(await session.isLeaseExpired() == true)
        let timeoutOutcome = await session.handleTimeoutOrSleep()
        #expect(timeoutOutcome.releasedFans == [0])
        #expect(try smc.readFans()[0].mode == .auto)
    }

    @Test("Partial write rolls back to Auto; unverified Auto restore is reported honestly")
    func partialWriteRollbackAndUnverifiedRestore() async throws {
        // 1. Target write fails after mode=1 -> immediate Auto rollback
        let smc1 = SimulatedSMC(fans: [makeFan()])
        smc1.failNextTargetWrite = true
        let s1 = HelperSession(backend: smc1, expectedToken: "tok")
        _ = await s1.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let r1 = await s1.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
        if case .error(let e) = r1 {
            #expect(e.code == .hardwareWriteFailed)
            #expect(e.message.contains("rolled back to Auto"))
        } else {
            Issue.record("Expected rollback error")
        }
        #expect(try smc1.readFans()[0].mode == .auto)
        #expect(await s1.currentOwnedFans.isEmpty)

        // 2. Unverified Auto restore reported honestly (no false Auto claims)
        let smc2 = SimulatedSMC(fans: [makeFan()])
        let s2 = HelperSession(backend: smc2, expectedToken: "tok")
        _ = await s2.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await s2.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
        smc2.ignoreAutoRestoreHardware = true
        let releaseResp = await s2.handle(.releaseAll, clientID: "c1")
        if case .releaseResult(let outcome) = releaseResp {
            #expect(!outcome.allConfirmedAuto)
            #expect(outcome.unverifiedFans == [0])
        } else {
            Issue.record("Expected releaseResult with unverified fan")
        }
    }

    @Test("Bounded Test fan enforces Auto preflight, headroom, bounds, and automatic Auto restore at deadline")
    func boundedTestFan() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, mode: .auto)])
        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { step in clock.advance(by: step) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        // Out-of-bounds test parameters rejected
        let badDelta = await session.handle(.testFan(fanIndex: 0, deltaRPM: 5000, durationSeconds: 8), clientID: "c1")
        if case .error(let e) = badDelta { #expect(e.code == .invalidTestParameters) } else { Issue.record("Expected invalidTestParameters") }

        let badDur = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 60), clientID: "c1")
        if case .error(let e) = badDur { #expect(e.code == .invalidTestParameters) } else { Issue.record("Expected invalidTestParameters") }

        // Valid bounded test runs for 8s (virtual clock), raises RPM by 800, confirms Auto
        let okResp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
        if case .testFanResult(let outcome) = okResp {
            #expect(outcome.beforeRPM == 1200)
            #expect(outcome.targetRPM == 2000)
            #expect(outcome.peakRPM == 2000)
            #expect(outcome.autoConfirmed == true)
            #expect(outcome.finalMode == .auto)
            #expect(outcome.errorMessage == nil)
        } else {
            Issue.record("Expected testFanResult")
        }
        #expect(try smc.readFans()[0].mode == .auto)
        #expect(await session.currentOwnedFans.isEmpty)

        // Insufficient headroom rejected
        smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 7050, min: 1199, max: 7199, mode: .auto))
        let noHeadroom = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
        if case .error(let e) = noHeadroom { #expect(e.code == .insufficientHeadroom) } else { Issue.record("Expected insufficientHeadroom") }

        // Foreign manual mode rejected
        smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 1200, min: 1199, max: 7199, mode: .manual))
        let foreign = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
        if case .error(let e) = foreign { #expect(e.code == .foreignManualMode) } else { Issue.record("Expected foreignManualMode") }

        // No false success if fan fails to spin up during Test fan
        smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1500, mode: .auto))
        smc.simulateSpinUpOnTarget = false
        let noSpinResp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1")
        if case .testFanResult(let outcome) = noSpinResp {
            // Target must be above BOTH actual (1200) and existing target (1500) -> 2300
            #expect(outcome.targetRPM == 2300)
            #expect(outcome.autoConfirmed == true)
            #expect(outcome.errorMessage?.contains("did not show an upward increase") == true)
        } else {
            Issue.record("Expected testFanResult with no-spin warning")
        }
    }

    @Test("Nonprivileged guardian process reads STDIN_FILENO via explicit Pipe and exits cleanly on zero-mask EOF")
    func spawnedGuardianZeroMaskEOF() throws {
        let helperBin = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/NativeFansHelper")
        guard FileManager.default.isExecutableFile(atPath: helperBin.path) else {
            return
        }
        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = helperBin
        proc.arguments = ["--guardian"]
        proc.standardInput = pipe.fileHandleForReading
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        try pipe.fileHandleForReading.close()

        let data = Data(GuardianStateFrame.empty.encodeLittleEndian())
        try pipe.fileHandleForWriting.write(contentsOf: data)
        try pipe.fileHandleForWriting.close()

        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
    }

    @Test("Dedicated-queue watchdog fires independently while blocking socket read is held open")
    func watchdogIndependentOfBlockingRead() throws {
        var fds: [Int32] = [0, 0]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer {
            Darwin.close(fds[0])
            Darwin.close(fds[1])
        }

        let readFD = fds[0]
        let watchdogFired = DispatchSemaphore(value: 0)
        let readQueue = DispatchQueue(label: "test.blocking.read")
        let watchdogQueue = DispatchQueue(label: "test.watchdog")

        // Block on read in dedicated socket queue
        readQueue.async {
            var byte: UInt8 = 0
            _ = Darwin.read(readFD, &byte, 1)
        }

        // Watchdog timer on independent queue must fire within 80ms even while read is blocked
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + .milliseconds(40))
        timer.setEventHandler {
            watchdogFired.signal()
            Darwin.shutdown(readFD, SHUT_RDWR)
            timer.cancel()
        }
        timer.resume()

        let result = watchdogFired.wait(timeout: .now() + .milliseconds(300))
        #expect(result == .success)
    }

    @Test("Ambiguous set-manual failure retains guardian ownership until clean Auto is verified, in both setManual and testFan")
    func ambiguousSetManualFailurePreservesGuardianAndRollsBack() async throws {
        // 1. Ambiguous throw in setManual where Auto rollback FAILS -> must keep fan in ownedFans & guardian mask
        let guardian1 = RecordingOwnershipNotifier()
        let smc1 = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
        smc1.ambiguousFailNextModeWrite = true
        smc1.ignoreAutoRestoreHardware = true
        let s1 = HelperSession(
            backend: smc1,
            expectedTokenDigestHex: HelperSession.sha256Hex("raw-memory-token"),
            ownershipNotifier: guardian1,
            sleepProvider: { _ in }
        )
        let helloOK = await s1.handle(.hello(protocolVersion: 1, token: "raw-memory-token"), clientID: "c1")
        if case .ok = helloOK {} else { Issue.record("Expected digest hello to succeed") }

        let r1 = await s1.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
        if case .error(let e) = r1 {
            #expect(e.code == .rollbackFailed)
        } else {
            Issue.record("Expected rollbackFailed when ambiguous manual write cannot be verified back to Auto")
        }
        #expect(await s1.currentOwnedFans == [0])
        #expect(guardian1.getHistory().last == [0])

        // 2. Ambiguous throw in testFan where Auto rollback succeeds -> confirms Auto and clears ownership
        let guardian2 = RecordingOwnershipNotifier()
        let smc2 = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
        smc2.ambiguousFailNextModeWrite = true
        let s2 = HelperSession(
            backend: smc2,
            expectedTokenDigestHex: HelperSession.sha256Hex("tok2"),
            ownershipNotifier: guardian2,
            sleepProvider: { _ in }
        )
        _ = await s2.handle(.hello(protocolVersion: 1, token: "tok2"), clientID: "c1")
        let r2 = await s2.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 5), clientID: "c1")
        if case .testFanResult(let outcome) = r2 {
            #expect(outcome.autoConfirmed == true)
            #expect(outcome.errorMessage != nil)
        } else {
            Issue.record("Expected testFanResult reporting error + confirmed Auto rollback")
        }
        #expect(try smc2.readFans()[0].mode == .auto)
        #expect(await s2.currentOwnedFans.isEmpty)
        #expect(guardian2.getHistory().last == [])
    }

    @Test("HelperSession shutdown permanently blocks further writes and releases owned fans")
    func sessionShutdownPreventsReapply() async throws {
        let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
        let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        #expect(try smc.readFans()[0].mode == .manual)

        let outcome = await session.shutdown()
        #expect(outcome.allConfirmedAuto)
        #expect(try smc.readFans()[0].mode == .auto)

        // Subsequent requests after shutdown must be rejected without writing
        let after = await session.handle(.setManual(fanIndex: 0, rpm: 3000), clientID: "c1")
        if case .error(let err) = after {
            #expect(err.code == .disconnected)
        } else {
            Issue.record("Expected disconnected error after shutdown")
        }
        #expect(try smc.readFans()[0].mode == .auto)
    }

    @Test("HelperSession rejects invalid/NaN/unknown hardware readings on readFans and auto verification")
    func helperRejectsInvalidHardwareReadings() async {
        let badFan = FanReading(index: 0, name: "Fan 0", actualRPM: .nan, minRPM: 1199, maxRPM: 7199, targetRPM: 1199, mode: .unknown)
        let smc = SimulatedSMC(fans: [badFan])
        let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        let readResp = await session.handle(.readFans, clientID: "c1")
        if case .error(let err) = readResp {
            #expect(err.code == .hardwareReadFailed)
        } else {
            Issue.record("Expected hardwareReadFailed for NaN/unknown fan reading")
        }

        let setResp = await session.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
        if case .error(let err) = setResp {
            #expect(err.code == .hardwareReadFailed)
        } else {
            Issue.record("Expected hardwareReadFailed when attempting manual on invalid fan")
        }
    }

    @Test("SMCFanDecoder validates FNum strictly, supports 0/1/2 fans, actual 0 or below min, lowercase F<n>md, mode 3, and rejects ambiguous/malformed/transient errors")
    func smcFanDecoderSyntheticFixtures() throws {
        // 1. Zero fans (FNum = 0 and FNum absent)
        let zeroTable = SyntheticSMCKeyTable(entries: ["FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 0))])
        #expect(try SMCFanDecoder.decodeFans(from: zeroTable).isEmpty)
        let absentTable = SyntheticSMCKeyTable(entries: [:])
        #expect(try SMCFanDecoder.decodeFans(from: absentTable).isEmpty)

        // 2. Malformed FNum (flt with huge value or ui8 > 10) must throw without trapping
        let floatFNum = SyntheticSMCKeyTable(entries: ["FNum": .value(SyntheticSMCKeyTable.fltKey("FNum", value: 1e30))])
        #expect(throws: SMCError.self) { _ = try SMCFanDecoder.decodeFans(from: floatFNum) }
        let hugeFNum = SyntheticSMCKeyTable(entries: ["FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 25))])
        #expect(throws: SMCError.self) { _ = try SMCFanDecoder.decodeFans(from: hugeFNum) }

        // 3. Two fans with distinct limits, lowercase F0md/F1md, actual 0 and slightly below min OK
        let twoFanLower = SyntheticSMCKeyTable(entries: [
            "FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 2)),
            "F0Ac": .value(SyntheticSMCKeyTable.fltKey("F0Ac", value: 0.0)),
            "F0Mn": .value(SyntheticSMCKeyTable.fltKey("F0Mn", value: 1350.0)),
            "F0Mx": .value(SyntheticSMCKeyTable.fltKey("F0Mx", value: 5349.0)),
            "F0Tg": .value(SyntheticSMCKeyTable.fltKey("F0Tg", value: 1350.0)),
            "F0md": .value(SyntheticSMCKeyTable.ui8Key("F0md", value: 0)),
            "F1Ac": .value(SyntheticSMCKeyTable.fltKey("F1Ac", value: 1349.0)),
            "F1Mn": .value(SyntheticSMCKeyTable.fltKey("F1Mn", value: 1350.0)),
            "F1Mx": .value(SyntheticSMCKeyTable.fltKey("F1Mx", value: 5777.0)),
            "F1Tg": .value(SyntheticSMCKeyTable.fltKey("F1Tg", value: 1350.0)),
            "F1md": .value(SyntheticSMCKeyTable.ui8Key("F1md", value: 0)),
        ])
        let fans = try SMCFanDecoder.decodeFans(from: twoFanLower)
        #expect(fans.count == 2)
        #expect(fans[0].actualRPM == 0.0 && fans[0].maxRPM == 5349.0 && fans[0].modeKeySpelling == .lowerMd && fans[0].isControllable)
        #expect(fans[1].actualRPM == 1349.0 && fans[1].maxRPM == 5777.0 && fans[1].modeKeySpelling == .lowerMd && fans[1].isControllable)

        // 4. Ambiguous mode keys (both F0Md and F0md exist) -> monitoring only, never controllable
        let ambiguous = SyntheticSMCKeyTable(entries: [
            "FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 1)),
            "F0Ac": .value(SyntheticSMCKeyTable.fltKey("F0Ac", value: 1500.0)),
            "F0Mn": .value(SyntheticSMCKeyTable.fltKey("F0Mn", value: 1200.0)),
            "F0Mx": .value(SyntheticSMCKeyTable.fltKey("F0Mx", value: 6000.0)),
            "F0Tg": .value(SyntheticSMCKeyTable.fltKey("F0Tg", value: 1500.0)),
            "F0Md": .value(SyntheticSMCKeyTable.ui8Key("F0Md", value: 0)),
            "F0md": .value(SyntheticSMCKeyTable.ui8Key("F0md", value: 0)),
        ])
        let ambigFans = try SMCFanDecoder.decodeFans(from: ambiguous)
        #expect(ambigFans.count == 1)
        #expect(ambigFans[0].isControllable == false)
        #expect(ambigFans[0].modeKeySpelling == nil)
        #expect(ambigFans[0].mode == .unknown)
        #expect(ambigFans[0].controlUnsupportedReason?.contains("Ambiguous") == true)

        // 5. Transient IOKit error on F0Md must NEVER fall back to F0md
        let transientErr = SyntheticSMCKeyTable(entries: [
            "FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 1)),
            "F0Ac": .value(SyntheticSMCKeyTable.fltKey("F0Ac", value: 1500.0)),
            "F0Mn": .value(SyntheticSMCKeyTable.fltKey("F0Mn", value: 1200.0)),
            "F0Mx": .value(SyntheticSMCKeyTable.fltKey("F0Mx", value: 6000.0)),
            "F0Tg": .value(SyntheticSMCKeyTable.fltKey("F0Tg", value: 1500.0)),
            "F0Md": .error(.readFailed(key: "F0Md", code: -536870212)),
            "F0md": .value(SyntheticSMCKeyTable.ui8Key("F0md", value: 0)),
        ])
        #expect(throws: SMCError.self) { _ = try SMCFanDecoder.decodeFans(from: transientErr) }

        // 6. System-reserved mode 3 -> valid monitoring reading, NOT controllable
        let mode3Table = SyntheticSMCKeyTable(entries: [
            "FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 1)),
            "F0Ac": .value(SyntheticSMCKeyTable.fltKey("F0Ac", value: 1850.0)),
            "F0Mn": .value(SyntheticSMCKeyTable.fltKey("F0Mn", value: 1200.0)),
            "F0Mx": .value(SyntheticSMCKeyTable.fltKey("F0Mx", value: 6200.0)),
            "F0Tg": .value(SyntheticSMCKeyTable.fltKey("F0Tg", value: 1850.0)),
            "F0Md": .value(SyntheticSMCKeyTable.ui8Key("F0Md", value: 3)),
        ])
        let mode3Fans = try SMCFanDecoder.decodeFans(from: mode3Table)
        #expect(mode3Fans.count == 1)
        #expect(mode3Fans[0].mode == .systemReserved)
        #expect(mode3Fans[0].actualRPM == 1850.0)
        #expect(mode3Fans[0].isValid == true)
        #expect(mode3Fans[0].isControllable == false)
        #expect(mode3Fans[0].controlUnsupportedReason?.contains("mode 3") == true)

        // 7. Malformed mode type (ui16/2) and unsupported target type (ui16/2) -> monitoring only
        let badFormatTable = SyntheticSMCKeyTable(entries: [
            "FNum": .value(SyntheticSMCKeyTable.ui8Key("FNum", value: 1)),
            "F0Ac": .value(SyntheticSMCKeyTable.fltKey("F0Ac", value: 1400.0)),
            "F0Mn": .value(SyntheticSMCKeyTable.fltKey("F0Mn", value: 1200.0)),
            "F0Mx": .value(SyntheticSMCKeyTable.fltKey("F0Mx", value: 6000.0)),
            "F0Tg": .value(SMCRawValue(key: "F0Tg", dataType: "ui16", dataSize: 2, bytes: [0x05, 0xDC])),
            "F0Md": .value(SMCRawValue(key: "F0Md", dataType: "ui16", dataSize: 2, bytes: [0x00, 0x00])),
        ])
        let badFormatFans = try SMCFanDecoder.decodeFans(from: badFormatTable)
        #expect(badFormatFans.count == 1)
        #expect(badFormatFans[0].isControllable == false)
        #expect(badFormatFans[0].targetDataType == nil)
    }

    @Test("Lowercase F0md pinned across manual/readback/Auto/guardian; mode 3 rejected; rollback works when unrelated fan fails; Test Fan aborts on read failure or target/mode tamper")
    func helperLowercaseMode3UnrelatedFailureAndTestFanTamper() async throws {
        // 1. Lowercase F0md end-to-end with guardian spelling notification
        let guardian = RecordingOwnershipNotifier()
        let lowerFan = FanReading(
            index: 0, name: "Left Fan", actualRPM: 1352, minRPM: 1350, maxRPM: 5349, targetRPM: 1350,
            mode: .auto, modeKeySpelling: .lowerMd, targetDataType: "flt "
        )
        let smcLower = SimulatedSMC(fans: [lowerFan])
        let sLower = HelperSession(backend: smcLower, expectedToken: "tok", ownershipNotifier: guardian, sleepProvider: { _ in })
        _ = await sLower.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        let setResp = await sLower.handle(.setManual(fanIndex: 0, rpm: 2800), clientID: "c1")
        if case .ok = setResp {} else { Issue.record("Expected lowercase F0md setManual to succeed") }
        #expect(guardian.getSpellingHistory().last == [0: .lowerMd])
        #expect(smcLower.getWriteLog().first?.modeKey == "F0md")

        let relResp = await sLower.handle(.releaseAll, clientID: "c1")
        if case .releaseResult(let out) = relResp { #expect(out.allConfirmedAuto) } else { Issue.record("Expected releaseAll ok") }
        #expect(smcLower.getWriteLog().last?.modeKey == "F0md")

        // 2. Mode 3 rejected with unsupportedHardware and zero writes
        let mode3Fan = FanReading(index: 0, name: "Fan 0", actualRPM: 1600, minRPM: 1200, maxRPM: 6000, targetRPM: 1600, mode: .systemReserved)
        let smcMode3 = SimulatedSMC(fans: [mode3Fan])
        let sMode3 = HelperSession(backend: smcMode3, expectedToken: "tok", sleepProvider: { _ in })
        _ = await sMode3.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        if case .error(let e) = await sMode3.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1") {
            #expect(e.code == .unsupportedHardware)
        } else {
            Issue.record("Expected unsupportedHardware for mode 3 setManual")
        }
        if case .error(let e) = await sMode3.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 5), clientID: "c1") {
            #expect(e.code == .unsupportedHardware)
        } else {
            Issue.record("Expected unsupportedHardware for mode 3 testFan")
        }
        #expect(smcMode3.getWriteLog().isEmpty)

        // 3. Rollback of owned fan 0 succeeds even when unrelated fan 1 telemetry fails
        let smcTwo = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto), makeFan(index: 1, mode: .auto)])
        let sTwo = HelperSession(backend: smcTwo, expectedToken: "tok", sleepProvider: { _ in })
        _ = await sTwo.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        _ = await sTwo.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1")
        smcTwo.failReadFanIndices = [1]
        if case .releaseResult(let out) = await sTwo.handle(.releaseAll, clientID: "c1") {
            #expect(out.allConfirmedAuto == true)
            #expect(out.releasedFans == [0])
        } else {
            Issue.record("Expected releaseAll to confirm fan 0 Auto despite fan 1 read failure")
        }

        // 4. Test Fan aborts and restores Auto on mid-test read failure
        // (read 1 = manual takeover confirmation, read 2 = target readback, read 3 = first sampling tick)
        let clock1 = VirtualClock()
        let smcTestReadFail = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        smcTestReadFail.failReadFanOnCallNumber = 3
        let sTest1 = HelperSession(
            backend: smcTestReadFail,
            expectedToken: "tok",
            nowProvider: { clock1.now() },
            sleepProvider: { dur in clock1.advance(by: dur) }
        )
        _ = await sTest1.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        if case .testFanResult(let out) = await sTest1.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 6), clientID: "c1") {
            #expect(out.autoConfirmed == true)
            #expect(out.errorMessage?.contains("telemetry read failed") == true)
        } else {
            Issue.record("Expected testFanResult with read-failure abort and confirmed Auto")
        }

        // 5. Test Fan aborts and restores Auto on mid-test target tamper
        // (read 1 = manual takeover confirmation, read 2 = target readback, read 3 = first sampling tick)
        let clock2 = VirtualClock()
        let smcTestTamper = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        smcTestTamper.mutateTargetOnReadCount = (callNumber: 3, newTarget: 4500.0)
        let sTest2 = HelperSession(
            backend: smcTestTamper,
            expectedToken: "tok",
            nowProvider: { clock2.now() },
            sleepProvider: { dur in clock2.advance(by: dur) }
        )
        _ = await sTest2.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        if case .testFanResult(let out) = await sTest2.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 6), clientID: "c1") {
            #expect(out.autoConfirmed == true)
            #expect(out.errorMessage?.contains("target changed unexpectedly") == true)
        } else {
            Issue.record("Expected testFanResult with target-tamper abort and confirmed Auto")
        }
    }

    // MARK: - Interruptions and recovery

    @Test("A late failure on an interrupted socket cannot invalidate the next session")
    func socketHandoff() throws {
        var original: [Int32] = [-1, -1]
        var next: [Int32] = [-1, -1]
        try #require(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &original) == 0)
        defer { Darwin.close(original[1]) }
        try #require(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &next) == 0)
        defer { Darwin.close(next[1]) }
        let socket = InterruptibleSocketConnection()
        defer { socket.interrupt() }
        socket.install(fd: original[0])
        #expect(socket.markAuthenticated(fd: original[0]))
        let oldRead = try #require(socket.beginIO())
        // Closing a descriptor drops its kqueue registration. Another concurrent
        // test can reuse the number, but it cannot inherit this watch.
        let queue = Darwin.kqueue()
        try #require(queue >= 0)
        defer { Darwin.close(queue) }
        var watch = kevent64_s()
        watch.ident = UInt64(oldRead)
        watch.filter = Int16(EVFILT_READ)
        watch.flags = UInt16(EV_ADD | EV_DISABLE)
        let added = Darwin.kevent64(queue, &watch, 1, nil, 0, 0, nil)
        try #require(added == 0)
        socket.interrupt()
        #expect(!SocketPeerLiveness.isPeerAlive(fd: original[1]))
        #expect(socket.beginIO() == nil)

        socket.install(fd: next[0])
        #expect(socket.markAuthenticated(fd: next[0]))
        socket.endIO(fd: oldRead, failed: true)
        #expect(socket.isActive)
        #expect(SocketPeerLiveness.isPeerAlive(fd: next[1]))
        watch.flags = UInt16(EV_DELETE)
        let removed = Darwin.kevent64(queue, &watch, 1, nil, 0, 0, nil)
        let errorCode = errno
        #expect(removed == -1 && (errorCode == ENOENT || errorCode == EBADF))
        socket.interrupt()
        #expect(!SocketPeerLiveness.isPeerAlive(fd: next[1]))
    }

    @Test("Closing the client socket interrupts Test Fan and restores Auto without renewing the lease")
    func testFanDoesNotRenewLeaseFromSelfSamples() async throws {
        // 1. No lease renewal from self-samples
        do {
            let clock = VirtualClock()
            let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                leaseTimeout: .seconds(3),
                nowProvider: { clock.now() },
                sleepProvider: { dur in clock.advance(by: dur) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 6), clientID: "c1")
            #expect(await session.isLeaseExpired() == true)
        }

        // 2. Real Darwin socketpair peer closure during in-flight Test Fan interrupts promptly and restores Auto
        do {
            var fds: [Int32] = [-1, -1]
            #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            let helperFD = fds[0]
            let clientFD = fds[1]
            defer {
                if helperFD >= 0 { Darwin.close(helperFD) }
            }

            let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                peerIsAlive: { SocketPeerLiveness.isPeerAlive(fd: helperFD) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

            let start = ContinuousClock.now
            // Close client end of the socketpair 150ms after starting an 8-second Test Fan
            let closeTask = Task.detached {
                try? await Task.sleep(for: .milliseconds(150))
                Darwin.shutdown(clientFD, SHUT_RDWR)
                Darwin.close(clientFD)
            }

            let resp = await session.handle(
                .testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8),
                clientID: "c1"
            )
            await closeTask.value
            let elapsed = start.duration(to: ContinuousClock.now)

            #expect(elapsed < .seconds(2))
            if case .testFanResult(let outcome) = resp {
                #expect(outcome.autoConfirmed == true)
                #expect(outcome.errorMessage?.contains("disconnected") == true)
            } else {
                Issue.record("Expected testFanResult with disconnect interruption and confirmed Auto")
            }
            #expect(try smc.readFan(index: 0).mode == .auto)
            #expect(await session.currentOwnedFans.isEmpty)
        }

        // 3. Unexpected data from peer fails closed at preflight with zero writes
        do {
            var fds: [Int32] = [-1, -1]
            #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            let helperFD = fds[0]
            let clientFD = fds[1]
            defer {
                Darwin.close(helperFD)
                Darwin.close(clientFD)
            }
            var junk: UInt8 = 0x58
            _ = Darwin.write(clientFD, &junk, 1)

            let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
            let session = HelperSession(
                backend: smc,
                expectedToken: "tok",
                peerIsAlive: { SocketPeerLiveness.isPeerAlive(fd: helperFD) }
            )
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            let resp = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 6), clientID: "c1")
            if case .error(let err) = resp {
                #expect(err.code == .disconnected)
            } else {
                Issue.record("Expected disconnected on unexpected peer bytes at preflight")
            }
            #expect(smc.getWriteLog().isEmpty)
        }
    }

    @Test("Test Fan aborts when targetDataType becomes invalid even if numeric target is unchanged")
    func testFanAbortsOnInvalidTargetFormatWithUnchangedNumericTarget() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        smc.mutateTargetDataTypeOnReadCount = (callNumber: 2, newTargetDataType: nil)
        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
        if case .testFanResult(let out) = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8), clientID: "c1") {
            #expect(out.errorMessage != nil)
            #expect(out.durationSeconds < 4.0)
            #expect(out.autoConfirmed == true)
        } else {
            Issue.record("Expected testFanResult with abort on invalid target format")
        }
    }

    @Test("Auto recovery never writes to system-reserved (mode 3) or unknown mode, and already-Auto is a verified no-op")
    func autoRecoveryNeverWritesToReservedOrUnknownMode() async throws {
        // 1. Controlled fan transitions to system-reserved mode 3 -> ZERO subsequent physical writes, unverified
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
            let writesBefore = smc.getWriteLog().count

            smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 2500, target: 2500, mode: .systemReserved))
            if case .releaseResult(let outcome) = await session.handle(.releaseAll, clientID: "c1") {
                #expect(outcome.allConfirmedAuto == false)
                #expect(outcome.unverifiedFans == [0])
            } else {
                Issue.record("Expected releaseResult")
            }
            #expect(smc.getWriteLog().count == writesBefore)
        }

        // 2. Controlled fan transitions to unknown mode -> ZERO subsequent physical writes, unverified
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
            let writesBefore = smc.getWriteLog().count

            smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 2500, target: 2500, mode: .unknown))
            if case .releaseResult(let outcome) = await session.handle(.releaseAll, clientID: "c1") {
                #expect(outcome.allConfirmedAuto == false)
                #expect(outcome.unverifiedFans == [0])
            } else {
                Issue.record("Expected releaseResult")
            }
            #expect(smc.getWriteLog().count == writesBefore)
        }

        // 3. Owned fan already back in Auto -> verified no-op with ZERO physical writes
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")
            _ = await session.handle(.setManual(fanIndex: 0, rpm: 2500), clientID: "c1")
            let writesBefore = smc.getWriteLog().count

            smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 1200, target: 1199, mode: .auto))
            if case .releaseResult(let outcome) = await session.handle(.releaseAll, clientID: "c1") {
                #expect(outcome.allConfirmedAuto == true)
                #expect(outcome.releasedFans == [0])
            } else {
                Issue.record("Expected releaseResult")
            }
            #expect(smc.getWriteLog().count == writesBefore)
        }
    }

    @Test("The first Auto write is immediate and even a firmware retry respects the five-write limit")
    func retryAfterIgnoredRestore() async throws {
        let clock = VirtualClock()
        let start = clock.now()
        let hardware = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
        let session = HelperSession(backend: hardware, expectedToken: "tok", nowProvider: { clock.now() }) { delay in
            if start.duration(to: clock.now()) < .seconds(1) {
                #expect(hardware.getWriteLog().count <= 5)
            }
            clock.advance(by: delay)
            hardware.ignoreAutoRestoreHardware = false
        }
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c")
        for speed in [2000.0, 2200, 2400] {
            _ = await session.handle(.setManual(fanIndex: 0, rpm: speed), clientID: "c")
        }
        #expect(hardware.getWriteLog().count == 4)
        hardware.ignoreAutoRestoreHardware = true
        let result = await session.releaseOwnedFans()
        #expect(result.allConfirmedAuto)
        #expect(hardware.getWriteLog().suffix(2).map(\.kind) == ["mode:auto", "mode:auto"])
        #expect(start.duration(to: clock.now()) >= .seconds(1))
        #expect(start.duration(to: clock.now()) < .seconds(2))
        #expect(try hardware.readFan(index: 0).mode == .auto)
    }

    @Test("The per-fan rate limit covers mode changes, target updates and immediate Auto")
    func physicalWriteRateLimit() async throws {
        let clock = VirtualClock()
        let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto), makeFan(index: 1, mode: .auto)])
        let session = HelperSession(
            backend: smc,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { dur in clock.advance(by: dur) }
        )
        _ = await session.handle(.hello(protocolVersion: 1, token: "tok"), clientID: "c1")

        // 1. Initial takeover from Auto: 2 physical writes (mode:manual + target)
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2000), clientID: "c1") {} else { Issue.record("Takeover failed") }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 2)

        // 2. Changed target while already manual: 1 physical write ONLY (no redundant mode:manual!) -> total 3
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1") {} else { Issue.record("Update 1 failed") }
        let fan0LogAfter2 = smc.getWriteLog().filter { $0.fanIndex == 0 }
        #expect(fan0LogAfter2.count == 3)
        #expect(fan0LogAfter2.last?.kind == "target")

        // 3. Idempotent no-op: 0 physical writes -> total still 3
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2200), clientID: "c1") {} else { Issue.record("No-op failed") }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 3)

        // 4. Another target update: 1 physical write -> total 4 (reserves 1 slot for immediate Auto restore)
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2400), clientID: "c1") {} else { Issue.record("Update 2 failed") }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 4)

        // 5. Next manual update within same second must be rate-limited (would leave no room for Auto within 5/s)
        if case .error(let e) = await session.handle(.setManual(fanIndex: 0, rpm: 2600), clientID: "c1") {
            #expect(e.code == .rateLimited)
        } else {
            Issue.record("Expected rateLimited before exhausting safety Auto slot")
        }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 4)

        // 6. Distinct fan 1 is NOT blocked by fan 0's rate limit
        if case .ok = await session.handle(.setManual(fanIndex: 1, rpm: 2500), clientID: "c1") {} else { Issue.record("Fan 1 should not be rate-limited") }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 1 }.count == 2)

        // 7. Immediate Auto restore on fan 0 is NEVER throttled and total physical writes in 1s window stays <= 5
        if case .ok = await session.handle(.setAuto(fanIndex: 0), clientID: "c1") {} else { Issue.record("Immediate Auto restore must succeed") }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 5)

        // 8. Subsecond Auto -> Manual within same window is blocked because window already has 5 physical writes
        if case .error(let e) = await session.handle(.setManual(fanIndex: 0, rpm: 2800), clientID: "c1") {
            #expect(e.code == .rateLimited)
        } else {
            Issue.record("Expected subsecond Auto->Manual to be rate-limited")
        }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 5)

        // 9. Release fan 1 so ownedFanSpellings is empty, then Test Fan takeover on fan 0 is still rate-limited within the same window (zero writes)
        _ = await session.handle(.setAuto(fanIndex: 1), clientID: "c1")
        if case .error(let e) = await session.handle(.testFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 5), clientID: "c1") {
            #expect(e.code == .rateLimited)
        } else {
            Issue.record("Expected Test Fan to respect physical write rate limit")
        }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 5)

        // 10. Rolling time window: advance 1.1s -> takeover (2 writes) succeeds again
        clock.advance(by: .milliseconds(1100))
        if case .ok = await session.handle(.setManual(fanIndex: 0, rpm: 2800), clientID: "c1") {} else {
            Issue.record("Expected takeover after rolling window expiry to succeed")
        }
        #expect(smc.getWriteLog().filter { $0.fanIndex == 0 }.count == 7)
    }

    @Test("Production launch command uses TN2065 background pattern without nohup, validates inputs, and maps errors safely")
    func productionLaunchCommandValidationAndErrorMapping() throws {
        let validHash = String(repeating: "a", count: 64)
        let validDigest = String(repeating: "b", count: 64)
        let validStage = "/var/run/nativefans-\(String(repeating: "c", count: 32))"
        let validSock = "\(validStage)/ctl.sock"

        let cmd = try HelperLaunchScript.buildAuthorizedLaunchCommand(
            helperPath: "/Applications/Native Fans.app/Contents/Library/LaunchServices/NativeFansHelper",
            pinnedSHA256: validHash,
            stageDir: validStage,
            socketPath: validSock,
            clientUID: 501,
            clientPID: 12345,
            tokenDigest: validDigest
        )

        #expect(!cmd.contains("nohup"))
        #expect(!cmd.contains("\n"))
        #expect(cmd.contains("trap '' HUP"))
        #expect(cmd.contains("</dev/null >/dev/null 2>&1 &"))
        #expect(cmd.contains("/usr/sbin/chown root:wheel"))
        #expect(cmd.contains("/bin/chmod 711"))
        #expect(cmd.contains("/bin/chmod 700"))
        #expect(cmd.contains("/usr/bin/shasum -a 256"))
        #expect(cmd.contains("'--token-digest' '\(validDigest)'"))

        // Verify syntax with `/bin/sh -n`
        let syntaxCheck = Process()
        syntaxCheck.executableURL = URL(fileURLWithPath: "/bin/sh")
        syntaxCheck.arguments = ["-n", "-c", cmd]
        try syntaxCheck.run()
        syntaxCheck.waitUntilExit()
        #expect(syntaxCheck.terminationStatus == 0)

        // Reject unsafe paths, non-production stage dirs, bad digests, and invalid PIDs
        #expect(throws: HelperError.self) {
            _ = try HelperLaunchScript.buildAuthorizedLaunchCommand(
                helperPath: "/tmp/bad'path",
                pinnedSHA256: validHash,
                stageDir: validStage,
                socketPath: validSock,
                clientUID: 501,
                clientPID: 12345,
                tokenDigest: validDigest
            )
        }
        #expect(throws: HelperError.self) {
            _ = try HelperLaunchScript.buildAuthorizedLaunchCommand(
                helperPath: "/tmp/helper",
                pinnedSHA256: validHash,
                stageDir: "/tmp/not-var-run",
                socketPath: "/tmp/not-var-run/ctl.sock",
                clientUID: 501,
                clientPID: 12345,
                tokenDigest: validDigest
            )
        }
        #expect(throws: HelperError.self) {
            _ = try HelperLaunchScript.buildAuthorizedLaunchCommand(
                helperPath: "/tmp/helper",
                pinnedSHA256: validHash,
                stageDir: validStage,
                socketPath: validSock,
                clientUID: 501,
                clientPID: 0,
                tokenDigest: validDigest
            )
        }

        // Error mapping stays sanitized and preserves distinct failure reasons
        #expect(HelperLaunchScript.mapAuthorizationError(errorNumber: -128).code == .cancelledByUser)
        #expect(HelperLaunchScript.mapAuthorizationError(errorNumber: HelperLaunchScript.exitCodeDigestMismatch).code == .integrityCheckFailed)
        #expect(HelperLaunchScript.mapAuthorizationError(errorNumber: HelperLaunchScript.exitCodeEarlyExit).code == .helperNotRunning)
        #expect(HelperLaunchScript.mapAuthorizationError(errorNumber: HelperLaunchScript.exitCodeSetupFailed).code == .helperNotRunning)
        let unknown = HelperLaunchScript.mapAuthorizationError(errorNumber: 42)
        #expect(unknown.code == .helperNotRunning)
        #expect(unknown.message.contains("42"))
        #expect(!unknown.message.contains(validDigest))
    }

    @Test("Launch validation checks literal bytes inside combined characters without interpreting the command")
    func productionLaunchValidatesLiteralBytes() throws {
        let stage = "/var/run/nativefans-" + String(repeating: "1", count: 32)
        let digest = String(repeating: "c", count: 64)
        func build(_ path: String) throws -> String {
            try HelperLaunchScript.buildAuthorizedLaunchCommand(
                helperPath: path, pinnedSHA256: digest, stageDir: stage,
                socketPath: stage + "/ctl.sock", clientUID: 501, clientPID: 1234,
                tokenDigest: digest
            )
        }

        // No rejected input is sent to AppleScript or a shell.
        for byte: UInt8 in [0, 9, 10, 13, 34, 36, 39, 92, 96, 127] {
            let name = "Fan" + String(Unicode.Scalar(byte)) + "\u{0301} Control"
            let path = "/Applications/\(name).app/Contents/Helper"
            #expect(!HelperLaunchScript.isSafeAbsolutePath(path))
            #expect(throws: HelperError.self) { _ = try build(path) }
            #expect(throws: HelperError.self) {
                _ = try HelperLaunchScript.buildBackgroundLaunchAndWaitSnippet(
                    executablePath: stage + "/bin/helper", arguments: [name],
                    stageDir: stage, socketPath: stage + "/ctl.sock"
                )
            }
        }
        #expect(!HelperLaunchScript.isHexString(digest + "\u{0301}", length: 64))
        #expect(!HelperLaunchScript.isValidProductionStageDir(stage + "\u{0301}"))
        #expect(HelperLaunchScript.isValidProductionStageDir(stage))
        let source = "/Applications/Cafe\u{0301} 風.app/Contents/Helper"
        let command = try build(source)
        #expect(command.utf8.allSatisfy { $0 < 128 })
        #expect(!command.contains(source))
        #expect(command.contains(Data(source.utf8).base64EncodedString()))
    }

    @Test("Production launch snippet starts nonprivileged dummy subprocess that binds socket, survives parent exit, and cleans up on early exit or setup failure")
    func productionLaunchSnippetEndToEndNonPrivileged() throws {
        // Use a short base directory under /tmp so Unix socket paths stay well below sun_path (104 bytes)
        let rootDir = URL(fileURLWithPath: "/tmp/nf-lt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        func runShell(_ cmd: String) throws -> (status: Int32, stdout: Data, stderr: Data, elapsed: Duration) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", cmd]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            let start = ContinuousClock.now
            try proc.run()
            // Reading stdout/stderr to EOF proves the background child did not inherit
            // the shell's stdout/stderr pipes (Apple TN2065 requirement for `do shell script`).
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, outData, errData, start.duration(to: ContinuousClock.now))
        }

        func sha256File(_ url: URL) throws -> String {
            let data = try Data(contentsOf: url)
            return HelperSession.sha256Hex(String(decoding: data, as: UTF8.self))
        }

        // 1. Happy path: dummy subprocess binds Unix socket, survives /bin/sh exit, serves one client, then exits cleanly
        let okDummy = rootDir.appendingPathComponent("Cafe\u{0301} 風.py")
        let okScript = """
        #!/usr/bin/python3
        import os, signal, socket, sys
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        sock_path = sys.argv[sys.argv.index('--socket') + 1]
        pid_path = sys.argv[sys.argv.index('--pid-file') + 1]
        with open(pid_path, 'w') as f:
            f.write(str(os.getpid()))
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(sock_path)
        s.listen(1)
        s.settimeout(6.0)
        try:
            conn, _ = s.accept()
            conn.sendall(b'OK\\n')
            conn.close()
        finally:
            s.close()
            try:
                os.unlink(sock_path)
            except OSError:
                pass
        """
        try okScript.write(to: okDummy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: okDummy.path)
        let okHash = try sha256File(okDummy)

        let okStage = rootDir.appendingPathComponent("stage-ok").path
        let okBin = "\(okStage)/bin"
        let okStagedHelper = "\(okBin)/helper"
        let okSock = "\(okStage)/ctl.sock"
        let okPidFile = rootDir.appendingPathComponent("dummy.pid").path

        let okSetup = try HelperLaunchScript.buildStagingCommands(
            helperPath: okDummy.path,
            pinnedSHA256: okHash,
            stageDir: okStage,
            binDir: okBin,
            stagedHelper: okStagedHelper,
            chownRoot: false
        )
        let okLaunch = try HelperLaunchScript.buildBackgroundLaunchAndWaitSnippet(
            executablePath: okStagedHelper,
            arguments: ["--socket", okSock, "--pid-file", okPidFile],
            stageDir: okStage,
            socketPath: okSock,
            maxWaitIterations: 40
        )

        // A missing process status is inconclusive. It must not trigger a blocking
        // wait or remove the stage from a healthy child still awaiting its client.
        let unavailableStatus = okLaunch.replacingOccurrences(of: "/bin/ps", with: "/usr/bin/false")
        let okResult = try runShell("\(okSetup); \(unavailableStatus)")
        try #require(okResult.status == 0 && FileManager.default.fileExists(atPath: okSock))
        #expect(okResult.stdout.isEmpty)
        #expect(okResult.stderr.isEmpty)
        #expect(okResult.elapsed < .seconds(4))

        // Dummy subprocess survived parent /bin/sh exit and accepts a real Unix socket connection
        let dummyPID = pid_t(try String(contentsOfFile: okPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        #expect(dummyPID > 0)
        #expect(kill(dummyPID, 0) == 0)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        _ = okSock.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { dst in
                strncpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, maxLen)
            }
        }
        let connRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connRC == 0)
        let peerCheck = SocketPeerAuth.verifyPeerUID(fd: fd, expectedUID: getuid())
        #expect(peerCheck.ok)

        var buf = [UInt8](repeating: 0, count: 16)
        let readCount = Darwin.read(fd, &buf, buf.count)
        Darwin.close(fd)
        #expect(readCount == 3)
        #expect(String(bytes: buf.prefix(max(0, readCount)), encoding: .utf8) == "OK\n")

        // Verify dummy subprocess exits cleanly with no orphan left behind
        let exitDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < exitDeadline && kill(dummyPID, 0) == 0 {
            usleep(20_000)
        }
        #expect(kill(dummyPID, 0) != 0)

        // 2. Confirmed early exit: dummy exits immediately without binding socket -> exit 92 + stage cleaned up
        let failDummy = rootDir.appendingPathComponent("dummy_fail.sh")
        let failScript = "#!/bin/sh\nexit 7\n"
        try failScript.write(to: failDummy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failDummy.path)
        let failHash = try sha256File(failDummy)

        let failStage = rootDir.appendingPathComponent("stage-fail").path
        let failBin = "\(failStage)/bin"
        let failStagedHelper = "\(failBin)/helper"
        let failSock = "\(failStage)/ctl.sock"

        let failSetup = try HelperLaunchScript.buildStagingCommands(
            helperPath: failDummy.path,
            pinnedSHA256: failHash,
            stageDir: failStage,
            binDir: failBin,
            stagedHelper: failStagedHelper,
            chownRoot: false
        )
        let failLaunch = try HelperLaunchScript.buildBackgroundLaunchAndWaitSnippet(
            executablePath: failStagedHelper,
            arguments: ["--socket", failSock],
            stageDir: failStage,
            socketPath: failSock,
            maxWaitIterations: 40
        )

        let failResult = try runShell("\(failSetup); \(failLaunch)")
        #expect(failResult.status == Int32(HelperLaunchScript.exitCodeEarlyExit))
        #expect(failResult.stdout.isEmpty)
        #expect(failResult.stderr.isEmpty)
        #expect(failResult.elapsed < .seconds(2))
        #expect(!FileManager.default.fileExists(atPath: failStage))

        // 3. Verified setup failure (digest mismatch) -> exit 91 + newly-created stage cleaned up
        let mismatchStage = rootDir.appendingPathComponent("stage-mismatch").path
        let mismatchSetup = try HelperLaunchScript.buildStagingCommands(
            helperPath: failDummy.path,
            pinnedSHA256: String(repeating: "0", count: 64),
            stageDir: mismatchStage,
            binDir: "\(mismatchStage)/bin",
            stagedHelper: "\(mismatchStage)/bin/helper",
            chownRoot: false
        )
        let mismatchResult = try runShell(mismatchSetup)
        #expect(mismatchResult.status == Int32(HelperLaunchScript.exitCodeDigestMismatch))
        #expect(mismatchResult.stdout.isEmpty)
        #expect(mismatchResult.stderr.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mismatchStage))

        // 4. Pre-existing stage directory fails mkdir (exit 94) WITHOUT deleting the pre-existing directory
        let existingStage = rootDir.appendingPathComponent("stage-existing")
        try FileManager.default.createDirectory(at: existingStage, withIntermediateDirectories: true)
        let sentinel = existingStage.appendingPathComponent("keep")
        try "live".write(to: sentinel, atomically: true, encoding: .utf8)
        let existingSetup = try HelperLaunchScript.buildStagingCommands(
            helperPath: failDummy.path,
            pinnedSHA256: failHash,
            stageDir: existingStage.path,
            binDir: "\(existingStage.path)/bin",
            stagedHelper: "\(existingStage.path)/bin/helper",
            chownRoot: false
        )
        let existingResult = try runShell(existingSetup)
        #expect(existingResult.status == Int32(HelperLaunchScript.exitCodeSetupFailed))
        #expect(FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test("SocketPeerAuth enforces real macOS same-user UID and PID checks via getpeereid and LOCAL_PEERPID")
    func socketPeerAuthVerifiesRealSameUserUIDAndPID() throws {
        let sockPath = "/tmp/nf-pa-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }

        let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFD >= 0)
        defer { Darwin.close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        _ = sockPath.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { dst in
                strncpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, maxLen)
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(serverFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(listen(serverFD, 1) == 0)

        let clientFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(clientFD >= 0)
        defer { Darwin.close(clientFD) }

        let connRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(clientFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connRC == 0)

        let acceptedFD = Darwin.accept(serverFD, nil, nil)
        #expect(acceptedFD >= 0)
        defer { Darwin.close(acceptedFD) }

        let myUID = getuid()
        let myPID = getpid()

        let uidOK = SocketPeerAuth.verifyPeerUID(fd: clientFD, expectedUID: myUID)
        #expect(uidOK.ok)
        #expect(uidOK.peerUID == myUID)

        let uidWrong = SocketPeerAuth.verifyPeerUID(fd: clientFD, expectedUID: myUID &+ 1)
        #expect(!uidWrong.ok)
        #expect(uidWrong.peerUID == myUID)

        #expect(SocketPeerAuth.verifyPeer(fd: acceptedFD, expectedUID: myUID, expectedPID: myPID))
        #expect(!SocketPeerAuth.verifyPeer(fd: acceptedFD, expectedUID: myUID, expectedPID: myPID + 1))
        #expect(!SocketPeerAuth.verifyPeer(fd: acceptedFD, expectedUID: myUID &+ 1, expectedPID: myPID))
        #expect(!SocketPeerAuth.verifyPeer(fd: acceptedFD, expectedUID: myUID, expectedPID: 0))
    }
}
