import Foundation
import AppKit
import SMCKit

public struct CompetitorStatus: Sendable, Equatable {
    public let detected: Bool
    public let competitorName: String?
    public let reason: String?

    public static let none = CompetitorStatus(detected: false, competitorName: nil, reason: nil)

    public init(detected: Bool, competitorName: String?, reason: String?) {
        self.detected = detected
        self.competitorName = competitorName
        self.reason = reason
    }
}

public protocol CompetitorDetecting: Sendable {
    func detect(fans: [FanReading], ownedFanIndices: Set<Int>) -> CompetitorStatus
}

/// Detects running Macs Fan Control app (by bundle ID, read-only) or any foreign manual fan mode.
/// A dormant helper process alone is not proof of ownership.
public final class LiveCompetitorDetector: CompetitorDetecting, Sendable {
    public static let macsFanControlBundleID = "com.crystalidea.macsfancontrol"

    public init() {}

    public func detect(fans: [FanReading], ownedFanIndices: Set<Int>) -> CompetitorStatus {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.macsFanControlBundleID)
        if !running.isEmpty {
            return CompetitorStatus(
                detected: true,
                competitorName: "Macs Fan Control",
                reason: "Macs Fan Control is running – Native Fans is read-only"
            )
        }

        // Also detect foreign manual mode on any fan we do not own
        for fan in fans {
            if fan.mode == .manual && !ownedFanIndices.contains(fan.index) {
                return CompetitorStatus(
                    detected: true,
                    competitorName: nil,
                    reason: "Fan \(fan.index) is in Manual. Native Fans has no active control session for this fan."
                )
            }
        }

        return .none
    }
}
