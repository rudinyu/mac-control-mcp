import CoreGraphics
import Foundation

@main
struct ScreenshotWindowIdentityTests {
    private struct Display: Equatable {
        let id: UInt32
        let frame: CGRect
    }

    static func main() {
        let frame = CGRect(x: 10, y: 20, width: 300, height: 200)
        let expectedDisplays = [Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))]
        precondition(ScreenshotWindowIdentity.topologyIsUnchanged(captured: expectedDisplays,
                                                                  current: expectedDisplays))
        precondition(!ScreenshotWindowIdentity.topologyIsUnchanged(
            captured: expectedDisplays,
            current: [Display(id: 2, frame: expectedDisplays[0].frame)]),
            "a changed display identity must invalidate screenshot coordinates")

        let processStart = ScreenshotWindowIdentity.ProcessStart(seconds: 100, microseconds: 42)
        precondition(ScreenshotWindowIdentity.processStartMatches(expected: processStart, current: processStart))
        precondition(!ScreenshotWindowIdentity.processStartMatches(
            expected: processStart, current: .init(seconds: 101, microseconds: 42)),
            "a relaunched process must not inherit the captured window identity")
        precondition(!ScreenshotWindowIdentity.processStartMatches(
            expected: processStart, current: .init(seconds: 100, microseconds: 43)))
        precondition(!ScreenshotWindowIdentity.processStartMatches(expected: processStart, current: nil),
                     "an unavailable process start must fail closed")

        precondition(ScreenshotWindowIdentity.accessibilityWindowIDMatches(
            accessibilityWindowID: 7, screenCaptureKitWindowID: 7))
        precondition(ScreenshotWindowIdentity.accessibilityWindowIDMatches(
            accessibilityWindowID: nil, screenCaptureKitWindowID: 7),
            "a missing native AX ID retains the existing geometry fallback")
        precondition(!ScreenshotWindowIdentity.accessibilityWindowIDMatches(
            accessibilityWindowID: 8, screenCaptureKitWindowID: 7),
            "different AX and ScreenCaptureKit IDs must be refused")
        precondition(ScreenshotWindowIdentity.accessibilityGeometryMatchesWhenWindowIDUnavailable(
            accessibilityWindowID: nil, accessibilityFrame: frame,
            screenCaptureKitFrame: CGRect(x: 11, y: 20, width: 300, height: 200)))
        precondition(!ScreenshotWindowIdentity.accessibilityGeometryMatchesWhenWindowIDUnavailable(
            accessibilityWindowID: nil, accessibilityFrame: frame,
            screenCaptureKitFrame: CGRect(x: 12, y: 20, width: 300, height: 200)),
            "without a native AX ID the captured frames must still agree")
        precondition(ScreenshotWindowIdentity.accessibilityGeometryMatchesWhenWindowIDUnavailable(
            accessibilityWindowID: 7, accessibilityFrame: frame,
            screenCaptureKitFrame: CGRect(x: 50, y: 60, width: 400, height: 250)),
            "a matching native AX ID retains the existing independent geometry allowance")

        let exact = candidate(windowID: 7, ownerPID: 44, frame: frame, title: "Editor")
        let exactCounts = matchCounts([exact], frame: frame)
        precondition(exactCounts == .init(sameWindowID: 1, sameOwner: 1, sameFrame: 1, sameTitle: 1))
        precondition(exactCounts.hasUniqueExactMatch)
        precondition(ScreenshotWindowIdentity.matchCounts(
            candidates: [candidate(windowID: 8, ownerPID: 44, frame: frame, title: "Editor")],
            windowID: 7, ownerPID: 44, frame: frame, title: "Editor").sameWindowID == 0,
            "a ScreenCaptureKit window ID mismatch must fail closed")
        let ownerMismatch = matchCounts([candidate(windowID: 7, ownerPID: 45, frame: frame, title: "Editor")],
                                        frame: frame)
        precondition(ownerMismatch.sameWindowID == 1 && ownerMismatch.sameOwner == 0,
                     "a ScreenCaptureKit owner mismatch must fail closed")
        let frameMismatch = matchCounts([candidate(windowID: 7, ownerPID: 44,
                                                   frame: CGRect(x: 12, y: 20, width: 300, height: 200),
                                                   title: "Editor")], frame: frame)
        precondition(frameMismatch.sameOwner == 1 && frameMismatch.sameFrame == 0,
                     "a ScreenCaptureKit frame mismatch must fail closed")
        let titleMismatch = matchCounts([candidate(windowID: 7, ownerPID: 44, frame: frame, title: "Other")],
                                        frame: frame)
        precondition(titleMismatch.sameFrame == 1 && titleMismatch.sameTitle == 0,
                     "a ScreenCaptureKit title mismatch must fail closed")
        let ambiguous = matchCounts([exact, exact], frame: frame)
        precondition(ambiguous.sameTitle == 2 && !ambiguous.hasUniqueExactMatch,
                     "ambiguous duplicate windows must fail closed")
        let twin = candidate(windowID: 8, ownerPID: 44, frame: frame, title: "Editor")
        precondition(ScreenshotWindowIdentity.isOnScreen(windowID: 7, ownerPID: 44, onScreenWindows: [twin, exact]))
        precondition(!ScreenshotWindowIdentity.isOnScreen(windowID: 7, ownerPID: 44, onScreenWindows: [twin]),
                     "an identical replacement must not stand in for a hidden window")
        precondition(!ScreenshotWindowIdentity.isOnScreen(windowID: 7, ownerPID: 45, onScreenWindows: [exact]))
        precondition(!ScreenshotWindowIdentity.isOnScreen(windowID: 7, ownerPID: 44, onScreenWindows: []),
                     "an unreadable window list must fail closed")
        precondition(ScreenshotWindowIdentity.titlesMatch("  Editor\n", "Editor"))
        precondition(ScreenshotWindowIdentity.titlesMatch(nil, " \n"))

        let capturedQuartz = ScreenshotWindowIdentity.QuartzWindow(
            windowID: 7, ownerPID: 44, frame: frame, isEligibleForPrivateCapture: true, sharingState: 2)
        precondition(ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: 7, windowID: 7, accessibilityMinimized: false,
            applicationHidden: false, capturedWindow: capturedQuartz))
        precondition(!ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: nil, windowID: 7, accessibilityMinimized: false,
            applicationHidden: false, capturedWindow: capturedQuartz))
        precondition(!ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: 8, windowID: 7, accessibilityMinimized: false,
            applicationHidden: false, capturedWindow: capturedQuartz))
        precondition(!ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: 7, windowID: 7, accessibilityMinimized: true,
            applicationHidden: false, capturedWindow: capturedQuartz))
        precondition(!ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: 7, windowID: 7, accessibilityMinimized: false,
            applicationHidden: true, capturedWindow: capturedQuartz))
        precondition(!ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: 7, windowID: 7, accessibilityMinimized: false,
            applicationHidden: false, capturedWindow: nil))
        precondition(!ScreenshotWindowIdentity.skyLightCaptureIsEligible(
            accessibilityWindowID: 7, windowID: 7, accessibilityMinimized: false,
            applicationHidden: false,
            capturedWindow: .init(windowID: 7, ownerPID: 44, frame: frame,
                                  isEligibleForPrivateCapture: false, sharingState: 2)))

        func quartz(_ windowID: UInt32 = 7, _ ownerPID: Int32 = 44,
                    _ quartzFrame: CGRect = frame, _ eligible: Bool = true,
                    _ sharingState: Int = 2) -> ScreenshotWindowIdentity.QuartzWindow {
            .init(windowID: windowID, ownerPID: ownerPID, frame: quartzFrame,
                  isEligibleForPrivateCapture: eligible, sharingState: sharingState)
        }
        precondition(ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz,
            currentWindow: quartz()))
        precondition(!ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz, currentWindow: nil))
        precondition(!ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz,
            currentWindow: quartz(8)))
        precondition(!ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz,
            currentWindow: quartz(7, 45)))
        precondition(!ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz,
            currentWindow: quartz(7, 44, frame, false)))
        precondition(!ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz,
            currentWindow: quartz(7, 44, frame, true, 3)))
        precondition(!ScreenshotWindowIdentity.skyLightCurrentQuartzMatches(
            expectedWindowID: 7, expectedOwnerPID: 44, capturedWindow: capturedQuartz,
            currentWindow: quartz(7, 44, CGRect(x: 12, y: 20, width: 300, height: 200))))

        print("Screenshot window identity tests passed")
    }

    private static func matchCounts(
        _ candidates: [ScreenshotWindowIdentity.Window], frame: CGRect
    ) -> ScreenshotWindowIdentity.MatchCounts {
        ScreenshotWindowIdentity.matchCounts(candidates: candidates, windowID: 7, ownerPID: 44,
                                             frame: frame, title: "Editor")
    }

    private static func candidate(
        windowID: UInt32, ownerPID: Int32, frame: CGRect, title: String?
    ) -> ScreenshotWindowIdentity.Window {
        .init(windowID: windowID, ownerPID: ownerPID, frame: frame, title: title)
    }
}
