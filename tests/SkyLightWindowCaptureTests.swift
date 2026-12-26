import CoreGraphics
import Darwin
import Foundation

@main
struct SkyLightWindowCaptureTests {
    static func main() {
        let frame = CGRect(x: 20, y: 40, width: 234, height: 64)
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 468, rawHeight: 128, windowFrame: frame,
                displayScale: 2, fullResolution: false
            ) == .init(width: 234, height: 64),
            "normal output should use point-sized pixels only after raw backing-size proof"
        )
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 468, rawHeight: 128, windowFrame: frame,
                displayScale: 2, fullResolution: true
            ) == .init(width: 468, height: 128),
            "full-resolution output should retain the validated backing dimensions"
        )

        let fractional = CGRect(x: -100, y: 25, width: 234.2, height: 64.3)
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 469, rawHeight: 129, windowFrame: fractional,
                displayScale: 2, fullResolution: false
            ) == .init(width: 235, height: 65),
            "fractional point frames should use bounded ceiling dimensions"
        )

        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 234, rawHeight: 64, windowFrame: frame,
                displayScale: 2, fullResolution: true
            ) == nil,
            "a downsampled thumbnail must not be accepted as a full-resolution raw capture"
        )
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 467, rawHeight: 128, windowFrame: frame,
                displayScale: 2, fullResolution: false
            ) == nil,
            "one-pixel geometry mismatches must be rejected"
        )
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 468, rawHeight: 128, windowFrame: frame,
                displayScale: 0, fullResolution: false
            ) == nil,
            "a missing display scale must not validate capture geometry"
        )
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 16_385, rawHeight: 1,
                windowFrame: CGRect(x: 0, y: 0, width: 16_385, height: 1),
                displayScale: 1, fullResolution: true
            ) == nil,
            "dimension limits must reject an oversized raw image"
        )
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 14_000, rawHeight: 3_000,
                windowFrame: CGRect(x: 0, y: 0, width: 14_000, height: 3_000),
                displayScale: 1, fullResolution: true
            ) == nil,
            "pixel-count limits must reject an oversized image"
        )
        precondition(
            SkyLightWindowCapture.verifiedOutputSize(
                rawWidth: 10, rawHeight: 10,
                windowFrame: CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
                displayScale: 1, fullResolution: false
            ) == nil,
            "non-finite AX frames must be rejected"
        )

        let smallWindow = CGRect(x: 40, y: 70, width: 107, height: 119)
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: smallWindow, windowServerFrame: smallWindow,
                rawWidth: 214, rawHeight: 238, displayScale: 2, fullResolution: false
            ) == .init(width: 107, height: 119),
            "a small window with matching presentation and backing geometry should accept its normal frame"
        )
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: smallWindow, windowServerFrame: smallWindow,
                rawWidth: 214, rawHeight: 238, displayScale: 2, fullResolution: true
            ) == .init(width: 214, height: 238),
            "a small window with matching presentation and backing geometry should accept full resolution"
        )

        let stageManagerPresentation = CGRect(x: 12, y: 40, width: 107, height: 119)
        let stageManagerBacking = CGRect(x: 12, y: 40, width: 1065, height: 766)
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: stageManagerPresentation, windowServerFrame: stageManagerBacking,
                rawWidth: 214, rawHeight: 238, displayScale: 2, fullResolution: false
            ) == nil,
            "a Stage Manager thumbnail must not validate pixels that disagree with its independent backing frame"
        )
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: stageManagerPresentation, windowServerFrame: stageManagerBacking,
                rawWidth: 2130, rawHeight: 1532, displayScale: 2, fullResolution: true
            ) == .init(width: 2130, height: 1532),
            "a recovered Stage Manager backing image should be eligible at full resolution"
        )
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: stageManagerPresentation, windowServerFrame: stageManagerBacking,
                rawWidth: 2130, rawHeight: 1532, displayScale: 2, fullResolution: false
            ) == .init(width: 1065, height: 766),
            "a recovered Stage Manager backing image should map to its native point dimensions"
        )

        precondition(
            SkyLightWindowCapture.isShownAsThumbnail(shown: stageManagerPresentation, full: stageManagerBacking),
            "a window shown at a fraction of its real size should get the thumbnail guidance"
        )
        precondition(
            !SkyLightWindowCapture.isShownAsThumbnail(shown: stageManagerBacking, full: stageManagerBacking)
                && !SkyLightWindowCapture.isShownAsThumbnail(
                    shown: CGRect(x: 12, y: 40, width: 107, height: 766), full: stageManagerBacking)
                && !SkyLightWindowCapture.isShownAsThumbnail(shown: .null, full: stageManagerBacking),
            "a full-size, partly narrower, or invalid frame should keep the general guidance"
        )
        let guidance = SkyLightWindowCapture.thumbnailGuidance
        let routes = ["mac_ax_action", "mac_agent_display", "background:false"].map { guidance.range(of: $0)?.lowerBound }
        precondition(routes.allSatisfy { $0 != nil } && routes.compactMap { $0 } == routes.compactMap { $0 }.sorted(),
                     "the guidance should name Accessibility first and the route that changes the foreground app last")

        let fixtureWindow = CGRect(x: 90, y: 120, width: 520, height: 312)
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: fixtureWindow, windowServerFrame: fixtureWindow,
                rawWidth: 1040, rawHeight: 624, displayScale: 2, fullResolution: false
            ) == .init(width: 520, height: 312),
            "a complete fixture window should retain its valid normal-resolution geometry"
        )
        precondition(
            SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                presentationFrame: CGRect(x: CGFloat.nan, y: 0, width: 520, height: 312),
                windowServerFrame: fixtureWindow, rawWidth: 1040, rawHeight: 624,
                displayScale: 2, fullResolution: true
            ) == nil,
            "an invalid public presentation frame must remain rejected even when backing pixels match"
        )

        let visible = SkyLightWindowCapture.QuartzWindow(
            windowID: 9, ownerPID: 33, frame: frame, layer: 0,
            alpha: 1, isOnScreen: true, sharingState: Int(CGWindowSharingType.readOnly.rawValue)
        )
        precondition(visible.isPubliclyShareable && visible.isEligibleForPrivateCapture)
        let compositorOffscreen = SkyLightWindowCapture.QuartzWindow(
            windowID: 10, ownerPID: 33, frame: frame, layer: 0,
            alpha: 1, isOnScreen: false, sharingState: Int(CGWindowSharingType.readOnly.rawValue)
        )
        precondition(compositorOffscreen.isEligibleForPrivateCapture,
                     "an off-screen but publicly shared Stage Manager window may still be captured")
        let visibilityUnknown = SkyLightWindowCapture.QuartzWindow(
            windowID: 11, ownerPID: 33, frame: frame, layer: 0,
            alpha: 1, isOnScreen: nil, sharingState: Int(CGWindowSharingType.readWrite.rawValue)
        )
        precondition(visibilityUnknown.isEligibleForPrivateCapture,
                     "missing on-screen metadata alone must not block a publicly shared window")
        precondition(!SkyLightWindowCapture.QuartzWindow(
            windowID: 9, ownerPID: 33, frame: frame, layer: 0,
            alpha: 1, isOnScreen: true, sharingState: Int(CGWindowSharingType.none.rawValue)
        ).isEligibleForPrivateCapture, "sharing-disabled windows must be rejected")
        precondition(!SkyLightWindowCapture.QuartzWindow(
            windowID: 9, ownerPID: 33, frame: frame, layer: 1,
            alpha: 1, isOnScreen: true, sharingState: Int(CGWindowSharingType.readOnly.rawValue)
        ).isEligibleForPrivateCapture, "non-window layers must be rejected")
        for otherSpace in [compositorOffscreen, visibilityUnknown] {
            let reason = otherSpace.otherSpaceCaptureFailure(permissionGranted: true, appHidden: false, minimized: false)
            precondition(reason?.contains("capture_method=skylight") == true && reason?.contains("permission is granted") == true,
                         "a window on another Space needs the working capture method, not a permission hint")
            precondition(otherSpace.otherSpaceCaptureFailure(permissionGranted: false, appHidden: false, minimized: false) == nil,
                         "a missing permission must keep the permission hint")
            precondition(otherSpace.otherSpaceCaptureFailure(permissionGranted: true, appHidden: true, minimized: false) == nil
                         && otherSpace.otherSpaceCaptureFailure(permissionGranted: true, appHidden: false, minimized: true) == nil
                         && otherSpace.otherSpaceCaptureFailure(permissionGranted: true, appHidden: nil, minimized: nil) == nil,
                         "SkyLight must not be suggested for a hidden, minimized, or unknown window")
        }
        precondition(visible.otherSpaceCaptureFailure(permissionGranted: true, appHidden: false, minimized: false) == nil,
                     "a visible window must keep the original failure")
        precondition(visible.skyLightInputLayerRefusal == nil, "a normal window must not be refused by its layer")
        for layer in [-1, 3] {
            let refusal = SkyLightWindowCapture.QuartzWindow(
                windowID: 9, ownerPID: 33, frame: frame, layer: layer,
                alpha: 1, isOnScreen: true, sharingState: Int(CGWindowSharingType.readOnly.rawValue)
            ).skyLightInputLayerRefusal
            precondition(refusal?.contains("another screenshot will not change this") == true,
                         "a floating window needs a refusal that does not ask for a new screenshot")
        }
        precondition(!SkyLightWindowCapture.QuartzWindow(
            windowID: 9, ownerPID: 33, frame: frame, layer: 0,
            alpha: 0.01, isOnScreen: true, sharingState: Int(CGWindowSharingType.readOnly.rawValue)
        ).isEligibleForPrivateCapture, "transparent windows must be rejected")

        let targetWindowID: CGWindowID = 90
        let targetPID: pid_t = 330
        let targetFrame = CGRect(x: 80, y: 120, width: 520, height: 312)
        let sharingState = Int(CGWindowSharingType.readOnly.rawValue)
        let processStart = timeval(tv_sec: 100, tv_usec: 42)
        let expectedSize = SkyLightWindowCapture.PixelSize(width: 1040, height: 624)
        let publicWindow = SkyLightWindowCapture.QuartzWindow(
            windowID: targetWindowID, ownerPID: targetPID, frame: targetFrame,
            layer: 0, alpha: 1, isOnScreen: true, sharingState: sharingState)

        func fallbackEvidence(
            trigger: SkyLightWindowCapture.PrivateCaptureFallbackTrigger = .missingScreenCaptureKitWindow,
            match: SkyLightWindowCapture.ScreenCaptureKitWindowMatch = .missing,
            permission: Bool = true,
            processVisible: Bool = true,
            currentStart: timeval? = processStart,
            windowID: CGWindowID = targetWindowID,
            pid: pid_t = targetPID,
            presentationFrame: CGRect = targetFrame,
            selectedSharing: Int? = sharingState,
            quartz: SkyLightWindowCapture.QuartzWindow? = nil,
            expectedBackingFrame: CGRect = targetFrame,
            currentBackingFrame: CGRect? = targetFrame,
            scale: CGFloat = 2,
            expectedPixels: SkyLightWindowCapture.PixelSize = expectedSize
        ) -> SkyLightWindowCapture.MissingMatchFallbackEvidence {
            SkyLightWindowCapture.MissingMatchFallbackEvidence(
                trigger: trigger,
                match: match,
                screenRecordingAuthorized: permission,
                processIsLiveAndVisible: processVisible,
                expectedProcessStart: processStart,
                currentProcessStart: currentStart,
                targetWindowID: windowID,
                targetPID: pid,
                selectedPresentationFrame: presentationFrame,
                selectedSharingState: selectedSharing,
                quartzWindow: quartz ?? publicWindow,
                expectedWindowServerFrame: expectedBackingFrame,
                currentWindowServerFrame: currentBackingFrame,
                displayScale: scale,
                expectedPixelSize: expectedPixels)
        }

        let noSCKWindow = SkyLightWindowCapture.screenCaptureKitWindowMatch(
            windowID: targetWindowID, ownerPID: targetPID, candidates: [])
        precondition(noSCKWindow == .missing,
                     "only a zero-entry window ID lookup is classified as missing")
        precondition(SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(match: noSCKWindow)),
            "a true zero-match may fallback when all independent identity and size evidence agrees")

        let wrongOwnerCandidate = SkyLightWindowCapture.ScreenCaptureKitWindowCandidate(
            windowID: targetWindowID, ownerPID: targetPID + 1, layer: 0,
            isOnScreen: true, isActive: true)
        let wrongOwnerMatch = SkyLightWindowCapture.screenCaptureKitWindowMatch(
            windowID: targetWindowID, ownerPID: targetPID, candidates: [wrongOwnerCandidate])
        precondition(wrongOwnerMatch == .wrongOwner,
                     "same-ID wrong-owner records must not be treated as a zero match")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(match: wrongOwnerMatch)),
            "a wrong owner must refuse private fallback")

        let eligibleCandidate = SkyLightWindowCapture.ScreenCaptureKitWindowCandidate(
            windowID: targetWindowID, ownerPID: targetPID, layer: 0,
            isOnScreen: true, isActive: true)
        let duplicateMatch = SkyLightWindowCapture.screenCaptureKitWindowMatch(
            windowID: targetWindowID, ownerPID: targetPID,
            candidates: [eligibleCandidate, eligibleCandidate])
        precondition(duplicateMatch == .ambiguous,
                     "multiple SCK records must remain ambiguous")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(match: duplicateMatch)),
            "multiple SCK records must refuse private fallback")

        let inactiveMatch = SkyLightWindowCapture.screenCaptureKitWindowMatch(
            windowID: targetWindowID, ownerPID: targetPID,
            candidates: [.init(windowID: targetWindowID, ownerPID: targetPID, layer: 0,
                               isOnScreen: true, isActive: false)])
        precondition(inactiveMatch == .ineligible
                        && !SkyLightWindowCapture.permitsPrivateCaptureFallback(
                            fallbackEvidence(match: inactiveMatch)),
                     "a unique but inactive SCK record must not be converted into a missing match")
        let wrongLayerMatch = SkyLightWindowCapture.screenCaptureKitWindowMatch(
            windowID: targetWindowID, ownerPID: targetPID,
            candidates: [.init(windowID: targetWindowID, ownerPID: targetPID, layer: 1,
                               isOnScreen: true, isActive: true)])
        precondition(wrongLayerMatch == .ineligible
                        && !SkyLightWindowCapture.permitsPrivateCaptureFallback(
                            fallbackEvidence(match: wrongLayerMatch)),
                     "a wrong-layer record must not be converted into a missing match")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(trigger: .missingScreenCaptureKitWindow, match: .uniqueEligible)),
            "the missing-match trigger must require the missing classification")
        precondition(SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(trigger: .nativeGeometryMismatch, match: .uniqueEligible)),
            "the existing unique-window native-geometry fallback remains supported")

        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(permission: false)), "Screen Recording denial must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(processVisible: false)), "a hidden or dead process must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(currentStart: timeval(tv_sec: 101, tv_usec: 42))),
            "a stale process-start identity must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(windowID: 0)), "a zero target window ID must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(pid: targetPID + 1)), "a changed target PID must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(selectedSharing: Int(CGWindowSharingType.none.rawValue))),
            "a sharing-disabled target must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(quartz: .init(windowID: targetWindowID + 1, ownerPID: targetPID,
                                           frame: targetFrame, layer: 0, alpha: 1,
                                           isOnScreen: true, sharingState: sharingState))),
            "a public window ID mismatch must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(quartz: .init(windowID: targetWindowID, ownerPID: targetPID + 1,
                                           frame: targetFrame, layer: 0, alpha: 1,
                                           isOnScreen: true, sharingState: sharingState))),
            "a public owner mismatch must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(quartz: .init(windowID: targetWindowID, ownerPID: targetPID,
                                           frame: targetFrame, layer: 0, alpha: 1,
                                           isOnScreen: false, sharingState: sharingState))),
            "an off-screen public window must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(quartz: .init(windowID: targetWindowID, ownerPID: targetPID,
                                           frame: targetFrame.offsetBy(dx: 1, dy: 0), layer: 0,
                                           alpha: 1, isOnScreen: true, sharingState: sharingState))),
            "a changed public presentation frame must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(quartz: .init(windowID: targetWindowID, ownerPID: targetPID,
                                           frame: targetFrame, layer: 0, alpha: 1,
                                           isOnScreen: true,
                                           sharingState: Int(CGWindowSharingType.readWrite.rawValue)))),
            "a changed public sharing state must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(currentBackingFrame: targetFrame.offsetBy(dx: 0, dy: 1))),
            "changed WindowServer backing bounds must refuse fallback")
        precondition(!SkyLightWindowCapture.permitsPrivateCaptureFallback(
            fallbackEvidence(expectedBackingFrame: targetFrame,
                             expectedPixels: .init(width: 1039, height: 624))),
            "the expected raw pixel size must match the independent backing frame and display scale")
        precondition(!SkyLightWindowCapture.fallbackImageMatchesExpectedSize(
            width: 1039, height: 624, evidence: fallbackEvidence()),
            "a one-pixel wrong raw width must refuse fallback")
        precondition(!SkyLightWindowCapture.fallbackImageMatchesExpectedSize(
            width: 1040, height: 623, evidence: fallbackEvidence()),
            "a one-pixel wrong raw height must refuse fallback")
        precondition(SkyLightWindowCapture.fallbackImageMatchesExpectedSize(
            width: 1040, height: 624, evidence: fallbackEvidence()),
            "only the exact expected raw backing dimensions may pass")

        let requirements = SkyLightWindowCapture.PrivateCaptureRequirements(
            presentationFrame: targetFrame, sharingState: sharingState,
            windowServerFrame: targetFrame)
        precondition(SkyLightWindowCapture.privateCaptureRequirementsMatch(
            windowID: targetWindowID, ownerPID: targetPID, quartzWindow: publicWindow,
            windowServerFrame: targetFrame, requirements: requirements),
            "the final pre-capture public identity and geometry recheck should accept exact evidence")
        precondition(!SkyLightWindowCapture.privateCaptureRequirementsMatch(
            windowID: targetWindowID, ownerPID: targetPID, quartzWindow: publicWindow,
            windowServerFrame: targetFrame.offsetBy(dx: 1, dy: 0), requirements: requirements),
            "the final pre-capture WindowServer geometry recheck must refuse changed bounds")

        let window = CGRect(x: 560, y: 60, width: 900, height: 700)
        let sheet = CGRect(x: 570, y: 186, width: 880, height: 448)
        precondition(SkyLightWindowCapture.attachedWindowsStayInside(window, others: []),
                     "a window on its own keeps its coordinates")
        precondition(SkyLightWindowCapture.attachedWindowsStayInside(window, others: [sheet, window]),
                     "a sheet inside its window may be drawn with it")
        precondition(!SkyLightWindowCapture.attachedWindowsStayInside(sheet, others: [window]),
                     "a sheet must not be captured together with the larger window behind it")
        precondition(!SkyLightWindowCapture.attachedWindowsStayInside(window, others: [sheet, sheet.offsetBy(dx: 100, dy: 0)]),
                     "one attached window that sticks out moves the whole picture")

        print("SkyLight window capture tests passed")
    }
}
