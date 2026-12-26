import Foundation
import SMCKit

/// Pure aggregation and friendly-name mapping for Apple Silicon thermal sensors.
public enum ThermalSensorAggregator {
    public static let cpuPerformanceAverageID = "cpu.performance.average"
    public static let cpuEfficiencyAverageID = "cpu.efficiency.average"
    public static let cpuSuperAverageID = "cpu.super.average"
    public static let pmgrDieAverageID = "power.pmgr.die.average"
    public static let pmgrSocDieAverageID = "power.pmgr.soc.die.average"

    public static let cpuAverageIDs: Set<String> = [
        cpuPerformanceAverageID,
        cpuEfficiencyAverageID,
        cpuSuperAverageID,
    ]

    /// Legacy general SMC keys that historically used lowercase IDs (e.g. `smc.tb0t`).
    /// All new SMC keys (including chip-specific CPU keys) preserve exact case to avoid collisions
    /// such as `Tp0D` vs `Tp0d` or `Tp0O` vs `Tp0o`.
    private static let legacyLowercaseSMCKeys: Set<String> = [
        "TB0T", "TB1T", "TB2T",
        "TW0P", "TCHP", "Th1H", "Th0H",
        "Ts0P", "Ts0S", "Ts1S", "Ts2S",
        "TaLP", "TaRF", "TC0P", "TG0P",
        "TH0a", "TH0b", "TH0c",
        "TM0P", "TPCD", "Ts0R",
    ]

    /// Convenience entrypoint for external read-only replay of SMC-only temperature snapshots.
    public static func evaluateSMCFallback(
        smcReadings: [SMCTemperatureReading],
        chip: AppleSiliconChip,
        timestamp: Date = Date()
    ) -> [ThermalSensorReading] {
        buildReadings(hidReadings: [], smcReadings: smcReadings, chip: chip, timestamp: timestamp)
    }

    public static func buildReadings(
        hidReadings: [RawHIDTemperature],
        smcReadings: [SMCTemperatureReading],
        chip: AppleSiliconChip = .unknown,
        timestamp: Date = Date()
    ) -> [ThermalSensorReading] {
        var results: [ThermalSensorReading] = []

        var pCoreTemps: [Double] = []
        var pCoreMembers: [String] = []
        var eCoreTemps: [Double] = []
        var eCoreMembers: [String] = []
        var pmgrDieTemps: [Double] = []
        var pmgrDieMembers: [String] = []
        var pmgrSocTemps: [Double] = []
        var pmgrSocMembers: [String] = []
        var seenIDs: Set<String> = []
        var seenConstituents: Set<String> = []

        for raw in hidReadings {
            guard raw.celsius.isFinite, raw.celsius > 1.0, raw.celsius < 125.0 else { continue }
            let trimmed = raw.productName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let mapped = mapHIDName(trimmed)
            let id = makeStableID(source: .iohid, rawKey: trimmed)
            let constituentID = makeConstituentID(source: .iohid, rawKey: trimmed)
            // Deduplicate BEFORE collecting average members so duplicate HID services never double-weight averages.
            guard seenConstituents.insert(constituentID).inserted else { continue }
            guard seenIDs.insert(id).inserted else { continue }

            if isPerformanceCoreSensor(trimmed) {
                pCoreTemps.append(raw.celsius)
                pCoreMembers.append(constituentID)
            } else if isEfficiencyCoreSensor(trimmed) {
                eCoreTemps.append(raw.celsius)
                eCoreMembers.append(constituentID)
            }

            if isPMGRSocDieSensor(trimmed) {
                pmgrSocTemps.append(raw.celsius)
                pmgrSocMembers.append(constituentID)
            } else if isPMGRDieSensor(trimmed) {
                pmgrDieTemps.append(raw.celsius)
                pmgrDieMembers.append(constituentID)
            }

            results.append(
                ThermalSensorReading(
                    id: id,
                    name: mapped.name,
                    rawName: trimmed,
                    celsius: raw.celsius,
                    group: mapped.group,
                    source: .iohid,
                    computedOrigin: nil,
                    isComputed: false,
                    timestamp: timestamp
                )
            )
        }

        let hasIOHIDCPUGroups = !pCoreTemps.isEmpty || !eCoreTemps.isEmpty

        // IOHID-backed CPU averages — preferred whenever IOHID exposes real pACC/eACC members.
        if !pCoreTemps.isEmpty {
            let avg = pCoreTemps.reduce(0, +) / Double(pCoreTemps.count)
            results.append(
                ThermalSensorReading(
                    id: cpuPerformanceAverageID,
                    name: "CPU Performance Cores Average",
                    rawName: "Average of \(pCoreTemps.count) P-cluster sensors",
                    celsius: avg,
                    group: .cpu,
                    source: .computed,
                    computedOrigin: .iohid,
                    isComputed: true,
                    constituentIDs: pCoreMembers.sorted(),
                    timestamp: timestamp
                )
            )
        }

        if !eCoreTemps.isEmpty {
            let avg = eCoreTemps.reduce(0, +) / Double(eCoreTemps.count)
            results.append(
                ThermalSensorReading(
                    id: cpuEfficiencyAverageID,
                    name: "CPU Efficiency Cores Average",
                    rawName: "Average of \(eCoreTemps.count) E-cluster sensors",
                    celsius: avg,
                    group: .cpu,
                    source: .computed,
                    computedOrigin: .iohid,
                    isComputed: true,
                    constituentIDs: eCoreMembers.sorted(),
                    timestamp: timestamp
                )
            )
        }

        if !pmgrDieTemps.isEmpty {
            let avg = pmgrDieTemps.reduce(0, +) / Double(pmgrDieTemps.count)
            results.append(
                ThermalSensorReading(
                    id: pmgrDieAverageID,
                    name: "Power Manager Die Average",
                    rawName: "Average of \(pmgrDieTemps.count) PMU die sensors",
                    celsius: avg,
                    group: .power,
                    source: .computed,
                    computedOrigin: .iohid,
                    isComputed: true,
                    constituentIDs: pmgrDieMembers.sorted(),
                    timestamp: timestamp
                )
            )
        }

        if !pmgrSocTemps.isEmpty {
            let avg = pmgrSocTemps.reduce(0, +) / Double(pmgrSocTemps.count)
            results.append(
                ThermalSensorReading(
                    id: pmgrSocDieAverageID,
                    name: "Power Manager SOC Die Average",
                    rawName: "Average of \(pmgrSocTemps.count) PMGR SoC sensors",
                    celsius: avg,
                    group: .power,
                    source: .computed,
                    computedOrigin: .iohid,
                    isComputed: true,
                    constituentIDs: pmgrSocMembers.sorted(),
                    timestamp: timestamp
                )
            )
        }

        // Chip-specific SMC CPU key map for fallback when IOHID CPU averages are unavailable.
        let chipKeyGroup = ChipSMCCPUKeyMap.keys(for: chip)
        let pKeySet = Set(chipKeyGroup.performanceKeys)
        let eKeySet = Set(chipKeyGroup.efficiencyKeys)
        let superKeySet = Set(chipKeyGroup.superCoreKeys)

        var smcPTemps: [Double] = []
        var smcPMembers: [String] = []
        var smcETemps: [Double] = []
        var smcEMembers: [String] = []
        var smcSuperTemps: [Double] = []
        var smcSuperMembers: [String] = []

        // SMC temperature keys (only valid discovered keys, deduplicated case-sensitively for new keys)
        for smc in smcReadings {
            guard smc.celsius.isFinite, smc.celsius > 1.0, smc.celsius < 125.0 else { continue }
            let id = makeStableID(source: .smc, rawKey: smc.key)
            let constituentID = makeConstituentID(source: .smc, rawKey: smc.key)
            guard seenConstituents.insert(constituentID).inserted else { continue }
            guard seenIDs.insert(id).inserted else { continue }

            let mapped = mapSMCKey(smc.key, pKeys: pKeySet, eKeys: eKeySet, superKeys: superKeySet)

            // Collect SMC CPU fallback members ONLY when IOHID did not provide CPU averages (never blend).
            if !hasIOHIDCPUGroups {
                if pKeySet.contains(smc.key) {
                    smcPTemps.append(smc.celsius)
                    smcPMembers.append(constituentID)
                } else if eKeySet.contains(smc.key) {
                    smcETemps.append(smc.celsius)
                    smcEMembers.append(constituentID)
                } else if superKeySet.contains(smc.key) {
                    smcSuperTemps.append(smc.celsius)
                    smcSuperMembers.append(constituentID)
                }
            }

            results.append(
                ThermalSensorReading(
                    id: id,
                    name: mapped.name,
                    rawName: smc.key,
                    celsius: smc.celsius,
                    group: mapped.group,
                    source: .smc,
                    computedOrigin: nil,
                    isComputed: false,
                    timestamp: timestamp
                )
            )
        }

        // Emit SMC-fallback CPU averages ONLY when IOHID CPU averages are absent and curated chip keys exist.
        if !hasIOHIDCPUGroups {
            if !smcPTemps.isEmpty {
                let avg = smcPTemps.reduce(0, +) / Double(smcPTemps.count)
                results.append(
                    ThermalSensorReading(
                        id: cpuPerformanceAverageID,
                        name: "CPU Performance Cores Average",
                        rawName: "SMC fallback: average of \(smcPTemps.count) P-cluster keys",
                        celsius: avg,
                        group: .cpu,
                        source: .computed,
                        computedOrigin: .smc,
                        isComputed: true,
                        constituentIDs: smcPMembers.sorted(),
                        timestamp: timestamp
                    )
                )
            }
            if !smcETemps.isEmpty {
                let avg = smcETemps.reduce(0, +) / Double(smcETemps.count)
                results.append(
                    ThermalSensorReading(
                        id: cpuEfficiencyAverageID,
                        name: "CPU Efficiency Cores Average",
                        rawName: "SMC fallback: average of \(smcETemps.count) E-cluster keys",
                        celsius: avg,
                        group: .cpu,
                        source: .computed,
                        computedOrigin: .smc,
                        isComputed: true,
                        constituentIDs: smcEMembers.sorted(),
                        timestamp: timestamp
                    )
                )
            }
            if !smcSuperTemps.isEmpty {
                let avg = smcSuperTemps.reduce(0, +) / Double(smcSuperTemps.count)
                results.append(
                    ThermalSensorReading(
                        id: cpuSuperAverageID,
                        name: "CPU Super Cores Average",
                        rawName: "SMC fallback: average of \(smcSuperTemps.count) Super-cluster keys",
                        celsius: avg,
                        group: .cpu,
                        source: .computed,
                        computedOrigin: .smc,
                        isComputed: true,
                        constituentIDs: smcSuperMembers.sorted(),
                        timestamp: timestamp
                    )
                )
            }
        }

        return results.sorted { lhs, rhs in
            if lhs.group != rhs.group { return lhs.group < rhs.group }
            if lhs.isComputed != rhs.isComputed { return lhs.isComputed }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func isPerformanceCoreSensor(_ rawName: String) -> Bool {
        rawName.lowercased().hasPrefix("pacc mtr temp sensor")
    }

    public static func isEfficiencyCoreSensor(_ rawName: String) -> Bool {
        rawName.lowercased().hasPrefix("eacc mtr temp sensor")
    }

    public static func isPMGRSocDieSensor(_ rawName: String) -> Bool {
        rawName.lowercased().hasPrefix("pmgr soc die temp sensor")
    }

    public static func isPMGRDieSensor(_ rawName: String) -> Bool {
        let lower = rawName.lowercased()
        return lower.hasPrefix("pmu tdie") || lower.hasPrefix("pmu2 tdie")
    }

    /// Stable, exact-case, source-separated constituent identity for computed average member pinning.
    public static func makeConstituentID(source: SensorSource, rawKey: String) -> String {
        "\(source.rawValue):\(rawKey)"
    }

    public static func makeStableID(source: SensorSource, rawKey: String) -> String {
        if source == .smc {
            if legacyLowercaseSMCKeys.contains(rawKey) {
                let slug = rawKey
                    .lowercased()
                    .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" }
                return "smc.\(slug)"
            }
            // Preserve exact case for all new/chip-specific SMC keys (e.g. Tp0D vs Tp0d)
            let slug = rawKey
                .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" }
            return "smc.\(slug)"
        }
        let slug = rawKey
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" }
        return "\(source.rawValue).\(slug)"
    }

    private static func mapHIDName(_ raw: String) -> (name: String, group: SensorGroup) {
        let lower = raw.lowercased()

        if lower.hasPrefix("pacc mtr temp sensor") {
            let suffix = extractSuffix(raw, prefix: "pACC MTR Temp Sensor")
            return ("CPU P-Cluster Sensor\(suffix)", .cpu)
        }
        if lower.hasPrefix("eacc mtr temp sensor") {
            let suffix = extractSuffix(raw, prefix: "eACC MTR Temp Sensor")
            return ("CPU E-Cluster Sensor\(suffix)", .cpu)
        }
        if lower.hasPrefix("gpu mtr temp sensor") {
            let suffix = extractSuffix(raw, prefix: "GPU MTR Temp Sensor")
            return ("GPU Sensor\(suffix)", .gpu)
        }
        if lower.hasPrefix("ane mtr temp sensor") {
            return ("Neural Engine", .soc)
        }
        if lower.hasPrefix("isp mtr temp sensor") {
            return ("Image Signal Processor", .soc)
        }
        if lower.hasPrefix("soc mtr temp sensor") {
            let suffix = extractSuffix(raw, prefix: "SOC MTR Temp Sensor")
            return ("SoC Sensor\(suffix)", .soc)
        }
        if lower.hasPrefix("pmgr soc die temp sensor") {
            let suffix = extractSuffix(raw, prefix: "PMGR SOC Die Temp Sensor")
            return ("PMGR SoC Die\(suffix)", .power)
        }
        if lower.hasPrefix("pmu2 tdie") {
            let suffix = raw.dropFirst("PMU2 tdie".count).trimmingCharacters(in: .whitespaces)
            return (suffix.isEmpty ? "PMU2 Die" : "PMU2 Die \(suffix)", .power)
        }
        if lower.hasPrefix("pmu2 tdev") {
            let suffix = raw.dropFirst("PMU2 tdev".count).trimmingCharacters(in: .whitespaces)
            return (suffix.isEmpty ? "PMU2 Device" : "PMU2 Device \(suffix)", .power)
        }
        if lower.hasPrefix("pmu tdie") {
            let suffix = raw.dropFirst("PMU tdie".count).trimmingCharacters(in: .whitespaces)
            return (suffix.isEmpty ? "PMU Die" : "PMU Die \(suffix)", .power)
        }
        if lower.hasPrefix("pmu tdev") {
            let suffix = raw.dropFirst("PMU tdev".count).trimmingCharacters(in: .whitespaces)
            return (suffix.isEmpty ? "PMU Device" : "PMU Device \(suffix)", .power)
        }
        if lower.hasPrefix("pmu ") || lower.hasPrefix("pmu2 ") {
            return (raw, .power)
        }
        if lower.contains("nand") {
            return ("SSD NAND", .storage)
        }
        if lower.contains("gas gauge battery") || lower.contains("battery") {
            return ("Battery Gas Gauge", .battery)
        }
        return (raw, .other)
    }

    private static func extractSuffix(_ raw: String, prefix: String) -> String {
        guard raw.count > prefix.count else { return "" }
        let idx = raw.index(raw.startIndex, offsetBy: prefix.count)
        let tail = raw[idx...].trimmingCharacters(in: .whitespaces)
        return tail.isEmpty ? "" : " \(tail)"
    }

    private static func mapSMCKey(
        _ key: String,
        pKeys: Set<String>,
        eKeys: Set<String>,
        superKeys: Set<String>
    ) -> (name: String, group: SensorGroup) {
        if pKeys.contains(key) {
            return ("CPU P-Cluster Sensor (\(key))", .cpu)
        }
        if eKeys.contains(key) {
            return ("CPU E-Cluster Sensor (\(key))", .cpu)
        }
        if superKeys.contains(key) {
            return ("CPU Super-Cluster Sensor (\(key))", .cpu)
        }
        switch key {
        case "TB0T": return ("Battery", .battery)
        case "TB1T": return ("Battery 1", .battery)
        case "TB2T": return ("Battery 2", .battery)
        case "TW0P": return ("Airport Proximity", .other)
        case "TCHP": return ("Power Supply Proximity", .power)
        case "Th1H", "Th0H": return ("Heatsink Proximity", .soc)
        case "Ts0P": return ("Trackpad", .other)
        case "Ts0S": return ("Trackpad Actuator", .other)
        case "Ts1S": return ("Palm Rest 1", .other)
        case "Ts2S": return ("Palm Rest 2", .other)
        case "TaLP": return ("Airflow Left", .other)
        case "TaRF": return ("Airflow Right", .other)
        case "TC0P": return ("CPU Proximity", .cpu)
        case "TG0P": return ("GPU Proximity", .gpu)
        case "TH0a", "TH0b", "TH0c": return ("SSD Thermal \(key.suffix(1).uppercased())", .storage)
        case "TM0P": return ("Memory Proximity", .soc)
        case "TPCD": return ("Platform Controller", .soc)
        default: return ("SMC \(key)", .other)
        }
    }
}
