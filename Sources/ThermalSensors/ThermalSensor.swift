import Foundation

public enum SensorGroup: String, Codable, Sendable, CaseIterable, Comparable {
    case cpu = "CPU"
    case gpu = "GPU"
    case soc = "SoC"
    case power = "Power"
    case battery = "Battery"
    case storage = "Storage"
    case other = "Other"

    public var sortOrder: Int {
        switch self {
        case .cpu: 0
        case .gpu: 1
        case .soc: 2
        case .power: 3
        case .battery: 4
        case .storage: 5
        case .other: 6
        }
    }

    public static func < (lhs: SensorGroup, rhs: SensorGroup) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }
}

public enum SensorSource: String, Codable, Sendable, Equatable {
    case iohid
    case smc
    case computed
}

public struct ThermalSensorReading: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let rawName: String
    public let celsius: Double
    public let group: SensorGroup
    public let source: SensorSource
    public let computedOrigin: SensorSource?
    public let isComputed: Bool
    /// Sorted, case-sensitive, source-prefixed constituent identities (e.g. `iohid:pACC MTR Temp Sensor2` or `smc:Tp0d`)
    /// for computed averages so loss or equal-count replacement of any baseline member is detected.
    public let constituentIDs: [String]
    public let timestamp: Date

    public init(
        id: String,
        name: String,
        rawName: String,
        celsius: Double,
        group: SensorGroup,
        source: SensorSource,
        computedOrigin: SensorSource? = nil,
        isComputed: Bool = false,
        constituentIDs: [String] = [],
        timestamp: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rawName = rawName
        self.celsius = celsius
        self.group = group
        self.source = source
        self.computedOrigin = computedOrigin
        self.isComputed = isComputed
        self.constituentIDs = constituentIDs
        self.timestamp = timestamp
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, rawName, celsius, group, source, computedOrigin, isComputed, constituentIDs, timestamp
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        rawName = try c.decode(String.self, forKey: .rawName)
        celsius = try c.decode(Double.self, forKey: .celsius)
        group = try c.decode(SensorGroup.self, forKey: .group)
        source = try c.decode(SensorSource.self, forKey: .source)
        computedOrigin = try c.decodeIfPresent(SensorSource.self, forKey: .computedOrigin)
        isComputed = try c.decode(Bool.self, forKey: .isComputed)
        constituentIDs = try c.decodeIfPresent([String].self, forKey: .constituentIDs) ?? []
        timestamp = try c.decode(Date.self, forKey: .timestamp)
    }
}

public struct RawHIDTemperature: Sendable, Equatable {
    public let productName: String
    public let celsius: Double

    public init(productName: String, celsius: Double) {
        self.productName = productName
        self.celsius = celsius
    }
}

public protocol SensorReadingProvider: Sendable {
    func readSensors() throws -> [ThermalSensorReading]
}
