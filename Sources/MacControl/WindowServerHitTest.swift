import CoreGraphics
import Foundation

/// Asks the window server which window a click at a global point would reach. Nothing is posted.
///
/// The public equivalent, NSWindow.windowNumber(at:belowWindowWithWindowNumber:), always answers 0 in
/// a process without an NSApplication, and this helper has none. The two agreed on every point of a
/// full-screen grid on macOS 27.3. A missing symbol or an error means "unknown", which callers refuse.
enum WindowServerHitTest {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias FindWindow = @convention(c) (
        Int32, Int32, Int32, Int32, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>,
        UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                                       RTLD_LAZY | RTLD_LOCAL)
    private static let mainConnection: MainConnection? = resolve("SLSMainConnectionID")
    private static let findWindow: FindWindow? = resolve("SLSFindWindowAndOwner")

    /// `point` uses the top-left origin of the main display, like the window list.
    static func window(at point: CGPoint) -> CGWindowID? {
        guard point.x.isFinite, point.y.isFinite, let mainConnection, let findWindow else { return nil }
        var screenPoint = point
        var windowPoint = CGPoint.zero
        var windowID: CGWindowID = 0
        var owner: Int32 = 0
        guard findWindow(mainConnection(), 0, 1, 0, &screenPoint, &windowPoint, &windowID, &owner) == 0,
              windowID != 0 else { return nil }
        return windowID
    }

    private static func resolve<T>(_ symbol: String) -> T? {
        guard let handle, let address = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }
}
