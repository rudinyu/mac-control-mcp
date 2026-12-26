import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// A screenshot surface for one live, publicly shareable window. This code deliberately does not
/// inspect Accessibility elements; callers may use it for screenshot-only sessions when AX trust
/// is unavailable.
enum ComputerUseScreen {
    struct Display: Equatable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
        let backingScale: CGFloat
        let modePixelWidth: Int
        let modePixelHeight: Int
        let rotation: Double
    }

    /// An immutable coordinate baseline. `frame` is the native backing geometry used by the image
    /// and window-local input. `presentationFrame` is the public on-screen rectangle; points passed
    /// to `validate` use its global Quartz coordinates. Image scale is `nativeScale` at full
    /// resolution and one pixel per point otherwise.
    struct Surface {
        let pid: pid_t
        let processStart: timeval
        let windowID: CGWindowID
        /// Full live WindowServer bounds used for pixel and window-local input coordinates.
        let frame: CGRect
        /// Public Quartz bounds on the active desktop; may be a Stage Manager presentation thumbnail.
        let presentationFrame: CGRect
        let fullResolution: Bool
        let background: Bool
        let topology: [Display]
        let displayID: CGDirectDisplayID
        let nativeScale: CGFloat
        let foregroundPID: pid_t
        let foregroundProcessStart: timeval
        let captureMethod: String
        /// 0 for an ordinary window, or the floating level of a window the caller named.
        let layer: Int
        /// Attached windows that reach outside this one were not drawn, to keep its coordinates.
        var attachedLeftOut = false
    }

    struct Frame {
        let surface: Surface
        let image: CGImage
    }

    /// Re-express a verified full-resolution capture in an existing screenshot token's image
    /// dimensions. This preserves its coordinate frame and mode while deriving pixels from the
    /// same capture used for a zoom crop.
    static func coordinateFrame(from nativeFrame: Frame, width: Int, height: Int,
                                fullResolution: Bool) throws -> Frame {
        guard nativeFrame.surface.background, nativeFrame.surface.fullResolution,
              width > 0, height > 0,
              width <= 16_384, height <= 16_384,
              width <= 40_000_000 / height else {
            throw ToolFailure("The full-resolution capture could not be safely projected into the existing screenshot coordinate frame.", .unsupported)
        }
        guard let image = (nativeFrame.image.width == width && nativeFrame.image.height == height)
            ? nativeFrame.image
            : ComputerUseZoom.resize(nativeFrame.image, width: width, height: height) else {
            throw ToolFailure("The full-resolution capture could not be safely projected into the existing screenshot coordinate frame.", .unsupported)
        }
        let source = nativeFrame.surface
        let surface = Surface(pid: source.pid, processStart: source.processStart,
                              windowID: source.windowID, frame: source.frame,
                              presentationFrame: source.presentationFrame,
                              fullResolution: fullResolution, background: source.background,
                              topology: source.topology, displayID: source.displayID,
                              nativeScale: source.nativeScale,
                              foregroundPID: source.foregroundPID,
                              foregroundProcessStart: source.foregroundProcessStart,
                              captureMethod: source.captureMethod, layer: source.layer,
                              attachedLeftOut: source.attachedLeftOut)
        return Frame(surface: surface, image: image)
    }

    private struct Window {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
        let layer: Int?
        let alpha: Double?
        let isOnScreen: Bool?
        let sharingState: Int?
        let title: String?
        let isPassThroughOverlay: Bool

        var cover: VisibleWindowCover.Window {
            .init(id: id, ownerPID: pid, frame: frame, alpha: alpha, isPassThroughOverlay: isPassThroughOverlay)
        }

        var isEligible: Bool { isEligible(onLayer: 0) }

        func isEligible(onLayer expected: Int) -> Bool {
            guard id != 0, pid > 0, layer == expected, let alpha, alpha > 0.01,
                  isOnScreen == true, isValid(frame), let sharingState else { return false }
            return sharingState == Int(CGWindowSharingType.readOnly.rawValue)
                || sharingState == Int(CGWindowSharingType.readWrite.rawValue)
        }
    }

    private struct ProcessIdentity: Equatable {
        let pid: pid_t
        let start: timeval

        static func == (lhs: ProcessIdentity, rhs: ProcessIdentity) -> Bool {
            lhs.pid == rhs.pid && lhs.start.tv_sec == rhs.start.tv_sec
                && lhs.start.tv_usec == rhs.start.tv_usec
        }
    }

    private struct NativeWindowGeometryMismatch: Error {
        let description: String
    }

    private struct ScreenCaptureKitWindowMissing: Error {}

    private static let maxImageDimension = 16_384
    private static let maxImagePixels = 40_000_000
    private static let maxCandidateDetails = 20
    private static let foregroundWaitSeconds: TimeInterval = 1.25

    static func capture(app: NSRunningApplication, windowID: CGWindowID?, background: Bool,
                        fullResolution: Bool, allowActivation: Bool,
                        deadline: ComputerUseWaitDeadline? = nil,
                        cancellation: Cancellation? = nil) throws -> Frame {
        try checkCaptureDeadline(deadline, cancellation: cancellation)
        guard CGPreflightScreenCaptureAccess() else {
            throw ToolFailure("Screen Recording permission is required to capture this window. Grant it in System Settings, then retry.", .permissionDenied)
        }
        guard app.processIdentifier > 0, !app.isTerminated,
              let processStart = processStartTime(app.processIdentifier),
              let currentApp = NSRunningApplication(processIdentifier: app.processIdentifier),
              !currentApp.isTerminated,
              let currentStart = processStartTime(app.processIdentifier), sameStart(processStart, currentStart) else {
            throw ToolFailure("The selected app has quit or relaunched; select it again before taking a screenshot.", .staleScreenshot)
        }
        guard !currentApp.isHidden else {
            throw ToolFailure("The selected app is hidden. Unhide it before capturing a window.", .unsupported)
        }

        if !background {
            try ensureForeground(app: currentApp, allowActivation: allowActivation)
        }
        try checkCaptureDeadline(deadline, cancellation: cancellation)

        guard let foregroundBefore = frontmostIdentity() else {
            throw ToolFailure("Could not determine the frontmost app, so the screenshot coordinate baseline is unsafe.", .focusLost)
        }
        if !background, foregroundBefore.pid != currentApp.processIdentifier {
            throw ToolFailure("The selected app is not frontmost. Bring it to the front before a foreground screenshot, or use background:true if its window is publicly shareable.", .focusLost)
        }

        let topologyBefore = try displayTopology()
        let windowsBefore = onScreenWindows()
        try checkCaptureDeadline(deadline, cancellation: cancellation)
        // A floating window is used only when the caller names it and works on the visible desktop.
        let candidates = windowsBefore.filter {
            $0.pid == currentApp.processIdentifier
                && ($0.isEligible || (!background && $0.id == windowID
                                      && $0.isEligible(onLayer: VisibleWindowCover.floatingLayer)))
        }
        let selected = try selectWindow(windowID: windowID, candidates: candidates, app: currentApp)
        if !background,
           !topmostOwnedWindow(windowID: selected.id, pid: selected.pid, windows: windowsBefore) {
            throw ToolFailure("The selected window is not the target app's frontmost visible window. Select the active window before taking a foreground screenshot.", .focusLost)
        }
        guard let presentationDisplay = displayContaining(selected.frame, in: topologyBefore) else {
            throw ToolFailure(backgroundCoordinateSuggestion("The selected window is not contained by one active display, so its native point scale cannot be proven."), .unsupported)
        }
        let captureFrame: CGRect
        if background {
            guard let windowServerFrame = SkyLightWindowCapture.windowServerBounds(
                windowID: selected.id, ownerPID: selected.pid) else {
                throw ToolFailure(backgroundCoordinateSuggestion("WindowServer could not independently prove the live window bounds; the public frame may be a Stage Manager thumbnail."), .unsupported)
            }
            guard let nativeDisplay = displayContaining(windowServerFrame, in: topologyBefore),
                  nativeDisplay.id == presentationDisplay.id else {
                throw ToolFailure(backgroundCoordinateSuggestion("The independently measured live window bounds are offscreen or belong to a different display.",
                                                               shown: selected.frame, full: windowServerFrame), .unsupported)
            }
            captureFrame = windowServerFrame
        } else {
            captureFrame = selected.frame
        }
        let display = presentationDisplay
        guard display.backingScale >= 1, let expected = expectedPixelSize(frame: captureFrame, scale: display.backingScale) else {
            throw ToolFailure(backgroundCoordinateSuggestion("Could not prove a native pixel scale for the selected window.",
                                                               shown: selected.frame, full: captureFrame), .unsupported)
        }

        let image: CGImage
        let method: String
        var attachedLeftOut = false
        if background {
            let rawImage: CGImage
            let selectedMethod: String
            do {
                (rawImage, attachedLeftOut) = try captureScreenCaptureKitWindow(selected, processStart: processStart,
                                                             nativeFrame: captureFrame,
                                                             display: display, expected: expected,
                                                             deadline: deadline,
                                                             cancellation: cancellation)
                selectedMethod = "screen_capture_kit_window"
            } catch is ScreenCaptureKitWindowMissing {
                rawImage = try capturePrivateFallback(
                    selected, processStart: processStart, nativeFrame: captureFrame,
                    display: display, expected: expected,
                    trigger: .missingScreenCaptureKitWindow,
                    screenCaptureKitMatch: .missing,
                    reason: "ScreenCaptureKit exposed no record for the selected window ID.",
                    deadline: deadline, cancellation: cancellation)
                selectedMethod = "skylight_window_fallback"
            } catch let mismatch as NativeWindowGeometryMismatch {
                rawImage = try capturePrivateFallback(
                    selected, processStart: processStart, nativeFrame: captureFrame,
                    display: display, expected: expected,
                    trigger: .nativeGeometryMismatch,
                    screenCaptureKitMatch: .uniqueEligible,
                    reason: mismatch.description,
                    deadline: deadline, cancellation: cancellation)
                selectedMethod = "skylight_window_fallback"
            } catch {
                throw error
            }
            guard rawImage.width == expected.width, rawImage.height == expected.height,
                  let verifiedSize = SkyLightWindowCapture.verifiedNativeWindowOutputSize(
                    presentationFrame: selected.frame, windowServerFrame: captureFrame,
                    rawWidth: rawImage.width, rawHeight: rawImage.height,
                    displayScale: display.backingScale, fullResolution: fullResolution) else {
                throw ToolFailure(backgroundCoordinateSuggestion("The background window image did not match its independently measured native display scale; a reduced Stage Manager image is not safe for coordinates.",
                                                               shown: selected.frame, full: captureFrame), .unsupported)
            }
            if rawImage.width == verifiedSize.width && rawImage.height == verifiedSize.height {
                image = rawImage
            } else if let resized = resize(rawImage, width: verifiedSize.width, height: verifiedSize.height) {
                image = resized
            } else {
                throw ToolFailure("The verified background screenshot could not be resized safely.", .internalError)
            }
            method = selectedMethod
        } else {
            let rawImage: CGImage
            do {
                rawImage = try captureVisibleDesktopCrop(selected.frame, display: display,
                                                         expected: expected,
                                                         deadline: deadline,
                                                         cancellation: cancellation)
            } catch is CancelledError {
                throw CancelledError()
            } catch let failure as ToolFailure where failure.kind == .timeout {
                throw failure
            } catch {
                throw ToolFailure("The visible desktop crop did not match the selected window's native display scale. Bring the window fully onscreen and capture it again.", .unsupported)
            }
            guard rawImage.width == expected.width, rawImage.height == expected.height else {
                throw ToolFailure("The visible desktop crop did not match the selected window's native display scale. Bring the window fully onscreen and capture it again.", .unsupported)
            }
            let outputWidth = fullResolution ? expected.width : pointPixelSize(selected.frame.width)
            let outputHeight = fullResolution ? expected.height : pointPixelSize(selected.frame.height)
            guard outputWidth > 0, outputHeight > 0 else {
                throw ToolFailure("The selected window has no usable screenshot dimensions.", .unsupported)
            }
            if rawImage.width == outputWidth && rawImage.height == outputHeight {
                image = rawImage
            } else if let resized = resize(rawImage, width: outputWidth, height: outputHeight) {
                image = resized
            } else {
                throw ToolFailure("The visible desktop screenshot could not be resized safely.", .internalError)
            }
            method = "screen_capture_kit_visible_desktop"
        }

        try checkCaptureDeadline(deadline, cancellation: cancellation)
        guard let foregroundAfter = frontmostIdentity(), foregroundAfter == foregroundBefore else {
            throw ToolFailure("The frontmost app changed during screenshot capture; discard the image and capture again.", .staleScreenshot)
        }
        guard let processAfter = processStartTime(currentApp.processIdentifier), sameStart(processAfter, processStart),
              let currentWindow = onScreenWindows().first(where: { $0.id == selected.id && $0.pid == selected.pid }),
              currentWindow.isEligible(onLayer: selected.layer ?? 0), currentWindow.frame == selected.frame,
              try displayTopology() == topologyBefore else {
            throw ToolFailure("The app, window, or display topology changed during screenshot capture; discard the image and capture again.", .staleScreenshot)
        }
        if background {
            guard let afterBackingFrame = SkyLightWindowCapture.windowServerBounds(
                windowID: selected.id, ownerPID: selected.pid), afterBackingFrame == captureFrame else {
                throw ToolFailure("The WindowServer backing bounds changed during screenshot capture; discard the image and capture again.", .staleScreenshot)
            }
        }

        let surface = Surface(pid: currentApp.processIdentifier, processStart: processStart,
                              windowID: selected.id, frame: captureFrame,
                              presentationFrame: selected.frame,
                              fullResolution: fullResolution, background: background,
                              topology: topologyBefore, displayID: display.id,
                              nativeScale: display.backingScale,
                              foregroundPID: foregroundBefore.pid,
                              foregroundProcessStart: foregroundBefore.start,
                              captureMethod: method, layer: selected.layer ?? 0,
                              attachedLeftOut: attachedLeftOut)
        try checkCaptureDeadline(deadline, cancellation: cancellation)
        try validate(surface, for: currentApp, points: [], keyboard: false)
        try checkCaptureDeadline(deadline, cancellation: cancellation)
        return Frame(surface: surface, image: image)
    }

    /// Opt-in only. The feature is armed after a complete screenshot has already passed the normal
    /// process, window, sharing, and native-size checks. This never moves or activates the target.
    static func armOcclusionKeepAlive(for frame: Frame, owner: UUID) -> WindowOcclusionKeepAliveOutcome {
        let surface = frame.surface
        guard surface.background else {
            return .refused("keep_alive_when_occluded requires a background window screenshot.")
        }
        guard CGPreflightScreenCaptureAccess(),
              let app = NSRunningApplication(processIdentifier: surface.pid),
              !app.isTerminated, !app.isHidden,
              let processStart = processStartTime(surface.pid), sameStart(processStart, surface.processStart) else {
            return .refused("Screen Recording permission or the exact visible app process could not be revalidated.")
        }

        let windows = onScreenWindows()
        guard let targetIndex = windows.firstIndex(where: { $0.id == surface.windowID && $0.pid == surface.pid }) else {
            return .refused("The selected window is no longer present in the current on-screen window list.")
        }
        let target = windows[targetIndex]
        guard target.isEligible, target.frame == surface.presentationFrame,
              let quartz = SkyLightWindowCapture.publicQuartzWindow(windowID: surface.windowID,
                                                                     ownerPID: surface.pid),
              quartz.isShareable(onLayer: surface.layer), quartz.isOnScreen == true,
              quartz.frame == surface.presentationFrame,
              SkyLightWindowCapture.windowServerBounds(windowID: surface.windowID,
                                                       ownerPID: surface.pid) == surface.frame,
              let currentStart = processStartTime(surface.pid), sameStart(currentStart, surface.processStart) else {
            return .refused("The selected process, public sharing metadata, or native window geometry changed before registration.")
        }

        let identity = OcclusionWindowIdentity(pid: surface.pid, processStart: surface.processStart,
                                               windowID: surface.windowID)
        if WindowOcclusionKeepAlive.shared.isRegistered(owner: owner, target: identity) {
            return .alreadyEnabled
        }
        guard surface.presentationFrame.width == surface.frame.width,
              surface.presentationFrame.height == surface.frame.height else {
            return WindowOcclusionKeepAlive.shared.register(owner: owner, target: identity,
                                                            initialVisibilityProven: false)
        }

        let coveringBounds: [CGRect?] = windows.prefix(targetIndex).compactMap { window in
            guard (window.alpha ?? 1) > 0.01, !window.isPassThroughOverlay else { return nil }
            return isValid(window.frame) ? window.frame : nil
        }
        // An earlier window with unknown geometry must not be silently omitted from the proof.
        let unknownCover = windows.prefix(targetIndex).contains { window in
            (window.alpha ?? 1) > 0.01 && !isValid(window.frame)
        }
        // A notification drawn by the pass-through overlay can still hide the target, so one visible part
        // must be confirmed by the window server.
        let uncovered = WindowOcclusionVisibility.uncoveredAreas(target: target.frame, coveringBounds: coveringBounds)
        let covers = windows.map(\.cover)
        guard !unknownCover, uncovered.prefix(64).flatMap(VisibleWindowCover.samplePoints).contains(where: { point in
            VisibleWindowCover.isUncovered(at: point, windows: covers,
                                           windowID: surface.windowID, ownerPID: surface.pid,
                                           hitTest: WindowServerHitTest.window(at:))
        }) else {
            return .refused("The target was already occluded, or its visible area could not be proven before registration.")
        }

        return WindowOcclusionKeepAlive.shared.register(owner: owner, target: identity,
                                                        initialVisibilityProven: true)
    }

    /// Read-only revalidation immediately before input. No Accessibility element, focus, or hit-test is read.
    static func validate(_ surface: Surface, for app: NSRunningApplication,
                         points: [CGPoint], keyboard: Bool) throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw ToolFailure("Screen Recording permission was lost; no input should be sent from this screenshot.", .permissionDenied)
        }
        guard app.processIdentifier == surface.pid, !app.isTerminated, !app.isHidden,
              let current = NSRunningApplication(processIdentifier: surface.pid),
              !current.isTerminated, !current.isHidden,
              let processStart = processStartTime(surface.pid), sameStart(processStart, surface.processStart) else {
            throw ToolFailure("The app changed or became hidden since the screenshot; capture it again before input.", .staleScreenshot)
        }
        guard try displayTopology() == surface.topology,
              let display = surface.topology.first(where: { $0.id == surface.displayID }),
              display.backingScale == surface.nativeScale,
              displayContaining(surface.frame, in: surface.topology)?.id == surface.displayID,
              displayContaining(surface.presentationFrame, in: surface.topology)?.id == surface.displayID else {
            throw ToolFailure("The display identity, native scale, or topology changed since the screenshot; no input was sent.", .staleScreenshot)
        }
        guard let window = onScreenWindows().first(where: { $0.id == surface.windowID && $0.pid == surface.pid }),
              window.isEligible(onLayer: surface.layer), window.frame == surface.presentationFrame,
              let quartz = SkyLightWindowCapture.publicQuartzWindow(windowID: surface.windowID,
                                                                    ownerPID: surface.pid),
              quartz.isShareable(onLayer: surface.layer), quartz.isOnScreen == true,
              quartz.frame == surface.presentationFrame else {
            throw ToolFailure("The selected window is no longer the same live, publicly shareable on-screen window; no input was sent.", .staleScreenshot)
        }
        // Keys would go to the key window behind a floating one.
        guard surface.layer == 0 || (!surface.background && !keyboard) else {
            throw ToolFailure("A floating window accepts only foreground pointer input; no input was sent.", .unsupported)
        }
        if surface.background {
            guard let backingFrame = SkyLightWindowCapture.windowServerBounds(
                windowID: surface.windowID, ownerPID: surface.pid), backingFrame == surface.frame else {
                throw ToolFailure("The independently measured WindowServer bounds changed since the screenshot; no input was sent.", .staleScreenshot)
            }
        }
        guard let foreground = frontmostIdentity(), foreground.pid == surface.foregroundPID,
              sameStart(foreground.start, surface.foregroundProcessStart) else {
            throw ToolFailure("The frontmost app changed since the screenshot; capture the screen again before input.", .focusLost)
        }
        if !surface.background, foreground.pid != surface.pid {
            throw ToolFailure("The selected app is no longer frontmost; no input was sent.", .focusLost)
        }
        let currentWindows = onScreenWindows()
        if keyboard && !topmostOwnedWindow(windowID: surface.windowID, pid: surface.pid,
                                           windows: currentWindows) {
            throw ToolFailure("The selected window is no longer the frontmost visible window owned by the target app. A sheet, panel, or another app window may be receiving keyboard input; no input was sent.", .focusLost)
        }

        guard points.count <= 512 else {
            throw ToolFailure("Too many coordinate samples were supplied to prove window ownership; no input was sent.", .invalidArgs)
        }
        var samples = try ownershipSamples(points, inside: surface.presentationFrame, windows: currentWindows)
        if !surface.background, currentWindows.contains(where: \.isPassThroughOverlay) {
            guard let filled = VisibleWindowCover.filledPath(samples) else {
                throw ToolFailure("The drag path is too long to prove visible window ownership; no input was sent.", .invalidArgs)
            }
            samples = filled
        }
        for point in samples {
            if surface.background {
                guard topmostOwnedWindow(at: point, pid: surface.pid, windows: currentWindows)
                        == surface.windowID else {
                    throw ToolFailure("A click or drag point is covered by another visible window owned by the target app. Refresh the window selection before sending background input.", .staleScreenshot)
                }
            } else {
                guard topmostWindow(at: point, windows: currentWindows,
                                    windowID: surface.windowID, pid: surface.pid) else {
                    throw ToolFailure("A click or drag coordinate is covered by another visible window, so ownership cannot be proven. Capture with mac_computer_use screenshot using background:false after exposing the target point; that mode uses the visible desktop crop.", .staleScreenshot)
                }
            }
        }
    }

    /// Read-only post-click check. Once a click has been posted, a context change makes its result
    /// uncertain, so callers must not issue another action from the old screenshot.
    static func validateClickContext(_ surface: Surface, for app: NSRunningApplication,
                                     point: CGPoint) throws {
        func unknown(_ reason: String) -> ToolFailure {
            ToolFailure("The click was posted, but \(reason) The result is unknown; take a new screenshot before any further action.", .outcomeUnknown, delivered: true)
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw unknown("Screen Recording permission was lost.")
        }
        guard point.x.isFinite, point.y.isFinite, surface.presentationFrame.contains(point),
              app.processIdentifier == surface.pid, !app.isTerminated, !app.isHidden,
              let currentApp = NSRunningApplication(processIdentifier: surface.pid),
              !currentApp.isTerminated, !currentApp.isHidden,
              let start = processStartTime(surface.pid), sameStart(start, surface.processStart) else {
            throw unknown("The selected app or click window changed.")
        }
        guard let foreground = frontmostIdentity(), foreground.pid == surface.foregroundPID,
              sameStart(foreground.start, surface.foregroundProcessStart) else {
            throw unknown("The frontmost app changed.")
        }
        guard (try? displayTopology()) == surface.topology else {
            throw unknown("The display topology changed.")
        }
        let windows = onScreenWindows()
        guard let current = windows.first(where: { $0.id == surface.windowID && $0.pid == surface.pid }),
              current.isEligible(onLayer: surface.layer), current.frame == surface.presentationFrame else {
            throw unknown("The selected window moved, disappeared, or stopped being publicly shareable.")
        }
        if surface.background {
            guard let backingFrame = SkyLightWindowCapture.windowServerBounds(
                windowID: surface.windowID, ownerPID: surface.pid), backingFrame == surface.frame else {
                throw unknown("The WindowServer backing bounds changed.")
            }
        }
        let stillOwnsClick = surface.background
            ? topmostOwnedWindow(at: point, pid: surface.pid, windows: windows) == surface.windowID
            : topmostWindow(at: point, windows: windows, windowID: surface.windowID, pid: surface.pid)
        guard stillOwnsClick else {
            throw unknown("The clicked point is now owned by another visible window.")
        }
    }

    private static func ensureForeground(app: NSRunningApplication, allowActivation: Bool) throws {
        guard let foreground = frontmostIdentity() else {
            throw ToolFailure("Could not determine the frontmost app, so a foreground screenshot is unsafe.", .focusLost)
        }
        if foreground.pid == app.processIdentifier { return }
        guard allowActivation else {
            throw ToolFailure("The selected app is not frontmost. Bring it to the front before a foreground screenshot, or use background:true for a publicly shareable window.", .focusLost)
        }
        guard app.activate(options: [.activateIgnoringOtherApps]) else {
            throw ToolFailure("macOS did not activate the selected app; no foreground screenshot was captured.", .focusLost)
        }
        let deadline = Date().addingTimeInterval(foregroundWaitSeconds)
        while Date() < deadline {
            if let current = frontmostIdentity(), current.pid == app.processIdentifier {
                return
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw ToolFailure("The selected app did not become the real frontmost app after activation; no screenshot was captured.", .focusLost)
    }

    private static func selectWindow(windowID: CGWindowID?, candidates: [Window],
                                     app: NSRunningApplication) throws -> Window {
        if let windowID {
            guard let selected = candidates.first(where: { $0.id == windowID }) else {
                throw ToolFailure(backgroundCoordinateSuggestion("Window \(windowID) is not a live, publicly shareable on-screen window owned by \(app.localizedName ?? "the selected app")."), .staleScreenshot)
            }
            return selected
        }
        guard candidates.count != 0 else {
            throw ToolFailure(backgroundCoordinateSuggestion("No eligible on-screen window was found for \(app.localizedName ?? "the selected app")."), .unsupported)
        }
        guard candidates.count == 1 else {
            let listed = Array(candidates.prefix(maxCandidateDetails))
            let detailList: [[String: Any]] = listed.map { window in
                ["window_id": Int(window.id),
                 "bounds": ["x": window.frame.origin.x, "y": window.frame.origin.y,
                            "width": window.frame.width, "height": window.frame.height],
                 "title": String((window.title ?? "").prefix(256))]
            }
            var failure = ToolFailure("The app has multiple eligible windows. Choose one window_id from the finite candidate list and take the screenshot again.", .appAmbiguous)
            failure.details["candidates"] = detailList
            failure.details["candidates_truncated"] = candidates.count > listed.count
            throw failure
        }
        return candidates[0]
    }

    /// Uses ScreenCaptureKit's desktop-independent window filter so an occluded window can be read
    /// without capturing the rest of the desktop. Every public identity and scale check is repeated
    /// here because SCShareableContent is a separate snapshot from the Quartz candidate list.
    private static func captureScreenCaptureKitWindow(_ selected: Window, processStart: timeval,
                                                      nativeFrame: CGRect,
                                                      display: Display,
                                                      expected: (width: Int, height: Int),
                                                      deadline: ComputerUseWaitDeadline?,
                                                      cancellation: Cancellation?) throws -> (image: CGImage, attachedLeftOut: Bool) {
        let windowID = selected.id
        let ownerPID = selected.pid
        let targetStart = processStart
        let targetFrame = nativeFrame
        let nativeScale = display.backingScale
        do {
            return try awaitScreenCapture(deadline: deadline,
                                          cancellation: cancellation) { () async throws -> (image: CGImage, attachedLeftOut: Bool) in
                guard let app = NSRunningApplication(processIdentifier: ownerPID),
                      !app.isTerminated, !app.isHidden,
                      !OperationPromptWindowPolicy.excludesCaptureWindow(bundleIdentifier: app.bundleIdentifier),
                      let currentStart = processStartTime(ownerPID), sameStart(currentStart, targetStart) else {
                    throw ToolFailure("The target app is unavailable for a safe ScreenCaptureKit capture; no image was returned.", .staleScreenshot)
                }
                let content = try await SCShareableContent.excludingDesktopWindows(true,
                                                                                   onScreenWindowsOnly: false)
                let idMatches = content.windows.filter { $0.windowID == windowID }
                let candidates = idMatches.map {
                    SkyLightWindowCapture.ScreenCaptureKitWindowCandidate(
                        windowID: $0.windowID,
                        ownerPID: $0.owningApplication?.processID,
                        layer: $0.windowLayer,
                        isOnScreen: $0.isOnScreen,
                        isActive: $0.isActive)
                }
                let match = SkyLightWindowCapture.screenCaptureKitWindowMatch(
                    windowID: windowID, ownerPID: ownerPID, candidates: candidates)
                switch match {
                case .missing:
                    throw ScreenCaptureKitWindowMissing()
                case .uniqueEligible:
                    break
                case .wrongOwner, .ineligible, .ambiguous:
                    throw ToolFailure("ScreenCaptureKit exposed an ambiguous or ineligible record for the selected window identity; no private fallback was attempted.", .unsupported)
                }
                guard let window = idMatches.first else {
                    throw ToolFailure("ScreenCaptureKit did not expose the selected window after identity matching; no private fallback was attempted.", .unsupported)
                }
                guard framesMatch(window.frame, targetFrame) else {
                    throw NativeWindowGeometryMismatch(description: "ScreenCaptureKit exposed this shareable window with reduced or mismatched bounds.")
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let contentRect = filter.contentRect
                let pointPixelScale = CGFloat(filter.pointPixelScale)
                guard isValid(contentRect), framesMatch(contentRect, targetFrame),
                      pointPixelScale.isFinite, abs(pointPixelScale - nativeScale) <= 0.01 else {
                    throw NativeWindowGeometryMismatch(description: "ScreenCaptureKit could not prove the full window bounds and native display scale; a reduced Stage Manager thumbnail is not safe for coordinates.")
                }
                let (image, attachedLeftOut) = try await SkyLightWindowCapture.captureKeepingCoordinates(
                    windowID: windowID, ownerPID: ownerPID, filter: filter) { includeAttached in
                    let configuration = SCStreamConfiguration()
                    configuration.width = expected.width
                    configuration.height = expected.height
                    configuration.showsCursor = false
                    configuration.captureResolution = .best
                    configuration.ignoreShadowsSingleWindow = true
                    configuration.ignoreGlobalClipSingleWindow = true
                    if #available(macOS 14.2, *) {
                        configuration.includeChildWindows = includeAttached
                    } else if !includeAttached {
                        throw NativeWindowGeometryMismatch(description: "Another window of the app reaches outside this window, and this macOS version cannot capture the window alone.")
                    }
                    return try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                      configuration: configuration)
                }
                guard image.width == expected.width, image.height == expected.height else {
                    throw NativeWindowGeometryMismatch(description: "ScreenCaptureKit returned reduced or mismatched native pixels.")
                }
                return (image, attachedLeftOut)
            }
        } catch let mismatch as NativeWindowGeometryMismatch {
            throw mismatch
        } catch is ScreenCaptureKitWindowMissing {
            throw ScreenCaptureKitWindowMissing()
        } catch is CancelledError {
            throw CancelledError()
        } catch let failure as ToolFailure {
            throw failure
        } catch {
            throw ToolFailure("ScreenCaptureKit could not capture the publicly listed window: \(error.localizedDescription). No private fallback was attempted.", .setup)
        }
    }

    private static func capturePrivateFallback(
        _ selected: Window,
        processStart: timeval,
        nativeFrame: CGRect,
        display: Display,
        expected: (width: Int, height: Int),
        trigger: SkyLightWindowCapture.PrivateCaptureFallbackTrigger,
        screenCaptureKitMatch: SkyLightWindowCapture.ScreenCaptureKitWindowMatch,
        reason: String,
        deadline: ComputerUseWaitDeadline?,
        cancellation: Cancellation?
    ) throws -> CGImage {
        guard deadline == nil else {
            throw ToolFailure("\(reason) This bounded wait requires ScreenCaptureKit; the private capture fallback cannot honor its deadline.", .unsupported)
        }
        try checkCaptureDeadline(nil, cancellation: cancellation)
        guard CGPreflightScreenCaptureAccess(),
              let app = NSRunningApplication(processIdentifier: selected.pid),
              !app.isTerminated, !app.isHidden,
              let currentStart = processStartTime(selected.pid), sameStart(currentStart, processStart),
              let sharingState = selected.sharingState,
              let quartz = SkyLightWindowCapture.publicQuartzWindow(windowID: selected.id,
                                                                    ownerPID: selected.pid),
              let currentBackingFrame = SkyLightWindowCapture.windowServerBounds(
                windowID: selected.id, ownerPID: selected.pid) else {
            throw ToolFailure(backgroundCoordinateSuggestion("\(reason) The guarded SkyLight fallback could not revalidate the live process and public window metadata.",
                                                               shown: selected.frame, full: nativeFrame), .unsupported)
        }

        let expectedPixels = SkyLightWindowCapture.PixelSize(width: expected.width, height: expected.height)
        let evidence = SkyLightWindowCapture.MissingMatchFallbackEvidence(
            trigger: trigger,
            match: screenCaptureKitMatch,
            screenRecordingAuthorized: CGPreflightScreenCaptureAccess(),
            processIsLiveAndVisible: !app.isTerminated && !app.isHidden,
            expectedProcessStart: processStart,
            currentProcessStart: currentStart,
            targetWindowID: selected.id,
            targetPID: selected.pid,
            selectedPresentationFrame: selected.frame,
            selectedSharingState: sharingState,
            quartzWindow: quartz,
            expectedWindowServerFrame: nativeFrame,
            currentWindowServerFrame: currentBackingFrame,
            displayScale: display.backingScale,
            expectedPixelSize: expectedPixels)
        guard SkyLightWindowCapture.permitsPrivateCaptureFallback(evidence) else {
            throw ToolFailure(backgroundCoordinateSuggestion("\(reason) The independent process, sharing, on-screen, geometry, or native-size checks did not authorize a SkyLight fallback.",
                                                               shown: selected.frame, full: nativeFrame), .unsupported)
        }

        var cancellationError: Error?
        let fallback = SkyLightWindowCapture.capture(
            windowID: selected.id,
            ownerPID: selected.pid,
            requirements: SkyLightWindowCapture.PrivateCaptureRequirements(
                presentationFrame: selected.frame,
                sharingState: sharingState,
                windowServerFrame: nativeFrame),
            beforePrivateCapture: {
                do {
                    try checkCaptureDeadline(deadline, cancellation: cancellation)
                } catch {
                    cancellationError = error
                    return false
                }
                guard CGPreflightScreenCaptureAccess(),
                      let currentApp = NSRunningApplication(processIdentifier: selected.pid),
                      !currentApp.isTerminated, !currentApp.isHidden,
                      let finalStart = processStartTime(selected.pid), sameStart(finalStart, processStart) else {
                    return false
                }
                return true
            })
        if let cancellationError { throw cancellationError }
        guard let fallback,
              SkyLightWindowCapture.fallbackImageMatchesExpectedSize(
                width: fallback.width, height: fallback.height, evidence: evidence) else {
            throw ToolFailure(backgroundCoordinateSuggestion("\(reason) The guarded SkyLight fallback could not verify a matching native-size image.",
                                                               shown: selected.frame, full: nativeFrame), .unsupported)
        }
        return fallback
    }

    /// Captures the actual visible display with ScreenCaptureKit, then returns only the selected
    /// window's crop. The background route never calls this helper.
    private static func captureVisibleDesktopCrop(_ frame: CGRect, display: Display,
                                                  expected: (width: Int, height: Int),
                                                  deadline: ComputerUseWaitDeadline?,
                                                  cancellation: Cancellation?) throws -> CGImage {
        let displayID = display.id
        let width = display.pixelWidth
        let height = display.pixelHeight
        guard width > 0, height > 0, width <= maxImageDimension, height <= maxImageDimension,
              width <= maxImagePixels / height else {
            throw ToolFailure("The selected display is too large to capture as a safe visible-desktop image.", .unsupported)
        }
        let displayImage = try awaitScreenCapture(deadline: deadline,
                                                  cancellation: cancellation) { () async throws -> CGImage in
            let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                               onScreenWindowsOnly: true)
            let matches = content.displays.filter { $0.displayID == displayID }
            guard matches.count == 1, let scDisplay = matches.first else {
                throw ToolFailure("ScreenCaptureKit no longer exposes the selected display.", .staleScreenshot)
            }
            let promptWindows = OperationPromptWindowPolicy.excludedWindows(from: content.windows) {
                $0.owningApplication?.bundleIdentifier
            }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: promptWindows)
            let configuration = SCStreamConfiguration()
            configuration.width = width
            configuration.height = height
            configuration.showsCursor = false
            configuration.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                  configuration: configuration)
            guard image.width == width, image.height == height else {
                throw ToolFailure("ScreenCaptureKit returned a display image with dimensions that do not match the active display.", .unsupported)
            }
            return image
        }
        guard displayImage.width == display.pixelWidth, displayImage.height == display.pixelHeight,
              display.bounds.contains(frame) else {
            throw ToolFailure("The selected window is outside the captured display or the display geometry changed.", .staleScreenshot)
        }

        let originX = (frame.minX - display.bounds.minX) * display.backingScale
        let originY = (frame.minY - display.bounds.minY) * display.backingScale
        let maxX = (frame.maxX - display.bounds.minX) * display.backingScale
        let maxY = (frame.maxY - display.bounds.minY) * display.backingScale
        guard [originX, originY, maxX, maxY].allSatisfy(\.isFinite) else {
            throw ToolFailure("The visible desktop crop has invalid display coordinates.", .unsupported)
        }
        let left = Int(originX.rounded())
        let top = Int(originY.rounded())
        let right = Int(maxX.rounded())
        let bottom = Int(maxY.rounded())
        guard abs(originX - CGFloat(left)) <= 0.01, abs(originY - CGFloat(top)) <= 0.01,
              abs(maxX - CGFloat(right)) <= 0.01, abs(maxY - CGFloat(bottom)) <= 0.01,
              right - left == expected.width, bottom - top == expected.height,
              left >= 0, top >= 0, right <= displayImage.width, bottom <= displayImage.height,
              let crop = displayImage.cropping(to: CGRect(x: left, y: top,
                                                         width: expected.width, height: expected.height)) else {
            throw ToolFailure("The selected window does not map to exact native display pixels; no screenshot or coordinate baseline was kept.", .unsupported)
        }
        return crop
    }

    private static func awaitScreenCapture<T>(deadline: ComputerUseWaitDeadline?,
                                              cancellation: Cancellation?,
                                              work: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = ScreenCaptureResultBox<T>()
        let task = Task.detached {
            do { box.result = .success(try await work()) }
            catch { box.result = .failure(error) }
            done.signal()
        }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let ordinaryLimit = startedAt &+ 10_000_000_000
        let captureDeadline = ComputerUseWaitDeadline(
            uptimeNanoseconds: min(deadline?.uptimeNanoseconds ?? ordinaryLimit, ordinaryLimit))
        while true {
            do { try cancellation?.check() }
            catch {
                task.cancel()
                // A bounded region-capture worker owns a cross-process gate until every nested
                // ScreenCaptureKit task has actually stopped, even if cancellation was requested.
                if deadline != nil { done.wait() }
                throw error
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard let remaining = captureDeadline.remainingNanoseconds(at: now) else {
                task.cancel()
                // Keep the caller's read-only capture gate held until this nested task exits, so
                // repeated timeouts cannot accumulate uncancellable ScreenCaptureKit work.
                if deadline != nil { done.wait() }
                throw ToolFailure("ScreenCaptureKit did not finish before the bounded capture deadline.", .timeout)
            }
            let interval = min(UInt64(25_000_000), remaining)
            if done.wait(timeout: .now() + .nanoseconds(Int(interval))) == .success { break }
        }
        try cancellation?.check()
        guard let result = box.result else {
            throw ToolFailure("ScreenCaptureKit finished without a capture result.", .internalError)
        }
        return try result.get()
    }

    private static func checkCaptureDeadline(_ deadline: ComputerUseWaitDeadline?,
                                             cancellation: Cancellation?) throws {
        try cancellation?.check()
        try deadline?.check(message: "The bounded screenshot capture deadline expired.")
    }

    private static func onScreenWindows() -> [Window] {
        guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var seen = Set<CGWindowID>()
        let displays = activeDisplayBounds()
        return rows.compactMap { row -> Window? in
            let rawFrame = row[kCGWindowBounds as String] as? [String: Any]
            let parsedFrame = rawFrame.flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let frame = parsedFrame.flatMap { isValid($0) ? $0 : nil } ?? .null
            let rawID = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            guard rawID == 0 || seen.insert(rawID).inserted else { return nil }
            let rawPID = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
            let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue
            let rawAlpha = (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue
            let alpha = rawAlpha?.isFinite == true ? rawAlpha : nil
            let isOnScreen = (row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue
            let sharing = (row[kCGWindowSharingState as String] as? NSNumber)?.intValue
            return Window(id: rawID, pid: rawPID, frame: frame,
                          layer: layer, alpha: alpha, isOnScreen: isOnScreen,
                          sharingState: sharing,
                          title: row[kCGWindowName as String] as? String,
                          isPassThroughOverlay: VisibleWindowCover.isPassThroughOverlay(
                            layer: layer, frame: frame, displays: displays, ownerBundlePath: {
                                NSRunningApplication(processIdentifier: rawPID)?.bundleURL?.path
                            }))
        }
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    private static func displayTopology() throws -> [Display] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            throw ToolFailure("Could not read the active display topology.", .setup)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, count > 0 else {
            throw ToolFailure("Could not read the active display topology.", .setup)
        }
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        let screens = NSScreen.screens
        var displays: [Display] = []
        for id in ids.prefix(Int(count)) where CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay {
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let modeScale = mode.flatMap {
                provenScale(id: id, bounds: bounds, modeWidth: $0.pixelWidth, modeHeight: $0.pixelHeight,
                            rotation: CGDisplayRotation(id), screens: screens, screenNumberKey: screenNumberKey)
            }
            guard isValid(bounds),
                  let scale = modeScale ?? DisplayNativeScale.scale(for: id, bounds: bounds) else {
                throw ToolFailure("Could not prove the native pixel scale for every active display.", .unsupported)
            }
            guard let pixelWidth = boundedCeiling(bounds.width * scale),
                  let pixelHeight = boundedCeiling(bounds.height * scale) else {
                throw ToolFailure("An active display has invalid native pixel dimensions.", .unsupported)
            }
            displays.append(Display(id: id, bounds: bounds, pixelWidth: pixelWidth,
                                    pixelHeight: pixelHeight, backingScale: scale,
                                    modePixelWidth: mode?.pixelWidth ?? 0,
                                    modePixelHeight: mode?.pixelHeight ?? 0,
                                    rotation: CGDisplayRotation(id)))
        }
        guard !displays.isEmpty else {
            throw ToolFailure("No unmirrored active display is available for screenshot coordinates.", .setup)
        }
        return displays.sorted { left, right in
            if (left.id == CGMainDisplayID()) != (right.id == CGMainDisplayID()) {
                return left.id == CGMainDisplayID()
            }
            return (left.bounds.minX, left.bounds.minY) < (right.bounds.minX, right.bounds.minY)
        }
    }

    private static func provenScale(id: CGDirectDisplayID, bounds: CGRect,
                                    modeWidth: Int, modeHeight: Int, rotation: Double,
                                    screens: [NSScreen], screenNumberKey: NSDeviceDescriptionKey) -> CGFloat? {
        guard modeWidth > 0, modeHeight > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let normalizedRotation = abs(rotation).truncatingRemainder(dividingBy: 180)
        let swapsAxes = abs(normalizedRotation - 90) <= 0.01
        let width = CGFloat(swapsAxes ? modeHeight : modeWidth) / bounds.width
        let height = CGFloat(swapsAxes ? modeWidth : modeHeight) / bounds.height
        guard width.isFinite, height.isFinite, width >= 1, height >= 1,
              abs(width - height) <= 0.01 else { return nil }
        let screenScale = screens.first {
            ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == id
        }?.backingScaleFactor
        if let screenScale {
            guard screenScale.isFinite, screenScale >= 1, abs(screenScale - width) <= 0.01 else { return nil }
            return screenScale
        }
        return width
    }

    private static func displayContaining(_ frame: CGRect, in topology: [Display]) -> Display? {
        let matches = topology.filter { $0.bounds.contains(frame) }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func frontmostIdentity() -> ProcessIdentity? {
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated,
              let start = processStartTime(app.processIdentifier) else { return nil }
        return ProcessIdentity(pid: app.processIdentifier, start: start)
    }

    private static func topmostWindow(at point: CGPoint, windows: [Window],
                                      windowID: CGWindowID, pid: pid_t) -> Bool {
        VisibleWindowCover.isUncovered(at: point, windows: windows.map(\.cover), windowID: windowID,
                                       ownerPID: pid, hitTest: WindowServerHitTest.window(at:))
    }

    private static func topmostOwnedWindow(windowID: CGWindowID, pid: pid_t,
                                           windows: [Window]) -> Bool {
        guard let first = windows.first(where: {
            $0.pid == pid && ($0.alpha ?? 1) > 0.01 && ($0.isOnScreen ?? true)
        }) else { return false }
        return first.id == windowID
    }

    private static func topmostOwnedWindow(at point: CGPoint, pid: pid_t,
                                           windows: [Window]) -> CGWindowID? {
        windows.first(where: {
            $0.pid == pid && ($0.alpha ?? 1) > 0.01 && ($0.isOnScreen ?? true)
                && (!isValid($0.frame) || $0.frame.contains(point))
        })?.id
    }

    private static func ownershipSamples(_ points: [CGPoint], inside frame: CGRect,
                                         windows: [Window]) throws -> [CGPoint] {
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && frame.contains($0) }) else {
            throw ToolFailure("A coordinate falls outside the selected window or is not finite; no input was sent.", .invalidArgs)
        }
        guard points.count > 1 else { return points }
        var samples: [CGPoint] = [points[0]]
        for (start, end) in zip(points, points.dropFirst()) {
            let dx = end.x - start.x
            let dy = end.y - start.y
            var crossings: [CGFloat] = [0, 1]
            for window in windows where isValid(window.frame) {
                if abs(dx) > 0.000_001 {
                    crossings.append((window.frame.minX - start.x) / dx)
                    crossings.append((window.frame.maxX - start.x) / dx)
                }
                if abs(dy) > 0.000_001 {
                    crossings.append((window.frame.minY - start.y) / dy)
                    crossings.append((window.frame.maxY - start.y) / dy)
                }
            }
            crossings = crossings.filter { $0.isFinite && $0 >= 0 && $0 <= 1 }.sorted()
            var unique: [CGFloat] = []
            for crossing in crossings {
                if let last = unique.last, abs(last - crossing) <= 0.000_001 { continue }
                unique.append(crossing)
            }
            guard unique.count <= 4096 else {
                throw ToolFailure("The drag path is too long to prove visible window ownership; no input was sent.", .invalidArgs)
            }
            var segmentSamples: [CGFloat] = []
            for index in unique.indices {
                segmentSamples.append(unique[index])
                if index + 1 < unique.count {
                    segmentSamples.append((unique[index] + unique[index + 1]) / 2)
                }
            }
            guard samples.count + segmentSamples.count <= 4096 else {
                throw ToolFailure("The drag path is too long to prove visible window ownership; no input was sent.", .invalidArgs)
            }
            for progress in segmentSamples.dropFirst() {
                let point = CGPoint(x: start.x + dx * progress, y: start.y + dy * progress)
                guard frame.contains(point) else {
                    throw ToolFailure("A drag path leaves the selected window; no input was sent.", .invalidArgs)
                }
                samples.append(point)
            }
        }
        return samples
    }

    private static func expectedPixelSize(frame: CGRect, scale: CGFloat) -> (width: Int, height: Int)? {
        guard isValid(frame), scale.isFinite, scale >= 1,
              let width = boundedCeiling(frame.width * scale),
              let height = boundedCeiling(frame.height * scale),
              width <= maxImageDimension, height <= maxImageDimension,
              width <= maxImagePixels / height else { return nil }
        return (width, height)
    }

    private static func pointPixelSize(_ value: CGFloat) -> Int {
        guard value.isFinite, value > 0, value <= CGFloat(maxImageDimension) else { return 0 }
        return Int(ceil(value))
    }

    private static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, width <= maxImageDimension, height <= maxImageDimension,
              width <= maxImagePixels / height,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func isValid(_ frame: CGRect) -> Bool {
        !frame.isNull && !frame.isInfinite
            && [frame.minX, frame.minY, frame.width, frame.height, frame.maxX, frame.maxY].allSatisfy(\.isFinite)
            && frame.width > 0 && frame.height > 0
    }

    private static func framesMatch(_ first: CGRect, _ second: CGRect) -> Bool {
        isValid(first) && isValid(second)
            && abs(first.minX - second.minX) <= 0.01
            && abs(first.minY - second.minY) <= 0.01
            && abs(first.width - second.width) <= 0.01
            && abs(first.height - second.height) <= 0.01
    }

    private static func boundedCeiling(_ value: CGFloat) -> Int? {
        guard value.isFinite, value > 0, value <= CGFloat(maxImageDimension) else { return nil }
        return Int(ceil(value))
    }

    private static func sameStart(_ lhs: timeval, _ rhs: timeval) -> Bool {
        lhs.tv_sec == rhs.tv_sec && lhs.tv_usec == rhs.tv_usec
    }

    /// `shown` and `full` are the window's size on screen and its real size, when both are known.
    private static func backgroundCoordinateSuggestion(_ reason: String, shown: CGRect? = nil,
                                                       full: CGRect? = nil) -> String {
        if let shown, let full, SkyLightWindowCapture.isShownAsThumbnail(shown: shown, full: full) {
            return "\(reason) \(SkyLightWindowCapture.thumbnailGuidance)"
        }
        return "\(reason) Capture again with mac_computer_use screenshot using background:false; that mode crops actual visible desktop pixels and works only when the selected window is frontmost and visible."
    }
}

private final class ScreenCaptureResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}
