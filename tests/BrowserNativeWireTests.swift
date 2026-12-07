import Darwin
import Foundation

private var failures = 0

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
        } catch {
            check("refuses a second per-user bridge owner", false, error.localizedDescription)
        }

        if failures > 0 { exit(1) }
        print("All browser native wire tests passed")
    }
}
