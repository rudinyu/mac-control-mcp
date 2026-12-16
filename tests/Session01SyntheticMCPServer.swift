// Minimal newline-stdio MCP fixture for SESSION-01 multi-client integration tests.
// It calls production lock, generation, token, ref, and prompt-store types, but never calls
// the MacControl tool handler, AppKit prompt presenter, AX messaging, CGEvent, or a desktop app.

import ApplicationServices
import Darwin
import Dispatch
import Foundation

private func syntheticIdentities(scope: String) -> [String: TargetProcessIdentity] {
    let hex = String(scope.filter(\.isHexDigit).prefix(6))
    let seed = Int32(hex, radix: 16) ?? 1
    let firstPID = 1_000_000 + seed * 2
    return [
        "a": TargetProcessIdentity(bundleIdentifier: "org.example.session01.\(scope).target-a",
                                    pid: firstPID, processStartSeconds: 1_700_000_001,
                                    processStartMicroseconds: 101)!,
        "b": TargetProcessIdentity(bundleIdentifier: "org.example.session01.\(scope).target-b",
                                    pid: firstPID + 1, processStartSeconds: 1_700_000_002,
                                    processStartMicroseconds: 202)!
    ]
}

@main
private enum Session01SyntheticMCPServer {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--cleanup-locks" {
            guard arguments.count == 2, isValidScope(arguments[1]) else { exit(2) }
            cleanupLocks(scope: arguments[1], identities: syntheticIdentities(scope: arguments[1]))
            return
        }
        guard arguments.count == 7, arguments[0] == "--serve",
              isValidScope(arguments[2]) else { exit(2) }
        let server = SyntheticServer(clientID: arguments[1], scope: arguments[2],
                                     generationDirectory: URL(fileURLWithPath: arguments[3], isDirectory: true),
                                     promptDirectory: URL(fileURLWithPath: arguments[4], isDirectory: true),
                                     markerDirectory: URL(fileURLWithPath: arguments[5], isDirectory: true),
                                     releaseDirectory: URL(fileURLWithPath: arguments[6], isDirectory: true))
        exit(server.serve())
    }

    private static func isValidScope(_ scope: String) -> Bool {
        let prefix = Array("session01-".utf8)
        let bytes = Array(scope.utf8)
        guard bytes.count == prefix.count + 32,
              Array(bytes.prefix(prefix.count)) == prefix else { return false }
        return bytes.dropFirst(prefix.count).allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
        }
    }

    private static func cleanupLocks(scope: String, identities: [String: TargetProcessIdentity]) {
        let names = [scope] + identities.values.map(\.lockName)
        for name in names {
            try? FileManager.default.removeItem(at: SharedLock.sharedFileURL("mac-control-\(name).lock"))
        }
    }
}

private final class SyntheticServer {
    private let clientID: String
    private let scope: String
    private let identities: [String: TargetProcessIdentity]
    private let scheduler: TargetProcessScheduler
    private let generationStore: TargetProcessGenerationStore
    private let promptDirectory: URL
    private let markerDirectory: URL
    private let releaseDirectory: URL
    private var clientName: String?
    private var refs: RefRegistry
    private var sessions = ComputerUseSessionRegistry<String>()
    private let stateLock = NSLock()
    private let outputLock = NSLock()

    init(clientID: String, scope: String, generationDirectory: URL,
         promptDirectory: URL, markerDirectory: URL, releaseDirectory: URL) {
        self.clientID = clientID
        self.scope = scope
        identities = syntheticIdentities(scope: scope)
        scheduler = TargetProcessScheduler(globalLockName: scope, generationDirectory: generationDirectory)
        generationStore = TargetProcessGenerationStore(directory: generationDirectory)
        self.promptDirectory = promptDirectory
        self.markerDirectory = markerDirectory
        self.releaseDirectory = releaseDirectory
        let identitiesByPID = Dictionary(uniqueKeysWithValues: identities.values.map { ($0.pid, $0) })
        refs = RefRegistry(
            processStart: { pid in identitiesByPID[pid].map(startTime(for:)) },
            isRunning: { identitiesByPID[$0] != nil },
            appName: { identitiesByPID[$0].map { "Synthetic \($0.bundleIdentifier)" } },
            appBundleIdentifier: { identitiesByPID[$0]?.bundleIdentifier })
        refs.setGenerationStampProvider { pid, start, bundleIdentifier in
            guard let identity = identitiesByPID[pid],
                  identity.matches(bundleIdentifier: bundleIdentifier, pid: pid,
                                   processStartSeconds: Int64(start.tv_sec),
                                   processStartMicroseconds: Int32(start.tv_usec)) else { return nil }
            return try? self.generationStore.observationStamp(for: identity)
        }
    }

    func serve() -> Int32 {
        let activeRequests = DispatchGroup()
        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = request["method"] as? String else { continue }
            if method.hasPrefix("notifications/") { continue }
            activeRequests.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { activeRequests.leave() }
                let requestID = request["id"] ?? NSNull()
                do {
                    let result: [String: Any]
                    switch method {
                    case "initialize": result = try self.initialize(request["params"] as? [String: Any] ?? [:])
                    case "tools/list": result = self.toolsList()
                    case "tools/call": result = try self.callTool(request["params"] as? [String: Any] ?? [:])
                    default: throw FixtureError("Unsupported fixture method: \(method)")
                    }
                    try self.send(["jsonrpc": "2.0", "id": requestID, "result": result])
                } catch {
                    try? self.send(["jsonrpc": "2.0", "id": requestID,
                                    "error": ["code": -32000, "message": String(describing: error)]])
                }
            }
        }
        activeRequests.wait()
        return 0
    }

    private func initialize(_ params: [String: Any]) throws -> [String: Any] {
        let name = OperationPromptPresentationPolicy.clientName(initializeParams: params)
        stateLock.lock(); defer { stateLock.unlock() }
        guard clientName == nil else { throw FixtureError("fixture client was already initialized") }
        clientName = name
        return ["protocolVersion": params["protocolVersion"] as? String ?? "2025-11-25",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "session01-synthetic-\(clientID)", "version": "1"]]
    }

    private func toolsList() -> [String: Any] {
        let names = ["hold_target", "hold_global", "observe", "check_token", "check_ref",
                     "bump_target", "prompt_records"]
        return ["tools": names.map { ["name": $0, "inputSchema": ["type": "object", "properties": [:]]] }]
    }

    private func callTool(_ params: [String: Any]) throws -> [String: Any] {
        guard let name = params["name"] as? String,
              let arguments = params["arguments"] as? [String: Any] else {
            throw FixtureError("tools/call needs a name and object arguments")
        }
        return try withOperationPrompt(toolName: name, arguments: arguments) {
            let result: [String: Any]
            switch name {
            case "hold_target": result = try holdTarget(arguments)
            case "hold_global": result = try holdGlobal(arguments)
            case "observe": result = try observe(arguments)
            case "check_token": result = try checkToken(arguments)
            case "check_ref": result = try checkRef(arguments)
            case "bump_target": result = try bumpTarget(arguments)
            case "prompt_records": result = try promptRecords()
            default: throw FixtureError("Unknown fixture tool: \(name)")
            }
            return ["content": [["type": "text", "text": "synthetic fixture result"]],
                    "structuredContent": result, "isError": false]
        }
    }

    private func withOperationPrompt<T>(toolName: String, arguments: [String: Any],
                                        operation: () throws -> T) throws -> T {
        guard toolName != "prompt_records" else { return try operation() }
        stateLock.lock()
        let initializedClientName = clientName
        stateLock.unlock()
        guard let clientName = initializedClientName else {
            throw FixtureError("initialize must precede tools/call")
        }
        let isGlobal = toolName == "hold_global"
        let productionTool = isGlobal ? "mac_mouse" : "mac_computer_use"
        let productionArguments: [String: Any] = isGlobal ? [:] : ["background": true]
        let targetName: String? = {
            guard let key = arguments["target"] as? String else { return nil }
            return key == "a" ? "Synthetic target A" : (key == "b" ? "Synthetic target B" : nil)
        }()
        guard let context = OperationPromptPresentationPolicy.context(
            toolName: productionTool, arguments: productionArguments,
            clientName: clientName, targetApp: targetName) else {
            return try operation()
        }
        let instanceID = UUID()
        _ = try OperationPromptIPCStore.reserve(instanceID: instanceID, processID: getpid(),
                                                  context: context, at: promptDirectory)
        defer { try? OperationPromptIPCStore.retire(instanceID, at: promptDirectory) }
        let windowID: UInt32 = clientID == "a" ? 9101 : 9102
        try OperationPromptIPCStore.setWindowID(windowID, for: instanceID, at: promptDirectory)
        return try operation()
    }

    private func holdTarget(_ arguments: [String: Any]) throws -> [String: Any] {
        let operation = try operationID(arguments)
        let identity = try targetIdentity(arguments)
        try writeMarker(operation, stage: "attempted")
        var lease = try scheduler.acquire(identity, timeout: 0, cancellation: Cancellation())
        if lease == nil {
            try writeMarker(operation, stage: "blocked")
            try waitForRelease(operation + "-retry")
            lease = try scheduler.acquire(identity, timeout: 15, cancellation: Cancellation())
        }
        guard let lease else { throw FixtureError("target scheduler timed out") }
        defer { lease.release() }
        try writeMarker(operation, stage: "entered")
        try waitForRelease(operation)
        return ["entered": true, "window_id": arguments["window_id"] ?? NSNull()]
    }

    private func holdGlobal(_ arguments: [String: Any]) throws -> [String: Any] {
        let operation = try operationID(arguments)
        let lock = SharedLock(scope)
        try writeMarker(operation, stage: "attempted")
        var acquired = try lock.tryLock()
        if !acquired {
            try writeMarker(operation, stage: "blocked")
            try waitForRelease(operation + "-retry")
            acquired = try lock.lock(timeout: 15, cancellation: Cancellation())
        }
        guard acquired else { throw FixtureError("global scheduler lock timed out") }
        defer { lock.unlock() }
        if arguments["advance_global_epoch"] as? Bool == true {
            try generationStore.advanceGlobalEpoch()
        }
        try writeMarker(operation, stage: "entered")
        try waitForRelease(operation)
        return ["entered": true]
    }

    private func observe(_ arguments: [String: Any]) throws -> [String: Any] {
        let identity = try targetIdentity(arguments)
        guard let screenshotID = arguments["screenshot_id"] as? String,
              !screenshotID.isEmpty else { throw FixtureError("screenshot_id is required") }
        return try withTargetLease(identity) {
            stateLock.lock(); defer { stateLock.unlock() }
            let stamp = try generationStore.observationStamp(for: identity)
            guard sessions.register(screenshotID, screenshotID: screenshotID, estimatedBytes: 1,
                                    now: 10, generationStamp: stamp),
                  let owner = refs.owner(identity.pid) else {
                throw FixtureError("could not register synthetic observation")
            }
            let firstRef = refs.ref(for: AXUIElementCreateApplication(identity.pid), role: "AXApplication", owner: owner)
            let ref: String
            if clientID == "b" {
                // Use a distinct deterministic element ordinal across clients even if their random
                // six-character snapshot IDs happen to collide.
                ref = refs.ref(for: AXUIElementCreateApplication(identity.pid + 1), role: "AXApplication", owner: owner)
                refs.forget(firstRef)
            } else {
                ref = firstRef
            }
            return ["screenshot_id": screenshotID, "ref": ref,
                    "generation": stamp.targets.first(where: { $0.identity == identity })?.generation.value ?? 0]
        }
    }

    private func checkToken(_ arguments: [String: Any]) throws -> [String: Any] {
        let identity = try targetIdentity(arguments)
        guard let screenshotID = arguments["screenshot_id"] as? String else {
            throw FixtureError("screenshot_id is required")
        }
        return try withTargetLease(identity) {
            stateLock.lock(); defer { stateLock.unlock() }
            let value = sessions.lookup(screenshotID, now: 11) { stamp in
                (try? TargetProcessObservationPolicy.accepts(stamp, for: identity,
                                                             using: generationStore)) == true
            }
            return ["accepted": value != nil]
        }
    }

    private func checkRef(_ arguments: [String: Any]) throws -> [String: Any] {
        let identity = try targetIdentity(arguments)
        guard let reference = arguments["ref"] as? String else { throw FixtureError("ref is required") }
        return try withTargetLease(identity) {
            stateLock.lock(); defer { stateLock.unlock() }
            guard case .found(let ref) = refs.lookup(reference), refs.confirmCurrentRun(ref),
                  let stamp = ref.generationStamp,
                  try TargetProcessObservationPolicy.accepts(stamp, for: identity, using: generationStore) else {
                refs.forget(reference)
                return ["accepted": false]
            }
            return ["accepted": true]
        }
    }

    private func bumpTarget(_ arguments: [String: Any]) throws -> [String: Any] {
        let identity = try targetIdentity(arguments)
        return try withTargetLease(identity) {
            let generation = try generationStore.advanceTargetGeneration(for: identity)
            return ["generation": generation.value]
        }
    }

    private func promptRecords() throws -> [String: Any] {
        let records = try OperationPromptIPCStore.activeRecords(at: promptDirectory).map { record in
            ["client_name": record.context.clientName, "process_id": record.processID,
             "slot": record.slot, "window_id": record.windowID ?? 0] as [String: Any]
        }
        return ["records": records]
    }

    private func withTargetLease<T>(_ identity: TargetProcessIdentity,
                                    _ body: () throws -> T) throws -> T {
        guard let lease = try scheduler.acquire(identity, timeout: 10, cancellation: Cancellation()) else {
            throw FixtureError("target scheduler timed out")
        }
        defer { lease.release() }
        return try body()
    }

    private func targetIdentity(_ arguments: [String: Any]) throws -> TargetProcessIdentity {
        guard let key = arguments["target"] as? String, let identity = identities[key] else {
            throw FixtureError("target must be synthetic target a or b")
        }
        return identity
    }

    private func operationID(_ arguments: [String: Any]) throws -> String {
        guard let value = arguments["operation"] as? String,
              !value.isEmpty, value.utf8.count <= 64,
              value.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-").contains($0) }) else {
            throw FixtureError("operation must be a short synthetic label")
        }
        return value
    }

    private func writeMarker(_ operation: String, stage: String) throws {
        let url = markerDirectory.appendingPathComponent("\(operation)-\(stage)", isDirectory: false)
        try Data().write(to: url, options: .atomic)
    }

    private func waitForRelease(_ operation: String) throws {
        let release = releaseDirectory.appendingPathComponent(operation, isDirectory: false)
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: release.path), Date() < deadline { usleep(5_000) }
        guard FileManager.default.fileExists(atPath: release.path) else {
            throw FixtureError("barrier timed out for \(operation)")
        }
    }

    private func send(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .sortedKeys])
        outputLock.lock(); defer { outputLock.unlock() }
        FileHandle.standardOutput.write(data + Data([0x0a]))
    }
}

private func startTime(for identity: TargetProcessIdentity) -> timeval {
    timeval(tv_sec: Int(identity.processStartSeconds), tv_usec: identity.processStartMicroseconds)
}

private struct FixtureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
