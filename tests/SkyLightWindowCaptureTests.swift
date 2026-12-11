import CoreGraphics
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
        precondition(!SkyLightWindowCapture.QuartzWindow(
            windowID: 9, ownerPID: 33, frame: frame, layer: 0,
            alpha: 0.01, isOnScreen: true, sharingState: Int(CGWindowSharingType.readOnly.rawValue)
        ).isEligibleForPrivateCapture, "transparent windows must be rejected")

        print("SkyLight window capture tests passed")
    }
}
