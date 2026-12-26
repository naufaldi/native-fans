import Foundation
import SMCKit

public enum HelperProtocolConstants {
    public static let protocolVersion: Int = 1
    public static let maxWritesPerSecondPerFan: Int = 5
    public static let defaultLeaseTimeoutSeconds: Double = 15.0
    public static let minTestDeltaRPM: Double = 300.0
    public static let maxTestDeltaRPM: Double = 1500.0
    public static let defaultTestDeltaRPM: Double = 800.0
    public static let minTestDurationSeconds: Double = 5.0
    public static let maxTestDurationSeconds: Double = 10.0
    public static let defaultTestDurationSeconds: Double = 8.0
    public static let minTestHeadroomRPM: Double = 300.0
    public static let helperBundleRelativePath = "Contents/Library/LaunchServices/NativeFansHelper"
    public static let helperSHA256InfoPlistKey = "NativeFansHelperSHA256"
}

public enum HelperErrorCode: String, Codable, Sendable, Equatable {
    case wrongProtocolVersion
    case unauthorized
    case busy
    case invalidFanIndex
    case invalidRPM
    case invalidTestParameters
    case foreignManualMode
    case insufficientHeadroom
    case testInProgress
    case rateLimited
    case hardwareReadFailed
    case hardwareWriteFailed
    case unsupportedHardware
    case rollbackFailed
    case restoreUnverified
    case helperNotRunning
    case timeout
    case cancelledByUser
    case integrityCheckFailed
    case disconnected
}

public struct HelperError: Error, LocalizedError, Codable, Sendable, Equatable {
    public let code: HelperErrorCode
    public let message: String

    public init(_ code: HelperErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct FanTestOutcome: Codable, Sendable, Equatable {
    public let fanIndex: Int
    public let beforeRPM: Double
    public let targetRPM: Double
    public let peakRPM: Double
    public let durationSeconds: Double
    public let autoConfirmed: Bool
    public let finalMode: FanHardwareMode
    public let errorMessage: String?

    public init(
        fanIndex: Int,
        beforeRPM: Double,
        targetRPM: Double,
        peakRPM: Double,
        durationSeconds: Double,
        autoConfirmed: Bool,
        finalMode: FanHardwareMode,
        errorMessage: String? = nil
    ) {
        self.fanIndex = fanIndex
        self.beforeRPM = beforeRPM
        self.targetRPM = targetRPM
        self.peakRPM = peakRPM
        self.durationSeconds = durationSeconds
        self.autoConfirmed = autoConfirmed
        self.finalMode = finalMode
        self.errorMessage = errorMessage
    }
}

public struct ReleaseOutcome: Codable, Sendable, Equatable {
    public let releasedFans: [Int]
    public let unverifiedFans: [Int]

    public var allConfirmedAuto: Bool { unverifiedFans.isEmpty }

    public init(releasedFans: [Int], unverifiedFans: [Int]) {
        self.releasedFans = releasedFans
        self.unverifiedFans = unverifiedFans
    }
}

public enum HelperRequest: Codable, Sendable, Equatable {
    case hello(protocolVersion: Int, token: String)
    case readFans
    case setManual(fanIndex: Int, rpm: Double)
    case setAuto(fanIndex: Int)
    case releaseAll
    case heartbeat
    case testFan(fanIndex: Int, deltaRPM: Double, durationSeconds: Double)
}

public enum HelperResponse: Codable, Sendable, Equatable {
    case ok(fans: [FanReading]?, message: String?)
    case releaseResult(ReleaseOutcome)
    case testFanResult(FanTestOutcome)
    case error(HelperError)
}

public enum HelperValidator {
    public static func validateProtocolVersion(_ version: Int) -> HelperError? {
        guard version == HelperProtocolConstants.protocolVersion else {
            return HelperError(.wrongProtocolVersion, "Protocol version \(version) does not match expected \(HelperProtocolConstants.protocolVersion).")
        }
        return nil
    }

    public static func validateFanIndex(_ index: Int, fanCount: Int) -> HelperError? {
        guard fanCount > 0, index >= 0, index < fanCount else {
            return HelperError(.invalidFanIndex, "Fan index \(index) is out of bounds (available: \(fanCount)).")
        }
        return nil
    }

    public static func validateRPM(_ rpm: Double, minRPM: Double, maxRPM: Double) -> Result<Double, HelperError> {
        guard rpm.isFinite else {
            return .failure(HelperError(.invalidRPM, "RPM must be a finite number."))
        }
        guard rpm >= 0 else {
            return .failure(HelperError(.invalidRPM, "RPM cannot be negative."))
        }
        guard minRPM.isFinite, maxRPM.isFinite, maxRPM > minRPM else {
            return .failure(HelperError(.hardwareReadFailed, "Invalid fan hardware bounds (\(minRPM)..\(maxRPM))."))
        }
        // Reject wildly out-of-range values rather than silently accepting hostile inputs;
        // small rounding overshoot within 1% is clamped cleanly.
        let lowerBound = max(0, minRPM * 0.95)
        let upperBound = maxRPM * 1.05
        guard rpm >= lowerBound, rpm <= upperBound else {
            return .failure(HelperError(.invalidRPM, "RPM \(FanReading.safeRPMText(rpm)) is outside valid hardware bounds (\(FanReading.safeRPMText(minRPM))..\(FanReading.safeRPMText(maxRPM)))."))
        }
        let clamped = min(max(rpm, minRPM), maxRPM)
        return .success(clamped)
    }

    public static func validateTestParameters(deltaRPM: Double, durationSeconds: Double) -> HelperError? {
        guard deltaRPM.isFinite,
              deltaRPM >= HelperProtocolConstants.minTestDeltaRPM,
              deltaRPM <= HelperProtocolConstants.maxTestDeltaRPM
        else {
            return HelperError(
                .invalidTestParameters,
                "Test delta RPM must be between \(Int(HelperProtocolConstants.minTestDeltaRPM)) and \(Int(HelperProtocolConstants.maxTestDeltaRPM))."
            )
        }
        guard durationSeconds.isFinite,
              durationSeconds >= HelperProtocolConstants.minTestDurationSeconds,
              durationSeconds <= HelperProtocolConstants.maxTestDurationSeconds
        else {
            return HelperError(
                .invalidTestParameters,
                "Test duration must be between \(Int(HelperProtocolConstants.minTestDurationSeconds)) and \(Int(HelperProtocolConstants.maxTestDurationSeconds)) seconds."
            )
        }
        return nil
    }
}
