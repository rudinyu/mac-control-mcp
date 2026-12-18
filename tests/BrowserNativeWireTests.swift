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

private func makeStreamPair() -> [Int32]? {
    var descriptors: [Int32] = [0, 0]
    let opened = descriptors.withUnsafeMutableBufferPointer {
        socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress!)
    }
    return opened == 0 ? descriptors : nil
}

private func writeFixtureBytes(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
            let count = Darwin.write(descriptor, base.advanced(by: written), raw.count - written)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                throw NSError(domain: "BrowserNativeWireTests", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "The synthetic peer could not write a frame."])
            }
            written += count
        }
    }
}

private func sendFixtureFrameInParts(_ object: [String: Any], to descriptor: Int32,
                                     firstPartByteCount: Int, pause: TimeInterval) throws {
    let body = try JSONSerialization.data(withJSONObject: object)
    var length = UInt32(body.count).littleEndian
    var frame = withUnsafeBytes(of: &length) { Data($0) }
    frame.append(body)
    let split = max(1, min(frame.count - 1, firstPartByteCount))
    try writeFixtureBytes(Data(frame.prefix(split)), to: descriptor)
    Thread.sleep(forTimeInterval: pause)
    try writeFixtureBytes(Data(frame.dropFirst(split)), to: descriptor)
}

private func testBrowserNativeResponseChannel() {
    guard let descriptors = makeStreamPair() else {
        check("response dispatcher socketpair opens", false)
        return
    }
    let channel = BrowserNativeResponseChannel(descriptor: descriptors[0])
    let readerFailed = Flag()
    let readerExited = DispatchSemaphore(value: 0)
    let started = channel.start(onFailure: { _ in readerFailed.value = true },
                               onExit: { readerExited.signal() })
    check("response dispatcher starts a persistent framed reader", started)
    var pendingByte: UInt8 = 0
    let noWriteCount = Darwin.recv(descriptors[1], &pendingByte, 1, MSG_DONTWAIT)
    let noWrite = noWriteCount < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    check("unrequested diagnostics leave the native peer stream untouched", noWrite)

    let peerDone = DispatchSemaphore(value: 0)
    let peerFailure = Flag()
    DispatchQueue.global(qos: .utility).async {
        defer { peerDone.signal() }
        do {
            let ping = try BrowserNativeWire.receive(from: descriptors[1])
            guard ping["command"] as? String == "diagnostics_ping",
                  let pingID = ping["request_id"] as? String else {
                peerFailure.value = true
                return
            }
            try BrowserNativeWire.send(["request_id": pingID, "type": "diagnostics_pong", "browser": "chrome"],
                                       to: descriptors[1])
            let action = try BrowserNativeWire.receive(from: descriptors[1])
            guard let actionID = action["request_id"] as? String else {
                peerFailure.value = true
                return
            }
            try BrowserNativeWire.send(["request_id": actionID, "delivered": true], to: descriptors[1])
        } catch {
            peerFailure.value = true
        }
    }

    do {
        let pingID = UUID().uuidString
        let ping = try channel.sendAndWait(["command": "diagnostics_ping", "request_id": pingID],
                                           requestID: pingID, timeout: 1, cancellation: nil,
                                           isLivenessProbe: true)
        check("ping receives its matching fixed acknowledgement",
              ping["request_id"] as? String == pingID
                && ping["type"] as? String == "diagnostics_pong"
                && ping["browser"] as? String == "chrome")

        let actionID = UUID().uuidString
        let action = try channel.sendAndWait(["command": "action", "request_id": actionID],
                                             requestID: actionID, timeout: 1, cancellation: nil,
                                             isLivenessProbe: false)
        check("normal request succeeds on the same stream after a probe",
              action["request_id"] as? String == actionID && action["delivered"] as? Bool == true)
    } catch {
        check("ping and subsequent action complete through the response dispatcher", false, error.localizedDescription)
    }
    let peerCompleted = peerDone.wait(timeout: .now() + 1) == .success
    check("synthetic native peer finishes the ordered request sequence", peerCompleted && !peerFailure.value)
    channel.stop()
    _ = shutdown(descriptors[0], SHUT_RDWR)
    _ = shutdown(descriptors[1], SHUT_RDWR)
    close(descriptors[0]); close(descriptors[1])
    _ = readerExited.wait(timeout: .now() + 1)

    guard let lateDescriptors = makeStreamPair() else {
        check("late response socketpair opens", false)
        return
    }
    let lateChannel = BrowserNativeResponseChannel(descriptor: lateDescriptors[0])
    let lateReaderFailed = Flag()
    let lateReaderExited = DispatchSemaphore(value: 0)
    _ = lateChannel.start(onFailure: { _ in lateReaderFailed.value = true },
                          onExit: { lateReaderExited.signal() })
    let latePeerDone = DispatchSemaphore(value: 0)
    let latePeerFailure = Flag()
    DispatchQueue.global(qos: .utility).async {
        defer { latePeerDone.signal() }
        do {
            let ping = try BrowserNativeWire.receive(from: lateDescriptors[1])
            guard let pingID = ping["request_id"] as? String else {
                latePeerFailure.value = true
                return
            }
            Thread.sleep(forTimeInterval: 0.15)
            try sendFixtureFrameInParts(
                ["request_id": pingID, "type": "diagnostics_pong", "browser": "firefox"],
                to: lateDescriptors[1], firstPartByteCount: 2, pause: 0.15)
            let next = try BrowserNativeWire.receive(from: lateDescriptors[1])
            guard let nextID = next["request_id"] as? String else {
                latePeerFailure.value = true
                return
            }
            try BrowserNativeWire.send(["request_id": nextID, "ok": true], to: lateDescriptors[1])
        } catch {
            latePeerFailure.value = true
        }
    }

    let timeoutID = UUID().uuidString
    let timeoutStarted = Date()
    var timedOut = false
    do {
        _ = try lateChannel.sendAndWait(["command": "diagnostics_ping", "request_id": timeoutID],
                                        requestID: timeoutID, timeout: 0.04, cancellation: nil,
                                        isLivenessProbe: true)
    } catch BrowserNativeResponseChannelError.timedOut {
        timedOut = true
    } catch { }
    let timeoutElapsed = Date().timeIntervalSince(timeoutStarted)
    check("liveness timeout returns within its bound without retiring the stream",
          timedOut && timeoutElapsed < 0.25 && !lateReaderFailed.value,
          "timedOut=\(timedOut), elapsed=\(timeoutElapsed), readerFailed=\(lateReaderFailed.value)")

    let nextID = UUID().uuidString
    do {
        let next = try lateChannel.sendAndWait(["command": "action", "request_id": nextID],
                                               requestID: nextID, timeout: 1, cancellation: nil,
                                               isLivenessProbe: false)
        check("late ping acknowledgement is discarded before the next correlated reply",
              next["request_id"] as? String == nextID && next["ok"] as? Bool == true)
    } catch {
        check("late ping acknowledgement is discarded before the next correlated reply", false,
              error.localizedDescription)
    }
    let latePeerCompleted = latePeerDone.wait(timeout: .now() + 1) == .success
    check("late-reply peer remains usable and connected", latePeerCompleted && !latePeerFailure.value
              && !lateReaderFailed.value)
    lateChannel.stop()
    _ = shutdown(lateDescriptors[0], SHUT_RDWR)
    _ = shutdown(lateDescriptors[1], SHUT_RDWR)
    close(lateDescriptors[0]); close(lateDescriptors[1])
    _ = lateReaderExited.wait(timeout: .now() + 1)

    guard let cancelledDescriptors = makeStreamPair() else {
        check("cancelled late response socketpair opens", false)
        return
    }
    let cancelledChannel = BrowserNativeResponseChannel(descriptor: cancelledDescriptors[0])
    let cancelledReaderFailed = Flag()
    let cancelledReaderExited = DispatchSemaphore(value: 0)
    _ = cancelledChannel.start(onFailure: { _ in cancelledReaderFailed.value = true },
                               onExit: { cancelledReaderExited.signal() })
    let cancelledPeerGotPing = DispatchSemaphore(value: 0)
    let cancelledPeerDone = DispatchSemaphore(value: 0)
    let cancelledPeerFailure = Flag()
    DispatchQueue.global(qos: .utility).async {
        defer { cancelledPeerDone.signal() }
        do {
            let ping = try BrowserNativeWire.receive(from: cancelledDescriptors[1])
            guard let pingID = ping["request_id"] as? String else {
                cancelledPeerFailure.value = true
                return
            }
            cancelledPeerGotPing.signal()
            Thread.sleep(forTimeInterval: 0.15)
            try BrowserNativeWire.send(["request_id": pingID, "type": "diagnostics_pong", "browser": "chrome"],
                                       to: cancelledDescriptors[1])
            let next = try BrowserNativeWire.receive(from: cancelledDescriptors[1])
            guard let nextID = next["request_id"] as? String else {
                cancelledPeerFailure.value = true
                return
            }
            try BrowserNativeWire.send(["request_id": nextID, "ok": true], to: cancelledDescriptors[1])
        } catch {
            cancelledPeerFailure.value = true
        }
    }
    let cancellation = Cancellation()
    let cancelledResult = Flag()
    let cancelledCallDone = DispatchSemaphore(value: 0)
    let cancelledPingID = UUID().uuidString
    DispatchQueue.global(qos: .utility).async {
        defer { cancelledCallDone.signal() }
        do {
            _ = try cancelledChannel.sendAndWait(
                ["command": "diagnostics_ping", "request_id": cancelledPingID],
                requestID: cancelledPingID, timeout: 1, cancellation: cancellation, isLivenessProbe: true)
        } catch is CancelledError {
            cancelledResult.value = true
        } catch { }
    }
    let cancelledPingReceived = cancelledPeerGotPing.wait(timeout: .now() + 1) == .success
    cancellation.cancel()
    let cancellationReturned = cancelledCallDone.wait(timeout: .now() + 0.3) == .success
    check("cancelling a probe returns promptly without closing the peer",
          cancelledPingReceived && cancellationReturned && cancelledResult.value && !cancelledReaderFailed.value)
    do {
        let nextID = UUID().uuidString
        let next = try cancelledChannel.sendAndWait(["command": "action", "request_id": nextID],
                                                   requestID: nextID, timeout: 1, cancellation: nil,
                                                   isLivenessProbe: false)
        check("late reply after cancellation is discarded before the next request",
              next["request_id"] as? String == nextID && next["ok"] as? Bool == true)
    } catch {
        check("late reply after cancellation is discarded before the next request", false,
              error.localizedDescription)
    }
    let cancelledPeerCompleted = cancelledPeerDone.wait(timeout: .now() + 1) == .success
    check("cancelled probe stream remains synchronized", cancelledPeerCompleted
              && !cancelledPeerFailure.value && !cancelledReaderFailed.value)
    cancelledChannel.stop()
    _ = shutdown(cancelledDescriptors[0], SHUT_RDWR)
    _ = shutdown(cancelledDescriptors[1], SHUT_RDWR)
    close(cancelledDescriptors[0]); close(cancelledDescriptors[1])
    _ = cancelledReaderExited.wait(timeout: .now() + 1)

    guard let mismatchDescriptors = makeStreamPair() else {
        check("mismatched response socketpair opens", false)
        return
    }
    let mismatchChannel = BrowserNativeResponseChannel(descriptor: mismatchDescriptors[0])
    let mismatchReaderFailed = Flag()
    let mismatchReaderExited = DispatchSemaphore(value: 0)
    _ = mismatchChannel.start(onFailure: { _ in mismatchReaderFailed.value = true },
                              onExit: { mismatchReaderExited.signal() })
    let mismatchPeerDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        defer { mismatchPeerDone.signal() }
        do {
            _ = try BrowserNativeWire.receive(from: mismatchDescriptors[1])
            try BrowserNativeWire.send(["request_id": "wrong-id", "type": "diagnostics_pong",
                                        "browser": "chrome"], to: mismatchDescriptors[1])
            let next = try BrowserNativeWire.receive(from: mismatchDescriptors[1])
            guard let nextID = next["request_id"] as? String else { return }
            try BrowserNativeWire.send(["request_id": nextID, "ok": true], to: mismatchDescriptors[1])
        } catch { }
    }
    var mismatchRejected = false
    do {
        let mismatchID = UUID().uuidString
        _ = try mismatchChannel.sendAndWait(["command": "diagnostics_ping", "request_id": mismatchID],
                                            requestID: mismatchID, timeout: 1, cancellation: nil,
                                            isLivenessProbe: true)
    } catch BrowserNativeResponseChannelError.responseMismatch {
        mismatchRejected = true
    } catch { }
    check("mismatched request identity fails closed", mismatchRejected)
    do {
        let nextID = UUID().uuidString
        let next = try mismatchChannel.sendAndWait(["command": "action", "request_id": nextID],
                                                   requestID: nextID, timeout: 1, cancellation: nil,
                                                   isLivenessProbe: false)
        check("mismatched frame does not desynchronize the following request",
              next["request_id"] as? String == nextID && next["ok"] as? Bool == true)
    } catch {
        check("mismatched frame does not desynchronize the following request", false, error.localizedDescription)
    }
    let mismatchPeerCompleted = mismatchPeerDone.wait(timeout: .now() + 1) == .success
    check("mismatched response remains a local fail-closed result",
          mismatchPeerCompleted && !mismatchReaderFailed.value)
    mismatchChannel.stop()
    _ = shutdown(mismatchDescriptors[0], SHUT_RDWR)
    _ = shutdown(mismatchDescriptors[1], SHUT_RDWR)
    close(mismatchDescriptors[0]); close(mismatchDescriptors[1])
    _ = mismatchReaderExited.wait(timeout: .now() + 1)
}

@main
private enum BrowserNativeWireTests {
    static func main() {
        testBrowserNativeResponseChannel()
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

            let timeoutPath = directory.appendingPathComponent("timeout.sock").path
            let timeoutListener = try BrowserNativeWire.bindAndListen(at: timeoutPath)
            defer { close(timeoutListener); _ = unlink(timeoutPath) }
            let timeoutHandlerStarted = DispatchSemaphore(value: 0)
            let timeoutOwnerDone = DispatchSemaphore(value: 0)
            let timeoutOwnerCancelled = Flag()
            DispatchQueue.global().async {
                let client = accept(timeoutListener, nil, nil)
                if client >= 0 {
                    defer { close(client) }
                    do {
                        try BrowserNativeWire.serveProxyRequest(on: client) { _, _, cancellation in
                            timeoutHandlerStarted.signal()
                            while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
                            timeoutOwnerCancelled.value = true
                            try cancellation.check()
                            return [:]
                        }
                    } catch { }
                }
                timeoutOwnerDone.signal()
            }
            let timeoutStarted = Date()
            var proxyTimedOut = false
            do {
                _ = try BrowserNativeWire.proxyRequest(browser: "firefox", payload: ["command": "diagnostics_ping"],
                                                       cancellation: nil, socketPath: timeoutPath, timeout: 0.05)
            } catch BrowserNativeWireError.timedOut {
                proxyTimedOut = true
            } catch { }
            let proxyTimeoutElapsed = Date().timeIntervalSince(timeoutStarted)
            let timeoutHandlerWasStarted = timeoutHandlerStarted.wait(timeout: .now() + 1) == .success
            let timeoutOwnerStopped = timeoutOwnerDone.wait(timeout: .now() + 1) == .success
            check("proxy liveness timeout is bounded and cancels only its owner request",
                  proxyTimedOut && proxyTimeoutElapsed < 0.3 && timeoutHandlerWasStarted && timeoutOwnerStopped
                    && timeoutOwnerCancelled.value,
                  "timedOut=\(proxyTimedOut), elapsed=\(proxyTimeoutElapsed), handler=\(timeoutHandlerWasStarted), ownerStopped=\(timeoutOwnerStopped)")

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
