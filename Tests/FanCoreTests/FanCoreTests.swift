import Testing
import Foundation
import FanCore
import SMCKit
import ThermalSensors
import HelperProtocol
import FanTestSupport

private final class StubFanReader: FanReadingProvider, @unchecked Sendable {
    var fans: [FanReading]
    var errorToThrow: Error?
    init(fans: [FanReading]) { self.fans = fans }
    func readFans() throws -> [FanReading] {
        if let err = errorToThrow { throw err }
        return fans
    }
}

private final class StubSensorReader: SensorReadingProvider, @unchecked Sendable {
    var sensors: [ThermalSensorReading]
    init(sensors: [ThermalSensorReading]) { self.sensors = sensors }
    var unavailable = false
    func readSensors() throws -> [ThermalSensorReading] {
        if unavailable { throw CocoaError(.fileReadUnknown) }
        return sensors
    }
}

private final class StubCompetitorDetector: CompetitorDetecting, @unchecked Sendable {
    var status: CompetitorStatus
    init(status: CompetitorStatus = .none) { self.status = status }
    func detect(fans: [FanReading], ownedFanIndices: Set<Int>) -> CompetitorStatus { status }
}

private func makeFan(
    index: Int = 0,
    actual: Double = 1200,
    min: Double = 1199,
    max: Double = 7199,
    target: Double = 1199,
    mode: FanHardwareMode = .auto
) -> FanReading {
    FanReading(index: index, name: "Right side", actualRPM: actual, minRPM: min, maxRPM: max, targetRPM: target, mode: mode)
}

private func makeCPUSensor(temp: Double, at date: Date = Date()) -> ThermalSensorReading {
    ThermalSensorReading(
        id: ThermalSensorAggregator.cpuPerformanceAverageID,
        name: "CPU Performance Cores Average",
        rawName: "Computed (7 P-core sensors)",
        celsius: temp,
        group: .cpu,
        source: .computed,
        isComputed: true,
        timestamp: date
    )
}

@Suite("FanCoreTests")
struct FanCoreTests {
    @Test("Losing only the performance cluster while under fixed control restores Auto")
    @MainActor
    func partialCPUTelemetryLoss() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hardware = SimulatedSMC(fans: [makeFan()])
        let session = HelperSession(backend: hardware, expectedToken: "tok", sleepProvider: { _ in })
        let writer = SimulatedFanWriterClient(session: session, token: "tok")
        let efficiency = ThermalSensorReading(
            id: ThermalSensorAggregator.cpuEfficiencyAverageID, name: "Efficiency", rawName: "E",
            celsius: 40, group: .cpu, source: .computed, computedOrigin: .iohid, isComputed: true
        )
        let sensor = StubSensorReader(sensors: [makeCPUSensor(temp: 50), efficiency])
        let model = NativeFansModel(
            fanReader: hardware, sensorReader: sensor, competitorDetector: StubCompetitorDetector(),
            profileStore: ProfileStore(supportDirectory: dir), writerClient: writer,
            thermalStateProvider: { .nominal }
        )
        await model.refreshOnce()
        model.setDraftMode(.fixed(rpm: 2400), forFanIndex: 0)
        await model.applyDraft()
        #expect(model.ownedFans == [0])
        sensor.sensors = [efficiency]
        await model.refreshOnce()
        #expect(model.ownedFans.isEmpty)
        #expect(model.fans.first?.mode == .auto)
        #expect(await writer.isSessionActive == false)
        #expect(model.notices.last?.title == "CPU thermal telemetry unavailable")
    }

    @Test("Switching the only manual fan keeps the helper until the whole profile is applied")
    @MainActor
    func switchBetweenSingleFanProfiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hardware = SimulatedSMC(fans: [makeFan(index: 0), makeFan(index: 1, max: 5777)])
        let clock = VirtualClock()
        let helper = HelperSession(
            backend: hardware, expectedToken: "local-test",
            nowProvider: { clock.now() }, sleepProvider: { clock.advance(by: $0) }
        )
        let writer = SimulatedFanWriterClient(session: helper, token: "local-test")
        let sensor = StubSensorReader(sensors: [makeCPUSensor(temp: 49)])
        let model = NativeFansModel(
            fanReader: hardware, sensorReader: sensor, competitorDetector: StubCompetitorDetector(),
            profileStore: ProfileStore(supportDirectory: dir), writerClient: writer,
            thermalStateProvider: { .nominal }
        )
        await model.refreshOnce()
        var profiles: [FanProfile] = []
        for index in 0...1 {
            model.setDraftMode(.fixed(rpm: 2500), forFanIndex: index)
            model.setDraftMode(.auto, forFanIndex: 1 - index)
            profiles.append(try model.saveDraftAsNewProfile(name: "Fan \(index) only"))
        }
        // A subsecond A -> B -> A burst would require a sixth write to get
        // back to Auto. The rejected takeover must also release the second fan.
        for index in [0, 1, 0] {
            await model.selectAndApplyProfile(profiles[index])
        }
        #expect(model.notices.last?.detail.contains("Rate limit") == true)
        #expect(model.ownedFans.isEmpty)
        #expect(try hardware.readFans().allSatisfy { $0.mode == .auto })
        #expect(await writer.isSessionActive == false)

        // Ordinary switches stay on a single connection even when the selected
        // profile moves manual control from one fan to the other.
        for index in [0, 1, 0] {
            clock.advance(by: .seconds(1))
            await model.selectAndApplyProfile(profiles[index])
            #expect(model.ownedFans == [index])
            #expect(model.activeAppliedProfileID == profiles[index].id)
            #expect(try hardware.readFan(index: index).mode == .manual)
            #expect(try hardware.readFan(index: 1 - index).mode == .auto)
            #expect(await writer.isSessionActive)
        }
        #expect(await writer.ensureSessionCount == 2)
        // The next profile passes the UI's cached check but fails a fresh sensor read.
        sensor.sensors = []
        await model.selectAndApplyProfile(profiles[1])
        #expect(model.ownedFans.isEmpty)
        #expect(model.activeAppliedProfileID == FanProfile.builtInAutoID)
        #expect(try hardware.readFans().allSatisfy { $0.mode == .auto })
        #expect(await writer.isSessionActive == false)
    }

    @Test("Curve math computes linear ramp and clamps to hardware min..max")
    func curveMathClamps() {
        #expect(FanCurveMath.targetRPM(temperature: 30, startTemp: 45, fullTemp: 85, minRPM: 1200, maxRPM: 7200) == 1200)
        #expect(FanCurveMath.targetRPM(temperature: 45, startTemp: 45, fullTemp: 85, minRPM: 1200, maxRPM: 7200) == 1200)
        #expect(FanCurveMath.targetRPM(temperature: 65, startTemp: 45, fullTemp: 85, minRPM: 1200, maxRPM: 7200) == 4200)
        #expect(FanCurveMath.targetRPM(temperature: 85, startTemp: 45, fullTemp: 85, minRPM: 1200, maxRPM: 7200) == 7200)
        #expect(FanCurveMath.targetRPM(temperature: 100, startTemp: 45, fullTemp: 85, minRPM: 1200, maxRPM: 7200) == 7200)
        #expect(FanCurveMath.clampRPM(99999, minRPM: 1200, maxRPM: 7200) == 7200)
        #expect(FanCurveMath.clampRPM(-100, minRPM: 1200, maxRPM: 7200) == 1200)
    }

    @Test("Draft validation rejects start>=full, out-of-range temps, missing sensors, and out-of-range fixed RPM")
    func draftValidation() {
        let fans = [makeFan()]
        let sensors = [makeCPUSensor(temp: 50)]

        var draft = ControlDraft()
        draft.draftModes[0] = .sensor(sensorId: "missing.sensor", startTemp: 80, fullTemp: 60)
        let issues = draft.validate(fans: fans, sensors: sensors)
        #expect(issues.count == 2)

        draft.draftModes[0] = .sensor(sensorId: ThermalSensorAggregator.cpuPerformanceAverageID, startTemp: 15, fullTemp: 110)
        let rangeIssues = draft.validate(fans: fans, sensors: sensors)
        #expect(rangeIssues.count == 2)

        draft.draftModes[0] = .fixed(rpm: 9000)
        let rpmIssues = draft.validate(fans: fans, sensors: sensors)
        #expect(rpmIssues.count == 1)

        draft.draftModes[0] = .sensor(sensorId: ThermalSensorAggregator.cpuPerformanceAverageID, startTemp: 45, fullTemp: 85)
        #expect(draft.validate(fans: fans, sensors: sensors).isEmpty)
        #expect(draft.isDirty)
        draft.revert()
        #expect(!draft.isDirty)
    }

    @Test("Control engine enforces 2 C hysteresis and >= 50 RPM delta")
    func controlLoopHysteresisAndStep() {
        var engine = FanControlEngine()
        let baseDate = Date(timeIntervalSince1970: 1_000_000)
        let fan = makeFan(min: 1200, max: 7200)
        let applied: [Int: FanControlMode] = [
            0: .sensor(sensorId: ThermalSensorAggregator.cpuPerformanceAverageID, startTemp: 45, fullTemp: 85)
        ]

        // Initial tick at 55 C -> 25% of 6000 + 1200 = 2700 RPM
        let a1 = engine.evaluate(
            now: baseDate,
            fans: [fan],
            sensors: [makeCPUSensor(temp: 55, at: baseDate)],
            appliedModes: applied,
            ownedFans: [],
            competitor: .none,
            thermalState: .nominal
        )
        #expect(a1 == [.setManual(fanIndex: 0, rpm: 2700)])

        // +1 C change (56 C) is within 2 C hysteresis -> no new write
        let t2 = baseDate.addingTimeInterval(2)
        let a2 = engine.evaluate(
            now: t2,
            fans: [fan],
            sensors: [makeCPUSensor(temp: 56, at: t2)],
            appliedModes: applied,
            ownedFans: [0],
            competitor: .none,
            thermalState: .nominal
        )
        #expect(a2.isEmpty)

        // +2 C change (57 C) -> 3000 RPM (delta 300 >= 50) -> new write
        let t3 = baseDate.addingTimeInterval(4)
        let a3 = engine.evaluate(
            now: t3,
            fans: [fan],
            sensors: [makeCPUSensor(temp: 57, at: t3)],
            appliedModes: applied,
            ownedFans: [0],
            competitor: .none,
            thermalState: .nominal
        )
        #expect(a3 == [.setManual(fanIndex: 0, rpm: 3000)])
    }

    @Test("Safety guards: stale sensor (>10s), missing sensor, hot CPU (>=95C) on fixed & curve, thermalState serious, competitor mid-session")
    func safetyGuards() {
        let baseDate = Date(timeIntervalSince1970: 2_000_000)
        let fan = makeFan(min: 1200, max: 7200, mode: .manual)

        // Stale sensor (> 10s)
        do {
            var engine = FanControlEngine()
            let staleSensor = makeCPUSensor(temp: 55, at: baseDate.addingTimeInterval(-12))
            let actions = engine.evaluate(
                now: baseDate,
                fans: [fan],
                sensors: [staleSensor],
                appliedModes: [0: .sensor(sensorId: ThermalSensorAggregator.cpuPerformanceAverageID, startTemp: 45, fullTemp: 85)],
                ownedFans: [0],
                competitor: .none,
                thermalState: .nominal
            )
            #expect(actions.count == 1)
            if case .setAuto(let idx, let notice) = actions.first {
                #expect(idx == 0)
                #expect(notice != nil)
            } else {
                Issue.record("Expected setAuto for stale sensor")
            }
        }

        // Hot CPU >= 95 C on FIXED RPM (even at maxRPM) -> Auto
        do {
            var engine = FanControlEngine()
            let hotSensor = makeCPUSensor(temp: 96, at: baseDate)
            let actions = engine.evaluate(
                now: baseDate,
                fans: [fan],
                sensors: [hotSensor],
                appliedModes: [0: .fixed(rpm: 7200)],
                ownedFans: [0],
                competitor: .none,
                thermalState: .nominal
            )
            #expect(actions.count == 1)
            if case .setAuto(let idx, let notice) = actions.first {
                #expect(idx == 0)
                #expect(notice?.title == "Thermal guard activated")
            } else {
                Issue.record("Expected setAuto for hot guard on fixed RPM regardless of target")
            }
        }

        // ProcessInfo.ThermalState.serious on fixed RPM -> Auto
        do {
            var engine = FanControlEngine()
            let coolSensor = makeCPUSensor(temp: 60, at: baseDate)
            let actions = engine.evaluate(
                now: baseDate,
                fans: [fan],
                sensors: [coolSensor],
                appliedModes: [0: .fixed(rpm: 2000)],
                ownedFans: [0],
                competitor: .none,
                thermalState: .serious
            )
            #expect(actions.count == 1)
            if case .setAuto(let idx, let notice) = actions.first {
                #expect(idx == 0)
                #expect(notice?.title == "Thermal guard activated")
            } else {
                Issue.record("Expected setAuto for thermalState serious")
            }
        }

        // Competitor appears mid-session -> releaseAll
        do {
            var engine = FanControlEngine()
            let actions = engine.evaluate(
                now: baseDate,
                fans: [fan],
                sensors: [makeCPUSensor(temp: 55, at: baseDate)],
                appliedModes: [0: .fixed(rpm: 2000)],
                ownedFans: [0],
                competitor: CompetitorStatus(detected: true, competitorName: "Macs Fan Control", reason: "MFC started"),
                thermalState: .nominal
            )
            #expect(actions.count == 1)
            if case .releaseAll = actions.first {
                // pass
            } else {
                Issue.record("Expected releaseAll when competitor appears")
            }
        }
    }

    @Test("ProfileStore round-trips fixture, protects built-in, backs up corrupt JSON")
    func profileStoreRoundTripAndCorruption() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = ProfileStore(supportDirectory: tmpDir)

        // Load fixture from Tests/Fixtures/profiles.v1.json
        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/Fixtures/profiles.v1.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let imported = try store.importJSON(fixtureData)
        #expect(imported.profiles.count == 3)
        #expect(imported.profiles.first?.isBuiltIn == true)

        try store.save(imported)
        let loaded = store.load()
        #expect(loaded.corruptBackupURL == nil)
        #expect(loaded.document == imported)

        // Corrupt file backup test
        try "{ not valid json".write(to: store.fileURL, atomically: true, encoding: .utf8)
        let corruptResult = store.load()
        #expect(corruptResult.corruptBackupURL != nil)
        #expect(corruptResult.notice != nil)
        #expect(corruptResult.document.profiles.count == 1)
        #expect(corruptResult.document.profiles.first?.id == FanProfile.builtInAutoID)
    }

    @Test("Portability marks missing fan and missing sensor unavailable and falls back to Auto")
    func profilePortability() {
        let profile = FanProfile(
            name: "Two-Fan Mac",
            fanModes: [
                "0": .fixed(rpm: 2500),
                "1": .sensor(sensorId: "unknown.sensor", startTemp: 40, fullTemp: 80),
            ]
        )
        let fans = [makeFan(index: 0)]
        let sensors = [makeCPUSensor(temp: 50)]

        let eval = ProfilePortability.evaluate(profile: profile, fans: fans, sensors: sensors)
        #expect(eval.first { $0.fanIndex == 0 }?.isAvailable == true)
        #expect(eval.first { $0.fanIndex == 1 }?.isAvailable == false)

        let effective = ProfilePortability.effectiveModes(profile: profile, fans: fans, sensors: sensors)
        #expect(effective[0] == .fixed(rpm: 2500))
        #expect(effective[1] == nil)
    }

    @Test("NativeFansModel end-to-end: empty state, competitor gating, profile CRUD, apply, sleep/wake no auto-apply, bounded Test fan")
    @MainActor
    func appModelEndToEnd() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = ProfileStore(supportDirectory: tmpDir)

        // No fans empty state
        do {
            let simSMC = SimulatedSMC(fans: [])
            let session = HelperSession(backend: simSMC, expectedToken: "tok")
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let model = NativeFansModel(
                fanReader: StubFanReader(fans: []),
                sensorReader: StubSensorReader(sensors: []),
                competitorDetector: StubCompetitorDetector(),
                profileStore: store,
                writerClient: writer
            )
            await model.refreshOnce()
            #expect(model.hasNoFans)
            #expect(model.applyDisabledReason == "No controllable fans found on this Mac.")
        }

        // Full flow with 1 fan
        let simSMC = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let clock = VirtualClock()
        let session = HelperSession(
            backend: simSMC,
            expectedToken: "tok",
            nowProvider: { clock.now() },
            sleepProvider: { clock.advance(by: $0) }
        )
        let writer = SimulatedFanWriterClient(session: session, token: "tok")
        let comp = StubCompetitorDetector(status: CompetitorStatus(detected: true, competitorName: "Macs Fan Control", reason: "Macs Fan Control is running – Native Fans is read-only"))
        let model = NativeFansModel(
            fanReader: simSMC,
            sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 50)]),
            competitorDetector: comp,
            profileStore: store,
            writerClient: writer
        )
        await model.refreshOnce()

        // Competitor running -> draft editing still works, Apply disabled
        model.setDraftMode(.fixed(rpm: 2400), forFanIndex: 0)
        #expect(model.controlDraft.isDirty)
        #expect(!model.canApplyDraft)
        #expect(model.applyDisabledReason?.contains("Macs Fan Control") == true)

        // Profile save, rename, delete, built-in immutable while competitor running
        let created = try model.saveDraftAsNewProfile(name: "Work Quiet")
        try model.renameProfile(id: created.id, newName: "Work Quiet 2")
        #expect(model.profilesDocument.profiles.contains { $0.name == "Work Quiet 2" })
        #expect(throws: ProfileStoreError.builtInImmutable) {
            try model.deleteProfile(id: FanProfile.builtInAutoID)
        }

        // Competitor exits -> Apply works
        comp.status = .none
        await model.refreshOnce()
        #expect(model.canApplyDraft)

        let savedProfile = model.profilesDocument.profiles.first { $0.id == created.id }!
        await model.selectAndApplyProfile(savedProfile)
        #expect(model.isManualControlActive)
        #expect(model.ownedFans == [0])
        #expect(try simSMC.readFans().first?.targetRPM == 2400)

        // Sleep releases to Auto; Wake does NOT auto-apply
        await model.handleWillSleep()
        #expect(!model.isManualControlActive)
        #expect(try simSMC.readFans().first?.mode == .auto)

        clock.advance(by: .seconds(30))
        await model.handleDidWake()
        #expect(!model.isManualControlActive)
        #expect(try simSMC.readFans().first?.mode == .auto)

        // Bounded Test fan from clean Auto ends privilege on success
        await model.runTestFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 5)
        #expect(model.lastTestOutcome?.autoConfirmed == true)
        #expect((model.lastTestOutcome?.peakRPM ?? 0) >= 2000)
        #expect(try simSMC.readFans().first?.mode == .auto)
        #expect(await writer.isSessionActive == false)
        #expect(model.helperSessionActive == false)

        try model.deleteProfile(id: created.id)
        #expect(!model.profilesDocument.profiles.contains { $0.id == created.id })
    }

    @Test("Rejects malformed profiles (1e100 RPM, duplicate IDs, built-in spoof, invalid sensor range) and safe RPM formatting never traps")
    func malformedProfilesAndSafeFormatting() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-bad-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = ProfileStore(supportDirectory: tmpDir)

        let hugeRPM = #"{"schemaVersion":1,"selectedProfileID":"p1","profiles":[{"id":"p1","name":"Bad","isBuiltIn":false,"fanModes":{"0":{"fixed":{"rpm":1e100}}}}]}"#
        #expect(throws: ProfileStoreError.self) {
            _ = try store.importJSON(Data(hugeRPM.utf8))
        }

        let dupIDs = #"{"schemaVersion":1,"selectedProfileID":"p1","profiles":[{"id":"p1","name":"A","isBuiltIn":false,"fanModes":{}},{"id":"p1","name":"B","isBuiltIn":false,"fanModes":{}}]}"#
        #expect(throws: ProfileStoreError.self) {
            _ = try store.importJSON(Data(dupIDs.utf8))
        }

        let builtInSpoof = #"{"schemaVersion":1,"selectedProfileID":"p1","profiles":[{"id":"spoof","name":"Fake","isBuiltIn":true,"fanModes":{}}]}"#
        #expect(throws: ProfileStoreError.self) {
            _ = try store.importJSON(Data(builtInSpoof.utf8))
        }

        let badCurve = #"{"schemaVersion":1,"selectedProfileID":"p1","profiles":[{"id":"p1","name":"Curve","isBuiltIn":false,"fanModes":{"0":{"sensor":{"sensorId":"cpu.performance.average","startTemp":90,"fullTemp":60}}}}]}"#
        #expect(throws: ProfileStoreError.self) {
            _ = try store.importJSON(Data(badCurve.utf8))
        }

        // Safe RPM formatting never traps on NaN, Inf, or 1e100
        #expect(FanReading.safeRPMText(.nan) == "—")
        #expect(FanReading.safeRPMText(.infinity) == "—")
        #expect(FanReading.safeRPMText(1e100) == "—")
        #expect(FanReading.safeRPMInt(.nan) == 0)
        #expect(FanReading.safeRPMInt(1e100) == 99_999)
    }

    @Test("Fixed control relinquishes on missing/stale CPU averages, failed setManual clears appliedModes, and foreign manual is never labeled Auto")
    @MainActor
    func adversarialModelGuards() async throws {
        let baseDate = Date(timeIntervalSince1970: 3_000_000)
        let fan = makeFan(index: 0, actual: 1200, min: 1199, max: 7199, mode: .manual)
        var engine = FanControlEngine()

        // Missing CPU averages under fixed control -> setAuto
        let missingCPU = engine.evaluate(
            now: baseDate,
            fans: [fan],
            sensors: [],
            appliedModes: [0: .fixed(rpm: 2000)],
            ownedFans: [0],
            competitor: .none,
            thermalState: .nominal
        )
        #expect(missingCPU.count == 1)
        if case .setAuto(let idx, let notice) = missingCPU.first {
            #expect(idx == 0)
            #expect(notice?.title == "CPU thermal telemetry unavailable")
        } else {
            Issue.record("Expected setAuto when CPU averages are missing under fixed control")
        }

        // Foreign manual fan is labeled External Manual, never Auto (macOS)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-adv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let simSMC = SimulatedSMC(fans: [makeFan(index: 0, mode: .manual)])
        let session = HelperSession(backend: simSMC, expectedToken: "tok", sleepProvider: { _ in })
        let writer = SimulatedFanWriterClient(session: session, token: "tok")
        let model = NativeFansModel(
            fanReader: simSMC,
            sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 50)]),
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer
        )
        await model.refreshOnce()
        #expect(model.appliedProfileName == "External Manual")

        // Failed setManual clears appliedModes so subsequent refreshOnce does not retry
        simSMC.setFanState(index: 0, reading: makeFan(index: 0, mode: .auto))
        simSMC.failNextTargetWrite = true
        await model.refreshOnce()
        model.setDraftMode(.fixed(rpm: 2500), forFanIndex: 0)
        await model.applyDraft()
        #expect(model.controlDraft.appliedModes[0] == nil)
        #expect(model.ownedFans.isEmpty)
        #expect(await writer.isSessionActive == false)
    }

    @Test("Integrated rollback: ambiguous mode write + failed restore releases/disconnects, preserves unconfirmed indices, stops heartbeat, blocks manual until positively Auto")
    @MainActor
    func integratedRollbackAndUnconfirmedState() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-rb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Case A: transient failNextAutoRestore recovers cleanly via bounded retries and disconnects
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 44)]),
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            smc.ambiguousFailNextModeWrite = true
            smc.failNextAutoRestore = true
            model.setDraftMode(.fixed(rpm: 2500), forFanIndex: 0)
            await model.applyDraft()
            for _ in 0..<4 { await model.refreshOnce() }

            #expect(try smc.readFans()[0].mode == .auto)
            #expect(await session.currentOwnedFans.isEmpty)
            #expect(model.ownedFans.isEmpty)
            #expect(model.unconfirmedFans.isEmpty)
            #expect(await writer.isSessionActive == false)
            #expect(await writer.heartbeatCount == 0)
        }

        // Case B: persistent ignoreAutoRestoreHardware -> disconnects, stops heartbeat, preserves unconfirmed [0], blocks manual, allows Auto
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 44)]),
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            smc.ambiguousFailNextModeWrite = true
            smc.ignoreAutoRestoreHardware = true
            model.setDraftMode(.fixed(rpm: 2500), forFanIndex: 0)
            await model.applyDraft()
            for _ in 0..<4 { await model.refreshOnce() }

            #expect(await writer.isSessionActive == false)
            #expect(await writer.heartbeatCount == 0)
            #expect(model.ownedFans.isEmpty)
            #expect(model.unconfirmedFans == [0])
            #expect(model.hasUnverifiedRestore == true)
            #expect(model.canRestoreAuto == true)
            #expect(model.canApplyDraft == false)
            #expect(model.appliedProfileName.contains("Unverified"))
            #expect(model.appliedProfileName != "External Manual")
            #expect(model.appliedProfileName != "Auto (macOS)")

            // Auto draft must remain selectable even while unconfirmed
            model.setDraftMode(.auto, forFanIndex: 0)
            #expect(model.canApplyDraft == true)

            // Positively re-reading valid Auto clears unconfirmed state
            smc.setFanState(index: 0, reading: makeFan(index: 0, mode: .auto))
            await model.refreshOnce()
            #expect(model.unconfirmedFans.isEmpty)
            #expect(model.appliedProfileName == "Auto (macOS)")
        }

        // Case C: Partial multi-fan failure cancels further intents, releases fan 0, disconnects, never labels active
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto), makeFan(index: 1, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 44)]),
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            model.setDraftMode(.fixed(rpm: 2500), forFanIndex: 0)
            model.setDraftMode(.fixed(rpm: 2600), forFanIndex: 1)
            // Make fan 1 fail on target write after fan 0 succeeds
            // Wait: set failNextTargetWrite only affects first target write, so test fan 0 fail + fan 1 cancelled
            smc.failNextTargetWrite = true
            await model.applyDraft()
            #expect(model.ownedFans.isEmpty)
            #expect(model.controlDraft.appliedModes.isEmpty)
            #expect(await writer.isSessionActive == false)
            #expect(try smc.readFans().allSatisfy { $0.mode == .auto })
        }

        // Case D: Heartbeat disconnect preserves unconfirmed fans and never reports false Auto
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 44)]),
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            model.setDraftMode(.fixed(rpm: 2500), forFanIndex: 0)
            await model.applyDraft()
            #expect(model.ownedFans == [0])

            await writer.setFailNextHeartbeat(true)
            await model.refreshOnce()
            #expect(model.ownedFans.isEmpty)
            #expect(model.unconfirmedFans == [0])
            #expect(model.canRestoreAuto == true)
            #expect(model.appliedProfileName != "Auto (macOS)")
        }
    }

    @Test("Thermal safety: missing CPU average blocks battery curve and Test Fan pre-auth; ongoing non-CPU curve reverts on missing CPU average; invalid/unknown fan never Auto")
    @MainActor
    func thermalAndInvalidHardwareBoundaries() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-therm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let batteryOnly = ThermalSensorReading(id: "smc.tb0t", name: "Battery", rawName: "TB0T", celsius: 36, group: .battery, source: .smc)

        let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
        let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
        let writer = SimulatedFanWriterClient(session: session, token: "tok")
        let sensorReader = StubSensorReader(sensors: [batteryOnly])
        let model = NativeFansModel(
            fanReader: smc,
            sensorReader: sensorReader,
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer
        )
        await model.refreshOnce()

        // No CPU average + cool battery sensor -> blocks battery curve AND Test Fan pre-auth
        model.setDraftMode(.sensor(sensorId: "smc.tb0t", startTemp: 40, fullTemp: 75), forFanIndex: 0)
        #expect(model.canApplyDraft == false)
        #expect(model.testFanDisabledReason != nil)
        await model.applyDraft()
        #expect(await writer.ensureSessionCount == 0)

        // Ongoing non-CPU curve reverts when CPU average disappears
        var engine = FanControlEngine()
        let baseDate = Date(timeIntervalSince1970: 4_000_000)
        let actions = engine.evaluate(
            now: baseDate,
            fans: [makeFan(index: 0, mode: .manual)],
            sensors: [batteryOnly],
            appliedModes: [0: .sensor(sensorId: "smc.tb0t", startTemp: 40, fullTemp: 75)],
            ownedFans: [0],
            competitor: .none,
            thermalState: .nominal
        )
        #expect(actions.count == 1)
        if case .setAuto(let idx, _) = actions.first {
            #expect(idx == 0)
        } else {
            Issue.record("Expected setAuto on non-CPU curve when CPU average is missing")
        }

        // Invalid/NaN/unknown hardware reading is never treated as Auto and blocks manual apply
        sensorReader.sensors = [batteryOnly, makeCPUSensor(temp: 44)]
        smc.setFanState(index: 0, reading: FanReading(index: 0, name: "Sim", actualRPM: .nan, minRPM: 1199, maxRPM: 7199, targetRPM: 1199, mode: .unknown))
        await model.refreshOnce()
        #expect(model.canApplyDraft == false)
        #expect(model.testFanDisabledReason != nil)
        #expect(model.hasCleanAutoHardware == false)
        #expect(model.appliedProfileName != "Auto (macOS)")
    }

    @Test("Profile draft sync, relaunch hydration, non-destructive import, spoofed Auto rejection, and invalid draft not blocking valid profile switch")
    @MainActor
    func profileDraftSyncAndImportSemantics() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-prof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = ProfileStore(supportDirectory: tmpDir)

        // Reject spoofed Auto and duplicate case-insensitive names on import
        let spoofAuto = #"{"schemaVersion":1,"selectedProfileID":"p1","profiles":[{"id":"p1","name":"Auto","isBuiltIn":false,"fanModes":{}}]}"#
        #expect(throws: ProfileStoreError.self) {
            _ = try store.importJSON(Data(spoofAuto.utf8))
        }
        let dupNames = #"{"schemaVersion":1,"selectedProfileID":"p1","profiles":[{"id":"p1","name":"Quiet","isBuiltIn":false,"fanModes":{}},{"id":"p2","name":"quiet","isBuiltIn":false,"fanModes":{}}]}"#
        #expect(throws: ProfileStoreError.self) {
            _ = try store.importJSON(Data(dupNames.utf8))
        }

        let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
        let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
        let writer = SimulatedFanWriterClient(session: session, token: "tok")
        let model = NativeFansModel(
            fanReader: smc,
            sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 50)]),
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: store,
            writerClient: writer
        )
        await model.refreshOnce()

        // Create CPU curve profile, load it, then Revert -> must sync selectedProfileID back to Auto
        model.setDraftMode(.sensor(sensorId: ThermalSensorAggregator.cpuPerformanceAverageID, startTemp: 45, fullTemp: 85), forFanIndex: 0)
        let curveProfile = try model.saveDraftAsNewProfile(name: "Cool CPU")
        #expect(model.profilesDocument.selectedProfileID == curveProfile.id)

        model.revertDraft()
        #expect(model.controlDraft.draftMode(for: 0) == .auto)
        #expect(model.profilesDocument.selectedProfileID == FanProfile.builtInAutoID)

        // Select curveProfile and simulate relaunch -> hydrates draft on first valid read, never auto-applies
        model.loadProfileIntoDraft(curveProfile)
        let relaunched = NativeFansModel(
            fanReader: smc,
            sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 50)]),
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: store,
            writerClient: writer
        )
        await relaunched.refreshOnce()
        #expect(relaunched.controlDraft.draftMode(for: 0) == .sensor(sensorId: ThermalSensorAggregator.cpuPerformanceAverageID, startTemp: 45, fullTemp: 85))
        #expect(relaunched.profilesDocument.selectedProfileID == curveProfile.id)
        #expect(relaunched.isManualControlActive == false)
        #expect(await writer.ensureSessionCount == 0)

        // Non-destructive merge import preserves existing custom profiles
        let importJSON = #"{"schemaVersion":1,"selectedProfileID":"imp1","profiles":[{"id":"imp1","name":"Cool CPU","isBuiltIn":false,"fanModes":{"0":{"fixed":{"rpm":2200}}}}]}"#
        try relaunched.importProfilesData(Data(importJSON.utf8), mode: .merge)
        #expect(relaunched.profilesDocument.profiles.contains { $0.name == "Cool CPU" })
        #expect(relaunched.profilesDocument.profiles.contains { $0.name == "Cool CPU (2)" })

        // Invalid existing draft does NOT block switching to a valid saved profile
        relaunched.setDraftMode(.sensor(sensorId: "nonexistent.sensor", startTemp: 45, fullTemp: 85), forFanIndex: 0)
        #expect(relaunched.canApplyDraft == false)
        #expect(relaunched.canApplyProfile(curveProfile) == true)
        await relaunched.selectAndApplyProfile(curveProfile)
        #expect(relaunched.isManualControlActive == true)
        #expect(relaunched.activeAppliedProfileID == curveProfile.id)
    }

    @Test("Two-fan independent limits & bidirectional portability, mode 3 blocked pre-admin, secondary fan disappearance, lost IOHID not masked by SMC fallback, Super-core hot guard")
    @MainActor
    func multiFanPortabilityMode3AndOriginGuard() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-compat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. System-reserved mode 3: monitoring only, rejected BEFORE admin, never shown as Auto
        do {
            let mode3Fan = FanReading(index: 0, name: "Main Fan", actualRPM: 1850, minRPM: 1200, maxRPM: 6200, targetRPM: 1850, mode: .systemReserved)
            let smc = SimulatedSMC(fans: [mode3Fan])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 48)]),
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            #expect(model.hasSystemReservedFan == true)
            #expect(model.appliedProfileName == "System Reserved")
            #expect(model.appliedProfileName != "Auto (macOS)")
            #expect(model.allFansReadOnlyReason?.contains("mode 3") == true)
            #expect(model.testFanDisabledReason != nil)
            model.setDraftMode(.fixed(rpm: 2800), forFanIndex: 0)
            #expect(model.canApplyDraft == false)
            await model.applyDraft()
            #expect(await writer.ensureSessionCount == 0)
            await model.runTestFan()
            #expect(await writer.ensureSessionCount == 0)
        }

        // 2. Two fans with distinct limits (1350..5349 and 1350..5777), bidirectional portable profile + clamping
        do {
            let leftFan = FanReading(index: 0, name: "Left Fan", actualRPM: 1352, minRPM: 1350, maxRPM: 5349, targetRPM: 1350, mode: .auto, modeKeySpelling: .lowerMd)
            let rightFan = FanReading(index: 1, name: "Right Fan", actualRPM: 1349, minRPM: 1350, maxRPM: 5777, targetRPM: 1350, mode: .auto, modeKeySpelling: .lowerMd)
            let smc = SimulatedSMC(fans: [leftFan, rightFan])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let sensors = [makeCPUSensor(temp: 50)]
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: StubSensorReader(sensors: sensors),
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()

            // 1-fan profile moved to 2-fan Mac: fan 0 fixed (clamped to 5349), fan 1 stays Auto
            let oneFanProfile = FanProfile(id: "p1", name: "OneFan", fanModes: ["0": .fixed(rpm: 6500)])
            let effOnTwo = ProfilePortability.effectiveModes(profile: oneFanProfile, fans: [leftFan, rightFan], sensors: sensors)
            #expect(effOnTwo[0] == .fixed(rpm: 5349))
            #expect(effOnTwo[1] == .auto)

            // 2-fan profile moved to 1-fan Mac: fan 1 marked unavailable, fan 0 still applies
            let twoFanProfile = FanProfile(id: "p2", name: "TwoFan", fanModes: ["0": .fixed(rpm: 2800), "1": .fixed(rpm: 3200)])
            let portOnOne = ProfilePortability.evaluate(profile: twoFanProfile, fans: [leftFan], sensors: sensors)
            #expect(portOnOne.contains { $0.fanIndex == 1 && !$0.isAvailable })
            #expect(portOnOne.contains { $0.fanIndex == 0 && $0.isAvailable })

            // Apply two-fan independent settings, then simulate secondary fan disappearing mid-session
            model.setDraftMode(.fixed(rpm: 2800), forFanIndex: 0)
            model.setDraftMode(.fixed(rpm: 3200), forFanIndex: 1)
            await model.applyDraft()
            #expect(model.ownedFans == [0, 1])

            smc.removeFan(at: 1)
            await model.refreshOnce()
            #expect(model.ownedFans.isEmpty)
            #expect(await writer.isSessionActive == false)
            #expect(try smc.readFan(index: 0).mode == .auto)
        }

        // 3. Lost IOHID CPU averages mid-control must NOT be masked by SMC fallback
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let iohidAvg = ThermalSensorReading(
                id: ThermalSensorAggregator.cpuPerformanceAverageID,
                name: "CPU Performance Cores Average",
                rawName: "Average of 7 P-cluster sensors",
                celsius: 50,
                group: .cpu,
                source: .computed,
                computedOrigin: .iohid,
                isComputed: true
            )
            let sensorReader = StubSensorReader(sensors: [iohidAvg])
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: sensorReader,
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            model.setDraftMode(.fixed(rpm: 2600), forFanIndex: 0)
            await model.applyDraft()
            #expect(model.ownedFans == [0])

            // Mid-control: IOHID disappears and SMC fallback takes over -> must revert to Auto!
            let smcFallbackAvg = ThermalSensorReading(
                id: ThermalSensorAggregator.cpuPerformanceAverageID,
                name: "CPU Performance Cores Average",
                rawName: "SMC fallback: average of 7 P-cluster keys",
                celsius: 50,
                group: .cpu,
                source: .computed,
                computedOrigin: .smc,
                isComputed: true
            )
            sensorReader.sensors = [smcFallbackAvg]
            await model.refreshOnce()
            #expect(model.ownedFans.isEmpty)
            #expect(try smc.readFan(index: 0).mode == .auto)
        }

        // 4. M5 Super Cores Average triggers hot guard at >= 95 C
        do {
            var engine = FanControlEngine()
            let now = Date()
            let superHot = ThermalSensorReading(
                id: ThermalSensorAggregator.cpuSuperAverageID,
                name: "CPU Super Cores Average",
                rawName: "SMC fallback: average of 6 Super-cluster keys",
                celsius: 96.0,
                group: .cpu,
                source: .computed,
                computedOrigin: .smc,
                isComputed: true,
                timestamp: now
            )
            let actions = engine.evaluate(
                now: now,
                fans: [makeFan(index: 0, mode: .manual)],
                sensors: [superHot],
                appliedModes: [0: .fixed(rpm: 3000)],
                ownedFans: [0],
                competitor: .none,
                thermalState: .nominal,
                requiredCPUOrigin: .smc
            )
            if case .setAuto(let idx, let notice) = actions.first {
                #expect(idx == 0)
                #expect(notice?.title == "Thermal guard activated")
            } else {
                Issue.record("Expected Super Cores Average >= 95 C to trigger hot guard Auto restore")
            }
        }
    }

    // MARK: - Interruptions and recovery

    enum TestInterruption: CaseIterable, Sendable {
        case competitor, hot, lostCPU, sensorReadError
    }

    @Test("Test Fan interrupts blocked client I/O when safety conditions change", arguments: TestInterruption.allCases)
    @MainActor
    func inFlightTestInterruption(_ cause: TestInterruption) async throws {
        actor StallingTestWriterClient: FanWriterClient {
            var connected = false
            var testContinuation: CheckedContinuation<FanTestOutcome, Error>?
            var testStarted = false
            var disconnectCount = 0

            var isSessionActive: Bool { connected }
            func ensureSession() async throws { connected = true }
            func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] { [] }
            func setAuto(fanIndex: Int) async throws -> [FanReading] { [] }
            func releaseAll() async throws -> ReleaseOutcome { ReleaseOutcome(releasedFans: [], unverifiedFans: []) }
            func heartbeat() async throws {}
            func disconnect() async {
                disconnectCount += 1
                connected = false
                if let cont = testContinuation {
                    testContinuation = nil
                    cont.resume(throwing: HelperError(.disconnected, "Disconnected"))
                }
            }
            func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
                testStarted = true
                return try await withCheckedThrowingContinuation { cont in
                    testContinuation = cont
                }
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let writer = StallingTestWriterClient()
        let sensorReader = StubSensorReader(sensors: [makeCPUSensor(temp: 50)])
        let comp = StubCompetitorDetector(status: .none)
        let model = NativeFansModel(
            fanReader: smc,
            sensorReader: sensorReader,
            competitorDetector: comp,
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer
        )
        await model.refreshOnce()

        let testTask = Task { @MainActor in
            await model.runTestFan(fanIndex: 0, deltaRPM: 800, durationSeconds: 8)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await writer.testStarted) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await writer.testStarted)
        #expect(model.isTestingFan)

        smc.setFanState(index: 0, reading: makeFan(index: 0, actual: 2000, min: 1199, max: 7199, target: 2000, mode: .manual))
        switch cause {
        case .competitor:
            comp.status = CompetitorStatus(detected: true, competitorName: "Another app", reason: "Another controller started")
        case .hot:
            sensorReader.sensors = [makeCPUSensor(temp: 95)]
        case .lostCPU:
            sensorReader.sensors = []
        case .sensorReadError:
            sensorReader.unavailable = true
        }
        await model.refreshOnce()

        // A failed read is not evidence that the fan returned to Auto.
        #expect(await writer.disconnectCount > 0)
        #expect(model.isTestingFan == false)
        #expect(model.unconfirmedFans.contains(0))
        #expect(model.lastTestError != nil)

        await writer.disconnect()
        await testTask.value
        #expect(model.lastTestOutcome == nil)
    }

    @Test("Losing or replacing CPU sensors returns control to macOS for both IOHID and SMC")
    @MainActor
    func cpuConstituentLossAndEqualCountSwap() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-sensors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. IOHID member loss while surviving group average still looks valid
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let initial = ThermalSensorAggregator.buildReadings(
                hidReadings: [
                    RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: 50),
                    RawHIDTemperature(productName: "pACC MTR Temp Sensor3", celsius: 54),
                ],
                smcReadings: [],
                chip: .m1Base
            )
            let sensorReader = StubSensorReader(sensors: initial)
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: sensorReader,
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            model.setDraftMode(.fixed(rpm: 2600), forFanIndex: 0)
            await model.applyDraft()
            #expect(model.ownedFans == [0])

            // Drop Sensor3 -> Sensor2 still produces a valid cpu.performance.average!
            sensorReader.sensors = ThermalSensorAggregator.buildReadings(
                hidReadings: [
                    RawHIDTemperature(productName: "pACC MTR Temp Sensor2", celsius: 50),
                ],
                smcReadings: [],
                chip: .m1Base
            )
            await model.refreshOnce()
            #expect(model.ownedFans.isEmpty)
            #expect(try smc.readFan(index: 0).mode == .auto)
        }

        // 2. SMC equal-count member swap (Tp0O + Tp0d -> Tp0O + Tp0X)
        do {
            let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .auto)])
            let session = HelperSession(backend: smc, expectedToken: "tok", sleepProvider: { _ in })
            let writer = SimulatedFanWriterClient(session: session, token: "tok")
            let initial = ThermalSensorAggregator.evaluateSMCFallback(
                smcReadings: [
                    SMCTemperatureReading(key: "Tp0O", celsius: 50),
                    SMCTemperatureReading(key: "Tp0d", celsius: 54),
                ],
                chip: .m5ProMax
            )
            let sensorReader = StubSensorReader(sensors: initial)
            let model = NativeFansModel(
                fanReader: smc,
                sensorReader: sensorReader,
                competitorDetector: StubCompetitorDetector(status: .none),
                profileStore: ProfileStore(supportDirectory: tmpDir),
                writerClient: writer
            )
            await model.refreshOnce()
            model.setDraftMode(.fixed(rpm: 2600), forFanIndex: 0)
            await model.applyDraft()
            #expect(model.ownedFans == [0])

            // Equal-count swap: Tp0d replaced by Tp0X (still 2 P-cluster SMC keys!)
            sensorReader.sensors = ThermalSensorAggregator.evaluateSMCFallback(
                smcReadings: [
                    SMCTemperatureReading(key: "Tp0O", celsius: 50),
                    SMCTemperatureReading(key: "Tp0X", celsius: 52),
                ],
                chip: .m5ProMax
            )
            await model.refreshOnce()
            #expect(model.ownedFans.isEmpty)
            #expect(try smc.readFan(index: 0).mode == .auto)
        }
    }

    @Test("Quit respects its deadline when the helper stops responding")
    @MainActor
    func stalledClientQuitIsBounded() async throws {
        actor UncooperativeReleaseClient: FanWriterClient {
            var isSessionActive: Bool { true }
            func ensureSession() async throws {}
            func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] { [] }
            func setAuto(fanIndex: Int) async throws -> [FanReading] { [] }
            func releaseAll() async throws -> ReleaseOutcome {
                // Simulate a stalled socket/actor that does not cooperate with Task cancellation
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(450)) {
                        cont.resume()
                    }
                }
                return ReleaseOutcome(releasedFans: [], unverifiedFans: [0])
            }
            func heartbeat() async throws {}
            func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
                FanTestOutcome(fanIndex: fanIndex, beforeRPM: 1200, targetRPM: 2000, peakRPM: 2000, durationSeconds: 5, autoConfirmed: true, finalMode: .auto)
            }
            func disconnect() async {}
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-quit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let smc = SimulatedSMC(fans: [makeFan(index: 0, mode: .manual)])
        let writer = UncooperativeReleaseClient()
        let model = NativeFansModel(
            fanReader: smc,
            sensorReader: StubSensorReader(sensors: [makeCPUSensor(temp: 50)]),
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer
        )
        let start = ContinuousClock.now
        await model.handleWillTerminate(budget: .milliseconds(80))
        let elapsed = start.duration(to: ContinuousClock.now)
        #expect(elapsed >= .milliseconds(70))
        #expect(elapsed < .milliseconds(250))
    }

    @Test("runTestFan catch path clears testing state on ensureSession and connected test failures, preserves confirmed vs unconfirmed Auto, and allows retry")
    @MainActor
    func testFanCatchPathCleansUpAndAllowsRetry() async throws {
        actor ConfigurableTestFanWriter: FanWriterClient {
            var sessionActive: Bool = false
            var ensureError: Error?
            var testFanError: Error?
            var testFanSetsManualBeforeThrow: Bool = false
            var releaseOutcome: ReleaseOutcome = ReleaseOutcome(releasedFans: [0], unverifiedFans: [])
            var releaseError: Error?
            let smc: SimulatedSMC

            init(smc: SimulatedSMC) {
                self.smc = smc
            }

            private var pauseRefresh = false
            private var pauseStart = false
            private(set) var refreshWaiting = false
            private(set) var startWaiting = false
            func setPauses(refresh: Bool, start: Bool) {
                pauseRefresh = refresh
                pauseStart = start
            }
            var isSessionActive: Bool {
                get async {
                    refreshWaiting = pauseRefresh
                    while pauseRefresh { await Task.yield() }
                    refreshWaiting = false
                    return sessionActive
                }
            }

            func setScenario(
                ensureError: Error? = nil,
                testFanError: Error? = nil,
                testFanSetsManualBeforeThrow: Bool = false,
                releaseOutcome: ReleaseOutcome = ReleaseOutcome(releasedFans: [0], unverifiedFans: []),
                releaseError: Error? = nil
            ) {
                self.ensureError = ensureError
                self.testFanError = testFanError
                self.testFanSetsManualBeforeThrow = testFanSetsManualBeforeThrow
                self.releaseOutcome = releaseOutcome
                self.releaseError = releaseError
            }

            func ensureSession() async throws {
                startWaiting = pauseStart
                while pauseStart { await Task.yield() }
                startWaiting = false
                if let err = ensureError {
                    sessionActive = false
                    throw err
                }
                sessionActive = true
            }

            func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] { [] }
            func setAuto(fanIndex: Int) async throws -> [FanReading] { [] }

            func releaseAll() async throws -> ReleaseOutcome {
                if let err = releaseError { throw err }
                if releaseOutcome.allConfirmedAuto {
                    try? smc.setFanMode(index: 0, manual: false, spelling: .upperMd)
                }
                return releaseOutcome
            }

            func heartbeat() async throws {}

            func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
                if testFanSetsManualBeforeThrow {
                    try smc.setFanMode(index: fanIndex, manual: true, spelling: .upperMd)
                }
                if let err = testFanError { throw err }
                return FanTestOutcome(
                    fanIndex: fanIndex,
                    beforeRPM: 1200,
                    targetRPM: 2000,
                    peakRPM: 2050,
                    durationSeconds: durationSeconds,
                    autoConfirmed: true,
                    finalMode: .auto
                )
            }

            func disconnect() async {
                sessionActive = false
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-testfan-catch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let sensorReader = StubSensorReader(sensors: [makeCPUSensor(temp: 50)])
        let writer = ConfigurableTestFanWriter(smc: smc)
        let model = NativeFansModel(
            fanReader: smc,
            sensorReader: sensorReader,
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer,
            thermalStateProvider: { .nominal }
        )
        await model.refreshOnce()
        #expect(model.testFanDisabledReason == nil)

        // 1. ensureSession failure (startup timeout): testing state clears, zero manual writes,
        // fan remains confirmed Auto, error preserved, and retry is immediately unblocked.
        await writer.setScenario(
            ensureError: HelperError(.timeout, "Timed out waiting for session helper to accept connection.")
        )
        await model.runTestFan(fanIndex: 0)
        #expect(model.isTestingFan == false)
        #expect(model.testingFanIndex == nil)
        #expect(model.helperSessionActive == false)
        #expect(model.unconfirmedFans.isEmpty)
        #expect(model.appliedProfileName == "Auto (macOS)")
        #expect(model.lastTestError == "Timed out waiting for session helper to accept connection.")
        #expect(model.testFanDisabledReason == nil)
        #expect(smc.getWriteLog().isEmpty)

        // 2. Connected testFan failure where Auto restore is confirmed: testing state clears,
        // Auto stays confirmed, error preserved, and subsequent retry from Auto succeeds.
        await writer.setScenario(
            testFanError: HelperError(.disconnected, "Helper closed the session."),
            testFanSetsManualBeforeThrow: true,
            releaseOutcome: ReleaseOutcome(releasedFans: [0], unverifiedFans: [])
        )
        await model.runTestFan(fanIndex: 0)
        #expect(model.isTestingFan == false)
        #expect(model.testingFanIndex == nil)
        #expect(model.helperSessionActive == false)
        #expect(model.unconfirmedFans.isEmpty)
        #expect(model.appliedProfileName == "Auto (macOS)")
        #expect(model.lastTestError == "Helper closed the session.")
        #expect(model.testFanDisabledReason == nil)
        #expect(try smc.readFan(index: 0).mode == .auto)

        // Subsequent retry from Auto succeeds cleanly
        await writer.setScenario()
        await model.runTestFan(fanIndex: 0)
        #expect(model.isTestingFan == false)
        #expect(model.testingFanIndex == nil)
        #expect(model.lastTestError == nil)
        #expect(model.lastTestOutcome?.autoConfirmed == true)
        #expect(model.testFanDisabledReason == nil)

        // The first result is visible while its refresh awaits IPC. A new test
        // may begin now, so late cleanup must leave the newer session intact.
        await writer.setPauses(refresh: true, start: false)
        let first = Task { await model.runTestFan() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await writer.refreshWaiting), ContinuousClock.now < deadline { await Task.yield() }
        #expect(await writer.refreshWaiting)
        await writer.setPauses(refresh: true, start: true)
        let second = Task { await model.runTestFan() }
        while !(await writer.startWaiting), ContinuousClock.now < deadline { await Task.yield() }
        #expect(await writer.startWaiting)
        await writer.setPauses(refresh: false, start: true)
        await first.value
        #expect(model.isTestingFan)
        #expect(model.testingFanIndex == 0)
        await writer.setPauses(refresh: false, start: false)
        await second.value
        #expect(model.lastTestOutcome?.autoConfirmed == true && !model.isTestingFan)

        // 3. Connected testFan failure where Auto restore is NOT confirmed: testing state still
        // clears (never stuck on "Fan test is already running"), unconfirmed fan is preserved,
        // and Restore Auto remains accessible.
        await writer.setScenario(
            testFanError: HelperError(.disconnected, "Helper socket lost mid-test."),
            testFanSetsManualBeforeThrow: true,
            releaseError: HelperError(.disconnected, "Release failed.")
        )
        await model.runTestFan(fanIndex: 0)
        #expect(model.isTestingFan == false)
        #expect(model.testingFanIndex == nil)
        #expect(model.helperSessionActive == false)
        #expect(model.unconfirmedFans == [0])
        #expect(model.hasUnverifiedRestore == true)
        #expect(model.canRestoreAuto == true)
        #expect(model.lastTestError == "Helper socket lost mid-test.")
        #expect(model.testFanDisabledReason == "Switch to confirmed Auto (macOS) before running Test fan.")
    }

    @Test("False-success Test Fan outcome followed by delayed Manual after early Auto samples suppresses stale green state and recovers cleanly")
    @MainActor
    func falseSuccessThenDelayedManualAndRecovery() async throws {
        actor OutcomeWriter: FanWriterClient {
            var sessionActive = false
            var ensureCount = 0
            var writeCount = 0
            var outcomeToReturn: FanTestOutcome

            init(outcome: FanTestOutcome) {
                self.outcomeToReturn = outcome
            }

            var isSessionActive: Bool { sessionActive }
            nonisolated func interrupt() {}

            func ensureSession() async throws {
                ensureCount += 1
                sessionActive = true
            }

            func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] {
                writeCount += 1
                return []
            }

            func setAuto(fanIndex: Int) async throws -> [FanReading] {
                writeCount += 1
                return []
            }

            func releaseAll() async throws -> ReleaseOutcome {
                writeCount += 1
                return ReleaseOutcome(releasedFans: [], unverifiedFans: [])
            }

            func heartbeat() async throws {}

            func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
                outcomeToReturn
            }

            func disconnect() async {
                sessionActive = false
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-false-auto-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fanReader = StubFanReader(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let sensorReader = StubSensorReader(sensors: [makeCPUSensor(temp: 48)])
        // Real foreign-manual detection (same logic as LiveCompetitorDetector without AppKit)
        struct ForeignManualDetector: CompetitorDetecting {
            func detect(fans: [FanReading], ownedFanIndices: Set<Int>) -> CompetitorStatus {
                for fan in fans where fan.mode == .manual && !ownedFanIndices.contains(fan.index) {
                    return CompetitorStatus(
                        detected: true,
                        competitorName: nil,
                        reason: "Fan \(fan.index) is in Manual."
                    )
                }
                return .none
            }
        }

        let falseSuccessOutcome = FanTestOutcome(
            fanIndex: 0,
            beforeRPM: 1200,
            targetRPM: 2000,
            peakRPM: 1200,
            durationSeconds: 8,
            autoConfirmed: true,
            finalMode: .auto,
            errorMessage: "Fan 0 is in Auto mode; refusing target RPM write."
        )
        let writer = OutcomeWriter(outcome: falseSuccessOutcome)
        let model = NativeFansModel(
            fanReader: fanReader,
            sensorReader: sensorReader,
            competitorDetector: ForeignManualDetector(),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer,
            thermalStateProvider: { .nominal }
        )

        await model.refreshOnce()
        #expect(model.testFanDisabledReason == nil)

        // Run Test Fan: helper returns autoConfirmed=true WITH error and no RPM increase.
        // Post-test refreshOnce() is early Auto sample #1.
        await model.runTestFan(fanIndex: 0)
        #expect(model.isTestingFan == false)
        #expect(model.helperSessionActive == false)
        #expect(model.ownedFans.isEmpty)
        #expect(model.lastTestError == "Fan 0 is in Auto mode; refusing target RPM write.")
        #expect(model.isLastTestGreenSuccess == false)
        #expect(!model.notices.contains(where: { $0.title == "Fan test passed" }))

        // Early Auto sample #2
        await model.refreshOnce()
        #expect(model.isLastTestGreenSuccess == false)

        // Delayed Manual sample #3 with target unchanged
        let ensuresBeforeManual = await writer.ensureCount
        let writesBeforeManual = await writer.writeCount
        fanReader.fans = [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .manual)]
        await model.refreshOnce()

        #expect(model.isLastTestAutoConfirmed == false)
        #expect(model.isLastTestGreenSuccess == false)
        if case .contradictedManual = model.lastTestReleaseStatus {
            // expected
        } else {
            Issue.record("Expected contradictedManual release status, got \(String(describing: model.lastTestReleaseStatus))")
        }
        // Never assume ownership, write, or authorize on later foreign manual state
        #expect(model.ownedFans.isEmpty)
        #expect(model.hasForeignManualFan == true)
        #expect(model.helperSessionActive == false)
        #expect(await writer.ensureCount == ensuresBeforeManual)
        #expect(await writer.writeCount == writesBeforeManual)
        // Never spuriously claim another active controller process is known
        #expect(model.hasKnownCompetitorApp == false)
        #expect(model.testFanDisabledReason?.contains("another process") == false)
        #expect(model.applyDisabledReason?.contains("another process") == false)

        // External recovery back to Auto: controls must NOT stay stuck disabled,
        // and the previously contradicted test must NOT retroactively turn green.
        fanReader.fans = [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)]
        await model.refreshOnce()
        #expect(model.hasForeignManualFan == false)
        #expect(model.competitorStatus.detected == false)
        #expect(model.testFanDisabledReason == nil)
        #expect(model.canApplyDraft == true)
        #expect(model.isLastTestAutoConfirmed == false)
        #expect(model.isLastTestGreenSuccess == false)
    }

    @Test("Stale Test Fan success notice is suppressed on delayed Manual or missing/invalid read, and superseded when starting another profile")
    @MainActor
    func staleSuccessSuppressedAndSuperseded() async throws {
        actor CleanTestWriter: FanWriterClient {
            var sessionActive = false
            var outcome: FanTestOutcome
            var smc: SimulatedSMC

            init(smc: SimulatedSMC, outcome: FanTestOutcome) {
                self.smc = smc
                self.outcome = outcome
            }

            var isSessionActive: Bool { sessionActive }
            nonisolated func interrupt() {}
            func ensureSession() async throws { sessionActive = true }
            func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] {
                try smc.setFanMode(index: fanIndex, manual: true, spelling: .upperMd)
                try smc.setFanTargetRPM(index: fanIndex, rpm: rpm)
                return try smc.readFans()
            }
            func setAuto(fanIndex: Int) async throws -> [FanReading] {
                try smc.setFanMode(index: fanIndex, manual: false, spelling: .upperMd)
                return try smc.readFans()
            }
            func releaseAll() async throws -> ReleaseOutcome {
                try smc.setFanMode(index: 0, manual: false, spelling: .upperMd)
                return ReleaseOutcome(releasedFans: [0], unverifiedFans: [])
            }
            func heartbeat() async throws {}
            func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
                outcome
            }
            func disconnect() async { sessionActive = false }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-stale-success-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fanReader = StubFanReader(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let smc = SimulatedSMC(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let sensorReader = StubSensorReader(sensors: [makeCPUSensor(temp: 48)])
        let cleanOutcome = FanTestOutcome(
            fanIndex: 0,
            beforeRPM: 1200,
            targetRPM: 2000,
            peakRPM: 2050,
            durationSeconds: 8,
            autoConfirmed: true,
            finalMode: .auto
        )
        let writer = CleanTestWriter(smc: smc, outcome: cleanOutcome)
        let model = NativeFansModel(
            fanReader: fanReader,
            sensorReader: sensorReader,
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: writer,
            thermalStateProvider: { .nominal }
        )

        await model.refreshOnce()
        await model.runTestFan(fanIndex: 0)
        #expect(model.isLastTestAutoConfirmed == true)
        #expect(model.isLastTestGreenSuccess == true)
        #expect(model.notices.contains(where: { $0.title == "Fan test passed" }))

        // Missing/failed read suppresses stale green success and old success notice
        fanReader.errorToThrow = CocoaError(.fileReadUnknown)
        await model.refreshOnce()
        #expect(model.isLastTestAutoConfirmed == false)
        #expect(model.isLastTestGreenSuccess == false)
        #expect(!model.notices.contains(where: { $0.title == "Fan test passed" }))

        // Invalid fan reading also keeps Auto unverified
        fanReader.errorToThrow = nil
        fanReader.fans = [makeFan(index: 0, actual: 1200, min: 5000, max: 1000, target: 1199, mode: .auto)]
        await model.refreshOnce()
        #expect(model.isLastTestAutoConfirmed == false)
        #expect(model.isLastTestGreenSuccess == false)

        // Fresh matching valid Auto read restores confirmed Auto (was never contradicted by Manual)
        fanReader.fans = [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)]
        await model.refreshOnce()
        #expect(model.isLastTestAutoConfirmed == true)
        #expect(model.isLastTestGreenSuccess == true)

        // Starting another profile supersedes prior test release status
        model.setDraftMode(.fixed(rpm: 2400), forFanIndex: 0)
        await model.applyDraft()
        #expect(model.ownedFans == [0])
        #expect(model.lastTestReleaseStatus == .superseded)
        #expect(model.isLastTestAutoConfirmed == false)
        #expect(model.isLastTestGreenSuccess == false)
        #expect(!model.notices.contains(where: { $0.title == "Fan test passed" }))

        // Connected & owned -> Restore Auto (not recheck-only)
        #expect(model.canRestoreAuto == true)
        #expect(model.canCommandRestoreAuto == true)
        #expect(model.isRecheckAutoOnly == false)

        // Disconnected with unconfirmed fan -> Recheck-only (re-reads without writing or authorizing)
        await writer.disconnect()
        await model.refreshOnce()
        fanReader.fans = [makeFan(index: 0, actual: 2400, min: 1199, max: 7199, target: 2400, mode: .manual)]
        model.unconfirmedFans = [0]
        #expect(model.helperSessionActive == false)
        #expect(model.canRestoreAuto == true)
        #expect(model.canCommandRestoreAuto == false)
        #expect(model.isRecheckAutoOnly == true)
        await model.restoreAllToAuto()
        #expect(model.unconfirmedFans == [0])
        #expect(model.helperSessionActive == false)

        // Once hardware returns to Auto, recheck-only clears unconfirmed state cleanly
        fanReader.fans = [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)]
        await model.restoreAllToAuto()
        #expect(model.unconfirmedFans.isEmpty)
        #expect(model.canRestoreAuto == false)
        #expect(model.testFanDisabledReason == nil)

        // Clean pass followed by 1 Auto sample then delayed Manual suppresses "Fan test passed" notice
        await model.runTestFan(fanIndex: 0)
        #expect(model.isLastTestGreenSuccess == true)
        #expect(model.notices.contains(where: { $0.title == "Fan test passed" }))
        fanReader.fans = [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .manual)]
        await model.refreshOnce()
        #expect(model.isLastTestAutoConfirmed == false)
        #expect(model.isLastTestGreenSuccess == false)
        #expect(!model.notices.contains(where: { $0.title == "Fan test passed" }))
        #expect(model.ownedFans.isEmpty)
    }

    @Test("Test Fan with no RPM increase is honest and not reported as a green pass")
    @MainActor
    func testFanNoRPMIncreaseHonesty() async {
        actor FlatOutcomeWriter: FanWriterClient {
            var sessionActive = false
            var isSessionActive: Bool { sessionActive }
            nonisolated func interrupt() {}
            func ensureSession() async throws { sessionActive = true }
            func setManual(fanIndex: Int, rpm: Double) async throws -> [FanReading] { [] }
            func setAuto(fanIndex: Int) async throws -> [FanReading] { [] }
            func releaseAll() async throws -> ReleaseOutcome { ReleaseOutcome(releasedFans: [0], unverifiedFans: []) }
            func heartbeat() async throws {}
            func testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double) async throws -> FanTestOutcome {
                FanTestOutcome(
                    fanIndex: fanIndex,
                    beforeRPM: 1200,
                    targetRPM: 2000,
                    peakRPM: 1200,
                    durationSeconds: durationSeconds,
                    autoConfirmed: true,
                    finalMode: .auto
                )
            }
            func disconnect() async { sessionActive = false }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nf-no-rpm-rise-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fanReader = StubFanReader(fans: [makeFan(index: 0, actual: 1200, min: 1199, max: 7199, target: 1199, mode: .auto)])
        let sensorReader = StubSensorReader(sensors: [makeCPUSensor(temp: 48)])
        let model = NativeFansModel(
            fanReader: fanReader,
            sensorReader: sensorReader,
            competitorDetector: StubCompetitorDetector(status: .none),
            profileStore: ProfileStore(supportDirectory: tmpDir),
            writerClient: FlatOutcomeWriter(),
            thermalStateProvider: { .nominal }
        )

        await model.refreshOnce()
        await model.runTestFan(fanIndex: 0)
        #expect(model.isLastTestAutoConfirmed == true)
        #expect(model.isLastTestGreenSuccess == false)
        #expect(!model.notices.contains(where: { $0.title == "Fan test passed" }))
    }
}
