import Foundation
import Darwin

private var failures = 0

private func check(_ name: String, _ passed: Bool) {
    if passed { print("ok   \(name)") }
    else { failures += 1; print("FAIL \(name)") }
}

@main
private enum CurtainStateTests {
    private static func runIndependentClient(arguments: [String], timeout: TimeInterval) throws -> Int32? {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0],
                             relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .standardizedFileURL
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        try process.run()

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        guard !process.isRunning else {
            process.terminate()
            let terminateDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning, Date() < terminateDeadline { usleep(10_000) }
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                let killDeadline = Date().addingTimeInterval(0.5)
                while process.isRunning, Date() < killDeadline { usleep(10_000) }
            }
            return nil
        }
        return process.terminationStatus
    }

    private static func runIPCChildMode() -> Int32 {
        let arguments = CommandLine.arguments
        guard arguments.count == 7,
              let ownerPID = Int32(arguments[4]),
              let ownerStartedAt = Double(arguments[5]),
              let timestamp = Double(arguments[6]) else {
            fputs("invalid IPC child arguments\n", stderr)
            return 2
        }
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let coordinatorID = arguments[3]
        let now = Date(timeIntervalSince1970: timestamp)
        do {
            guard let publication = try CurtainIPCStore.readPublication(at: root, now: now),
                  publication.phase == .off,
                  publication.ownerPID == ownerPID,
                  abs(publication.ownerStartedAt - ownerStartedAt) <= 0.000001,
                  publication.coordinatorID == coordinatorID,
                  CurtainPublicationOwnerDecision.evaluate(
                    publication,
                    running: [CurtainProcessIdentity(pid: ownerPID, startedAt: ownerStartedAt)]) == .currentCoordinator else {
                fputs("child did not read the matching off publication\n", stderr)
                return 1
            }
            let deadline = try CurtainIPCStore.writeEnableRequest(coordinatorID: coordinatorID, at: root, now: now)
            guard abs(deadline.timeIntervalSince(now) - CurtainIPCStore.lifetimeSeconds) < 0.000001 else {
                fputs("child wrote an unexpected request deadline\n", stderr)
                return 1
            }
            return 0
        } catch {
            fputs("IPC child failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "--curtain-ipc-child" {
            exit(runIPCChildMode())
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("curtain-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("curtain-state")
        let now = Date()
        func phase(at time: Date = now) -> CurtainPhase { CurtainStateStore.reading(at: file, now: time).phase }
        func writeRaw(_ text: String) throws {
            try Data(text.utf8).write(to: file)
            check("raw marker permissions secured", chmod(file.path, mode_t(0o600)) == 0)
        }

        check("missing marker means off", phase() == .off)
        try CurtainStateStore.write(.preparing, at: file, now: now)
        check("preparing marker round trips", phase() == .preparing)
        try CurtainStateStore.write(.active, at: file, now: now)
        check("active marker round trips", phase() == .active)
        check("active curtain allows AX", phase().allowsAccessibility)
        check("active curtain blocks desktop input", phase().blocksDesktopInput)

        let late = now.addingTimeInterval(CurtainStateStore.staleAfterSeconds + 1)
        check("unconfirmed active marker is a fault", phase(at: late) == .fault)
        check("stale reading keeps the recorded phase",
              CurtainStateStore.reading(at: file, now: late) == CurtainReading(recorded: .active, stale: true))
        check("stale curtain refuses AX", !phase(at: late).allowsAccessibility)
        check("marker within the limit is trusted",
              phase(at: now.addingTimeInterval(CurtainStateStore.staleAfterSeconds - 1)) == .active)
        check("marker far in the future is a fault", phase(at: now.addingTimeInterval(-60)) == .fault)

        try CurtainStateStore.write(.fault, at: file, now: now)
        check("an old fault stays a recorded fault",
              CurtainStateStore.reading(at: file, now: late).recorded == .fault)
        try CurtainStateStore.write(.releasing, at: file, now: now)
        check("unconfirmed releasing marker is a fault", phase(at: late) == .fault)
        try writeRaw("active\ninf\n")
        check("active marker with an infinite time is a fault", phase() == .fault)

        try CurtainStateStore.write(.off, at: file, now: now)
        check("off marker round trips", phase() == .off)
        check("off is written as a bare phase that older servers read",
              (try? String(contentsOf: file, encoding: .utf8)) == "off\n")
        check("off needs no confirmation", phase(at: late) == .off)

        let appSupportDirectory = directory.appendingPathComponent("Application Support/MacControl", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try CurtainStateStore.write(.off, at: appSupportDirectory.appendingPathComponent("curtain-state"), now: now)
        let appSupportMode = (try FileManager.default.attributesOfItem(atPath: appSupportDirectory.path)[.posixPermissions] as? NSNumber)?.intValue
        check("owner marker preserves existing 0755 app support directory", appSupportMode == 0o755)

        let ipcRoot = directory.appendingPathComponent("darwin-user", isDirectory: true)
        try FileManager.default.createDirectory(at: ipcRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        check("missing IPC child has no publication", try CurtainIPCStore.readPublication(at: ipcRoot, now: now) == nil)
        let coordinatorID = UUID().uuidString
        try CurtainIPCStore.publish(.off, coordinatorID: coordinatorID, ownerStartedAt: now.timeIntervalSince1970,
                                    ownerPID: getpid(), at: ipcRoot, now: now)
        guard let ipcDirectory = try CurtainIPCStore.directoryURL(baseDirectory: ipcRoot) else {
            throw NSError(domain: "CurtainStateTests", code: 1)
        }
        let ipcDirectoryMode = (try FileManager.default.attributesOfItem(atPath: ipcDirectory.path)[.posixPermissions] as? NSNumber)?.intValue
        check("IPC child uses private 0700 permissions", ipcDirectoryMode == 0o700)
        let publicationFile = ipcDirectory.appendingPathComponent("status")
        let publicationMode = (try FileManager.default.attributesOfItem(atPath: publicationFile.path)[.posixPermissions] as? NSNumber)?.intValue
        check("IPC publication uses private 0600 permissions", publicationMode == 0o600)
        let publication = try CurtainIPCStore.readPublication(at: ipcRoot, now: now)
        check("off publication round trips its process and epoch",
              publication?.phase == .off && publication?.ownerPID == getpid()
                && publication?.coordinatorID == coordinatorID
                && abs((publication?.ownerStartedAt ?? 0) - now.timeIntervalSince1970) < 0.00001)
        try CurtainIPCStore.publish(.active, coordinatorID: coordinatorID, ownerStartedAt: now.timeIntervalSince1970,
                                    ownerPID: getpid(), at: ipcRoot, now: now)
        check("active publication becomes stale after missed heartbeats",
              try CurtainIPCStore.readPublication(at: ipcRoot,
                                                  now: now.addingTimeInterval(CurtainStateStore.staleAfterSeconds + 1))?.phase == .fault)

        check("unsafe IPC child mode set", chmod(ipcDirectory.path, mode_t(0o755)) == 0)
        let rejectedChildRead = try? CurtainIPCStore.readPublication(at: ipcRoot, now: now)
        let childModeAfterRead = (try FileManager.default.attributesOfItem(atPath: ipcDirectory.path)[.posixPermissions] as? NSNumber)?.intValue
        check("unsafe existing IPC child is rejected without chmod", rejectedChildRead == nil && childModeAfterRead == 0o755)
        check("IPC child can be restored to its private mode", chmod(ipcDirectory.path, mode_t(0o700)) == 0)
        check("unsafe publication mode set", chmod(publicationFile.path, mode_t(0o644)) == 0)
        let rejectedPublicationRead = try? CurtainIPCStore.readPublication(at: ipcRoot, now: now)
        let publicationModeAfterRead = (try FileManager.default.attributesOfItem(atPath: publicationFile.path)[.posixPermissions] as? NSNumber)?.intValue
        check("unsafe publication file mode is rejected without chmod",
              rejectedPublicationRead == nil && publicationModeAfterRead == 0o644)
        check("publication permissions can be restored for remaining checks", chmod(publicationFile.path, mode_t(0o600)) == 0)
        check("publication symlink is rejected", unlink(publicationFile.path) == 0
              && symlink("/dev/null", publicationFile.path) == 0
              && (try? CurtainIPCStore.readPublication(at: ipcRoot, now: now)) == nil)
        check("status reader rejects a FIFO without blocking", unlink(publicationFile.path) == 0
              && mkfifo(publicationFile.path, mode_t(0o600)) == 0
              && (try? CurtainIPCStore.readPublication(at: ipcRoot, now: now)) == nil)
        check("test FIFO removed", unlink(publicationFile.path) == 0)

        let processPublication = CurtainPublication(
            reading: CurtainReading(recorded: .off, stale: false), ownerPID: 7001,
            ownerStartedAt: 1_000, coordinatorID: coordinatorID)
        check("matching PID and launch date identify current coordinator",
              CurtainPublicationOwnerDecision.evaluate(processPublication,
                  running: [CurtainProcessIdentity(pid: 7001, startedAt: 1_000)]) == .currentCoordinator)
        check("same PID with a new launch date is rejected",
              CurtainPublicationOwnerDecision.evaluate(processPublication,
                  running: [CurtainProcessIdentity(pid: 7001, startedAt: 1_001)]) == .replacedCoordinatorWhileAppRuns)
        check("old off publication with a different running MacControl PID is rejected",
              CurtainPublicationOwnerDecision.evaluate(processPublication,
                  running: [CurtainProcessIdentity(pid: 7002, startedAt: 2_000)]) == .replacedCoordinatorWhileAppRuns)
        check("duplicate MacControl owners are rejected even when one matches",
              CurtainPublicationOwnerDecision.evaluate(processPublication,
                  running: [CurtainProcessIdentity(pid: 7001, startedAt: 1_000),
                            CurtainProcessIdentity(pid: 7002, startedAt: 2_000)]) == .replacedCoordinatorWhileAppRuns)
        check("off publication with no MacControl process tolerates unrelated PID reuse",
              CurtainPublicationOwnerDecision.evaluate(processPublication, running: []) == .coordinatorExitedWhileOff)
        check("no host and no publication remains off-ready",
              CurtainPublicationOwnerDecision.evaluate(nil, running: []) == .noPublicationAndNoCoordinator)
        check("old host without transport is rejected",
              CurtainPublicationOwnerDecision.evaluate(nil,
                  running: [CurtainProcessIdentity(pid: 7002, startedAt: 2_000)]) == .noPublicationWhileCoordinatorRuns)

        let crossProcessRoot = directory.appendingPathComponent("independent-process-darwin-user", isDirectory: true)
        try FileManager.default.createDirectory(at: crossProcessRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let crossProcessID = UUID().uuidString
        let fixturePID: pid_t = 73142
        let fixtureStart = 1_234_567.25
        let crossProcessNow = Date(timeIntervalSince1970: 1_700_000_000.1234567)
        try CurtainIPCStore.publish(.off, coordinatorID: crossProcessID, ownerStartedAt: fixtureStart,
                                    ownerPID: fixturePID, at: crossProcessRoot, now: crossProcessNow)
        let childExit = try runIndependentClient(
            arguments: ["--curtain-ipc-child", crossProcessRoot.path, crossProcessID,
                        String(fixturePID), String(fixtureStart), String(crossProcessNow.timeIntervalSince1970)],
            timeout: 3)
        check("separate process reads fixture owner and writes request before timeout", childExit == 0)
        let parentConsumedDeadline = try CurtainIPCStore.consumeEnableRequest(
            coordinatorID: crossProcessID, at: crossProcessRoot, now: crossProcessNow)
        check("parent consumes the child request with the fixture epoch",
              parentConsumedDeadline.map {
                  abs($0.timeIntervalSince(crossProcessNow) - CurtainIPCStore.lifetimeSeconds) < 0.000001
              } == true)
        check("parent alone consumes the request once",
              try CurtainIPCStore.consumeEnableRequest(coordinatorID: crossProcessID,
                                                       at: crossProcessRoot, now: crossProcessNow) == nil)

        let rootModeBefore = (try FileManager.default.attributesOfItem(atPath: ipcRoot.path)[.posixPermissions] as? NSNumber)?.intValue
        check("0755 system root is accepted", rootModeBefore == 0o755)
        check("world-writable coordination root is rejected", chmod(ipcRoot.path, mode_t(0o777)) == 0
              && (try? CurtainIPCStore.readPublication(at: ipcRoot, now: now)) == nil)
        check("unsafe-root rejection does not chmod the root", (try FileManager.default.attributesOfItem(atPath: ipcRoot.path)[.posixPermissions] as? NSNumber)?.intValue == 0o777)
        check("coordination root can be restored for remaining checks", chmod(ipcRoot.path, mode_t(0o755)) == 0)
        let linkedRoot = directory.appendingPathComponent("linked-darwin-user", isDirectory: true)
        check("symlink coordination root is rejected", symlink(ipcRoot.path, linkedRoot.path) == 0
              && (try? CurtainIPCStore.readPublication(at: linkedRoot, now: now)) == nil
              && unlink(linkedRoot.path) == 0)

        let requestExpiry = try CurtainIPCStore.writeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now)
        check("enable request has a short expiry",
              abs(requestExpiry.timeIntervalSince(now) - CurtainIPCStore.lifetimeSeconds) < 0.00001)
        let consumedRequest = try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now)
        check("fresh enable request is consumed", consumedRequest != nil)
        check("enable request can only be consumed once",
              try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now) == nil)
        let roundingNow = Date(timeIntervalSince1970: 1_000_000.1234567)
        try CurtainIPCStore.writeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: roundingNow)
        check("sub-microsecond request time does not round into the future",
              try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot,
                                                       now: roundingNow) != nil)
        try CurtainIPCStore.writeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now)
        check("stale enable request is discarded",
              try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot,
                                                       now: now.addingTimeInterval(CurtainIPCStore.lifetimeSeconds + 1)) == nil)
        try CurtainIPCStore.writeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now.addingTimeInterval(1))
        check("future enable request is discarded",
              try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now) == nil)
        try CurtainIPCStore.writeEnableRequest(coordinatorID: UUID().uuidString, at: ipcRoot, now: now)
        check("request from a previous coordinator epoch is discarded",
              try CurtainIPCStore.consumeEnableRequest(coordinatorID: coordinatorID, at: ipcRoot, now: now) == nil)

        try writeRaw("active\n")
        check("active marker without a time is a fault", phase() == .fault)
        try writeRaw("active\nsoon\n")
        check("active marker with a bad time is a fault", phase() == .fault)
        try writeRaw("unexpected\n")
        check("invalid marker fails closed", phase() == .fault)

        func evaluate(_ recorded: CurtainPhase, stale: Bool = false, locked: Bool = false,
                      _ coverage: CurtainCoverage) -> CurtainPhase {
            CurtainCheck.evaluate(CurtainReading(recorded: recorded, stale: stale), sessionLocked: locked,
                                  coverage: coverage).phase
        }
        check("off without panels is off", evaluate(.off, .none) == .off)
        check("off written while panels show is a fault", evaluate(.off, .full) == .fault)
        check("off written while some panels show is a fault", evaluate(.off, .partial) == .fault)
        check("active covering every display is active", evaluate(.active, .full) == .active)
        check("active missing a display is a fault", evaluate(.active, .partial) == .fault)
        check("active without panels is a fault", evaluate(.active, .none) == .fault)
        check("locked session trusts active without panels", evaluate(.active, locked: true, .none) == .active)
        check("locked session still refuses a stale marker", evaluate(.active, stale: true, locked: true, .none) == .fault)
        check("off is a fault when windows cannot be listed", evaluate(.off, .unknown) == .fault)
        check("active is a fault when windows cannot be listed", evaluate(.active, .unknown) == .fault)
        check("preparing stays preparing", evaluate(.preparing, .partial) == .preparing)
        check("releasing stays releasing", evaluate(.releasing, .none) == .releasing)
        check("a recorded fault stays a fault without a problem",
              CurtainCheck.evaluate(CurtainReading(recorded: .fault, stale: true), sessionLocked: false, coverage: .none)
                == CurtainCheck(phase: .fault, problem: nil))
        check("a forged off names the panels",
              CurtainCheck.evaluate(CurtainReading(recorded: .off, stale: false), sessionLocked: false, coverage: .full)
                .problem?.contains("still on the displays") == true)

        var mismatch = CurtainMismatchWait()
        let uncovered = CurtainCheck(phase: .fault, problem: "not covered")
        check("a mismatch while the curtain goes up is given time", mismatch.shouldWait(uncovered, at: 10)
            && mismatch.shouldWait(uncovered, at: 10.9))
        check("a mismatch that lasts is reported", !mismatch.shouldWait(uncovered, at: 11))
        check("a covered display ends the wait", !mismatch.shouldWait(CurtainCheck(phase: .active, problem: nil), at: 11.1))
        check("a later mismatch gets its own time", mismatch.shouldWait(uncovered, at: 20))
        check("a fault that the app recorded is reported at once",
              !mismatch.shouldWait(CurtainCheck(phase: .fault, problem: nil), at: 20.1))

        var hold = EscapeHold()
        check("Escape that was not pressed restores nothing", !hold.isHeld(at: 100) && !hold.completes(at: 100))
        hold.press(at: 100)
        check("a short press restores nothing", hold.isHeld(at: 101.9) && !hold.completes(at: 101.9))
        hold.press(at: 101.5)
        check("a repeated press does not start again", hold.completes(at: 102))
        check("a press whose release is lost is forgotten", !hold.isHeld(at: 115) && !hold.completes(at: 115))
        hold.release()
        check("a release ends the hold", !hold.isHeld(at: 102) && !hold.completes(at: 102))
        hold.press(at: 200)
        check("a later press counts from its own start", !hold.completes(at: 201) && hold.completes(at: 202))

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func decide(_ age: TimeInterval, armed: TimeInterval = 0, shortcut: TimeInterval = -100, at now: TimeInterval = 10) -> LocalUseDecision {
            LocalUseDecision.decide(now: t0.addingTimeInterval(now), armedAt: t0.addingTimeInterval(armed),
                                    inputAge: age, lastShortcutAt: t0.addingTimeInterval(shortcut))
        }
        check("input before the grace ended waits", decide(11) == .wait)
        check("input after the grace locks", decide(1) == .lock)
        check("input just seen waits for the shortcut", decide(0.1) == .wait)
        check("input next to the shortcut is let through", decide(1, shortcut: 9.2) == .ignoreShortcut)
        check("input well after the shortcut locks", decide(1, shortcut: 5) == .lock)
        check("no input recorded waits", decide(.infinity) == .wait)
        check("a negative age waits", decide(-1) == .wait)

        func failed(_ target: CurtainPhase, off: Bool, shown: Bool) -> CurtainPhase {
            CurtainTransitionFailure.phase(target: target, startedOff: off, panelsShown: shown)
        }
        check("a curtain that never appeared stays off", failed(.active, off: true, shown: false) == .off)
        check("a curtain that partly appeared is a fault", failed(.active, off: true, shown: true) == .fault)
        check("a curtain that was on is a fault", failed(.active, off: false, shown: false) == .fault)
        check("a curtain that could not be removed is a fault", failed(.off, off: false, shown: true) == .fault
              && failed(.off, off: true, shown: false) == .fault)

        func step(agent: Bool, paused: Bool = false, changing: Bool = false, held: Bool = false) -> CurtainHandoffPolicy.Step {
            CurtainHandoffPolicy.step(agentRequest: agent, isPaused: paused, isChanging: changing, holdsInputLock: held)
        }
        check("an agent cannot cover a paused Mac", step(agent: true, paused: true, held: true) == .abandon)
        check("an agent cannot cover a Mac that is being taken over or returned", step(agent: true, changing: true) == .abandon
              && step(agent: true, changing: true, held: true) == .abandon)
        check("the person can cover a paused Mac without waiting for this app's own lock",
              step(agent: false, paused: true, held: true) == .useHeldInputLock)
        check("the person waits for input while a pause is not confirmed",
              step(agent: false, paused: true, changing: true) == .takeInputLock)
        check("with no pause both wait for input", step(agent: true) == .takeInputLock && step(agent: false) == .takeInputLock)

        func accepts(_ phase: CurtainPhase = .off, locked: Bool = false, paused: Bool = false, changing: Bool = false,
                     after seconds: TimeInterval = 0) -> Bool {
            CurtainHandoffPolicy.acceptsAgentRequest(phase: phase, sessionLocked: locked, isPaused: paused, isChanging: changing,
                                                     now: t0.addingTimeInterval(seconds), deadline: t0.addingTimeInterval(5))
        }
        check("a fresh request on an uncovered Mac is accepted", accepts() && accepts(after: 4.9))
        check("a request is refused once it expires", !accepts(after: 5) && !accepts(after: 60))
        check("a request is refused while the Mac is locked", !accepts(locked: true))
        check("a request is refused while the person has control", !accepts(paused: true) && !accepts(changing: true))
        check("a request is refused unless the curtain is off", [CurtainPhase.active, .preparing, .releasing, .fault].allSatisfy { !accepts($0) })

        if failures > 0 { exit(1) }
        print("All curtain state tests passed")
    }
}
