import AppKit
import SwiftUI

/// Asks the person before an agent uses an app for the first time when the agent's client cannot ask, and saves the answer.
@MainActor
final class AppApprovalCoordinator: ObservableObject {
    static let shared = AppApprovalCoordinator()

    @Published private(set) var approvals = AppApprovals()
    @Published private(set) var problem: String?
    @Published private(set) var request: AppApprovalRequest?
    /// Turned on shortly after a question appears, so a click meant for something else cannot answer it.
    @Published private(set) var acceptsAnswer = false

    private var timer: Timer?
    private var panel: NSPanel?
    private static let answerDelay: TimeInterval = 1

    func start() {
        guard timer == nil else { return }
        reload()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.showNextRequest() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func reload() {
        do {
            approvals = try AppApprovalStore.read()
            problem = nil
        } catch {
            problem = String(localized: "The approved apps could not be read, so agents cannot use any app. Reset them to start over.")
        }
    }

    func answer(_ answer: AppApprovals.Answer) {
        guard acceptsAnswer, let request else { return }
        if change({ $0.record(answer, target: request.target, process: request.process) }) {
            AppApprovalStore.withdraw(for: request.process)
        }
        showNextRequest()
    }

    func forget(_ target: AppApprovalTarget) { _ = change { $0.forget(target) } }

    func setAllowsAlways(_ value: Bool) { _ = change { $0.setAllowsAlways(value) } }

    func setAllowsControlReturn(_ value: Bool) { _ = change { $0.setAllowsControlReturn(value) } }

    func reset() {
        do {
            try AppApprovalStore.save(AppApprovals())
        } catch {
            problem = String(localized: "The answer could not be saved: \(error.localizedDescription)")
            return
        }
        reload()
    }

    private func change(_ update: (inout AppApprovals) -> Void) -> Bool {
        do {
            approvals = try AppApprovalStore.update(update)
            problem = nil
            return true
        } catch {
            problem = String(localized: "The answer could not be saved: \(error.localizedDescription)")
            return false
        }
    }

    private func showNextRequest() {
        // Answers given in an agent's client arrive through the file.
        if let saved = try? AppApprovalStore.read(), saved != approvals { approvals = saved }
        let open = AppApprovalStore.requests()
        // Another question must not replace the one the person is reading.
        if let request, open.contains(where: { $0.process == request.process && $0.target == request.target }) { return }
        // An answer about the same app for every agent also settles the other agents' questions.
        for settled in open where approvals.decision(settled.target, for: settled.process) != .undecided {
            AppApprovalStore.withdraw(for: settled.process)
        }
        let next = open.first { approvals.decision($0.target, for: $0.process) == .undecided }
        guard next != request else { return }
        request = next
        acceptsAnswer = false
        guard let next else {
            panel?.orderOut(nil)
            return
        }
        showPanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerDelay) { [weak self] in
            guard let self, self.request == next else { return }
            self.acceptsAnswer = true
        }
    }

    private func showPanel() {
        let panel = panel ?? {
            // It takes neither the front nor the keyboard, so typing in another app cannot answer it. The setup
            // window shows the same question for people who use the keyboard or VoiceOver.
            let panel = ApprovalPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.title = String(localized: "MacControl Permission")
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.sharingType = .none
            panel.contentViewController = NSHostingController(rootView: AppApprovalView(coordinator: self)
                .padding(20).frame(width: 440, alignment: .leading))
            self.panel = panel
            return panel
        }()
        // The question changed just now, and the window has to fit the new text.
        panel.contentViewController?.view.layoutSubtreeIfNeeded()
        panel.setContentSize(panel.contentViewController?.view.fittingSize ?? .zero)
        panel.center()
        panel.orderFrontRegardless()
        NSSound.beep()
    }
}

private final class ApprovalPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct AppApprovalView: View {
    @ObservedObject var coordinator: AppApprovalCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let request = coordinator.request {
                let client = OperationPromptPresentationPolicy.sanitizedName(request.client, fallback: String(localized: "An agent"))
                if let bundleID = request.target.bundleID {
                    let name = AppApprovalNames.name(bundleID)
                    HStack(spacing: 12) {
                        Image(nsImage: AppApprovalNames.icon(bundleID)).resizable().frame(width: 40, height: 40)
                        Text("“\(client)” wants to use “\(name)”").font(.headline)
                    }
                    Text("It will be able to read this app’s windows, click and type in it, and paste your clipboard or files into it.")
                    if request.target.runsCommands {
                        Text("This app can run commands, so allowing it gives access to everything you can access on this Mac.").foregroundStyle(.orange)
                    }
                    Text(verbatim: bundleID).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("“\(client)” wants to use the whole screen").font(.headline)
                    Text("It will be able to see everything on every display, even apps you did not allow. It will be able to click and type in every app except those.")
                }
                Text("Agents choose their own name, so allow this only if you expect it.").font(.caption).foregroundStyle(.secondary)
                if let problem = coordinator.problem { Text(problem).foregroundStyle(.red) }
                HStack {
                    Button("Don’t Allow") { coordinator.answer(.deny) }
                    Spacer()
                    Button("Allow for This Session") { coordinator.answer(.session) }
                    if coordinator.approvals.allowsAlways {
                        Button("Always Allow") { coordinator.answer(.always) }
                    }
                }
                .disabled(!coordinator.acceptsAnswer)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
enum AppApprovalNames {
    static func name(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    static func icon(_ bundleID: String) -> NSImage {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
    }
}

/// The answers given so far, for the setup window. Answers can only be taken back here, never added.
struct AppApprovalList: View {
    @ObservedObject var coordinator = AppApprovalCoordinator.shared

    private struct Row: Identifiable {
        let target: AppApprovalTarget
        let status: String
        var id: AppApprovalTarget { target }
    }

    private var rows: [Row] {
        let sessions = coordinator.approvals.sessions.filter { $0.process.isRunning }
        let always = coordinator.approvals.allowsAlways ? coordinator.approvals.always : []
        let targets = Set(always + sessions.map(\.target))
        return targets.sorted { ($0.bundleID ?? "") < ($1.bundleID ?? "") }.map { target in
            let answers = sessions.filter { $0.target == target }
            var parts: [String] = []
            if always.contains(target) { parts.append(String(localized: "Always allowed")) }
            if answers.contains(where: \.allowed) { parts.append(String(localized: "Allowed for a session")) }
            if answers.contains(where: { !$0.allowed }) { parts.append(String(localized: "Not allowed for a session")) }
            return Row(target: target, status: parts.joined(separator: " · "))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem = coordinator.problem {
                Text(problem).font(.callout).foregroundStyle(.red)
                Button("Reset Approved Apps") { coordinator.reset() }.controlSize(.small)
            }
            if coordinator.request != nil {
                AppApprovalView(coordinator: coordinator)
                Divider()
            }
            Toggle("Offer “Always Allow”", isOn: Binding(get: { coordinator.approvals.allowsAlways }, set: { coordinator.setAllowsAlways($0) }))
                .disabled(coordinator.problem != nil)
            Text("When this is off, every permission ends with the agent’s connection. Turning it off removes the apps you always allowed.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Let me return control from a conversation", isOn: Binding(get: { coordinator.approvals.allowsControlReturn }, set: { coordinator.setAllowsControlReturn($0) }))
                .disabled(coordinator.problem != nil)
            Text("An agent can then ask you, in its conversation, to end a pause. Control returns only if you choose it there, for 30 minutes, and never while someone uses this Mac or the Screen Curtain is on. Anyone who can use that conversation can choose it.")
                .font(.caption).foregroundStyle(.secondary)
            if rows.isEmpty {
                Text("No agent has asked for an app yet.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.target.bundleID.map(AppApprovalNames.name) ?? String(localized: "Whole screen, including every app"))
                            .font(.callout)
                        Text(verbatim: row.status).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Ask Again") { coordinator.forget(row.target) }.controlSize(.small)
                }
            }
        }
        .onAppear { coordinator.reload() }
    }
}
