import SwiftUI
import AppKit
import FanCore

/// Root desktop window using a native macOS unified toolbar with segmented section switcher.
struct MainContentView: View {
    @Bindable var model: NativeFansModel
    @State var pendingDeleteProfile: FanProfile?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch model.selectedTab {
            case .dashboard:
                DashboardView(model: model)
            case .sensors:
                SensorsView(model: model)
            case .profiles:
                ProfilesView(model: model, pendingDeleteProfile: $pendingDeleteProfile)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: 780, minHeight: 470)
        .background(Theme.lightSurfaceOverride, ignoresSafeAreaEdges: .all)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ToolbarSectionControl(selection: $model.selectedTab)
                    .fixedSize()
            }

            ToolbarItem(placement: .automatic) {
                Button {
                    model.showControlAccessSheet = true
                } label: {
                    Label("Control & Test…", systemImage: "lock.shield")
                        .labelStyle(.titleAndIcon)
                }
                .help("Control & Test")
            }
        }
        // Let the white canvas extend behind the toolbar without replacing the dark material.
        .toolbarBackground(colorScheme == .light ? .hidden : .automatic, for: .windowToolbar)
        .sheet(isPresented: $model.showControlAccessSheet) {
            ControlAccessSheet(model: model)
        }
    }
}

/// Native AppKit NSSegmentedControl wrapper so toolbar segments display both
/// SF Symbols and labels on macOS 14/15 (SwiftUI Picker drops images in toolbar segments).
private struct ToolbarSectionControl: NSViewRepresentable {
    @Binding var selection: AppNavigationTab

    private static let tabs = AppNavigationTab.allCases

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.segmentStyle = .automatic
        control.trackingMode = .selectOne
        control.segmentDistribution = .fit
        control.segmentCount = Self.tabs.count
        control.target = context.coordinator
        control.action = #selector(Coordinator.selectionChanged(_:))
        control.setAccessibilityLabel("Navigation section")

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        for (index, tab) in Self.tabs.enumerated() {
            let title = sectionLabel(for: tab)
            control.setLabel(title, forSegment: index)
            if let image = NSImage(systemSymbolName: sectionSymbol(for: tab), accessibilityDescription: title)?
                .withSymbolConfiguration(symbolConfig) {
                control.setImage(image, forSegment: index)
                control.setImageScaling(.scaleProportionallyDown, forSegment: index)
            }
        }
        control.selectedSegment = Self.tabs.firstIndex(of: selection) ?? 0
        control.sizeToFit()
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        let targetIndex = Self.tabs.firstIndex(of: selection) ?? 0
        if control.selectedSegment != targetIndex {
            control.selectedSegment = targetIndex
        }
    }

    private func sectionLabel(for tab: AppNavigationTab) -> String {
        switch tab {
        case .dashboard: "Control"
        case .sensors: "Sensors"
        case .profiles: "Profiles"
        }
    }

    private func sectionSymbol(for tab: AppNavigationTab) -> String {
        switch tab {
        case .dashboard: "gauge.with.dots.needle.33percent"
        case .sensors: "thermometer.medium"
        case .profiles: "slider.horizontal.3"
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<AppNavigationTab>

        init(selection: Binding<AppNavigationTab>) {
            self.selection = selection
        }

        @objc func selectionChanged(_ sender: NSSegmentedControl) {
            let idx = sender.selectedSegment
            guard idx >= 0, idx < ToolbarSectionControl.tabs.count else { return }
            let next = ToolbarSectionControl.tabs[idx]
            if selection.wrappedValue != next {
                selection.wrappedValue = next
            }
        }
    }
}
