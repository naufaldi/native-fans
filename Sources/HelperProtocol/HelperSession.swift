import Foundation
import Darwin
import CryptoKit
import SMCKit

/// Nonblocking Darwin peer-liveness check for an accepted Unix domain stream socket FD.
/// Fails closed on EOF, HUP/ERR/NVAL, or unexpected unread data without consuming bytes
/// or spawning a concurrent reader.
public enum SocketPeerLiveness {
    public static func isPeerAlive(fd: Int32) -> Bool {
        guard fd >= 0 else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var prc: Int32 = 0
        repeat {
            prc = Darwin.poll(&pfd, 1, 0)
        } while prc < 0 && errno == EINTR

        if prc < 0 {
            return false
        }
        if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
            return false
        }

        var byte: UInt8 = 0
        var n: Int = 0
        repeat {
            n = Darwin.recv(fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        } while n < 0 && errno == EINTR

        if n == 0 {
            // Peer closed connection (EOF)
            return false
        }
        if n > 0 {
            // Unexpected unread data while request is in flight -> fail closed
            return false
        }
        return errno == EAGAIN || errno == EWOULDBLOCK
    }
}

/// Abstract hardware control backend implemented by SMCWriteKit (in NativeFansHelper only)
/// and by SimulatedSMC (in tests).
public protocol FanHardwareBackend: Sendable {
    func readFans() throws -> [FanReading]
    func readFan(index: Int) throws -> FanReading
    func setFanMode(
        index: Int,
        manual: Bool,
        spelling: FanModeKeySpelling,
        beforeSubmit: () throws -> Void
    ) throws
    func setFanTargetRPM(
        index: Int,
        rpm: Double,
        beforeSubmit: () throws -> Void
    ) throws
}

/// Callback for notifying an independent crash guardian of owned fan indices, their verified
/// mode key spellings, and rolling per-fan physical write counts before/after mutations.
public protocol OwnershipNotifier: Sendable {
    func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws
}

public struct NoOpOwnershipNotifier: OwnershipNotifier {
    public init() {}
    public func updateGuardianState(_ snapshot: GuardianStateSnapshot) throws {}
}

/// Core session-only helper state machine.
/// Enforces authentication, single controlling client, Auto preflight, partial-write rollback,
/// bounded readback verification with retries, rate limiting, monotonic lease watchdog,
/// bounded Test fan, and restore-only-ours semantics.
public actor HelperSession {
    public static let manualTakeoverTimeout: Duration = .milliseconds(1500)
    public static let takeoverPollInterval: Duration = .milliseconds(100)
    public static let targetReadbackTimeout: Duration = .milliseconds(1000)
    public static let targetReadbackPollInterval: Duration = .milliseconds(100)
    public static let ambiguousTakeoverSettleDuration: Duration = .milliseconds(2000)
    public static let ambiguousSettlePollInterval: Duration = .milliseconds(100)
    public static let releaseObserveDuration: Duration = .milliseconds(300)
    public static let releaseObservePollInterval: Duration = .milliseconds(100)
    public static let stableAutoConfirmDuration: Duration = .milliseconds(300)
    public static let stableAutoConfirmInterval: Duration = .milliseconds(150)
    public static let stableAutoConfirmSamples: Int = 3

    private enum FanOwnershipPhase {
        /// Manual mode write was submitted (or threw ambiguously) and hardware has not yet been observed in `.manual`.
        case pendingManualTakeover
        /// Hardware was observed in fresh typed `.manual` with matching pinned spelling.
        case confirmedManual
    }

    private struct OwnedFanState {
        var spelling: FanModeKeySpelling
        var phase: FanOwnershipPhase
        var generation: UInt64
    }

    private enum ManualTakeoverResult {
        case confirmed(FanReading)
        case ownershipLost
        case interrupted(String)
        case failed(String)
        case timedOut
    }

    private enum TargetReadbackResult {
        case confirmed([FanReading])
        case ownershipLost
        case interrupted(String)
        case failed
    }

    private struct PreSubmitAbortError: Error {
        let helperError: HelperError
    }

    private enum ManualTakeoverSubmitResult {
        case submitted
        case abortedBeforeSubmit(HelperError)
        case failedAfterSubmit(Error)
    }

    private struct RestoreWaitResult: Sendable {
        let restored: Bool
        let latestReading: FanReading?
        let allFans: [FanReading]?
    }

    private struct RestoreBatchResult: Sendable {
        let outcome: ReleaseOutcome
        let latestReadings: [Int: FanReading]
        let allFans: [FanReading]?
    }

    private struct FanRestoreWorkItem {
        let fanIndex: Int
        let spelling: FanModeKeySpelling
        let generation: UInt64
        var attemptsRemaining: Int
        var nextEligibleTime: ContinuousClock.Instant
        var phase: AutoRecoveryPhase
    }

    private let backend: any FanHardwareBackend
    private let ownershipNotifier: any OwnershipNotifier
    private let expectedTokenDigestHex: String
    private let leaseTimeout: Duration
    private let nowProvider: @Sendable () -> ContinuousClock.Instant
    private let sleepProvider: @Sendable (Duration) async throws -> Void
    private let defaultPeerIsAlive: @Sendable () -> Bool

    private var activeClientID: String?
    private var ownedFans: [Int: OwnedFanState] = [:]
    private var nextOwnershipGeneration: UInt64 = 0
    private var activeRestores: [Int: [CheckedContinuation<RestoreWaitResult, Never>]] = [:]
    private var lastHeartbeat: ContinuousClock.Instant
    private var writeTimestamps: [Int: [ContinuousClock.Instant]] = [:]
    private var testInProgress: Bool = false
    private var sessionClosed: Bool = false

    private let readbackAttempts = 4
    private let readbackRetryDelay: Duration = .milliseconds(150)
    private let reservedAutoWriteSlots = 1
    private var manualWriteBudgetPerSecond: Int {
        max(1, HelperProtocolConstants.maxWritesPerSecondPerFan - reservedAutoWriteSlots)
    }
    private var ownedFanSpellings: [Int: FanModeKeySpelling] {
        ownedFans.mapValues(\.spelling)
    }

    public static func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public init(
        backend: any FanHardwareBackend,
        expectedTokenDigestHex: String,
        ownershipNotifier: any OwnershipNotifier = NoOpOwnershipNotifier(),
        leaseTimeout: Duration = .seconds(HelperProtocolConstants.defaultLeaseTimeoutSeconds),
        nowProvider: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleepProvider: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        peerIsAlive: @escaping @Sendable () -> Bool = { true }
    ) {
        self.backend = backend
        self.expectedTokenDigestHex = expectedTokenDigestHex.lowercased()
        self.ownershipNotifier = ownershipNotifier
        self.leaseTimeout = leaseTimeout
        self.nowProvider = nowProvider
        self.sleepProvider = sleepProvider
        self.defaultPeerIsAlive = peerIsAlive
        self.lastHeartbeat = nowProvider()
    }

    public init(
        backend: any FanHardwareBackend,
        expectedToken: String,
        ownershipNotifier: any OwnershipNotifier = NoOpOwnershipNotifier(),
        leaseTimeout: Duration = .seconds(HelperProtocolConstants.defaultLeaseTimeoutSeconds),
        nowProvider: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleepProvider: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        peerIsAlive: @escaping @Sendable () -> Bool = { true }
    ) {
        self.init(
            backend: backend,
            expectedTokenDigestHex: Self.sha256Hex(expectedToken),
            ownershipNotifier: ownershipNotifier,
            leaseTimeout: leaseTimeout,
            nowProvider: nowProvider,
            sleepProvider: sleepProvider,
            peerIsAlive: peerIsAlive
        )
    }

    public var currentOwnedFans: Set<Int> { Set(ownedFanSpellings.keys) }
    public var currentOwnedFanSpellings: [Int: FanModeKeySpelling] { ownedFanSpellings }
    public var hasActiveClient: Bool { activeClientID != nil }
    public var isTestRunning: Bool { testInProgress }

    public func isLeaseExpired() -> Bool {
        guard activeClientID != nil else { return false }
        let elapsed = lastHeartbeat.duration(to: nowProvider())
        return elapsed >= leaseTimeout
    }

    public func handle(
        _ request: HelperRequest,
        clientID: String,
        peerIsAlive: (@Sendable () -> Bool)? = nil
    ) async -> HelperResponse {
        if sessionClosed {
            return .error(HelperError(.disconnected, "Helper session is shutting down."))
        }
        switch request {
        case .hello(let version, let token):
            if let err = HelperValidator.validateProtocolVersion(version) {
                return .error(err)
            }
            let presentedDigest = Self.sha256Hex(token)
            guard constantTimeEquals(presentedDigest, expectedTokenDigestHex) else {
                return .error(HelperError(.unauthorized, "Invalid session authentication token."))
            }
            if let existing = activeClientID, existing != clientID {
                return .error(HelperError(.busy, "Another controlling client is already connected."))
            }
            activeClientID = clientID
            lastHeartbeat = nowProvider()
            let rawFans = try? backend.readFans()
            let safeFans = rawFans.flatMap { $0.allSatisfy(\.isValid) ? $0 : nil }
            return .ok(fans: safeFans, message: "Authenticated")

        case .readFans:
            if let authErr = requireAuthenticated(clientID) { return .error(authErr) }
            lastHeartbeat = nowProvider()
            do {
                let fans = try backend.readFans()
                guard fans.allSatisfy(\.isValid) else {
                    return .error(HelperError(.hardwareReadFailed, "Hardware reported invalid fan telemetry."))
                }
                return .ok(fans: fans, message: nil)
            } catch {
                return .error(HelperError(.hardwareReadFailed, error.localizedDescription))
            }

        case .heartbeat:
            if let authErr = requireAuthenticated(clientID) { return .error(authErr) }
            lastHeartbeat = nowProvider()
            return .ok(fans: nil, message: "ok")

        case .setManual(let fanIndex, let rpm):
            if let authErr = requireAuthenticated(clientID) { return .error(authErr) }
            if testInProgress {
                return .error(HelperError(.testInProgress, "Cannot change fan speed while a fan test is running."))
            }
            lastHeartbeat = nowProvider()
            return await handleSetManual(
                fanIndex: fanIndex,
                rpm: rpm,
                clientID: clientID,
                peerIsAlive: peerIsAlive ?? defaultPeerIsAlive
            )

        case .setAuto(let fanIndex):
            if let authErr = requireAuthenticated(clientID) { return .error(authErr) }
            if testInProgress {
                return .error(HelperError(.testInProgress, "Cannot change fan mode while a fan test is running."))
            }
            lastHeartbeat = nowProvider()
            return await handleSetAuto(fanIndex: fanIndex)

        case .releaseAll:
            if let authErr = requireAuthenticated(clientID) { return .error(authErr) }
            lastHeartbeat = nowProvider()
            let outcome = await releaseOwnedFans()
            return .releaseResult(outcome)

        case .testFan(let fanIndex, let deltaRPM, let durationSeconds):
            if let authErr = requireAuthenticated(clientID) { return .error(authErr) }
            lastHeartbeat = nowProvider()
            return await handleTestFan(
                fanIndex: fanIndex,
                deltaRPM: deltaRPM,
                durationSeconds: durationSeconds,
                clientID: clientID,
                peerIsAlive: peerIsAlive ?? defaultPeerIsAlive
            )
        }
    }

    public func clientDisconnected(clientID: String) async -> ReleaseOutcome? {
        guard activeClientID == clientID else { return nil }
        activeClientID = nil
        return await releaseOwnedFans()
    }

    public func handleTimeoutOrSleep() async -> ReleaseOutcome {
        activeClientID = nil
        return await releaseOwnedFans()
    }

    /// Permanently closes the session so no subsequent request can race or reapply,
    /// then releases all owned fans with bounded retries.
    public func shutdown() async -> ReleaseOutcome {
        sessionClosed = true
        activeClientID = nil
        return await releaseOwnedFans()
    }

    /// Restores ONLY fans owned by this session to Auto, verifying hardware mode with bounded retries.
    /// Uses each owned fan's pinned mode key spelling and single-fan readback so unrelated fan failures
    /// never prevent restoration. Leaves any unverified fan in `ownedFans` and does NOT clear its guardian bit!
    public func releaseOwnedFans() async -> ReleaseOutcome {
        (await restoreOwnedFansWithReadings()).outcome
    }

    private func restoreOwnedFansWithReadings(captureAllFansOnConfirm: Bool = false) async -> RestoreBatchResult {
        let toRelease = ownedFans.keys.sorted()
        guard !toRelease.isEmpty else {
            return RestoreBatchResult(
                outcome: ReleaseOutcome(releasedFans: [], unverifiedFans: []),
                latestReadings: [:],
                allFans: nil
            )
        }
        return await restoreFansToAuto(toRelease, captureAllFansOnConfirm: captureAllFansOnConfirm)
    }

    // MARK: - Internal Handlers

    private func requireAuthenticated(_ clientID: String) -> HelperError? {
        guard let active = activeClientID else {
            return HelperError(.unauthorized, "Client must authenticate with hello() first.")
        }
        guard active == clientID else {
            return HelperError(.busy, "Another controlling client owns this session.")
        }
        return nil
    }

    private func pruneWriteHistory(fanIndex: Int, now: ContinuousClock.Instant) -> [ContinuousClock.Instant] {
        let window: Duration = .seconds(1)
        let history = (writeTimestamps[fanIndex] ?? []).filter { $0.duration(to: now) < window }
        writeTimestamps[fanIndex] = history
        return history
    }

    private func checkManualWriteBudget(fanIndex: Int, requiredWrites: Int) -> HelperError? {
        let now = nowProvider()
        let history = pruneWriteHistory(fanIndex: fanIndex, now: now)
        if history.count + requiredWrites > manualWriteBudgetPerSecond {
            return HelperError(.rateLimited, "Rate limit exceeded for fan \(fanIndex) (max \(HelperProtocolConstants.maxWritesPerSecondPerFan) physical writes/s including Auto reserve).")
        }
        return nil
    }

    /// Synchronous last-submission gate invoked immediately before a physical manual-mode or target
    /// write is submitted to IOKit (after any preparation, key discovery, or `openLocked()`).
    /// Never applied to safety Auto writes.
    private func checkBeforeSubmit(
        clientID: String,
        deadline: ContinuousClock.Instant?,
        peerIsAlive: @Sendable () -> Bool
    ) throws {
        if Task.isCancelled {
            throw PreSubmitAbortError(helperError: HelperError(.disconnected, "Operation cancelled before hardware write submission."))
        }
        if sessionClosed {
            throw PreSubmitAbortError(helperError: HelperError(.disconnected, "Helper session is shutting down."))
        }
        if activeClientID != clientID || !peerIsAlive() {
            activeClientID = nil
            throw PreSubmitAbortError(helperError: HelperError(.disconnected, "Client disconnected before hardware write submission."))
        }
        if let deadline, nowProvider() >= deadline {
            throw PreSubmitAbortError(helperError: HelperError(.timeout, "Fan test deadline expired before hardware write submission."))
        }
    }

    /// The pipe already includes the in-flight reservation. No actor suspension can
    /// intervene here. The backend may spend time discovering keys before submission,
    /// so any attempt that reaches submission (even if throwing) occupies its slot for a full second.
    /// Pre-submission aborts never submit to IOKit and therefore do not consume a physical write slot.
    private func performPhysicalWrite(
        fanIndex: Int,
        shouldRecordWrite: () -> Bool = { true },
        _ attempt: () throws -> Void
    ) rethrows {
        var abortedBeforeSubmit = false
        defer {
            if !abortedBeforeSubmit && shouldRecordWrite() {
                let completion = nowProvider()
                var history = pruneWriteHistory(fanIndex: fanIndex, now: completion)
                history.append(completion)
                writeTimestamps[fanIndex] = history
            }
        }
        do {
            try attempt()
        } catch let abort as PreSubmitAbortError {
            abortedBeforeSubmit = true
            throw abort
        }
    }

    private func restorePreSubmitOwnershipState(
        fanIndex: Int,
        previousOwnedState: OwnedFanState?,
        clearTentativeGuardian: Bool
    ) {
        if let previousOwnedState {
            ownedFans[fanIndex] = previousOwnedState
        } else {
            ownedFans.removeValue(forKey: fanIndex)
        }
        if clearTentativeGuardian {
            try? syncGuardian()
        }
    }

    /// Common manual-mode takeover submission path for both `setManual` and `testFan`.
    /// Keeps ownership and guardian state untouched during synchronous backend preparation.
    /// Only inside the synchronous `beforeSubmit` callback immediately before IOKit submission
    /// does it validate liveness/session/cancellation/deadline, synchronously reserve ownership
    /// and the impending write in the guardian (failing closed on a dead guardian), recheck
    /// liveness/deadline after the potentially blocking handoff, and arm local ownership.
    private func submitManualModeTakeover(
        fanIndex: Int,
        spelling: FanModeKeySpelling,
        generation: UInt64,
        clientID: String,
        deadline: ContinuousClock.Instant?,
        peerIsAlive: @Sendable () -> Bool
    ) -> ManualTakeoverSubmitResult {
        let previousOwnedState = ownedFans[fanIndex]
        var crossedSubmissionBoundary = false
        var publishedTentativeGuardian = false

        do {
            try performPhysicalWrite(
                fanIndex: fanIndex,
                shouldRecordWrite: { crossedSubmissionBoundary }
            ) {
                try backend.setFanMode(
                    index: fanIndex,
                    manual: true,
                    spelling: spelling,
                    beforeSubmit: {
                        // 1. Validate connection/session/cancellation/deadline before arming or notifying guardian.
                        try self.checkBeforeSubmit(
                            clientID: clientID,
                            deadline: deadline,
                            peerIsAlive: peerIsAlive
                        )

                        // 2. Synchronously reserve ownership + impending write in guardian; fail closed on dead guardian.
                        var nextOwned = self.ownedFanSpellings
                        nextOwned[fanIndex] = spelling
                        do {
                            try self.syncGuardian(owned: nextOwned, imminentWriteFor: fanIndex)
                            publishedTentativeGuardian = true
                        } catch {
                            throw PreSubmitAbortError(
                                helperError: HelperError(
                                    .hardwareWriteFailed,
                                    "Guardian sync failed before write: \(error.localizedDescription)"
                                )
                            )
                        }

                        // 3. Recheck liveness/session/cancellation/deadline after any blocking guardian handoff.
                        do {
                            try self.checkBeforeSubmit(
                                clientID: clientID,
                                deadline: deadline,
                                peerIsAlive: peerIsAlive
                            )
                        } catch {
                            let shouldClearGuardian = publishedTentativeGuardian
                            publishedTentativeGuardian = false
                            self.restorePreSubmitOwnershipState(
                                fanIndex: fanIndex,
                                previousOwnedState: previousOwnedState,
                                clearTentativeGuardian: shouldClearGuardian
                            )
                            throw error
                        }

                        // 4. Arm local ownership and cross the submission boundary immediately before IOKit submission.
                        self.ownedFans[fanIndex] = OwnedFanState(
                            spelling: spelling,
                            phase: .pendingManualTakeover,
                            generation: generation
                        )
                        crossedSubmissionBoundary = true
                    }
                )
            }

            guard crossedSubmissionBoundary else {
                let shouldClearGuardian = publishedTentativeGuardian
                publishedTentativeGuardian = false
                restorePreSubmitOwnershipState(
                    fanIndex: fanIndex,
                    previousOwnedState: previousOwnedState,
                    clearTentativeGuardian: shouldClearGuardian
                )
                return .abortedBeforeSubmit(
                    HelperError(.hardwareWriteFailed, "Hardware backend returned without invoking beforeSubmit.")
                )
            }
            return .submitted
        } catch let abort as PreSubmitAbortError {
            if !crossedSubmissionBoundary {
                let shouldClearGuardian = publishedTentativeGuardian
                publishedTentativeGuardian = false
                restorePreSubmitOwnershipState(
                    fanIndex: fanIndex,
                    previousOwnedState: previousOwnedState,
                    clearTentativeGuardian: shouldClearGuardian
                )
                return .abortedBeforeSubmit(abort.helperError)
            }
            return .failedAfterSubmit(abort.helperError)
        } catch {
            if !crossedSubmissionBoundary {
                let shouldClearGuardian = publishedTentativeGuardian
                publishedTentativeGuardian = false
                restorePreSubmitOwnershipState(
                    fanIndex: fanIndex,
                    previousOwnedState: previousOwnedState,
                    clearTentativeGuardian: shouldClearGuardian
                )
                if let helperErr = error as? HelperError {
                    return .abortedBeforeSubmit(helperErr)
                }
                return .abortedBeforeSubmit(
                    HelperError(.hardwareWriteFailed, "Failed before manual mode submission on fan \(fanIndex): \(error.localizedDescription)")
                )
            }
            return .failedAfterSubmit(error)
        }
    }

    private func currentRecentWriteCounts(
        now: ContinuousClock.Instant,
        includingImminentWriteFor imminentFanIndex: Int? = nil
    ) -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for idx in writeTimestamps.keys {
            let recent = pruneWriteHistory(fanIndex: idx, now: now)
            if !recent.isEmpty {
                counts[idx] = recent.count
            }
        }
        if let imminentFanIndex {
            counts[imminentFanIndex] = (counts[imminentFanIndex] ?? 0) + 1
        }
        return counts
    }

    private func syncGuardian(
        owned: [Int: FanModeKeySpelling]? = nil,
        imminentWriteFor fanIndex: Int? = nil
    ) throws {
        let now = nowProvider()
        let snapshot = GuardianStateSnapshot(
            ownedFans: owned ?? ownedFanSpellings,
            recentWriteCounts: currentRecentWriteCounts(now: now, includingImminentWriteFor: fanIndex)
        )
        try ownershipNotifier.updateGuardianState(snapshot)
    }

    private func finishActiveRestore(
        fanIndex: Int,
        expectedGeneration: UInt64,
        restored: Bool,
        latestReading: FanReading? = nil,
        allFans: [FanReading]? = nil
    ) {
        if restored, ownedFans[fanIndex]?.generation == expectedGeneration {
            ownedFans.removeValue(forKey: fanIndex)
        }
        try? syncGuardian()
        let result = RestoreWaitResult(restored: restored, latestReading: latestReading, allFans: allFans)
        let waiters = activeRestores.removeValue(forKey: fanIndex) ?? []
        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    private func waitForActiveRestore(fanIndex: Int) async -> RestoreWaitResult {
        if activeRestores[fanIndex] == nil {
            return RestoreWaitResult(restored: ownedFans[fanIndex] == nil, latestReading: nil, allFans: nil)
        }
        return await withCheckedContinuation { continuation in
            activeRestores[fanIndex, default: []].append(continuation)
        }
    }

    /// Waits/polls for fresh typed Manual mode with matching spelling, target format, and safe metadata
    /// after a manual takeover mode write. Never rewrites mode to poll, and checks peer liveness,
    /// shutdown, cancellation, and ownership generation before and after every await.
    private func waitForManualTakeover(
        fanIndex: Int,
        expectedSpelling: FanModeKeySpelling,
        expectedTargetDataType: String,
        clientID: String,
        expectedGeneration: UInt64,
        deadline: ContinuousClock.Instant,
        peerIsAlive: @Sendable () -> Bool
    ) async -> ManualTakeoverResult {
        let maxPolls = 25
        var polls = 0

        while true {
            if Task.isCancelled {
                return .interrupted("Operation cancelled during manual takeover.")
            }
            if sessionClosed || ownedFans[fanIndex]?.generation != expectedGeneration || ownedFans[fanIndex]?.spelling != expectedSpelling {
                return .ownershipLost
            }
            if activeClientID != clientID {
                return .interrupted("Controlling client changed during manual takeover.")
            }
            if !peerIsAlive() {
                activeClientID = nil
                return .interrupted("Client disconnected during manual takeover.")
            }

            do {
                let fan = try backend.readFan(index: fanIndex)
                if fan.mode == .systemReserved || fan.mode == .unknown {
                    return .failed("Fan \(fanIndex) entered \(fan.mode.label) mode during manual takeover.")
                }
                if fan.modeKeySpelling != expectedSpelling {
                    return .failed("Fan \(fanIndex) mode key spelling changed during manual takeover.")
                }
                if fan.targetDataType != expectedTargetDataType {
                    return .failed("Fan \(fanIndex) target format changed during manual takeover.")
                }
                if !fan.isValid || !fan.isControllable || fan.controlUnsupportedReason != nil {
                    return .failed(fan.controlUnsupportedReason ?? "Fan \(fanIndex) is no longer controllable during manual takeover.")
                }
                if fan.mode == .manual {
                    ownedFans[fanIndex]?.phase = .confirmedManual
                    // A slow mode write or read can return after the takeover deadline.
                    guard nowProvider() < deadline else { return .timedOut }
                    return .confirmed(fan)
                }
                // Still stale `.auto` while delayed manual takeover latches; keep polling without rewriting mode.
            } catch {
                // Transient read error while polling: retry until deadline/poll cap.
            }

            let now = nowProvider()
            if now >= deadline || polls >= maxPolls {
                return .timedOut
            }
            polls += 1
            let remaining = now.duration(to: deadline)
            let step = remaining < Self.takeoverPollInterval ? remaining : Self.takeoverPollInterval
            if step > .zero {
                try? await sleepProvider(step)
            }
            if Task.isCancelled {
                return .interrupted("Operation cancelled during manual takeover.")
            }
            let afterSleep = nowProvider()
            if afterSleep <= now {
                // Frozen/no-op clock: stop immediately without spinning.
                return .timedOut
            }
        }
    }

    private func verifyManualReadback(
        fanIndex: Int,
        expectedRPM: Double,
        expectedSpelling: FanModeKeySpelling,
        expectedTargetDataType: String,
        clientID: String,
        expectedGeneration: UInt64,
        deadline: ContinuousClock.Instant,
        peerIsAlive: @Sendable () -> Bool
    ) async -> TargetReadbackResult {
        let tolerance = max(25.0, expectedRPM * 0.02)
        let maxPolls = 15
        var polls = 0

        while true {
            if Task.isCancelled {
                return .interrupted("Operation cancelled during target readback.")
            }
            if sessionClosed || ownedFans[fanIndex]?.generation != expectedGeneration || ownedFans[fanIndex]?.spelling != expectedSpelling {
                return .ownershipLost
            }
            if activeClientID != clientID {
                return .interrupted("Controlling client changed during target readback.")
            }
            if !peerIsAlive() {
                activeClientID = nil
                return .interrupted("Client disconnected during target readback.")
            }

            if let fan = try? backend.readFan(index: fanIndex) {
                if fan.mode == .systemReserved || fan.mode == .unknown ||
                    fan.modeKeySpelling != expectedSpelling ||
                    fan.targetDataType != expectedTargetDataType ||
                    !fan.isControllable || fan.controlUnsupportedReason != nil
                {
                    return .failed
                }
                if fan.mode == .manual && abs(fan.targetRPM - expectedRPM) <= tolerance {
                    if let allFans = try? backend.readFans() {
                        return .confirmed(allFans)
                    }
                    return .confirmed([fan])
                }
            }

            let now = nowProvider()
            if now >= deadline || polls >= maxPolls {
                return .failed
            }
            polls += 1
            let remaining = now.duration(to: deadline)
            let step = remaining < Self.targetReadbackPollInterval ? remaining : Self.targetReadbackPollInterval
            if step > .zero {
                try? await sleepProvider(step)
            }
            if Task.isCancelled {
                return .interrupted("Operation cancelled during target readback.")
            }
            let afterSleep = nowProvider()
            if afterSleep <= now {
                return .failed
            }
        }
    }

    /// Restores the specified owned fans to Auto using an independent, event-driven per-fan scheduler.
    /// - Never trusts a single early Auto read while a delayed takeover could be pending.
    /// - Observes delayed release before repeating Auto writes.
    /// - Confirms stable Auto after observed Manual + release.
    /// - Never waits on one fan before another fan's first eligible Auto write.
    /// - Coalesces overlapping restore calls for the same fan (e.g. `shutdown()` overlapping `testFan` / `setManual`).
    private func restoreFansToAuto(
        _ requestedIndices: [Int],
        captureAllFansOnConfirm: Bool = false
    ) async -> RestoreBatchResult {
        let uniqueIndices = Array(Set(requestedIndices)).sorted()
        guard !uniqueIndices.isEmpty else {
            return RestoreBatchResult(
                outcome: ReleaseOutcome(releasedFans: [], unverifiedFans: []),
                latestReadings: [:],
                allFans: nil
            )
        }

        let startNow = nowProvider()
        let maxWrites = HelperProtocolConstants.maxWritesPerSecondPerFan
        let window: Duration = .seconds(1)

        var alreadyInFlight: [Int] = []
        var pending: [FanRestoreWorkItem] = []

        for idx in uniqueIndices {
            if activeRestores[idx] != nil {
                alreadyInFlight.append(idx)
                continue
            }
            guard let state = ownedFans[idx] else { continue }
            activeRestores[idx] = []
            let initialPhase: AutoRecoveryPhase
            switch state.phase {
            case .pendingManualTakeover:
                // Discovery and submission can block, even when the write throws.
                // Count the full observation window from the start of recovery,
                // independently of the earlier deadline to acquire manual mode.
                let settleDeadline = startNow.advanced(by: Self.ambiguousTakeoverSettleDuration)
                initialPhase = .awaitingAmbiguousSettle(settleDeadline: settleDeadline, pollCount: 0)
            case .confirmedManual:
                initialPhase = .observedManual
            }
            pending.append(FanRestoreWorkItem(
                fanIndex: idx,
                spelling: state.spelling,
                generation: state.generation,
                attemptsRemaining: readbackAttempts,
                nextEligibleTime: startNow,
                phase: initialPhase
            ))
        }

        var released: [Int] = []
        var unverified: [Int] = []
        var latestReadings: [Int: FanReading] = [:]
        var confirmedAllFans: [FanReading]? = nil
        var loopBudget = max(1, pending.count * (readbackAttempts * 14 + 45))

        while !pending.isEmpty && loopBudget > 0 {
            if Task.isCancelled {
                for item in pending {
                    finishActiveRestore(
                        fanIndex: item.fanIndex,
                        expectedGeneration: item.generation,
                        restored: false,
                        latestReading: latestReadings[item.fanIndex]
                    )
                    unverified.append(item.fanIndex)
                }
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
                    for item in pending {
                        finishActiveRestore(
                            fanIndex: item.fanIndex,
                            expectedGeneration: item.generation,
                            restored: false,
                            latestReading: latestReadings[item.fanIndex]
                        )
                        unverified.append(item.fanIndex)
                    }
                    pending.removeAll()
                    break
                }
                let afterSleep = nowProvider()
                if afterSleep <= now {
                    // Frozen/no-op clock: fail closed without spinning, leaving ownership pinned for guardian.
                    for item in pending {
                        finishActiveRestore(
                            fanIndex: item.fanIndex,
                            expectedGeneration: item.generation,
                            restored: false,
                            latestReading: latestReadings[item.fanIndex]
                        )
                        unverified.append(item.fanIndex)
                    }
                    pending.removeAll()
                    break
                }
                // If an injected no-op sleep returned early while wall clock ticked forward,
                // allow already-observed-Manual stability re-reads to proceed without spinning.
                if afterSleep < earliest {
                    for i in pending.indices {
                        if case .confirmingStableAuto = pending[i].phase, pending[i].nextEligibleTime == earliest {
                            pending[i].nextEligibleTime = afterSleep
                        }
                    }
                }
                continue
            }

            var item = pending[readyIdx]

            // Re-check ownership generation and pinned spelling after any await before reading/writing.
            guard let currentOwned = ownedFans[item.fanIndex],
                  currentOwned.generation == item.generation,
                  currentOwned.spelling == item.spelling
            else {
                let isGone = ownedFans[item.fanIndex] == nil
                let result = RestoreWaitResult(restored: isGone, latestReading: latestReadings[item.fanIndex], allFans: nil)
                let waiters = activeRestores.removeValue(forKey: item.fanIndex) ?? []
                for waiter in waiters { waiter.resume(returning: result) }
                if isGone { released.append(item.fanIndex) } else { unverified.append(item.fanIndex) }
                pending.remove(at: readyIdx)
                continue
            }

            let preRead: FanReading
            do {
                preRead = try backend.readFan(index: item.fanIndex)
                latestReadings[item.fanIndex] = preRead
            } catch {
                item.attemptsRemaining -= 1
                if item.attemptsRemaining <= 0 {
                    finishActiveRestore(
                        fanIndex: item.fanIndex,
                        expectedGeneration: item.generation,
                        restored: false,
                        latestReading: latestReadings[item.fanIndex]
                    )
                    unverified.append(item.fanIndex)
                    pending.remove(at: readyIdx)
                } else {
                    item.nextEligibleTime = nowProvider().advanced(by: readbackRetryDelay)
                    pending[readyIdx] = item
                }
                continue
            }

            let decision = AutoRecoveryLogic.evaluatePreRead(
                preRead,
                phase: item.phase,
                expectedSpelling: item.spelling,
                attemptsRemaining: item.attemptsRemaining,
                now: nowProvider()
            )

            switch decision {
            case .abortUnverified:
                finishActiveRestore(
                    fanIndex: item.fanIndex,
                    expectedGeneration: item.generation,
                    restored: false,
                    latestReading: preRead
                )
                unverified.append(item.fanIndex)
                pending.remove(at: readyIdx)
                continue

            case .deferTo(let nextPhase, let nextTime):
                item.phase = nextPhase
                item.nextEligibleTime = nextTime
                pending[readyIdx] = item
                continue

            case .verifyFinalRead:
                // Perform the helper's LAST local verification read WHILE STILL OWNED before clearing ownership/guardian!
                var capturedAll: [FanReading]? = nil
                let finalRead: FanReading
                do {
                    if captureAllFansOnConfirm,
                       let all = try? backend.readFans(),
                       let matched = all.first(where: { $0.index == item.fanIndex })
                    {
                        capturedAll = all
                        finalRead = matched
                    } else {
                        finalRead = try backend.readFan(index: item.fanIndex)
                    }
                    latestReadings[item.fanIndex] = finalRead
                } catch {
                    item.attemptsRemaining -= 1
                    if item.attemptsRemaining <= 0 {
                        finishActiveRestore(
                            fanIndex: item.fanIndex,
                            expectedGeneration: item.generation,
                            restored: false,
                            latestReading: latestReadings[item.fanIndex]
                        )
                        unverified.append(item.fanIndex)
                        pending.remove(at: readyIdx)
                    } else {
                        item.nextEligibleTime = nowProvider().advanced(by: readbackRetryDelay)
                        pending[readyIdx] = item
                    }
                    continue
                }

                if AutoRecoveryLogic.isValidConfirmedAuto(finalRead, expectedSpelling: item.spelling) {
                    if let capturedAll {
                        confirmedAllFans = capturedAll
                    }
                    finishActiveRestore(
                        fanIndex: item.fanIndex,
                        expectedGeneration: item.generation,
                        restored: true,
                        latestReading: finalRead,
                        allFans: capturedAll
                    )
                    released.append(item.fanIndex)
                    pending.remove(at: readyIdx)
                    continue
                }

                if !AutoRecoveryLogic.isForbiddenOrMismatched(finalRead, expectedSpelling: item.spelling),
                   finalRead.mode == .manual
                {
                    ownedFans[item.fanIndex]?.phase = .confirmedManual
                    if item.attemptsRemaining > 0 {
                        item.phase = .observedManual
                        item.nextEligibleTime = nowProvider()
                        pending[readyIdx] = item
                        continue
                    }
                }

                finishActiveRestore(
                    fanIndex: item.fanIndex,
                    expectedGeneration: item.generation,
                    restored: false,
                    latestReading: finalRead
                )
                unverified.append(item.fanIndex)
                pending.remove(at: readyIdx)
                continue

            case .attemptAutoWrite(let becameConfirmedManual):
                if becameConfirmedManual {
                    ownedFans[item.fanIndex]?.phase = .confirmedManual
                }
                item.phase = .observedManual
            }

            // Only write Auto when hardware is genuinely in manual mode with matching pinned spelling and attempts remain.
            guard preRead.mode == .manual,
                  item.attemptsRemaining > 0,
                  ownedFans[item.fanIndex]?.generation == item.generation,
                  ownedFans[item.fanIndex]?.spelling == item.spelling
            else {
                finishActiveRestore(
                    fanIndex: item.fanIndex,
                    expectedGeneration: item.generation,
                    restored: false,
                    latestReading: latestReadings[item.fanIndex]
                )
                unverified.append(item.fanIndex)
                pending.remove(at: readyIdx)
                continue
            }

            let checkNow = nowProvider()
            let recent = pruneWriteHistory(fanIndex: item.fanIndex, now: checkNow)
            if recent.count >= maxWrites, let oldest = recent.first {
                // Defer this exhausted fan without sleeping so other fans keep immediate first Auto.
                item.nextEligibleTime = oldest.advanced(by: window)
                pending[readyIdx] = item
                continue
            }

            // Consume exactly one attempt per actual Auto write (including ignored, throwing, or transient restores).
            item.attemptsRemaining -= 1

            let wroteOK: Bool
            do {
                // Carry unexpired write count INCLUDING this imminent Auto attempt to the guardian
                // while retaining ownership/spelling until confirmed Auto. Never abandon safe Auto on a dead pipe.
                try? syncGuardian(imminentWriteFor: item.fanIndex)
                try performPhysicalWrite(fanIndex: item.fanIndex) {
                    try backend.setFanMode(index: item.fanIndex, manual: false, spelling: item.spelling, beforeSubmit: {})
                }
                wroteOK = true
            } catch {
                wroteOK = false
            }

            let afterWriteNow = nowProvider()
            if wroteOK {
                let postRead = try? backend.readFan(index: item.fanIndex)
                if let postRead {
                    latestReadings[item.fanIndex] = postRead
                }
                let post = AutoRecoveryLogic.evaluatePostWriteRead(
                    postRead,
                    expectedSpelling: item.spelling,
                    afterWriteNow: afterWriteNow
                )
                if post.abortUnverified {
                    finishActiveRestore(
                        fanIndex: item.fanIndex,
                        expectedGeneration: item.generation,
                        restored: false,
                        latestReading: postRead ?? latestReadings[item.fanIndex]
                    )
                    unverified.append(item.fanIndex)
                    pending.remove(at: readyIdx)
                } else {
                    item.phase = post.phase
                    item.nextEligibleTime = post.nextEligibleTime
                    pending[readyIdx] = item
                }
                continue
            }

            if item.attemptsRemaining <= 0 {
                finishActiveRestore(
                    fanIndex: item.fanIndex,
                    expectedGeneration: item.generation,
                    restored: false,
                    latestReading: latestReadings[item.fanIndex]
                )
                unverified.append(item.fanIndex)
                pending.remove(at: readyIdx)
            } else {
                let updatedRecent = pruneWriteHistory(fanIndex: item.fanIndex, now: afterWriteNow)
                item.nextEligibleTime = AutoRecoveryLogic.nextRetryTimeAfterWriteFailure(
                    afterWriteNow: afterWriteNow,
                    retryDelay: readbackRetryDelay,
                    recentWrites: updatedRecent,
                    maxWrites: maxWrites,
                    window: window
                )
                pending[readyIdx] = item
            }
        }

        if !pending.isEmpty {
            for item in pending {
                finishActiveRestore(
                    fanIndex: item.fanIndex,
                    expectedGeneration: item.generation,
                    restored: false,
                    latestReading: latestReadings[item.fanIndex]
                )
                unverified.append(item.fanIndex)
            }
        }

        // Wait for any fans that were already being restored by an overlapping call (e.g., shutdown / setAuto).
        for idx in alreadyInFlight {
            let waitResult = await waitForActiveRestore(fanIndex: idx)
            if let latest = waitResult.latestReading {
                latestReadings[idx] = latest
            }
            if let all = waitResult.allFans {
                confirmedAllFans = all
            }
            if waitResult.restored {
                released.append(idx)
            } else {
                unverified.append(idx)
            }
        }

        try? syncGuardian()
        return RestoreBatchResult(
            outcome: ReleaseOutcome(releasedFans: released.sorted(), unverifiedFans: unverified.sorted()),
            latestReadings: latestReadings,
            allFans: confirmedAllFans
        )
    }

    private func rollbackAfterFailedManualWrite(
        fanIndex: Int,
        spelling: FanModeKeySpelling,
        expectedGeneration: UInt64?,
        reason: String
    ) async -> HelperResponse {
        if let expectedGeneration,
           (sessionClosed || ownedFans[fanIndex]?.generation != expectedGeneration)
        {
            return .error(HelperError(.disconnected, "Helper session closed or ownership changed during rollback."))
        }
        let outcome = (await restoreFansToAuto([fanIndex])).outcome
        if outcome.allConfirmedAuto && ownedFans[fanIndex] == nil {
            return .error(HelperError(.hardwareWriteFailed, "\(reason) Fan \(fanIndex) rolled back to Auto."))
        } else {
            // Keep fanIndex in ownedFans and guardian mask!
            try? syncGuardian()
            return .error(HelperError(.rollbackFailed, "\(reason) Auto rollback could not be verified for fan \(fanIndex)."))
        }
    }

    private func handleSetManual(
        fanIndex: Int,
        rpm: Double,
        clientID: String,
        peerIsAlive: @Sendable () -> Bool
    ) async -> HelperResponse {
        guard peerIsAlive() else {
            activeClientID = nil
            return .error(HelperError(.disconnected, "Client disconnected before manual write."))
        }

        let fans: [FanReading]
        do {
            fans = try backend.readFans()
        } catch {
            return .error(HelperError(.hardwareReadFailed, error.localizedDescription))
        }

        if let idxErr = HelperValidator.validateFanIndex(fanIndex, fanCount: fans.count) {
            return .error(idxErr)
        }
        let fan = fans[fanIndex]
        guard fan.isValid else {
            return .error(HelperError(.hardwareReadFailed, fan.controlUnsupportedReason ?? "Fan \(fanIndex) reported invalid readings."))
        }
        guard fan.mode != .systemReserved else {
            return .error(HelperError(.unsupportedHardware, fan.controlUnsupportedReason ?? "Fan \(fanIndex) is reserved by system firmware (mode 3) – monitoring only."))
        }
        guard fan.isControllable,
              let discoveredSpelling = fan.modeKeySpelling,
              let discoveredTargetDataType = fan.targetDataType
        else {
            return .error(HelperError(.unsupportedHardware, fan.controlUnsupportedReason ?? "Fan \(fanIndex) does not support safe manual control."))
        }

        // If we already own this fan, its mode key spelling must never silently change mid-session.
        if let existing = ownedFans[fanIndex], existing.spelling != discoveredSpelling {
            return await rollbackAfterFailedManualWrite(
                fanIndex: fanIndex,
                spelling: existing.spelling,
                expectedGeneration: existing.generation,
                reason: "Fan \(fanIndex) mode key spelling changed unexpectedly."
            )
        }

        // Preflight Auto: refuse to take over a fan already in foreign manual mode
        if ownedFans[fanIndex] == nil && fan.mode != .auto {
            return .error(HelperError(.foreignManualMode, "Fan \(fanIndex) is already in manual mode controlled by another process."))
        }

        let clampedRPM: Double
        switch HelperValidator.validateRPM(rpm, minRPM: fan.minRPM, maxRPM: fan.maxRPM) {
        case .success(let value): clampedRPM = value
        case .failure(let err): return .error(err)
        }

        // Idempotency
        if let existing = ownedFans[fanIndex],
           existing.spelling == discoveredSpelling,
           fan.mode == .manual,
           abs(fan.targetRPM - clampedRPM) < 1.0
        {
            ownedFans[fanIndex]?.phase = .confirmedManual
            return .ok(fans: fans, message: "Target unchanged")
        }

        let needsModeWrite: Bool
        if let existing = ownedFans[fanIndex], existing.spelling == discoveredSpelling, fan.mode == .manual {
            ownedFans[fanIndex]?.phase = .confirmedManual
            needsModeWrite = false
        } else {
            needsModeWrite = true
        }

        let requiredWrites = (needsModeWrite ? 1 : 0) + 1
        if let rateErr = checkManualWriteBudget(fanIndex: fanIndex, requiredWrites: requiredWrites) {
            return .error(rateErr)
        }

        let myGeneration: UInt64
        if needsModeWrite {
            nextOwnershipGeneration &+= 1
            myGeneration = nextOwnershipGeneration
            let attemptInstant = nowProvider()

            switch submitManualModeTakeover(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                generation: myGeneration,
                clientID: clientID,
                deadline: nil,
                peerIsAlive: peerIsAlive
            ) {
            case .submitted:
                break
            case .abortedBeforeSubmit(let helperError):
                return .error(helperError)
            case .failedAfterSubmit(let error):
                // Ambiguous set-manual failure after crossing the submission boundary:
                // wait/poll across settling window and roll back before clearing ownership!
                return await rollbackAfterFailedManualWrite(
                    fanIndex: fanIndex,
                    spelling: discoveredSpelling,
                    expectedGeneration: myGeneration,
                    reason: "Failed to set manual mode on fan \(fanIndex): \(error.localizedDescription)"
                )
            }

            // Wait/poll for fresh typed Manual with matching spelling, target format, and safe metadata before any target write.
            let takeoverDeadline = attemptInstant.advanced(by: Self.manualTakeoverTimeout)
            switch await waitForManualTakeover(
                fanIndex: fanIndex,
                expectedSpelling: discoveredSpelling,
                expectedTargetDataType: discoveredTargetDataType,
                clientID: clientID,
                expectedGeneration: myGeneration,
                deadline: takeoverDeadline,
                peerIsAlive: peerIsAlive
            ) {
            case .confirmed(let latchedFan):
                if case .failure(let boundsErr) = HelperValidator.validateRPM(clampedRPM, minRPM: latchedFan.minRPM, maxRPM: latchedFan.maxRPM) {
                    return await rollbackAfterFailedManualWrite(
                        fanIndex: fanIndex,
                        spelling: discoveredSpelling,
                        expectedGeneration: myGeneration,
                        reason: "Fan \(fanIndex) bounds changed during takeover: \(boundsErr.message)"
                    )
                }
            case .ownershipLost:
                return .error(HelperError(.disconnected, "Helper session closed or ownership lost during manual takeover."))
            case .interrupted(let reason):
                return await rollbackAfterFailedManualWrite(
                    fanIndex: fanIndex,
                    spelling: discoveredSpelling,
                    expectedGeneration: myGeneration,
                    reason: reason
                )
            case .failed(let reason):
                return await rollbackAfterFailedManualWrite(
                    fanIndex: fanIndex,
                    spelling: discoveredSpelling,
                    expectedGeneration: myGeneration,
                    reason: reason
                )
            case .timedOut:
                return await rollbackAfterFailedManualWrite(
                    fanIndex: fanIndex,
                    spelling: discoveredSpelling,
                    expectedGeneration: myGeneration,
                    reason: "Timed out waiting for fan \(fanIndex) to enter manual mode."
                )
            }
        } else {
            myGeneration = ownedFans[fanIndex]!.generation
        }

        // Re-check session, cancellation, ownership, and peer liveness before submitting target RPM.
        if Task.isCancelled || sessionClosed || ownedFans[fanIndex]?.generation != myGeneration || ownedFans[fanIndex]?.spelling != discoveredSpelling {
            return .error(HelperError(.disconnected, "Helper session closed or ownership lost before target write."))
        }
        if activeClientID != clientID || !peerIsAlive() {
            activeClientID = nil
            return await rollbackAfterFailedManualWrite(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                expectedGeneration: myGeneration,
                reason: "Client disconnected before target write."
            )
        }

        do {
            try syncGuardian(imminentWriteFor: fanIndex)
        } catch {
            if needsModeWrite {
                return await rollbackAfterFailedManualWrite(
                    fanIndex: fanIndex,
                    spelling: discoveredSpelling,
                    expectedGeneration: myGeneration,
                    reason: "Guardian sync failed before target write: \(error.localizedDescription)"
                )
            }
            return .error(HelperError(.hardwareWriteFailed, "Guardian sync failed before write: \(error.localizedDescription)"))
        }

        do {
            try performPhysicalWrite(fanIndex: fanIndex) {
                try backend.setFanTargetRPM(
                    index: fanIndex,
                    rpm: clampedRPM,
                    beforeSubmit: {
                        try self.checkBeforeSubmit(clientID: clientID, deadline: nil, peerIsAlive: peerIsAlive)
                    }
                )
            }
        } catch let abort as PreSubmitAbortError {
            return await rollbackAfterFailedManualWrite(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                expectedGeneration: myGeneration,
                reason: abort.helperError.message
            )
        } catch {
            return await rollbackAfterFailedManualWrite(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                expectedGeneration: myGeneration,
                reason: "Target write failed."
            )
        }

        // Bounded async readback verification; if readback fails, roll back immediately!
        let readbackDeadline = nowProvider().advanced(by: Self.targetReadbackTimeout)
        switch await verifyManualReadback(
            fanIndex: fanIndex,
            expectedRPM: clampedRPM,
            expectedSpelling: discoveredSpelling,
            expectedTargetDataType: discoveredTargetDataType,
            clientID: clientID,
            expectedGeneration: myGeneration,
            deadline: readbackDeadline,
            peerIsAlive: peerIsAlive
        ) {
        case .confirmed(let afterFans):
            return .ok(fans: afterFans, message: "Manual target set to \(FanReading.safeRPMText(clampedRPM)) RPM")
        case .ownershipLost:
            return .error(HelperError(.disconnected, "Helper session closed or ownership lost during readback."))
        case .interrupted(let reason):
            return await rollbackAfterFailedManualWrite(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                expectedGeneration: myGeneration,
                reason: reason
            )
        case .failed:
            return await rollbackAfterFailedManualWrite(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                expectedGeneration: myGeneration,
                reason: "Readback verification failed."
            )
        }
    }

    private func handleSetAuto(fanIndex: Int) async -> HelperResponse {
        // If we already own this fan, restore using its pinned spelling and single-fan readback
        // so missing/failing unrelated fan telemetry never blocks relinquishing control.
        if ownedFans[fanIndex] != nil {
            let result = await restoreFansToAuto([fanIndex], captureAllFansOnConfirm: true)
            if result.outcome.allConfirmedAuto && ownedFans[fanIndex] == nil {
                let refreshed = result.allFans ?? result.latestReadings[fanIndex].map { [$0] } ?? []
                return .ok(fans: refreshed, message: "Restored to Auto")
            } else {
                return .error(HelperError(.restoreUnverified, "Auto restore could not be verified for fan \(fanIndex)."))
            }
        }

        let fan: FanReading
        do {
            fan = try backend.readFan(index: fanIndex)
        } catch {
            return .error(HelperError(.hardwareReadFailed, error.localizedDescription))
        }

        if fan.mode == .auto {
            let refreshed = (try? backend.readFans()) ?? [fan]
            return .ok(fans: refreshed, message: "Already in Auto")
        }
        if fan.mode == .systemReserved {
            return .error(HelperError(.unsupportedHardware, fan.controlUnsupportedReason ?? "Fan \(fanIndex) is reserved by system firmware (mode 3) – monitoring only."))
        }
        return .error(HelperError(.foreignManualMode, "Refusing to modify fan \(fanIndex) owned by another controller."))
    }

    private func handleTestFan(
        fanIndex: Int,
        deltaRPM: Double,
        durationSeconds: Double,
        clientID: String,
        peerIsAlive: @Sendable () -> Bool
    ) async -> HelperResponse {
        if testInProgress {
            return .error(HelperError(.testInProgress, "A fan test is already in progress."))
        }
        if !ownedFans.isEmpty {
            return .error(HelperError(.busy, "Cannot run Test fan while manual fan control is active. Switch to Auto first."))
        }
        if let paramErr = HelperValidator.validateTestParameters(deltaRPM: deltaRPM, durationSeconds: durationSeconds) {
            return .error(paramErr)
        }
        guard peerIsAlive() else {
            activeClientID = nil
            return .error(HelperError(.disconnected, "Client disconnected before fan test started."))
        }

        let initialFans: [FanReading]
        do {
            initialFans = try backend.readFans()
        } catch {
            return .error(HelperError(.hardwareReadFailed, error.localizedDescription))
        }

        if let idxErr = HelperValidator.validateFanIndex(fanIndex, fanCount: initialFans.count) {
            return .error(idxErr)
        }
        let fan = initialFans[fanIndex]
        guard fan.isValid else {
            return .error(HelperError(.hardwareReadFailed, fan.controlUnsupportedReason ?? "Fan \(fanIndex) readings are invalid."))
        }
        guard fan.mode != .systemReserved else {
            return .error(HelperError(.unsupportedHardware, fan.controlUnsupportedReason ?? "Fan \(fanIndex) is reserved by system firmware (mode 3) – monitoring only."))
        }
        guard fan.isControllable,
              let discoveredSpelling = fan.modeKeySpelling,
              let discoveredTargetDataType = fan.targetDataType
        else {
            return .error(HelperError(.unsupportedHardware, fan.controlUnsupportedReason ?? "Fan \(fanIndex) does not support safe manual control."))
        }
        guard fan.mode == .auto else {
            return .error(HelperError(.foreignManualMode, "Test fan requires clean macOS Auto mode before starting."))
        }

        // Target must be strictly above BOTH current actual RPM AND existing macOS target RPM
        let baselineRPM = max(fan.actualRPM, fan.targetRPM, fan.minRPM)
        let headroom = fan.maxRPM - baselineRPM
        guard headroom >= HelperProtocolConstants.minTestHeadroomRPM else {
            return .error(HelperError(.insufficientHeadroom, "Fan \(fanIndex) is already near maximum RPM; insufficient headroom for upward test."))
        }
        let targetRPM = min(baselineRPM + deltaRPM, fan.maxRPM)
        let targetTolerance = max(25.0, targetRPM * 0.02)

        // Enforce physical write rate limit for Test Fan takeover (mode + target = 2 physical writes)
        if let rateErr = checkManualWriteBudget(fanIndex: fanIndex, requiredWrites: 2) {
            return .error(rateErr)
        }

        guard peerIsAlive() else {
            activeClientID = nil
            return .error(HelperError(.disconnected, "Client disconnected before fan test started."))
        }

        testInProgress = true
        defer { testInProgress = false }

        nextOwnershipGeneration &+= 1
        let myGeneration = nextOwnershipGeneration

        // Anchor the bounded test deadline to the first takeover attempt.
        let startInstant = nowProvider()
        let deadline = startInstant.advanced(by: .seconds(durationSeconds))
        var peakRPM = fan.actualRPM
        var errorMsg: String?
        var abortedBeforeManualSubmit = false

        do {
            switch submitManualModeTakeover(
                fanIndex: fanIndex,
                spelling: discoveredSpelling,
                generation: myGeneration,
                clientID: clientID,
                deadline: deadline,
                peerIsAlive: peerIsAlive
            ) {
            case .submitted:
                break
            case .abortedBeforeSubmit(let helperError):
                abortedBeforeManualSubmit = true
                throw helperError
            case .failedAfterSubmit(let error):
                throw error
            }

            // Wait/poll for fresh typed Manual with matching spelling, target format, and safe metadata before target write.
            let takeoverCap = startInstant.advanced(by: Self.manualTakeoverTimeout)
            let takeoverDeadline = takeoverCap < deadline ? takeoverCap : deadline
            var takeoverConfirmed = false
            switch await waitForManualTakeover(
                fanIndex: fanIndex,
                expectedSpelling: discoveredSpelling,
                expectedTargetDataType: discoveredTargetDataType,
                clientID: clientID,
                expectedGeneration: myGeneration,
                deadline: takeoverDeadline,
                peerIsAlive: peerIsAlive
            ) {
            case .confirmed(let latchedFan):
                if case .failure(let boundsErr) = HelperValidator.validateRPM(targetRPM, minRPM: latchedFan.minRPM, maxRPM: latchedFan.maxRPM) {
                    errorMsg = "Fan \(fanIndex) bounds changed during takeover: \(boundsErr.message)"
                } else {
                    takeoverConfirmed = true
                }
            case .ownershipLost:
                errorMsg = "Test interrupted by session shutdown."
            case .interrupted(let reason):
                errorMsg = "Test interrupted: \(reason)"
            case .failed(let reason):
                errorMsg = reason
            case .timedOut:
                errorMsg = "Timed out waiting for fan \(fanIndex) to enter manual mode."
            }

            if takeoverConfirmed {
                if Task.isCancelled || sessionClosed || activeClientID != clientID ||
                    ownedFans[fanIndex]?.generation != myGeneration || ownedFans[fanIndex]?.spelling != discoveredSpelling
                {
                    errorMsg = "Test interrupted by session shutdown."
                } else if !peerIsAlive() {
                    activeClientID = nil
                    errorMsg = "Test interrupted: client disconnected."
                } else {
                    try syncGuardian(imminentWriteFor: fanIndex)
                    guard nowProvider() < deadline else {
                        throw HelperError(.timeout, "Fan test deadline expired before the target write.")
                    }
                    do {
                        try performPhysicalWrite(fanIndex: fanIndex) {
                            try backend.setFanTargetRPM(
                                index: fanIndex,
                                rpm: targetRPM,
                                beforeSubmit: {
                                    try self.checkBeforeSubmit(clientID: clientID, deadline: deadline, peerIsAlive: peerIsAlive)
                                }
                            )
                        }
                    } catch let abort as PreSubmitAbortError {
                        throw abort.helperError
                    }

                    // Verify applied manual mode, spelling, target metadata, and target RPM before continuing
                    let readbackCap = nowProvider().advanced(by: Self.targetReadbackTimeout)
                    let readbackDeadline = readbackCap < deadline ? readbackCap : deadline
                    let readbackResult = await verifyManualReadback(
                        fanIndex: fanIndex,
                        expectedRPM: targetRPM,
                        expectedSpelling: discoveredSpelling,
                        expectedTargetDataType: discoveredTargetDataType,
                        clientID: clientID,
                        expectedGeneration: myGeneration,
                        deadline: readbackDeadline,
                        peerIsAlive: peerIsAlive
                    )
                    switch readbackResult {
                    case .ownershipLost:
                        errorMsg = "Test interrupted by session shutdown."
                    case .interrupted(let reason):
                        errorMsg = "Test interrupted: \(reason)"
                    case .failed:
                        errorMsg = "Applied test target (\(FanReading.safeRPMText(targetRPM)) RPM) could not be verified on hardware."
                    case .confirmed:
                        // Sample actual RPM and recheck peer liveness, isControllable, target metadata, spelling, mode, and target on every tick
                        while nowProvider() < deadline {
                            if Task.isCancelled || sessionClosed || activeClientID != clientID ||
                                ownedFans[fanIndex]?.generation != myGeneration
                            {
                                errorMsg = "Test interrupted by session shutdown."
                                break
                            }
                            if !peerIsAlive() {
                                activeClientID = nil
                                errorMsg = "Test interrupted: client disconnected."
                                break
                            }
                            let tickStart = nowProvider()
                            let remaining = tickStart.duration(to: deadline)
                            let step = remaining < .milliseconds(200) ? remaining : .milliseconds(200)
                            if step > .zero {
                                try? await sleepProvider(step)
                            }
                            if Task.isCancelled || sessionClosed || activeClientID != clientID ||
                                ownedFans[fanIndex]?.generation != myGeneration
                            {
                                errorMsg = "Test interrupted by session shutdown."
                                break
                            }
                            if !peerIsAlive() {
                                activeClientID = nil
                                errorMsg = "Test interrupted: client disconnected."
                                break
                            }
                            if nowProvider() <= tickStart {
                                errorMsg = "Test aborted: monotonic clock did not advance."
                                break
                            }
                            do {
                                let sampled = try backend.readFan(index: fanIndex)
                                guard sampled.isControllable, sampled.actualRPM.isFinite else {
                                    errorMsg = "Test aborted: fan \(fanIndex) reported invalid or non-controllable telemetry during test."
                                    break
                                }
                                guard sampled.mode == .manual else {
                                    errorMsg = "Test aborted: fan \(fanIndex) left manual mode unexpectedly (\(sampled.mode.label))."
                                    break
                                }
                                guard sampled.modeKeySpelling == discoveredSpelling else {
                                    errorMsg = "Test aborted: fan \(fanIndex) mode key changed unexpectedly during test."
                                    break
                                }
                                guard sampled.targetDataType == discoveredTargetDataType else {
                                    errorMsg = "Test aborted: fan \(fanIndex) target format changed unexpectedly during test."
                                    break
                                }
                                guard abs(sampled.targetRPM - targetRPM) <= targetTolerance else {
                                    errorMsg = "Test aborted: fan \(fanIndex) target changed unexpectedly (\(FanReading.safeRPMText(sampled.targetRPM)) RPM vs expected \(FanReading.safeRPMText(targetRPM)) RPM)."
                                    break
                                }
                                peakRPM = max(peakRPM, sampled.actualRPM)
                            } catch {
                                errorMsg = "Test aborted: fan \(fanIndex) telemetry read failed (\(error.localizedDescription))."
                                break
                            }
                        }
                    }
                }
            }
        } catch {
            errorMsg = error.localizedDescription
        }

        // Always restore Auto at deadline or on error and verify with bounded settling/release guard.
        // Keep the guarded latest fan reading captured while still owned — never issue an unguarded post-release read.
        // If we aborted before crossing the manual submission boundary, we never owned this fan:
        // observe current hardware mode read-only without writing Auto or claiming ownership.
        let finalFan: FanReading?
        let releaseConfirmed: Bool
        if abortedBeforeManualSubmit && ownedFans[fanIndex] == nil {
            finalFan = try? backend.readFan(index: fanIndex)
            releaseConfirmed = finalFan.map {
                AutoRecoveryLogic.isValidConfirmedAuto($0, expectedSpelling: discoveredSpelling)
            } == true
        } else {
            let releaseResult = await restoreOwnedFansWithReadings()
            finalFan = releaseResult.latestReadings[fanIndex]
            releaseConfirmed = releaseResult.outcome.allConfirmedAuto
        }
        let finalMode = (finalFan?.isValid == true) ? (finalFan?.mode ?? .unknown) : .unknown
        let autoConfirmed = releaseConfirmed
            && ownedFans[fanIndex] == nil
            && finalFan.map { AutoRecoveryLogic.isValidConfirmedAuto($0, expectedSpelling: discoveredSpelling) } == true

        if let sampled = finalFan, sampled.isValid, sampled.actualRPM.isFinite {
            peakRPM = max(peakRPM, sampled.actualRPM)
        }

        // Verify a real upward RPM increase occurred (no false success!)
        let minExpectedGain = min(200.0, deltaRPM * 0.25)
        if errorMsg == nil && (peakRPM - fan.actualRPM) < minExpectedGain {
            errorMsg = "Fan RPM did not show an upward increase (before \(FanReading.safeRPMText(fan.actualRPM)) RPM, peak \(FanReading.safeRPMText(peakRPM)) RPM)."
        }
        if !autoConfirmed {
            let restoreErr = "Auto restore could not be confirmed on hardware."
            errorMsg = errorMsg.map { "\($0) \(restoreErr)" } ?? restoreErr
        }

        let elapsed = startInstant.duration(to: nowProvider())
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        let outcome = FanTestOutcome(
            fanIndex: fanIndex,
            beforeRPM: fan.actualRPM,
            targetRPM: targetRPM,
            peakRPM: peakRPM,
            durationSeconds: elapsedSeconds,
            autoConfirmed: autoConfirmed,
            finalMode: finalMode,
            errorMessage: errorMsg
        )
        return .testFanResult(outcome)
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(aBytes, bBytes) {
            diff |= (x ^ y)
        }
        return diff == 0
    }
}
