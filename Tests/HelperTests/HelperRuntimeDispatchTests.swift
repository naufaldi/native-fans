import Testing
import Foundation
import Darwin
import Dispatch
import HelperProtocol
import SMCKit
import FanTestSupport

private func makeRuntimeTestFan(
    index: Int = 0,
    actual: Double = 1200,
    min: Double = 1199,
    max: Double = 7199,
    target: Double = 1199,
    mode: FanHardwareMode = .auto
) -> FanReading {
    FanReading(index: index, name: "Fan \(index)", actualRPM: actual, minRPM: min, maxRPM: max, targetRPM: target, mode: mode)
}

private nonisolated func currentDispatchQueueLabel() -> String {
    String(cString: __dispatch_queue_get_label(nil))
}

private func bindTempUnixSocket(at path: String) throws -> Int32 {
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard path.utf8.count <= maxPathLen else {
        Darwin.close(fd)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
    }
    _ = path.withCString { cstr in
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            strncpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, maxPathLen)
        }
    }
    let bindRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bindRC == 0, listen(fd, 4) == 0 else {
        let err = errno
        Darwin.close(fd)
        unlink(path)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }
    return fd
}

private func connectTempUnixSocket(at path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    _ = path.withCString { cstr in
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            strncpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, maxPathLen)
        }
    }
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        let err = errno
        Darwin.close(fd)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }
    return fd
}

private func sendRequest(_ req: HelperRequest, over fd: Int32) throws -> HelperResponse {
    let data = try JSONEncoder().encode(req)
    guard HelperSocketFraming.writeLine(data, to: fd) else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
    }
    guard let respData = HelperSocketFraming.readLine(from: fd) else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))
    }
    return try JSONDecoder().decode(HelperResponse.self, from: respData)
}

private final class AtomicRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var nowCalls = 0
    var cleanupCount = 0
    var cleanupQueueLabel = ""
    var cleanupIsMainThread = true
    var cleanupConfirmedAuto = false
    var expiredQueueLabel = ""
    var expiredIsMainThread = true
    var expiredExitCode: Int32 = -1

    func recordNowCall() -> Int {
        lock.withLock {
            nowCalls += 1
            return nowCalls
        }
    }

    func recordCleanup(queueLabel: String, isMainThread: Bool, confirmedAuto: Bool) {
        lock.withLock {
            cleanupCount += 1
            cleanupQueueLabel = queueLabel
            cleanupIsMainThread = isMainThread
            cleanupConfirmedAuto = confirmedAuto
        }
    }

    func recordExpired(queueLabel: String, isMainThread: Bool, exitCode: Int32) {
        lock.withLock {
            expiredQueueLabel = queueLabel
            expiredIsMainThread = isMainThread
            expiredExitCode = exitCode
        }
    }

    func snapshot() -> (nowCalls: Int, cleanupCount: Int, cleanupQueueLabel: String, cleanupIsMainThread: Bool, cleanupConfirmedAuto: Bool, expiredQueueLabel: String, expiredIsMainThread: Bool, expiredExitCode: Int32) {
        lock.withLock {
            (nowCalls, cleanupCount, cleanupQueueLabel, cleanupIsMainThread, cleanupConfirmedAuto, expiredQueueLabel, expiredIsMainThread, expiredExitCode)
        }
    }
}

private struct SignalChildProof: Codable {
    let signal: Int32
    let queueLabel: String
    let isMainThread: Bool
    let cleanupCount: Int
    let cleanupQueueLabel: String
    let confirmedAllAuto: Bool
    let fanModeAfterShutdown: String
    let firstExitCode: Int32
    let secondExitCode: Int32
}

private func buildSignalChildArguments() throws -> (executableURL: URL, arguments: [String]) {
    let args = ProcessInfo.processInfo.arguments
    guard let exe = args.first else {
        throw NSError(domain: "HelperRuntimeDispatchTests", code: 1)
    }

    var childArgs: [String] = []
    var i = 1
    while i < args.count {
        let arg = args[i]
        if arg == "--test-bundle-path" || arg == "--testing-library" {
            if i + 1 < args.count {
                childArgs.append(arg)
                childArgs.append(args[i + 1])
                i += 2
                continue
            }
        }
        i += 1
    }
    childArgs.append(contentsOf: ["--filter", "HelperRuntimeDispatchTests/disposableSignalChildEntrypoint"])
    return (URL(fileURLWithPath: exe), childArgs)
}

private func runSignalChildTest(signalName: String, signalNumber: Int32) throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("nf-sig-\(signalName)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let readyFile = tempDir.appendingPathComponent("ready")
    let resultFile = tempDir.appendingPathComponent("result.json")

    let (exeURL, childArgs) = try buildSignalChildArguments()
    let proc = Process()
    proc.executableURL = exeURL
    proc.arguments = childArgs
    var env = ProcessInfo.processInfo.environment
    env["NATIVEFANS_SIGNAL_CHILD_EXPECT"] = signalName
    env["NATIVEFANS_SIGNAL_CHILD_READY_FILE"] = readyFile.path
    env["NATIVEFANS_SIGNAL_CHILD_RESULT_FILE"] = resultFile.path
    proc.environment = env
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice

    try proc.run()
    defer {
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            proc.waitUntilExit()
        }
    }

    // Wait for child to arm HelperSignalSources and enter Manual mode
    let readyDeadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !FileManager.default.fileExists(atPath: readyFile.path) {
        if !proc.isRunning {
            Issue.record("Signal child exited prematurely with status \(proc.terminationStatus) reason \(proc.terminationReason.rawValue)")
            return
        }
        if ContinuousClock.now >= readyDeadline {
            Issue.record("Timed out waiting for signal child to become ready")
            return
        }
        usleep(10_000)
    }

    // Deliver the real POSIX signal to the isolated disposable child
    #expect(Darwin.kill(proc.processIdentifier, signalNumber) == 0)

    let exitDeadline = ContinuousClock.now.advanced(by: .seconds(10))
    while proc.isRunning && ContinuousClock.now < exitDeadline {
        usleep(10_000)
    }
    #expect(!proc.isRunning)
    if proc.isRunning { return }

    #expect(proc.terminationReason == .exit)
    #expect(proc.terminationStatus == 0)

    let proofData = try Data(contentsOf: resultFile)
    let proof = try JSONDecoder().decode(SignalChildProof.self, from: proofData)
    #expect(proof.signal == signalNumber)
    #expect(proof.queueLabel == "local.nativefans.helper.signals")
    #expect(proof.isMainThread == false)
    #expect(proof.cleanupCount == 1)
    #expect(proof.cleanupQueueLabel == "local.nativefans.helper.shutdown")
    #expect(proof.confirmedAllAuto == true)
    #expect(proof.fanModeAfterShutdown == "auto")
    #expect(proof.firstExitCode == 0)
    #expect(proof.secondExitCode == 0)
}

@Suite("HelperRuntimeDispatchTests")
struct HelperRuntimeDispatchTests {
    @Test("Production watchdog registered from @MainActor survives multiple ticks and expires lease while socket read is blocked")
    @MainActor
    func watchdogRegisteredFromMainActorSurvivesTicksAndExpiresBlockedClient() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nf-wd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let socketPath = tempDir.appendingPathComponent("ctl.sock").path
        let serverFD = try bindTempUnixSocket(at: socketPath)

        let recorder = AtomicRecorder()
        let smc = SimulatedSMC(fans: [makeRuntimeTestFan(index: 0, mode: .auto)])
        let session = HelperSession(
            backend: smc,
            expectedToken: "watchdog-test-token",
            leaseTimeout: .milliseconds(220),
            nowProvider: {
                _ = recorder.recordNowCall()
                return ContinuousClock.now
            },
            sleepProvider: { _ in }
        )

        let activeClient = ActiveSocketTracker()
        let shutdown = HelperShutdownCoordinator(
            activeClient: activeClient,
            session: session
        ) { confirmedAllAuto in
            recorder.recordCleanup(
                queueLabel: currentDispatchQueueLabel(),
                isMainThread: Thread.isMainThread,
                confirmedAuto: confirmedAllAuto
            )
            unlink(socketPath)
            Darwin.close(serverFD)
        }

        let serverFinished = DispatchSemaphore(value: 0)
        let uid = geteuid()
        let pid = getpid()
        DispatchQueue.global(qos: .userInitiated).async {
            HelperSocketServerLoop.run(
                serverFD: serverFD,
                expectedUID: uid,
                expectedPID: pid,
                activeClient: activeClient,
                session: session
            )
            serverFinished.signal()
        }

        // Connect as authenticated peer and put fan 0 into Manual mode, then hold socket open & silent
        let clientFD = try connectTempUnixSocket(at: socketPath)
        defer { Darwin.close(clientFD) }

        let helloResp = try sendRequest(.hello(protocolVersion: 1, token: "watchdog-test-token"), over: clientFD)
        if case .ok = helloResp {} else { Issue.record("Expected ok for hello, got \(helloResp)") }

        let manualResp = try sendRequest(.setManual(fanIndex: 0, rpm: 3200), over: clientFD)
        if case .ok = manualResp {} else { Issue.record("Expected ok for setManual, got \(manualResp)") }
        #expect(try smc.readFan(index: 0).mode == .manual)

        let baselineNowCalls = recorder.snapshot().nowCalls

        // Register the ACTUAL production HelperWatchdogTimer directly from @MainActor
        let expiredSem = DispatchSemaphore(value: 0)
        let watchdog = HelperWatchdogTimer(
            session: session,
            startupTimeout: .seconds(5),
            tickInterval: .milliseconds(40)
        ) {
            let queueLabel = currentDispatchQueueLabel()
            let onMain = Thread.isMainThread
            let code = shutdown.performRelease()
            recorder.recordExpired(queueLabel: queueLabel, isMainThread: onMain, exitCode: code)
            expiredSem.signal()
        }
        defer { watchdog.cancel() }

        // Registration must happen on MainActor. Waiting there would stall unrelated
        // shutdown tests for the entire lease when Swift Testing runs them in parallel.
        let (waitExpired, waitServer) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let expired = expiredSem.wait(timeout: .now() + .seconds(3))
                let stopped = serverFinished.wait(timeout: .now() + .seconds(2))
                continuation.resume(returning: (expired, stopped))
            }
        }
        #expect(waitExpired == .success)
        #expect(waitServer == .success)

        // Overlapping / repeat performRelease calls must be idempotent and never run cleanup twice
        let repeatCode = shutdown.performRelease()
        #expect(repeatCode == 0)

        let snap = recorder.snapshot()
        // At least 3 watchdog ticks occurred (initial ticks before expiry + expiry tick)
        #expect(snap.nowCalls - baselineNowCalls >= 3)
        #expect(snap.expiredQueueLabel == "local.nativefans.helper.watchdog")
        #expect(snap.expiredIsMainThread == false)
        #expect(snap.expiredExitCode == 0)
        #expect(snap.cleanupCount == 1)
        #expect(snap.cleanupQueueLabel == "local.nativefans.helper.shutdown")
        #expect(snap.cleanupIsMainThread == false)
        #expect(snap.cleanupConfirmedAuto == true)
        #expect(try smc.readFan(index: 0).mode == .auto)
    }

    @Test("Concurrent shutdown from sleep queue and other callers restores Auto once without actor violations")
    @MainActor
    func concurrentShutdownFromSleepQueueRestoresOnce() throws {
        let smc = SimulatedSMC(fans: [makeRuntimeTestFan(index: 0, mode: .auto)])
        let session = HelperSession(
            backend: smc,
            expectedToken: "sleep-test-token",
            sleepProvider: { _ in }
        )
        _ = helperRunSync { await session.handle(.hello(protocolVersion: 1, token: "sleep-test-token"), clientID: "c1") }
        _ = helperRunSync { await session.handle(.setManual(fanIndex: 0, rpm: 3100), clientID: "c1") }
        #expect(try smc.readFan(index: 0).mode == .manual)

        let recorder = AtomicRecorder()
        let activeClient = ActiveSocketTracker()
        let shutdown = HelperShutdownCoordinator(
            activeClient: activeClient,
            session: session
        ) { confirmedAllAuto in
            recorder.recordCleanup(
                queueLabel: currentDispatchQueueLabel(),
                isMainThread: Thread.isMainThread,
                confirmedAuto: confirmedAllAuto
            )
        }

        final class CodeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int32] = []
            func append(_ v: Int32) { lock.withLock { values.append(v) } }
            func snapshot() -> [Int32] { lock.withLock { values } }
        }

        let sleepQueue = DispatchQueue(label: "local.nativefans.helper.sleep", qos: .userInitiated)
        let extraQueue = DispatchQueue(label: "local.nativefans.helper.test.concurrent", qos: .userInitiated)
        let group = DispatchGroup()
        let codes = CodeBox()

        for queue in [sleepQueue, extraQueue, sleepQueue] {
            group.enter()
            queue.async {
                let code = shutdown.performRelease()
                codes.append(code)
                group.leave()
            }
        }
        let mainCode = shutdown.performRelease()
        codes.append(mainCode)

        #expect(group.wait(timeout: .now() + .seconds(3)) == .success)

        let snap = recorder.snapshot()
        #expect(snap.cleanupCount == 1)
        #expect(snap.cleanupQueueLabel == "local.nativefans.helper.shutdown")
        #expect(snap.cleanupConfirmedAuto == true)
        #expect(codes.snapshot() == [0, 0, 0, 0])
        #expect(try smc.readFan(index: 0).mode == .auto)
    }

    @Test("Production SIGTERM handler runs on dedicated signal queue and restores Auto once in disposable child")
    func sigtermHandlerRunsOnDedicatedQueueAndRestoresOnce() throws {
        try runSignalChildTest(signalName: "SIGTERM", signalNumber: SIGTERM)
    }

    @Test("Production SIGINT handler runs on dedicated signal queue and restores Auto once in disposable child")
    func sigintHandlerRunsOnDedicatedQueueAndRestoresOnce() throws {
        try runSignalChildTest(signalName: "SIGINT", signalNumber: SIGINT)
    }

    @Test("Disposable signal child entrypoint (no-op unless invoked by signal parent test)")
    @MainActor
    func disposableSignalChildEntrypoint() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["NATIVEFANS_SIGNAL_CHILD_EXPECT"] != nil,
              let readyPath = env["NATIVEFANS_SIGNAL_CHILD_READY_FILE"],
              let resultPath = env["NATIVEFANS_SIGNAL_CHILD_RESULT_FILE"]
        else {
            return
        }

        let smc = SimulatedSMC(fans: [makeRuntimeTestFan(index: 0, mode: .auto)])
        let session = HelperSession(
            backend: smc,
            expectedToken: "signal-child-token",
            sleepProvider: { _ in }
        )
        _ = helperRunSync { await session.handle(.hello(protocolVersion: 1, token: "signal-child-token"), clientID: "child-client") }
        _ = helperRunSync { await session.handle(.setManual(fanIndex: 0, rpm: 3500), clientID: "child-client") }
        #expect(try smc.readFan(index: 0).mode == .manual)

        let recorder = AtomicRecorder()
        let activeClient = ActiveSocketTracker()
        let shutdown = HelperShutdownCoordinator(
            activeClient: activeClient,
            session: session
        ) { confirmedAllAuto in
            recorder.recordCleanup(
                queueLabel: currentDispatchQueueLabel(),
                isMainThread: Thread.isMainThread,
                confirmedAuto: confirmedAllAuto
            )
        }

        // Register ACTUAL production HelperSignalSources directly from @MainActor
        let signalSources = HelperSignalSources { signo in
            let queueLabel = currentDispatchQueueLabel()
            let onMain = Thread.isMainThread
            let firstCode = shutdown.performRelease()
            let secondCode = shutdown.performRelease()
            let snap = recorder.snapshot()
            let modeAfter = (try? smc.readFan(index: 0).mode) == .auto ? "auto" : "other"

            let proof = SignalChildProof(
                signal: signo,
                queueLabel: queueLabel,
                isMainThread: onMain,
                cleanupCount: snap.cleanupCount,
                cleanupQueueLabel: snap.cleanupQueueLabel,
                confirmedAllAuto: snap.cleanupConfirmedAuto,
                fanModeAfterShutdown: modeAfter,
                firstExitCode: firstCode,
                secondExitCode: secondCode
            )
            if let data = try? JSONEncoder().encode(proof) {
                try? data.write(to: URL(fileURLWithPath: resultPath), options: .atomic)
            }
            Darwin.exit(firstCode)
        }

        withExtendedLifetime(signalSources) {
            try? Data("READY\n".utf8).write(to: URL(fileURLWithPath: readyPath), options: .atomic)
            let sem = DispatchSemaphore(value: 0)
            _ = sem.wait(timeout: .now() + .seconds(5))
            signalSources.cancel()
            Darwin.exit(2)
        }
    }
}
