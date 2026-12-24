import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Returns control after the person chose that in their agent's conversation. It trusts nothing the Helper found: every
/// condition is checked here at each step, the last time when control is about to return.
@MainActor
final class ControlReturnCoordinator: ObservableObject {
    static let shared = ControlReturnCoordinator()

    @Published private(set) var isSetUp = false
    /// Only tells the person why the option is off. The protection is that the secret is gone.
    @Published private(set) var endedByWrongNumber = UserDefaults.standard.bool(forKey: wrongNumberKey)

    private static let wrongNumberKey = "controlReturnEndedByWrongNumber"
    private var timer: Timer?
    /// Read once, so replacing the saved secret has no effect while the app runs.
    private var secret: Data?
    private var matching = ControlReturnMatching(now: Date())
    /// The request whose return is still being confirmed.
    private var pending: ControlReturnRequest?

    func start() {
        guard timer == nil else { return }
        if (try? AppApprovalStore.read())?.allowsControlReturn == true {
            secret = ControlReturnSecret.read()
            isSetUp = secret != nil
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - Setting up, in the MacControl window only

    /// Saves the secret once the person has shown that their phone has it.
    func finishSetup(_ newSecret: Data, code: String) -> Bool {
        guard OneTimeCode.isCurrent(code, secret: newSecret, at: Date()), ControlReturnSecret.save(newSecret) else { return false }
        guard AppApprovalCoordinator.shared.setAllowsControlReturn(true) else {
            ControlReturnSecret.delete()
            return false
        }
        secret = newSecret
        isSetUp = true
        matching = ControlReturnMatching(now: Date())
        setEndedByWrongNumber(false)
        return true
    }

    /// After a wrong number too: without the secret, restarting this app gives no second guess.
    func turnOff(wrongNumber: Bool = false) {
        secret = nil
        isSetUp = false
        matching = ControlReturnMatching(now: Date())
        ControlReturnSecret.delete()
        _ = AppApprovalCoordinator.shared.setAllowsControlReturn(false)
        setEndedByWrongNumber(wrongNumber)
    }

    private func setEndedByWrongNumber(_ value: Bool) {
        endedByWrongNumber = value
        UserDefaults.standard.set(value, forKey: Self.wrongNumberKey)
    }

    // MARK: - Requests

    private func check() {
        let handoff = UserHandoffCoordinator.shared
        handoff.pauseWhenLimitEnds()
        if let request = pending {
            guard !handoff.isChanging else { return }
            pending = nil
            reply(to: request, handoff.isPaused ? .problem(.failed) : .returned)
        }
        for request in ControlReturnStore.takeRequests() { handle(request) }
        if let due = matching.due(now: Date()) { reply(to: due.request, .challenge(due.challenge)) }
    }

    private func handle(_ request: ControlReturnRequest) {
        // Only the Helper that made an attempt may go on with it.
        guard ControlReturnClient.isOwnHelper(request.process) else { return reply(to: request, .problem(.untrustedClient)) }
        if request.step == .stop { return matching.stop(request) }
        // One accepted request ends the pause that any others were about.
        if let problem = pending == nil ? problem(with: request) : .pauseChanged {
            matching.stop(request)
            return reply(to: request, .problem(problem))
        }
        guard let secret else { return reply(to: request, .problem(.notSetUp)) }
        guard case .choose(let choice) = request.step else {
            if let problem = matching.begin(request, secret: secret, now: Date()) { reply(to: request, .problem(problem)) }
            return
        }
        switch matching.answer(request, choice: choice, secret: secret, now: Date()) {
        case .next: break
        case .expired: reply(to: request, .problem(.expired))
        case .wrong:
            turnOff(wrongNumber: true)
            reply(to: request, .problem(.wrongNumber))
        case .matched:
            pending = request
            UserHandoffCoordinator.shared.returnControl(limited: true)
        }
    }

    private func problem(with request: ControlReturnRequest) -> ControlReturnProblem? {
        let handoff = UserHandoffCoordinator.shared
        guard let pause = try? UserHandoffStateStore.read() else { return .failed }
        let conditions = ControlReturnConditions(
            isTurnedOn: (try? AppApprovalStore.read())?.allowsControlReturn ?? false,
            pause: pause, askedEpoch: request.epoch,
            pauseIsConfirmed: handoff.isPaused && handoff.isAcknowledged && handoff.holdsInputLock,
            idleSeconds: ControlReturnConditions.currentIdleSeconds(),
            curtainIsOff: !handoff.curtainMayCoverDisplays(),
            screenIsLocked: ControlReturnConditions.screenIsLockedNow(),
            clientIsTrusted: ControlReturnClient.isTrusted(request.process),
            hasOlderHelper: handoff.hasOlderHelper())
        if let problem = conditions.problem { return problem }
        return secret == nil ? .notSetUp : nil
    }

    private func reply(to request: ControlReturnRequest, _ result: ControlReturnReply.Result) {
        try? ControlReturnStore.reply(ControlReturnReply(id: request.id, turn: request.turn, process: request.process, result: result))
    }
}

/// The option under App access.
struct ControlReturnOption: View {
    @ObservedObject private var control = ControlReturnCoordinator.shared
    @ObservedObject private var approvals = AppApprovalCoordinator.shared
    @ObservedObject private var handoff = UserHandoffCoordinator.shared
    @State private var isSettingUp = false

    private var isOn: Bool { approvals.approvals.allowsControlReturn && control.isSetUp }
    /// No agent can take a screenshot with MacControl during a confirmed pause. Other programs still can.
    private var agentsArePaused: Bool { handoff.isPaused && handoff.isAcknowledged }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Let me return control from a conversation", isOn: Binding(get: { isOn }, set: { if $0 { isSettingUp = true } else { control.turnOff() } }))
                .disabled(approvals.problem != nil || (!isOn && !agentsArePaused))
            if !isOn, !agentsArePaused {
                Text("To set this up, first stop queued input, so that no agent can see the code with MacControl.")
                    .font(.caption).foregroundStyle(.orange)
            }
            // The menu has this too, but macOS hides the menu bar icon when the menu bar is full.
            if !handoff.isPaused {
                Button(handoff.isChanging ? "Waiting for MacControl Input…" : "Stop Queued MacControl Input") { handoff.pause() }
                    .disabled(handoff.isChanging)
            }
            if !isOn, control.endedByWrongNumber {
                Text("Turned off because a wrong number was chosen. If that was not you, an agent may have guessed.").font(.caption).foregroundStyle(.red)
            }
            Text("An agent can then ask you, in its conversation, to end a pause. You choose, twice, the number your authenticator app shows. Control returns for 30 minutes, and never while someone uses this Mac or the Screen Curtain is on.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $isSettingUp) { ControlReturnSetup(isPresented: $isSettingUp) }
    }
}

private struct ControlReturnSetup: View {
    @Binding var isPresented: Bool
    @ObservedObject private var handoff = UserHandoffCoordinator.shared
    @State private var secret = ControlReturnSecret.new()
    @State private var code = ""
    @State private var problem: String?
    @State private var showsCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Set Up Your Authenticator App").font(.headline)
            Text("Scan this code with an authenticator app on your phone. Do not photograph it or show it to anyone: whoever has it can return control.")
                .fixedSize(horizontal: false, vertical: true)
            if !showsCode {
                Text("The pause stops only MacControl. Before you show the code, quit every other agent and every program that shares or records your screen.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                Button("Show QR Code") { showsCode = true }
            } else if handoff.isPaused, let secret, let image = Self.image(OneTimeCode.link(secret: secret, account: Host.current().localizedName ?? "Mac")) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 200, height: 200)
                    .frame(maxWidth: .infinity).accessibilityLabel("QR code for your authenticator app")
            }
            if showsCode { TextField("Number shown in the app", text: $code).onSubmit(finish) }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { isPresented = false }
                Button("Turn On", action: finish).keyboardShortcut(.defaultAction).disabled(code.isEmpty || secret == nil)
            }
        }
        .padding(20).frame(width: 380)
        .background(HiddenFromScreenCapture())
        .onChange(of: handoff.isPaused) { _, isPaused in if !isPaused { isPresented = false } }
    }

    private func finish() {
        guard let secret else { return }
        if ControlReturnCoordinator.shared.finishSetup(secret, code: code) {
            isPresented = false
        } else {
            problem = String(localized: "That number did not match, or the code could not be saved. Try the number shown now, and check that your phone sets its time automatically.")
        }
    }

    private static func image(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}

/// Keeps the window that holds it out of screenshots, as far as macOS allows.
private struct HiddenFromScreenCapture: NSViewRepresentable {
    final class Content: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.sharingType = .none
        }
    }

    func makeNSView(context: Context) -> NSView { Content() }
    func updateNSView(_ view: NSView, context: Context) {}
}
