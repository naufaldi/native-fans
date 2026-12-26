import Foundation

public struct ProfileLoadResult: Sendable, Equatable {
    public let document: ProfilesDocument
    public let corruptBackupURL: URL?
    public let notice: String?

    public init(document: ProfilesDocument, corruptBackupURL: URL? = nil, notice: String? = nil) {
        self.document = document
        self.corruptBackupURL = corruptBackupURL
        self.notice = notice
    }
}

public enum ProfileStoreError: Error, LocalizedError, Sendable, Equatable {
    case invalidName(String)
    case builtInImmutable
    case notFound(String)
    case duplicateName(String)
    case unsupportedSchema(Int)
    case malformedProfile(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let msg): return msg
        case .builtInImmutable: return "The built-in Auto (macOS) profile cannot be modified or deleted."
        case .notFound(let id): return "Profile '\(id)' was not found."
        case .duplicateName(let name): return "A profile named '\(name)' already exists."
        case .unsupportedSchema(let v): return "Unsupported profiles schema version \(v)."
        case .malformedProfile(let reason): return "Malformed profile data: \(reason)"
        }
    }
}

public final class ProfileStore: @unchecked Sendable {
    public static let maxPlausibleRPM: Double = 20_000.0
    public static let maxFanIndex: Int = 15

    public let supportDirectory: URL
    public var fileURL: URL { supportDirectory.appendingPathComponent("profiles.json") }

    public init(supportDirectory: URL? = nil) {
        if let dir = supportDirectory {
            self.supportDirectory = dir
        } else if let envDir = ProcessInfo.processInfo.environment["NATIVEFANS_SUPPORT_DIR"], !envDir.isEmpty {
            self.supportDirectory = URL(fileURLWithPath: envDir, isDirectory: true)
                .appendingPathComponent("NativeFans", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.supportDirectory = appSupport.appendingPathComponent("NativeFans", isDirectory: true)
        }
    }

    public func load() -> ProfileLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            return ProfileLoadResult(document: ProfilesDocument())
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let validated = try decodeAndValidate(data)
            return ProfileLoadResult(document: validated)
        } catch {
            let backup = backupCorruptFile(reason: "corrupt")
            return ProfileLoadResult(
                document: ProfilesDocument(),
                corruptBackupURL: backup,
                notice: "Saved profiles file was invalid (\(error.localizedDescription)) and was moved aside. Started with built-in Auto (macOS)."
            )
        }
    }

    public func save(_ document: ProfilesDocument) throws {
        let validated = try validateDocument(document)
        let fm = FileManager.default
        try fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(validated)
        try data.write(to: fileURL, options: .atomic)
    }

    public func exportJSON(_ document: ProfilesDocument) throws -> Data {
        let validated = try validateDocument(document)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(validated)
    }

    public func importJSON(_ data: Data) throws -> ProfilesDocument {
        try decodeAndValidate(data)
    }

    public static let reservedAutoNames: Set<String> = [
        FanProfile.builtInAuto.name.lowercased(),
        "auto",
    ]

    public static func validateProfileName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProfileStoreError.invalidName("Profile name cannot be empty.")
        }
        guard trimmed.count <= SafetyPolicyConstants.maxProfileNameLength else {
            throw ProfileStoreError.invalidName("Profile name must be \(SafetyPolicyConstants.maxProfileNameLength) characters or fewer.")
        }
        guard !reservedAutoNames.contains(trimmed.lowercased()) else {
            throw ProfileStoreError.duplicateName(trimmed)
        }
        return trimmed
    }

    // MARK: - Strict Boundary Validation

    private func decodeAndValidate(_ data: Data) throws -> ProfilesDocument {
        let decoder = JSONDecoder()
        let doc = try decoder.decode(ProfilesDocument.self, from: data)
        return try validateDocument(doc)
    }

    private func validateDocument(_ doc: ProfilesDocument) throws -> ProfilesDocument {
        guard doc.schemaVersion == SafetyPolicyConstants.currentProfileSchemaVersion else {
            throw ProfileStoreError.unsupportedSchema(doc.schemaVersion)
        }

        var seenIDs: Set<String> = []
        var seenNamesLower: Set<String> = Self.reservedAutoNames
        var cleanProfiles: [FanProfile] = []

        for profile in doc.profiles {
            guard !profile.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProfileStoreError.malformedProfile("Profile ID cannot be empty.")
            }
            guard seenIDs.insert(profile.id).inserted else {
                throw ProfileStoreError.malformedProfile("Duplicate profile ID '\(profile.id)'.")
            }

            if profile.id == FanProfile.builtInAutoID {
                guard profile.isBuiltIn, profile.fanModes.isEmpty else {
                    throw ProfileStoreError.malformedProfile("Built-in Auto profile cannot be altered.")
                }
                continue
            }

            // Reject spoofed isBuiltIn on non-builtin profile IDs
            guard !profile.isBuiltIn else {
                throw ProfileStoreError.malformedProfile("Profile '\(profile.id)' illegally claims built-in status.")
            }

            let cleanName = try Self.validateProfileName(profile.name)
            guard seenNamesLower.insert(cleanName.lowercased()).inserted else {
                throw ProfileStoreError.duplicateName(cleanName)
            }

            for (key, mode) in profile.fanModes {
                guard let fanIdx = Int(key), String(fanIdx) == key, fanIdx >= 0, fanIdx <= Self.maxFanIndex else {
                    throw ProfileStoreError.malformedProfile("Invalid fan index '\(key)' in profile '\(cleanName)'.")
                }
                try validateFanMode(mode, profileName: cleanName)
            }

            cleanProfiles.append(FanProfile(id: profile.id, name: cleanName, isBuiltIn: false, fanModes: profile.fanModes))
        }

        cleanProfiles.insert(.builtInAuto, at: 0)
        let selected: String
        if doc.selectedProfileID.isEmpty {
            selected = ""
        } else if cleanProfiles.contains(where: { $0.id == doc.selectedProfileID }) {
            selected = doc.selectedProfileID
        } else {
            selected = FanProfile.builtInAutoID
        }

        return ProfilesDocument(
            schemaVersion: SafetyPolicyConstants.currentProfileSchemaVersion,
            selectedProfileID: selected,
            profiles: cleanProfiles
        )
    }

    private func validateFanMode(_ mode: FanControlMode, profileName: String) throws {
        switch mode {
        case .auto:
            break
        case .fixed(let rpm):
            guard rpm.isFinite, rpm >= 0, rpm <= Self.maxPlausibleRPM else {
                throw ProfileStoreError.malformedProfile("Invalid fixed RPM '\(rpm)' in profile '\(profileName)'.")
            }
        case .sensor(let sensorId, let startTemp, let fullTemp):
            guard !sensorId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ProfileStoreError.malformedProfile("Empty sensor ID in profile '\(profileName)'.")
            }
            guard startTemp.isFinite, fullTemp.isFinite,
                  startTemp >= SafetyPolicyConstants.minCurveTemp,
                  startTemp <= SafetyPolicyConstants.maxCurveTemp,
                  fullTemp >= SafetyPolicyConstants.minCurveTemp,
                  fullTemp <= SafetyPolicyConstants.maxCurveTemp,
                  startTemp < fullTemp
            else {
                throw ProfileStoreError.malformedProfile("Invalid sensor curve range (\(startTemp)..\(fullTemp) °C) in profile '\(profileName)'.")
            }
        }
    }

    private func backupCorruptFile(reason: String) -> URL? {
        let fm = FileManager.default
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        let backupURL = supportDirectory.appendingPathComponent("profiles.corrupt-\(stamp).json")
        do {
            if fm.fileExists(atPath: backupURL.path) {
                try fm.removeItem(at: backupURL)
            }
            try fm.moveItem(at: fileURL, to: backupURL)
            return backupURL
        } catch {
            return nil
        }
    }
}
