import CryptoKit
import Foundation

// The JSON-RPC side of an MCP server on standard input and output, shared by mac-control and mac-exec. Each
// server gives its name, instructions, and tools, and answers tool calls; this reads requests and replies.
protocol MCPServer: AnyObject {
    var name: String { get }
    var instructions: String { get }
    var tools: [[String: Any]] { get }
    // Called with the params of initialize, such as to note the client's name.
    func initialized(_ params: [String: Any])
    // The result of tools/call: its content, and isError when the call failed. Runs on the main thread, one call
    // at a time; cancellation is set when the client cancels the call.
    func answer(tool name: String, arguments: [String: Any], cancellation: Cancellation) -> [String: Any]
    // Whether the server can be replaced by a new version of itself now. Asked only between requests.
    var canUpdate: Bool { get }
    // What a new version must know to go on, as JSON, and the new version's chance to take it.
    var updateState: [String: Any] { get }
    func restore(_ updateState: [String: Any])
}

let supportedProtocolVersions: Set<String> = [
    "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"
]

extension MCPServer {
    func initialized(_ params: [String: Any]) {}
    var canUpdate: Bool { true }
    var updateState: [String: Any] { [:] }
    func restore(_ updateState: [String: Any]) {}

    // Serves until standard input closes and every request read before that is answered. With stoppingOnSignals,
    // SIGTERM, SIGINT, and SIGHUP cancel the running call and end the server. It is left to servers whose child
    // processes reset those signals, since a signal the server ignores stays ignored in a Foundation Process.
    func serve(stoppingOnSignals: Bool = false) {
        MCPConnection(server: self).run(stoppingOnSignals: stoppingOnSignals)
    }
}

// Requests are read on a background thread, so ping and cancellation are handled while a tool runs. Everything
// else is handled in order on the main thread, one request at a time: tools wait on the main run loop for app
// state, and two input actions must never interleave.
private final class MCPConnection {
    private struct Request {
        let id: Any
        let key: String
        let method: String
        let params: [String: Any]
        let cancellation = Cancellation()
    }

    private let server: MCPServer
    // Guards queue, active, and ended, and wakes the main thread when a request arrives or input ends.
    private let pending = NSCondition()
    private var queue: [Request] = []
    // The cancellation of each request that is queued or running, by request ID.
    private var active: [String: Cancellation] = [:]
    private var ended = false
    private let output = NSLock()
    // Held while input is taken and queued, so a new version never starts with part of a message already read.
    private let input = NSLock()
    private var unfinishedLine = Data()
    private let update = ProgramUpdate()
    private let updateCheckSeconds: TimeInterval = 1
    // The params of initialize, handed to a new version, which the client does not initialize again.
    private var initializeParams: [String: Any]?
    private var signalSources: [DispatchSourceSignal] = []

    init(server: MCPServer) {
        self.server = server
    }

    func run(stoppingOnSignals: Bool) {
        if stoppingOnSignals { stopOnSignals() }
        if let handoff = ProgramUpdate.takeHandoff() { resume(handoff) }
        Thread { [self] in read() }.start()
        while let request = next() {
            if !request.cancellation.isCancelled { handle(request) }
            pending.lock()
            if active[request.key] === request.cancellation { active[request.key] = nil }
            pending.unlock()
        }
    }

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            // Waits without the lock, so the server can be replaced while no input arrives.
            var waiting = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            if poll(&waiting, 1, -1) < 0 && errno == EINTR { continue }
            input.lock()
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count > 0 {
                take(buffer[0..<count])
                input.unlock()
                continue
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN) {
                input.unlock()
                continue
            }
            if !unfinishedLine.isEmpty { receive(line: unfinishedLine) }
            unfinishedLine = Data()
            pending.lock()
            ended = true
            pending.signal()
            pending.unlock()
            input.unlock()
            return
        }
    }

    private func take(_ bytes: ArraySlice<UInt8>) {
        var rest = bytes
        while let end = rest.firstIndex(of: 0x0a) {
            unfinishedLine.append(contentsOf: rest[rest.startIndex..<end])
            receive(line: unfinishedLine)
            unfinishedLine = Data()
            rest = rest[(end + 1)...]
        }
        unfinishedLine.append(contentsOf: rest)
    }

    private func receive(line: Data) {
        do {
            guard let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                send(error: -32600, message: "Invalid JSON-RPC request", id: NSNull())
                return
            }
            receive(message)
        } catch {
            send(error: -32700, message: "Invalid JSON", id: NSNull())
        }
    }

    // Becomes the new version of this program if there is one and nothing is being read, queued, or answered.
    private func updateIfReady() {
        guard server.canUpdate, update.isReady(), input.try() else { return }
        defer { input.unlock() }
        pending.lock(); defer { pending.unlock() }
        guard unfinishedLine.isEmpty, queue.isEmpty, !ended, server.canUpdate else { return }
        output.lock(); defer { output.unlock() }
        var handoff: [String: Any] = ["tools": toolsDigest(), "state": server.updateState]
        if let initializeParams { handoff["initialize"] = initializeParams }
        update.replaceProcess(handoff: handoff)
    }

    // Takes over the previous version's connection. The client lists the tools again only when told they changed.
    private func resume(_ handoff: [String: Any]) {
        if let state = handoff["state"] as? [String: Any] { server.restore(state) }
        guard let params = handoff["initialize"] as? [String: Any] else { return }
        initializeParams = params
        server.initialized(params)
        if handoff["tools"] as? String != toolsDigest() {
            write(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }
    }

    // A digest of the tool list, the same in every process for the same list.
    private func toolsDigest() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: server.tools, options: .sortedKeys) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // A client that quits or restarts the server sends SIGTERM, or SIGHUP or SIGINT from a terminal. The running
    // call is cancelled, so a command it started is stopped as at its timeout instead of running on unwatched,
    // and nothing else is handled. If the call does not stop in time, the server exits anyway.
    private func stopOnSignals() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in
                pending.lock()
                ended = true
                queue.removeAll()
                active.values.forEach { $0.cancel() }
                pending.signal()
                pending.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + 20) { exit(128 + number) }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func receive(_ message: [String: Any]) {
        guard let method = message["method"] as? String else {
            send(error: -32600, message: "Missing method", id: message["id"] ?? NSNull())
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        guard let id = message["id"] else {
            // A notification. Cancelling a request that is still queued means it never runs.
            if method == "notifications/cancelled", let requestID = params["requestId"] {
                pending.lock()
                active[key(requestID)]?.cancel()
                pending.unlock()
            }
            return
        }
        if method == "ping" {
            send(result: [:], id: id)
            return
        }
        let request = Request(id: id, key: key(id), method: method, params: params)
        pending.lock()
        queue.append(request)
        // Only tool calls can be cancelled; MCP does not let a client cancel initialize.
        if method == "tools/call" { active[request.key] = request.cancellation }
        pending.signal()
        pending.unlock()
    }

    // The next request to handle, or nil once input has ended and nothing is left.
    private func next() -> Request? {
        pending.lock(); defer { pending.unlock() }
        while queue.isEmpty && !ended {
            if !pending.wait(until: Date().addingTimeInterval(updateCheckSeconds)) {
                pending.unlock()
                updateIfReady()
                pending.lock()
            }
        }
        return queue.isEmpty ? nil : queue.removeFirst()
    }

    private func handle(_ request: Request) {
        switch request.method {
        case "initialize":
            initializeParams = request.params
            server.initialized(request.params)
            let requested = request.params["protocolVersion"] as? String ?? ""
            let selected = supportedProtocolVersions.contains(requested) ? requested : "2025-11-25"
            send(result: [
                "protocolVersion": selected,
                "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": ["name": server.name, "version": productVersion],
                "instructions": server.instructions
            ], id: request.id)
        case "tools/list":
            send(result: ["tools": server.tools], id: request.id)
        case "tools/call":
            guard let tool = request.params["name"] as? String else {
                send(error: -32602, message: "Missing tool name", id: request.id)
                return
            }
            let result = server.answer(tool: tool, arguments: request.params["arguments"] as? [String: Any] ?? [:],
                                       cancellation: request.cancellation)
            // The client has stopped waiting for a cancelled request, so it gets no answer.
            if !request.cancellation.isCancelled { send(result: result, id: request.id) }
        default:
            send(error: -32601, message: "Method not found", id: request.id)
        }
    }

    // JSONSerialization stops the process on a value JSON cannot hold, so check first.
    private func encoded(_ value: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(value) else { return nil }
        return try? JSONSerialization.data(withJSONObject: value)
    }

    // Request IDs are strings or numbers, and "1" and 1 are different requests.
    private func key(_ id: Any) -> String {
        if let text = id as? String { return "s" + text }
        if let number = id as? NSNumber { return "n" + number.stringValue }
        return "?" + String(describing: id)
    }

    private func send(result: Any, id: Any) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func send(error code: Int, message: String, id: Any) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func write(_ value: [String: Any]) {
        var data = encoded(value)
        if data == nil {
            let id = value["id"].map { String(describing: $0) } ?? "none"
            FileHandle.standardError.write(Data("The message for request \(id) could not be encoded as JSON.\n".utf8))
            // A result still needs an answer, or the client waits forever for it. The error holds nothing but the
            // request's own ID, which was read from JSON.
            if value["result"] != nil, let id = value["id"] {
                data = encoded(["jsonrpc": "2.0", "id": id,
                                "error": ["code": -32603, "message": "Internal error: the result could not be encoded as JSON"]])
            }
        }
        guard let data else { return }
        output.lock(); defer { output.unlock() }
        FileHandle.standardOutput.write(data + Data([0x0a]))
    }
}
