import SwiftUI

private struct StatusIcon: View {
    let state: StepState

    var body: some View {
        Group {
            switch state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .notNeeded: Image(systemName: "minus.circle").foregroundStyle(.secondary)
            case .working: ProgressView().controlSize(.small)
            case .needsAction: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            case .unknown: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(state.accessibilityLabel)
    }
}

private struct StepRow<Leading: View, Action: View>: View {
    let title: LocalizedStringKey
    let state: StepState
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let action: () -> Action

    private var detail: String {
        switch state {
        case .unknown: return String(localized: "Checking…")
        case .working(let text), .done(let text), .needsAction(let text), .failed(let text), .notNeeded(let text): return text
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            leading()
            StatusIcon(state: state).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(state.isFailed ? .red : .secondary)
                    .lineLimit(state.isFailed ? 3 : nil)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if state.isFailed {
                    // Errors can be long; keep the row short and let the user copy or read the whole text.
                    HStack(spacing: 8) {
                        Button("Copy Error") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(detail, forType: .string)
                        }
                        Button("Show Log") { NSWorkspace.shared.open(SetupModel.setupLog) }
                    }
                    .controlSize(.small)
                }
            }
            Spacer()
            action()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

extension StepRow where Leading == EmptyView {
    init(title: LocalizedStringKey, state: StepState, @ViewBuilder action: @escaping () -> Action) {
        self.init(title: title, state: state, leading: { EmptyView() }, action: action)
    }
}

private struct SectionTitle: View {
    let text: LocalizedStringKey
    var body: some View {
        Text(text).font(.title3.weight(.semibold)).padding(.leading, 2).accessibilityAddTraits(.isHeader)
    }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    @State private var confirmHostExec = false
    @State private var confirmManagedAppAccess = false
    @State private var clientToDisconnect: Client?
    @State private var confirmRemove = false
    @State private var showPermissions = true
    @State private var userToggledPermissions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            UserHandoffBanner()
            if !model.staleClients.isEmpty { applyBanner }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: "Setup")
                        GroupBox { steps.padding(6) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            userToggledPermissions = true
                            withAnimation { showPermissions.toggle() }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: showPermissions ? "chevron.down" : "chevron.right")
                                    .font(.callout.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                                SectionTitle(text: "Permissions")
                                if !showPermissions {
                                    Text(collapsedPermissionsHint)
                                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 6)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(showPermissions ? "Hides the permission steps" : "Shows the permission steps")
                        if showPermissions { GroupBox { permissions.padding(6) } }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: "App access")
                        GroupBox { appAccessPolicy.padding(6) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: "Sandbox settings")
                        GroupBox { settings.padding(6) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: "Help")
                        GroupBox { help.padding(6) }
                    }
                    if !model.manualCommands.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            SectionTitle(text: "Run these commands in Terminal")
                            GroupBox {
                                Text(model.manualCommands.joined(separator: "\n"))
                                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                            }
                        }
                    }
                    if !model.log.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            SectionTitle(text: "Activity")
                            GroupBox {
                                Text(model.log.suffix(40).joined(separator: "\n"))
                                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(minWidth: 640, minHeight: 640)
        // Once everything works, the permission steps are no longer needed every time; the user can still open them.
        .onChange(of: model.summary.level) { _, _ in updatePermissionsDefault() }
        .onChange(of: model.helperPermissions) { _, _ in updatePermissionsDefault() }
        .onAppear { updatePermissionsDefault() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        // The client is handed to the buttons, so dismissing the alert cannot clear it before they run.
        .alert("Disconnect this client?", isPresented: Binding(
            get: { clientToDisconnect != nil }, set: { if !$0 { clientToDisconnect = nil } }
        ), presenting: clientToDisconnect) { client in
            Button("Disconnect \(client.rawValue)", role: .destructive) { Task { await model.setEnabled(client, false) } }
            Button("Cancel", role: .cancel) {}
        } message: { client in
            Text("This removes mac-control and mac-exec from \(client.rawValue). You can turn it on again at any time.")
        }
        .alert("Remove MacControl from this Mac?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { Task { await model.removeEverything() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This disconnects every client, deletes the sandbox (MacControl's Linux VM, or the sandbox image in your own Docker or in Apple container), the downloaded tools, and the standalone MacControlHelper.app. It resets MacControl's settings and permissions. Your workspace, your logs, your own Docker, and Apple container stay. Afterwards, move MacControl to the Trash.")
        }
        .alert("Allow commands outside the sandbox?", isPresented: $confirmHostExec) {
            Button("Allow host_exec", role: .destructive) { model.allowHost = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("host_exec runs commands directly on this Mac with all of your permissions. It can read and change any of your files. Only allow it if you need macOS programs, and read every command in the approval prompt before allowing it.")
        }
        .alert("Enable Managed App Access?", isPresented: $confirmManagedAppAccess) {
            Button("Enable Managed Policy", role: .destructive) {
                model.enableManagedAppAccessPolicyAfterConfirmation()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Managed mode stays active after you enable it here. You can edit grants, but this window has no switch back to asking. Unlisted apps fail closed, and all grants start denied until you select them.")
        }
    }

    // MARK: Header

    private var summaryIcon: (String, Color) {
        switch model.summary.level {
        case .ready: return ("checkmark.seal.fill", .green)
        case .working: return ("hourglass", .secondary)
        case .needsAction: return ("exclamationmark.circle.fill", .orange)
        case .failed: return ("xmark.octagon.fill", .red)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("MacControl").font(.title2.bold())
                HStack(spacing: 6) {
                    Image(systemName: summaryIcon.0).foregroundStyle(summaryIcon.1).accessibilityHidden(true)
                    Text(model.summary.text).font(.callout)
                }
                .accessibilityElement(children: .combine)
                if let update = model.availableUpdate {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue).accessibilityHidden(true)
                        Text("Version \(update.version) is available.").font(.callout)
                        Button("Download") { NSWorkspace.shared.open(update.page) }.controlSize(.small)
                    }
                    Text("To update, quit MacControl, drag the new version into Applications, and open it again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let message = model.oldServersMessage {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                        Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer()
            if model.summary.level == .ready || !model.summary.setUpHelps {
                Button("Check Again") { Task { await model.refresh() } }
                    .controlSize(.large)
                    .disabled(model.busy)
            } else {
                Button {
                    Task { await model.setUpEverything() }
                } label: {
                    Text(model.busy ? "Setting up…" : "Set Up").frame(minWidth: 90)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.busy || !model.hasChecked || model.isTranslocated)
            }
        }
        .padding(16)
    }

    private var applyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange).accessibilityHidden(true)
            Text("Settings changed. \(ListFormatter.localizedString(byJoining: model.staleClients.map(\.rawValue).sorted())) still use the old settings.")
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Apply") { Task { await model.applySettings() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy || !model.location.isDone)
                .help(model.location.isDone ? "" : "Move MacControl to Applications first.")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: Sections

    private var steps: some View {
        VStack(alignment: .leading, spacing: 4) {
            StepRow(title: "Location", state: model.location) {
                if model.isTranslocated {
                    Button("Quit MacControl") { NSApp.terminate(nil) }
                } else if case .needsAction = model.location {
                    Button("Move to Applications") { model.moveToApplications() }
                }
            }
            Divider()
            if model.detectedClients.isEmpty && model.hasChecked {
                StepRow(title: "Clients", state: .needsAction(String(localized: "Install Claude Desktop, Claude Code, or Codex, then reopen this window."))) { EmptyView() }
            }
            ForEach(model.detectedClients) { client in
                StepRow(title: LocalizedStringKey(client.rawValue), state: model.clients[client]!, leading: {
                    Toggle(String(localized: "Connect \(client.rawValue)"), isOn: Binding(
                        get: { model.isEnabled(client) },
                        // Turning a client off removes its servers, so ask first; a misclick should not disconnect it.
                        set: { on in if on { Task { await model.setEnabled(client, true) } } else { clientToDisconnect = client } }
                    ))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).disabled(model.busy)
                }) {
                    if model.isEnabled(client), case .needsAction = model.clients[client]!, !model.staleClients.contains(client) {
                        Button("Connect") { Task { await model.connect(client) } }.disabled(model.busy)
                    } else if !model.isEnabled(client), model.stillConnected.contains(client) {
                        Button("Disconnect") { Task { await model.disconnect(client) } }.disabled(model.busy)
                    } else if case .failed = model.clients[client]! {
                        Button("Retry") { Task { await model.connect(client) } }.disabled(model.busy)
                    }
                }
            }
            Divider()
            StepRow(title: "Sandbox", state: model.runtime) {
                if case .needsAction = model.runtime {
                    Button("Install") { Task { await model.setUpRuntime(); await model.checkRuntime() } }.disabled(model.busy)
                } else if model.canControlVM {
                    let apple = model.runtimeChoice == .appleContainer
                    if model.vmRunning {
                        Button(apple ? LocalizedStringKey("Stop") : "Stop VM") { Task { await model.stopVM() } }.disabled(model.busy)
                            .help("Frees its memory. It starts again by itself when an agent needs it.")
                    } else {
                        Button(apple ? LocalizedStringKey("Start") : "Start VM") { Task { await model.startVM() } }.disabled(model.busy)
                    }
                }
            }
            if model.canControlVM, model.enableExec {
                VStack(alignment: .leading, spacing: 2) {
                    if let detail = model.vmDetail { Text(detail) }
                    if model.runtimeChoice == .managedColima {
                        Text("macOS may say that “colima” can run in the background. That is this VM.")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
            }
            StepRow(title: "Sandbox environment", state: model.image) {
                if case .needsAction = model.image {
                    Button("Build") { Task { await model.setUpImage() } }.disabled(model.busy)
                } else if case .failed = model.image {
                    Button("Retry") { Task { await model.setUpImage() } }.disabled(model.busy)
                }
            }
        }
    }

    // Open while something needs doing, collapsed once everything works, unless the user chose otherwise.
    private func updatePermissionsDefault() {
        if !userToggledPermissions { showPermissions = model.summary.level != .ready || model.helperPermissionsMissing }
    }

    private var collapsedPermissionsHint: String {
        guard model.needsHelperPermissions, let state = model.helperPermissions else {
            // Only terminal clients are on, and MacControl cannot check a terminal app's permissions.
            return String(localized: "Set in System Settings. Confirm with mac_status.")
        }
        return state.complete ? String(localized: "MacControlHelper is allowed.")
                              : String(localized: "MacControlHelper still needs permissions.")
    }

    private var paneButtons: some View {
        HStack {
            Button(model.accessibilityPaneName) { model.openPrivacyPane(.accessibility) }
            Button("Screen Recording") { model.openPrivacyPane(.screenRecording) }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("macOS asks you to turn these on yourself; no app can turn them on for you. Turn on \(model.accessibilityPaneName) and Screen & System Audio Recording for:")
                .fixedSize(horizontal: false, vertical: true)
            if model.needsHelperPermissions {
                let granted = model.helperPermissions?.complete == true
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: granted ? "checkmark.circle.fill" : "hand.raised.fill")
                        .foregroundStyle(granted ? .green : .blue).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MacControlHelper").font(.headline)
                        Text("Standalone helper for Claude Desktop and the Codex app's mac-control server.").font(.callout).foregroundStyle(.secondary)
                        if granted, model.helperGrantedThisRun {
                            Text("Quit and reopen Claude Desktop or the Codex app so it uses these permissions.")
                                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        if let state = model.helperPermissions {
                            HStack(spacing: 12) {
                                Label(model.accessibilityPaneName, systemImage: state.accessibility ? "checkmark" : "xmark")
                                Label("Screen Recording", systemImage: state.screenRecording ? "checkmark" : "xmark")
                            }
                            .font(.callout).foregroundStyle(.secondary)
                        }
                        if !granted {
                            Text("If MacControlHelper.app isn't listed under this section, click + and choose ~/Library/Application Support/MacControl/MacControlHelper.app.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if !granted {
                        Button("Ask macOS") { Task { await model.requestHelperPermissions() } }.disabled(model.busy)
                            .help("Asks macOS to request these permissions. You must approve each one in System Settings; if MacControlHelper.app isn't listed, add it there with +.")
                    }
                    paneButtons
                }
                .accessibilityElement(children: .contain)
            }
            helperScreenRecordingRow
            let terminalClients = model.enabledClients.filter { $0 != .claudeDesktop }
            if !terminalClients.isEmpty {
                // MacControl cannot read a terminal app's permissions, so this row is information, not a to-do.
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "terminal").foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(ListFormatter.localizedString(byJoining: terminalClients.map(\.rawValue))) in a terminal").font(.headline)
                        Text("Uses your terminal app's permissions (Terminal, iTerm2, …), which MacControl cannot check. After turning them on, quit and reopen the terminal app; to confirm, ask the agent to call mac_status.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    paneButtons
                }
                .accessibilityElement(children: .contain)
            }
            if model.enabledClients.isEmpty {
                Text("No client is turned on.").foregroundStyle(.secondary)
            } else {
                // Prompts that name a client itself have confused people into thinking mac-control needs them.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("A prompt that names Claude, ChatGPT, or Codex itself is for that app's own features; mac-control does not need it.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Learn More") { model.openWeb("https://github.com/rudinyu/mac-control-mcp/blob/main/docs/APP.md#permissions") }
                        .buttonStyle(.link).font(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var helperScreenRecordingRow: some View {
        let granted = model.helperPermissions?.screenRecording == true
        let macControlRequestAttempted = model.macControlScreenRecordingRequestAttempted
        let helperRequestAttempted = model.helperScreenRecordingRequestAttempted
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: granted ? "checkmark.circle.fill" : "hand.raised.fill")
                    .foregroundStyle(granted ? .green : .blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("For Capture Screenshot and desktop MCP hosts").font(.headline)
                    Text("MacControl.app uses Screen & System Audio Recording for Capture Screenshot. Desktop MCP apps use MacControlHelper.app for capture; terminal clients use the terminal app's permissions. Turn on each app's switch in System Settings.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Label("MacControlHelper capture preflight status", systemImage: granted ? "checkmark" : "xmark")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if macControlRequestAttempted, !helperRequestAttempted {
                Text("Finish the MacControl.app permission prompt and turn on its switch in System Settings before pressing Continue to request MacControlHelper.app.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if helperRequestAttempted {
                Text("In Screen & System Audio Recording, turn on the switches for MacControl.app and the standalone MacControlHelper.app if they are listed. If either app is missing, click + below the list and add MacControl.app from Applications or MacControlHelper.app from ~/Library/Application Support/MacControl. Use Show Helper in Finder to reveal the helper.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !macControlRequestAttempted {
                    Button("Request MacControl Screen Recording") { model.requestMacControlScreenRecording() }
                        .disabled(model.busy)
                } else if !helperRequestAttempted {
                    Button("Continue to Request MacControlHelper Screen Recording") { Task { await model.requestHelperScreenRecording() } }
                        .disabled(model.busy)
                }
                Button("Open Screen & System Audio Recording Settings…") {
                    model.openPrivacyPane(.screenRecording)
                }
                if helperRequestAttempted {
                    Button("Show Helper in Finder") { model.revealHelperApp() }
                }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Version \(model.version)").foregroundStyle(.secondary)
                Spacer()
                Button("Release Notes") { model.openWeb("https://github.com/rudinyu/mac-control-mcp/releases") }
                Button("Guide") { model.openWeb("https://github.com/rudinyu/mac-control-mcp/blob/main/docs/APP.md") }
            }
            HStack {
                Button("Open Workspace") { model.reveal(model.workspace) }.disabled(!model.enableExec)
                Button("Command Log") { model.openLog(SetupModel.auditLog) }
                    .help("Every sandbox and host_exec command, with its result.")
                Button("Setup Log") { model.openLog(SetupModel.setupLog) }
                Spacer()
                Menu {
                    Button("Remove from This Mac…", role: .destructive) { confirmRemove = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.busy)
                .help("More")
                .accessibilityLabel("More")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $model.enableExec) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Run commands in a sandbox (mac-exec)")
                    Text("Gives agents a Linux sandbox for running commands and working with files.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Workspace:")
                Text(model.workspacePath).font(.system(.body, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Choose…") { model.chooseWorkspace() }
            }
            .disabled(!model.enableExec)
            if let problem = model.workspaceProblem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Toggle(isOn: Binding(
                    get: { model.allowHost },
                    set: { on in if on { confirmHostExec = true } else { model.allowHost = false } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow host_exec")
                        Text("Runs commands directly on this Mac, outside the sandbox, with all of your permissions.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!model.enableExec)
            Text("After a change, an Apply button appears at the top to update the clients.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appAccessPolicy: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(appAccessPolicyModeTitle).font(.headline)
                    Text(appAccessPolicyModeDetail)
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !isAskingBeforeAppUse {
                Button("Refresh Apps") { model.refreshAppAccessPolicyApps() }
                    .help("Lists currently running regular apps. Configured bundle IDs remain listed when their app is not running.")
                }
            }

            if isAskingBeforeAppUse {
                AppApprovalList()
                Button("Enable Managed Policy…") { confirmManagedAppAccess = true }
                    .controlSize(.small)
            }

            if case .unavailable = model.appAccessPolicyState {
                Label("Policy unavailable; policy-controlled actions fail closed.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red)
            }

            if isAskingBeforeAppUse {
                EmptyView()
            } else if !model.appAccessPolicyEntries.isEmpty {
                appAccessGrantHeaders
                ForEach(model.appAccessPolicyEntries) { entry in
                    appAccessGrantRow(entry)
                    if entry.id != model.appAccessPolicyEntries.last?.id { Divider() }
                }
            } else {
                Text("No apps listed yet. Refresh Apps to list regular apps that are running.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if let error = model.appAccessPolicySaveError {
                Text(error).font(.callout).foregroundStyle(.red)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appAccessPolicyModeTitle: String {
        switch model.appAccessPolicyState {
        case .legacy: String(localized: "Ask before each app")
        case .managed: String(localized: "Managed mode")
        case .unavailable: String(localized: "Policy unavailable")
        }
    }

    private var appAccessPolicyModeDetail: String {
        switch model.appAccessPolicyState {
        case .legacy:
            String(localized: "Agents need your permission the first time they use an app or the whole screen.")
        case .managed:
            String(localized: "Managed mode stays active. You can edit grants here, but this window has no switch back to asking. Apps without selected grants are denied.")
        case .unavailable:
            String(localized: "The policy could not be safely loaded. Policy-controlled actions are denied.")
        }
    }

    private var isAskingBeforeAppUse: Bool {
        if case .legacy = model.appAccessPolicyState { return true }
        return false
    }

    private var isManagedAppAccessPolicy: Bool {
        if case .managed = model.appAccessPolicyState { return true }
        return false
    }

    private var appAccessGrantHeaders: some View {
        HStack(spacing: 8) {
            Text("App / bundle ID").frame(maxWidth: .infinity, alignment: .leading)
            Text("Observe").frame(width: 108, alignment: .leading)
            Text("Background").frame(width: 122, alignment: .leading)
            Text("Foreground").frame(width: 122, alignment: .leading)
        }
        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func appAccessGrantRow(_ entry: AppAccessPolicyAppEntry) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.displayName).font(.callout)
                    if !entry.isRunning {
                        Text("Not running").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(entry.bundleIdentifier)
                    .font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            appAccessGrantToggle("Observe", operation: .observation,
                                 isAllowed: entry.grants.observation, entry: entry)
            appAccessGrantToggle("Background", operation: .backgroundInput,
                                 isAllowed: entry.grants.backgroundInput, entry: entry)
            appAccessGrantToggle("Foreground", operation: .foregroundInput,
                                 isAllowed: entry.grants.foregroundInput, entry: entry)
        }
        .padding(.vertical, 3)
    }

    private func appAccessGrantToggle(_ title: LocalizedStringKey,
                                      operation: AppAccessPolicyOperation,
                                      isAllowed: Bool,
                                      entry: AppAccessPolicyAppEntry) -> some View {
        Toggle(title, isOn: Binding(
            get: { isAllowed },
            set: { model.setAppAccessGrant(operation, for: entry.bundleIdentifier, allowed: $0) }
        ))
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .frame(width: operation == .observation ? 108 : 122, alignment: .leading)
        .disabled(!isManagedAppAccessPolicy)
        .help("Changes this grant for \(entry.bundleIdentifier).")
    }
}
