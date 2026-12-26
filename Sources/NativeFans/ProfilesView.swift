import SwiftUI
import UniformTypeIdentifiers
import FanCore

/// Shared destructive confirmation view used by both ProfilesView and DebugCaptureRunner.
struct ProfileDeleteConfirmView: View {
    let profile: FanProfile
    let onCancel: () -> Void
    let onConfirmDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "trash.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
                Text("Delete \"\(profile.name)\"?")
                    .font(.headline)
            }
            Text("This removes the saved profile from profiles.json. Hardware fan speeds are not affected.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.defaultAction)

                Button("Delete Profile", role: .destructive) {
                    onConfirmDelete()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct ProfilesView: View {
    @Bindable var model: NativeFansModel
    @Binding var pendingDeleteProfile: FanProfile?

    @State private var showNewSheet = false
    @State private var renamingProfile: FanProfile?
    @State private var nameInput = ""
    @State private var formError: String?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var exportDocument = ProfilesJSONDocument(data: Data())
    @State private var pendingImportData: Data?
    @State private var showImportModeDialog = false

    private var competitorBannerText: String {
        if model.hasKnownCompetitorApp, let name = model.competitorStatus.competitorName {
            return "\(name) is running – applying profiles is disabled, but you can create, edit, rename, delete, import, or export profiles."
        }
        return "A fan is in Manual. You can edit profiles now and apply them when the fan returns to Auto."
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Profiles")
                        .font(.headline)
                    Text("Portable JSON profiles stored in Application Support/NativeFans/profiles.json")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    do {
                        let data = try model.exportProfilesData()
                        exportDocument = ProfilesJSONDocument(data: data)
                        showExporter = true
                    } catch {
                        model.reportError(title: "Export failed", detail: error.localizedDescription)
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .controlSize(.small)

                Button {
                    showImporter = true
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)

                Button {
                    nameInput = ""
                    formError = nil
                    showNewSheet = true
                } label: {
                    Label("New from Draft", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                LazyVStack(spacing: 10) {
                    if model.competitorStatus.detected {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.orange)
                            Text(competitorBannerText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    ForEach(model.profilesDocument.profiles) { profile in
                        profileRow(profile)
                    }
                }
                .padding(20)
            }
        }
        .background(Theme.canvasBackground)
        .sheet(isPresented: $showNewSheet) {
            profileNameSheet(title: "New Profile from Current Draft", actionTitle: "Create") {
                _ = try model.saveDraftAsNewProfile(name: nameInput)
            }
        }
        .sheet(item: $renamingProfile) { profile in
            profileNameSheet(title: "Rename '\(profile.name)'", actionTitle: "Save") {
                try model.renameProfile(id: profile.id, newName: nameInput)
            }
        }
        .sheet(item: $pendingDeleteProfile) { profile in
            ProfileDeleteConfirmView(
                profile: profile,
                onCancel: { pendingDeleteProfile = nil },
                onConfirmDelete: {
                    do {
                        try model.deleteProfile(id: profile.id)
                    } catch {
                        model.reportError(title: "Could not delete profile", detail: error.localizedDescription)
                    }
                    pendingDeleteProfile = nil
                }
            )
        }
        .confirmationDialog(
            "Import Profiles",
            isPresented: $showImportModeDialog,
            titleVisibility: .visible
        ) {
            Button("Merge with Existing") {
                if let data = pendingImportData {
                    performImport(data, mode: .merge)
                }
                pendingImportData = nil
            }
            Button("Replace Existing", role: .destructive) {
                if let data = pendingImportData {
                    performImport(data, mode: .replace)
                }
                pendingImportData = nil
            }
            Button("Cancel", role: .cancel) {
                pendingImportData = nil
            }
        } message: {
            Text("Keep your current custom profiles and add the imported ones, or replace all custom profiles with the imported file?")
        }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "native-fans-profiles.json"
        ) { result in
            if case .failure(let err) = result {
                model.reportError(title: "Export failed", detail: err.localizedDescription)
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json]
        ) { result in
            switch result {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let hasExistingCustom = model.profilesDocument.profiles.contains { !$0.isBuiltIn }
                    if hasExistingCustom {
                        pendingImportData = data
                        showImportModeDialog = true
                    } else {
                        performImport(data, mode: .merge)
                    }
                } catch {
                    model.reportError(title: "Import failed", detail: error.localizedDescription)
                }
            case .failure(let err):
                model.reportError(title: "Import failed", detail: err.localizedDescription)
            }
        }
    }

    private func performImport(_ data: Data, mode: ProfileImportMode) {
        do {
            try model.importProfilesData(data, mode: mode)
        } catch {
            model.reportError(title: "Import failed", detail: error.localizedDescription)
        }
    }

    private func profileRow(_ profile: FanProfile) -> some View {
        let isAppliedOnHW = (profile.id == model.activeAppliedProfileID)
            && (profile.isBuiltIn ? model.hasCleanAutoHardware : model.isManualControlActive)
        let isSelectedDraft = !model.profilesDocument.selectedProfileID.isEmpty
            && (profile.id == model.profilesDocument.selectedProfileID)
        let portability = ProfilePortability.evaluate(profile: profile, fans: model.fans, sensors: model.sensors)
        let unavailableEntries = portability.filter { !$0.isAvailable }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: profile.isBuiltIn ? "checkmark.shield.fill" : "slider.horizontal.3")
                    .font(.title3)
                    .foregroundStyle(isAppliedOnHW ? Theme.accent : .secondary)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(profile.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)

                        if profile.isBuiltIn {
                            badge("Built-in", color: .secondary)
                        }
                        if isAppliedOnHW {
                            badge("Active on Hardware", color: Theme.accent)
                        } else if isSelectedDraft {
                            badge("Selected in Draft", color: .blue)
                        } else {
                            badge("Saved Profile", color: .secondary)
                        }
                    }

                    Text(profileSummary(profile))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                HStack(spacing: 6) {
                    Button("Load Draft") {
                        model.loadProfileIntoDraft(profile)
                        model.selectedTab = .dashboard
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Apply") {
                        Task { await model.selectAndApplyProfile(profile) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .controlSize(.small)
                    .disabled(!model.canApplyProfile(profile))

                    if !profile.isBuiltIn {
                        Menu {
                            Button("Update with Current Draft") {
                                do {
                                    try model.updateProfileFromDraft(id: profile.id)
                                } catch {
                                    model.reportError(title: "Could not update profile", detail: error.localizedDescription)
                                }
                            }
                            Button("Rename…") {
                                nameInput = profile.name
                                formError = nil
                                renamingProfile = profile
                            }
                            Divider()
                            Button("Delete…", role: .destructive) {
                                pendingDeleteProfile = profile
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 26)
                        .accessibilityLabel("Actions for \(profile.name)")
                    }
                }
            }

            if !unavailableEntries.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(unavailableEntries.compactMap(\.unavailableReason).joined(separator: "; ") + " (treated as Auto on apply)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 40)
            }
        }
        .padding(14)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelectedDraft ? Theme.accent.opacity(0.45) : Theme.border, lineWidth: 1)
        )
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func profileSummary(_ profile: FanProfile) -> String {
        if profile.isBuiltIn || profile.fanModes.isEmpty {
            return "All fans managed by macOS default thermal curve"
        }
        return profile.fanModes.sorted(by: { $0.key < $1.key }).map { key, mode in
            "Fan \(key): \(mode.shortDescription)"
        }.joined(separator: " • ")
    }

    private func profileNameSheet(title: String, actionTitle: String, onSubmit: @escaping () throws -> Void) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField("Profile name (max 40 chars)", text: $nameInput)
                .textFieldStyle(.roundedBorder)
            if let formError {
                Text(formError).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    showNewSheet = false
                    renamingProfile = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(actionTitle) {
                    do {
                        try onSubmit()
                        showNewSheet = false
                        renamingProfile = nil
                    } catch {
                        formError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}

struct ProfilesJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
