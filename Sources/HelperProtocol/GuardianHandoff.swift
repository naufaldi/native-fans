import Foundation
import Darwin
import SMCKit

/// Complete ownership and rolling write-budget state handed off from the session helper
/// to its same-binary crash guardian over the private pipe.
public struct GuardianStateSnapshot: Sendable, Equatable {
    public let ownedFans: [Int: FanModeKeySpelling]
    /// Unexpired physical write counts in the current rolling 1-second window per fan index,
    /// including any imminent write about to be attempted.
    public let recentWriteCounts: [Int: Int]

    public init(ownedFans: [Int: FanModeKeySpelling], recentWriteCounts: [Int: Int] = [:]) {
        self.ownedFans = ownedFans
        self.recentWriteCounts = recentWriteCounts
    }
}

/// Small, typed, fixed-size binary frame exchanged strictly between the two same-binary
/// helper peers (session helper -> crash guardian) over the private atomic pipe.
///
/// Layout (30 bytes total, little-endian, well below POSIX PIPE_BUF = 512):
/// - `magic` (4 bytes): `0x4E464732` ("NFG2")
/// - `ownedMask` (8 bytes): bit `i` set iff fan `i` is owned by this session
/// - `lowerMdMask` (8 bytes): bit `i` set iff fan `i` uses verified lowercase `F<i>md` (0 = `F<i>Md`)
/// - `recentWriteCounts` (10 bytes): per-fan unexpired physical write count (including imminent attempt)
public struct GuardianStateFrame: Sendable, Equatable {
    public static let frameMagic: UInt32 = 0x4E46_4732 // "NFG2"
    public static let fanSlotCount: Int = FanReading.maxSupportedFans
    public static let byteCount: Int = MemoryLayout<UInt32>.size + MemoryLayout<UInt64>.size * 2 + fanSlotCount
    private static let validFanMask: UInt64 = (UInt64(1) << UInt64(fanSlotCount)) - 1

    public let ownedMask: UInt64
    public let lowerMdMask: UInt64
    public let recentWriteCounts: [UInt8]

    public static let empty = GuardianStateFrame(
        ownedMask: 0,
        lowerMdMask: 0,
        recentWriteCounts: [UInt8](repeating: 0, count: fanSlotCount)
    )

    public init(ownedMask: UInt64, lowerMdMask: UInt64, recentWriteCounts: [UInt8]) {
        self.ownedMask = ownedMask & Self.validFanMask
        self.lowerMdMask = lowerMdMask & self.ownedMask
        var normalized = [UInt8](repeating: 0, count: Self.fanSlotCount)
        for i in 0..<min(recentWriteCounts.count, Self.fanSlotCount) {
            normalized[i] = recentWriteCounts[i]
        }
        self.recentWriteCounts = normalized
    }

    public init(snapshot: GuardianStateSnapshot) {
        var ownedMask: UInt64 = 0
        var lowerMdMask: UInt64 = 0
        for (idx, spelling) in snapshot.ownedFans where idx >= 0 && idx < Self.fanSlotCount {
            let bit = UInt64(1) << UInt64(idx)
            ownedMask |= bit
            if spelling == .lowerMd {
                lowerMdMask |= bit
            }
        }
        var counts = [UInt8](repeating: 0, count: Self.fanSlotCount)
        for (idx, count) in snapshot.recentWriteCounts where idx >= 0 && idx < Self.fanSlotCount {
            counts[idx] = UInt8(clamping: max(0, count))
        }
        self.init(ownedMask: ownedMask, lowerMdMask: lowerMdMask, recentWriteCounts: counts)
    }

    public var snapshot: GuardianStateSnapshot {
        var owned: [Int: FanModeKeySpelling] = [:]
        var counts: [Int: Int] = [:]
        for idx in 0..<Self.fanSlotCount {
            let bit = UInt64(1) << UInt64(idx)
            if (ownedMask & bit) != 0 {
                owned[idx] = (lowerMdMask & bit) != 0 ? .lowerMd : .upperMd
            }
            let count = Int(recentWriteCounts[idx])
            if count > 0 {
                counts[idx] = count
            }
        }
        return GuardianStateSnapshot(ownedFans: owned, recentWriteCounts: counts)
    }

    public func encodeLittleEndian() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.byteCount)
        var leMagic = Self.frameMagic.littleEndian
        var leOwned = ownedMask.littleEndian
        var leLower = lowerMdMask.littleEndian
        withUnsafeBytes(of: &leMagic) { src in
            for i in 0..<4 { bytes[i] = src[i] }
        }
        withUnsafeBytes(of: &leOwned) { src in
            for i in 0..<8 { bytes[4 + i] = src[i] }
        }
        withUnsafeBytes(of: &leLower) { src in
            for i in 0..<8 { bytes[12 + i] = src[i] }
        }
        for i in 0..<Self.fanSlotCount {
            bytes[20 + i] = recentWriteCounts[i]
        }
        return bytes
    }

    public static func decodeLittleEndian(_ bytes: [UInt8]) -> GuardianStateFrame? {
        guard bytes.count == Self.byteCount else { return nil }
        var leMagic: UInt32 = 0
        var leOwned: UInt64 = 0
        var leLower: UInt64 = 0
        withUnsafeMutableBytes(of: &leMagic) { dst in
            for i in 0..<4 { dst[i] = bytes[i] }
        }
        let magic = UInt32(littleEndian: leMagic)
        guard magic == Self.frameMagic else { return nil }

        withUnsafeMutableBytes(of: &leOwned) { dst in
            for i in 0..<8 { dst[i] = bytes[4 + i] }
        }
        withUnsafeMutableBytes(of: &leLower) { dst in
            for i in 0..<8 { dst[i] = bytes[12 + i] }
        }
        let ownedMask = UInt64(littleEndian: leOwned)
        let lowerMdMask = UInt64(littleEndian: leLower)
        guard (ownedMask & ~Self.validFanMask) == 0 else { return nil }
        guard (lowerMdMask & ~ownedMask) == 0 else { return nil }

        let counts = Array(bytes[20..<(20 + Self.fanSlotCount)])
        return GuardianStateFrame(ownedMask: ownedMask, lowerMdMask: lowerMdMask, recentWriteCounts: counts)
    }
}

/// Atomic pipe framing helpers with EINTR retry and fail-closed handling for incomplete/malformed frames.
public enum GuardianPipeIO {
    /// Writes one complete fixed-size frame to `fd`, retrying EINTR.
    /// Returns `false` if the pipe is closed/broken or cannot deliver the full frame.
    public static func writeFrame(_ frame: GuardianStateFrame, to fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        let bytes = frame.encodeLittleEndian()
        return bytes.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            var total = 0
            while total < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: total), bytes.count - total)
                if n > 0 {
                    total += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// Reads one exact complete frame from `fd`, retrying EINTR.
    /// Fails closed (returns `nil`) on EOF, incomplete frame, I/O error, or invalid frame encoding.
    public static func readExactFrame(from fd: Int32) -> GuardianStateFrame? {
        guard fd >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: GuardianStateFrame.byteCount)
        var total = 0
        while total < GuardianStateFrame.byteCount {
            let n = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress!.advanced(by: total), GuardianStateFrame.byteCount - total)
            }
            if n > 0 {
                total += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return GuardianStateFrame.decodeLittleEndian(buffer)
    }

    /// Drains complete valid frames until EOF or an incomplete/invalid frame.
    /// Keeps the last valid complete snapshot on incomplete trailing bytes.
    public static func readLastValidFrame(from fd: Int32) -> GuardianStateFrame {
        var lastValid = GuardianStateFrame.empty
        while let frame = readExactFrame(from: fd) {
            lastValid = frame
        }
        return lastValid
    }
}

/// Production pipe-backed OwnershipNotifier used by NativeFansHelper and end-to-end handoff tests.
public final class PipeGuardianNotifier: OwnershipNotifier, @unchecked Sendable {
    private let writeHandle: FileHandle?
    private let rawWriteFD: Int32
    private let closeRawFDOnClose: Bool
    private let lock = NSLock()
    private var isClosed = false

    public init(writeHandle: FileHandle) {
        self.writeHandle = writeHandle
        self.rawWriteFD = writeHandle.fileDescriptor
        self.closeRawFDOnClose = false
        if self.rawWriteFD >= 0 {
            _ = Darwin.fcntl(self.rawWriteFD, F_SETNOSIGPIPE, 1)
        }
    }

    public init(writeFD: Int32, closeOnClose: Bool = true) {
        self.writeHandle = nil
        self.rawWriteFD = writeFD
        self.closeRawFDOnClose = closeOnClose
        if self.rawWriteFD >= 0 {
            _ = Darwin.fcntl(self.rawWriteFD, F_SETNOSIGPIPE, 1)
        }
    }

    public func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else {
            throw HelperError(.hardwareWriteFailed, "Crash guardian pipe is closed.")
        }
        let frame = GuardianStateFrame(snapshot: snapshot)
        guard GuardianPipeIO.writeFrame(frame, to: rawWriteFD) else {
            throw HelperError(.hardwareWriteFailed, "Failed to update crash guardian pipe.")
        }
    }

    /// Closes the guardian pipe. Only clears ownership to 0 when `confirmedAllAuto == true`;
    /// otherwise leaves the last valid snapshot intact so the guardian runs budgeted recovery.
    public func close(confirmedAllAuto: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        if confirmedAllAuto {
            _ = GuardianPipeIO.writeFrame(.empty, to: rawWriteFD)
        }
        if let writeHandle {
            try? writeHandle.close()
        } else if closeRawFDOnClose, rawWriteFD >= 0 {
            Darwin.close(rawWriteFD)
        }
        isClosed = true
    }
}

public struct GuardianRecoveryOutcome: Sendable, Equatable {
    public let restoredFans: [Int]
    public let unverifiedFans: [Int]

    public var allConfirmedAuto: Bool { unverifiedFans.isEmpty }

    public init(restoredFans: [Int], unverifiedFans: [Int]) {
        self.restoredFans = restoredFans
        self.unverifiedFans = unverifiedFans
    }
}

internal enum AutoRecoveryPhase {
    /// Delayed manual takeover may still be pending; early Auto readings are NOT proof until `settleDeadline` elapses cleanly.
    case awaitingAmbiguousSettle(settleDeadline: ContinuousClock.Instant, pollCount: Int)
    /// Hardware was observed in manual mode with matching pinned spelling; eligible to write Auto.
    case observedManual
    /// An Auto write was submitted; observing delayed release before repeating writes.
    case observingRelease(observeDeadline: ContinuousClock.Instant, pollCount: Int)
    /// Hardware reported valid Auto after Manual was observed; confirming stability.
    case confirmingStableAuto(consecutiveAutoReads: Int, confirmDeadline: ContinuousClock.Instant)
}

internal enum AutoRecoveryPreReadDecision {
    case abortUnverified
    case deferTo(phase: AutoRecoveryPhase, nextEligibleTime: ContinuousClock.Instant)
    case verifyFinalRead
    case attemptAutoWrite(becameConfirmedManual: Bool)
}

internal enum AutoRecoveryLogic {
    static let maxAmbiguousSettlePolls = 30
    static let maxReleaseObservePolls = 6

    static func isForbiddenOrMismatched(_ reading: FanReading, expectedSpelling: FanModeKeySpelling) -> Bool {
        reading.mode == .systemReserved
            || reading.mode == .unknown
            || reading.modeKeySpelling != expectedSpelling
            || reading.controlUnsupportedReason != nil
    }

    static func isValidConfirmedAuto(_ reading: FanReading, expectedSpelling: FanModeKeySpelling) -> Bool {
        reading.isValid
            && reading.mode == .auto
            && reading.modeKeySpelling == expectedSpelling
            && reading.controlUnsupportedReason == nil
    }

    static func evaluatePreRead(
        _ preRead: FanReading,
        phase: AutoRecoveryPhase,
        expectedSpelling: FanModeKeySpelling,
        attemptsRemaining: Int,
        now: ContinuousClock.Instant
    ) -> AutoRecoveryPreReadDecision {
        if isForbiddenOrMismatched(preRead, expectedSpelling: expectedSpelling) {
            return .abortUnverified
        }

        switch phase {
        case .awaitingAmbiguousSettle(let settleDeadline, let pollCount):
            if preRead.mode == .manual {
                return attemptsRemaining > 0 ? .attemptAutoWrite(becameConfirmedManual: true) : .abortUnverified
            }
            if isValidConfirmedAuto(preRead, expectedSpelling: expectedSpelling) {
                if now >= settleDeadline && pollCount >= 1 {
                    return .verifyFinalRead
                }
                if pollCount >= maxAmbiguousSettlePolls {
                    return .abortUnverified
                }
                let candidate = now.advanced(by: GuardianRecovery.ambiguousSettlePollInterval)
                let nextPoll = (settleDeadline > now && settleDeadline < candidate) ? settleDeadline : candidate
                return .deferTo(
                    phase: .awaitingAmbiguousSettle(settleDeadline: settleDeadline, pollCount: pollCount + 1),
                    nextEligibleTime: nextPoll
                )
            }
            return .abortUnverified

        case .observingRelease(let observeDeadline, let pollCount):
            if isValidConfirmedAuto(preRead, expectedSpelling: expectedSpelling) {
                return .deferTo(
                    phase: .confirmingStableAuto(
                        consecutiveAutoReads: 1,
                        confirmDeadline: now.advanced(by: GuardianRecovery.stableAutoConfirmDuration)
                    ),
                    nextEligibleTime: now.advanced(by: GuardianRecovery.stableAutoConfirmInterval)
                )
            }
            if preRead.mode == .manual {
                if now < observeDeadline && pollCount < maxReleaseObservePolls {
                    let candidate = now.advanced(by: GuardianRecovery.releaseObservePollInterval)
                    let nextPoll = (observeDeadline > now && observeDeadline < candidate) ? observeDeadline : candidate
                    return .deferTo(
                        phase: .observingRelease(observeDeadline: observeDeadline, pollCount: pollCount + 1),
                        nextEligibleTime: nextPoll
                    )
                }
                // Release did not latch within observation window; attempt was already consumed when Auto was written.
                return attemptsRemaining > 0 ? .attemptAutoWrite(becameConfirmedManual: false) : .abortUnverified
            }
            return .abortUnverified

        case .confirmingStableAuto(let consecutiveReads, let confirmDeadline):
            if preRead.mode == .manual {
                // Caught short-lived stale Auto followed by Manual; attempt was already consumed when Auto was written.
                return attemptsRemaining > 0 ? .attemptAutoWrite(becameConfirmedManual: true) : .abortUnverified
            }
            if isValidConfirmedAuto(preRead, expectedSpelling: expectedSpelling) {
                let nextReads = consecutiveReads + 1
                if nextReads >= GuardianRecovery.stableAutoConfirmSamples || now >= confirmDeadline {
                    return .verifyFinalRead
                }
                return .deferTo(
                    phase: .confirmingStableAuto(consecutiveAutoReads: nextReads, confirmDeadline: confirmDeadline),
                    nextEligibleTime: now.advanced(by: GuardianRecovery.stableAutoConfirmInterval)
                )
            }
            return .abortUnverified

        case .observedManual:
            if isValidConfirmedAuto(preRead, expectedSpelling: expectedSpelling) {
                // Firmware reclaimed Auto during a wait; confirm stability with 0 extra writes.
                return .deferTo(
                    phase: .confirmingStableAuto(
                        consecutiveAutoReads: 1,
                        confirmDeadline: now.advanced(by: GuardianRecovery.stableAutoConfirmDuration)
                    ),
                    nextEligibleTime: now.advanced(by: GuardianRecovery.stableAutoConfirmInterval)
                )
            }
            if preRead.mode == .manual {
                return attemptsRemaining > 0 ? .attemptAutoWrite(becameConfirmedManual: false) : .abortUnverified
            }
            return .abortUnverified
        }
    }

    static func evaluatePostWriteRead(
        _ reading: FanReading?,
        expectedSpelling: FanModeKeySpelling,
        afterWriteNow: ContinuousClock.Instant
    ) -> (abortUnverified: Bool, phase: AutoRecoveryPhase, nextEligibleTime: ContinuousClock.Instant) {
        if let fan = reading {
            if isForbiddenOrMismatched(fan, expectedSpelling: expectedSpelling) {
                return (true, .observedManual, afterWriteNow)
            }
            if isValidConfirmedAuto(fan, expectedSpelling: expectedSpelling) {
                return (
                    false,
                    .confirmingStableAuto(
                        consecutiveAutoReads: 1,
                        confirmDeadline: afterWriteNow.advanced(by: GuardianRecovery.stableAutoConfirmDuration)
                    ),
                    afterWriteNow.advanced(by: GuardianRecovery.stableAutoConfirmInterval)
                )
            }
        }
        return (
            false,
            .observingRelease(
                observeDeadline: afterWriteNow.advanced(by: GuardianRecovery.releaseObserveDuration),
                pollCount: 0
            ),
            afterWriteNow.advanced(by: GuardianRecovery.releaseObservePollInterval)
        )
    }

    static func nextRetryTimeAfterWriteFailure(
        afterWriteNow: ContinuousClock.Instant,
        retryDelay: Duration,
        recentWrites: [ContinuousClock.Instant],
        maxWrites: Int,
        window: Duration
    ) -> ContinuousClock.Instant {
        let retryTime = afterWriteNow.advanced(by: retryDelay)
        if recentWrites.count >= maxWrites, let oldest = recentWrites.first {
            let budgetTime = oldest.advanced(by: window)
            return budgetTime > retryTime ? budgetTime : retryTime
        }
        return retryTime
    }
}

/// Production crash-guardian Auto recovery loop.
/// Conservatively counts inherited unexpired writes at EOF time for the next rolling second,
/// includes every subsequent physical attempt, consumes the per-fan attempt cap once per actual
/// Auto attempt, preserves immediate first Auto when a reserved slot remains without letting
/// exhausted fans block other fans, guards against stale early Auto readings while a delayed
/// manual takeover could still be latching, observes delayed release before repeating writes,
/// confirms stable Auto with a final verification read, and re-checks valid typed ownership
/// and mode/spelling after any wait before writing.
public enum GuardianRecovery {
    public static let defaultMaxAttempts = 4
    public static let defaultRetryDelay: Duration = .milliseconds(150)
    public static let ambiguousTakeoverSettleDuration: Duration = .milliseconds(2000)
    public static let ambiguousSettlePollInterval: Duration = .milliseconds(100)
    public static let releaseObserveDuration: Duration = .milliseconds(300)
    public static let releaseObservePollInterval: Duration = .milliseconds(100)
    public static let stableAutoConfirmDuration: Duration = .milliseconds(300)
    public static let stableAutoConfirmInterval: Duration = .milliseconds(150)
    public static let stableAutoConfirmSamples: Int = 3

    private struct FanRecoveryState {
        let fanIndex: Int
        let spelling: FanModeKeySpelling
        var attemptsRemaining: Int
        var nextEligibleTime: ContinuousClock.Instant
        var phase: AutoRecoveryPhase
    }

    public static func recover(
        frame: GuardianStateFrame,
        backend: any FanHardwareBackend,
        maxAttempts: Int = defaultMaxAttempts,
        retryDelay: Duration = defaultRetryDelay,
        nowProvider: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleepProvider: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> GuardianRecoveryOutcome {
        let snapshot = frame.snapshot
        guard !snapshot.ownedFans.isEmpty else {
            return GuardianRecoveryOutcome(restoredFans: [], unverifiedFans: [])
        }

        let boundedAttempts = max(1, maxAttempts)
        let maxWrites = HelperProtocolConstants.maxWritesPerSecondPerFan
        let window: Duration = .seconds(1)
        let eofInstant = nowProvider()

        var writeTimestamps: [Int: [ContinuousClock.Instant]] = [:]
        for fanIndex in snapshot.ownedFans.keys {
            let inherited = min(max(0, snapshot.recentWriteCounts[fanIndex] ?? 0), maxWrites)
            writeTimestamps[fanIndex] = inherited > 0 ? Array(repeating: eofInstant, count: inherited) : []
        }

        func prune(fanIndex: Int, now: ContinuousClock.Instant) -> [ContinuousClock.Instant] {
            let history = (writeTimestamps[fanIndex] ?? []).filter { $0.duration(to: now) < window }
            writeTimestamps[fanIndex] = history
            return history
        }

        func recordWrite(fanIndex: Int, at instant: ContinuousClock.Instant) {
            var history = prune(fanIndex: fanIndex, now: instant)
            history.append(instant)
            writeTimestamps[fanIndex] = history
        }

        var pending = snapshot.ownedFans
            .sorted { $0.key < $1.key }
            .map {
                FanRecoveryState(
                    fanIndex: $0.key,
                    spelling: $0.value,
                    attemptsRemaining: boundedAttempts,
                    nextEligibleTime: eofInstant,
                    phase: .awaitingAmbiguousSettle(
                        settleDeadline: eofInstant.advanced(by: ambiguousTakeoverSettleDuration),
                        pollCount: 0
                    )
                )
            }

        var restoredFans: [Int] = []
        var unverifiedFans: [Int] = []
        var loopBudget = max(1, pending.count * (boundedAttempts * 14 + 45))

        while !pending.isEmpty && loopBudget > 0 {
            if Task.isCancelled {
                unverifiedFans.append(contentsOf: pending.map(\.fanIndex))
                pending.removeAll()
                break
            }

            loopBudget -= 1
            let now = nowProvider()

            guard let readyIdx = pending.firstIndex(where: { $0.nextEligibleTime <= now }) else {
                guard let earliest = pending.map(\.nextEligibleTime).min() else { break }
                let delay = now.duration(to: earliest)
                if delay > .zero {
                    try? await sleepProvider(delay)
                }
                if Task.isCancelled {
                    unverifiedFans.append(contentsOf: pending.map(\.fanIndex))
                    pending.removeAll()
                    break
                }
                let afterSleep = nowProvider()
                if afterSleep <= now {
                    // Stalled/no-op clock cannot advance past budget, settle, or retry wait; fail closed and bound loop.
                    unverifiedFans.append(contentsOf: pending.map(\.fanIndex))
                    pending.removeAll()
                    break
                }
                continue
            }

            var state = pending[readyIdx]

            // Re-check valid typed ownership after any wait before reading/writing.
            guard snapshot.ownedFans[state.fanIndex] == state.spelling else {
                unverifiedFans.append(state.fanIndex)
                pending.remove(at: readyIdx)
                continue
            }

            let preRead: FanReading
            do {
                preRead = try backend.readFan(index: state.fanIndex)
            } catch {
                state.attemptsRemaining -= 1
                if state.attemptsRemaining <= 0 {
                    unverifiedFans.append(state.fanIndex)
                    pending.remove(at: readyIdx)
                } else {
                    state.nextEligibleTime = nowProvider().advanced(by: retryDelay)
                    pending[readyIdx] = state
                }
                continue
            }

            let decision = AutoRecoveryLogic.evaluatePreRead(
                preRead,
                phase: state.phase,
                expectedSpelling: state.spelling,
                attemptsRemaining: state.attemptsRemaining,
                now: nowProvider()
            )

            switch decision {
            case .abortUnverified:
                unverifiedFans.append(state.fanIndex)
                pending.remove(at: readyIdx)
                continue

            case .deferTo(let nextPhase, let nextTime):
                state.phase = nextPhase
                state.nextEligibleTime = nextTime
                pending[readyIdx] = state
                continue

            case .verifyFinalRead:
                let finalRead: FanReading
                do {
                    finalRead = try backend.readFan(index: state.fanIndex)
                } catch {
                    state.attemptsRemaining -= 1
                    if state.attemptsRemaining <= 0 {
                        unverifiedFans.append(state.fanIndex)
                        pending.remove(at: readyIdx)
                    } else {
                        state.nextEligibleTime = nowProvider().advanced(by: retryDelay)
                        pending[readyIdx] = state
                    }
                    continue
                }
                if AutoRecoveryLogic.isValidConfirmedAuto(finalRead, expectedSpelling: state.spelling) {
                    restoredFans.append(state.fanIndex)
                    pending.remove(at: readyIdx)
                    continue
                }
                if !AutoRecoveryLogic.isForbiddenOrMismatched(finalRead, expectedSpelling: state.spelling),
                   finalRead.mode == .manual,
                   state.attemptsRemaining > 0
                {
                    state.phase = .observedManual
                    state.nextEligibleTime = nowProvider()
                    pending[readyIdx] = state
                    continue
                }
                unverifiedFans.append(state.fanIndex)
                pending.remove(at: readyIdx)
                continue

            case .attemptAutoWrite:
                state.phase = .observedManual
            }

            guard preRead.mode == .manual, state.attemptsRemaining > 0 else {
                unverifiedFans.append(state.fanIndex)
                pending.remove(at: readyIdx)
                continue
            }

            let checkNow = nowProvider()
            let recent = prune(fanIndex: state.fanIndex, now: checkNow)
            if recent.count >= maxWrites, let oldest = recent.first {
                // Defer this exhausted fan without sleeping so other fans keep immediate first Auto.
                state.nextEligibleTime = oldest.advanced(by: window)
                pending[readyIdx] = state
                continue
            }

            // Consume exactly one attempt per actual Auto write (including ignored, throwing, or transient restores).
            state.attemptsRemaining -= 1

            let wroteOK: Bool
            do {
                try backend.setFanMode(index: state.fanIndex, manual: false, spelling: state.spelling, beforeSubmit: {})
                wroteOK = true
            } catch {
                wroteOK = false
            }

            // Submission can follow synchronous key discovery. Include failed or
            // ambiguous attempts for a full second after the backend returns.
            let afterWriteNow = nowProvider()
            recordWrite(fanIndex: state.fanIndex, at: afterWriteNow)

            if wroteOK {
                let postRead = try? backend.readFan(index: state.fanIndex)
                let post = AutoRecoveryLogic.evaluatePostWriteRead(
                    postRead,
                    expectedSpelling: state.spelling,
                    afterWriteNow: afterWriteNow
                )
                if post.abortUnverified {
                    unverifiedFans.append(state.fanIndex)
                    pending.remove(at: readyIdx)
                } else {
                    state.phase = post.phase
                    state.nextEligibleTime = post.nextEligibleTime
                    pending[readyIdx] = state
                }
                continue
            }

            if state.attemptsRemaining <= 0 {
                unverifiedFans.append(state.fanIndex)
                pending.remove(at: readyIdx)
            } else {
                let updatedRecent = prune(fanIndex: state.fanIndex, now: afterWriteNow)
                state.nextEligibleTime = AutoRecoveryLogic.nextRetryTimeAfterWriteFailure(
                    afterWriteNow: afterWriteNow,
                    retryDelay: retryDelay,
                    recentWrites: updatedRecent,
                    maxWrites: maxWrites,
                    window: window
                )
                pending[readyIdx] = state
            }
        }

        if !pending.isEmpty {
            unverifiedFans.append(contentsOf: pending.map(\.fanIndex))
        }

        return GuardianRecoveryOutcome(
            restoredFans: restoredFans.sorted(),
            unverifiedFans: unverifiedFans.sorted()
        )
    }
}
