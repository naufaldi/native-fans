import Foundation
import Darwin
import IOKit
import IOKit.pwr_mgt
import SMCKit
import SMCWriteKit
import HelperProtocol

// MARK: - Crash Guardian Mode (reads STDIN_FILENO via explicit Pipe; no permanent ledger on disk)

nonisolated func runGuardian(stageDir: String) -> Never {
    let lastFrame = GuardianPipeIO.readLastValidFrame(from: STDIN_FILENO)

    var allRestored = true
    if lastFrame.ownedMask != 0 && geteuid() == 0 {
        let writer = SMCFanWriter()
        let outcome = helperRunSync {
            await GuardianRecovery.recover(frame: lastFrame, backend: writer)
        }
        writer.close()
        allRestored = outcome.allConfirmedAuto
    }

    // Only clean up a strictly validated root-owned staging directory when running as root
    if geteuid() == 0 && HelperLaunchScript.isValidProductionStageDir(stageDir) {
        unlink("\(stageDir)/ctl.sock")
        try? FileManager.default.removeItem(atPath: stageDir)
    }
    exit(allRestored ? 0 : 1)
}

// MARK: - Sleep Watcher (releases Auto, shuts down session, acknowledges sleep, then exits)

final class SystemSleepWatcher: @unchecked Sendable {
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let onWillSleepRelease: @Sendable () -> Int32

    init(onWillSleepRelease: @escaping @Sendable () -> Int32) {
        self.onWillSleepRelease = onWillSleepRelease
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var port: IONotificationPortRef?
        var notif: io_object_t = 0

        rootPort = IORegisterForSystemPower(
            selfPtr,
            &port,
            { refcon, _, messageType, messageArgument in
                guard let refcon else { return }
                let watcher = Unmanaged<SystemSleepWatcher>.fromOpaque(refcon).takeUnretainedValue()
                // kIOMessageSystemWillSleep = 0xe0000280, kIOMessageCanSystemSleep = 0xe0000270
                if messageType == 0xe000_0280 {
                    // 1. Synchronously restore Auto & close session BEFORE acknowledging sleep
                    let exitCode = watcher.onWillSleepRelease()
                    // 2. Acknowledge power change so macOS can sleep cleanly
                    IOAllowPowerChange(watcher.rootPort, Int(bitPattern: messageArgument))
                    // 3. End the session-only helper process immediately
                    exit(exitCode)
                } else if messageType == 0xe000_0270 {
                    IOAllowPowerChange(watcher.rootPort, Int(bitPattern: messageArgument))
                }
            },
            &notif
        )
        self.notifyPort = port
        self.notifier = notif
        if let port {
            IONotificationPortSetDispatchQueue(port, DispatchQueue(label: "local.nativefans.helper.sleep", qos: .userInitiated))
        }
    }

    deinit {
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if let port = notifyPort { IONotificationPortDestroy(port) }
        if rootPort != 0 { IOServiceClose(rootPort) }
    }
}

// MARK: - Nonisolated Helper Entrypoint

private nonisolated func argValue(_ args: [String], _ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

private nonisolated func runNativeFansHelper(args: [String]) {
    signal(SIGPIPE, SIG_IGN)
    signal(SIGHUP, SIG_IGN)

    // Guardian mode: reads owned-fan bitmask from STDIN_FILENO
    if args.contains("--guardian") {
        let stageDir = argValue(args, "--stage-dir") ?? ""
        runGuardian(stageDir: stageDir)
    }

    // Enforce root privilege in normal session helper mode
    guard geteuid() == 0 else {
        fputs("NativeFansHelper: must run as root.\n", stderr)
        exit(1)
    }

    guard let stageDir = argValue(args, "--stage-dir"), HelperLaunchScript.isValidProductionStageDir(stageDir),
          let socketPath = argValue(args, "--socket"), socketPath == "\(stageDir)/ctl.sock",
          let uidStr = argValue(args, "--uid"), let expectedUID = uid_t(uidStr),
          let pidStr = argValue(args, "--pid"), let expectedPID = pid_t(pidStr),
          let tokenDigest = argValue(args, "--token-digest")?.lowercased(),
          HelperLaunchScript.isHexString(tokenDigest, length: 64)
    else {
        fputs("NativeFansHelper: invalid or missing arguments.\n", stderr)
        exit(2)
    }

    // Spawn short-lived independent crash guardian using explicit Pipe as standardInput
    let guardianPipe = Pipe()
    let guardianProc = Process()
    guardianProc.executableURL = URL(fileURLWithPath: args[0])
    guardianProc.arguments = ["--guardian", "--stage-dir", stageDir]
    guardianProc.standardInput = guardianPipe.fileHandleForReading
    guardianProc.standardOutput = FileHandle.nullDevice
    guardianProc.standardError = FileHandle.nullDevice
    do {
        try guardianProc.run()
    } catch {
        fputs("NativeFansHelper: failed to launch guardian: \(error)\n", stderr)
        exit(1)
    }
    try? guardianPipe.fileHandleForReading.close()

    let notifier = PipeGuardianNotifier(writeHandle: guardianPipe.fileHandleForWriting)
    let writer = SMCFanWriter()
    let session = HelperSession(
        backend: writer,
        expectedTokenDigestHex: tokenDigest,
        ownershipNotifier: notifier
    )

    // Bind Unix domain socket inside root-owned non-replaceable stageDir (0711)
    unlink(socketPath)
    let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard serverFD >= 0 else {
        notifier.close(confirmedAllAuto: true)
        exit(1)
    }

    var addr = sockaddr_un()
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard socketPath.utf8.count <= maxPathLen else {
        Darwin.close(serverFD)
        notifier.close(confirmedAllAuto: true)
        exit(2)
    }
    _ = socketPath.withCString { cstr in
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            strncpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, maxPathLen)
        }
    }

    let bindResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.bind(serverFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bindResult == 0 else {
        Darwin.close(serverFD)
        notifier.close(confirmedAllAuto: true)
        exit(1)
    }

    chown(socketPath, expectedUID, 0)
    chmod(socketPath, 0o600)

    guard listen(serverFD, 4) == 0 else {
        unlink(socketPath)
        Darwin.close(serverFD)
        notifier.close(confirmedAllAuto: true)
        exit(1)
    }

    let activeClient = ActiveSocketTracker()
    let shutdown = HelperShutdownCoordinator(
        activeClient: activeClient,
        session: session
    ) { confirmedAllAuto in
        writer.close()
        unlink(socketPath)
        Darwin.close(serverFD)
        // Only clear guardian mask if every owned fan was verified back in Auto
        notifier.close(confirmedAllAuto: confirmedAllAuto)
    }

    // Sleep watcher releases Auto, closes socket, calls IOAllowPowerChange, and exits
    let sleepWatcher = SystemSleepWatcher {
        shutdown.performRelease()
    }

    // SIGTERM / SIGINT on dedicated nonisolated signal queue
    let signalSources = HelperSignalSources { _ in
        exit(shutdown.performRelease())
    }

    // Monotonic lease watchdog on dedicated nonisolated DispatchSourceTimer
    // (independent of blocking accept/read)
    let watchdogTimer = HelperWatchdogTimer(session: session) {
        exit(shutdown.performRelease())
    }

    // Retain watcher, signal sources, and watchdog explicitly across the blocking socket loop
    withExtendedLifetime((sleepWatcher, signalSources, watchdogTimer)) {
        HelperSocketServerLoop.run(
            serverFD: serverFD,
            expectedUID: expectedUID,
            expectedPID: expectedPID,
            activeClient: activeClient,
            session: session
        )
        watchdogTimer.cancel()
        signalSources.cancel()
        exit(shutdown.performRelease())
    }
}

// MARK: - Main Entrypoint

@main
struct NativeFansHelperMain {
    static func main() {
        runNativeFansHelper(args: CommandLine.arguments)
    }
}
