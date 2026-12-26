import Foundation
import SMCKit
import HelperProtocol
import FanCore

/// Deterministic simulated SMC hardware backend for unit and adversarial tests.
/// Lives exclusively in the test-only FanTestSupport target so zero simulator symbols ship in Release.
public final class SimulatedSMC: FanHardwareBackend, FanReadingProvider, @unchecked Sendable {
    public struct WriteEvent: Sendable, Equatable {
        public let fanIndex: Int
        public let kind: String // "mode:manual", "mode:auto", "target"
        public let value: Double
        public let modeKey: String?

        public init(fanIndex: Int, kind: String, value: Double, modeKey: String? = nil) {
            self.fanIndex = fanIndex
            self.kind = kind
            self.value = value
            self.modeKey = modeKey
        }
    }

    public struct PendingTransition: Sendable {
        public let fanIndex: Int
        public let dueAt: ContinuousClock.Instant
        public let mode: FanHardwareMode?
        public let targetRPM: Double?
        public let actualRPM: Double?
        public let modeKeySpelling: FanModeKeySpelling??
        public let targetDataType: String??

        public init(
            fanIndex: Int,
            dueAt: ContinuousClock.Instant,
            mode: FanHardwareMode? = nil,
            targetRPM: Double? = nil,
            actualRPM: Double? = nil,
            modeKeySpelling: FanModeKeySpelling?? = nil,
            targetDataType: String?? = nil
        ) {
            self.fanIndex = fanIndex
            self.dueAt = dueAt
            self.mode = mode
            self.targetRPM = targetRPM
            self.actualRPM = actualRPM
            self.modeKeySpelling = modeKeySpelling
            self.targetDataType = targetDataType
        }
    }

    private let lock = NSLock()
    private var fans: [FanReading]
    private let nowProvider: @Sendable () -> ContinuousClock.Instant
    private var pendingTransitions: [PendingTransition] = []
    public private(set) var writeLog: [WriteEvent] = []
    public var failNextModeWrite: Bool = false
    /// Simulates an ambiguous mode write error: flips hardware to manual (immediately or after `manualTakeoverDelay`) AND throws.
    public var ambiguousFailNextModeWrite: Bool = false
    public var failNextTargetWrite: Bool = false
    public var failNextAutoRestore: Bool = false
    public var ignoreAutoRestoreHardware: Bool = false
    public var simulateSpinUpOnTarget: Bool = true
    public var failReadFans: Bool = false
    public var failReadFanIndices: Set<Int> = []
    public var failReadFanOnCallNumber: Int? = nil
    private var singleFanReadCount: Int = 0
    public var mutateTargetOnReadCount: (callNumber: Int, newTarget: Double)? = nil
    public var mutateModeOnReadCount: (callNumber: Int, newMode: FanHardwareMode)? = nil
    public var mutateTargetDataTypeOnReadCount: (callNumber: Int, newTargetDataType: String?)? = nil
    /// Mirrors SMCFanWriter's strict pre-write check: refuses target RPM writes unless visible mode is `.manual`.
    public var requireManualModeForTargetWrite: Bool = false
    /// Delay before an accepted (or ambiguously-failed) manual mode write becomes visible on reads.
    public var manualTakeoverDelay: Duration = .zero
    /// Delay before an accepted target RPM write becomes visible on reads.
    public var targetApplyDelay: Duration = .zero
    /// Delay before an accepted Auto mode write becomes visible on reads.
    public var autoReleaseDelay: Duration = .zero

    public init(
        fans: [FanReading],
        nowProvider: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.fans = fans
        self.nowProvider = nowProvider
    }

    private func applyDueTransitionsLocked() {
        guard !pendingTransitions.isEmpty else { return }
        let now = nowProvider()
        var remaining: [PendingTransition] = []
        for transition in pendingTransitions {
            if transition.dueAt <= now {
                if transition.fanIndex >= 0, transition.fanIndex < fans.count {
                    let cur = fans[transition.fanIndex]
                    let nextMode = transition.mode ?? cur.mode
                    let nextTarget = transition.targetRPM ?? cur.targetRPM
                    let nextActual = transition.actualRPM ?? cur.actualRPM
                    let nextSpelling = transition.modeKeySpelling ?? cur.modeKeySpelling
                    let nextTargetDataType = transition.targetDataType ?? cur.targetDataType
                    fans[transition.fanIndex] = FanReading(
                        index: cur.index,
                        name: cur.name,
                        actualRPM: nextActual,
                        minRPM: cur.minRPM,
                        maxRPM: cur.maxRPM,
                        targetRPM: nextTarget,
                        mode: nextMode,
                        modeKeySpelling: nextSpelling,
                        targetDataType: nextTargetDataType,
                        controlUnsupportedReason: cur.controlUnsupportedReason,
                        timestamp: Date()
                    )
                }
            } else {
                remaining.append(transition)
            }
        }
        pendingTransitions = remaining
    }

    public func scheduleTransition(
        fanIndex: Int,
        after delay: Duration,
        mode: FanHardwareMode? = nil,
        targetRPM: Double? = nil,
        actualRPM: Double? = nil,
        modeKeySpelling: FanModeKeySpelling?? = nil,
        targetDataType: String?? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let dueAt = nowProvider().advanced(by: delay)
        pendingTransitions.append(PendingTransition(
            fanIndex: fanIndex,
            dueAt: dueAt,
            mode: mode,
            targetRPM: targetRPM,
            actualRPM: actualRPM,
            modeKeySpelling: modeKeySpelling,
            targetDataType: targetDataType
        ))
    }

    public func readFans() throws -> [FanReading] {
        lock.lock()
        defer { lock.unlock() }
        applyDueTransitionsLocked()
        if failReadFans || !failReadFanIndices.isEmpty {
            throw SMCError.readFailed(key: "FNum", code: -5)
        }
        return fans
    }

    public func readFan(index: Int) throws -> FanReading {
        lock.lock()
        defer { lock.unlock() }
        applyDueTransitionsLocked()
        singleFanReadCount += 1
        if failReadFans || failReadFanIndices.contains(index) {
            throw SMCError.readFailed(key: "F\(index)Ac", code: -5)
        }
        if let targetCall = failReadFanOnCallNumber, singleFanReadCount == targetCall {
            throw SMCError.readFailed(key: "F\(index)Ac", code: -6)
        }
        guard index >= 0, index < fans.count else {
            throw SMCError.invalidKey("F\(index)Ac")
        }
        if let mut = mutateTargetOnReadCount, singleFanReadCount == mut.callNumber {
            let cur = fans[index]
            fans[index] = FanReading(
                index: cur.index,
                name: cur.name,
                actualRPM: cur.actualRPM,
                minRPM: cur.minRPM,
                maxRPM: cur.maxRPM,
                targetRPM: mut.newTarget,
                mode: cur.mode,
                modeKeySpelling: cur.modeKeySpelling,
                targetDataType: cur.targetDataType,
                controlUnsupportedReason: cur.controlUnsupportedReason,
                timestamp: Date()
            )
        }
        if let mut = mutateModeOnReadCount, singleFanReadCount == mut.callNumber {
            let cur = fans[index]
            fans[index] = FanReading(
                index: cur.index,
                name: cur.name,
                actualRPM: cur.actualRPM,
                minRPM: cur.minRPM,
                maxRPM: cur.maxRPM,
                targetRPM: cur.targetRPM,
                mode: mut.newMode,
                modeKeySpelling: cur.modeKeySpelling,
                targetDataType: cur.targetDataType,
                controlUnsupportedReason: cur.controlUnsupportedReason,
                timestamp: Date()
            )
        }
        if let mut = mutateTargetDataTypeOnReadCount, singleFanReadCount == mut.callNumber {
            let cur = fans[index]
            fans[index] = FanReading(
                index: cur.index,
                name: cur.name,
                actualRPM: cur.actualRPM,
                minRPM: cur.minRPM,
                maxRPM: cur.maxRPM,
                targetRPM: cur.targetRPM,
                mode: cur.mode,
                modeKeySpelling: cur.modeKeySpelling,
                targetDataType: mut.newTargetDataType,
                controlUnsupportedReason: cur.controlUnsupportedReason,
                timestamp: Date()
            )
        }
        return fans[index]
    }

    public func setFanMode(
        index: Int,
        manual: Bool,
        spelling: FanModeKeySpelling,
        beforeSubmit: () throws -> Void = {}
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        applyDueTransitionsLocked()
        let key = spelling.key(forFanIndex: index)
        guard index >= 0, index < fans.count else {
            throw SMCError.invalidKey(key)
        }
        let current = fans[index]
        if let expected = current.modeKeySpelling, expected != spelling {
            throw HelperError(.unsupportedHardware, "Mode key spelling mismatch: expected \(expected.key(forFanIndex: index)), got \(key).")
        }
        if manual {
            try beforeSubmit()
        }
        if manual && ambiguousFailNextModeWrite {
            ambiguousFailNextModeWrite = false
            writeLog.append(WriteEvent(fanIndex: index, kind: "mode:manual(ambiguous)", value: 1, modeKey: key))
            if manualTakeoverDelay > .zero {
                pendingTransitions.append(PendingTransition(
                    fanIndex: index,
                    dueAt: nowProvider().advanced(by: manualTakeoverDelay),
                    mode: .manual
                ))
            } else {
                fans[index] = FanReading(
                    index: current.index,
                    name: current.name,
                    actualRPM: current.actualRPM,
                    minRPM: current.minRPM,
                    maxRPM: current.maxRPM,
                    targetRPM: current.targetRPM,
                    mode: .manual,
                    modeKeySpelling: current.modeKeySpelling,
                    targetDataType: current.targetDataType,
                    controlUnsupportedReason: current.controlUnsupportedReason,
                    timestamp: Date()
                )
            }
            throw SMCError.readFailed(key: key, code: -2)
        }
        if manual && failNextModeWrite {
            failNextModeWrite = false
            throw SMCError.readFailed(key: key, code: -1)
        }
        if !manual && failNextAutoRestore {
            failNextAutoRestore = false
            throw SMCError.readFailed(key: key, code: -1)
        }
        writeLog.append(WriteEvent(fanIndex: index, kind: manual ? "mode:manual" : "mode:auto", value: manual ? 1 : 0, modeKey: key))
        if !manual && ignoreAutoRestoreHardware {
            // Hardware silently failed to switch back to Auto (for unverified restore test)
            return
        }
        let delay = manual ? manualTakeoverDelay : autoReleaseDelay
        if delay > .zero {
            pendingTransitions.append(PendingTransition(
                fanIndex: index,
                dueAt: nowProvider().advanced(by: delay),
                mode: manual ? .manual : .auto,
                targetRPM: manual ? nil : current.minRPM,
                actualRPM: manual ? nil : current.minRPM + 10
            ))
        } else {
            fans[index] = FanReading(
                index: current.index,
                name: current.name,
                actualRPM: manual ? current.actualRPM : current.minRPM + 10,
                minRPM: current.minRPM,
                maxRPM: current.maxRPM,
                targetRPM: manual ? current.targetRPM : current.minRPM,
                mode: manual ? .manual : .auto,
                modeKeySpelling: current.modeKeySpelling,
                targetDataType: current.targetDataType,
                controlUnsupportedReason: current.controlUnsupportedReason,
                timestamp: Date()
            )
        }
    }

    public func setFanTargetRPM(
        index: Int,
        rpm: Double,
        beforeSubmit: () throws -> Void = {}
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        applyDueTransitionsLocked()
        guard index >= 0, index < fans.count else {
            throw SMCError.invalidKey("F\(index)Tg")
        }
        let current = fans[index]
        if requireManualModeForTargetWrite && current.mode != .manual {
            throw HelperError(.unsupportedHardware, "Fan \(index) is in \(current.mode.label) mode; refusing target RPM write.")
        }
        try beforeSubmit()
        if failNextTargetWrite {
            failNextTargetWrite = false
            throw SMCError.readFailed(key: "F\(index)Tg", code: -1)
        }
        writeLog.append(WriteEvent(fanIndex: index, kind: "target", value: rpm, modeKey: "F\(index)Tg"))
        let newActual = simulateSpinUpOnTarget ? rpm : current.actualRPM
        if targetApplyDelay > .zero {
            pendingTransitions.append(PendingTransition(
                fanIndex: index,
                dueAt: nowProvider().advanced(by: targetApplyDelay),
                targetRPM: rpm,
                actualRPM: newActual
            ))
        } else {
            fans[index] = FanReading(
                index: current.index,
                name: current.name,
                actualRPM: newActual,
                minRPM: current.minRPM,
                maxRPM: current.maxRPM,
                targetRPM: rpm,
                mode: current.mode,
                modeKeySpelling: current.modeKeySpelling,
                targetDataType: current.targetDataType,
                controlUnsupportedReason: current.controlUnsupportedReason,
                timestamp: Date()
            )
        }
    }

    public func removeFan(at index: Int) {
        lock.lock()
        defer { lock.unlock() }
        fans.removeAll { $0.index == index }
    }

    public func getWriteLog() -> [WriteEvent] {
        lock.lock()
        defer { lock.unlock() }
        return writeLog
    }

    public func setFanState(index: Int, reading: FanReading) {
        lock.lock()
        defer { lock.unlock() }
        guard index >= 0, index < fans.count else { return }
        fans[index] = reading
    }
}

/// In-memory FanWriterClient backed by HelperSession + SimulatedSMC for deterministic tests.
public actor SimulatedFanWriterClient: FanWriterClient {
    public let session: HelperSession
    private let token: String
    private let clientID: String
    private var connected = false
    public var ensureSessionCount: Int = 0
    public var heartbeatCount: Int = 0
    public var failNextHeartbeat: Bool = false

    public init(session: HelperSession, token: String, clientID: String = "test-client") {
        self.session = session
        self.token = token
        self.clientID = clientID
    }

    public var isSessionActive: Bool { connected }

    public func setFailNextHeartbeat(_ fail: Bool) {
        self.failNextHeartbeat = fail
    }

    public func ensureSession() async throws {
        if connected { return }
        ensureSessionCount += 1
        let resp = await session.handle(.hello(protocolVersion: HelperProtocolConstants.protocolVersion, token: token), clientID: clientID)
        switch resp {
        case .ok:
            connected = true
        case .error(let err):
            throw err
        default:
            throw HelperError(.disconnected, "Unexpected hello response.")
        }
    }

    public func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] {
        guard connected else { throw HelperError(.helperNotRunning, "Session not active.") }
        let resp = await session.handle(.setManual(fanIndex: fanIndex, rpm: rpm), clientID: clientID)
        switch resp {
        case .ok(let fans, _): return fans ?? []
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected response.")
        }
    }

    public func setAuto(fanIndex: Int) async throws -> [FanReading] {
        guard connected else { throw HelperError(.helperNotRunning, "Session not active.") }
        let resp = await session.handle(.setAuto(fanIndex: fanIndex), clientID: clientID)
        switch resp {
        case .ok(let fans, _): return fans ?? []
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected response.")
        }
    }

    public func releaseAll() async throws -> ReleaseOutcome {
        guard connected else { return ReleaseOutcome(releasedFans: [], unverifiedFans: []) }
        let resp = await session.handle(.releaseAll, clientID: clientID)
        switch resp {
        case .releaseResult(let outcome): return outcome
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected response.")
        }
    }

    public func heartbeat() async throws {
        guard connected else { return }
        heartbeatCount += 1
        if failNextHeartbeat {
            failNextHeartbeat = false
            connected = false
            throw HelperError(.disconnected, "Simulated helper disconnect.")
        }
        let resp = await session.handle(.heartbeat, clientID: clientID)
        if case .error(let err) = resp { throw err }
    }

    public func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
        try await ensureSession()
        let resp = await session.handle(.testFan(fanIndex: fanIndex, deltaRPM: deltaRPM, durationSeconds: durationSeconds), clientID: clientID)
        switch resp {
        case .testFanResult(let outcome): return outcome
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected response.")
        }
    }

    public func disconnect() async {
        _ = await session.clientDisconnected(clientID: clientID)
        connected = false
    }
}
