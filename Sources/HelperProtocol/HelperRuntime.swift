import Foundation
import Darwin
import Dispatch
import SMCKit

private final class SyncBox<T>: @unchecked Sendable {
    var value: T?
    init() {}
}

/// Bridges an async operation synchronously from a nonisolated queue without
/// inheriting `@MainActor` isolation.
package nonisolated func helperRunSync<T: Sendable>(
    _ operation: @escaping @Sendable () async -> T
) -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = SyncBox<T>()
    Task.detached(priority: .userInitiated) {
        box.value = await operation()
        sem.signal()
    }
    sem.wait()
    return box.value!
}

// MARK: - Unix Domain Socket Framing

package enum HelperSocketFraming {
    package nonisolated static func readLine(from fd: Int32, maxBytes: Int = 65_536) -> Data? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < maxBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                if byte == 0x0A { return data }
                data.append(byte)
            } else if n == 0 {
                return nil
            } else {
                if errno == EINTR { continue }
                return nil
            }
        }
        return nil
    }

    package nonisolated static func writeLine(_ data: Data, to fd: Int32) -> Bool {
        var framed = data
        framed.append(0x0A)
        return framed.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            var total = 0
            while total < framed.count {
                let n = Darwin.write(fd, base.advanced(by: total), framed.count - total)
                if n > 0 { total += n }
                else if n < 0 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
    }
}

// MARK: - Active Client Socket Tracker

package final class ActiveSocketTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var clientFD: Int32 = -1

    package nonisolated init() {}

    package nonisolated func set(_ fd: Int32) {
        lock.lock()
        clientFD = fd
        lock.unlock()
    }

    package nonisolated func isActiveClientAlive(expectedFD: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard clientFD >= 0, clientFD == expectedFD else { return false }
        return SocketPeerLiveness.isPeerAlive(fd: clientFD)
    }

    package nonisolated func shutdownActiveClient() {
        lock.lock()
        let fd = clientFD
        clientFD = -1
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        lock.unlock()
    }
}

// MARK: - Serialized Idempotent Shutdown Coordinator

/// Serializes helper teardown onto a dedicated nonisolated queue so overlapping
/// callers (watchdog, signals, sleep watcher, socket loop exit) block until the
/// single restore/shutdown pass finishes and observe the same exit code.
package final class HelperShutdownCoordinator: @unchecked Sendable {
    private let shutdownQueue = DispatchQueue(label: "local.nativefans.helper.shutdown", qos: .userInitiated)
    private let activeClient: ActiveSocketTracker
    private let session: HelperSession
    private let onCleanupResources: @Sendable (_ confirmedAllAuto: Bool) -> Void
    private var completed = false
    private var exitCode: Int32 = 0

    package nonisolated init(
        activeClient: ActiveSocketTracker,
        session: HelperSession,
        onCleanupResources: @escaping @Sendable (_ confirmedAllAuto: Bool) -> Void
    ) {
        self.activeClient = activeClient
        self.session = session
        self.onCleanupResources = onCleanupResources
    }

    package nonisolated func performRelease() -> Int32 {
        shutdownQueue.sync {
            if completed {
                return exitCode
            }

            activeClient.shutdownActiveClient()
            let session = self.session
            let outcome = helperRunSync {
                await session.shutdown()
            }
            onCleanupResources(outcome.allConfirmedAuto)

            let code: Int32 = outcome.allConfirmedAuto ? 0 : 1
            exitCode = code
            completed = true
            return code
        }
    }
}

// MARK: - Dedicated-Queue Signal Sources (SIGTERM / SIGINT)

package final class HelperSignalSources: @unchecked Sendable {
    private let lock = NSLock()
    private let signalQueue: DispatchQueue
    private var termSource: (any DispatchSourceSignal)?
    private var intSource: (any DispatchSourceSignal)?

    package nonisolated init(
        onSignal: @escaping @Sendable (Int32) -> Void
    ) {
        let queue = DispatchQueue(label: "local.nativefans.helper.signals", qos: .userInitiated)
        self.signalQueue = queue

        Darwin.signal(SIGTERM, SIG_IGN)
        Darwin.signal(SIGINT, SIG_IGN)

        let termHandler: @Sendable () -> Void = {
            onSignal(SIGTERM)
        }
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        term.setEventHandler(handler: DispatchWorkItem(block: termHandler))
        term.resume()

        let intHandler: @Sendable () -> Void = {
            onSignal(SIGINT)
        }
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        intSrc.setEventHandler(handler: DispatchWorkItem(block: intHandler))
        intSrc.resume()

        self.termSource = term
        self.intSource = intSrc
    }

    package nonisolated func cancel() {
        let (term, intSrc): ((any DispatchSourceSignal)?, (any DispatchSourceSignal)?) = lock.withLock {
            let sources = (termSource, intSource)
            termSource = nil
            intSource = nil
            return sources
        }
        term?.cancel()
        intSrc?.cancel()
    }

    deinit {
        cancel()
    }
}

// MARK: - Dedicated-Queue Monotonic Lease Watchdog

package final class HelperWatchdogTimer: @unchecked Sendable {
    private let lock = NSLock()
    private let watchdogQueue: DispatchQueue
    private var timer: (any DispatchSourceTimer)?

    package nonisolated init(
        session: HelperSession,
        startupTimeout: Duration = .seconds(20),
        tickInterval: DispatchTimeInterval = .seconds(1),
        nowProvider: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        onExpired: @escaping @Sendable () -> Void
    ) {
        let queue = DispatchQueue(label: "local.nativefans.helper.watchdog", qos: .userInitiated)
        self.watchdogQueue = queue
        let startupDeadline = nowProvider().advanced(by: startupTimeout)
        let source = DispatchSource.makeTimerSource(queue: queue)
        self.timer = source

        source.schedule(deadline: .now() + tickInterval, repeating: tickInterval)
        let handler: @Sendable () -> Void = { [weak self] in
            let expired: Bool = helperRunSync {
                let hasClient = await session.hasActiveClient
                if !hasClient && nowProvider() >= startupDeadline {
                    return true
                }
                return await session.isLeaseExpired()
            }
            if expired {
                self?.cancel()
                onExpired()
            }
        }
        source.setEventHandler(handler: DispatchWorkItem(block: handler))
        source.resume()
    }

    package nonisolated func cancel() {
        let source: (any DispatchSourceTimer)? = lock.withLock {
            let existing = timer
            timer = nil
            return existing
        }
        source?.cancel()
    }

    deinit {
        cancel()
    }
}

// MARK: - Blocking Unix Domain Socket Server Loop

package enum HelperSocketServerLoop {
    package nonisolated static func run(
        serverFD: Int32,
        expectedUID: uid_t,
        expectedPID: pid_t,
        activeClient: ActiveSocketTracker,
        session: HelperSession
    ) {
        let socketQueue = DispatchQueue(label: "local.nativefans.helper.socket", qos: .userInitiated)
        socketQueue.sync {
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()

            while true {
                let clientFD = Darwin.accept(serverFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }

                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                guard SocketPeerAuth.verifyPeer(fd: clientFD, expectedUID: expectedUID, expectedPID: expectedPID) else {
                    Darwin.close(clientFD)
                    continue
                }

                activeClient.set(clientFD)
                let clientID = "pid-\(expectedPID)-fd-\(clientFD)"
                while let lineData = HelperSocketFraming.readLine(from: clientFD) {
                    guard let req = try? decoder.decode(HelperRequest.self, from: lineData) else {
                        if let encoded = try? encoder.encode(HelperResponse.error(HelperError(.wrongProtocolVersion, "Malformed request frame."))) {
                            _ = HelperSocketFraming.writeLine(encoded, to: clientFD)
                        }
                        break
                    }
                    let response = helperRunSync {
                        await session.handle(
                            req,
                            clientID: clientID,
                            peerIsAlive: { activeClient.isActiveClientAlive(expectedFD: clientFD) }
                        )
                    }
                    if let encoded = try? encoder.encode(response) {
                        if !HelperSocketFraming.writeLine(encoded, to: clientFD) { break }
                    } else if let fallback = try? encoder.encode(HelperResponse.error(HelperError(.hardwareReadFailed, "Response could not be serialized."))) {
                        if !HelperSocketFraming.writeLine(fallback, to: clientFD) { break }
                    } else {
                        break
                    }
                }

                activeClient.shutdownActiveClient()
                break
            }
        }
    }
}
