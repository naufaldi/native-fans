import Foundation
import CSMC
import SMCKit

/// Reads live Apple Silicon temperature sensors via IOHIDEventSystemClient and SMCKit (read-only).
/// Loads chip-specific SMC CPU fallback keys ONLY when IOHID CPU cluster readings are unavailable.
public final class LiveThermalSensorReader: SensorReadingProvider, @unchecked Sendable {
    private let smcReader: SMCReader
    private let chip: AppleSiliconChip

    public init(
        smcReader: SMCReader = SMCReader(),
        chip: AppleSiliconChip = AppleSiliconChip.currentHostChip()
    ) {
        self.smcReader = smcReader
        self.chip = chip
    }

    public func readSensors() throws -> [ThermalSensorReading] {
        let hidReadings = readIOHIDTemperatures()
        let hasValidIOHIDCPU = hidReadings.contains { raw in
            guard raw.celsius.isFinite, raw.celsius > 1.0, raw.celsius < 125.0 else { return false }
            let trimmed = raw.productName.trimmingCharacters(in: .whitespacesAndNewlines)
            return ThermalSensorAggregator.isPerformanceCoreSensor(trimmed)
                || ThermalSensorAggregator.isEfficiencyCoreSensor(trimmed)
        }

        let extraKeys = hasValidIOHIDCPU ? [] : ChipSMCCPUKeyMap.keys(for: chip).allKeys
        let smcReadings = smcReader.readAvailableTemperatures(additionalKeys: extraKeys)
        return ThermalSensorAggregator.buildReadings(
            hidReadings: hidReadings,
            smcReadings: smcReadings,
            chip: chip,
            timestamp: Date()
        )
    }

    private func readIOHIDTemperatures() -> [RawHIDTemperature] {
        let maxCount = 256
        var samples = [CSMC_HIDTempSample](repeating: CSMC_HIDTempSample(), count: maxCount)
        let count = samples.withUnsafeMutableBufferPointer { buf -> Int in
            guard let base = buf.baseAddress else { return 0 }
            return Int(csmc_read_hid_temperatures(base, maxCount))
        }

        var readings: [RawHIDTemperature] = []
        readings.reserveCapacity(count)
        for i in 0..<count {
            let sample = samples[i]
            let name = withUnsafeBytes(of: sample.name) { ptr -> String in
                let bytes = ptr.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            if !name.isEmpty {
                readings.append(RawHIDTemperature(productName: name, celsius: sample.celsius))
            }
        }
        return readings
    }
}
