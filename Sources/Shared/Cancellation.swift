import Foundation

// Set when the client cancels a request. Tools check it only where stopping is safe: while reading or waiting,
// before any input is sent, or between the steps of a
// longer input, whose caller then releases what it holds down.
final class Cancellation {
    private let lock = NSLock()
    private var cancelled = false
    /// Another reason to stop at the same safe places, such as the user stopping agent input. It throws to stop.
    var stopCheck: (() throws -> Void)?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
    }

    // Stops the tool with CancelledError once the request is cancelled.
    func check() throws {
        if isCancelled { throw CancelledError() }
        try stopCheck?()
    }
}

// Thrown by a tool that stopped because its request was cancelled. The client no longer waits for an
// answer, so none is sent.
struct CancelledError: Error, CustomStringConvertible {
    var description: String { "The request was cancelled." }
}
