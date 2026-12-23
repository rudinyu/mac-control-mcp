import Darwin
import Foundation

// Chrome and Firefox launch this process and own its stdin/stdout. MacControl is reached only through the
// private per-user Unix socket; MCP traffic and native-messaging traffic never share a standard stream.
@main
private enum BrowserNativeHost {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        var broker: Int32 = -1
        defer { if broker >= 0 { close(broker) } }
        do {
            let hello = try BrowserNativeWire.receive(from: STDIN_FILENO)
            guard hello["type"] as? String == "hello",
                  let browser = hello["browser"] as? String,
                  browser == "chrome" || browser == "firefox" else {
                throw NSError(domain: "MacControlBrowserHost", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Extension must identify itself as Chrome or Firefox."])
            }
            broker = try connectToBroker()
            try BrowserNativeWire.send(["type": "hello", "browser": browser], to: broker)
            let ready = try BrowserNativeWire.receive(from: broker)
            if ready["type"] as? String == "refused", ready["browser"] as? String == browser {
                // Another profile of this browser is connected. The extension shows that and waits longer to retry.
                try BrowserNativeWire.send(["type": "refused", "browser": browser], to: STDOUT_FILENO)
                exit(0)
            }
            guard ready["type"] as? String == "ready", ready["browser"] as? String == browser else {
                throw NSError(domain: "MacControlBrowserHost", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "MacControl did not accept the browser connection."])
            }
            try BrowserNativeWire.send(["type": "ready", "browser": browser], to: STDOUT_FILENO)
            while true {
                try waitForRequest(from: broker)
                let request = try BrowserNativeWire.receive(from: broker)
                try BrowserNativeWire.send(request, to: STDOUT_FILENO)
                let response = try BrowserNativeWire.receive(from: STDIN_FILENO)
                try BrowserNativeWire.send(response, to: broker)
            }
        } catch {
            // Native messaging stdout is protocol-only. Chrome and Firefox surface disconnect details to the
            // extension's onDisconnect handler; the MCP side returns a user-action-required result.
            fputs("MacControl browser host: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    // The extension writes only in reply to a request, so input before one means that its end was closed. Leaving
    // then frees the connection for another profile, or for this extension after a restart.
    private static func waitForRequest(from broker: Int32) throws {
        while true {
            var ends = [pollfd(fd: broker, events: Int16(POLLIN), revents: 0),
                        pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)]
            if poll(&ends, 2, -1) < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if ends[1].revents != 0 { _ = try BrowserNativeWire.receive(from: STDIN_FILENO) }
            if ends[0].revents != 0 { return }
        }
    }

    private static func connectToBroker() throws -> Int32 {
        var lastError: Error?
        for _ in 0..<20 {
            do { return try BrowserNativeWire.connect() }
            catch {
                lastError = error
                usleep(250_000)
            }
        }
        throw lastError ?? NSError(domain: "MacControlBrowserHost", code: 3,
                                   userInfo: [NSLocalizedDescriptionKey: "MacControl's browser bridge is unavailable."])
    }
}
