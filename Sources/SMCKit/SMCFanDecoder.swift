import Foundation

/// Result of a single SMC key lookup, explicitly distinguishing definitive key absence
/// (`kSMCKeyNotFound` = 0x84) from transient IOKit/SMC errors so callers never fall back
/// across a transient failure.
public enum SMCKeyLookupResult: Sendable, Equatable {
    case value(SMCRawValue)
    case notFound
    case error(SMCError)
}

/// Pure read-only key source implemented by `SMCReader` (live AppleSMC) and synthetic
/// typed key tables in unit tests.
public protocol SMCKeyValueSource: Sendable {
    func lookupKey(_ key: String) -> SMCKeyLookupResult
}

/// Result of unambiguously discovering a fan's direct mode key (`F<n>Md` vs `F<n>md`).
public enum FanModeDiscovery: Sendable, Equatable {
    case discovered(spelling: FanModeKeySpelling, raw: SMCRawValue)
    case ambiguous
    case notFound
    case unsupportedFormat(key: String, dataType: String, dataSize: UInt32)
}

/// Pure SMC fan decoder shared by `SMCReader`, the privileged helper backend, and unit tests.
/// - Validates `FNum` strictly as `ui8 `/1 in `0...10` (never converts floats).
/// - Validates `F<n>Ac`, `F<n>Mn`, `F<n>Mx`, `F<n>Tg` values and target metadata.
/// - Discovers `F<n>Md` vs `F<n>md` unambiguously (one present as `ui8 `/1, the other definitively `.notFound`).
/// - Never falls back across transient IOKit errors or ambiguous dual-key states.
public enum SMCFanDecoder {
    /// AppleSMC result code for a definitively absent key (`kSMCKeyNotFound`).
    public static let kSMCKeyNotFound: UInt8 = 0x84

    public static func isAllowlistedTargetFormat(_ raw: SMCRawValue) -> Bool {
        (raw.dataType == "flt " && raw.dataSize == 4 && raw.bytes.count >= 4)
            || (raw.dataType == "fpe2" && raw.dataSize == 2 && raw.bytes.count >= 2)
    }

    public static func isValidModeFormat(_ raw: SMCRawValue) -> Bool {
        raw.dataType == "ui8 " && raw.dataSize == 1 && raw.bytes.count >= 1
    }

    /// Discovers the exact direct mode key spelling for a fan index.
    /// Throws immediately on any transient IOKit/SMC error (never falls back to the alternate key).
    public static func discoverModeKey(
        forFanIndex index: Int,
        from source: any SMCKeyValueSource
    ) throws -> FanModeDiscovery {
        guard index >= 0, index < FanReading.maxSupportedFans else {
            throw SMCError.invalidKey("F\(index)Md")
        }

        let upperKey = FanModeKeySpelling.upperMd.key(forFanIndex: index)
        let lowerKey = FanModeKeySpelling.lowerMd.key(forFanIndex: index)

        let upperRes = source.lookupKey(upperKey)
        let lowerRes = source.lookupKey(lowerKey)

        // Never fall back from a transient IOKit or non-notFound SMC error.
        if case .error(let err) = upperRes { throw err }
        if case .error(let err) = lowerRes { throw err }

        switch (upperRes, lowerRes) {
        case (.value(let u), .notFound):
            guard isValidModeFormat(u) else {
                return .unsupportedFormat(key: upperKey, dataType: u.dataType, dataSize: u.dataSize)
            }
            return .discovered(spelling: .upperMd, raw: u)

        case (.notFound, .value(let l)):
            guard isValidModeFormat(l) else {
                return .unsupportedFormat(key: lowerKey, dataType: l.dataType, dataSize: l.dataSize)
            }
            return .discovered(spelling: .lowerMd, raw: l)

        case (.value, .value):
            return .ambiguous

        case (.notFound, .notFound):
            return .notFound

        default:
            // Unreachable because `.error` cases were handled above.
            return .notFound
        }
    }

    /// Decodes `FNum` strictly as `ui8 ` length 1 in `0...10`.
    /// Returns `0` when `FNum` is definitively `.notFound` (fanless Macs).
    /// Throws on transient errors, non-`ui8 ` types, wrong size, or count > 10.
    public static func decodeFanCount(from source: any SMCKeyValueSource) throws -> Int {
        switch source.lookupKey("FNum") {
        case .notFound:
            return 0
        case .error(let err):
            throw err
        case .value(let raw):
            guard raw.dataType == "ui8 ", raw.dataSize == 1, raw.bytes.count >= 1 else {
                throw SMCError.unsupportedDataType(key: "FNum", type: "\(raw.dataType)(\(raw.dataSize))")
            }
            let count = Int(raw.bytes[0])
            guard count >= 0, count <= FanReading.maxSupportedFans else {
                throw SMCError.unsupportedDataType(key: "FNum", type: "ui8(\(count))")
            }
            return count
        }
    }

    /// Decodes all fans reported by `FNum`.
    public static func decodeFans(
        from source: any SMCKeyValueSource,
        now: Date = Date()
    ) throws -> [FanReading] {
        let count = try decodeFanCount(from: source)
        guard count > 0 else { return [] }

        var fans: [FanReading] = []
        fans.reserveCapacity(count)
        for idx in 0..<count {
            let fan = try decodeSingleFan(index: idx, totalCount: count, from: source, now: now)
            fans.append(fan)
        }
        return fans
    }

    /// Decodes a single fan index without touching unrelated fan indices,
    /// enabling safe rollback/readback verification even if another fan's keys fail.
    public static func decodeSingleFan(
        index: Int,
        totalCount: Int? = nil,
        from source: any SMCKeyValueSource,
        now: Date = Date()
    ) throws -> FanReading {
        guard index >= 0, index < FanReading.maxSupportedFans else {
            throw SMCError.invalidKey("F\(index)Ac")
        }

        let acRaw = try requireKey("F\(index)Ac", from: source)
        guard let ac = acRaw.decodeDouble(), ac.isFinite, ac >= 0, ac <= FanReading.maxPlausibleRPM else {
            throw SMCError.unsupportedDataType(key: "F\(index)Ac", type: acRaw.dataType)
        }

        let mnRaw = try requireKey("F\(index)Mn", from: source)
        guard let mn = mnRaw.decodeDouble(), mn.isFinite, mn >= 0, mn <= FanReading.maxPlausibleRPM else {
            throw SMCError.unsupportedDataType(key: "F\(index)Mn", type: mnRaw.dataType)
        }

        let mxRaw = try requireKey("F\(index)Mx", from: source)
        guard let mx = mxRaw.decodeDouble(), mx.isFinite, mx > mn, mx <= FanReading.maxPlausibleRPM else {
            throw SMCError.unsupportedDataType(key: "F\(index)Mx", type: mxRaw.dataType)
        }

        let tgRaw = try requireKey("F\(index)Tg", from: source)
        guard let tg = tgRaw.decodeDouble(), tg.isFinite, tg >= 0, tg <= FanReading.maxPlausibleRPM else {
            throw SMCError.unsupportedDataType(key: "F\(index)Tg", type: tgRaw.dataType)
        }

        let allowlistedTargetType: String? = isAllowlistedTargetFormat(tgRaw) ? tgRaw.dataType : nil
        var unsupportedReasons: [String] = []
        if allowlistedTargetType == nil {
            unsupportedReasons.append("Unsupported target key format for F\(index)Tg ('\(tgRaw.dataType)'/\(tgRaw.dataSize)) – monitoring only.")
        }

        let modeDiscovery = try discoverModeKey(forFanIndex: index, from: source)
        let mode: FanHardwareMode
        let modeSpelling: FanModeKeySpelling?

        switch modeDiscovery {
        case .discovered(let spelling, let raw):
            modeSpelling = spelling
            mode = FanHardwareMode(rawByte: raw.bytes[0])
            if mode == .systemReserved {
                unsupportedReasons.append("System firmware reserves control of this fan (mode 3) – monitoring only.")
            } else if mode == .unknown {
                unsupportedReasons.append("Unrecognized fan mode byte (\(raw.bytes[0])) on \(spelling.key(forFanIndex: index)) – monitoring only.")
            }

        case .ambiguous:
            mode = .unknown
            modeSpelling = nil
            unsupportedReasons.append("Ambiguous fan mode keys (both F\(index)Md and F\(index)md exist) – monitoring only.")

        case .notFound:
            mode = .unknown
            modeSpelling = nil
            unsupportedReasons.append("Fan mode key (F\(index)Md/F\(index)md) not found – monitoring only.")

        case .unsupportedFormat(let key, let dataType, let dataSize):
            mode = .unknown
            modeSpelling = nil
            unsupportedReasons.append("Unsupported mode key format for \(key) ('\(dataType)'/\(dataSize)) – monitoring only.")
        }

        let rawName: String?
        if case .value(let idVal) = source.lookupKey("F\(index)ID") {
            rawName = idVal.decodeFanDescription()
        } else {
            rawName = nil
        }

        let resolvedTotal = totalCount ?? (index + 1)
        let name = friendlyFanName(raw: rawName, index: index, total: resolvedTotal)

        return FanReading(
            index: index,
            name: name,
            actualRPM: ac,
            minRPM: mn,
            maxRPM: mx,
            targetRPM: tg,
            mode: mode,
            modeKeySpelling: modeSpelling,
            targetDataType: allowlistedTargetType,
            controlUnsupportedReason: unsupportedReasons.isEmpty ? nil : unsupportedReasons.joined(separator: " "),
            timestamp: now
        )
    }

    private static func requireKey(_ key: String, from source: any SMCKeyValueSource) throws -> SMCRawValue {
        switch source.lookupKey(key) {
        case .value(let raw):
            return raw
        case .notFound:
            throw SMCError.smcResultError(key: key, result: kSMCKeyNotFound)
        case .error(let err):
            throw err
        }
    }

    private static func friendlyFanName(raw: String?, index: Int, total: Int) -> String {
        if let raw, !raw.isEmpty {
            return raw
        }
        if total == 1 {
            return "Main Fan"
        }
        return "Fan \(index + 1)"
    }
}
