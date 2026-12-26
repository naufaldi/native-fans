import Foundation
import SMCKit
import ThermalSensors

struct ProbeCapabilitySummary: Codable {
    let fanCount: Int
    let controllableFanCount: Int
    let canControlAnyFan: Bool
    let monitoringOnlyReason: String?
    let cpuAverageSource: String
    let fanModeKeySpellings: [String]
}

struct ProbeOutput: Codable {
    let timestamp: Date
    let model: String
    let chip: String
    let chipFamily: String
    let capability: ProbeCapabilitySummary
    let fans: [FanReading]
    let sensors: [ThermalSensorReading]
}

func hardwareModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    guard size > 0 else { return "Unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    sysctlbyname("hw.model", &buffer, &size, nil, 0)
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

func summarizeCapability(fans: [FanReading], sensors: [ThermalSensorReading]) -> ProbeCapabilitySummary {
    let controllableCount = fans.filter(\.isControllable).count
    let canControl = controllableCount > 0
    let monitoringReason: String?
    if fans.isEmpty {
        monitoringReason = "No controllable fans found on this Mac (fanless or no SMC fan keys)."
    } else if !canControl {
        monitoringReason = fans.compactMap(\.controlUnsupportedReason).first
            ?? "Fan control is not supported on this Mac – monitoring only."
    } else {
        monitoringReason = nil
    }

    let cpuAvgs = sensors.filter { ThermalSensorAggregator.cpuAverageIDs.contains($0.id) }
    let cpuSource: String
    if cpuAvgs.contains(where: { $0.computedOrigin == .iohid }) {
        cpuSource = "iohid"
    } else if cpuAvgs.contains(where: { $0.computedOrigin == .smc }) {
        cpuSource = "smc_fallback"
    } else if !cpuAvgs.isEmpty {
        cpuSource = "computed"
    } else {
        cpuSource = "none"
    }

    let spellings = fans.compactMap { fan -> String? in
        fan.modeKeySpelling?.key(forFanIndex: fan.index)
    }

    return ProbeCapabilitySummary(
        fanCount: fans.count,
        controllableFanCount: controllableCount,
        canControlAnyFan: canControl,
        monitoringOnlyReason: monitoringReason,
        cpuAverageSource: cpuSource,
        fanModeKeySpellings: spellings
    )
}

@main
struct NativeFansProbe {
    static func main() {
        let args = CommandLine.arguments
        let asJSON = args.contains("--json")

        let smc = SMCReader()
        let thermal = LiveThermalSensorReader(smcReader: smc)
        let modelName = hardwareModel()
        let chipBrand = AppleSiliconChip.currentHostBrandString()
        let chipFamily = AppleSiliconChip.currentHostChip()

        do {
            let fans = try smc.readFans()
            let sensors = try thermal.readSensors()
            let capability = summarizeCapability(fans: fans, sensors: sensors)

            if asJSON {
                let output = ProbeOutput(
                    timestamp: Date(),
                    model: modelName,
                    chip: chipBrand,
                    chipFamily: chipFamily.rawValue,
                    capability: capability,
                    fans: fans,
                    sensors: sensors
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(output)
                if let str = String(data: data, encoding: .utf8) {
                    print(str)
                }
            } else {
                print("Model: \(modelName)")
                print("Chip: \(chipBrand) (\(chipFamily.rawValue))")
                print("Capability: \(capability.canControlAnyFan ? "controllable" : "monitoring-only") (\(capability.controllableFanCount)/\(capability.fanCount) fans, CPU source: \(capability.cpuAverageSource))")
                if let reason = capability.monitoringOnlyReason {
                    print("Reason: \(reason)")
                }
                print("Fans (\(fans.count)):")
                for fan in fans {
                    let keyTag = fan.modeKeySpelling?.key(forFanIndex: fan.index) ?? "unknown-key"
                    print("  [\(fan.index)] \(fan.name): \(FanReading.safeRPMText(fan.actualRPM)) RPM (min \(FanReading.safeRPMText(fan.minRPM)), max \(FanReading.safeRPMText(fan.maxRPM)), target \(FanReading.safeRPMText(fan.targetRPM)), mode \(fan.mode.label), key \(keyTag))")
                }
                print("Sensors (\(sensors.count)):")
                for sensor in sensors {
                    print(String(format: "  [%@] %@: %.1f °C (%@)", sensor.group.rawValue, sensor.name, sensor.celsius, sensor.id))
                }
            }
        } catch {
            fputs("nativefans-probe error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
