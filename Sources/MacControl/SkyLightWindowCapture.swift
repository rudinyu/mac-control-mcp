import ApplicationServices
import AppKit
import CoreGraphics
import Darwin
import Foundation

/// A narrowly scoped, runtime-only bridge for capturing one already-authorized window backing store.
///
/// The private ABI and `0x800` capture option were informed by open-computer-use's MIT-licensed
/// `SkyLightSPI.swift`, pinned at 717c75f. This implementation is re-authored for MacControl and
/// deliberately exposes only one-window capture after the caller checks public sharing metadata.
enum SkyLightWindowCapture {
    struct QuartzWindow: Equatable {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let frame: CGRect
        let layer: Int
        let alpha: Double
        let isOnScreen: Bool?
        let sharingState: Int

        var isPubliclyShareable: Bool {
            sharingState == Int(CGWindowSharingType.readOnly.rawValue)
                || sharingState == Int(CGWindowSharingType.readWrite.rawValue)
        }

        var isEligibleForPrivateCapture: Bool {
            // Off-screen can mean another Space/Stage Manager, so visibility alone is not a denial signal.
            // The caller separately requires a live, non-hidden app and a non-minimized AX window.
            layer == 0 && alpha > 0.01 && isPubliclyShareable
        }
    }

    struct PixelSize: Equatable {
        let width: Int
        let height: Int
    }

    private typealias MainConnectionFunction = @convention(c) () -> UInt32
    private typealias HardwareCaptureWindowListFunction = @convention(c)
        (UInt32, UnsafePointer<CGWindowID>, Int32, UInt32) -> Unmanaged<CFArray>?
    private typealias GetWindowBoundsFunction = @convention(c)
        (UInt32, CGWindowID, UnsafeMutablePointer<CGRect>) -> Int32
    private typealias AXElementGetWindowFunction = @convention(c)
        (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let applicationServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
    private static let mainConnectionSymbol = "SLSMainConnectionID"
    private static let hardwareCaptureSymbol = "SLSHWCaptureWindowList"
    private static let axWindowSymbol = "_AXUIElementGetWindow"
    // The upstream investigation describes this flag as ignoring the global clip shape while reading one window.
    private static let hardwareCaptureOptions: UInt32 = 0x800

    private static let skyLightHandle = dlopen(skyLightPath, RTLD_LAZY | RTLD_LOCAL)
    private static let applicationServicesHandle = dlopen(applicationServicesPath, RTLD_LAZY | RTLD_LOCAL)
    private static let mainConnection: MainConnectionFunction? = resolve(
        handle: skyLightHandle, symbol: mainConnectionSymbol)
    private static let captureWindowList: HardwareCaptureWindowListFunction? = resolve(
        handle: skyLightHandle, symbol: hardwareCaptureSymbol)
    private static let getWindowBounds: GetWindowBoundsFunction? = resolve(
        handle: skyLightHandle, symbol: "SLSGetWindowBounds")
    private static let axElementGetWindow: AXElementGetWindowFunction? = resolve(
        handle: applicationServicesHandle, symbol: axWindowSymbol)

    static var isAvailable: Bool {
        mainConnection != nil && captureWindowList != nil
    }

    /// Returns the exact native CGWindowID associated with an AX window when this private AX symbol exists.
    static func nativeWindowID(for element: AXUIElement) -> CGWindowID? {
        guard let axElementGetWindow else { return nil }
        var windowID: CGWindowID = 0
        guard axElementGetWindow(element, &windowID) == .success, windowID != 0 else { return nil }
        return windowID
    }

    /// Reads public Quartz metadata for exactly one window. Missing or ambiguous metadata is a refusal.
    static func publicQuartzWindow(windowID: CGWindowID, ownerPID: pid_t) -> QuartzWindow? {
        guard let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]] else {
            return nil
        }
        let matching = raw.compactMap { item -> QuartzWindow? in
            guard let rawID = item[kCGWindowNumber as String] as? NSNumber,
                  rawID.uint32Value == windowID,
                  let rawPID = item[kCGWindowOwnerPID as String] as? NSNumber,
                  rawPID.int32Value == ownerPID,
                  let rawFrame = item[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: rawFrame as CFDictionary),
                  isValid(frame),
                  let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
                  alpha.isFinite,
                  let sharingState = (item[kCGWindowSharingState as String] as? NSNumber)?.intValue else {
                return nil
            }
            return QuartzWindow(windowID: windowID, ownerPID: ownerPID, frame: frame,
                                layer: layer, alpha: alpha,
                                isOnScreen: (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue,
                                sharingState: sharingState)
        }
        guard matching.count == 1 else { return nil }
        return matching[0]
    }

    /// Reads WindowServer's untransformed frame for an already-publicly-shareable, onscreen layer-0 window.
    /// This detects Stage Manager presentation thumbnails whose Quartz bounds are smaller than the live
    /// window backing. It is metadata only; Screen Recording permission is still required for pixels.
    static func windowServerBounds(windowID: CGWindowID, ownerPID: pid_t) -> CGRect? {
        guard windowID != 0, CGPreflightScreenCaptureAccess(),
              let app = NSRunningApplication(processIdentifier: ownerPID),
              !app.isTerminated, !app.isHidden,
              let quartzWindow = publicQuartzWindow(windowID: windowID, ownerPID: ownerPID),
              quartzWindow.isEligibleForPrivateCapture, quartzWindow.isOnScreen == true,
              let mainConnection, let getWindowBounds else { return nil }
        _ = CGMainDisplayID()
        var bounds = CGRect.null
        guard getWindowBounds(mainConnection(), windowID, &bounds) == 0, isValid(bounds) else { return nil }
        return bounds
    }

    /// Returns the full backing image for one window, or nil when permission, public sharing evidence, or
    /// the private symbols/server do not allow it. Recheck public gates immediately before the private read.
    static func capture(windowID: CGWindowID, ownerPID: pid_t) -> CGImage? {
        guard windowID != 0, CGPreflightScreenCaptureAccess(),
              let quartzWindow = publicQuartzWindow(windowID: windowID, ownerPID: ownerPID),
              quartzWindow.isEligibleForPrivateCapture,
              let mainConnection, let captureWindowList else { return nil }
        let ids = [windowID]
        let captured: Unmanaged<CFArray>? = ids.withUnsafeBufferPointer { buffer -> Unmanaged<CFArray>? in
            guard let baseAddress = buffer.baseAddress else { return nil }
            return captureWindowList(mainConnection(), baseAddress, Int32(buffer.count), hardwareCaptureOptions)
        }
        guard let result = captured?.takeRetainedValue(),
              CFArrayGetCount(result) == 1,
              let value = CFArrayGetValueAtIndex(result, 0) else { return nil }
        let object = Unmanaged<CFTypeRef>.fromOpaque(value).takeUnretainedValue()
        guard CFGetTypeID(object) == CGImage.typeID else { return nil }
        let image = unsafeBitCast(object, to: CGImage.self)
        guard image.width > 0, image.height > 0 else { return nil }
        return image
    }

    /// Proves raw SkyLight dimensions map to the full independent AX frame at a display-derived scale.
    /// Only after this succeeds may a caller resize to point dimensions for the normal screenshot mode.
    static func verifiedOutputSize(rawWidth: Int, rawHeight: Int, windowFrame: CGRect,
                                   displayScale: CGFloat, fullResolution: Bool) -> PixelSize? {
        guard let expected = expectedRawSize(windowFrame: windowFrame, displayScale: displayScale),
              rawWidth == expected.width, rawHeight == expected.height,
              rawWidth <= 16_384, rawHeight <= 16_384,
              rawWidth <= 40_000_000 / rawHeight else { return nil }

        guard let outputWidth = boundedCeiling(fullResolution ? windowFrame.width * displayScale : windowFrame.width),
              let outputHeight = boundedCeiling(fullResolution ? windowFrame.height * displayScale : windowFrame.height),
              outputWidth > 0, outputHeight > 0,
              outputWidth <= 16_384, outputHeight <= 16_384,
              outputWidth <= 40_000_000 / outputHeight else { return nil }
        return PixelSize(width: outputWidth, height: outputHeight)
    }

    /// Requires the captured raw image to match an independent WindowServer backing frame, not just
    /// the possibly transformed public presentation bounds. The presentation frame is retained as
    /// an independent identity check and may be a Stage Manager thumbnail.
    static func verifiedNativeWindowOutputSize(presentationFrame: CGRect, windowServerFrame: CGRect,
                                               rawWidth: Int, rawHeight: Int,
                                               displayScale: CGFloat, fullResolution: Bool) -> PixelSize? {
        guard isValid(presentationFrame), isValid(windowServerFrame),
              let expected = expectedRawSize(windowFrame: windowServerFrame, displayScale: displayScale),
              rawWidth == expected.width, rawHeight == expected.height else { return nil }
        return verifiedOutputSize(rawWidth: rawWidth, rawHeight: rawHeight,
                                  windowFrame: windowServerFrame, displayScale: displayScale,
                                  fullResolution: fullResolution)
    }

    static func expectedRawSize(windowFrame: CGRect, displayScale: CGFloat) -> PixelSize? {
        guard isValid(windowFrame), displayScale.isFinite, displayScale > 0,
              let width = boundedCeiling(windowFrame.width * displayScale),
              let height = boundedCeiling(windowFrame.height * displayScale),
              width <= 16_384, height <= 16_384,
              width <= 40_000_000 / height else { return nil }
        return PixelSize(width: width, height: height)
    }

    private static func boundedCeiling(_ value: CGFloat) -> Int? {
        guard value.isFinite, value > 0, value <= 16_384 else { return nil }
        return Int(ceil(value))
    }

    private static func isValid(_ frame: CGRect) -> Bool {
        !frame.isInfinite && !frame.isNull
            && [frame.minX, frame.minY, frame.width, frame.height, frame.maxX, frame.maxY].allSatisfy(\.isFinite)
            && frame.width > 0 && frame.height > 0
    }

    private static func resolve<T>(handle: UnsafeMutableRawPointer?, symbol: String) -> T? {
        guard let handle, let address = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }
}
