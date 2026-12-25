import AppKit
import SwiftUI

// MacControl lives in the menu bar. The Dock icon appears only while the setup window is open, and
// closing the window keeps the app running. Only one copy may run, so two never install at once.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var showWindow: (() -> Void)?
    private var refreshTimer: Timer?
    private var launchedAtLogin = false
    private var shouldTerminateAsDuplicate = false

    // Only a launch by Open at Login starts quietly in the menu bar; a launch by the user shows the window.
    // If macOS does not mark the login launch, the window simply shows at login too.
    func applicationWillFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        Task { @MainActor in SetupModel.shared.note("Launched \(launchedAtLogin ? "at login" : "by the user").", show: false) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // For checking both appearances without changing the system:
        // `defaults write tw.com.eaman.MacControl appearanceOverride light` (or dark).
        switch UserDefaults.standard.string(forKey: "appearanceOverride") {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        if let running = others.first {
            running.activate()
            shouldTerminateAsDuplicate = true
            NSApp.terminate(nil)
            return
        }
        // Publish reconciled curtain state before setup refreshes or any standalone Helper can use it. In
        // particular, this runs even when the menu bar menu has never been opened.
        MainActor.assumeIsolated {
            CurtainCoordinator.shared.start()
            UserHandoffCoordinator.shared.start()
            AgentDisplayCoordinator.shared.start()
            AppApprovalCoordinator.shared.start()
            ControlReturnCoordinator.shared.start()
        }
        Task { @MainActor in ScreenshotEditorModel.shared.installGlobalShortcut() }
        let center = NotificationCenter.default
        // Only the setup window brings back the Dock icon; the menu bar menu and alerts are windows too.
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { notification in
            guard (notification.object as? NSWindow)?.identifier?.rawValue.contains("setup") == true else { return }
            if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { notification in
            // The menu bar menu is a window too; only the setup window controls the Dock icon.
            guard (notification.object as? NSWindow)?.identifier?.rawValue.contains("setup") == true else { return }
            let iconShown = MainActor.assumeIsolated { self.leaveDock() }
            // The first time, say where MacControl went.
            let key = iconShown ? "toldAboutMenuBar" : "toldAboutDock"
            if !UserDefaults.standard.bool(forKey: key) {
                UserDefaults.standard.set(true, forKey: key)
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    if iconShown {
                        alert.messageText = String(localized: "MacControl keeps running in the menu bar")
                        alert.informativeText = String(localized: "Its icon is in the menu bar at the top right. If your menu bar is full and you cannot find it, open MacControl again from Applications or Spotlight.")
                    } else {
                        alert.messageText = String(localized: "MacControl keeps running in the Dock")
                        alert.informativeText = String(localized: "macOS is not showing MacControl's icon in the menu bar, usually because the menu bar is full. MacControl keeps its icon in the Dock instead; click it to open the window.")
                    }
                    alert.runModal()
                }
            }
        }
        // Keep the menu bar status current while the window is closed.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            Task { @MainActor in await SetupModel.shared.refresh() }
        }
        Task { @MainActor in
            let model = SetupModel.shared
            model.onReady = { [weak self] in self?.hideSetupWindow() }
            await model.refresh()
            // Once everything is set up, a launch at login starts quietly in the menu bar.
            if self.launchedAtLogin, model.summary.level == .ready { self.hideSetupWindow() }
        }
    }

    // Opening the app again, for example from Finder, shows the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let showWindow {
            showWindow()
        } else if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("setup") == true }) {
            NSApp.setActivationPolicy(.regular)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        return true
    }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shouldTerminateAsDuplicate { return .terminateNow }
        switch terminationDecision() {
        case .allow: return .terminateNow
        case .confirmPausedHandoff:
            guard confirmQuitWhileHandoffIsPaused() else { return .terminateCancel }
            return terminationDecision() == .cancel ? .terminateCancel : .terminateNow
        case .cancel: return .terminateCancel
        }
    }

    @MainActor private func terminationDecision() -> AppTerminationDecision {
        AppTerminationPolicy.decision(
            curtainBlocks: CurtainCoordinator.shared.phase.blocksDesktopInput,
            agentDisplayBlocks: AgentDisplayCoordinator.shared.shouldPreventTermination(),
            userHandoffBlocks: UserHandoffCoordinator.shared.shouldPreventTermination,
            userHandoffRequiresConfirmation: UserHandoffCoordinator.shared.requiresQuitConfirmation)
    }

    @MainActor private func confirmQuitWhileHandoffIsPaused() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Quit MacControl while input is paused?")
        alert.informativeText = String(localized: "MacControl will quit and leave agent input paused. To return control, reopen MacControl, then select Return Control from the menu.")
        alert.addButton(withTitle: String(localized: "Keep MacControl Running"))
        alert.addButton(withTitle: String(localized: "Quit MacControl"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @MainActor func hideSetupWindow() {
        for window in NSApp.windows where window.identifier?.rawValue.contains("setup") == true { window.close() }
        leaveDock()
    }

    // Removes the Dock icon when the window closes, unless the menu bar icon is hidden, which macOS does when
    // the menu bar is full. Then the Dock icon stays, so MacControl can still be found. Returns whether the
    // menu bar icon is shown.
    @MainActor @discardableResult func leaveDock() -> Bool {
        let shown = menuBarIconShown()
        SetupModel.shared.note("Menu bar icon \(shown ? "shown" : "hidden"); Dock icon \(shown ? "removed" : "kept").", show: false)
        NSApp.setActivationPolicy(shown ? .accessory : .regular)
        return shown
    }

    // The status item lives in its own window. macOS moves it off every screen, or hides it, when there is no
    // room for it. If the window cannot be found, the icon counts as hidden, which only keeps the Dock icon.
    @MainActor private func menuBarIconShown() -> Bool {
        NSApp.windows.contains { window in
            String(describing: type(of: window)).contains("StatusBar") && window.isVisible
                && NSScreen.screens.contains { $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) }
        }
    }
}

/// A menu item with its notes in small text below it, so a note does not look like a command of its own.
struct MenuLabel: View {
    private let title: Text
    private let notes: [String]

    init(_ title: Text, notes: [String]) {
        self.title = title
        // A name that an agent gave itself must not add a line of its own.
        self.notes = notes.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
    }

    // In a menu, macOS shows the second text of a label as the item's subtitle.
    var body: some View {
        title
        if !notes.isEmpty { Text(verbatim: notes.joined(separator: "\n")) }
    }
}

/// The title of a part of the menu, with its state below it. macOS draws items that cannot be chosen in pale gray,
/// whatever color they are given, so this one can be chosen but does nothing.
struct MenuHeading: View {
    private let title: Text
    private let notes: [String]

    init(_ title: Text, notes: [String] = []) {
        self.title = title
        self.notes = notes
    }

    var body: some View {
        Button {} label: { MenuLabel(title.font(.body.bold()), notes: notes) }.accessibilityAddTraits(.isHeader)
    }
}

/// Something that went wrong, in red.
private struct MenuProblem: View {
    let text: String

    var body: some View {
        Button {} label: { Text(verbatim: text).font(.callout).foregroundStyle(.red) }
    }
}

private struct MenuContent: View {
    @State private var showingReturnControlConfirmation = false
    @ObservedObject var model: SetupModel
    @ObservedObject private var curtain = CurtainCoordinator.shared
    @ObservedObject private var handoff = UserHandoffCoordinator.shared
    @ObservedObject private var agentDisplay = AgentDisplayCoordinator.shared
    @ObservedObject private var screenshot = ScreenshotEditorModel.shared
    @Environment(\.openWindow) private var openWindow
    let delegate: AppDelegate

    var body: some View {
        MenuHeading(Text(verbatim: "MacControl"), notes: [model.summary.text])
        Divider()
        Button("Apps Used by Agents…") { openWindow(id: "agent-activity"); NSApp.activate(ignoringOtherApps: true) }
        Button("Open Operation Timeline…") { openWindow(id: "operation-timeline") }
        Button("Open MacControl…") { open() }
            .keyboardShortcut("o")
        Button { screenshot.capture() } label: {
            MenuLabel(Text("Capture Screenshot…"), notes: screenshot.shortcutRegistered ? []
                      : [String(localized: "Global shortcut unavailable. Use Capture Screenshot… from this menu.")])
        }
        .keyboardShortcut("5", modifiers: [.control, .option, .command])
        .disabled(screenshot.isCapturing || screenshot.isProcessing || screenshot.draft != nil)
        Button("Check Now") { Task { await model.refresh(); await model.checkForUpdate(force: true) } }
            .disabled(model.busy)
        if let update = model.availableUpdate {
            Button("Download Version \(update.version)…") { NSWorkspace.shared.open(update.page) }
        }
        Section {
            MenuHeading(Text("Control Handoff"), notes: handoffNotes)
            if handoff.isChanging {
                Button(handoff.isReturningControl ? "Waiting to Return Control…" : "Waiting for MacControl Input…") {}.disabled(true)
            } else if handoff.isPaused {
                if !handoff.isAcknowledged {
                    Button("Confirm Pause") { handoff.retryPauseConfirmation() }
                }
                Button {
                    // Current Helpers drop what they saw before the pause; only an older one needs a restart.
                    if handoff.hasOlderHelper() { showingReturnControlConfirmation = true } else { handoff.returnControl() }
                } label: {
                    MenuLabel(Text("Return Control to MacControl"), notes: [
                        String(localized: "Agents must look at an app again before using it."),
                    ])
                }
            } else {
                Button { handoff.pause() } label: {
                    MenuLabel(Text("Stop Queued MacControl Input"), notes: [
                        String(localized: "An action that has already started still finishes."),
                        String(localized: "New input is blocked while the pause is confirmed."),
                    ])
                }
            }
            if let problem = handoff.problem {
                MenuProblem(text: problem)
            }
        }
        .returnControlConfirmation(isPresented: $showingReturnControlConfirmation)
        OperationPromptOverviewMenuSection()
        Section {
            MenuHeading(Text(verbatim: "Screen Curtain"), notes: curtainNotes)
            Toggle("Lock the Mac When Someone Uses It", isOn: Binding(get: { curtain.lockOnLocalUse },
                                                                       set: { curtain.setLockOnLocalUse($0) }))
        }
        Section {
            MenuHeading(Text("Agent Display"))
            Toggle(isOn: Binding(get: { agentDisplay.enabled }, set: { agentDisplay.setEnabled($0) })) {
                MenuLabel(Text("Allow Moving Windows to an Agent Display"), notes: agentDisplayNotes)
            }
            .disabled(!agentDisplay.isAvailable && !agentDisplay.enabled)
            if let problem = agentDisplay.lastProblem {
                MenuProblem(text: problem)
            }
            if agentDisplay.hasPendingRestore {
                Button("Restore Parked Windows…") {
                    Task { await model.restoreAgentDisplayWindows() }
                }
            }
        }
        Toggle("Open at Login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
        Divider()
        Button("Quit MacControl") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
            .disabled(AppTerminationPolicy.decision(
                curtainBlocks: curtain.phase.blocksDesktopInput,
                agentDisplayBlocks: agentDisplay.hasPendingRestore,
                userHandoffBlocks: handoff.shouldPreventTermination,
                userHandoffRequiresConfirmation: handoff.requiresQuitConfirmation
            ) == .cancel)

    }

    // The menu wraps a note after about 50 letters, so keep these short.
    private var handoffNotes: [String] {
        if handoff.isChanging {
            return [handoff.isReturningControl ? String(localized: "Returning control…") : String(localized: "Pausing MacControl Input…")]
        }
        if handoff.isPaused {
            return [handoff.isAcknowledged ? String(localized: "Control handed to you") : String(localized: "Waiting for MacControl Input…"),
                    String(localized: "New input from agents is blocked.")]
        }
        var notes = [String(localized: "MacControl input is available")]
        if let until = handoff.returnedUntil {
            notes.append(String(localized: "Agents pause again at \(until.formatted(date: .omitted, time: .shortened))."))
        }
        notes.append(String(localized: "Agents leave the app you are using alone."))
        return notes
    }

    private var curtainNotes: [String] {
        var notes = [curtain.isActive ? "Active" : "Off",
                     String(localized: "Turn on or off: Control-Option-Command-F12")]
        if !curtain.lockOnLocalUse { notes.append(String(localized: "Turn off: hold Esc for 2 seconds")) }
        return notes
    }

    private var agentDisplayNotes: [String] {
        guard agentDisplay.isAvailable else {
            return [String(localized: "This version of macOS does not offer the display that this needs.")]
        }
        return [String(localized: "Experimental. Moves a window off your desktop."),
                String(localized: "Turn it on only when you plan to use it.")]
    }

    private func open() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "setup")
        NSApp.activate()
    }
}

// Lets the app delegate reopen the window, for example when the app is opened again from Finder. It wraps the
// menu bar icon, which exists for the whole run; an action taken from a closed window would do nothing.
private struct WindowOpenerCapture<Content: View>: View {
    let delegate: AppDelegate
    @ViewBuilder let content: () -> Content
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        content().onAppear {
            delegate.showWindow = {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "setup")
                NSApp.activate()
            }
        }
    }
}

@main
struct MacControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = SetupModel.shared
    @ObservedObject private var curtain = CurtainCoordinator.shared
    @ObservedObject private var operationOverview = OperationPromptOverviewModel.shared

    var body: some Scene {
        Window("MacControl", id: "setup") {
            SetupView(model: model)
        }
        .windowResizability(.contentMinSize)

        Window("Apps Used by Agents", id: "agent-activity") { AgentActivityView() }
            .defaultSize(width: 820, height: 420)
        Window("Operation Timeline", id: "operation-timeline") {
            OperationTimelineViewerView()
        }
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuContent(model: model, delegate: delegate)
        } label: {
            WindowOpenerCapture(delegate: delegate) {
                let systemImage = curtain.isActive ? "rectangle.slash" :
                    (model.summary.level == .ready || model.summary.level == .working
                     ? "cursorarrow.rays" : "exclamationmark.triangle")
                ZStack(alignment: .topTrailing) {
                    Image(systemName: systemImage)
                    if !curtain.isActive && operationOverview.hasActiveOperations {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 0.75))
                            .offset(x: 2, y: -2)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(curtain.isActive
                                    ? Text(verbatim: "MacControl: Screen Curtain active")
                                    : (operationOverview.hasActiveOperations
                                       ? Text("Active operations: \(operationOverview.activeOperationCount)")
                                       : Text("MacControl: \(model.summary.text)")))
            }
        }
    }
}
