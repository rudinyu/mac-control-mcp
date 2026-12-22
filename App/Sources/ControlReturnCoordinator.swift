import Foundation

/// Returns control after the person chose that in their agent's conversation. It trusts nothing the Helper found: every
/// condition is checked here again, when control is about to return.
@MainActor
final class ControlReturnCoordinator {
    static let shared = ControlReturnCoordinator()

    private var timer: Timer?
    /// The request whose return is still being confirmed.
    private var pending: ControlReturnRequest?

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func check() {
        let handoff = UserHandoffCoordinator.shared
        handoff.pauseWhenLimitEnds()
        if let request = pending {
            guard !handoff.isChanging else { return }
            pending = nil
            reply(to: request, handoff.isPaused ? .failed : nil)
        }
        for request in ControlReturnStore.takeRequests() {
            // One accepted request ends the pause that any others were about.
            if let problem = pending == nil ? problem(with: request) : .pauseChanged {
                reply(to: request, problem)
            } else {
                pending = request
                handoff.returnControl(limited: true)
            }
        }
    }

    private func problem(with request: ControlReturnRequest) -> ControlReturnProblem? {
        let handoff = UserHandoffCoordinator.shared
        guard ControlReturnClient.isOwnHelper(request.process) else { return .untrustedClient }
        guard let pause = try? UserHandoffStateStore.read() else { return .failed }
        return ControlReturnConditions(
            isTurnedOn: (try? AppApprovalStore.read())?.allowsControlReturn ?? false,
            pause: pause, askedEpoch: request.epoch,
            pauseIsConfirmed: handoff.isPaused && handoff.isAcknowledged && handoff.holdsInputLock,
            idleSeconds: ControlReturnConditions.currentIdleSeconds(),
            curtainIsOff: !handoff.curtainMayCoverDisplays(),
            screenIsLocked: ControlReturnConditions.screenIsLockedNow(),
            clientIsTrusted: ControlReturnClient.isTrusted(request.process),
            hasOlderHelper: handoff.hasOlderHelper()).problem
    }

    private func reply(to request: ControlReturnRequest, _ problem: ControlReturnProblem?) {
        try? ControlReturnStore.reply(ControlReturnReply(id: request.id, process: request.process, problem: problem))
    }
}
