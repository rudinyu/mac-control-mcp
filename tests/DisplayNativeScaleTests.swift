import CoreGraphics
import Foundation

@main
struct DisplayNativeScaleTests {
    static func main() {
        let bounds = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        var cache = DisplayNativeScaleCache()
        var reads = 0
        func ask(_ rect: CGRect, at now: TimeInterval, size: CGSize? = nil, scale: CGFloat = 2) -> CGFloat? {
            cache.scale(for: 9, bounds: rect, now: now) { reads += 1; return (size ?? rect.size, scale) }
        }
        precondition(ask(bounds, at: 100) == 2 && reads == 1, "the first question asks the system")
        precondition(ask(bounds, at: 104, scale: 1) == 2 && reads == 1, "a recent answer is used again")
        precondition(ask(bounds, at: 105, scale: 1) == 1 && reads == 2, "an old answer is asked again")
        let resized = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        precondition(ask(resized, at: 106) == 2 && reads == 3, "changed bounds are asked again")
        precondition(ask(resized, at: 50) == 2 && reads == 4, "a clock that went back does not extend an answer")
        precondition(ask(bounds, at: 200, size: resized.size) == nil, "an answer for another size is refused")
        for scale in [CGFloat.nan, .infinity, 0, 0.5, -1] {
            precondition(ask(bounds, at: 200, scale: scale) == nil, "an unusable scale is refused")
        }
        reads = 0
        precondition(cache.scale(for: 9, bounds: bounds, now: 200) { reads += 1; return nil } == nil, "no answer")
        precondition(ask(bounds, at: 200) == 2 && reads == 2, "a failed question is not remembered")
        precondition(cache.scale(for: 10, bounds: bounds, now: 200) { reads += 1; return (bounds.size, 1) } == 1
                     && reads == 3, "displays are kept apart")
        print("Display native scale tests passed")
    }
}
