import Darwin
import Foundation

private let browserNames = ["chrome", "firefox", "safari"]

private final class BrowserPeer {
    let browser: String
    let descriptor: Int32
    let ioLock = NSLock()
    init(browser: String, descriptor: Int32) { self.browser = browser; self.descriptor = descriptor }
}

private final class SafariBrowserRequest {
    let id: String
    let payload: [String: Any]
    let cancellation: Cancellation?
    var response: [String: Any]?
    var dispatched = false
    init(id: String, payload: [String: Any], cancellation: Cancellation?) {
        self.id = id
        self.payload = payload
        self.cancellation = cancellation
    }
}

private final class BrowserBridge {
    private let lock = NSLock()
    private var peers: [String: BrowserPeer] = [:]
    private var startupError: String?
    private var safariStartupError: String?
    private let safariQueue = NSCondition()
    private var safariRequests: [SafariBrowserRequest] = []
    private var safariPending: [String: SafariBrowserRequest] = [:]
    private var safariPollers = 0

    init() {
        do {
            let listener = try BrowserNativeWire.bindAndListen()
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.acceptConnections(listener, safari: false) }
        } catch {
            startupError = error.localizedDescription
        }
        if let path = BrowserNativeWire.safariSocketPath {
            do {
                let listener = try BrowserNativeWire.bindAndListen(at: path)
                DispatchQueue.global(qos: .utility).async { [weak self] in self?.acceptConnections(listener, safari: true) }
            } catch { safariStartupError = error.localizedDescription }
        } else {
            safariStartupError = "This MacControl server has no Safari app-group entitlement. Use the packaged MacControlHelper or configure the shared App Group."
        }
    }

    func request(browser: String, payload: [String: Any], cancellation: Cancellation?) throws -> [String: Any] {
        if browser == "safari" { return try safariRequest(payload, cancellation: cancellation) }
        guard browser == "chrome" || browser == "firefox" else { return ["message": "Unsupported browser source."] }
        lock.lock()
        let peer = peers[browser]
        let startError = startupError
        lock.unlock()
        guard let peer else {
            let ownerActive = startError?.contains("Another MacControl browser bridge is already running") ?? false
            let suffix = startError.map { " Bridge setup failed: \($0)" } ?? ""
            return ["browser": browser, "source": "\(browser)-web-extension",
                    "connected": false, "user_action_required": true, "busy": ownerActive, "owner_active": ownerActive,
                    "message": "No \(browser.capitalized) extension is connected. In that browser, grant this site in the extension popup and connect MacControl in the extension settings. Then retry.\(suffix)"]
        }
        peer.ioLock.lock()
        defer { peer.ioLock.unlock() }
        let isAction = payload["command"] as? String == "action"
        var dispatched = false
        do {
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            _ = setsockopt(peer.descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(peer.descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let requestID = UUID().uuidString
            var request = payload
            request["request_id"] = requestID
            try BrowserNativeWire.send(request, to: peer.descriptor, beforeWrite: {
                try cancellation?.check()
                if isAction { dispatched = true }
            })
            let response = try BrowserNativeWire.receive(from: peer.descriptor)
            guard response["request_id"] as? String == requestID else {
                throw NSError(domain: "MacControlBrowser", code: 10,
                              userInfo: [NSLocalizedDescriptionKey: "The browser replied with a mismatched request ID."])
            }
            var result = response
            result["browser"] = browser
            result["source"] = "\(browser)-web-extension"
            result["connected"] = true
            if isAction { result["outcome_unknown"] = false }
            return result
        } catch let error as CancelledError {
            throw error
        } catch {
            lock.lock()
            if peers[browser] === peer { peers[browser] = nil }
            lock.unlock()
            close(peer.descriptor)
            let outcomeUnknown = isAction && dispatched
            var result: [String: Any] = ["browser": browser, "source": "\(browser)-web-extension", "connected": false,
                                         "user_action_required": true,
                                         "message": outcomeUnknown
                                            ? "The \(browser.capitalized) extension disconnected after the action may have been dispatched. Take a fresh DOM snapshot and inspect the page before retrying. Details: \(error.localizedDescription)"
                                            : "The \(browser.capitalized) extension disconnected before replying. Reopen its popup, confirm site permission, and retry. Details: \(error.localizedDescription)"]
            if isAction {
                result["outcome_unknown"] = outcomeUnknown
                result["delivered"] = outcomeUnknown ? NSNull() : false
            }
            return result
        }
    }

    private func acceptConnections(_ listener: Int32, safari: Bool) {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor < 0 {
                if errno == EINTR { continue }
                return
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                if safari { self?.handleSafariMessage(descriptor) } else { self?.register(descriptor) }
            }
        }
    }

    private func safariRequest(_ payload: [String: Any], cancellation: Cancellation?) throws -> [String: Any] {
        guard safariStartupError == nil else {
            let ownerActive = safariStartupError?.contains("Another MacControl browser bridge is already running") ?? false
            return ["browser": "safari", "source": "safari-web-extension", "connected": false,
                    "user_action_required": true, "busy": ownerActive, "owner_active": ownerActive,
                    "message": "Safari bridge is not available. Enable the generated Safari app extension and run MacControlHelper with the shared App Group entitlement. Details: \(safariStartupError ?? "unknown setup error")"]
        }
        try cancellation?.check()
        let id = UUID().uuidString
        let request = SafariBrowserRequest(id: id, payload: payload, cancellation: cancellation)
        safariQueue.lock()
        defer { safariQueue.unlock() }
        guard safariPollers > 0 else {
            return ["browser": "safari", "source": "safari-web-extension", "connected": false,
                    "user_action_required": true,
                    "message": "Safari is not polling MacControl. Enable the extension, grant this site in Safari's extension controls, and retry."]
        }
        try cancellation?.check()
        safariPending[id] = request
        safariRequests.append(request)
        safariQueue.broadcast()
        let deadline = Date().addingTimeInterval(30)
        do {
            while request.response == nil && Date() < deadline {
                if !request.dispatched {
                    try cancellation?.check()
                    _ = safariQueue.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
                } else {
                    _ = safariQueue.wait(until: deadline)
                }
            }
        } catch {
            if !request.dispatched {
                safariRequests.removeAll { $0.id == id }
                safariPending[id] = nil
                safariQueue.broadcast()
            }
            throw error
        }
        let response = request.response
        safariPending[id] = nil
        guard let response else {
            let isAction = payload["command"] as? String == "action"
            let outcomeUnknown = isAction && request.dispatched
            var result: [String: Any] = ["browser": "safari", "source": "safari-web-extension", "connected": false,
                                         "user_action_required": true,
                                         "message": outcomeUnknown
                                            ? "Safari did not reply after the action may have been dispatched. Take a fresh DOM snapshot and inspect the page before retrying."
                                            : "Safari did not answer before the action was dispatched. Check the Safari extension and site permission, then retry."]
            if isAction {
                result["outcome_unknown"] = outcomeUnknown
                result["delivered"] = outcomeUnknown ? NSNull() : false
            }
            return result
        }
        var result = response
        result["browser"] = "safari"
        result["source"] = "safari-web-extension"
        result["connected"] = true
        if payload["command"] as? String == "action" { result["outcome_unknown"] = false }
        return result
    }

    private func handleSafariMessage(_ descriptor: Int32) {
        defer { close(descriptor) }
        do {
            let message = try BrowserNativeWire.receive(from: descriptor)
            switch message["type"] as? String {
            case "poll":
                safariQueue.lock()
                safariPollers += 1
                let deadline = Date().addingTimeInterval(25)
                while safariRequests.isEmpty && safariQueue.wait(until: deadline) {}
                let request = safariRequests.isEmpty ? nil : safariRequests.removeFirst()
                safariPollers -= 1
                safariQueue.unlock()
                if let request {
                    try BrowserNativeWire.send(["type": "request", "request_id": request.id,
                                                "payload": request.payload], to: descriptor,
                                                beforeWrite: { try self.markDispatched(request) })
                } else {
                    try BrowserNativeWire.send(["type": "idle"], to: descriptor)
                }
            case "response":
                guard let id = message["request_id"] as? String,
                      let response = message["result"] as? [String: Any] else {
                    throw NSError(domain: "MacControlBrowser", code: 12,
                                  userInfo: [NSLocalizedDescriptionKey: "Safari sent an invalid browser response."])
                }
                safariQueue.lock()
                safariPending[id]?.response = response
                safariQueue.broadcast()
                safariQueue.unlock()
                try BrowserNativeWire.send(["type": "ack", "request_id": id], to: descriptor)
            default:
                throw NSError(domain: "MacControlBrowser", code: 13,
                              userInfo: [NSLocalizedDescriptionKey: "Safari sent an unsupported relay message."])
            }
        } catch { return }
    }

    private func markDispatched(_ request: SafariBrowserRequest) throws {
        safariQueue.lock()
        defer { safariQueue.unlock() }
        try request.cancellation?.check()
        request.dispatched = true
        safariQueue.broadcast()
    }

    private func register(_ descriptor: Int32) {
        do {
            let hello = try BrowserNativeWire.receive(from: descriptor)
            guard hello["type"] as? String == "hello",
                  let browser = hello["browser"] as? String,
                  browser == "chrome" || browser == "firefox" else {
                throw NSError(domain: "MacControlBrowser", code: 11,
                              userInfo: [NSLocalizedDescriptionKey: "The native host sent an invalid browser handshake."])
            }
            try BrowserNativeWire.send(["type": "ready", "browser": browser], to: descriptor)
            lock.lock()
            let previous = peers.updateValue(BrowserPeer(browser: browser, descriptor: descriptor), forKey: browser)
            lock.unlock()
            if let previous { close(previous.descriptor) }
        } catch {
            close(descriptor)
        }
    }
}

final class BrowserControl {
    private let bridge = BrowserBridge()
    private let actions: Set<String> = ["click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view"]

    private func invalid(browser: Any?, message: String) -> [String: Any] {
        toolResult(["browser": browser as? String ?? "unknown", "source": "mac-control", "connected": false,
                    "user_action_required": false, "message": message])
    }

    private func invalidAction(browser: Any?, tabID: Any?, action: Any?, message: String) -> [String: Any] {
        toolResult(["browser": browser as? String ?? "unknown", "source": "mac-control", "connected": false,
                    "user_action_required": false, "tab_id": tabID as? Int ?? 0,
                    "action": action as? String ?? "", "delivered": false, "outcome_unknown": false,
                    "verified": false, "message": message])
    }

    static let tools: [[String: Any]] = {
        let string = ["type": "string"] as [String: Any]
        let integer = ["type": "integer"] as [String: Any]
        let browser = ["type": "string", "enum": browserNames,
                       "description": "Browser to control. Tab IDs are local to that browser."] as [String: Any]
        let tab = ["type": "integer", "minimum": 0,
                   "description": "A tab_id returned by mac_browser_tabs for this browser."] as [String: Any]
        let output = { (properties: [String: Any], required: [String]) in
            ["type": "object", "properties": properties, "required": required] as [String: Any]
        }
        return [
            ["name": "mac_browser_tabs",
             "description": "List tabs from one browser extension source. Only explicitly authorized HTTP(S) sites expose their URL and title. An ungranted page is reported without its URL; grant access from that browser's extension controls. Chrome and Firefox use Native Messaging; Safari uses its app extension and the shared App Group. A second MCP server reports the active bridge owner.",
             "inputSchema": ["type": "object", "properties": ["browser": browser], "required": ["browser"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "user_action_required": ["type": "boolean"], "busy": ["type": "boolean"],
                                      "owner_active": ["type": "boolean"], "tabs": ["type": "array"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "message"]),
             "annotations": ["readOnlyHint": true, "openWorldHint": false]],
            ["name": "mac_browser_snapshot",
             "description": "Read a bounded semantic DOM snapshot from an authorized tab. Password fields and field values are never returned. Snapshot refs can be used with mac_browser_action.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "max_items": ["type": "integer", "minimum": 1, "maximum": 100,
                                                                                   "description": "Maximum semantic elements to return; capped at 100."]],
                             "required": ["browser", "tab_id"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "url": string, "title": string, "items": ["type": "array"],
                                      "truncated": ["type": "boolean"], "user_action_required": ["type": "boolean"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "message"]),
             "annotations": ["readOnlyHint": true, "openWorldHint": false]],
            ["name": "mac_browser_action",
             "description": "Perform one structured action on a current snapshot ref. fill_text refuses password fields. Clicks can submit forms or trigger page actions; ask the user before consequential actions. If outcome_unknown is true, inspect a fresh snapshot before retrying.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "ref": ["type": "string", "description": "A ref from mac_browser_snapshot for this tab."],
                                                                     "action": ["type": "string", "enum": ["click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view"],
                                                                                "description": "One structured action to perform on this ref."],
                                                                     "text": ["type": "string", "maxLength": 2000, "description": "Text for fill_text or select_option; never returned from the page."]],
                             "required": ["browser", "tab_id", "ref", "action"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "action": string,
                                      "delivered": ["type": ["boolean", "null"], "description": "Null when the action may have been dispatched but no page response arrived."],
                                      "outcome_unknown": ["type": "boolean", "description": "True only when the action may have been dispatched but no page response arrived; inspect a fresh snapshot before retrying."],
                                      "verified": ["type": "boolean"], "user_action_required": ["type": "boolean"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "delivered", "outcome_unknown", "message"]),
             "annotations": ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": true]]
        ]
    }()

    func call(_ name: String, arguments: [String: Any], cancellation: Cancellation) throws -> [String: Any] {
        guard let browser = arguments["browser"] as? String, browserNames.contains(browser) else {
            if name == "mac_browser_action" {
                return invalidAction(browser: arguments["browser"], tabID: arguments["tab_id"],
                                     action: arguments["action"], message: "Choose chrome, firefox, or safari.")
            }
            return invalid(browser: nil, message: "Choose chrome, firefox, or safari.")
        }
        var payload: [String: Any] = [:]
        switch name {
        case "mac_browser_tabs":
            payload = ["command": "tabs"]
        case "mac_browser_snapshot":
            guard let tabID = arguments["tab_id"] as? Int, tabID >= 0 else {
                return invalid(browser: browser, message: "tab_id must be a non-negative integer.")
            }
            let maxItems = min(max(arguments["max_items"] as? Int ?? 60, 1), 100)
            payload = ["command": "snapshot", "tab_id": tabID, "max_items": maxItems]
        case "mac_browser_action":
            guard let tabID = arguments["tab_id"] as? Int, tabID >= 0,
                  let ref = arguments["ref"] as? String, ref.range(of: "^mc-[A-Za-z0-9_-]{8,80}$", options: .regularExpression) != nil,
                  let action = arguments["action"] as? String, actions.contains(action) else {
                return invalidAction(browser: browser, tabID: arguments["tab_id"], action: arguments["action"],
                                     message: "tab_id, snapshot ref, or action is invalid.")
            }
            var actionPayload: [String: Any] = ["command": "action", "tab_id": tabID, "ref": ref, "action": action]
            if arguments["text"] != nil && !["fill_text", "select_option"].contains(action) {
                return invalidAction(browser: browser, tabID: tabID, action: action,
                                     message: "text is only accepted for fill_text and select_option.")
            }
            if let text = arguments["text"] as? String {
                guard text.count <= 2_000 else {
                    return invalidAction(browser: browser, tabID: tabID, action: action,
                                         message: "text exceeds 2000 characters.")
                }
                actionPayload["text"] = text
            }
            if ["fill_text", "select_option"].contains(action), arguments["text"] as? String == nil {
                return invalidAction(browser: browser, tabID: tabID, action: action,
                                     message: "text is required for \(action).")
            }
            payload = actionPayload
        default:
            return invalid(browser: browser, message: "Unknown browser tool.")
        }
        let requestCancellation = name == "mac_browser_action" ? cancellation : nil
        if name == "mac_browser_action" { try cancellation.check() }
        let result = try bridge.request(browser: browser, payload: payload, cancellation: requestCancellation)
        if name == "mac_browser_tabs" {
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? false,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tabs": result["tabs"] ?? [], "message": result["message"] ?? "Browser connection is unavailable."])
        }
        if name == "mac_browser_snapshot" {
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? false,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0, "url": result["url"] ?? "",
                               "title": result["title"] ?? "", "items": result["items"] ?? [],
                               "truncated": result["truncated"] ?? false,
                               "message": result["message"] ?? "Browser connection is unavailable."])
        }
        if name == "mac_browser_action" {
            let action = arguments["action"] as? String ?? ""
            let outcomeUnknown = result["outcome_unknown"] as? Bool ?? false
            let delivered: Any = outcomeUnknown ? NSNull() : result["delivered"] ?? false
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? false,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0, "action": result["action"] ?? action,
                               "delivered": delivered, "outcome_unknown": outcomeUnknown,
                               "verified": result["verified"] ?? false,
                               "message": result["message"] ?? "Browser connection is unavailable."])
        }
        return toolResult(result)
    }
}
