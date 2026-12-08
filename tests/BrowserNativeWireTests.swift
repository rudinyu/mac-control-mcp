import Darwin
import Foundation

private var failures = 0

private final class Flag {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private func check(_ name: String, _ passed: Bool, _ detail: String = "") {
    if passed { print("ok   \(name)") }
    else { failures += 1; print("FAIL \(name)\(detail.isEmpty ? "" : "\n     \(detail)")") }
}

@main
private enum BrowserNativeWireTests {
    static func main() {
        var descriptors: [Int32] = [0, 0]
        let opened = descriptors.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress!)
        }
        check("socketpair opens", opened == 0)
        if opened == 0 {
            defer { close(descriptors[0]); close(descriptors[1]) }
            let payload: [String: Any] = ["type": "hello", "browser": "firefox", "text": "繁體中文\nwith frame boundary"]
            do {
                try BrowserNativeWire.send(payload, to: descriptors[0])
                let read = try BrowserNativeWire.receive(from: descriptors[1])
                check("round-trips a framed UTF-8 message", read["browser"] as? String == "firefox" &&
                      read["text"] as? String == payload["text"] as? String)
            } catch { check("round-trips a framed UTF-8 message", false) }

            var oversized = UInt32(BrowserNativeWire.maximumMessageBytes + 1).littleEndian
            _ = withUnsafeBytes(of: &oversized) { Darwin.write(descriptors[0], $0.baseAddress!, $0.count) }
            do {
                _ = try BrowserNativeWire.receive(from: descriptors[1])
                check("rejects oversized frame before reading body", false)
            } catch { check("rejects oversized frame before reading body", true) }

            let cancelled = Cancellation()
            cancelled.cancel()
            var stoppedBeforeWrite = false
            do {
                try BrowserNativeWire.send(["type": "action"], to: descriptors[0],
                                           beforeWrite: { try cancelled.check() })
            } catch is CancelledError { stoppedBeforeWrite = true }
            catch { stoppedBeforeWrite = false }
            check("cancellation stops an action before its first write", stoppedBeforeWrite)
            var byte: UInt8 = 0
            let pending = Darwin.recv(descriptors[1], &byte, 1, MSG_DONTWAIT)
            check("cancelled action writes no frame bytes", pending < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
        } else {
            check("round-trips a framed UTF-8 message", false)
            check("rejects oversized frame before reading body", false)
            check("cancellation stops an action before its first write", false)
            check("cancelled action writes no frame bytes", false)
        }

        var pipeDescriptors: [Int32] = [0, 0]
        let pipeOpened = pipeDescriptors.withUnsafeMutableBufferPointer {
            Darwin.pipe($0.baseAddress!)
        }
        check("Native Messaging pipe opens", pipeOpened == 0)
        if pipeOpened == 0 {
            defer { close(pipeDescriptors[0]); close(pipeDescriptors[1]) }
            do {
                let payload: [String: Any] = ["type": "ready", "browser": "chrome"]
                try BrowserNativeWire.send(payload, to: pipeDescriptors[1])
                let received = try BrowserNativeWire.receive(from: pipeDescriptors[0])
                check("round-trips a framed message over a Native Messaging pipe",
                      received["type"] as? String == "ready" && received["browser"] as? String == "chrome")
            } catch {
                check("round-trips a framed message over a Native Messaging pipe", false, error.localizedDescription)
            }
        } else {
            check("round-trips a framed message over a Native Messaging pipe", false)
        }

        var waitingDescriptors: [Int32] = [0, 0]
        let waitingOpened = waitingDescriptors.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress!)
        }
        check("post-dispatch response wait socketpair opens", waitingOpened == 0)
        if waitingOpened == 0 {
            defer { close(waitingDescriptors[0]); close(waitingDescriptors[1]) }
            let cancellation = Cancellation()
            let dispatched = Flag()
            let receivedAction = DispatchSemaphore(value: 0)
            let cancelledRead = Flag()
            let completedRead = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                do {
                    let request = try BrowserNativeWire.receive(from: waitingDescriptors[1])
                    dispatched.value = request["command"] as? String == "action"
                } catch { }
                receivedAction.signal()
                do { _ = try BrowserNativeWire.receive(from: waitingDescriptors[1], cancellation: cancellation) }
                catch is CancelledError { cancelledRead.value = true }
                catch { }
                completedRead.signal()
            }
            do { try BrowserNativeWire.send(["command": "action"], to: waitingDescriptors[0]) }
            catch { }
            let requestReceived = receivedAction.wait(timeout: .now() + 1) == .success
            Thread.sleep(forTimeInterval: 0.1)
            cancellation.cancel()
            let finished = completedRead.wait(timeout: .now() + 1) == .success
            check("post-dispatch cancellation releases a response wait promptly",
                  requestReceived && dispatched.value && finished && cancelledRead.value)
        } else {
            check("post-dispatch cancellation releases a response wait promptly", false)
        }

        var closedPeer: [Int32] = [0, 0]
        let closedPeerOpened = closedPeer.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress!)
        }
        check("closed-peer write socketpair opens", closedPeerOpened == 0)
        if closedPeerOpened == 0 {
            close(closedPeer[1])
            do {
                try BrowserNativeWire.send(["type": "proxy_response"], to: closedPeer[0])
                check("closed proxy peer returns a write error without SIGPIPE", false)
            } catch {
                check("closed proxy peer returns a write error without SIGPIPE", true)
            }
            close(closedPeer[0])
        } else {
            check("closed proxy peer returns a write error without SIGPIPE", false)
        }

        let suffix = String(UUID().uuidString.prefix(8))
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mcw-\(suffix)", isDirectory: true)
        let socketPath = directory.appendingPathComponent("owner.sock").path
        do {
            let listener = try BrowserNativeWire.bindAndListen(at: socketPath)
            defer {
                close(listener)
                _ = unlink(socketPath)
                try? FileManager.default.removeItem(at: directory)
            }
            check("bound listener publishes its socket file", FileManager.default.fileExists(atPath: socketPath), socketPath)
            do {
                let probe = try BrowserNativeWire.connect(to: socketPath)
                close(probe)
                check("active bridge socket accepts a probe", true)
            } catch { check("active bridge socket accepts a probe", false, error.localizedDescription) }
            do {
                let duplicate = try BrowserNativeWire.bindAndListen(at: socketPath)
                close(duplicate)
                check("refuses a second per-user bridge owner", false, "second bind returned a listener instead of reporting the active owner")
            } catch {
                check("refuses a second per-user bridge owner",
                      (error as NSError).localizedDescription.contains("already running"), error.localizedDescription)
            }

            let racePath = directory.appendingPathComponent("race.sock").path
            let raceLock = NSLock()
            var raceListener: Int32?
            var raceError: Error?
            var raceSuccesses = 0
            let raceGroup = DispatchGroup()
            for _ in 0..<2 {
                raceGroup.enter()
                DispatchQueue.global().async {
                    do {
                        let candidate = try BrowserNativeWire.bindAndListen(at: racePath)
                        raceLock.lock(); raceSuccesses += 1; raceListener = candidate; raceLock.unlock()
                    } catch {
                        raceLock.lock(); raceError = error; raceLock.unlock()
                    }
                    raceGroup.leave()
                }
            }
            let raceFinished = raceGroup.wait(timeout: .now() + 2) == .success
            raceLock.lock()
            let successfulBinds = raceSuccesses
            let listenerFromRace = raceListener
            let errorFromRace = raceError
            raceLock.unlock()
            check("simultaneous startup leaves exactly one bridge owner", raceFinished && successfulBinds == 1)
            let foundRaceOwner = errorFromRace.map { BrowserNativeWire.activeOwnerAfterBindError($0, at: racePath) } ?? false
            check("simultaneous startup loser can identify the new owner", foundRaceOwner)
            if let listenerFromRace { close(listenerFromRace) }
            _ = unlink(racePath)

            let proxyPath = directory.appendingPathComponent("proxy.sock").path
            let proxyListener = try BrowserNativeWire.bindAndListen(at: proxyPath)
            defer { close(proxyListener); _ = unlink(proxyPath) }
            let responseDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let client = accept(proxyListener, nil, nil)
                if client >= 0 {
                    defer { close(client) }
                    do {
                        try BrowserNativeWire.serveProxyRequest(on: client) { browser, payload, _ in
                            ["browser": browser, "command": payload["command"] ?? "", "connected": true]
                        }
                    } catch { }
                }
                responseDone.signal()
            }
            do {
                let result = try BrowserNativeWire.proxyRequest(browser: "chrome", payload: ["command": "tabs"],
                                                                cancellation: nil, socketPath: proxyPath)
                check("secondary client proxies a request and preserves its browser payload",
                      result["browser"] as? String == "chrome" && result["command"] as? String == "tabs" &&
                      result["connected"] as? Bool == true)
            } catch { check("secondary client proxies a request and preserves its browser payload", false, error.localizedDescription) }
            check("primary owner finishes the proxied request", responseDone.wait(timeout: .now() + 1) == .success)

            let cancellationPath = directory.appendingPathComponent("cancel.sock").path
            let cancellationListener: Int32
            do {
                cancellationListener = try BrowserNativeWire.bindAndListen(at: cancellationPath)
            } catch {
                check("secondary cancellation reaches the primary request", false, error.localizedDescription)
                if failures > 0 { exit(1) }
                print("All browser native wire tests passed")
                return
            }
            defer { close(cancellationListener); _ = unlink(cancellationPath) }
            let ownerCancelled = Flag()
            let handlerStarted = DispatchSemaphore(value: 0)
            let ownerDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let client = accept(cancellationListener, nil, nil)
                if client >= 0 {
                    defer { close(client) }
                    do {
                        try BrowserNativeWire.serveProxyRequest(on: client) { _, _, cancellation in
                            handlerStarted.signal()
                            while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
                            ownerCancelled.value = true
                            try cancellation.check()
                            return [:]
                        }
                    } catch { }
                }
                ownerDone.signal()
            }
            let proxyCancellation = Cancellation()
            let clientCancelled = Flag()
            let clientDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                do {
                    _ = try BrowserNativeWire.proxyRequest(browser: "firefox", payload: ["command": "action"],
                                                           cancellation: proxyCancellation, socketPath: cancellationPath)
                } catch is CancelledError { clientCancelled.value = true }
                catch { }
                clientDone.signal()
            }
            _ = handlerStarted.wait(timeout: .now() + 1)
            Thread.sleep(forTimeInterval: 0.1)
            proxyCancellation.cancel()
            let clientStopped = clientDone.wait(timeout: .now() + 1) == .success
            let ownerStopped = ownerDone.wait(timeout: .now() + 1) == .success
            check("secondary cancellation reaches the primary request promptly",
                  clientStopped && clientCancelled.value && ownerStopped && ownerCancelled.value,
                  "clientStopped=\(clientStopped), clientCancelled=\(clientCancelled.value), ownerStopped=\(ownerStopped), ownerCancelled=\(ownerCancelled.value)")
        } catch {
            check("refuses a second per-user bridge owner", false, error.localizedDescription)
        }

        if failures > 0 { exit(1) }
        print("All browser native wire tests passed")
    }
}
