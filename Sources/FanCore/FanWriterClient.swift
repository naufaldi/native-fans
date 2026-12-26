import Foundation
import SMCKit
import HelperProtocol

/// Client interface used by NativeFansModel to talk to the on-demand session helper (or a mock in tests).
public protocol FanWriterClient: Sendable {
    var isSessionActive: Bool { get async }
    func ensureSession() async throws
    func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading]
    func setAuto(fanIndex: Int) async throws -> [FanReading]
    func releaseAll() async throws -> ReleaseOutcome
    func heartbeat() async throws
    func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome
    func disconnect() async
    /// Synchronously interrupts any in-flight blocking socket I/O without waiting on actor reentrancy.
    nonisolated func interrupt()
}

public extension FanWriterClient {
    nonisolated func interrupt() {}
}

/// Races graceful release against an independent one-shot background timer so lifecycle quit,
/// SIGTERM, and SIGINT are strictly bounded even when a socket, writer actor, or MainActor is stalled.
/// Guarantees `onFinish` is called at most once and never awaits uncooperative work past the deadline.
public final class BoundedShutdownCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let budget: Duration
    private let onInterrupt: @Sendable () -> Void
    private let gracefulRelease: @Sendable () async -> Void
    private let onFinish: @Sendable (_ timedOut: Bool) -> Void

    private var didBegin = false
    private var didFinish = false
    private var timer: DispatchSourceTimer?

    public init(
        budget: Duration = .milliseconds(1800),
        queueLabel: String = "local.nativefans.shutdown",
        onInterrupt: @escaping @Sendable () -> Void,
        gracefulRelease: @escaping @Sendable () async -> Void,
        onFinish: @escaping @Sendable (_ timedOut: Bool) -> Void
    ) {
        self.budget = budget
        self.queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.onInterrupt = onInterrupt
        self.gracefulRelease = gracefulRelease
        self.onFinish = onFinish
    }

    public func begin() {
        lock.lock()
        guard !didBegin else {
            lock.unlock()
            return
        }
        didBegin = true

        // Capture `self` strongly until `completeOnce` cancels the timer and invokes `onFinish`,
        // so callers do not have to retain the coordinator externally and continuations never leak.
        let timerSource = DispatchSource.makeTimerSource(queue: queue)
        let nanos = max(1, Int(budget.components.seconds) * 1_000_000_000 + Int(budget.components.attoseconds / 1_000_000_000))
        timerSource.schedule(deadline: .now() + .nanoseconds(nanos), leeway: .milliseconds(5))
        timerSource.setEventHandler { self.completeOnce(timedOut: true) }
        self.timer = timerSource
        timerSource.resume()
        lock.unlock()

        Task.detached(priority: .userInitiated) {
            await self.gracefulRelease()
            self.completeOnce(timedOut: false)
        }
    }

    private func completeOnce(timedOut: Bool) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let activeTimer = timer
        timer = nil
        lock.unlock()

        activeTimer?.setEventHandler {}
        activeTimer?.cancel()
        if timedOut { onInterrupt() }
        onFinish(timedOut)
    }
}
