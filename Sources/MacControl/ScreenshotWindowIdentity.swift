import CoreGraphics
import Foundation

/// Pure identity checks for screenshot-bound background window input.
/// Runtime callers provide captured and current observations; this type never queries macOS state.
enum ScreenshotWindowIdentity {
    struct ProcessStart: Equatable {
        let seconds: Int64
        let microseconds: Int64
    }

    struct Window: Equatable {
        let windowID: UInt32
        let ownerPID: Int32?
        let frame: CGRect
        let title: String?
    }

    struct MatchCounts: Equatable {
        let sameWindowID: Int
        let sameOwner: Int
        let sameFrame: Int
        let sameTitle: Int

        var hasUniqueExactMatch: Bool { sameTitle == 1 }
    }

    struct QuartzWindow {
        let windowID: UInt32
        let ownerPID: Int32
        let frame: CGRect
        let isEligibleForPrivateCapture: Bool
        let sharingState: Int
    }

    static func topologyIsUnchanged<Value: Equatable>(captured: Value, current: Value) -> Bool {
        captured == current
    }

    static func processStartMatches(expected: ProcessStart, current: ProcessStart?) -> Bool {
        current == expected
    }

    static func accessibilityWindowIDMatches(accessibilityWindowID: UInt32?, screenCaptureKitWindowID: UInt32) -> Bool {
        accessibilityWindowID == nil || accessibilityWindowID == screenCaptureKitWindowID
    }

    static func accessibilityGeometryMatchesWhenWindowIDUnavailable(
        accessibilityWindowID: UInt32?, accessibilityFrame: CGRect, screenCaptureKitFrame: CGRect
    ) -> Bool {
        accessibilityWindowID != nil || framesMatch(accessibilityFrame, screenCaptureKitFrame)
    }

    static func matchCounts(
        candidates: [Window], windowID: UInt32, ownerPID: Int32, frame: CGRect, title: String?
    ) -> MatchCounts {
        let sameWindowID = candidates.filter { $0.windowID == windowID }
        let sameOwner = sameWindowID.filter { $0.ownerPID == ownerPID }
        let sameFrame = sameOwner.filter { framesMatch($0.frame, frame) }
        let sameTitle = sameFrame.filter { titlesMatch($0.title, title) }
        return MatchCounts(sameWindowID: sameWindowID.count, sameOwner: sameOwner.count,
                           sameFrame: sameFrame.count, sameTitle: sameTitle.count)
    }

    /// ScreenCaptureKit lists hidden windows too, so being on screen needs its own proof.
    static func isOnScreen(windowID: UInt32, ownerPID: Int32, onScreenWindows: [Window]) -> Bool {
        onScreenWindows.filter { $0.windowID == windowID && $0.ownerPID == ownerPID }.count == 1
    }

    static func skyLightCaptureIsEligible(
        accessibilityWindowID: UInt32?, windowID: UInt32, accessibilityMinimized: Bool?,
        applicationHidden: Bool?, capturedWindow: QuartzWindow?
    ) -> Bool {
        accessibilityWindowID == windowID && accessibilityMinimized == false
            && applicationHidden == false && capturedWindow?.isEligibleForPrivateCapture == true
    }

    static func skyLightCurrentQuartzMatches(
        expectedWindowID: UInt32, expectedOwnerPID: Int32, capturedWindow: QuartzWindow,
        currentWindow: QuartzWindow?
    ) -> Bool {
        guard let currentWindow else { return false }
        return currentWindow.windowID == expectedWindowID
            && currentWindow.ownerPID == expectedOwnerPID
            && currentWindow.isEligibleForPrivateCapture
            && currentWindow.sharingState == capturedWindow.sharingState
            && framesMatch(currentWindow.frame, capturedWindow.frame)
    }

    static func validFrame(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite && frame.width.isFinite && frame.height.isFinite
            && frame.width > 0 && frame.height > 0
    }

    static func framesMatch(_ first: CGRect, _ second: CGRect) -> Bool {
        validFrame(first) && validFrame(second)
            && abs(first.minX - second.minX) <= 1 && abs(first.minY - second.minY) <= 1
            && abs(first.width - second.width) <= 1 && abs(first.height - second.height) <= 1
    }

    static func normalizedTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func titlesMatch(_ first: String?, _ second: String?) -> Bool {
        normalizedTitle(first) == normalizedTitle(second)
    }
}
