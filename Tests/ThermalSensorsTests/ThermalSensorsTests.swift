import Testing
import Foundation
import ThermalSensors
import SMCKit

@Suite("ThermalSensorsTests")
struct ThermalSensorsTests {
    @Test("Computes CPU P-core and E-core averages accurately from member sensors")
    func computesCoreAverages() {
        let hid: [RawHIDTemperature] = [
            RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: 50.0),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor3", celsius: 54.0),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor4", celsius: 46.0),
            RawHIDTemperature(productName: "eACC MTR Temp Sensor0", celsius: 40.0),
            RawHIDTemperature(productName: "eACC MTR Temp Sensor3", celsius: 44.0),
            RawHIDTemperature(productName: "GPU MTR Temp Sensor1", celsius: 35.0),
        ]
        let readings = ThermalSensorAggregator.buildReadings(hidReadings: hid, smcReadings: [])

        let pAvg = readings.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }
        let eAvg = readings.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID }

        #expect(pAvg != nil)
        #expect(pAvg?.celsius == 50.0)
        #expect(pAvg?.isComputed == true)
        #expect(pAvg?.group == .cpu)

        #expect(eAvg != nil)
        #expect(eAvg?.celsius == 42.0)
        #expect(eAvg?.isComputed == true)
        #expect(eAvg?.group == .cpu)
    }

    @Test("Omits computed averages when member sensors are absent")
    func omitsAbsentComputedAverages() {
        let hid: [RawHIDTemperature] = [
            RawHIDTemperature(productName: "GPU MTR Temp Sensor1", celsius: 35.0),
            RawHIDTemperature(productName: "gas gauge battery", celsius: 31.0),
        ]
        let readings = ThermalSensorAggregator.buildReadings(hidReadings: hid, smcReadings: [])

        #expect(readings.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID } == nil)
        #expect(readings.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID } == nil)
        #expect(readings.count == 2)
    }

    @Test("Filters invalid/out-of-range temperatures and deduplicates IDs")
    func filtersInvalidTemperatures() {
        let hid: [RawHIDTemperature] = [
            RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: .nan),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor3", celsius: -5.0),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor4", celsius: 200.0),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor5", celsius: 48.0),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor5", celsius: 49.0),
        ]
        let smc: [SMCTemperatureReading] = [
            SMCTemperatureReading(key: "TB0T", celsius: 36.5),
            SMCTemperatureReading(key: "TW0P", celsius: 0.0),
        ]
        let readings = ThermalSensorAggregator.buildReadings(hidReadings: hid, smcReadings: smc)

        #expect(readings.contains { $0.id == "smc.tb0t" && $0.name == "Battery" && $0.group == .battery })
        #expect(!readings.contains { $0.id == "smc.tw0p" })
        let pAvg = readings.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }
        #expect(pAvg != nil)
        // Two valid samples (48 and 49) were seen before dedup of individual rows, or let's verify finite
        #expect((pAvg?.celsius ?? 0) >= 48.0 && (pAvg?.celsius ?? 0) <= 49.0)
    }

    @Test("Groups SMC and IOHID sensors accurately")
    func groupsSensorsAccurately() {
        let hid: [RawHIDTemperature] = [
            RawHIDTemperature(productName: "NAND CH0 temp", celsius: 39.0),
            RawHIDTemperature(productName: "ANE MTR Temp Sensor1", celsius: 32.0),
            RawHIDTemperature(productName: "PMU2 tdie1", celsius: 50.0),
        ]
        let smc: [SMCTemperatureReading] = [
            SMCTemperatureReading(key: "TW0P", celsius: 44.0),
            SMCTemperatureReading(key: "TCHP", celsius: 41.0),
            SMCTemperatureReading(key: "Ts0P", celsius: 35.0),
        ]
        let readings = ThermalSensorAggregator.buildReadings(hidReadings: hid, smcReadings: smc)

        #expect(readings.first { $0.rawName == "NAND CH0 temp" }?.group == .storage)
        #expect(readings.first { $0.rawName == "ANE MTR Temp Sensor1" }?.group == .soc)
        #expect(readings.first { $0.rawName == "PMU2 tdie1" }?.group == .power)
        #expect(readings.first { $0.rawName == "TW0P" }?.group == .other)
        #expect(readings.first { $0.rawName == "TCHP" }?.group == .power)
        #expect(readings.first { $0.rawName == "Ts0P" }?.group == .other)
    }

    @Test("Labels pACC/eACC/GPU entries as sensors rather than core IDs and avoids redundant computed prefix")
    func labelsRawSensorsWithoutCoreMisnomers() {
        let hid: [RawHIDTemperature] = [
            RawHIDTemperature(productName: "pACC MTR Temp Sensor9", celsius: 52.0),
            RawHIDTemperature(productName: "eACC MTR Temp Sensor0", celsius: 41.0),
            RawHIDTemperature(productName: "GPU MTR Temp Sensor1", celsius: 36.0),
        ]
        let readings = ThermalSensorAggregator.buildReadings(hidReadings: hid, smcReadings: [])

        let p9 = readings.first { $0.rawName == "pACC MTR Temp Sensor9" }
        #expect(p9?.name == "CPU P-Cluster Sensor 9")
        #expect(p9?.id == "iohid.pacc_mtr_temp_sensor9")

        let e0 = readings.first { $0.rawName == "eACC MTR Temp Sensor0" }
        #expect(e0?.name == "CPU E-Cluster Sensor 0")
        #expect(e0?.id == "iohid.eacc_mtr_temp_sensor0")

        let g1 = readings.first { $0.rawName == "GPU MTR Temp Sensor1" }
        #expect(g1?.name == "GPU Sensor 1")
        #expect(g1?.id == "iohid.gpu_mtr_temp_sensor1")

        let pAvg = readings.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }
        #expect(pAvg?.name == "CPU Performance Cores Average")
        #expect(pAvg?.rawName.hasPrefix("Computed") == false)
        #expect(pAvg?.computedOrigin == .iohid)
    }

    @Test("Chip classification, curated SMC CPU fallback, M5 Super cores, case-sensitive IDs, no blending, and no duplicate weighting")
    func chipFallbackAndCaseSensitivity() {
        // 1. Chip classification (never guesses M6/A18)
        #expect(AppleSiliconChip.classify(brandString: "Apple M1") == .m1Base)
        #expect(AppleSiliconChip.classify(brandString: "Apple M1 Max") == .m1ProMax)
        #expect(AppleSiliconChip.classify(brandString: "Apple M2 Pro") == .m2ProMax)
        #expect(AppleSiliconChip.classify(brandString: "Apple M3") == .m3Base)
        #expect(AppleSiliconChip.classify(brandString: "Apple M4 Pro") == .m4ProMax)
        #expect(AppleSiliconChip.classify(brandString: "Apple M5 Max") == .m5ProMax)
        #expect(AppleSiliconChip.classify(brandString: "Apple M5") == .m5Base)
        #expect(AppleSiliconChip.classify(brandString: "Apple M6") == .unknown)
        #expect(AppleSiliconChip.classify(brandString: "Apple A18 Pro") == .unknown)

        // 2. Duplicate HID entries do not double-weight computed averages
        let dupHID: [RawHIDTemperature] = [
            RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: 50.0),
            RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: 90.0), // duplicate ID ignored
            RawHIDTemperature(productName: "pACC MTR Temp Sensor3", celsius: 60.0),
        ]
        let dupReadings = ThermalSensorAggregator.buildReadings(hidReadings: dupHID, smcReadings: [], chip: .m1Base)
        let dupPAvg = dupReadings.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }
        #expect(dupPAvg?.celsius == 55.0)
        #expect(dupPAvg?.computedOrigin == .iohid)

        // 3. IOHID preference: never blend SMC CPU keys into IOHID averages
        let noBlend = ThermalSensorAggregator.buildReadings(
            hidReadings: [RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: 45.0)],
            smcReadings: [SMCTemperatureReading(key: "Tp2a", celsius: 85.0), SMCTemperatureReading(key: "Te0a", celsius: 80.0)],
            chip: .m1Base
        )
        #expect(noBlend.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }?.celsius == 45.0)
        #expect(noBlend.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }?.computedOrigin == .iohid)
        // E average is NOT created from SMC when IOHID already owns CPU groups
        #expect(noBlend.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID } == nil)

        // 4. M3 SMC fallback: uses known P/E keys and ignores Tf* setpoints
        let m3SMC: [SMCTemperatureReading] = [
            SMCTemperatureReading(key: "Tp05", celsius: 50.0),
            SMCTemperatureReading(key: "Tp0D", celsius: 54.0),
            SMCTemperatureReading(key: "Te05", celsius: 40.0),
            SMCTemperatureReading(key: "Te0S", celsius: 44.0),
            SMCTemperatureReading(key: "Tf04", celsius: 99.0), // thermal setpoint — must NOT enter CPU averages
        ]
        let m3Res = ThermalSensorAggregator.evaluateSMCFallback(smcReadings: m3SMC, chip: .m3ProMax)
        #expect(m3Res.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }?.celsius == 52.0)
        #expect(m3Res.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }?.computedOrigin == .smc)
        #expect(m3Res.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID }?.celsius == 42.0)
        #expect(m3Res.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID }?.computedOrigin == .smc)

        // 5. M5 Pro/Max: separate P and Super averages, no invented E, case-sensitive IDs (Tp0D vs Tp0d)
        let m5SMC: [SMCTemperatureReading] = [
            SMCTemperatureReading(key: "Tp0O", celsius: 60.0),
            SMCTemperatureReading(key: "Tp0d", celsius: 64.0),
            SMCTemperatureReading(key: "Tp0D", celsius: 99.0), // different case key, NOT in M5 P list
            SMCTemperatureReading(key: "Tp00", celsius: 70.0),
            SMCTemperatureReading(key: "Tp04", celsius: 74.0),
        ]
        let m5Res = ThermalSensorAggregator.evaluateSMCFallback(smcReadings: m5SMC, chip: .m5ProMax)
        #expect(m5Res.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID }?.celsius == 62.0)
        #expect(m5Res.first { $0.id == ThermalSensorAggregator.cpuSuperAverageID }?.celsius == 72.0)
        #expect(m5Res.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID } == nil)
        #expect(m5Res.contains { $0.id == "smc.Tp0d" })
        #expect(m5Res.contains { $0.id == "smc.Tp0D" })

        // 6. Unknown chip stays monitoring-only (no CPU averages invented)
        let unknownRes = ThermalSensorAggregator.evaluateSMCFallback(smcReadings: m3SMC, chip: .unknown)
        #expect(unknownRes.first { $0.id == ThermalSensorAggregator.cpuPerformanceAverageID } == nil)
        #expect(unknownRes.first { $0.id == ThermalSensorAggregator.cpuEfficiencyAverageID } == nil)
    }
}
