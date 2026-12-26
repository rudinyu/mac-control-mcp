import Dispatch
import Foundation

/// Thrown while a browser request waits, once the person has removed the access that it needs.
struct BrowserAccessRevokedError: Error {
    /// Whether the browser may already have the request.
    var dispatched = false
}

/// Ends a waiting browser request at the same safe places as cancellation when its access is removed.
enum BrowserRequestAccess {
    /// Rechecking reads the grants from disk, so it runs less often than the cancellation check.
    static let recheckNanoseconds: UInt64 = 100_000_000

    static func cancellation(following parent: Cancellation,
                             nowNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                             isAllowed: @escaping () -> Bool) -> Cancellation {
        let lock = NSLock()
        var lastCheck: UInt64?
        var revoked = false
        let cancellation = Cancellation()
        cancellation.stopCheck = {
            try parent.check()
            lock.lock(); defer { lock.unlock() }
            let now = nowNanoseconds()
            if !revoked, lastCheck.map({ now &- $0 >= recheckNanoseconds }) ?? true {
                lastCheck = now
                revoked = !isAllowed()
            }
            if revoked { throw BrowserAccessRevokedError() }
        }
        return cancellation
    }
}
