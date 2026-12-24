import CoreGraphics
import Foundation

@main
struct VisibleWindowCoverTests {
    typealias Window = VisibleWindowCover.Window

    static func main() {
        var failures = 0
        func check(_ name: String, _ passed: Bool) {
            print(passed ? "PASS \(name)" : "FAIL \(name)")
            if !passed { failures += 1 }
        }
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let side = CGRect(x: 1920, y: -200, width: 1280, height: 800)
        func overlay(_ layer: Int?, _ frame: CGRect, _ path: String?) -> Bool {
            VisibleWindowCover.isPassThroughOverlay(layer: layer, frame: frame, displays: [display, side],
                                                    ownerBundlePath: { path })
        }
        let system = VisibleWindowCover.notificationCenterPath
        check("the system overlay over a whole display qualifies", overlay(23, display, system))
        check("the overlay of a second display qualifies", overlay(23, side, system))
        check("another app over the whole display is a cover", !overlay(23, display, "/Applications/Other.app"))
        check("a copy of Notification Center elsewhere is a cover",
              !overlay(23, display, "/private/tmp/NotificationCenter.app"))
        check("an unknown owner is a cover", !overlay(23, display, nil))
        check("a smaller Notification Center window is a cover",
              !overlay(23, CGRect(x: 1500, y: 30, width: 400, height: 100), system))
        check("an ordinary or unknown layer is a cover", !overlay(0, display, system) && !overlay(nil, display, system))

        func window(_ id: CGWindowID, _ frame: CGRect, pid: pid_t = 9, alpha: Double? = 1,
                    overlay: Bool = false) -> Window {
            Window(id: id, ownerPID: pid, frame: frame, alpha: alpha, isPassThroughOverlay: overlay)
        }
        let notification = window(35, display, pid: 781, overlay: true)
        let target = window(7, CGRect(x: 700, y: 168, width: 620, height: 532))
        let cover = window(8, CGRect(x: 660, y: 88, width: 740, height: 652), pid: 10)
        let point = CGPoint(x: 850, y: 333)
        var asked = 0
        func uncovered(_ windows: [Window], reaches: CGWindowID?) -> Bool {
            asked = 0
            return VisibleWindowCover.isUncovered(at: point, windows: windows, windowID: 7, ownerPID: 9,
                                                  hitTest: { _ in asked += 1; return reaches })
        }
        check("a window in front needs no further proof", uncovered([target, cover], reaches: nil) && asked == 0)
        check("behind the overlay the window server confirms the target",
              uncovered([notification, target], reaches: 7) && asked == 1)
        check("a notification drawn at the point refuses", !uncovered([notification, target], reaches: 35))
        check("an unanswered query refuses", !uncovered([notification, target], reaches: nil))
        check("a real cover refuses whatever the query says",
              !uncovered([notification, cover, target], reaches: 7) && asked == 0)
        check("a cover in front of the overlay refuses", !uncovered([cover, notification, target], reaches: 7))
        check("an unknown frame in front refuses", !uncovered([window(3, .null), target], reaches: 7))
        check("an unknown transparency in front refuses",
              !uncovered([window(3, cover.frame, alpha: nil), target], reaches: 7))
        check("a fully transparent window is not a cover",
              uncovered([window(3, cover.frame, alpha: 0), target], reaches: nil))
        check("the same window number of another process refuses",
              !uncovered([window(7, target.frame, pid: 10)], reaches: 7))
        check("no window at the point refuses", !uncovered([notification], reaches: 7))

        check("only the ordinary floating level counts as floating", VisibleWindowCover.floatingLayer == 3)

        let samples = VisibleWindowCover.samplePoints(in: target.frame)
        check("a visible part is checked at five different points inside it", samples.count == 5
            && Set(samples.map { "\($0.x),\($0.y)" }).count == 5 && samples.allSatisfy(target.frame.contains))
        let path = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 5)]
        let filled = VisibleWindowCover.filledPath(path) ?? []
        check("a filled path leaves no gap over 8 points", zip(filled, filled.dropFirst())
            .allSatisfy { hypot($1.x - $0.x, $1.y - $0.y) <= 8.001 })
        check("a filled path keeps every given point", path.allSatisfy(filled.contains))
        check("one point stays one point", VisibleWindowCover.filledPath([point]) == [point])
        check("a path beyond the limit is refused",
              VisibleWindowCover.filledPath([.zero, CGPoint(x: 100_000, y: 0)]) == nil)
        check("a path that is not finite is refused",
              VisibleWindowCover.filledPath([.zero, CGPoint(x: CGFloat.nan, y: 0)]) == nil)
        check("the window server is not asked about a point that is not finite",
              WindowServerHitTest.window(at: CGPoint(x: CGFloat.nan, y: 0)) == nil)
        if failures > 0 { exit(1) }
        print("All visible window cover tests passed")
    }
}
