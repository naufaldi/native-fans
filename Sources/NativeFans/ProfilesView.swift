import SwiftUI
import UniformTypeIdentifiers
import FanCore
import SMCKit

/// Shared destructive confirmation view used by both ProfilesView and DebugCaptureRunner.
struct ProfileDeleteConfirmView: View {
    let profile: FanProfile
    let onCancel: () -> Void
    let onConfirmDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "trash.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Delete \"\(profile.name)\"?")
                        .font(.headline)
                    Text("This removes the saved profile. Hardware fan speeds are not affected.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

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
        .frame(width: 380)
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

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        Motion.isReduced(systemReduceMotion)
    }

    private var competitorBannerText: String {
        if model.hasKnownCompetitorApp, let name = model.competitorStatus.competitorName {
            return "\(name) is running – applying profiles is disabled, but you can create, edit, rename, delete, import, or export profiles."
        }
        return "A fan is in Manual. You can edit profiles now and apply them when the fan returns to Auto."
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.competitorStatus.detected {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Theme.warningText)
                    Text(competitorBannerText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)
            }

            List {
                ForEach(model.profilesDocument.profiles) { profile in
                    profileRow(profile)
                        .contextMenu {
                            profileContextMenu(for: profile)
                        }
                        .accessibilityActions {
                            // macOS can expose a List row as a single accessibility element.
                            profileContextMenu(for: profile)
                        }
                }
            }
            .listStyle(.inset)
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    showImporter = true
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
                .help("Import Profiles…")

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
                .help("Export Profiles…")

                Button {
                    nameInput = ""
                    formError = nil
                    showNewSheet = true
                } label: {
                    Label("New from Draft", systemImage: "plus")
                }
                .help("New Profile from Current Draft")
            }
        }
        .sheet(isPresented: $showNewSheet) {
            profileNameSheet(title: "New Profile from Current Draft", actionTitle: "Create") {
                try Motion.animate(Motion.list, reduced: reduceMotion) {
                    _ = try model.saveDraftAsNewProfile(name: nameInput)
                }
            }
        }
        .sheet(item: $renamingProfile) { profile in
            profileNameSheet(title: "Rename '\(profile.name)'", actionTitle: "Save") {
                try Motion.animate(Motion.list, reduced: reduceMotion) {
                    try model.renameProfile(id: profile.id, newName: nameInput)
                }
            }
        }
        .sheet(item: $pendingDeleteProfile) { profile in
            ProfileDeleteConfirmView(
                profile: profile,
                onCancel: { pendingDeleteProfile = nil },
                onConfirmDelete: {
                    do {
                        try Motion.animate(Motion.list, reduced: reduceMotion) {
                            try model.deleteProfile(id: profile.id)
                        }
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
            try Motion.animate(Motion.list, reduced: reduceMotion) {
                try model.importProfilesData(data, mode: mode)
            }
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

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: profile.isBuiltIn ? "lock.fill" : "slider.horizontal.3")
                    .font(.body)
                    .foregroundStyle(isAppliedOnHW ? Theme.accentText : .secondary)
                    .frame(width: 20, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(profile.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(profile.name)

                        if isAppliedOnHW {
                            Label("Active", systemImage: "checkmark")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.accentText)
                        } else if isSelectedDraft {
                            Text("In Draft")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.warningText)
                        }
                    }

                    Text(profile.isBuiltIn ? "Built-in · \(profileSummary(profile))" : profileSummary(profile))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                HStack(spacing: 8) {
                    Button("Load Draft") {
                        model.loadProfileIntoDraft(profile)
                        model.selectedTab = .dashboard
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Apply") {
                        Task { await model.selectAndApplyProfile(profile) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.canApplyProfile(profile))

                    if !profile.isBuiltIn {
                        Menu {
                            customProfileMenuItems(for: profile)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .frame(width: 24)
                        .accessibilityLabel("Actions for \(profile.name)")
                    } else {
                        Color.clear.frame(width: 24, height: 1)
                    }
                }
            }

            if !unavailableEntries.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(Theme.warningText)
                    Text(unavailableEntries.compactMap(\.unavailableReason).joined(separator: "; ") + " (treated as Auto on apply)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 32)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func profileContextMenu(for profile: FanProfile) -> some View {
        Button("Load Draft") {
            model.loadProfileIntoDraft(profile)
            model.selectedTab = .dashboard
        }
        Button("Apply") {
            Task { await model.selectAndApplyProfile(profile) }
        }
        .disabled(!model.canApplyProfile(profile))

        if !profile.isBuiltIn {
            Divider()
            customProfileMenuItems(for: profile)
        }
    }

    @ViewBuilder
    private func customProfileMenuItems(for profile: FanProfile) -> some View {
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
    }

    private func profileSummary(_ profile: FanProfile) -> String {
        if profile.isBuiltIn || profile.fanModes.isEmpty {
            return "All fans managed by macOS default thermal curve"
        }
        return profile.fanModes.sorted(by: { $0.key < $1.key }).map { key, mode in
            let name = model.fans.first { String($0.index) == key }?.name ?? "Fan \(key)"
            if case .sensor(let id, let start, let full) = mode,
               let sensor = model.sensors.first(where: { $0.id == id }) {
                return "\(name) · \(sensor.name) · \(FanReading.safeTempIntText(start))–\(FanReading.safeTempIntText(full)) °C"
            }
            return "\(name) · \(mode.shortDescription)"
        }.joined(separator: " · ")
    }

    private func profileNameSheet(title: String, actionTitle: String, onSubmit: @escaping () throws -> Void) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.headline)

            Form {
                TextField("Profile name", text: $nameInput, prompt: Text("Max 40 characters"))
                    .textFieldStyle(.roundedBorder)
            }
            .formStyle(.columns)

            if let formError {
                Text(formError)
                    .font(.caption)
                    .foregroundStyle(.red)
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
        .frame(width: 360)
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
