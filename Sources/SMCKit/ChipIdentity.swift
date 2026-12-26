import Foundation
import Darwin

/// Apple Silicon chip family classification derived strictly from `machdep.cpu.brand_string`.
/// Contains chip model family only — never serial numbers or personal identifiers.
public enum AppleSiliconChip: String, Codable, Sendable, Equatable, CaseIterable {
    case m1Base = "Apple M1"
    case m1ProMax = "Apple M1 Pro/Max"
    case m2Base = "Apple M2"
    case m2ProMax = "Apple M2 Pro/Max"
    case m3Base = "Apple M3"
    case m3ProMax = "Apple M3 Pro/Max"
    case m4Base = "Apple M4"
    case m4ProMax = "Apple M4 Pro/Max"
    case m5Base = "Apple M5"
    case m5ProMax = "Apple M5 Pro/Max"
    case unknown = "Unknown"

    /// Pure classifier from a CPU brand string (e.g. `machdep.cpu.brand_string`).
    /// Never guesses unclassified generations such as M6 or A18.
    public static func classify(brandString: String) -> AppleSiliconChip {
        let normalized = brandString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)

        guard normalized.hasPrefix("apple m") else {
            return .unknown
        }

        // Exact token matching after "apple " so M10 or M6 never accidentally matches M1..M5.
        let tokens = normalized.split(separator: " ").map(String.init)
        guard tokens.count >= 2, tokens[0] == "apple" else {
            return .unknown
        }

        let gen = tokens[1]
        let tier = tokens.count >= 3 ? tokens[2] : ""
        let isProMaxUltra = (tier == "pro" || tier == "max" || tier == "ultra")

        switch gen {
        case "m1":
            return isProMaxUltra ? .m1ProMax : (tier.isEmpty ? .m1Base : .unknown)
        case "m2":
            return isProMaxUltra ? .m2ProMax : (tier.isEmpty ? .m2Base : .unknown)
        case "m3":
            return isProMaxUltra ? .m3ProMax : (tier.isEmpty ? .m3Base : .unknown)
        case "m4":
            return isProMaxUltra ? .m4ProMax : (tier.isEmpty ? .m4Base : .unknown)
        case "m5":
            return isProMaxUltra ? .m5ProMax : (tier.isEmpty ? .m5Base : .unknown)
        default:
            return .unknown
        }
    }

    public static func currentHostBrandString() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "Unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else {
            return "Unknown"
        }
        let str = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? "Unknown" : str
    }

    public static func currentHostChip() -> AppleSiliconChip {
        classify(brandString: currentHostBrandString())
    }
}
