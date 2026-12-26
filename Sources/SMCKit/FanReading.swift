import Foundation

public enum FanHardwareMode: Int, Codable, Sendable, Equatable {
    case auto = 0
    case manual = 1
    case systemReserved = 3
    case unknown = -1

    public init(rawByte: UInt8) {
        switch rawByte {
        case 0: self = .auto
        case 1: self = .manual
        case 3: self = .systemReserved
        default: self = .unknown
        }
    }

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .manual: "Manual"
        case .systemReserved: "System Reserved"
        case .unknown: "Unknown"
        }
    }
}

public enum FanModeKeySpelling: String, Codable, Sendable, Equatable, Hashable {
    case upperMd = "Md"
    case lowerMd = "md"

    public func key(forFanIndex index: Int) -> String {
        "F\(index)\(rawValue)"
    }
}

public struct FanReading: Codable, Sendable, Equatable, Identifiable {
    public let index: Int
    public let name: String
    public let actualRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let targetRPM: Double
    public let mode: FanHardwareMode
    public let modeKeySpelling: FanModeKeySpelling?
    public let targetDataType: String?
    public let controlUnsupportedReason: String?
    public let timestamp: Date

    public var id: Int { index }

    public init(
        index: Int,
        name: String,
        actualRPM: Double,
        minRPM: Double,
        maxRPM: Double,
        targetRPM: Double,
        mode: FanHardwareMode,
        modeKeySpelling: FanModeKeySpelling? = .upperMd,
        targetDataType: String? = "flt ",
        controlUnsupportedReason: String? = nil,
        timestamp: Date = Date()
    ) {
        self.index = index
        self.name = name
        self.actualRPM = actualRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.targetRPM = targetRPM
        self.mode = mode
        self.modeKeySpelling = modeKeySpelling
        self.targetDataType = targetDataType
        if let controlUnsupportedReason {
            self.controlUnsupportedReason = controlUnsupportedReason
        } else if mode == .systemReserved {
            self.controlUnsupportedReason = "System firmware reserves control of this fan (mode 3) – monitoring only."
        } else if mode == .unknown {
            self.controlUnsupportedReason = "Unknown or unreadable fan mode – monitoring only."
        } else {
            self.controlUnsupportedReason = nil
        }
        self.timestamp = timestamp
    }

    public static let maxPlausibleRPM: Double = 20_000.0
    public static let maxSupportedFans: Int = 10

    /// True when numeric RPM bounds and readings are finite and plausible (actual 0 or slightly below min is allowed).
    public var hasValidTelemetryBounds: Bool {
        actualRPM.isFinite && actualRPM >= 0 && actualRPM <= Self.maxPlausibleRPM
            && minRPM.isFinite && minRPM >= 0 && minRPM <= Self.maxPlausibleRPM
            && maxRPM.isFinite && maxRPM > minRPM && maxRPM <= Self.maxPlausibleRPM
            && targetRPM.isFinite && targetRPM >= 0 && targetRPM <= Self.maxPlausibleRPM
    }

    /// True when telemetry bounds are valid and the fan mode byte is a recognized state (Auto, Manual, or System Reserved).
    public var isValid: Bool {
        hasValidTelemetryBounds && mode != .unknown
    }

    /// True ONLY when this fan has valid telemetry, an unambiguously discovered `ui8 `/1 mode key,
    /// an allowlisted target key type (`flt ` or `fpe2`), is not system-reserved (mode 3),
    /// and has no unsupported-hardware reason.
    public var isControllable: Bool {
        isValid
            && mode != .systemReserved
            && modeKeySpelling != nil
            && (targetDataType == "flt " || targetDataType == "fpe2")
            && controlUnsupportedReason == nil
    }

    public var normalizedSpeed: Double {
        guard hasValidTelemetryBounds, maxRPM > minRPM else { return 0 }
        return min(max((actualRPM - minRPM) / (maxRPM - minRPM), 0), 1)
    }

    /// Safe display integer for RPM values — never traps on NaN, infinity, or out-of-range floats.
    public static func safeRPMInt(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let clamped = min(max(value.rounded(), 0), 99_999)
        return Int(clamped)
    }

    public static func safeRPMText(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value <= 99_999 else { return "—" }
        return "\(Int(value.rounded()))"
    }

    public static func safeTempIntText(_ value: Double) -> String {
        guard value.isFinite, value >= -50, value <= 250 else { return "—" }
        return "\(Int(value.rounded()))"
    }
}

public struct SMCTemperatureReading: Codable, Sendable, Equatable {
    public let key: String
    public let celsius: Double

    public init(key: String, celsius: Double) {
        self.key = key
        self.celsius = celsius
    }
}

public enum SMCError: Error, LocalizedError, Sendable, Equatable {
    case serviceNotFound
    case openFailed(Int32)
    case invalidKey(String)
    case readFailed(key: String, code: Int32)
    case smcResultError(key: String, result: UInt8)
    case unsupportedDataType(key: String, type: String)

    public var errorDescription: String? {
        switch self {
        case .serviceNotFound:
            return "AppleSMC service not found on this Mac."
        case .openFailed(let code):
            return "Unable to open AppleSMC connection (code \(code))."
        case .invalidKey(let key):
            return "Invalid SMC key '\(key)'."
        case .readFailed(let key, let code):
            return "Failed to read SMC key '\(key)' (code \(code))."
        case .smcResultError(let key, let result):
            return "SMC returned error \(result) for key '\(key)'."
        case .unsupportedDataType(let key, let type):
            return "Unsupported SMC data type '\(type)' for key '\(key)'."
        }
    }
}

public protocol FanReadingProvider: Sendable {
    func readFans() throws -> [FanReading]
}
