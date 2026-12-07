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
            guard ready["type"] as? String == "ready", ready["browser"] as? String == browser else {
                throw NSError(domain: "MacControlBrowserHost", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "MacControl did not accept the browser connection."])
            }
            try BrowserNativeWire.send(["type": "ready", "browser": browser], to: STDOUT_FILENO)
            while true {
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
