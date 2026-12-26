import CoreFoundation
import AppKit
import Darwin
import Foundation
import Security

private func browserRequestMayChangeState(_ payload: [String: Any]) -> Bool {
    ["action", "navigate", "download"].contains(payload["command"] as? String ?? "")
}

private func browserUnknownOutcomeGuidance(_ command: String) -> String {
    if command == "navigate" {
        return "Inspect the current tab or take a fresh snapshot before deciding whether to retry; do not retry blindly."
    }
    if command == "download" {
        return "Check the browser download manager before deciding whether to retry."
    }
    return "Take a fresh DOM snapshot and inspect the page before retrying."
}

/// Marks a request that ended without a result because its access was removed.
private let browserAccessRevokedKey = "access_revoked"

private let browserNames = ["chrome", "firefox", "safari"]

func browserContentBooleanValue(_ raw: Any) -> Bool? {
    guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
    return value.boolValue
}

func browserContentCursorValue(_ raw: Any) -> String? {
    guard let value = raw as? String,
          value.range(of: "^bcp-[0-9a-f]{48}$", options: .regularExpression) != nil else { return nil }
    return value
}

func browserActionFallbackValue(
    _ raw: Any?,
    action: Any?,
    delivered: Any?,
    outcomeUnknown: Any?,
    verified: Any?
) -> String? {
    guard let action = action as? String, action == "click",
          let value = raw as? String, value == "computer_use_visual",
          browserContentBooleanValue(delivered ?? NSNull()) == false,
          browserContentBooleanValue(outcomeUnknown ?? NSNull()) == false,
          browserContentBooleanValue(verified ?? NSNull()) == false else { return nil }
    return value
}

private let browserFileInputVisualFallbackMessage = "Take a fresh mac_computer_use screenshot of the browser, then use its screenshot-anchored visual UI to open the native file chooser and select only the user-designated file. This action does not select or upload files."

/// Extensions before 1.0.1 send no message with a snapshot that was read.
func browserReplyMessage(_ result: [String: Any]) -> String {
    if let message = result["message"] as? String { return message }
    guard browserContentBooleanValue(result["connected"] ?? NSNull()) == true else { return "Browser connection is unavailable." }
    return browserContentBooleanValue(result["ok"] ?? NSNull()) == true
        ? "The browser answered the request." : "The browser answered without details."
}

private let browserAccessPolicyDenialMessage = "The browser request is denied by the local app access policy."

private func isExactBrowserLivenessAcknowledgement(_ response: [String: Any], browser: String,
                                                   requestID: String) -> Bool {
    Set(response.keys) == Set(["request_id", "type", "browser"])
        && response["request_id"] as? String == requestID
        && response["type"] as? String == "diagnostics_pong"
        && response["browser"] as? String == browser
}

private final class BrowserPeer {
    let browser: String
    let descriptor: Int32
    let ioLock = NSLock()
    let responseChannel: BrowserNativeResponseChannel
    private let state = NSCondition()
    private var retired = false
    private var descriptorClosed = false
    private var users = 0
    init(browser: String, descriptor: Int32) {
        self.browser = browser
        self.descriptor = descriptor
        self.responseChannel = BrowserNativeResponseChannel(descriptor: descriptor)
    }

    func startResponseReader(onFailure: @escaping (Error) -> Void) -> Bool {
        guard acquireUse() else { return false }
        guard responseChannel.start(onFailure: onFailure, onExit: { [weak self] in self?.releaseUse() }) else {
            releaseUse()
            return false
        }
        return true
    }

    func acquireUse() -> Bool {
        state.lock(); defer { state.unlock() }
        guard !retired else { return false }
        users += 1
        return true
    }

    func releaseUse() {
        state.lock(); defer { state.unlock() }
        users = max(0, users - 1)
        closeIfUnused()
        state.broadcast()
    }

    var isRetired: Bool {
        state.lock(); defer { state.unlock() }
        return retired
    }

    func retire() {
        state.lock(); defer { state.unlock() }
        guard !retired else { return }
        retired = true
        responseChannel.stop()
        _ = shutdown(descriptor, SHUT_RDWR)
        closeIfUnused()
        state.broadcast()
    }

    private func closeIfUnused() {
        guard retired && users == 0 && !descriptorClosed else { return }
        descriptorClosed = true
        close(descriptor)
    }
}

private final class SafariBrowserRequest {
    let id: String
    let payload: [String: Any]
    let cancellation: Cancellation?
    var response: [String: Any]?
    var dispatched = false
    /// The caller already has its answer, so the request must not be sent any more.
    var ended = false
    init(id: String, payload: [String: Any], cancellation: Cancellation?) {
        self.id = id
        self.payload = payload
        self.cancellation = cancellation
    }
}

private final class BrowserBridge {
    private static let diagnosticsProbeTimeout: TimeInterval = 0.75
    private let lock = NSLock()
    private var peers: [String: BrowserPeer] = [:]
    private var startupError: String?
    private let safariSetupLock = NSLock()
    private var safariSetupAttempted = false
    private var safariSetupError: String?
    private var proxyOwnerActive = false
    private let takeoverLock = NSLock()
    // Set when this process takes the bridge over, while the extensions are still reconnecting to it.
    private var peerGraceDeadline: Date?
    private let safariQueue = NSCondition()
    private var safariRequests: [SafariBrowserRequest] = []
    private var safariPending: [String: SafariBrowserRequest] = [:]
    private var safariPollers = 0
    // NSCondition has no try-lock API in Swift; this short-held mirror lock protects the
    // poller count snapshot so diagnostics never wait for the Safari request condition.
    private let safariPollerSnapshotLock = NSLock()
    private var safariPollerCountSnapshot = 0
    private var safariPollerGraceDeadline: Date?

    init() {
        do {
            let listener = try BrowserNativeWire.bindAndListen()
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.acceptConnections(listener, safari: false) }
        } catch {
            startupError = error.localizedDescription
            proxyOwnerActive = BrowserNativeWire.activeOwnerAfterBindError(error, at: BrowserNativeWire.socketPath)
        }
    }

    private var isProxying: Bool {
        lock.lock(); defer { lock.unlock() }
        return proxyOwnerActive
    }

    /// Becomes the owner after the previous one has gone. Binding refuses while any owner still answers, so two
    /// servers that try at once end with one owner. Returns false when this process is still not the owner.
    private func takeOverBridge() -> Bool {
        takeoverLock.lock(); defer { takeoverLock.unlock() }
        guard isProxying else { return true }
        guard let listener = try? BrowserNativeWire.bindAndListen() else { return false }
        lock.lock()
        proxyOwnerActive = false
        startupError = nil
        peerGraceDeadline = Date().addingTimeInterval(5)
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.acceptConnections(listener, safari: false) }
        return true
    }

    /// The browser's native host tries to reconnect several times a second after its owner has gone.
    private func waitForReconnectingPeer(_ browser: String, cancellation: Cancellation?) throws {
        guard browser == "chrome" || browser == "firefox" else { return }
        while true {
            lock.lock()
            let waiting = peers[browser] == nil && (peerGraceDeadline ?? .distantPast) > Date()
            lock.unlock()
            guard waiting else { return }
            try cancellation?.check()
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// Reports only this process's in-memory handshake/poller state. It never probes a socket or contacts an extension.
    func diagnosticRegistrationEvidence() -> [String: BrowserBridgeRegistrationEvidence] {
        // Handshake completion sends while holding this lock. Diagnostics must not wait behind that I/O.
        guard lock.try() else {
            return BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: false, setupSucceeded: false, snapshotLockAcquired: false,
                chromePeerRegistered: false, firefoxPeerRegistered: false)
        }
        let ownerAvailable = !proxyOwnerActive
        let setupSucceeded = startupError == nil
        let chromePeerRegistered = peers["chrome"] != nil
        let firefoxPeerRegistered = peers["firefox"] != nil
        lock.unlock()

        guard ownerAvailable, setupSucceeded else {
            return BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: ownerAvailable, setupSucceeded: setupSucceeded, snapshotLockAcquired: true,
                chromePeerRegistered: chromePeerRegistered, firefoxPeerRegistered: firefoxPeerRegistered)
        }

        // Do not contend with Safari setup or its condition. A setup failure makes only Safari
        // evidence unknown; Chrome/Firefox results above remain useful.
        let safariSetupLockAcquired = safariSetupLock.try()
        var safariSetupAvailable = false
        if safariSetupLockAcquired {
            safariSetupAvailable = !safariSetupAttempted || safariSetupError == nil
            safariSetupLock.unlock()
        }

        let safariSnapshotLockAcquired = safariPollerSnapshotLock.try()
        var safariPollerCount: Int?
        if safariSnapshotLockAcquired {
            safariPollerCount = safariPollerCountSnapshot
            safariPollerSnapshotLock.unlock()
        }
        return BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
            ownerAvailable: ownerAvailable, setupSucceeded: setupSucceeded, snapshotLockAcquired: true,
            chromePeerRegistered: chromePeerRegistered, firefoxPeerRegistered: firefoxPeerRegistered,
            safariSnapshotLockAcquired: safariSnapshotLockAcquired,
            safariSetupAvailable: safariSetupAvailable,
            safariPollerCount: safariPollerCount)
    }

    func diagnosticLivenessEvidence(enabled: Bool,
                                    cancellation: Cancellation?) throws -> [String: BrowserBridgeLivenessEvidence] {
        guard enabled else { return [:] }
        var evidence: [String: BrowserBridgeLivenessEvidence] = [:]
        for browser in ["chrome", "firefox"] {
            try cancellation?.check()
            if isProxying {
                var requestStarted = false
                do {
                    let result = try BrowserNativeWire.proxyRequest(
                        browser: browser, payload: ["command": "diagnostics_ping"],
                        cancellation: cancellation, requestStarted: { requestStarted = true },
                        timeout: Self.diagnosticsProbeTimeout)
                    evidence[browser] = Self.proxiedLivenessEvidence(result, browser: browser)
                } catch is CancelledError {
                    throw CancelledError()
                } catch BrowserNativeWireError.timedOut {
                    evidence[browser] = .probeTimedOut
                } catch {
                    if !requestStarted, takeOverBridge() {
                        try waitForReconnectingPeer(browser, cancellation: cancellation)
                        evidence[browser] = try probeConnectedBrowser(browser, cancellation: cancellation)
                    } else {
                        evidence[browser] = .unavailable
                    }
                }
                continue
            }
            try waitForReconnectingPeer(browser, cancellation: cancellation)
            evidence[browser] = try probeConnectedBrowser(browser, cancellation: cancellation)
        }
        return evidence
    }

    private func probeConnectedBrowser(_ browser: String,
                                       cancellation: Cancellation?) throws -> BrowserBridgeLivenessEvidence {
        guard browser == "chrome" || browser == "firefox" else { return .unavailable }
        lock.lock()
        let peer = peers[browser]
        let acquired = peer?.acquireUse() ?? false
        lock.unlock()
        guard let peer, acquired else { return .noConnectedPeer }
        defer { peer.releaseUse() }
        guard peer.ioLock.try() else { return .bridgeBusy }
        defer { peer.ioLock.unlock() }
        try cancellation?.check()

        var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(peer.descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout,
                       socklen_t(MemoryLayout<timeval>.size))
        let requestID = UUID().uuidString
        do {
            let response = try peer.responseChannel.sendAndWait(
                ["command": "diagnostics_ping", "request_id": requestID],
                requestID: requestID, timeout: Self.diagnosticsProbeTimeout,
                cancellation: cancellation, isLivenessProbe: true)
            return isExactBrowserLivenessAcknowledgement(response, browser: browser, requestID: requestID)
                ? .responding : .invalidResponse
        } catch is CancelledError {
            throw CancelledError()
        } catch BrowserNativeResponseChannelError.timedOut {
            return .probeTimedOut
        } catch BrowserNativeResponseChannelError.livenessProbePending {
            return .probePending
        } catch BrowserNativeResponseChannelError.responseMismatch {
            return .invalidResponse
        } catch {
            retire(peer, browser: browser)
            return .unavailable
        }
    }

    private func proxiedLivenessProbe(browser: String,
                                     cancellation: Cancellation) throws -> [String: Any] {
        guard browser == "chrome" || browser == "firefox" else {
            return ["browser": browser, "evidence_code": BrowserBridgeLivenessEvidence.unavailable.rawValue]
        }
        let evidence = try probeConnectedBrowser(browser, cancellation: cancellation)
        return ["browser": browser, "evidence_code": evidence.rawValue]
    }

    private static func proxiedLivenessEvidence(_ result: [String: Any],
                                               browser: String) -> BrowserBridgeLivenessEvidence {
        guard Set(result.keys) == Set(["browser", "evidence_code"]),
              result["browser"] as? String == browser,
              let errorCode = result["evidence_code"] as? String,
              let evidence = BrowserBridgeLivenessEvidence(rawValue: errorCode),
              evidence != .notProbed else { return .invalidResponse }
        return evidence
    }

    /// Count and mirror change atomically under the short-held snapshot lock.
    private func incrementSafariPollerCountLocked() {
        safariPollerSnapshotLock.lock()
        safariPollers += 1
        safariPollerCountSnapshot = safariPollers
        safariPollerSnapshotLock.unlock()
    }

    /// Count and mirror change atomically under the short-held snapshot lock.
    private func decrementSafariPollerCountLocked() {
        safariPollerSnapshotLock.lock()
        safariPollers -= 1
        safariPollerCountSnapshot = safariPollers
        safariPollerSnapshotLock.unlock()
    }

    private func hasSafariAppGroupEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(
                task, "com.apple.security.application-groups" as CFString, nil
              ) as? [String] else { return false }
        return groups.contains(BrowserNativeWire.safariAppGroup)
    }

    private func ensureSafariListener() -> String? {
        safariSetupLock.lock()
        defer { safariSetupLock.unlock() }
        guard !safariSetupAttempted else { return safariSetupError }
        safariSetupAttempted = true
        guard hasSafariAppGroupEntitlement() else {
            safariSetupError = "This MacControl server has no Safari app-group entitlement. Use the packaged MacControlHelper or configure the shared App Group."
            return safariSetupError
        }
        guard let path = BrowserNativeWire.safariSocketPath else {
            safariSetupError = "This MacControl server has no Safari app-group entitlement. Use the packaged MacControlHelper or configure the shared App Group."
            return safariSetupError
        }
        do {
            let listener = try BrowserNativeWire.bindAndListen(at: path)
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.acceptConnections(listener, safari: true) }
        } catch { safariSetupError = error.localizedDescription }
        return safariSetupError
    }

    func request(browser: String, payload: [String: Any], cancellation: Cancellation?) throws -> [String: Any] {
        do {
            return try waitForReply(browser: browser, payload: payload, cancellation: cancellation)
        } catch let revoked as BrowserAccessRevokedError {
            guard revoked.dispatched, browserRequestMayChangeState(payload) else { return [browserAccessRevokedKey: true] }
            let command = payload["command"] as? String ?? ""
            return ["browser": browser, "source": "mac-control", "connected": false, "user_action_required": true,
                    "delivered": NSNull(), "outcome_unknown": true, "status": "unknown",
                    "message": "Access to this browser was removed in MacControl after the \(command) request was sent, so MacControl stopped waiting. The browser may already have carried it out. \(browserUnknownOutcomeGuidance(command))"]
        }
    }

    private func waitForReply(browser: String, payload: [String: Any],
                              cancellation: Cancellation?) throws -> [String: Any] {
        var mayRetryProxy = true
        while isProxying {
            var requestStarted = false
            do {
                return try BrowserNativeWire.proxyRequest(browser: browser, payload: payload, cancellation: cancellation,
                                                          requestStarted: { requestStarted = true })
            }
            catch let error as CancelledError { throw error }
            catch is BrowserAccessRevokedError { throw BrowserAccessRevokedError(dispatched: requestStarted) }
            catch {
                // Nothing was asked of the owner yet, so asking again cannot repeat an action.
                if !requestStarted {
                    if takeOverBridge() { break }
                    if mayRetryProxy { mayRetryProxy = false; continue }
                }
                let command = payload["command"] as? String ?? ""
                let mayChangeState = browserRequestMayChangeState(payload)
                let outcomeUnknown = mayChangeState && requestStarted
                var result: [String: Any] = ["browser": browser, "source": "\(browser)-web-extension", "connected": false,
                                             "user_action_required": true, "busy": true, "owner_active": true,
                                             "message": outcomeUnknown
                                                ? "The active browser bridge stopped replying after the \(command) request may have been dispatched. \(browserUnknownOutcomeGuidance(command)) Details: \(error.localizedDescription)"
                                                : "The active MacControl browser bridge could not answer this request. Details: \(error.localizedDescription)"]
                if mayChangeState {
                    result["outcome_unknown"] = outcomeUnknown
                    result["delivered"] = outcomeUnknown ? NSNull() : false
                }
                return result
            }
        }
        if browser == "safari" { return try safariRequest(payload, cancellation: cancellation) }
        guard browser == "chrome" || browser == "firefox" else { return ["message": "Unsupported browser source."] }
        try waitForReconnectingPeer(browser, cancellation: cancellation)
        lock.lock()
        let peer = peers[browser]
        let acquired = peer?.acquireUse() ?? false
        let startError = startupError
        lock.unlock()
        guard let peer, acquired else {
            let ownerActive = startError?.contains("Another MacControl browser bridge is already running") ?? false
            let suffix = startError.map { " Bridge setup failed: \($0)" } ?? ""
            return ["browser": browser, "source": "\(browser)-web-extension",
                    "connected": false, "user_action_required": true, "busy": ownerActive, "owner_active": ownerActive,
                    "message": "No \(browser.capitalized) extension is connected. In that browser, grant this site in the extension popup and connect MacControl in the extension settings. Then retry.\(suffix)"]
        }
        defer { peer.releaseUse() }
        while !peer.ioLock.try() {
            try cancellation?.check()
            Thread.sleep(forTimeInterval: 0.01)
        }
        defer { peer.ioLock.unlock() }
        guard !peer.isRetired else {
            return ["browser": browser, "source": "\(browser)-web-extension", "connected": false,
                    "user_action_required": true,
                    "message": "The \(browser.capitalized) extension reconnected before this request could be sent. Retry the request."]
        }
        let command = payload["command"] as? String ?? ""
        let mayChangeState = browserRequestMayChangeState(payload)
        var dispatched = false
        var sent = false
        do {
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            _ = setsockopt(peer.descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let requestID = UUID().uuidString
            var request = payload
            request["request_id"] = requestID
            let response = try peer.responseChannel.sendAndWait(
                request, requestID: requestID, timeout: 30, cancellation: cancellation,
                isLivenessProbe: command == "diagnostics_ping", beforeWrite: {
                try cancellation?.check()
                sent = true
                if mayChangeState { dispatched = true }
            })
            guard response["request_id"] as? String == requestID else {
                throw NSError(domain: "MacControlBrowser", code: 10,
                              userInfo: [NSLocalizedDescriptionKey: "The browser replied with a mismatched request ID."])
            }
            if command == "diagnostics_ping",
               !isExactBrowserLivenessAcknowledgement(response, browser: browser, requestID: requestID) {
                throw BrowserNativeResponseChannelError.responseMismatch
            }
            var result = response
            result["browser"] = browser
            result["source"] = "\(browser)-web-extension"
            result["connected"] = true
            if mayChangeState { result["outcome_unknown"] = result["outcome_unknown"] as? Bool ?? false }
            return result
        } catch let error as CancelledError {
            if sent && command != "diagnostics_ping" { retire(peer, browser: browser) }
            // MCP intentionally suppresses a cancelled call's result. After navigation dispatch, callers must
            // inspect the tab before retrying rather than treating cancellation as proof that nothing happened.
            throw error
        } catch is BrowserAccessRevokedError {
            // Closing the connection also tells the extension to drop a request it has not carried out yet.
            if sent { retire(peer, browser: browser) }
            throw BrowserAccessRevokedError(dispatched: sent)
        } catch BrowserNativeResponseChannelError.timedOut where command == "diagnostics_ping" {
            throw BrowserNativeResponseChannelError.timedOut
        } catch BrowserNativeResponseChannelError.livenessProbePending where command == "diagnostics_ping" {
            throw BrowserNativeResponseChannelError.livenessProbePending
        } catch {
            retire(peer, browser: browser)
            let outcomeUnknown = mayChangeState && dispatched
            var result: [String: Any] = ["browser": browser, "source": "\(browser)-web-extension", "connected": false,
                                         "user_action_required": true,
                                         "message": outcomeUnknown
                                            ? "The \(browser.capitalized) extension disconnected after the \(command) request may have been dispatched. \(browserUnknownOutcomeGuidance(command)) Details: \(error.localizedDescription)"
                                            : "The \(browser.capitalized) extension disconnected before replying. Reopen its popup, confirm site permission, and retry. Details: \(error.localizedDescription)"]
            if mayChangeState {
                result["outcome_unknown"] = outcomeUnknown
                result["delivered"] = outcomeUnknown ? NSNull() : false
            }
            return result
        }
    }

    private func retire(_ peer: BrowserPeer, browser: String) {
        lock.lock()
        if peers[browser] === peer { peers[browser] = nil }
        lock.unlock()
        peer.retire()
    }

    private func acceptConnections(_ listener: Int32, safari: Bool) {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor < 0 {
                if errno == EINTR { continue }
                return
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                if safari { self?.handleSafariMessage(descriptor) } else { self?.handleNativeMessage(descriptor) }
            }
        }
    }

    private func safariRequest(_ payload: [String: Any], cancellation: Cancellation?) throws -> [String: Any] {
        try cancellation?.check()
        let setupError = ensureSafariListener()
        guard setupError == nil else {
            let ownerActive = setupError?.contains("Another MacControl browser bridge is already running") ?? false
            return ["browser": "safari", "source": "safari-web-extension", "connected": false,
                    "user_action_required": true, "busy": ownerActive, "owner_active": ownerActive,
                    "message": "Safari bridge is not available. Enable the generated Safari app extension and run MacControlHelper with the shared App Group entitlement. Details: \(setupError ?? "unknown setup error")"]
        }
        try cancellation?.check()
        let id = UUID().uuidString
        let request = SafariBrowserRequest(id: id, payload: payload, cancellation: cancellation)
        safariQueue.lock()
        defer { safariQueue.unlock() }
        if safariPollerGraceDeadline == nil {
            safariPollerGraceDeadline = Date().addingTimeInterval(3)
        }
        let pollDeadline = safariPollerGraceDeadline ?? Date()
        while safariPollers == 0 && Date() < pollDeadline {
            try cancellation?.check()
            _ = safariQueue.wait(until: min(pollDeadline, Date().addingTimeInterval(0.05)))
        }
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
                try cancellation?.check()
                _ = safariQueue.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
            }
        } catch {
            endSafariRequestLocked(request)
            safariQueue.broadcast()
            if error is BrowserAccessRevokedError { throw BrowserAccessRevokedError(dispatched: request.dispatched) }
            // A cancelled MCP call receives no tool result; a dispatched navigation must be inspected before retry.
            throw error
        }
        let response = request.response
        endSafariRequestLocked(request)
        guard let response else {
            let command = payload["command"] as? String ?? ""
            let mayChangeState = browserRequestMayChangeState(payload)
            let outcomeUnknown = mayChangeState && request.dispatched
            var result: [String: Any] = ["browser": "safari", "source": "safari-web-extension", "connected": false,
                                         "user_action_required": true,
                                         "message": outcomeUnknown
                                            ? "Safari did not reply after the \(command) request may have been dispatched. \(browserUnknownOutcomeGuidance(command))"
                                            : "Safari did not answer before the action was dispatched. Check the Safari extension and site permission, then retry."]
            if mayChangeState {
                result["outcome_unknown"] = outcomeUnknown
                result["delivered"] = outcomeUnknown ? NSNull() : false
            }
            return result
        }
        var result = response
        result["browser"] = "safari"
        result["source"] = "safari-web-extension"
        result["connected"] = true
        if browserRequestMayChangeState(payload) {
            result["outcome_unknown"] = result["outcome_unknown"] as? Bool ?? false
        }
        return result
    }

    private func handleSafariMessage(_ descriptor: Int32) {
        defer { close(descriptor) }
        do {
            let message = try BrowserNativeWire.receive(from: descriptor)
            switch message["type"] as? String {
            case "poll":
                safariQueue.lock()
                incrementSafariPollerCountLocked()
                safariQueue.broadcast()
                let deadline = Date().addingTimeInterval(25)
                while safariRequests.isEmpty && safariQueue.wait(until: deadline) {}
                let request = safariRequests.isEmpty ? nil : safariRequests.removeFirst()
                decrementSafariPollerCountLocked()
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

    /// Takes a request that Safari has not received out of the queue, so a later poll cannot send it.
    private func endSafariRequestLocked(_ request: SafariBrowserRequest) {
        request.ended = true
        safariRequests.removeAll { $0 === request }
        safariPending[request.id] = nil
    }

    private func markDispatched(_ request: SafariBrowserRequest) throws {
        safariQueue.lock()
        defer { safariQueue.unlock() }
        try request.cancellation?.check()
        // A poll can take the request just before its caller stops waiting.
        guard !request.ended else {
            throw NSError(domain: "MacControlBrowser", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: "The browser request ended before it was sent."])
        }
        request.dispatched = true
        safariQueue.broadcast()
    }

    private func handleNativeMessage(_ descriptor: Int32) {
        var peerClosed = false
        do {
            let first = try BrowserNativeWire.receive(from: descriptor)
            if first["type"] as? String == "proxy_request" {
                handleProxyRequest(descriptor, message: first)
                return
            }
            guard first["type"] as? String == "hello",
                  let browser = first["browser"] as? String,
                  browser == "chrome" || browser == "firefox" else {
                throw NSError(domain: "MacControlBrowser", code: 11,
                              userInfo: [NSLocalizedDescriptionKey: "The native host sent an invalid browser handshake."])
            }
            let peer = BrowserPeer(browser: browser, descriptor: descriptor)
            // One profile at a time: replacing a live connection would only make its extension reconnect and replace
            // this one. A restarted extension's old connection is about to close, so give it time to.
            let deadline = Date().addingTimeInterval(3)
            lock.lock()
            while peers[browser] != nil {
                guard Date() < deadline else {
                    lock.unlock()
                    try? BrowserNativeWire.send(["type": "refused", "browser": browser], to: descriptor)
                    close(descriptor)
                    return
                }
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.05)
                lock.lock()
            }
            peers[browser] = peer
            do {
                try BrowserNativeWire.send(["type": "ready", "browser": browser], to: descriptor)
                guard peer.startResponseReader(onFailure: { [weak self, weak peer] _ in
                    guard let self, let peer else { return }
                    self.retire(peer, browser: browser)
                }) else {
                    throw NSError(domain: "MacControlBrowser", code: 12,
                                  userInfo: [NSLocalizedDescriptionKey: "The browser response reader could not start."])
                }
                lock.unlock()
            } catch {
                let shouldRetirePeer = peers[browser] === peer
                if shouldRetirePeer { peers[browser] = nil }
                lock.unlock()
                if shouldRetirePeer {
                    peer.retire()
                    peerClosed = true
                }
                throw error
            }
        } catch {
            if !peerClosed { close(descriptor) }
        }
    }

    private func handleProxyRequest(_ descriptor: Int32, message: [String: Any]) {
        defer { close(descriptor) }
        do {
            try BrowserNativeWire.serveProxyRequest(on: descriptor, message: message) { browser, payload, cancellation in
                if payload["command"] as? String == "diagnostics_ping" {
                    return try self.proxiedLivenessProbe(browser: browser, cancellation: cancellation)
                }
                return try self.request(browser: browser, payload: payload, cancellation: cancellation)
            }
        } catch { return }
    }
}

final class BrowserControl {
    private let bridge = BrowserBridge()
    private let actions: Set<String> = ["click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view"]

    var diagnosticRegistrationEvidence: [String: BrowserBridgeRegistrationEvidence] {
        bridge.diagnosticRegistrationEvidence()
    }

    func diagnosticLivenessEvidence(enabled: Bool,
                                    cancellation: Cancellation?) throws -> [String: BrowserBridgeLivenessEvidence] {
        try bridge.diagnosticLivenessEvidence(enabled: enabled, cancellation: cancellation)
    }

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

    private func invalidNavigation(browser: Any?, tabID: Any?, url: String?, message: String) -> [String: Any] {
        toolResult(["browser": browser as? String ?? "unknown", "source": "mac-control", "connected": false,
                    "user_action_required": false, "busy": false, "owner_active": false,
                    "tab_id": tabID as? Int ?? 0, "url": url.map(redactURL) ?? "",
                    "delivered": false, "outcome_unknown": false, "verified": false, "message": message])
    }

    private func invalidDownload(browser: Any?, tabID: Any?, message: String) -> [String: Any] {
        toolResult(["browser": browser as? String ?? "unknown", "source": "mac-control", "connected": false,
                    "user_action_required": false, "busy": false, "owner_active": false,
                    "tab_id": tabID as? Int ?? 0, "download_ref": NSNull(), "status": "invalid",
                    "bytes_received": NSNull(), "file_size": NSNull(), "destination": "browser_default_downloads",
                    "delivered": false, "outcome_unknown": false, "message": message])
    }

    private func invalidDownloadStatus(browser: Any?, tabID: Any?, message: String) -> [String: Any] {
        toolResult(["browser": browser as? String ?? "unknown", "source": "mac-control", "connected": false,
                    "user_action_required": false, "busy": false, "owner_active": false,
                    "tab_id": tabID as? Int ?? 0, "download_ref": NSNull(),
                    "status": "unknown", "bytes_received": NSNull(), "file_size": NSNull(),
                    "destination": "browser_default_downloads", "message": message])
    }

    private func unsupportedDownload(browser: String, tabID: Int, downloadRef: String? = nil,
                                     statusOnly: Bool) -> [String: Any] {
        var result: [String: Any] = ["browser": browser, "source": "mac-control", "connected": false,
                                     "user_action_required": false, "busy": false, "owner_active": false,
                                     "tab_id": tabID, "download_ref": downloadRef.map { $0 as Any } ?? NSNull(),
                                     "status": "unsupported", "bytes_received": NSNull(), "file_size": NSNull(),
                                     "destination": "browser_default_downloads",
                                     "message": "Safari download tracking is unsupported in this increment."]
        if !statusOnly {
            result["delivered"] = false
            result["outcome_unknown"] = false
        }
        return toolResult(result)
    }

    private func validDownloadReference(_ raw: Any?) -> String? {
        guard let value = raw as? String,
              value.range(of: "^bcd-[0-9a-f]{48}$", options: .regularExpression) != nil else { return nil }
        return value
    }

    private func currentBrowserProcessIdentity(
        browserKind: String,
        includeProcessStartIdentity: Bool = false
    ) -> BrowserProcessIdentityResolution {
        guard let expectedBundleIdentifier = AppAccessPolicyEnforcement.browserBundleIdentifier(
            for: browserKind) else { return .missing }
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: expectedBundleIdentifier)
        guard !applications.isEmpty else { return .missing }
        guard applications.count == 1 else { return .ambiguous }
        guard let application = applications.first,
              !application.isTerminated,
              application.processIdentifier > 0,
              let bundleIdentifier = application.bundleIdentifier else { return .unavailable }
        if includeProcessStartIdentity {
            guard let processStart = processStartTime(application.processIdentifier) else { return .unavailable }
            return .identifiedProcess(bundleIdentifier: bundleIdentifier,
                                      pid: application.processIdentifier,
                                      processStartSeconds: processStart.tv_sec,
                                      processStartMicroseconds: Int(processStart.tv_usec),
                                      isRunning: true)
        }
        return .identified(bundleIdentifier: bundleIdentifier, isRunning: true)
    }

    private func policyDenied(_ name: String, browser: String,
                              arguments: [String: Any]) -> [String: Any] {
        let refusal = AppAccessPolicyEnforcement.browserProcessRefusal(
            state: AppApprovalStore.policy(), browserKind: browser, tool: name,
            processIdentity: currentBrowserProcessIdentity(browserKind: browser))
        let message = refusal ?? browserAccessPolicyDenialMessage
        switch name {
        case "mac_browser_tabs":
            return toolResult(["browser": browser, "source": "mac-control", "connected": false,
                               "user_action_required": refusal != nil, "busy": false, "owner_active": false,
                               "tabs": [], "message": message])
        case "mac_browser_snapshot":
            return toolResult(["browser": browser, "source": "mac-control", "connected": false,
                               "user_action_required": refusal != nil, "busy": false, "owner_active": false,
                               "tab_id": arguments["tab_id"] as? Int ?? 0, "url": "", "title": "",
                               "items": [], "truncated": false,
                               "message": message])
        case "mac_browser_action":
            return invalidAction(browser: browser, tabID: arguments["tab_id"],
                                 action: arguments["action"], message: message)
        case "mac_browser_navigate":
            return invalidNavigation(browser: browser, tabID: arguments["tab_id"],
                                     url: nil,
                                     message: message)
        case "mac_browser_download":
            return invalidDownload(browser: browser, tabID: arguments["tab_id"],
                                   message: message)
        case "mac_browser_download_status":
            return invalidDownloadStatus(browser: browser, tabID: arguments["tab_id"],
                                         message: message)
        default:
            return invalid(browser: browser, message: message)
        }
    }

    private func normalizedNavigationURL(_ raw: Any?) -> String? {
        guard let raw = raw as? String, !raw.isEmpty, raw.unicodeScalars.count <= 4_096,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let disallowed = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard raw.unicodeScalars.allSatisfy({ !disallowed.contains($0) }),
              let separator = raw.range(of: "://") else { return nil }
        let authorityStart = separator.upperBound
        let authorityEnd = raw[authorityStart...].firstIndex(where: { "/?#".contains($0) }) ?? raw.endIndex
        guard !raw[authorityStart..<authorityEnd].contains("@"),
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url, url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url.absoluteString
    }

    private func redactURL(_ raw: String) -> String {
        if var components = URLComponents(string: raw) {
            components.query = nil
            components.fragment = nil
            if let value = components.string { return value }
        }
        return String(raw.prefix { $0 != "?" && $0 != "#" })
    }

    private func redactBrowserURLs(_ result: [String: Any]) -> [String: Any] {
        var sanitized = result
        if let url = result["url"] as? String { sanitized["url"] = redactURL(url) }
        if let tabs = result["tabs"] as? [[String: Any]] {
            sanitized["tabs"] = tabs.map { tab -> [String: Any] in
                var sanitizedTab = tab
                if let url = tab["url"] as? String { sanitizedTab["url"] = redactURL(url) }
                return sanitizedTab
            }
        }
        return sanitized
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
        let contentItem: [String: Any] = [
            "type": "object",
            "properties": [
                "type": ["type": "string", "enum": ["heading", "paragraph", "list_item", "table_cell"]],
                "text": ["type": "string", "maxLength": 400]
            ],
            "required": ["type", "text"],
            "additionalProperties": false
        ]
        let browserSnapshotItem: [String: Any] = [
            "type": "object",
            "properties": [
                "role": string,
                "text": string,
                "tag": string,
                "type": string,
                "disabled": ["type": "boolean"],
                "checked": ["type": "boolean"],
                "file_selected": ["type": "boolean",
                                  "description": "Optional and present only for input[type=file]. True means its file list is non-empty; no file metadata is exposed."],
                "ref": string
            ],
            "required": ["role", "text", "tag", "ref"],
            "additionalProperties": false
        ]
        return [
            ["name": "mac_browser_tabs",
             "description": "List tabs from one browser extension source. Only explicitly authorized HTTP(S) sites expose their URL and title; URL query and fragment are redacted. An ungranted page is reported without its URL; grant access from that browser's extension controls. Chrome and Firefox use Native Messaging; Safari uses its app extension and the shared App Group. Multiple MCP servers share the active private bridge owner.",
             "inputSchema": ["type": "object", "properties": ["browser": browser], "required": ["browser"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "user_action_required": ["type": "boolean"], "busy": ["type": "boolean"],
                                      "owner_active": ["type": "boolean"], "tabs": ["type": "array"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "message"]),
             "annotations": ["readOnlyHint": true, "openWorldHint": false]],
            ["name": "mac_browser_snapshot",
             "description": "Read a bounded semantic DOM snapshot from an authorized tab. URL query and fragment, password fields, and field values are never returned. Set include_content to true to read visible headings, paragraphs, list items, and table cells. When page limits cause truncation, pass the single-use next_content_cursor to another include_content snapshot on the same unchanged page; no scrolling occurs. Each text item remains capped at 400 characters and its omitted tail cannot be continued. Content is omitted by default. Each snapshot invalidates prior refs; changed or unsuitable targets are rejected.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "max_items": ["type": "integer", "minimum": 1, "maximum": 100,
                                                                                   "description": "Maximum semantic elements to return; capped at 100."],
                                                                     "include_content": ["type": "boolean",
                                                                                         "description": "Opt in to reading bounded visible body text. Defaults to false."],
                                                                     "content_cursor": ["type": "string", "maxLength": 52,
                                                                                        "pattern": "^bcp-[0-9a-f]{48}$",
                                                                                        "description": "Single-use continuation from the same unchanged authorized document. Requires include_content:true; expired, reused, or stale cursors require a new snapshot."]],
                             "required": ["browser", "tab_id"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "url": string, "title": string,
                                      "items": ["type": "array", "items": browserSnapshotItem],
                                      "truncated": ["type": "boolean"], "content": ["type": "array", "maxItems": 40, "items": contentItem],
                                      "content_truncated": ["type": "boolean"], "next_content_cursor": ["type": "string", "maxLength": 52,
                                                                                                      "pattern": "^bcp-[0-9a-f]{48}$"],
                                      "user_action_required": ["type": "boolean"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "message"]),
             "annotations": ["readOnlyHint": true, "openWorldHint": false]],
            ["name": "mac_browser_navigate",
             "description": "Navigate one existing authorized tab to an absolute HTTP(S) URL without credentials. The current page and destination origin must already be granted in the browser extension; no permission is requested and no tab is created. Navigation can replace page state. The redacted URL removes query and fragment. delivered acknowledges tabs.update only; verified is always false because page load is not checked. If outcome_unknown is true, inspect the current tab or a fresh snapshot before retrying. Cancellation after dispatch returns no tool result; inspect before retrying.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "url": ["type": "string", "minLength": 1, "maxLength": 4096,
                                                                             "description": "Absolute HTTP(S) destination URL without username or password credentials; up to 4096 Unicode characters."]],
                             "required": ["browser", "tab_id", "url"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "url": string,
                                      "delivered": ["type": ["boolean", "null"], "description": "True acknowledges tabs.update; null means navigation may have been dispatched but its response was lost; false means it was not dispatched."],
                                      "outcome_unknown": ["type": "boolean"], "verified": ["type": "boolean"],
                                      "user_action_required": ["type": "boolean"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "tab_id", "url",
                                      "delivered", "outcome_unknown", "verified", "message"]),
             "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": false, "openWorldHint": true]],
            ["name": "mac_browser_download",
             "description": "Start one direct download in an existing authorized Chrome or Firefox tab; Safari is unsupported. The current site and destination origin must already be granted, and download tracking must already be enabled from the extension popup. Uses the browser profile's normal cookies, default downloads destination, filename handling, and save-dialog behavior; no filename, path, headers, or body can be supplied or returned. This changes browser state. If outcome_unknown is true or the call is cancelled after dispatch, inspect the browser download manager before retrying.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "url": ["type": "string", "minLength": 1, "maxLength": 4096,
                                                                             "description": "Absolute HTTP(S) download URL without username or password credentials; up to 4096 Unicode characters."]],
                             "required": ["browser", "tab_id", "url"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "download_ref": ["type": ["string", "null"], "maxLength": 52,
                                                                           "pattern": "^bcd-[0-9a-f]{48}$"],
                                      "status": ["type": "string", "enum": ["started", "unknown", "permission_required", "unsupported", "unavailable", "limit_reached", "invalid"]],
                                      "bytes_received": ["type": ["integer", "null"]], "file_size": ["type": ["integer", "null"]],
                                      "destination": ["type": "string", "enum": ["browser_default_downloads"]],
                                      "delivered": ["type": ["boolean", "null"]], "outcome_unknown": ["type": "boolean"],
                                      "user_action_required": ["type": "boolean"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "tab_id", "download_ref",
                                      "status", "bytes_received", "file_size", "destination", "delivered", "outcome_unknown", "message"]),
             "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": false, "openWorldHint": true]],
            ["name": "mac_browser_download_status",
             "description": "Read status for a download started by mac_browser_download, restricted to the same authorized browser tab and currently granted source/destination origins. This is read-only: it never opens, cancels, removes, or reads file contents. Returns status and byte counts only, never URL, filename, or local path. Safari download tracking is unsupported.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "download_ref": ["type": "string", "minLength": 52, "maxLength": 52,
                                                                                      "pattern": "^bcd-[0-9a-f]{48}$",
                                                                                      "description": "Opaque session reference bound to this browser tab. It can be reused for status reads and expires after 30 minutes."]],
                             "required": ["browser", "tab_id", "download_ref"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "download_ref": ["type": ["string", "null"], "maxLength": 52,
                                                                           "pattern": "^bcd-[0-9a-f]{48}$"],
                                      "status": ["type": "string", "enum": ["in_progress", "complete", "interrupted", "cancelled", "unknown", "permission_required", "unavailable", "unsupported"]],
                                      "bytes_received": ["type": ["integer", "null"]], "file_size": ["type": ["integer", "null"]],
                                      "destination": ["type": "string", "enum": ["browser_default_downloads"]],
                                      "user_action_required": ["type": "boolean"], "message": string],
                                     ["browser", "source", "connected", "user_action_required", "tab_id", "download_ref",
                                      "status", "bytes_received", "file_size", "destination", "message"]),
             "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]],
            ["name": "mac_browser_action",
             "description": "Perform one structured action on a current snapshot ref. fill_text refuses password fields. Clicks can submit forms or trigger page actions; ask the user before consequential actions. A click on an input[type=file] is refused before dispatch and returns fallback=computer_use_visual so the caller can use a fresh screenshot and screenshot-anchored mac_computer_use UI with the native file chooser; no file is selected or uploaded. The file-input handoff accepts no file path, filename, file bytes, or file contents. If outcome_unknown is true, inspect a fresh snapshot before retrying.",
             "inputSchema": ["type": "object", "properties": ["browser": browser, "tab_id": tab,
                                                                     "ref": ["type": "string", "description": "A ref from mac_browser_snapshot for this tab."],
                                                                     "action": ["type": "string", "enum": ["click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view"],
                                                                                "description": "One structured action to perform on this ref."],
                                                                     "text": ["type": "string", "maxLength": 2000, "description": "Text for fill_text or select_option only; click rejects it, and it is never returned from the page."]],
                             "required": ["browser", "tab_id", "ref", "action"], "additionalProperties": false],
             "outputSchema": output(["browser": string, "source": string, "connected": ["type": "boolean"],
                                      "busy": ["type": "boolean"], "owner_active": ["type": "boolean"],
                                      "tab_id": integer, "action": string,
                                      "delivered": ["type": ["boolean", "null"], "description": "Null when the action may have been dispatched but no page response arrived."],
                                      "outcome_unknown": ["type": "boolean", "description": "True only when the action may have been dispatched but no page response arrived; inspect a fresh snapshot before retrying."],
                                      "verified": ["type": "boolean"], "user_action_required": ["type": "boolean"],
                                      "fallback": ["type": "string", "enum": ["computer_use_visual"],
                                                   "description": "When present, take a fresh mac_computer_use screenshot and use screenshot-anchored visual UI to open the native file chooser. This handoff does not select or upload a file."],
                                      "message": string],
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
            if name == "mac_browser_navigate" {
                return invalidNavigation(browser: arguments["browser"], tabID: arguments["tab_id"], url: nil,
                                         message: "Choose chrome, firefox, or safari.")
            }
            if name == "mac_browser_download" {
                return invalidDownload(browser: arguments["browser"], tabID: arguments["tab_id"],
                                       message: "Choose chrome, firefox, or safari.")
            }
            if name == "mac_browser_download_status" {
                return invalidDownloadStatus(browser: arguments["browser"], tabID: arguments["tab_id"],
                                             message: "Choose chrome, firefox, or safari.")
            }
            return invalid(browser: nil, message: "Choose chrome, firefox, or safari.")
        }
        var payload: [String: Any] = [:]
        var includeContent = false
        var unsupportedSafariDownload = false
        switch name {
        case "mac_browser_tabs":
            payload = ["command": "tabs"]
        case "mac_browser_snapshot":
            guard let tabID = arguments["tab_id"] as? Int, tabID >= 0 else {
                return invalid(browser: browser, message: "tab_id must be a non-negative integer.")
            }
            let maxItems = min(max(arguments["max_items"] as? Int ?? 60, 1), 100)
            payload = ["command": "snapshot", "tab_id": tabID, "max_items": maxItems]
            if let rawIncludeContent = arguments["include_content"] {
                guard let includeContentValue = browserContentBooleanValue(rawIncludeContent) else {
                    return invalid(browser: browser, message: "include_content must be a boolean.")
                }
                includeContent = includeContentValue
                if includeContent { payload["include_content"] = true }
            }
            if let rawContentCursor = arguments["content_cursor"] {
                guard includeContent else {
                    return invalid(browser: browser, message: "content_cursor requires include_content:true.")
                }
                guard let contentCursor = browserContentCursorValue(rawContentCursor) else {
                    return invalid(browser: browser, message: "content_cursor is not a valid continuation token.")
                }
                payload["content_cursor"] = contentCursor
            }
        case "mac_browser_navigate":
            guard let tabID = arguments["tab_id"] as? Int, tabID >= 0 else {
                return invalidNavigation(browser: browser, tabID: arguments["tab_id"], url: nil,
                                         message: "tab_id must be a non-negative integer.")
            }
            guard let destinationURL = normalizedNavigationURL(arguments["url"]) else {
                return invalidNavigation(browser: browser, tabID: tabID, url: nil,
                                         message: "url must be an absolute HTTP(S) URL without credentials, whitespace, or control characters.")
            }
            payload = ["command": "navigate", "tab_id": tabID, "url": destinationURL]
        case "mac_browser_download":
            let allowedArguments: Set<String> = ["browser", "tab_id", "url"]
            guard arguments.keys.allSatisfy({ allowedArguments.contains($0) }) else {
                return invalidDownload(browser: browser, tabID: arguments["tab_id"],
                                       message: "Only browser, tab_id, and url are accepted; filenames, paths, headers, and bodies are unsupported.")
            }
            guard let tabID = arguments["tab_id"] as? Int, tabID >= 0 else {
                return invalidDownload(browser: browser, tabID: arguments["tab_id"],
                                       message: "tab_id must be a non-negative integer.")
            }
            guard let destinationURL = normalizedNavigationURL(arguments["url"]) else {
                return invalidDownload(browser: browser, tabID: tabID,
                                       message: "url must be an absolute HTTP(S) URL without credentials, whitespace, or control characters.")
            }
            if browser == "safari" {
                unsupportedSafariDownload = true
            } else {
                payload = ["command": "download", "tab_id": tabID, "url": destinationURL]
            }
        case "mac_browser_download_status":
            let allowedArguments: Set<String> = ["browser", "tab_id", "download_ref"]
            guard arguments.keys.allSatisfy({ allowedArguments.contains($0) }) else {
                return invalidDownloadStatus(browser: browser, tabID: arguments["tab_id"],
                                             message: "Only browser, tab_id, and download_ref are accepted.")
            }
            guard let tabID = arguments["tab_id"] as? Int, tabID >= 0,
                  let downloadRef = validDownloadReference(arguments["download_ref"]) else {
                return invalidDownloadStatus(browser: browser, tabID: arguments["tab_id"],
                                             message: "tab_id or download_ref is invalid.")
            }
            if browser == "safari" {
                unsupportedSafariDownload = true
            } else {
                payload = ["command": "download_status", "tab_id": tabID, "download_ref": downloadRef]
            }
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

        let policyState = AppApprovalStore.policy()
        let processIdentity: BrowserProcessIdentityResolution?
        if case .managed = policyState {
            let needsProcessStartIdentity = (name == "mac_browser_tabs" || name == "mac_browser_snapshot" ||
                                             name == "mac_browser_download_status" ||
                                             name == "mac_browser_action" || name == "mac_browser_navigate" ||
                                             name == "mac_browser_download") &&
                (browser == "chrome" || browser == "firefox")
            processIdentity = currentBrowserProcessIdentity(
                browserKind: browser,
                includeProcessStartIdentity: needsProcessStartIdentity)
        } else {
            processIdentity = nil
        }
        if unsupportedSafariDownload {
            guard AppAccessPolicyEnforcement.allowsBrowserRequest(
                state: policyState, browserKind: browser, tool: name,
                processIdentity: processIdentity) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            if name == "mac_browser_download" {
                return unsupportedDownload(browser: browser, tabID: arguments["tab_id"] as? Int ?? 0,
                                           statusOnly: false)
            }
            return unsupportedDownload(browser: browser, tabID: arguments["tab_id"] as? Int ?? 0,
                                       downloadRef: arguments["download_ref"] as? String,
                                       statusOnly: true)
        }

        let isStillAllowed = {
            AppAccessPolicyEnforcement.allowsContinuedBrowserRequest(
                entryState: policyState, currentState: AppApprovalStore.policy(), browserKind: browser, tool: name)
        }
        let requestCancellation = BrowserRequestAccess.cancellation(following: cancellation, isAllowed: isStillAllowed)
        if name == "mac_browser_action" || name == "mac_browser_navigate" || name == "mac_browser_download" { try cancellation.check() }
        let dispatchedResult: [String: Any]
        if (name == "mac_browser_tabs" || name == "mac_browser_snapshot" ||
            name == "mac_browser_download_status"),
           (browser == "chrome" || browser == "firefox"), case .managed = policyState {
            guard let processIdentity,
                  AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: policyState, browserKind: browser, tool: name,
                    processIdentity: processIdentity),
                  let refreshedResult = try AppAccessPolicyEnforcement.dispatchBrowserObservationWithFreshPolicy(
                    browserKind: browser, tool: name,
                    initiallyResolvedIdentity: processIdentity,
                    resolveCurrentIdentity: {
                        currentBrowserProcessIdentity(browserKind: browser,
                                                      includeProcessStartIdentity: true)
                    },
                    loadCurrentPolicy: { AppApprovalStore.policy() },
                    dispatch: {
                        try cancellation.check()
                        return try bridge.request(browser: browser, payload: payload,
                                                  cancellation: requestCancellation)
                    }) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            dispatchedResult = refreshedResult
        } else if name == "mac_browser_action", (browser == "chrome" || browser == "firefox"),
           case .managed = policyState {
            guard let processIdentity,
                  AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: policyState, browserKind: browser, tool: name,
                    processIdentity: processIdentity),
                  let refreshedResult = try AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
                    browserKind: browser,
                    initiallyResolvedIdentity: processIdentity,
                    resolveCurrentIdentity: {
                        currentBrowserProcessIdentity(browserKind: browser,
                                                      includeProcessStartIdentity: true)
                    },
                    loadCurrentPolicy: { AppApprovalStore.policy() },
                    dispatch: {
                        try cancellation.check()
                        return try bridge.request(browser: browser, payload: payload,
                                                  cancellation: requestCancellation)
                    }) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            dispatchedResult = refreshedResult
        } else if name == "mac_browser_navigate", (browser == "chrome" || browser == "firefox"),
                  case .managed = policyState {
            guard let processIdentity,
                  AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: policyState, browserKind: browser, tool: name,
                    processIdentity: processIdentity),
                  let refreshedResult = try AppAccessPolicyEnforcement.dispatchBrowserNavigationWithFreshPolicy(
                    browserKind: browser,
                    initiallyResolvedIdentity: processIdentity,
                    resolveCurrentIdentity: {
                        currentBrowserProcessIdentity(browserKind: browser,
                                                      includeProcessStartIdentity: true)
                    },
                    loadCurrentPolicy: { AppApprovalStore.policy() },
                    dispatch: {
                        try cancellation.check()
                        return try bridge.request(browser: browser, payload: payload,
                                                  cancellation: requestCancellation)
                    }) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            dispatchedResult = refreshedResult
        } else if name == "mac_browser_download", (browser == "chrome" || browser == "firefox"),
                  case .managed = policyState {
            guard let processIdentity,
                  AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: policyState, browserKind: browser, tool: name,
                    processIdentity: processIdentity),
                  let refreshedResult = try AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(
                    browserKind: browser,
                    initiallyResolvedIdentity: processIdentity,
                    resolveCurrentIdentity: {
                        currentBrowserProcessIdentity(browserKind: browser,
                                                      includeProcessStartIdentity: true)
                    },
                    loadCurrentPolicy: { AppApprovalStore.policy() },
                    dispatch: {
                        try cancellation.check()
                        return try bridge.request(browser: browser, payload: payload,
                                                  cancellation: requestCancellation)
                    }) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            dispatchedResult = refreshedResult
        } else if (browser == "chrome" || browser == "firefox"), case .legacy = policyState {
            guard let result = try AppAccessPolicyEnforcement.dispatchBrowserRequestAfterLegacyEntryWithFreshPolicy(
                entryState: policyState,
                browserKind: browser,
                tool: name,
                resolveCurrentIdentity: {
                    currentBrowserProcessIdentity(browserKind: browser,
                                                  includeProcessStartIdentity: true)
                },
                loadCurrentPolicy: { AppApprovalStore.policy() },
                dispatch: {
                    try cancellation.check()
                    return try bridge.request(browser: browser, payload: payload,
                                              cancellation: requestCancellation)
                }) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            dispatchedResult = result
        } else {
            guard let result = try AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: policyState, browserKind: browser, tool: name,
                processIdentity: processIdentity,
                dispatch: { try bridge.request(browser: browser, payload: payload,
                                               cancellation: requestCancellation) }) else {
                return policyDenied(name, browser: browser, arguments: arguments)
            }
            dispatchedResult = result
        }
        // What a page shows is never returned after its access was removed. An action's own outcome still is.
        guard dispatchedResult[browserAccessRevokedKey] == nil,
              browserRequestMayChangeState(payload) || isStillAllowed() else {
            return policyDenied(name, browser: browser, arguments: arguments)
        }
        let result = redactBrowserURLs(dispatchedResult)
        if name == "mac_browser_tabs" {
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? false,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tabs": result["tabs"] ?? [], "message": browserReplyMessage(result)])
        }
        if name == "mac_browser_snapshot" {
            var snapshot: [String: Any] = ["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                                           "connected": result["connected"] ?? false,
                                           "user_action_required": result["user_action_required"] ?? false,
                                           "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                                           "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0, "url": result["url"] ?? "",
                                           "title": result["title"] ?? "", "items": result["items"] ?? [],
                                           "truncated": result["truncated"] ?? false,
                                           "message": browserReplyMessage(result)]
            if includeContent {
                if let content = result["content"] { snapshot["content"] = content }
                if let contentTruncated = result["content_truncated"] { snapshot["content_truncated"] = contentTruncated }
                if let rawNextContentCursor = result["next_content_cursor"] {
                    guard let nextContentCursor = browserContentCursorValue(rawNextContentCursor) else {
                        return toolResult(["browser": browser, "source": result["source"] ?? "mac-control",
                                           "connected": result["connected"] ?? false,
                                           "user_action_required": true, "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0,
                                           "items": [], "truncated": false,
                                           "message": "The browser returned an invalid content cursor. Take a new snapshot."])
                    }
                    snapshot["next_content_cursor"] = nextContentCursor
                }
            }
            return toolResult(snapshot)
        }
        if name == "mac_browser_action" {
            let action = arguments["action"] as? String ?? ""
            let outcomeUnknown = result["outcome_unknown"] as? Bool ?? false
            let delivered: Any = outcomeUnknown ? NSNull() : result["delivered"] ?? false
            var response: [String: Any] = ["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                                           "connected": result["connected"] ?? false,
                                           "user_action_required": result["user_action_required"] ?? false,
                                           "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                                           "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0, "action": result["action"] ?? action,
                                           "delivered": delivered, "outcome_unknown": outcomeUnknown,
                                           "verified": result["verified"] ?? false,
                                           "message": browserReplyMessage(result)]
            if action == "click",
               let fallback = browserActionFallbackValue(result["fallback"], action: result["action"],
                                                        delivered: result["delivered"],
                                                        outcomeUnknown: result["outcome_unknown"],
                                                        verified: result["verified"]) {
                response["delivered"] = false
                response["outcome_unknown"] = false
                response["verified"] = false
                response["user_action_required"] = false
                response["fallback"] = fallback
                response["message"] = browserFileInputVisualFallbackMessage
            }
            return toolResult(response)
        }
        if name == "mac_browser_navigate" {
            let destinationURL = redactURL(payload["url"] as? String ?? "")
            let outcomeUnknown = result["outcome_unknown"] as? Bool ?? false
            let delivered: Any = outcomeUnknown ? NSNull() : result["delivered"] ?? false
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? outcomeUnknown,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0,
                               "url": destinationURL,
                               "delivered": delivered, "outcome_unknown": outcomeUnknown,
                               "verified": false,
                               "message": browserReplyMessage(result)])
        }
        if name == "mac_browser_download" {
            let outcomeUnknown = result["outcome_unknown"] as? Bool ?? false
            let delivered: Any = outcomeUnknown ? NSNull() : result["delivered"] ?? false
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? outcomeUnknown,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0,
                               "download_ref": result["download_ref"] ?? NSNull(),
                               "status": result["status"] ?? "unavailable",
                               "bytes_received": result["bytes_received"] ?? NSNull(),
                               "file_size": result["file_size"] ?? NSNull(),
                               "destination": "browser_default_downloads", "delivered": delivered,
                               "outcome_unknown": outcomeUnknown,
                               "message": browserReplyMessage(result)])
        }
        if name == "mac_browser_download_status" {
            return toolResult(["browser": result["browser"] ?? browser, "source": result["source"] ?? "mac-control",
                               "connected": result["connected"] ?? false,
                               "user_action_required": result["user_action_required"] ?? false,
                               "busy": result["busy"] ?? false, "owner_active": result["owner_active"] ?? false,
                               "tab_id": result["tab_id"] ?? arguments["tab_id"] ?? 0,
                               "download_ref": result["download_ref"] ?? arguments["download_ref"] ?? NSNull(),
                               "status": result["status"] ?? "unavailable",
                               "bytes_received": result["bytes_received"] ?? NSNull(),
                               "file_size": result["file_size"] ?? NSNull(), "destination": "browser_default_downloads",
                               "message": browserReplyMessage(result)])
        }
        return toolResult(result)
    }
}
