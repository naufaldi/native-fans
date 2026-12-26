import Foundation
import Darwin

/// Verified macOS Unix domain socket peer authentication helpers backed by local SDK
/// `getpeereid(3)` and `getsockopt(SOL_LOCAL, LOCAL_PEERPID)`.
public enum SocketPeerAuth {
    /// Verifies that the connected Unix domain socket peer has the exact expected effective UID.
    public static func verifyPeerUID(fd: Int32, expectedUID: uid_t) -> (ok: Bool, peerUID: uid_t) {
        var peerUID: uid_t = uid_t.max
        var peerGID: gid_t = gid_t.max
        guard getpeereid(fd, &peerUID, &peerGID) == 0 else {
            return (false, uid_t.max)
        }
        return (peerUID == expectedUID, peerUID)
    }

    /// Verifies that the connected Unix domain socket peer matches both expected effective UID and PID.
    public static func verifyPeer(fd: Int32, expectedUID: uid_t, expectedPID: pid_t) -> Bool {
        guard expectedPID > 0 else { return false }
        let uidCheck = verifyPeerUID(fd: fd, expectedUID: expectedUID)
        guard uidCheck.ok else { return false }

        var peerPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        let rc = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen)
        guard rc == 0,
              pidLen == socklen_t(MemoryLayout<pid_t>.size),
              peerPID == expectedPID
        else {
            return false
        }
        return true
    }
}

/// Builds the fixed, non-injectable POSIX `/bin/sh` launch command for starting the
/// session-only helper under `do shell script ... with administrator privileges`.
///
/// Uses the Apple TN2065 background process pattern (`trap '' HUP` + direct background child
/// with `</dev/null >/dev/null 2>&1 &`) rather than `/usr/bin/nohup`, which exits before `exec`
/// on macOS 15.1.1 when `_vprocmgr_detach_from_console` fails in an authorization session.
public enum HelperLaunchScript {
    public static let exitCodeDigestMismatch: Int = 91
    public static let exitCodeEarlyExit: Int = 92
    public static let exitCodeSetupFailed: Int = 94

    /// Default bounded foreground wait: 40 × 50 ms ≈ 2.0 s maximum.
    public static let defaultMaxWaitIterations: Int = 40

    public static func isHexString(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy(isLowercaseHex)
    }

    private static func isLowercaseHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
    }

    // AppleScript and the shell consume delimiters even when Swift groups them
    // with a combining mark into a single Character. Check the underlying bytes.
    private static func isSafeLiteral(_ value: String) -> Bool {
        value.utf8.allSatisfy { byte in
            switch byte {
            case 0...0x1F, 0x7F, UInt8(ascii: "'"), UInt8(ascii: "\""),
                 UInt8(ascii: "\\"), UInt8(ascii: "$"), UInt8(ascii: "`"):
                return false
            default:
                return true
            }
        }
    }

    public static func isSafeAbsolutePath(_ path: String) -> Bool {
        path.utf8.first == UInt8(ascii: "/") && isSafeLiteral(path)
    }

    public static func isValidProductionStageDir(_ path: String) -> Bool {
        let prefix = "/var/run/nativefans-".utf8
        let bytes = path.utf8
        return bytes.count == prefix.count + 32 && bytes.starts(with: prefix)
            && bytes.suffix(32).allSatisfy(isLowercaseHex)
    }

    /// Maps an `NSAppleScript` error number from `do shell script` to a safe, user-facing
    /// `HelperError` without leaking shell arguments, paths, or digests.
    public static func mapAuthorizationError(errorNumber: Int) -> HelperError {
        switch errorNumber {
        case -128:
            return HelperError(.cancelledByUser, "Administrator authorization was cancelled.")
        case exitCodeDigestMismatch:
            return HelperError(.integrityCheckFailed, "Staged helper binary failed SHA-256 verification.")
        case exitCodeEarlyExit:
            return HelperError(.helperNotRunning, "Session helper exited during startup before opening its control socket.")
        case exitCodeSetupFailed:
            return HelperError(.helperNotRunning, "Unable to prepare the temporary session helper staging directory.")
        default:
            return HelperError(.helperNotRunning, "Unable to start the session helper (authorization error \(errorNumber)).")
        }
    }

    /// Builds the complete production authorized launch command for `SessionHelperClient`.
    public static func buildAuthorizedLaunchCommand(
        helperPath: String,
        pinnedSHA256: String,
        stageDir: String,
        socketPath: String,
        clientUID: uid_t,
        clientPID: pid_t,
        tokenDigest: String,
        maxWaitIterations: Int = defaultMaxWaitIterations
    ) throws -> String {
        let normalizedHash = pinnedSHA256.lowercased()
        let normalizedDigest = tokenDigest.lowercased()
        let binDir = "\(stageDir)/bin"
        let stagedHelper = "\(binDir)/helper"

        guard isSafeAbsolutePath(helperPath),
              isValidProductionStageDir(stageDir),
              socketPath == "\(stageDir)/ctl.sock",
              isHexString(normalizedHash, length: 64),
              isHexString(normalizedDigest, length: 64),
              clientPID > 0
        else {
            throw HelperError(.integrityCheckFailed, "Helper launch parameters failed safety validation.")
        }

        let setup = try buildStagingCommands(
            helperPath: helperPath,
            pinnedSHA256: normalizedHash,
            stageDir: stageDir,
            binDir: binDir,
            stagedHelper: stagedHelper,
            chownRoot: true
        )

        let launch = try buildBackgroundLaunchAndWaitSnippet(
            executablePath: stagedHelper,
            arguments: [
                "--socket", socketPath,
                "--uid", "\(clientUID)",
                "--pid", "\(clientPID)",
                "--token-digest", normalizedDigest,
                "--stage-dir", stageDir,
            ],
            stageDir: stageDir,
            socketPath: socketPath,
            maxWaitIterations: maxWaitIterations
        )

        return "\(setup); \(launch)"
    }

    /// Shared staging + digest-pinning commands. `chownRoot` is always `true` in production;
    /// tests may exercise the exact same staging and cleanup logic in a temp directory without root.
    package static func buildStagingCommands(
        helperPath: String,
        pinnedSHA256: String,
        stageDir: String,
        binDir: String,
        stagedHelper: String,
        chownRoot: Bool
    ) throws -> String {
        let normalizedHash = pinnedSHA256.lowercased()
        guard isSafeAbsolutePath(helperPath),
              isSafeAbsolutePath(stageDir),
              isSafeAbsolutePath(binDir),
              isSafeAbsolutePath(stagedHelper),
              isHexString(normalizedHash, length: 64)
        else {
            throw HelperError(.integrityCheckFailed, "Helper staging parameters failed safety validation.")
        }

        // Keep the one filesystem-derived value out of the script grammar. The
        // decoded UTF-8 bytes are used only as a quoted argument to cp.
        let encodedSource = Data(helperPath.utf8).base64EncodedString()
        var parts: [String] = [
            "umask 077",
            "SOURCE=$(/usr/bin/printf '%s' '\(encodedSource)' | /usr/bin/base64 -D) || exit \(exitCodeSetupFailed)",
            "STAGE='\(stageDir)'",
            "BIN='\(binDir)'",
            "HELPER='\(stagedHelper)'",
            "CREATED=0",
            "cleanup_stage() { if [ \"$CREATED\" = 1 ]; then /bin/rm -rf \"$STAGE\" >/dev/null 2>&1 || true; fi; }",
            "/bin/mkdir \"$STAGE\" >/dev/null 2>&1 || exit \(exitCodeSetupFailed)",
            "CREATED=1",
            "/bin/mkdir \"$BIN\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }",
        ]

        if chownRoot {
            parts.append("/usr/sbin/chown root:wheel \"$STAGE\" \"$BIN\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }")
        }

        parts.append(contentsOf: [
            "/bin/chmod 711 \"$STAGE\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }",
            "/bin/chmod 700 \"$BIN\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }",
            "/bin/cp \"$SOURCE\" \"$HELPER\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }",
        ])

        if chownRoot {
            parts.append("/usr/sbin/chown root:wheel \"$HELPER\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }")
        }

        parts.append(contentsOf: [
            "/bin/chmod 700 \"$HELPER\" >/dev/null 2>&1 || { cleanup_stage; exit \(exitCodeSetupFailed); }",
            "ACTUAL=$(/usr/bin/shasum -a 256 \"$HELPER\" 2>/dev/null | /usr/bin/awk '{print $1}')",
            "if [ \"$ACTUAL\" != '\(normalizedHash)' ]; then cleanup_stage; exit \(exitCodeDigestMismatch); fi",
        ])

        return parts.joined(separator: "; ")
    }

    /// Production TN2065 background launch, bounded socket readiness wait, and confirmed early-exit cleanup.
    /// Must follow the staging commands that define `cleanup_stage` for this launch.
    package static func buildBackgroundLaunchAndWaitSnippet(
        executablePath: String,
        arguments: [String],
        stageDir: String,
        socketPath: String,
        maxWaitIterations: Int = defaultMaxWaitIterations
    ) throws -> String {
        guard isSafeAbsolutePath(executablePath),
              isSafeAbsolutePath(stageDir),
              isSafeAbsolutePath(socketPath),
              maxWaitIterations > 0,
              maxWaitIterations <= 200
        else {
            throw HelperError(.integrityCheckFailed, "Helper launch parameters failed safety validation.")
        }

        guard arguments.allSatisfy(isSafeLiteral) else {
            throw HelperError(.integrityCheckFailed, "Helper launch argument failed safety validation.")
        }

        let quotedArgs = arguments.map { "'\($0)'" }.joined(separator: " ")
        let invokeLine = quotedArgs.isEmpty
            ? "'\(executablePath)' </dev/null >/dev/null 2>&1 &"
            : "'\(executablePath)' \(quotedArgs) </dev/null >/dev/null 2>&1 &"

        // An empty ps result can mean the lookup failed. Only a missing PID or
        // a confirmed zombie proves exit. Never block the foreground shell in wait.
        // Only clean up this newly-created stage when early exit is confirmed; never remove a live stage.
        // Note: `&` is already a POSIX command terminator, so `HPID=$!` follows `& ` without `;`.
        let parts: [String] = [
            "SOCK='\(socketPath)'",
            "helper_alive() { if ! kill -0 \"$HPID\" 2>/dev/null; then return 1; fi; STAT=$(/bin/ps -o stat= -p \"$HPID\" 2>/dev/null || true); case \"$STAT\" in *Z*) return 1 ;; *) return 0 ;; esac; }",
            "trap '' HUP",
            "\(invokeLine) HPID=$!",
            "I=0",
            "while [ \"$I\" -lt \(maxWaitIterations) ]; do if [ -S \"$SOCK\" ] && helper_alive; then exit 0; fi; if ! helper_alive; then cleanup_stage; exit \(exitCodeEarlyExit); fi; /bin/sleep 0.05; I=$((I + 1)); done",
            "if [ -S \"$SOCK\" ] && helper_alive; then exit 0; fi",
            "if ! helper_alive; then cleanup_stage; exit \(exitCodeEarlyExit); fi",
            "exit 0",
        ]

        return parts.joined(separator: "; ")
    }
}
