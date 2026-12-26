import Foundation
import SMCKit
import ThermalSensors
import HelperProtocol

/// Pinned CPU average baseline captured before/after admin authorization and enforced throughout
/// active fixed, sensor-curve, and Test Fan sessions.
public struct CPUControlBaseline: Sendable, Equatable {
    public let origin: SensorSource
    public let membersByGroupID: [String: Set<String>]

    public init(origin: SensorSource, membersByGroupID: [String: Set<String>]) {
        self.origin = origin
        self.membersByGroupID = membersByGroupID
    }

    public static func capture(from freshCPUAverages: [ThermalSensorReading]) -> CPUControlBaseline? {
        guard let first = freshCPUAverages.first else { return nil }
        let origin = first.computedOrigin ?? .iohid
        var members: [String: Set<String>] = [:]
        for avg in freshCPUAverages {
            let avgOrigin = avg.computedOrigin ?? .iohid
            guard avgOrigin == origin else { return nil }
            members[avg.id] = Set(avg.constituentIDs)
        }
        return CPUControlBaseline(origin: origin, membersByGroupID: members)
    }
}

public enum ControlAction: Sendable, Equatable {
    case setManual(fanIndex: Int, rpm: Double)
    case setAuto(fanIndex: Int, notice: SafetyNotice?)
    case releaseAll(notice: SafetyNotice)
}

/// Pure, deterministic control-loop evaluator.
/// Evaluates sensor curves with hysteresis & minimum RPM delta, plus stale-sensor guard,
/// CPU/thermal-state hot guard (for BOTH fixed RPM and sensor curves), missing/stale CPU
/// average guard under fixed control, vanished owned-fan guard, and mid-session competitor guard.
public struct FanControlEngine: Sendable {
    private var lastAppliedTarget: [Int: Double] = [:]
    private var lastEvaluatedTemp: [Int: Double] = [:]

    public init() {}

    public mutating func reset() {
        lastAppliedTarget.removeAll()
        lastEvaluatedTemp.removeAll()
    }

    public mutating func recordAppliedTarget(fanIndex: Int, rpm: Double?) {
        if let rpm {
            lastAppliedTarget[fanIndex] = rpm
        } else {
            lastAppliedTarget.removeValue(forKey: fanIndex)
            lastEvaluatedTemp.removeValue(forKey: fanIndex)
        }
    }

    public static func freshCPUAverages(
        in sensors: [ThermalSensorReading],
        now: Date,
        requiredOrigin: SensorSource? = nil,
        requiredIDs: Set<String> = [],
        baseline: CPUControlBaseline? = nil
    ) -> [ThermalSensorReading] {
        let effectiveOrigin = baseline?.origin ?? requiredOrigin
        let effectiveRequiredIDs = baseline.map { Set($0.membersByGroupID.keys) } ?? requiredIDs

        let fresh = sensors.filter { sensor in
            guard ThermalSensorAggregator.cpuAverageIDs.contains(sensor.id),
                  sensor.celsius.isFinite,
                  now.timeIntervalSince(sensor.timestamp) <= SafetyPolicyConstants.staleSensorTimeoutSeconds
            else {
                return false
            }
            if let effectiveOrigin {
                // Treat nil computedOrigin on legacy/synthetic computed fixtures as .iohid,
                // so a switch from .iohid to .smc mid-control is strictly rejected.
                let sensorOrigin = sensor.computedOrigin ?? .iohid
                return sensorOrigin == effectiveOrigin
            }
            return true
        }
        // Never let one cooler group silently stand in for another that disappeared.
        let freshByID = Dictionary(uniqueKeysWithValues: fresh.map { ($0.id, $0) })
        guard effectiveRequiredIDs.isSubset(of: freshByID.keys) else { return [] }

        // Verify exact constituent member identities for every pinned baseline group
        // so loss or equal-count replacement of any member blocks/reverts control.
        if let baseline {
            for (groupID, expectedMembers) in baseline.membersByGroupID {
                guard let reading = freshByID[groupID] else { return [] }
                let currentMembers = Set(reading.constituentIDs)
                if currentMembers != expectedMembers {
                    return []
                }
            }
        }
        return fresh
    }

    public mutating func evaluate(
        now: Date,
        fans: [FanReading],
        sensors: [ThermalSensorReading],
        appliedModes: [Int: FanControlMode],
        ownedFans: Set<Int>,
        competitor: CompetitorStatus,
        thermalState: ProcessInfo.ThermalState,
        requiredCPUOrigin: SensorSource? = nil,
        requiredCPUGroupIDs: Set<String> = [],
        cpuBaseline: CPUControlBaseline? = nil
    ) -> [ControlAction] {
        // Competing writer appears mid-session -> release all owned fans immediately.
        if competitor.detected {
            if !ownedFans.isEmpty {
                reset()
                let notice = SafetyNotice(
                    severity: .warning,
                    title: "Released control to macOS Auto",
                    detail: competitor.reason ?? "Another fan controller was detected.",
                    timestamp: now
                )
                return [.releaseAll(notice: notice)]
            }
            return []
        }

        // If any owned fan vanished from hardware readings (or read returned empty), relinquish immediately!
        let presentIndices = Set(fans.map(\.index))
        let vanished = ownedFans.subtracting(presentIndices)
        if !vanished.isEmpty {
            reset()
            let notice = SafetyNotice(
                severity: .warning,
                title: "Fan telemetry unavailable",
                detail: "Owned fan(s) \(vanished.sorted().map(String.init).joined(separator: ", ")) disappeared from readings; releasing to macOS Auto.",
                timestamp: now
            )
            return [.releaseAll(notice: notice)]
        }

        let sensorByID = Dictionary(uniqueKeysWithValues: sensors.map { ($0.id, $0) })

        // Compute fresh finite CPU group averages for hot guard (enforcing consistent origin & constituents mid-control)
        let freshCPUAvgs = Self.freshCPUAverages(
            in: sensors,
            now: now,
            requiredOrigin: requiredCPUOrigin,
            requiredIDs: requiredCPUGroupIDs,
            baseline: cpuBaseline
        )
        let hasFreshCPUAverage = !freshCPUAvgs.isEmpty
        let hottestCPUAvg = freshCPUAvgs.map(\.celsius).max()
        let isThermalStateCritical = (thermalState == .serious || thermalState == .critical)
        let isHot = (hottestCPUAvg ?? 0) >= SafetyPolicyConstants.hotGuardCPUThreshold || isThermalStateCritical

        var actions: [ControlAction] = []

        for fan in fans {
            let mode = appliedModes[fan.index] ?? .auto
            guard fan.isControllable else {
                if ownedFans.contains(fan.index) {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: fan.mode == .systemReserved ? "System-reserved fan mode" : "Invalid fan telemetry",
                            detail: fan.controlUnsupportedReason ?? "\(fan.name) is no longer controllable; reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                }
                continue
            }

            switch mode {
            case .auto:
                if ownedFans.contains(fan.index) {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    actions.append(.setAuto(fanIndex: fan.index, notice: nil))
                }

            case .fixed(let requestedRPM):
                let clamped = FanCurveMath.clampRPM(requestedRPM, minRPM: fan.minRPM, maxRPM: fan.maxRPM)

                // Missing or stale CPU average under fixed control -> relinquish to Auto!
                if !hasFreshCPUAverage {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: "CPU thermal telemetry unavailable",
                            detail: "CPU core average sensors are missing or stale while \(fan.name) is in fixed mode. Reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                    continue
                }

                // Hot guard applies to fixed RPM regardless of target
                if isHot {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    let reason = isThermalStateCritical
                        ? "System thermal state is \(thermalState == .critical ? "critical" : "serious")"
                        : String(format: "CPU average reached %.1f °C", hottestCPUAvg ?? 0)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: "Thermal guard activated",
                            detail: "\(reason) while \(fan.name) was in fixed mode. Reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                    continue
                }

                let prev = lastAppliedTarget[fan.index]
                if !ownedFans.contains(fan.index) || prev == nil || abs((prev ?? 0) - clamped) >= 1.0 {
                    lastAppliedTarget[fan.index] = clamped
                    actions.append(.setManual(fanIndex: fan.index, rpm: clamped))
                }

            case .sensor(let sensorId, let startTemp, let fullTemp):
                // Fresh finite CPU group average is required for all manual curves, even non-CPU sensors.
                if !hasFreshCPUAverage {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: "CPU thermal telemetry unavailable",
                            detail: "CPU core average sensors are missing or stale while \(fan.name) is on a sensor curve. Reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                    continue
                }

                guard let reading = sensorByID[sensorId] else {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: "Sensor unavailable",
                            detail: "Sensor '\(sensorId)' is missing. \(fan.name) reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                    continue
                }

                let age = now.timeIntervalSince(reading.timestamp)
                if age > SafetyPolicyConstants.staleSensorTimeoutSeconds || !reading.celsius.isFinite {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: "Stale sensor reading",
                            detail: "\(reading.name) has not updated for \(Int(max(0, min(age, 9999)))) s. \(fan.name) reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                    continue
                }

                let effectiveTemp: Double
                if let prevTemp = lastEvaluatedTemp[fan.index] {
                    if abs(reading.celsius - prevTemp) >= SafetyPolicyConstants.hysteresisCelsius {
                        effectiveTemp = reading.celsius
                        lastEvaluatedTemp[fan.index] = reading.celsius
                    } else {
                        effectiveTemp = prevTemp
                    }
                } else {
                    effectiveTemp = reading.celsius
                    lastEvaluatedTemp[fan.index] = reading.celsius
                }

                let desiredRPM = FanCurveMath.targetRPM(
                    temperature: effectiveTemp,
                    startTemp: startTemp,
                    fullTemp: fullTemp,
                    minRPM: fan.minRPM,
                    maxRPM: fan.maxRPM
                )

                if isHot {
                    recordAppliedTarget(fanIndex: fan.index, rpm: nil)
                    let reason = isThermalStateCritical
                        ? "System thermal state is \(thermalState == .critical ? "critical" : "serious")"
                        : String(format: "CPU average reached %.1f °C", hottestCPUAvg ?? 0)
                    actions.append(.setAuto(
                        fanIndex: fan.index,
                        notice: SafetyNotice(
                            severity: .warning,
                            title: "Thermal guard activated",
                            detail: "\(reason) while \(fan.name) was on a sensor curve. Reverted to macOS Auto.",
                            timestamp: now
                        )
                    ))
                    continue
                }

                if let last = lastAppliedTarget[fan.index], ownedFans.contains(fan.index) {
                    if abs(desiredRPM - last) >= SafetyPolicyConstants.minTargetRPMDelta {
                        lastAppliedTarget[fan.index] = desiredRPM
                        actions.append(.setManual(fanIndex: fan.index, rpm: desiredRPM))
                    }
                } else {
                    lastAppliedTarget[fan.index] = desiredRPM
                    actions.append(.setManual(fanIndex: fan.index, rpm: desiredRPM))
                }
            }
        }

        return actions
    }
}
