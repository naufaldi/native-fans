import Foundation
import IOKit
import CSMC

public struct SMCRawValue: Sendable, Equatable {
    public let key: String
    public let dataType: String
    public let dataSize: UInt32
    public let bytes: [UInt8]

    public init(key: String, dataType: String, dataSize: UInt32, bytes: [UInt8]) {
        self.key = key
        self.dataType = dataType
        self.dataSize = dataSize
        self.bytes = bytes
    }

    public func decodeDouble() -> Double? {
        switch dataType {
        case "flt ":
            guard dataSize >= 4, bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case "fpe2":
            guard dataSize >= 2, bytes.count >= 2 else { return nil }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw) / 4.0
        case "sp78":
            guard dataSize >= 2, bytes.count >= 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            return Double(raw) / 256.0
        case "ui8 ":
            guard dataSize >= 1, bytes.count >= 1 else { return nil }
            return Double(bytes[0])
        case "ui16":
            guard dataSize >= 2, bytes.count >= 2 else { return nil }
            return Double((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
        case "ui32":
            guard dataSize >= 4, bytes.count >= 4 else { return nil }
            let val = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return Double(val)
        default:
            return nil
        }
    }

    public func decodeUInt8() -> UInt8? {
        guard dataSize >= 1, bytes.count >= 1 else { return nil }
        return bytes[0]
    }

    public func decodeFanDescription() -> String? {
        // fds struct: 4-byte header + 12-byte ASCII description (or null-terminated C string)
        guard bytes.count >= 5 else { return nil }
        let slice = bytes.dropFirst(4)
        let cleaned = slice.prefix { $0 != 0 }
        guard let str = String(bytes: cleaned, encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !str.isEmpty
        else { return nil }
        return str
    }
}

public enum SMCKeyCodec {
    public static func fourCharCode(_ key: String) -> UInt32? {
        let utf8 = Array(key.utf8)
        guard utf8.count == 4 else { return nil }
        return (UInt32(utf8[0]) << 24)
            | (UInt32(utf8[1]) << 16)
            | (UInt32(utf8[2]) << 8)
            | UInt32(utf8[3])
    }

    public static func string(from code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
}

/// Read-only AppleSMC client. Contains no write operations.
public final class SMCReader: FanReadingProvider, SMCKeyValueSource, @unchecked Sendable {
    private let lock = NSLock()
    private var connection: io_connect_t = 0
    private var isOpen = false

    private struct LockedKeySource: SMCKeyValueSource {
        let reader: SMCReader
        func lookupKey(_ key: String) -> SMCKeyLookupResult {
            reader.lookupKeyLocked(key)
        }
    }

    public init() {}

    deinit {
        close()
    }

    public func open() throws {
        lock.lock()
        defer { lock.unlock() }
        try openLocked()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if isOpen && connection != 0 {
            IOServiceClose(connection)
            connection = 0
            isOpen = false
        }
    }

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

    private func callSMCLocked(input: inout SMCKeyData_t) throws -> SMCKeyData_t {
        try openLocked()
        var output = SMCKeyData_t()
        let inputSize = MemoryLayout<SMCKeyData_t>.stride
        var outputSize = MemoryLayout<SMCKeyData_t>.stride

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

    public func readKey(_ key: String) throws -> SMCRawValue {
        lock.lock()
        defer { lock.unlock() }
        return try readKeyLocked(key)
    }

    public func lookupKey(_ key: String) -> SMCKeyLookupResult {
        lock.lock()
        defer { lock.unlock() }
        return lookupKeyLocked(key)
    }

    private func lookupKeyLocked(_ key: String) -> SMCKeyLookupResult {
        do {
            let value = try readKeyLocked(key)
            return .value(value)
        } catch let err as SMCError {
            if case .smcResultError(_, let result) = err, result == SMCFanDecoder.kSMCKeyNotFound {
                return .notFound
            }
            return .error(err)
        } catch {
            return .error(.readFailed(key: key, code: -1))
        }
    }

    private func readKeyLocked(_ key: String) throws -> SMCRawValue {
        guard let keyCode = SMCKeyCodec.fourCharCode(key) else {
            throw SMCError.invalidKey(key)
        }

        var infoInput = SMCKeyData_t()
        infoInput.key = keyCode
        infoInput.data8 = UInt8(SMC_CMD_READ_KEYINFO)
        let infoOutput = try callSMCLocked(input: &infoInput)
        if infoOutput.result != 0 {
            throw SMCError.smcResultError(key: key, result: infoOutput.result)
        }

        var readInput = SMCKeyData_t()
        readInput.key = keyCode
        readInput.keyInfo.dataSize = infoOutput.keyInfo.dataSize
        readInput.data8 = UInt8(SMC_CMD_READ_BYTES)
        let readOutput = try callSMCLocked(input: &readInput)
        if readOutput.result != 0 {
            throw SMCError.smcResultError(key: key, result: readOutput.result)
        }

        let size = Int(min(infoOutput.keyInfo.dataSize, 32))
        let rawBytes: [UInt8] = withUnsafeBytes(of: readOutput.bytes) { ptr in
            Array(ptr.prefix(size))
        }
        let typeStr = SMCKeyCodec.string(from: infoOutput.keyInfo.dataType)
        return SMCRawValue(key: key, dataType: typeStr, dataSize: infoOutput.keyInfo.dataSize, bytes: rawBytes)
    }

    public func readFans() throws -> [FanReading] {
        lock.lock()
        defer { lock.unlock() }
        return try SMCFanDecoder.decodeFans(from: LockedKeySource(reader: self), now: Date())
    }

    public func readFan(index: Int) throws -> FanReading {
        lock.lock()
        defer { lock.unlock() }
        return try SMCFanDecoder.decodeSingleFan(index: index, from: LockedKeySource(reader: self), now: Date())
    }

    public func discoverModeKey(forFanIndex index: Int) throws -> FanModeDiscovery {
        lock.lock()
        defer { lock.unlock() }
        return try SMCFanDecoder.discoverModeKey(forFanIndex: index, from: LockedKeySource(reader: self))
    }

    /// Reads well-known SMC temperature keys that exist on Apple Silicon Macs (read-only).
    /// Pass `additionalKeys` for chip-specific curated CPU fallback keys when needed.
    public func readAvailableTemperatures(additionalKeys: [String] = []) -> [SMCTemperatureReading] {
        lock.lock()
        defer { lock.unlock() }

        let baseKeys = [
            "TB0T", "TB1T", "TB2T",
            "TW0P", "TCHP", "Th1H", "Th0H",
            "Ts0P", "Ts0S", "Ts1S", "Ts2S",
            "TaLP", "TaRF", "TC0P", "TG0P",
            "TH0a", "TH0b", "TH0c",
            "TM0P", "TPCD", "Ts0R",
        ]

        var seen: Set<String> = []
        var candidateKeys: [String] = []
        candidateKeys.reserveCapacity(baseKeys.count + additionalKeys.count)
        for key in baseKeys + additionalKeys {
            if seen.insert(key).inserted {
                candidateKeys.append(key)
            }
        }

        var readings: [SMCTemperatureReading] = []
        for key in candidateKeys {
            guard let raw = try? readKeyLocked(key),
                  let temp = raw.decodeDouble(),
                  temp > 1.0, temp < 125.0
            else { continue }
            readings.append(SMCTemperatureReading(key: key, celsius: temp))
        }
        return readings
    }
}
