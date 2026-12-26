import Foundation
import IOKit
import CSMC
import SMCKit
import HelperProtocol

/// Privileged AppleSMC fan writer. Linked ONLY by NativeFansHelper.
/// Exposes NO generic key write API — only allowlisted F<n>Md / F<n>md (when unambiguously discovered)
/// and F<n>Tg operations. Validates exact SMC key dataType and dataSize before writing.
/// Never falls back to an alternate mode key spelling on failure, and never writes Ftst or attempts
/// to bypass firmware locks or thermal protections.
public final class SMCFanWriter: FanHardwareBackend, @unchecked Sendable {
    // SMC_CMD_WRITE_BYTES = 6, intentionally private to SMCWriteKit.
    private static let smcCmdWriteBytes: UInt8 = 6

    private let lock = NSLock()
    private let reader = SMCReader()
    private var connection: io_connect_t = 0
    private var isOpen = false

    public init() {}

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if isOpen && connection != 0 {
            IOServiceClose(connection)
            connection = 0
            isOpen = false
        }
        reader.close()
    }

    public func readFans() throws -> [FanReading] {
        try reader.readFans()
    }

    public func readFan(index: Int) throws -> FanReading {
        try reader.readFan(index: index)
    }

    public func setFanMode(
        index: Int,
        manual: Bool,
        spelling: FanModeKeySpelling,
        beforeSubmit: () throws -> Void
    ) throws {
        guard index >= 0, index < FanReading.maxSupportedFans else {
            throw HelperError(.invalidFanIndex, "Fan index \(index) out of allowlisted range 0..9.")
        }

        // Re-verify unambiguous mode key discovery before writing — never fall back to the alternate spelling.
        let discovery = try reader.discoverModeKey(forFanIndex: index)
        guard case .discovered(let discoveredSpelling, let raw) = discovery else {
            throw HelperError(.unsupportedHardware, "Mode key for fan \(index) is absent, ambiguous, or unsupported.")
        }
        guard discoveredSpelling == spelling else {
            throw HelperError(.unsupportedHardware, "Requested mode key '\(spelling.key(forFanIndex: index))' does not match verified key '\(discoveredSpelling.key(forFanIndex: index))'.")
        }
        let currentMode = FanHardwareMode(rawByte: raw.bytes[0])
        guard currentMode != .systemReserved && currentMode != .unknown else {
            throw HelperError(.unsupportedHardware, "Fan \(index) is in \(currentMode.label) mode and cannot be modified.")
        }
        if manual && currentMode != .auto {
            throw HelperError(.foreignManualMode, "Fan \(index) is already in \(currentMode.label) mode; refusing manual takeover.")
        }
        if !manual && currentMode == .auto {
            // Already Auto: verified no-op without writing hardware.
            return
        }

        let key = discoveredSpelling.key(forFanIndex: index)
        lock.lock()
        defer { lock.unlock() }
        let info = try readKeyInfoLocked(key)
        let typeStr = SMCKeyCodec.string(from: info.dataType)
        guard typeStr == "ui8 ", info.dataSize == 1 else {
            throw HelperError(.hardwareWriteFailed, "Unexpected key format for \(key): type='\(typeStr)' size=\(info.dataSize) (expected ui8 /1).")
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        bytes[0] = manual ? 1 : 0
        try writeAllowlistedFanKeyLocked(
            key: key,
            dataSize: info.dataSize,
            dataType: info.dataType,
            bytes: bytes,
            beforeSubmit: {
                if manual {
                    try beforeSubmit()
                }
            }
        )
    }

    public func setFanTargetRPM(
        index: Int,
        rpm: Double,
        beforeSubmit: () throws -> Void
    ) throws {
        guard index >= 0, index < FanReading.maxSupportedFans else {
            throw HelperError(.invalidFanIndex, "Fan index \(index) out of allowlisted range 0..9.")
        }
        guard rpm.isFinite, rpm >= 0, rpm <= FanReading.maxPlausibleRPM else {
            throw HelperError(.invalidRPM, "Target RPM must be finite and within 0..20000.")
        }

        // Final typed mode check before target write: refuse reserved, unknown, ambiguous, or non-manual mode.
        let discovery = try reader.discoverModeKey(forFanIndex: index)
        guard case .discovered(_, let modeRaw) = discovery else {
            throw HelperError(.unsupportedHardware, "Mode key for fan \(index) is absent, ambiguous, or unsupported.")
        }
        let currentMode = FanHardwareMode(rawByte: modeRaw.bytes[0])
        guard currentMode == .manual else {
            throw HelperError(.unsupportedHardware, "Fan \(index) is in \(currentMode.label) mode; refusing target RPM write.")
        }

        let key = "F\(index)Tg"
        lock.lock()
        defer { lock.unlock() }
        let info = try readKeyInfoLocked(key)
        let typeStr = SMCKeyCodec.string(from: info.dataType)

        var bytes = [UInt8](repeating: 0, count: 32)
        switch typeStr {
        case "flt ":
            guard info.dataSize == 4 else {
                throw HelperError(.hardwareWriteFailed, "Unexpected flt size \(info.dataSize) for \(key) (expected 4).")
            }
            let bits = Float(rpm).bitPattern
            bytes[0] = UInt8(bits & 0xFF)
            bytes[1] = UInt8((bits >> 8) & 0xFF)
            bytes[2] = UInt8((bits >> 16) & 0xFF)
            bytes[3] = UInt8((bits >> 24) & 0xFF)
        case "fpe2":
            guard info.dataSize == 2 else {
                throw HelperError(.hardwareWriteFailed, "Unexpected fpe2 size \(info.dataSize) for \(key) (expected 2).")
            }
            let scaled = UInt16(min(max(rpm * 4.0, 0), Double(UInt16.max)))
            bytes[0] = UInt8((scaled >> 8) & 0xFF)
            bytes[1] = UInt8(scaled & 0xFF)
        default:
            throw HelperError(.hardwareWriteFailed, "Unsupported fan target data type '\(typeStr)' for \(key).")
        }

        try writeAllowlistedFanKeyLocked(
            key: key,
            dataSize: info.dataSize,
            dataType: info.dataType,
            bytes: bytes,
            beforeSubmit: beforeSubmit
        )
    }

    // MARK: - Private IOKit Helpers

    private func openLocked() throws {
        if isOpen && connection != 0 { return }
        guard let matching = IOServiceMatching("AppleSMC") else {
            throw SMCError.serviceNotFound
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else {
            throw SMCError.serviceNotFound
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, csmc_mach_task_self(), 0, &conn)
        guard kr == kIOReturnSuccess else {
            throw SMCError.openFailed(kr)
        }
        connection = conn
        isOpen = true
    }

    private func callSMCLocked(
        input: inout SMCKeyData_t,
        beforeSubmit: () throws -> Void = {}
    ) throws -> SMCKeyData_t {
        try openLocked()
        var output = SMCKeyData_t()
        let inputSize = MemoryLayout<SMCKeyData_t>.stride
        var outputSize = MemoryLayout<SMCKeyData_t>.stride
        try beforeSubmit()
        let kr = IOConnectCallStructMethod(
            connection,
            UInt32(KERNEL_INDEX_SMC),
            &input,
            inputSize,
            &output,
            &outputSize
        )
        guard kr == kIOReturnSuccess else {
            throw SMCError.readFailed(key: SMCKeyCodec.string(from: input.key), code: kr)
        }
        return output
    }

    private func readKeyInfoLocked(_ key: String) throws -> SMCKeyData_keyInfo_t {
        guard let keyCode = SMCKeyCodec.fourCharCode(key) else {
            throw SMCError.invalidKey(key)
        }
        var input = SMCKeyData_t()
        input.key = keyCode
        input.data8 = UInt8(SMC_CMD_READ_KEYINFO)
        let output = try callSMCLocked(input: &input)
        guard output.result == 0 else {
            throw SMCError.smcResultError(key: key, result: output.result)
        }
        return output.keyInfo
    }

    private func writeAllowlistedFanKeyLocked(
        key: String,
        dataSize: UInt32,
        dataType: UInt32,
        bytes: [UInt8],
        beforeSubmit: () throws -> Void
    ) throws {
        guard key.count == 4,
              key.first == "F",
              let digit = key.dropFirst().first, digit.isASCII, digit.isNumber,
              (key.hasSuffix("Md") || key.hasSuffix("md") || key.hasSuffix("Tg")),
              let keyCode = SMCKeyCodec.fourCharCode(key)
        else {
            throw HelperError(.invalidFanIndex, "Key '\(key)' is not in the fan write allowlist.")
        }

        var input = SMCKeyData_t()
        input.key = keyCode
        input.keyInfo.dataSize = dataSize
        input.keyInfo.dataType = dataType
        input.data8 = Self.smcCmdWriteBytes
        withUnsafeMutableBytes(of: &input.bytes) { dst in
            for i in 0..<min(32, bytes.count) {
                dst[i] = bytes[i]
            }
        }
        let output = try callSMCLocked(input: &input, beforeSubmit: beforeSubmit)
        guard output.result == 0 else {
            throw SMCError.smcResultError(key: key, result: output.result)
        }
    }
}
