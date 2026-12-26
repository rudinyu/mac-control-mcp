import Darwin
import Foundation

@main
struct BrowserRequestAccessTests {
    static func main() throws {
        var clock: UInt64 = 5
        var allowed = true
        var reads = 0
        let parent = Cancellation()
        let access = BrowserRequestAccess.cancellation(following: parent, nowNanoseconds: { clock }) {
            reads += 1
            return allowed
        }
        try access.check()
        try access.check()
        precondition(reads == 1, "the grants are not read again within the interval")
        allowed = false
        clock += BrowserRequestAccess.recheckNanoseconds
        precondition(isRevoked { try access.check() }, "removed access must end the wait")
        allowed = true
        clock += BrowserRequestAccess.recheckNanoseconds
        precondition(isRevoked { try access.check() }, "a request that ended must not start again")
        parent.cancel()
        do { try access.check(); preconditionFailure("the caller's cancellation must still end the wait") }
        catch is CancelledError {}

        // A request waiting for a busy page, which has it but never replies.
        var ends: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        defer { close(ends[1]) }
        let channel = BrowserNativeResponseChannel(descriptor: ends[0])
        let readerDone = DispatchSemaphore(value: 0)
        precondition(channel.start(onFailure: { _ in }, onExit: { readerDone.signal() }))
        let revokeAt = Date().addingTimeInterval(0.3)
        let waiting = BrowserRequestAccess.cancellation(following: Cancellation()) { Date() < revokeAt }
        var sent = false
        let started = Date()
        precondition(isRevoked {
            _ = try channel.sendAndWait(["request_id": "busy"], requestID: "busy", timeout: 10, cancellation: waiting,
                                        isLivenessProbe: false, beforeWrite: { sent = true })
        }, "a waiting request must end when its access is removed")
        let elapsed = Date().timeIntervalSince(started)
        precondition(sent && elapsed >= 0.3 && elapsed < 3, "the wait must end soon after the removal: \(elapsed)")

        var written = false
        precondition(isRevoked {
            _ = try channel.sendAndWait(["request_id": "late"], requestID: "late", timeout: 10, cancellation: waiting,
                                        isLivenessProbe: false, beforeWrite: { written = true })
        } && !written, "a request whose access is gone must not be sent")
        channel.stop()
        shutdown(ends[0], SHUT_RDWR)
        precondition(readerDone.wait(timeout: .now() + 3) == .success)
        close(ends[0])
        print("PASS: browser request access")
    }

    private static func isRevoked(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch { return error is BrowserAccessRevokedError }
    }
}
