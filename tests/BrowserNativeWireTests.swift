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

private func withBrowserBridgeSocketPathOverride<T>(_ path: String?, _ body: () throws -> T) rethrows -> T {
    let name = BrowserNativeWire.socketPathEnvironmentVariable
    let previousValue = getenv(name).map { String(cString: $0) }
    if let path { _ = setenv(name, path, 1) }
    else { _ = unsetenv(name) }
    defer {
        if let previousValue { _ = setenv(name, previousValue, 1) }
        else { _ = unsetenv(name) }
    }
    return try body()
}

private func createSocketFixtureDirectory(at directory: URL, mode: mode_t) throws {
    guard mkdir(directory.path, mode) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                      userInfo: [NSLocalizedDescriptionKey: "Could not create the isolated socket fixture directory."])
    }
    guard chmod(directory.path, mode) == 0 else {
        let errorCode = Int(errno)
        _ = rmdir(directory.path)
        throw NSError(domain: NSPOSIXErrorDomain, code: errorCode,
                      userInfo: [NSLocalizedDescriptionKey: "Could not set the isolated socket fixture directory permissions."])
    }
    var info = stat()
    guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
          info.st_uid == getuid(), (info.st_mode & 0o777) == (mode & 0o777) else {
        _ = rmdir(directory.path)
        throw NSError(domain: "BrowserNativeWireTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "The isolated socket fixture directory has unexpected permissions."])
    }
}

private func createPrivateSocketFixtureDirectory(at directory: URL) throws {
    try createSocketFixtureDirectory(at: directory, mode: mode_t(0o700))
}

private func sameTimestamp(_ first: timespec, _ second: timespec) -> Bool {
    first.tv_sec == second.tv_sec && first.tv_nsec == second.tv_nsec
}

private func checkOverrideRejectedForConnectAndBind(_ description: String) {
    do {
        _ = try BrowserNativeWire.connect()
        check("\(description) override fails closed for connect", false)
    } catch {
        let value = error as NSError
        check("\(description) override fails closed for connect",
              value.domain == "MacControlBrowser" && value.code == 18, error.localizedDescription)
    }
    do {
        _ = try BrowserNativeWire.bindAndListen()
        check("\(description) override fails closed for bind", false)
    } catch {
        let value = error as NSError
        check("\(description) override fails closed for bind",
              value.domain == "MacControlBrowser" && value.code == 18, error.localizedDescription)
    }
}

@main
private enum BrowserNativeWireTests {
    static func main() {
        let expectedDefaultSocketPath = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ??
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true))
            .appendingPathComponent("MacControl/BrowserBridge/native.sock").path
        withBrowserBridgeSocketPathOverride(nil) {
            check("uses the unchanged per-user socket path when the override is unset",
                  BrowserNativeWire.socketPath == expectedDefaultSocketPath)
        }

        let overrideDirectory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mcw-\(UUID().uuidString)", isDirectory: true)
        let overridePath = overrideDirectory.appendingPathComponent("bridge.sock").path
        do {
            try createPrivateSocketFixtureDirectory(at: overrideDirectory)
            let listener = try withBrowserBridgeSocketPathOverride(overridePath) {
                check("uses an explicit absolute socket path override", BrowserNativeWire.socketPath == overridePath)
                return try BrowserNativeWire.bindAndListen()
            }
            defer {
                close(listener)
                _ = unlink(overridePath)
                try? FileManager.default.removeItem(at: overrideDirectory)
            }
            check("binds the listener at the explicit isolated socket path",
                  FileManager.default.fileExists(atPath: overridePath), overridePath)
        } catch {
            check("binds the listener at the explicit isolated socket path", false, error.localizedDescription)
            try? FileManager.default.removeItem(at: overrideDirectory)
        }

        let missingDirectory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mcw-\(UUID().uuidString)", isDirectory: true)
        let missingPath = missingDirectory.appendingPathComponent("bridge.sock").path
        withBrowserBridgeSocketPathOverride(missingPath) {
            checkOverrideRejectedForConnectAndBind("missing parent")
            check("missing override directory remains absent", !FileManager.default.fileExists(atPath: missingDirectory.path))
        }

        withBrowserBridgeSocketPathOverride("") {
            checkOverrideRejectedForConnectAndBind("empty")
        }

        let overlongPath = "/private/tmp/mcw-\(UUID().uuidString)/\(String(repeating: "s", count: 128))/bridge.sock"
        withBrowserBridgeSocketPathOverride(overlongPath) {
            checkOverrideRejectedForConnectAndBind("overlong absolute path")
        }

        let nonPrivateDirectory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mcw-\(UUID().uuidString)", isDirectory: true)
        let nonPrivateSocketPath = nonPrivateDirectory.appendingPathComponent("bridge.sock").path
        do {
            try createSocketFixtureDirectory(at: nonPrivateDirectory, mode: mode_t(0o755))
            defer { try? FileManager.default.removeItem(at: nonPrivateDirectory) }
            var before = stat()
            let foundBefore = lstat(nonPrivateDirectory.path, &before) == 0
            withBrowserBridgeSocketPathOverride(nonPrivateSocketPath) {
                checkOverrideRejectedForConnectAndBind("0755 parent")
                do {
                    _ = try BrowserNativeWire.proxyRequest(browser: "chrome", payload: [:], cancellation: nil)
                    check("proxy request rejects a 0755 configured parent", false)
                } catch {
                    let value = error as NSError
                    check("proxy request rejects a 0755 configured parent",
                          value.domain == "MacControlBrowser" && value.code == 18, error.localizedDescription)
                }
            }
            var after = stat()
            let foundAfter = lstat(nonPrivateDirectory.path, &after) == 0
            let entries = try? FileManager.default.contentsOfDirectory(atPath: nonPrivateDirectory.path)
            let unchanged = foundBefore && foundAfter && before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
                before.st_uid == after.st_uid && (before.st_mode & 0o777) == 0o755 &&
                (after.st_mode & 0o777) == 0o755 && sameTimestamp(before.st_mtimespec, after.st_mtimespec) &&
                sameTimestamp(before.st_ctimespec, after.st_ctimespec) && entries?.isEmpty == true &&
                !FileManager.default.fileExists(atPath: nonPrivateSocketPath) &&
                !FileManager.default.fileExists(atPath: nonPrivateSocketPath + ".initlock")
            check("0755 override parent is not chmodded or mutated", unchanged)
        } catch {
            check("0755 parent override fails closed for connect", false, error.localizedDescription)
            check("0755 parent override fails closed for bind", false, error.localizedDescription)
            check("proxy request rejects a 0755 configured parent", false, error.localizedDescription)
            check("0755 override parent is not chmodded or mutated", false, error.localizedDescription)
        }

        let invalidOverride = "relative-\(String(UUID().uuidString.prefix(8))).sock"
        withBrowserBridgeSocketPathOverride(invalidOverride) {
            do {
                _ = try BrowserNativeWire.connect()
                check("fails closed for a relative socket override", false, "connect unexpectedly accepted the relative path")
            } catch {
                let value = error as NSError
                check("fails closed for a relative socket override",
                      value.domain == "MacControlBrowser" && value.code == 18, error.localizedDescription)
            }
            do {
                _ = try BrowserNativeWire.bindAndListen()
                check("invalid override does not fall back to the default listener", false)
            } catch {
                let value = error as NSError
                check("invalid override does not fall back to the default listener",
                      value.domain == "MacControlBrowser" && value.code == 18, error.localizedDescription)
            }
            check("invalid override creates no relative socket file", !FileManager.default.fileExists(atPath: invalidOverride))
        }

        let isolatedDirectory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mcw-\(UUID().uuidString)", isDirectory: true)
        let firstIsolatedDirectory = isolatedDirectory.appendingPathComponent("first", isDirectory: true)
        let secondIsolatedDirectory = isolatedDirectory.appendingPathComponent("second", isDirectory: true)
        let firstIsolatedPath = firstIsolatedDirectory.appendingPathComponent("bridge.sock").path
        let secondIsolatedPath = secondIsolatedDirectory.appendingPathComponent("bridge.sock").path
        var firstIsolatedListener: Int32?
        var secondIsolatedListener: Int32?
        do {
            try createPrivateSocketFixtureDirectory(at: isolatedDirectory)
            try createPrivateSocketFixtureDirectory(at: firstIsolatedDirectory)
            try createPrivateSocketFixtureDirectory(at: secondIsolatedDirectory)
            firstIsolatedListener = try withBrowserBridgeSocketPathOverride(firstIsolatedPath) {
                try BrowserNativeWire.bindAndListen()
            }
            secondIsolatedListener = try withBrowserBridgeSocketPathOverride(secondIsolatedPath) {
                try BrowserNativeWire.bindAndListen()
            }
            var firstInfo = stat()
            var secondInfo = stat()
            let firstExists = lstat(firstIsolatedPath, &firstInfo) == 0 && (firstInfo.st_mode & S_IFMT) == S_IFSOCK
            let secondExists = lstat(secondIsolatedPath, &secondInfo) == 0 && (secondInfo.st_mode & S_IFMT) == S_IFSOCK
            check("independent overrides create distinct simultaneous listeners",
                  firstIsolatedListener != nil && secondIsolatedListener != nil && firstExists && secondExists &&
                  (firstInfo.st_dev != secondInfo.st_dev || firstInfo.st_ino != secondInfo.st_ino))

            var firstConnection: Int32 = -1
            var secondConnection: Int32 = -1
            do {
                firstConnection = try withBrowserBridgeSocketPathOverride(firstIsolatedPath) { try BrowserNativeWire.connect() }
                secondConnection = try withBrowserBridgeSocketPathOverride(secondIsolatedPath) { try BrowserNativeWire.connect() }
            } catch { }
            check("each isolated override connects to its own listener", firstConnection >= 0 && secondConnection >= 0)
            if firstConnection >= 0 { close(firstConnection) }
            if secondConnection >= 0 { close(secondConnection) }
        } catch {
            check("independent overrides create distinct simultaneous listeners", false, error.localizedDescription)
            check("each isolated override connects to its own listener", false, error.localizedDescription)
        }
        if let firstIsolatedListener { close(firstIsolatedListener) }
        if let secondIsolatedListener { close(secondIsolatedListener) }
        _ = unlink(firstIsolatedPath)
        _ = unlink(firstIsolatedPath + ".initlock")
        _ = unlink(secondIsolatedPath)
        _ = unlink(secondIsolatedPath + ".initlock")
        try? FileManager.default.removeItem(at: isolatedDirectory)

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
