import Foundation
import SMCKit

/// Curated, chip-specific SMC CPU temperature key groups used ONLY as a conservative fallback
/// when IOHID `pACC`/`eACC` services are unavailable.
/// - Keys are strictly case-sensitive 4-character SMC keys.
/// - Never includes thermal setpoints (`Tf*`), PMU die sensors, or system proximity keys.
/// - Never infers physical core numbers or guesses unclassified chips (e.g. M6, A18).
public struct ChipSMCCPUKeyGroup: Sendable, Equatable {
    public let performanceKeys: [String]
    public let efficiencyKeys: [String]
    public let superCoreKeys: [String]

    public init(
        performanceKeys: [String] = [],
        efficiencyKeys: [String] = [],
        superCoreKeys: [String] = []
    ) {
        self.performanceKeys = performanceKeys
        self.efficiencyKeys = efficiencyKeys
        self.superCoreKeys = superCoreKeys
    }

    public var isEmpty: Bool {
        performanceKeys.isEmpty && efficiencyKeys.isEmpty && superCoreKeys.isEmpty
    }

    public var allKeys: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for key in performanceKeys + efficiencyKeys + superCoreKeys {
            if seen.insert(key).inserted {
                result.append(key)
            }
        }
        return result
    }
}

public enum ChipSMCCPUKeyMap {
    public static func keys(for chip: AppleSiliconChip) -> ChipSMCCPUKeyGroup {
        switch chip {
        case .m1Base:
            // Verified on local MacBookPro17,1 M1 against 54 paired IOHID measurements (MAD 1.019 C)
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp2a", "Tp3a", "Tp4a", "Tp5a", "Tp7a", "Tp8a", "Tp9a"],
                efficiencyKeys: ["Te0a", "Te3a"]
            )

        case .m1ProMax:
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"],
                efficiencyKeys: ["Tp09", "Tp0T"]
            )

        case .m2Base:
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"],
                efficiencyKeys: []
            )

        case .m2ProMax:
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"],
                efficiencyKeys: ["Tp1h", "Tp1t", "Tp1p", "Tp1l"]
            )

        case .m3Base, .m3ProMax:
            // Known live P/E cluster probes; explicitly excludes Tf* thermal setpoints
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp05", "Tp0D", "Tp0L", "Tp0b", "Tp0h", "Tp0n", "Tp1F", "Tp1R"],
                efficiencyKeys: ["Te05", "Te0H", "Te0P", "Te0S", "Te0L"]
            )

        case .m4Base, .m4ProMax:
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"],
                efficiencyKeys: ["Te05", "Te0S", "Te09", "Te0H"]
            )

        case .m5ProMax:
            // M5 Pro/Max expose separate Performance and Super clusters and no Efficiency group
            return ChipSMCCPUKeyGroup(
                performanceKeys: ["Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"],
                efficiencyKeys: [],
                superCoreKeys: ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K"]
            )

        case .m5Base, .unknown:
            // Conservative: monitoring only when chip CPU SMC key map is not established
            return ChipSMCCPUKeyGroup()
        }
    }
}
