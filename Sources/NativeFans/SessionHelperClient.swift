import Foundation
import Darwin
import Security
import CryptoKit
import AppKit
import SMCKit
import FanCore
import HelperProtocol

/// On-demand, session-only, mutually-authenticated Unix domain socket client for NativeFansHelper.
/// - Verifies helper binary integrity against Info.plist pinned SHA-256 before launching (fail-closed).
/// - Uses fixed, non-injectable launch instructions via native macOS admin dialog only on explicit `ensureSession()`.
/// - Stages helper inside root-owned non-replaceable `/var/run/nativefans-<32-hex>/bin/helper` (0700)
///   and binds socket at `/var/run/nativefans-<32-hex>/ctl.sock` (0600 owned by launching UID inside 0711 root dir).
/// - Validates peer UID == 0 (root), enables SO_NOSIGPIPE, and closes socket on timeout or framing error.
public actor SessionHelperClient: FanWriterClient {
    private let connection = InterruptibleSocketConnection()
    private let ioQueue = DispatchQueue(label: "local.nativefans.client.io", qos: .userInitiated)
    private var startingSession = false

    public init() {}

    public var isSessionActive: Bool {
        connection.isActive
    }

    public nonisolated func interrupt() {
        connection.interrupt()
    }

    public func ensureSession() async throws {
        if isSessionActive { return }
        guard !startingSession else {
            throw HelperError(.busy, "A control session is already starting.")
        }
        startingSession = true
        defer { startingSession = false }

        let (helperPath, pinnedHash) = try verifyBundledHelperIntegrity()
        let sessionID = try randomHex(byteCount: 16)
        let authToken = try randomHex(byteCount: 32)
        let tokenDigest = HelperSession.sha256Hex(authToken)

        let stageDir = "/var/run/nativefans-\(sessionID)"
        let sockPath = "\(stageDir)/ctl.sock"
        let uid = getuid()
        let pid = getpid()

        // Fixed, non-injectable launch command using Apple TN2065 background pattern
        // (no /usr/bin/nohup, which fails in macOS 15.1.1 authorization sessions).
        // Passes only SHA-256(token) as --token-digest; raw token stays in client memory only.
        let shellCmd = try HelperLaunchScript.buildAuthorizedLaunchCommand(
            helperPath: helperPath,
            pinnedSHA256: pinnedHash,
            stageDir: stageDir,
            socketPath: sockPath,
            clientUID: uid,
            clientPID: pid,
            tokenDigest: tokenDigest
        )

        try await runNativeAdminPrompt(shellCommand: shellCmd)

        let fd = try await connectWithRetry(socketPath: sockPath, timeoutSeconds: 4.0)

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Verify peer is root (UID 0)
        let peerCheck = SocketPeerAuth.verifyPeerUID(fd: fd, expectedUID: 0)
        guard peerCheck.ok else {
            Darwin.close(fd)
            throw HelperError(.unauthorized, "Helper socket peer is not root (UID \(peerCheck.peerUID)).")
        }

        self.connection.install(fd: fd)

        let helloResp = try await sendRequest(
            .hello(protocolVersion: HelperProtocolConstants.protocolVersion, token: authToken),
            timeoutSeconds: 2.0
        )
        switch helloResp {
        case .ok:
            guard self.connection.markAuthenticated(fd: fd) else {
                throw HelperError(.disconnected, "Session ended during authentication.")
            }
        case .error(let err):
            await disconnect()
            throw err
        default:
            await disconnect()
            throw HelperError(.disconnected, "Unexpected response from helper handshake.")
        }
    }

    public func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] {
        guard isSessionActive else {
            throw HelperError(.helperNotRunning, "Helper session is not active.")
        }
        guard rpm.isFinite else {
            throw HelperError(.invalidRPM, "Target RPM must be a finite number.")
        }
        let resp = try await sendRequest(.setManual(fanIndex: fanIndex, rpm: rpm), timeoutSeconds: 6.0)
        switch resp {
        case .ok(let fans, _): return fans ?? []
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected helper response.")
        }
    }

    public func setAuto(fanIndex: Int) async throws -> [FanReading] {
        guard isSessionActive else {
            throw HelperError(.helperNotRunning, "Helper session is not active.")
        }
        let resp = try await sendRequest(.setAuto(fanIndex: fanIndex), timeoutSeconds: 6.0)
        switch resp {
        case .ok(let fans, _): return fans ?? []
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected helper response.")
        }
    }

    public func releaseAll() async throws -> ReleaseOutcome {
        guard isSessionActive else {
            return ReleaseOutcome(releasedFans: [], unverifiedFans: [])
        }
        let resp = try await sendRequest(.releaseAll, timeoutSeconds: 6.0)
        switch resp {
        case .releaseResult(let outcome): return outcome
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected helper response.")
        }
    }

    public func heartbeat() async throws {
        guard isSessionActive else { return }
        let resp = try await sendRequest(.heartbeat, timeoutSeconds: 2.0)
        if case .error(let err) = resp {
            throw err
        }
    }

    public func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
        guard isSessionActive else {
            throw HelperError(.helperNotRunning, "Helper session is not active.")
        }
        let resp = try await sendRequest(
            .testFan(fanIndex: fanIndex, deltaRPM: deltaRPM, durationSeconds: durationSeconds),
            timeoutSeconds: durationSeconds + 6.0
        )
        switch resp {
        case .testFanResult(let outcome): return outcome
        case .error(let err): throw err
        default: throw HelperError(.disconnected, "Unexpected helper response.")
        }
    }

    public func disconnect() async {
        connection.interrupt()
    }

    // MARK: - Integrity & Security Helpers

    private func verifyBundledHelperIntegrity() throws -> (path: String, sha256: String) {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        let helperURL = bundleURL
            .appendingPathComponent(HelperProtocolConstants.helperBundleRelativePath)
            .standardizedFileURL

        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw HelperError(.integrityCheckFailed, "Bundled helper executable is missing from NativeFans.app.")
        }

        let resolvedBundle = bundleURL.resolvingSymlinksInPath().path
        let resolvedHelper = helperURL.resolvingSymlinksInPath().path
        guard resolvedHelper.hasPrefix(resolvedBundle + "/") else {
            throw HelperError(.integrityCheckFailed, "Helper path escapes the application bundle.")
        }

        guard let expectedHash = Bundle.main.object(forInfoDictionaryKey: HelperProtocolConstants.helperSHA256InfoPlistKey) as? String,
              HelperLaunchScript.isHexString(expectedHash.lowercased(), length: 64)
        else {
            throw HelperError(.integrityCheckFailed, "Pinned helper SHA-256 digest is missing from Info.plist.")
        }

        let data = try Data(contentsOf: helperURL)
        let digest = SHA256.hash(data: data)
        let actualHash = digest.map { String(format: "%02x", $0) }.joined()
        guard actualHash == expectedHash.lowercased() else {
            throw HelperError(.integrityCheckFailed, "Helper binary SHA-256 mismatch. Rebuild NativeFans.app.")
        }

        return (resolvedHelper, expectedHash.lowercased())
    }

    private func runNativeAdminPrompt(shellCommand: String) async throws {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges with prompt \"Native Fans needs temporary administrator permission to start its session-only fan control helper.\""

        try await MainActor.run {
            guard let script = NSAppleScript(source: source) else {
                throw HelperError(.helperNotRunning, "Unable to initialize macOS authorization dialog.")
            }
            var errorDict: NSDictionary?
            _ = script.executeAndReturnError(&errorDict)
            if let err = errorDict {
                let errNum = (err[NSAppleScript.errorNumber] as? Int) ?? 0
                throw HelperLaunchScript.mapAuthorizationError(errorNumber: errNum)
            }
        }
    }

    private func connectWithRetry(socketPath: String, timeoutSeconds: Double) async throws -> Int32 {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while ContinuousClock.now < deadline {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw HelperError(.helperNotRunning, "Unable to create local socket.")
            }
            var addr = sockaddr_un()
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            addr.sun_family = sa_family_t(AF_UNIX)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
            guard socketPath.utf8.count <= maxLen else {
                Darwin.close(fd)
                throw HelperError(.integrityCheckFailed, "Helper socket path exceeds maximum Unix socket length.")
            }
            _ = socketPath.withCString { cstr in
                withUnsafeMutableBytes(of: &addr.sun_path) { dst in
                    strncpy(dst.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, maxLen)
                }
            }
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if rc == 0 {
                return fd
            }
            Darwin.close(fd)
            try? await Task.sleep(for: .milliseconds(100))
        }
        throw HelperError(.timeout, "Timed out waiting for session helper to accept connection.")
    }

    private func sendRequest(_ request: HelperRequest, timeoutSeconds: Double) async throws -> HelperResponse {
        let clampedTimeout = timeoutSeconds.isFinite ? min(max(timeoutSeconds, 1.0), 60.0) : 5.0
        let encoder = JSONEncoder()
        var payload = try encoder.encode(request)
        payload.append(0x0A)
        let framedPayload = payload
        let conn = self.connection

        // Bind the request to this session before queueing it, so an interrupted
        // request can never be delivered to a subsequently connected helper.
        guard let fd = conn.beginIO() else {
            throw HelperError(.disconnected, "Helper session is not connected.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                var failed = true
                defer {
                    conn.endIO(fd: fd, failed: failed)
                }

                var tv = timeval(
                    tv_sec: Int(clampedTimeout.rounded(.up)),
                    tv_usec: 0
                )
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                let writeOK = framedPayload.withUnsafeBytes { ptr -> Bool in
                    guard let base = ptr.baseAddress else { return false }
                    var total = 0
                    while total < framedPayload.count {
                        let n = Darwin.write(fd, base.advanced(by: total), framedPayload.count - total)
                        if n > 0 { total += n }
                        else if n < 0 && errno == EINTR { continue }
                        else { return false }
                    }
                    return true
                }
                guard writeOK else {
                    continuation.resume(throwing: HelperError(.disconnected, "Failed writing to helper socket."))
                    return
                }

                var responseData = Data()
                var byte: UInt8 = 0
                var gotNewline = false
                while responseData.count < 131_072 {
                    let n = Darwin.read(fd, &byte, 1)
                    if n == 1 {
                        if byte == 0x0A {
                            gotNewline = true
                            break
                        }
                        responseData.append(byte)
                    } else if n == 0 {
                        continuation.resume(throwing: HelperError(.disconnected, "Helper closed the session."))
                        return
                    } else {
                        if errno == EINTR { continue }
                        if errno == EAGAIN || errno == EWOULDBLOCK {
                            continuation.resume(throwing: HelperError(.timeout, "Helper did not respond within \(Int(clampedTimeout.rounded(.up))) s."))
                            return
                        }
                        continuation.resume(throwing: HelperError(.disconnected, "Helper read error (errno \(errno))."))
                        return
                    }
                }

                guard gotNewline, !responseData.isEmpty else {
                    continuation.resume(throwing: HelperError(.disconnected, "Malformed or oversized response frame from helper."))
                    return
                }

                do {
                    let decoded = try JSONDecoder().decode(HelperResponse.self, from: responseData)
                    failed = false
                    continuation.resume(returning: decoded)
                } catch {
                    continuation.resume(throwing: HelperError(.disconnected, "Unable to decode helper response frame."))
                }
            }
        }
    }

    private func randomHex(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw HelperError(.helperNotRunning, "Unable to generate cryptographic session token.")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
