import Foundation

package final class VirtualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant = ContinuousClock.now

    package init() {}

    package func now() -> ContinuousClock.Instant {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    package func advance(by duration: Duration) {
        lock.lock()
        defer { lock.unlock() }
        current = current.advanced(by: duration)
    }
}
