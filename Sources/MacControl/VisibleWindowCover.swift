import CoreGraphics
import Foundation

/// Decides whether a window really covers a point of the target window.
///
/// Notification Center keeps one transparent window over a whole display. The window list reports it
/// as an opaque-looking window above every app, although clicks pass through it wherever it draws
/// nothing. Only that window may be looked through, and only when the window server confirms, for the
/// same point, that a click would reach the target. Every other window in front counts as a cover.
enum VisibleWindowCover {
    static let notificationCenterPath = "/System/Library/CoreServices/NotificationCenter.app"

    /// The level of floating panels, such as the search results that some chat apps show only while in front.
    /// Menus, alerts, and system overlays are on other levels and stay out of reach.
    static let floatingLayer = Int(CGWindowLevelForKey(.floatingWindow))

    struct Window {
        let id: CGWindowID
        let ownerPID: pid_t
        let frame: CGRect
        let alpha: Double?
        let isPassThroughOverlay: Bool
    }

    enum Evidence: Equatable {
        case topmost
        /// Only the pass-through overlay is in front; the window server must confirm the point.
        case needsHitTest
        case covered
    }

    /// The path is on the sealed system volume, so another app cannot claim it with a copied bundle ID.
    static func isPassThroughOverlay(layer: Int?, frame: CGRect, displays: [CGRect],
                                     ownerBundlePath: () -> String?) -> Bool {
        guard let layer, layer > 0, isValid(frame), displays.contains(frame) else { return false }
        return ownerBundlePath() == notificationCenterPath
    }

    /// `windows` is ordered front to back. An earlier window with unknown geometry is a cover.
    static func evidence(at point: CGPoint, windows: [Window], windowID: CGWindowID,
                         ownerPID: pid_t) -> Evidence {
        var passedOverlay = false
        for window in windows where (window.alpha ?? 1) > 0.01
            && (!isValid(window.frame) || window.frame.contains(point)) {
            if window.isPassThroughOverlay { passedOverlay = true; continue }
            guard window.id == windowID, window.ownerPID == ownerPID else { return .covered }
            return passedOverlay ? .needsHitTest : .topmost
        }
        return .covered
    }

    static func isUncovered(at point: CGPoint, windows: [Window], windowID: CGWindowID, ownerPID: pid_t,
                            hitTest: (CGPoint) -> CGWindowID?) -> Bool {
        switch evidence(at: point, windows: windows, windowID: windowID, ownerPID: ownerPID) {
        case .topmost: return true
        case .needsHitTest: return hitTest(point) == windowID
        case .covered: return false
        }
    }

    /// The centre and the middle of each quarter, so a notification over the centre does not decide alone.
    static func samplePoints(in area: CGRect) -> [CGPoint] {
        [(0.5, 0.5), (0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)].map {
            CGPoint(x: area.minX + area.width * $0.0, y: area.minY + area.height * $0.1)
        }
    }

    /// A notification is drawn inside the overlay, so it has no frame of its own to sample against.
    /// Fill the gaps of a drag path so that one lying between two samples is still found.
    /// Returns nil when the path needs more than `limit` points.
    static func filledPath(_ points: [CGPoint], spacing: CGFloat = 8, limit: Int = 4096) -> [CGPoint]? {
        guard let first = points.first, spacing > 0 else { return points }
        var filled = [first]
        for (start, end) in zip(points, points.dropFirst()) {
            let distance = hypot(end.x - start.x, end.y - start.y)
            guard distance.isFinite, distance / spacing <= CGFloat(limit) else { return nil }
            let steps = max(1, Int((distance / spacing).rounded(.up)))
            guard filled.count + steps <= limit else { return nil }
            for step in 1...steps {
                let progress = CGFloat(step) / CGFloat(steps)
                filled.append(step == steps ? end : CGPoint(x: start.x + (end.x - start.x) * progress,
                                                            y: start.y + (end.y - start.y) * progress))
            }
        }
        return filled
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite
            && [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite)
            && rect.width > 0 && rect.height > 0
    }
}
