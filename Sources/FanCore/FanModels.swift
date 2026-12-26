import Foundation
import SMCKit
import ThermalSensors

public enum SafetyPolicyConstants {
    public static let minCurveTemp: Double = 20.0
    public static let maxCurveTemp: Double = 105.0
    public static let hotGuardCPUThreshold: Double = 95.0
    public static let staleSensorTimeoutSeconds: TimeInterval = 10.0
    public static let hysteresisCelsius: Double = 2.0
    public static let minTargetRPMDelta: Double = 50.0
    public static let visibleRefreshSeconds: TimeInterval = 2.0
    public static let backgroundRefreshSeconds: TimeInterval = 5.0
    public static let maxProfileNameLength: Int = 40
    public static let currentProfileSchemaVersion: Int = 1
}

public enum FanControlMode: Codable, Sendable, Equatable, Hashable {
    case auto
    case fixed(rpm: Double)
    case sensor(sensorId: String, startTemp: Double, fullTemp: Double)

    public var kind: FanControlKind {
        switch self {
        case .auto: .auto
        case .fixed: .fixed
        case .sensor: .sensor
        }
    }

    public var shortDescription: String {
        switch self {
        case .auto:
            return "Auto (macOS)"
        case .fixed(let rpm):
            return "Fixed \(FanReading.safeRPMText(rpm)) RPM"
        case .sensor(_, let start, let full):
            return "Sensor \(FanReading.safeTempIntText(start))–\(FanReading.safeTempIntText(full)) °C"
        }
    }
}

public enum FanControlKind: String, CaseIterable, Sendable, Identifiable {
    case auto = "Auto"
    case fixed = "Fixed RPM"
    case sensor = "Sensor Curve"

    public var id: String { rawValue }
}

public enum FanCurveMath {
    /// Computes linear target RPM from temperature, clamped to [minRPM, maxRPM].
    public static func targetRPM(
        temperature: Double,
        startTemp: Double,
        fullTemp: Double,
        minRPM: Double,
        maxRPM: Double
    ) -> Double {
        guard temperature.isFinite,
              startTemp.isFinite,
              fullTemp.isFinite,
              minRPM.isFinite,
              maxRPM.isFinite,
              fullTemp > startTemp,
              maxRPM >= minRPM
        else {
            return minRPM.isFinite ? minRPM : 0
        }
        if temperature <= startTemp { return minRPM }
        if temperature >= fullTemp { return maxRPM }
        let ratio = (temperature - startTemp) / (fullTemp - startTemp)
        let raw = minRPM + ratio * (maxRPM - minRPM)
        return min(max(raw, minRPM), maxRPM)
    }

    public static func clampRPM(_ rpm: Double, minRPM: Double, maxRPM: Double) -> Double {
        guard rpm.isFinite, minRPM.isFinite, maxRPM.isFinite, maxRPM >= minRPM else {
            return minRPM.isFinite ? minRPM : 0
        }
        return min(max(rpm, minRPM), maxRPM)
    }
}

public struct FanProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public let isBuiltIn: Bool
    /// Map of fan index ("0", "1", ...) -> FanControlMode
    public var fanModes: [String: FanControlMode]

    public init(
        id: String = UUID().uuidString,
        name: String,
        isBuiltIn: Bool = false,
        fanModes: [String: FanControlMode] = [:]
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.fanModes = fanModes
    }

    public func mode(forFanIndex index: Int) -> FanControlMode {
        fanModes[String(index)] ?? .auto
    }

    public mutating func setMode(_ mode: FanControlMode, forFanIndex index: Int) {
        fanModes[String(index)] = mode
    }

    public static let builtInAutoID = "builtin.auto"

    public static let builtInAuto = FanProfile(
        id: builtInAutoID,
        name: "Auto (macOS)",
        isBuiltIn: true,
        fanModes: [:]
    )
}

public struct ProfilesDocument: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public var selectedProfileID: String
    public var profiles: [FanProfile]

    public init(
        schemaVersion: Int = SafetyPolicyConstants.currentProfileSchemaVersion,
        selectedProfileID: String = FanProfile.builtInAutoID,
        profiles: [FanProfile] = [.builtInAuto]
    ) {
        self.schemaVersion = schemaVersion
        self.selectedProfileID = selectedProfileID
        self.profiles = profiles
    }
}

public struct DraftValidationIssue: Sendable, Equatable, Identifiable {
    public let fanIndex: Int
    public let message: String

    public var id: String { "\(fanIndex):\(message)" }

    public init(fanIndex: Int, message: String) {
        self.fanIndex = fanIndex
        self.message = message
    }
}

public struct ControlDraft: Sendable, Equatable {
    public var draftModes: [Int: FanControlMode]
    public var appliedModes: [Int: FanControlMode]

    public init(
        draftModes: [Int: FanControlMode] = [:],
        appliedModes: [Int: FanControlMode] = [:]
    ) {
        self.draftModes = draftModes
        self.appliedModes = appliedModes
    }

    public func draftMode(for index: Int) -> FanControlMode {
        draftModes[index] ?? .auto
    }

    public func appliedMode(for index: Int) -> FanControlMode {
        appliedModes[index] ?? .auto
    }

    public var isDirty: Bool {
        let allKeys = Set(draftModes.keys).union(appliedModes.keys)
        for key in allKeys {
            if draftMode(for: key) != appliedMode(for: key) {
                return true
            }
        }
        return false
    }

    public mutating func revert() {
        draftModes = appliedModes
    }

    public func validate(
        fans: [FanReading],
        sensors: [ThermalSensorReading]
    ) -> [DraftValidationIssue] {
        var issues: [DraftValidationIssue] = []
        let sensorIDs = Set(sensors.map(\.id))

        for fan in fans {
            let mode = draftMode(for: fan.index)
            switch mode {
            case .auto:
                break
            case .fixed(let rpm):
                if !fan.isValid {
                    issues.append(DraftValidationIssue(fanIndex: fan.index, message: fan.controlUnsupportedReason ?? "Fan \(fan.index) readings are currently unavailable or invalid."))
                } else if !fan.isControllable {
                    issues.append(DraftValidationIssue(fanIndex: fan.index, message: fan.controlUnsupportedReason ?? "Fan \(fan.index) is monitoring-only on this Mac."))
                } else if !rpm.isFinite {
                    issues.append(DraftValidationIssue(fanIndex: fan.index, message: "Fixed RPM must be a valid number."))
                } else if rpm < fan.minRPM || rpm > fan.maxRPM {
                    issues.append(DraftValidationIssue(
                        fanIndex: fan.index,
                        message: "Fixed RPM (\(FanReading.safeRPMText(rpm))) must be between \(FanReading.safeRPMText(fan.minRPM)) and \(FanReading.safeRPMText(fan.maxRPM)) RPM."
                    ))
                }
            case .sensor(let sensorId, let startTemp, let fullTemp):
                if !fan.isValid {
                    issues.append(DraftValidationIssue(fanIndex: fan.index, message: fan.controlUnsupportedReason ?? "Fan \(fan.index) readings are currently unavailable or invalid."))
                } else if !fan.isControllable {
                    issues.append(DraftValidationIssue(fanIndex: fan.index, message: fan.controlUnsupportedReason ?? "Fan \(fan.index) is monitoring-only on this Mac."))
                }
                if !sensorIDs.contains(sensorId) {
                    issues.append(DraftValidationIssue(
                        fanIndex: fan.index,
                        message: "Selected sensor '\(sensorId)' is unavailable on this Mac."
                    ))
                }
                if !startTemp.isFinite || !fullTemp.isFinite {
                    issues.append(DraftValidationIssue(fanIndex: fan.index, message: "Curve temperatures must be valid numbers."))
                } else {
                    if startTemp < SafetyPolicyConstants.minCurveTemp || startTemp > SafetyPolicyConstants.maxCurveTemp {
                        issues.append(DraftValidationIssue(
                            fanIndex: fan.index,
                            message: "Start temperature must be between \(Int(SafetyPolicyConstants.minCurveTemp)) and \(Int(SafetyPolicyConstants.maxCurveTemp)) °C."
                        ))
                    }
                    if fullTemp < SafetyPolicyConstants.minCurveTemp || fullTemp > SafetyPolicyConstants.maxCurveTemp {
                        issues.append(DraftValidationIssue(
                            fanIndex: fan.index,
                            message: "Max temperature must be between \(Int(SafetyPolicyConstants.minCurveTemp)) and \(Int(SafetyPolicyConstants.maxCurveTemp)) °C."
                        ))
                    }
                    if startTemp >= fullTemp {
                        issues.append(DraftValidationIssue(
                            fanIndex: fan.index,
                            message: "Start temperature (\(FanReading.safeTempIntText(startTemp)) °C) must be lower than max temperature (\(FanReading.safeTempIntText(fullTemp)) °C)."
                        ))
                    }
                }
            }
        }
        return issues
    }
}

public enum NoticeSeverity: String, Sendable, Equatable {
    case info
    case warning
    case error
}

public struct SafetyNotice: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let severity: NoticeSeverity
    public let title: String
    public let detail: String
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        severity: NoticeSeverity,
        title: String,
        detail: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.timestamp = timestamp
    }
}

public struct ProfilePortabilityEntry: Sendable, Equatable {
    public let fanIndex: Int
    public let mode: FanControlMode
    public let isAvailable: Bool
    public let unavailableReason: String?

    public init(fanIndex: Int, mode: FanControlMode, isAvailable: Bool, unavailableReason: String? = nil) {
        self.fanIndex = fanIndex
        self.mode = mode
        self.isAvailable = isAvailable
        self.unavailableReason = unavailableReason
    }
}

public enum ProfilePortability {
    /// Resolves a profile against the current host's fans and sensors.
    /// Entries referencing missing fans or missing sensors are marked unavailable and fall back to Auto on apply.
    public static func evaluate(
        profile: FanProfile,
        fans: [FanReading],
        sensors: [ThermalSensorReading]
    ) -> [ProfilePortabilityEntry] {
        let fansByIndex = Dictionary(uniqueKeysWithValues: fans.map { ($0.index, $0) })
        let validSensorIDs = Set(sensors.map(\.id))
        var entries: [ProfilePortabilityEntry] = []

        for (key, mode) in profile.fanModes.sorted(by: { $0.key < $1.key }) {
            guard let fanIndex = Int(key) else { continue }
            guard let fan = fansByIndex[fanIndex] else {
                entries.append(ProfilePortabilityEntry(
                    fanIndex: fanIndex,
                    mode: mode,
                    isAvailable: false,
                    unavailableReason: "Fan \(fanIndex) is unavailable on this Mac"
                ))
                continue
            }
            if mode != .auto && !fan.isControllable {
                entries.append(ProfilePortabilityEntry(
                    fanIndex: fanIndex,
                    mode: mode,
                    isAvailable: false,
                    unavailableReason: fan.controlUnsupportedReason ?? "Fan \(fanIndex) is monitoring-only on this Mac"
                ))
                continue
            }
            if case .sensor(let sensorId, _, _) = mode, !validSensorIDs.contains(sensorId) {
                entries.append(ProfilePortabilityEntry(
                    fanIndex: fanIndex,
                    mode: mode,
                    isAvailable: false,
                    unavailableReason: "Sensor '\(sensorId)' is unavailable here"
                ))
                continue
            }
            entries.append(ProfilePortabilityEntry(fanIndex: fanIndex, mode: mode, isAvailable: true))
        }
        return entries
    }

    /// Returns effective per-fan modes for this host (unavailable or monitoring-only entries become `.auto`).
    public static func effectiveModes(
        profile: FanProfile,
        fans: [FanReading],
        sensors: [ThermalSensorReading]
    ) -> [Int: FanControlMode] {
        let validSensorIDs = Set(sensors.map(\.id))
        var result: [Int: FanControlMode] = [:]
        for fan in fans {
            guard fan.isControllable else {
                result[fan.index] = .auto
                continue
            }
            let raw = profile.mode(forFanIndex: fan.index)
            switch raw {
            case .auto:
                result[fan.index] = .auto
            case .fixed(let rpm):
                result[fan.index] = .fixed(rpm: FanCurveMath.clampRPM(rpm, minRPM: fan.minRPM, maxRPM: fan.maxRPM))
            case .sensor(let sensorId, let start, let full):
                if validSensorIDs.contains(sensorId), start < full {
                    result[fan.index] = .sensor(sensorId: sensorId, startTemp: start, fullTemp: full)
                } else {
                    result[fan.index] = .auto
                }
            }
        }
        return result
    }
}
