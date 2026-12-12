import CoreGraphics
import Darwin
import Foundation

/// Process-level crash/restart driver for the real recovery manager.
///
/// The target controller is deliberately file-backed and synthetic. This exercises the manager's
/// journal and SharedLock behavior across an OS process death without loading or calling SkyLight.
private struct SyntheticControllerState: Codable {
    let windowID: UInt32
    var enabled: Bool
    var setValues: [Bool]
}

private final class FileBackedSyntheticOcclusionController: WindowOcclusionControlling {
    private let stateURL: URL
    private let expectedWindowID: CGWindowID

    var occlusionCapability = WindowOcclusionCapability(missingSymbols: [])

    init(stateURL: URL, expectedWindowID: CGWindowID) {
        self.stateURL = stateURL
        self.expectedWindowID = expectedWindowID
    }

    func setWindowOcclusionNotificationsEnabled(_ enabled: Bool, windowID: CGWindowID) throws -> Bool {
        guard windowID == expectedWindowID else {
            throw HarnessError.invalid("controller received an unexpected window ID")
        }
        var state = try loadState()
        let previous = state.enabled
        state.enabled = enabled
        state.setValues.append(enabled)
        try write(state)
        return previous
    }

    func snapshot() throws -> SyntheticControllerState { try loadState() }

    private func loadState() throws -> SyntheticControllerState {
        let state = try JSONDecoder().decode(SyntheticControllerState.self, from: Data(contentsOf: stateURL))
        guard state.windowID == expectedWindowID else {
            throw HarnessError.invalid("synthetic controller state belongs to another window ID")
        }
        return state
    }

    private func write(_ state: SyntheticControllerState) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: stateURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }
}

private enum HarnessError: Error, CustomStringConvertible {
    case invalid(String)

    var description: String {
        switch self {
        case .invalid(let message): return message
        }
    }
}

@main
private enum WindowOcclusionCrashRecoveryHarness {
    static func main() {
        do {
            try run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("crash recovery harness failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(_ arguments: [String]) throws {
        guard arguments.count == 5,
              let runID = arguments[1].nilIfEmpty,
              runID.count == 32,
              runID.allSatisfy({ $0.isHexDigit }),
              let targetPIDValue = Int32(arguments[3]), targetPIDValue > 1,
              let windowIDValue = UInt32(arguments[4]), windowIDValue > 0 else {
            throw HarnessError.invalid("expected <arm|recover> <run-id> <directory> <target-pid> <window-id>")
        }
        let phase = arguments[0]
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL
        let target = makeTarget(pid: pid_t(targetPIDValue), windowID: CGWindowID(windowIDValue))
        let stateURL = root.appendingPathComponent("controller-state.json", isDirectory: false)
        let journalURL = root.appendingPathComponent("keepalive-journal.json", isDirectory: false)
        let store = FileOcclusionKeepAliveStateStore(url: journalURL)
        let controller = FileBackedSyntheticOcclusionController(stateURL: stateURL,
                                                                expectedWindowID: target.windowID)
        let sessionLock = SharedLock("occlusion-crash-harness-\(runID)")
        let manager = WindowOcclusionKeepAlive(
            controller: controller,
            targetStatus: { candidate in candidate == target ? .live : .unknown },
            sessionLock: sessionLock,
            stateStore: store
        )

        switch phase {
        case "arm":
            guard manager.register(owner: UUID(), target: target, initialVisibilityProven: true) == .enabled else {
                throw HarnessError.invalid("production manager did not arm the synthetic target")
            }
            let state = try controller.snapshot()
            guard state.enabled == false, state.setValues == [false],
                  let record = try store.load(), record.target == target,
                  record.previousNotificationsEnabled else {
                throw HarnessError.invalid("arm did not persist the expected synthetic change and journal")
            }
            try writeJSON(["ready": true, "pid": Int(getpid())], to: root.appendingPathComponent("armed.json"))
            while true { sleep(1) }

        case "recover":
            guard manager.recoverAbandonedState() == nil else {
                throw HarnessError.invalid("startup manager did not complete journal recovery")
            }
            let state = try controller.snapshot()
            guard state.enabled, state.setValues == [false, true], try store.load() == nil else {
                throw HarnessError.invalid("startup recovery did not restore state and clear the journal")
            }
            guard try sessionLock.tryLock() else {
                throw HarnessError.invalid("startup recovery did not release the cross-process lock")
            }
            sessionLock.unlock()
            try writeJSON(["recovered": true, "enabled": state.enabled,
                           "set_values": state.setValues,
                           "journal_cleared": true, "lock_reacquired": true], to: nil)

        default:
            throw HarnessError.invalid("unknown harness phase")
        }
    }

    private static func makeTarget(pid: pid_t, windowID: CGWindowID) -> OcclusionWindowIdentity {
        var start = timeval()
        start.tv_sec = 1
        start.tv_usec = 0
        return OcclusionWindowIdentity(pid: pid, processStart: start, windowID: windowID)
    }

    private static func writeJSON(_ value: [String: Any], to url: URL?) throws {
        guard JSONSerialization.isValidJSONObject(value) else {
            throw HarnessError.invalid("result is not JSON serializable")
        }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        if let url {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } else {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0a]))
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
