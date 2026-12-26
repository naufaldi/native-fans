import Foundation
import Darwin

/// Owns the client side of the helper socket. Shutdown wakes a blocked read immediately.
/// The last operation using the descriptor closes it, even after a new session has started.
package final class InterruptibleSocketConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int32?
    private var authenticated = false
    private var pending: [Int32: Int] = [:]

    package init() {}

    deinit { interrupt() }

    package var isActive: Bool {
        lock.withLock { authenticated && current != nil }
    }

    package func install(fd: Int32) {
        lock.withLock {
            retireCurrent()
            current = fd
        }
    }

    package func markAuthenticated(fd: Int32) -> Bool {
        lock.withLock {
            guard current == fd else { return false }
            authenticated = true
            return true
        }
    }

    package func beginIO() -> Int32? {
        lock.withLock {
            guard let fd = current else { return nil }
            pending[fd, default: 0] += 1
            return fd
        }
    }

    package func endIO(fd: Int32, failed: Bool) {
        lock.withLock {
            guard let count = pending[fd] else { return }
            if failed && fd == current { retireCurrent() }
            if count == 1 {
                pending.removeValue(forKey: fd)
                if fd != current { Darwin.close(fd) }
            } else {
                pending[fd] = count - 1
            }
        }
    }

    package func interrupt() {
        lock.withLock { retireCurrent() }
    }

    // Called with the lock held. Never unlock between choosing an FD and shutting
    // it down, since another thread could otherwise close it and the OS could reuse it.
    private func retireCurrent() {
        guard let fd = current else { return }
        current = nil
        authenticated = false
        Darwin.shutdown(fd, SHUT_RDWR)
        if pending[fd] == nil { Darwin.close(fd) }
    }
}
