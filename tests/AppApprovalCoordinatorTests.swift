// The list of answers in MacControl.app follows the agents that end while its window stays open.
// Built with -D MACCONTROL_TEST_STATE, so it uses only the folder in MACCONTROL_TEST_STATE_DIRECTORY.

import SwiftUI

/// Stands in for the option that needs the Keychain.
struct ControlReturnOption: View {
    var body: some View { EmptyView() }
}

@main
@MainActor
struct AppApprovalCoordinatorTests {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-approval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        setenv("MACCONTROL_TEST_STATE_DIRECTORY", folder.path, 1)

        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        agent.arguments = ["30"]
        try agent.run()
        defer { if agent.isRunning { agent.terminate() } }
        let ending = ActivityProcess(pid: agent.processIdentifier)!, staying = ActivityProcess.current!
        let notes = AppApprovalTarget(bundleID: "com.example.notes")!, mail = AppApprovalTarget(bundleID: "com.example.mail")!
        _ = try AppApprovalStore.update {
            $0.record(.session, target: notes, process: ending)
            $0.record(.session, target: mail, process: staying)
        }

        let coordinator = AppApprovalCoordinator.shared
        coordinator.start()
        expect("both answers are listed while both agents run", coordinator.approvals.sessions.map(\.target) == [notes, mail])
        agent.terminate()
        agent.waitUntilExit()
        let deadline = Date().addingTimeInterval(5)
        while coordinator.approvals.sessions.count > 1, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        expect("the ended agent's answer leaves the list by itself", coordinator.approvals.sessions.map(\.target) == [mail])
        coordinator.reload()
        expect("and stays away when the window opens again", coordinator.approvals.sessions.map(\.target) == [mail])
    }

    static func expect(_ name: String, _ passed: Bool) {
        print(passed ? "PASS" : "FAIL", name)
        if !passed { exit(1) }
    }
}
