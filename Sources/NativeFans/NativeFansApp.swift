import SwiftUI
import AppKit
import SMCKit
import ThermalSensors
import FanCore

@MainActor
final class AppRuntime {
    static let shared = AppRuntime()

    let model: NativeFansModel
    let launchMode: String?
    private var didStartPolling = false
    private var didSuppressInitialMenubarWindow = false
    private var userOpenedMainWindow = false
    #if DEBUG
    private var didStartDebugCapture = false
    #endif

    private init() {
        let smcReader = SMCReader()
        let thermalReader = LiveThermalSensorReader(smcReader: smcReader)
        let competitor = LiveCompetitorDetector()
        let store = ProfileStore()
        let helperClient = SessionHelperClient()

        let mode = ProcessInfo.processInfo.environment["NATIVEFANS_LAUNCH_MODE"]?.lowercased()
        self.launchMode = mode
        let created = NativeFansModel(
            fanReader: smcReader,
            sensorReader: thermalReader,
            competitorDetector: competitor,
            profileStore: store,
            writerClient: helperClient
        )
        if mode == "menubar" {
            created.isWindowVisible = false
        }
        self.model = created
    }

    var isMenubarLaunchMode: Bool {
        launchMode == "menubar"
    }

    func startPollingOnce(windowVisible: Bool) {
        guard !didStartPolling else { return }
        didStartPolling = true
        model.isWindowVisible = windowVisible
        model.startPolling()
    }

    func shouldAutoCloseInitialMainWindow() -> Bool {
        guard isMenubarLaunchMode, !userOpenedMainWindow, !didSuppressInitialMenubarWindow else {
            return false
        }
        didSuppressInitialMenubarWindow = true
        return true
    }

    func markUserRequestedMainWindow() {
        userOpenedMainWindow = true
        didSuppressInitialMenubarWindow = true
    }

    #if DEBUG
    func runDebugCaptureOnceIfEnabled() -> Bool {
        guard DebugCaptureRunner.isEnabled else { return false }
        guard !didStartDebugCapture else { return true }
        didStartDebugCapture = true
        DebugCaptureRunner.runIfRequested(model: model)
        return true
    }
    #endif
}

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private let signalQueue = DispatchQueue(label: "local.nativefans.app.signals", qos: .userInitiated)
    private var terminateCoordinator: BoundedShutdownCoordinator?
    private var signalCoordinator: BoundedShutdownCoordinator?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var occlusionObserver: NSObjectProtocol?
    private var didInstallSignals = false

    private var runtime: AppRuntime { AppRuntime.shared }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance check — skip during debug capture mode
        #if DEBUG
        let isCapture = DebugCaptureRunner.isEnabled
        #else
        let isCapture = false
        #endif

        if !isCapture, let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != getpid() }
            if let existing = others.first {
                existing.activate()
                NSApp.terminate(nil)
                return
            }
        }

        installLifecycleObservers()

        #if DEBUG
        if runtime.runDebugCaptureOnceIfEnabled() {
            return
        }
        #endif

        // Launch mode: window (default) vs menubar (starts hidden with active menu bar polling)
        if runtime.isMenubarLaunchMode {
            NSApp.setActivationPolicy(.accessory)
            for window in NSApp.windows where window.canBecomeMain {
                window.close()
            }
            runtime.startPollingOnce(windowVisible: false)
        } else {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            runtime.startPollingOnce(windowVisible: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running in the menu bar when dashboard window is closed
        if runtime.model.isWindowVisible {
            runtime.model.isWindowVisible = false
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminateCoordinator != nil {
            return .terminateLater
        }
        let model = runtime.model
        let coordinator = BoundedShutdownCoordinator(
            budget: .milliseconds(1800),
            queueLabel: "local.nativefans.app.terminate",
            onInterrupt: {
                model.interruptWriter()
            },
            gracefulRelease: {
                await MainActor.run {
                    model.stopPolling()
                }
                await model.handleWillTerminate(budget: .milliseconds(1600))
            },
            onFinish: { _ in
                DispatchQueue.main.async {
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
        )
        self.terminateCoordinator = coordinator
        coordinator.begin()
        return .terminateLater
    }

    private func installLifecycleObservers() {
        guard !didInstallSignals else { return }
        didInstallSignals = true

        // SIGTERM and SIGINT run on a dedicated background queue (NOT .main) so termination
        // stays strictly bounded < 2s even if MainActor is blocked in an admin authorization dialog.
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let model = runtime.model
        let sigCoordinator = BoundedShutdownCoordinator(
            budget: .milliseconds(1800),
            queueLabel: "local.nativefans.app.signal-shutdown",
            onInterrupt: {
                model.interruptWriter()
            },
            gracefulRelease: {
                await model.handleWillTerminate(budget: .milliseconds(1600))
            },
            onFinish: { _ in
                exit(0)
            }
        )
        self.signalCoordinator = sigCoordinator

        let handleSignal: @Sendable () -> Void = {
            sigCoordinator.begin()
        }

        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        term.setEventHandler(handler: handleSignal)
        term.resume()
        self.sigTermSource = term

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        intSrc.setEventHandler(handler: handleSignal)
        intSrc.resume()
        self.sigIntSource = intSrc

        // System sleep / wake
        let wsCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                await AppRuntime.shared.model.handleWillSleep()
            }
        }

        wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                await AppRuntime.shared.model.handleDidWake()
            }
        }

        // Window occlusion tracking to pause airflow motion & slow refresh when hidden/occluded
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let anyVisible = NSApp.windows.contains { w in
                    w.canBecomeMain && w.isVisible && w.occlusionState.contains(.visible)
                }
                let model = AppRuntime.shared.model
                if model.isWindowVisible != anyVisible {
                    model.isWindowVisible = anyVisible
                }
            }
        }
    }
}

@main
struct NativeFansApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @State private var model: NativeFansModel
    @Environment(\.openWindow) private var openWindow

    init() {
        _model = State(initialValue: AppRuntime.shared.model)
    }

    private var menuBarLabelText: String {
        var parts: [String] = []
        if let fan = model.primaryFan {
            parts.append(FanReading.safeRPMText(fan.actualRPM))
        }
        if let cpu = model.hottestCPUAverage, cpu.celsius.isFinite {
            parts.append("\(FanReading.safeTempIntText(cpu.celsius))°")
        }
        return parts.isEmpty ? "Fans" : parts.joined(separator: " • ")
    }

    var body: some Scene {
        Window("Native Fans", id: "main") {
            MainContentView(model: model)
                .frame(minWidth: 780, idealWidth: 880, minHeight: 470, idealHeight: 535)
                .onAppear {
                    let runtime = AppRuntime.shared
                    #if DEBUG
                    if runtime.runDebugCaptureOnceIfEnabled() {
                        return
                    }
                    #endif
                    if runtime.shouldAutoCloseInitialMainWindow() {
                        if model.isWindowVisible {
                            model.isWindowVisible = false
                        }
                        for w in NSApp.windows where w.canBecomeMain {
                            w.close()
                        }
                        runtime.startPollingOnce(windowVisible: false)
                    } else {
                        if !model.isWindowVisible {
                            model.isWindowVisible = true
                        }
                        runtime.startPollingOnce(windowVisible: true)
                    }
                }
                .onDisappear {
                    if model.isWindowVisible {
                        model.isWindowVisible = false
                    }
                }
        }
        .defaultSize(width: 880, height: 535)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandMenu("Navigate") {
                Button("Control") {
                    model.selectedTab = .dashboard
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Sensors") {
                    model.selectedTab = .sensors
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("Profiles") {
                    model.selectedTab = .profiles
                }
                .keyboardShortcut("3", modifiers: .command)
            }
        }

        MenuBarExtra {
            MenuBarContentView(
                model: model,
                onOpenMainWindow: {
                    AppRuntime.shared.markUserRequestedMainWindow()
                    NSApp.setActivationPolicy(.regular)
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    if !model.isWindowVisible {
                        model.isWindowVisible = true
                    }
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "wind")
                Text(menuBarLabelText)
                    .monospacedDigit()
            }
            .accessibilityLabel("Native Fans menu bar status")
            .accessibilityValue(menuBarLabelText)
        }
        .menuBarExtraStyle(.window)
    }
}
