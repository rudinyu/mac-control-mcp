import AppKit
import CoreServices
import CoreGraphics
import Foundation
import ImageIO

/// A self-contained synthetic window for the opt-in wait_region GUI acceptance.
/// It never reads the keyboard or mouse. The only runtime control is a private file
/// inside the test's UUID-scoped .build directory.
private enum RegionWaitFixtureGeometry {
    static let windowSize = NSSize(width: 360, height: 240)
    static let target = CGRect(x: 72, y: 68, width: 92, height: 68) // image pixels, top-left origin
    static let animation = CGRect(x: 222, y: 68, width: 92, height: 68)
    static let regionPatchOne = CGRect(x: target.minX + 12, y: target.minY + 10,
                                      width: 18, height: 18)
    static let regionPatchTwo = CGRect(x: target.minX + 62, y: target.minY + 42,
                                      width: 18, height: 18)

    static func appKitRect(fromTopLeft rect: CGRect, in bounds: CGRect) -> NSRect {
        NSRect(x: rect.minX, y: bounds.maxY - rect.maxY,
               width: rect.width, height: rect.height)
    }
}

private final class RegionWaitFixtureView: NSView {
    private enum TargetState {
        case initial
        case stable
        case animated
        case regionsInitial
        case regionsChanged
    }

    private let controlURL: URL
    private let receiptURL: URL
    private var lastCommand = ""
    private var targetState = TargetState.initial
    private var animationTick = 0
    private var frameCount: UInt64 = 0

    init(frame: NSRect, controlURL: URL, receiptURL: URL) {
        self.controlURL = controlURL
        self.receiptURL = receiptURL
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1).cgColor
        publishReceipt()
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1).setFill()
        NSBezierPath(rect: bounds).fill()

        let targetColor: NSColor
        switch targetState {
        case .initial:
            targetColor = NSColor(srgbRed: 0.91, green: 0.12, blue: 0.08, alpha: 1)
        case .stable:
            targetColor = NSColor(srgbRed: 0.08, green: 0.82, blue: 0.18, alpha: 1)
        case .animated:
            targetColor = Self.animationColors[animationTick % Self.animationColors.count]
        case .regionsInitial, .regionsChanged:
            targetColor = NSColor(srgbRed: 0.20, green: 0.24, blue: 0.30, alpha: 1)
        }
        targetColor.setFill()
        NSBezierPath(rect: RegionWaitFixtureGeometry.appKitRect(fromTopLeft: RegionWaitFixtureGeometry.target,
                                                                in: bounds)).fill()

        if case .regionsChanged = targetState {
            NSColor(srgbRed: 0.10, green: 0.55, blue: 0.92, alpha: 1).setFill()
            NSBezierPath(rect: RegionWaitFixtureGeometry.appKitRect(
                fromTopLeft: RegionWaitFixtureGeometry.regionPatchOne, in: bounds)).fill()
            NSColor(srgbRed: 0.92, green: 0.72, blue: 0.12, alpha: 1).setFill()
            NSBezierPath(rect: RegionWaitFixtureGeometry.appKitRect(
                fromTopLeft: RegionWaitFixtureGeometry.regionPatchTwo, in: bounds)).fill()
        }

        Self.animationColors[animationTick % Self.animationColors.count].setFill()
        NSBezierPath(rect: RegionWaitFixtureGeometry.appKitRect(fromTopLeft: RegionWaitFixtureGeometry.animation,
                                                                in: bounds)).fill()
    }

    func advance() -> Bool {
        animationTick = (animationTick + 1) % 97
        frameCount += 1
        let command = (try? String(contentsOf: controlURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !command.isEmpty, command != lastCommand {
            lastCommand = command
            switch command {
            case "stabilize": targetState = .stable
            case "animate": targetState = .animated
            case "regions-baseline": targetState = .regionsInitial
            case "regions-changed": targetState = .regionsChanged
            case "stop": return false
            default: break
            }
        }
        publishReceipt()
        return true // The outside-region patch always animates, including after target stabilization.
    }

    private func publishReceipt() {
        let state: String
        switch targetState {
        case .initial: state = "initial"
        case .stable: state = "stable"
        case .animated: state = "animated"
        case .regionsInitial: state = "regions_initial"
        case .regionsChanged: state = "regions_changed"
        }
        let payload: [String: Any] = [
            "target_state": state,
            "frame_count": frameCount,
            "uptime_seconds": ProcessInfo.processInfo.systemUptime
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? data.write(to: receiptURL, options: .atomic)
    }

    private static let animationColors: [NSColor] = (0..<97).map { index in
        let hue = CGFloat((index * 37) % 97) / 97
        return NSColor(calibratedHue: hue, saturation: 0.88, brightness: 0.92, alpha: 1)
    }
}

/// Read-only WindowServer geometry shared with the Python preflight. The report keeps
/// front-to-back order so the fixture can verify its exact foreground anchor.
private enum RegionWaitFixtureDesktop {
    static func report() -> [String: Any] {
        var problems: [String] = []
        var windows: [[String: Any]] = []
        guard let rawWindows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return ["complete": false, "reason": "window_list_unavailable", "windows": [], "displays": []]
        }
        for item in rawWindows {
            guard let layerNumber = item[kCGWindowLayer as String] as? NSNumber else {
                problems.append("window_layer_missing")
                continue
            }
            let layer = layerNumber.intValue
            guard layer >= 0 else { continue }
            guard let alphaNumber = item[kCGWindowAlpha as String] as? NSNumber,
                  let visibleNumber = item[kCGWindowIsOnscreen as String] as? NSNumber else {
                problems.append("visible_window_state_missing")
                continue
            }
            let alpha = alphaNumber.doubleValue
            guard alpha.isFinite else {
                problems.append("visible_window_alpha_invalid")
                continue
            }
            guard visibleNumber.boolValue, alpha > 0.01 else { continue }
            guard let pidNumber = item[kCGWindowOwnerPID as String] as? NSNumber,
                  let windowNumber = item[kCGWindowNumber as String] as? NSNumber,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), isValid(frame) else {
                problems.append("visible_window_geometry_missing")
                continue
            }
            windows.append([
                "window_id": Int(windowNumber.uint32Value), "owner_pid": pidNumber.int32Value,
                "layer": layer, "alpha": alpha, "on_screen": visibleNumber.boolValue,
                "x": Double(frame.minX), "y": Double(frame.minY),
                "width": Double(frame.width), "height": Double(frame.height)
            ])
        }

        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return ["complete": false, "reason": "display_list_unavailable",
                    "problems": problems, "windows": windows, "displays": []]
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return ["complete": false, "reason": "display_list_unavailable",
                    "problems": problems, "windows": windows, "displays": []]
        }
        var displays: [[String: Any]] = []
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        for displayID in displayIDs.prefix(Int(displayCount)) where CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplay {
            let bounds = CGDisplayBounds(displayID)
            let mode = CGDisplayCopyDisplayMode(displayID)
            let rotation = abs(CGDisplayRotation(displayID)).truncatingRemainder(dividingBy: 180)
            let swapsAxes = abs(rotation - 90) <= 0.01
            guard isValid(bounds), let mode, mode.pixelWidth > 0, mode.pixelHeight > 0,
                  let screen = NSScreen.screens.first(where: {
                      ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == displayID
                  }), isValid(screen.frame), isValid(screen.visibleFrame),
                  screen.backingScaleFactor.isFinite, screen.backingScaleFactor >= 1,
                  abs(CGFloat(swapsAxes ? mode.pixelHeight : mode.pixelWidth) / bounds.width
                       - screen.backingScaleFactor) <= 0.01,
                  abs(CGFloat(swapsAxes ? mode.pixelWidth : mode.pixelHeight) / bounds.height
                       - screen.backingScaleFactor) <= 0.01 else {
                problems.append("display_or_appkit_geometry_invalid")
                continue
            }
            displays.append([
                "display_id": Int(displayID), "x": Double(bounds.minX), "y": Double(bounds.minY),
                "width": Double(bounds.width), "height": Double(bounds.height),
                "pixel_width": Int(CGDisplayPixelsWide(displayID)),
                "pixel_height": Int(CGDisplayPixelsHigh(displayID)),
                "scale_x": Double(screen.backingScaleFactor), "scale_y": Double(screen.backingScaleFactor),
                "backing_scale": Double(screen.backingScaleFactor),
                "appkit_x": Double(screen.frame.minX), "appkit_y": Double(screen.frame.minY),
                "appkit_width": Double(screen.frame.width), "appkit_height": Double(screen.frame.height),
                "visible_appkit_x": Double(screen.visibleFrame.minX),
                "visible_appkit_y": Double(screen.visibleFrame.minY),
                "visible_appkit_width": Double(screen.visibleFrame.width),
                "visible_appkit_height": Double(screen.visibleFrame.height)
            ])
        }
        if displays.isEmpty { problems.append("no_active_display_geometry") }
        return ["complete": problems.isEmpty, "reason": problems.first as Any? ?? NSNull(),
                "problems": problems, "windows": windows, "displays": displays,
                "raw_on_screen_window_count": rawWindows.count]
    }

    static func isValid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
            && rect.width > 0 && rect.height > 0
            && abs(rect.minX) < 100_000 && abs(rect.minY) < 100_000
            && rect.width < 100_000 && rect.height < 100_000
    }

    static func rect(_ window: [String: Any]) -> CGRect? {
        guard let x = window["x"] as? NSNumber, let y = window["y"] as? NSNumber,
              let width = window["width"] as? NSNumber, let height = window["height"] as? NSNumber else { return nil }
        let rect = CGRect(x: x.doubleValue, y: y.doubleValue,
                          width: width.doubleValue, height: height.doubleValue)
        return isValid(rect) ? rect : nil
    }

    static func contains(_ outer: CGRect, _ inner: CGRect, clearance: CGFloat) -> Bool {
        outer.minX <= inner.minX - clearance && outer.minY <= inner.minY - clearance
            && outer.maxX >= inner.maxX + clearance && outer.maxY >= inner.maxY + clearance
    }
}

/// Writes only fixture/anchor identity and geometry; never captures or stores window pixels.
private enum RegionWaitFixtureDiagnostic {
    static func write(path: String?, stage: String, reason: String,
                      report: [String: Any]?, anchorID: UInt32?, foregroundPID: Int32?,
                      foregroundBundleID: String?) {
        guard let path, !path.isEmpty else { return }
        let windows = report?["windows"] as? [[String: Any]] ?? []
        let fixtureRecords = windows.filter {
            ($0["owner_pid"] as? NSNumber)?.int32Value == getpid()
        }
        let anchorRecords = windows.filter {
            guard let anchorID else { return false }
            return ($0["window_id"] as? NSNumber)?.uint32Value == anchorID
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let identityMatches = foregroundPID.map { frontmost?.processIdentifier == $0 } == true
            && foregroundBundleID.map { frontmost?.bundleIdentifier == $0 } == true
        let payload: [String: Any] = [
            "stage": stage,
            "reason": reason,
            "fixture_pid": Int(getpid()),
            "window_report_complete": report?["complete"] as? Bool ?? false,
            "window_report_reason": report?["reason"] as? String ?? "unavailable",
            "anchor_window_id": anchorID.map { Int($0) } as Any? ?? NSNull(),
            "anchor_record_count": anchorRecords.count,
            "fixture_process_record_count": fixtureRecords.count,
            "fixture_layer0_record_count": fixtureRecords.filter {
                ($0["layer"] as? NSNumber)?.intValue == 0
            }.count,
            "foreground_identity_matches": identityMatches,
            "anchor_records": anchorRecords.prefix(2).map(safeRecord),
            "fixture_records": fixtureRecords.prefix(4).map(safeRecord)
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private static func safeRecord(_ record: [String: Any]) -> [String: Any] {
        [
            "window_id": record["window_id"] as? Int ?? 0,
            "layer": record["layer"] as? Int ?? -1,
            "alpha": record["alpha"] as? Double ?? 0,
            "on_screen": record["on_screen"] as? Bool ?? false,
            "frame": ["x": record["x"] as? Double ?? 0,
                      "y": record["y"] as? Double ?? 0,
                      "width": record["width"] as? Double ?? 0,
                      "height": record["height"] as? Double ?? 0]
        ]
    }
}

private enum RegionWaitPlacementVerification {
    case verified
    case safeCoveredTransition
    case rejected(String)
}

private final class RegionWaitFixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var placementTimer: Timer?
    private var animationTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let diagnosticPath = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitDiagnosticPath") as? String
        guard let path = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitControlPath") as? String,
              !path.isEmpty,
              let receiptPath = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitReceiptPath") as? String,
              !receiptPath.isEmpty,
              let diagnosticPath,
              !diagnosticPath.isEmpty,
              let configuredFrame = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitFrame") as? [String: Any],
              let configuredAnchorFrame = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitAnchorFrame") as? [String: Any],
              let expectedAnchorFrame = RegionWaitFixtureDesktop.rect(configuredAnchorFrame),
              let anchorID = (Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitAnchorWindowID") as? NSNumber)?.uint32Value,
              anchorID > 0,
              let foregroundPID = (Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitForegroundPID") as? NSNumber)?.int32Value,
              foregroundPID > 0,
              let foregroundBundleID = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLRegionWaitForegroundBundleID") as? String,
              let frameX = configuredFrame["x"] as? NSNumber,
              let frameY = configuredFrame["y"] as? NSNumber,
              let frameWidth = configuredFrame["width"] as? NSNumber,
              let frameHeight = configuredFrame["height"] as? NSNumber else {
            RegionWaitFixtureDiagnostic.write(path: diagnosticPath, stage: "configuration",
                                              reason: "required_fixture_configuration_missing",
                                              report: RegionWaitFixtureDesktop.report(), anchorID: nil,
                                              foregroundPID: nil, foregroundBundleID: nil)
            NSApplication.shared.terminate(nil)
            return
        }
        let appKitFrame = NSRect(x: frameX.doubleValue, y: frameY.doubleValue,
                                 width: frameWidth.doubleValue, height: frameHeight.doubleValue)
        let preflightReport = RegionWaitFixtureDesktop.report()
        guard RegionWaitFixtureDesktop.isValid(appKitFrame),
              abs(appKitFrame.width - RegionWaitFixtureGeometry.windowSize.width) < 0.01,
              abs(appKitFrame.height - RegionWaitFixtureGeometry.windowSize.height) < 0.01,
              validateAnchor(report: preflightReport, anchorID: anchorID,
                             foregroundPID: foregroundPID, bundleID: foregroundBundleID,
                             expectedAnchorFrame: expectedAnchorFrame, frame: appKitFrame) else {
            RegionWaitFixtureDiagnostic.write(path: diagnosticPath, stage: "preflight",
                                              reason: "foreground_anchor_or_fixture_geometry_unverified",
                                              report: preflightReport, anchorID: anchorID,
                                              foregroundPID: foregroundPID,
                                              foregroundBundleID: foregroundBundleID)
            NSApplication.shared.terminate(nil)
            return
        }
        let controlURL = URL(fileURLWithPath: path)
        let receiptURL = URL(fileURLWithPath: receiptPath)
        let window = NSWindow(contentRect: appKitFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // The opening animation briefly makes the window wider and smaller than its real frame.
        window.animationBehavior = .none
        window.isOpaque = true
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.sharingType = .readOnly
        window.backgroundColor = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1)
        window.level = .normal
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let view = RegionWaitFixtureView(frame: NSRect(origin: .zero,
                                                        size: RegionWaitFixtureGeometry.windowSize),
                                         controlURL: controlURL, receiptURL: receiptURL)
        window.contentView = view
        window.displayIfNeeded()
        let beforeOrderReport = RegionWaitFixtureDesktop.report()
        guard validateAnchor(report: beforeOrderReport, anchorID: anchorID,
                             foregroundPID: foregroundPID, bundleID: foregroundBundleID,
                             expectedAnchorFrame: expectedAnchorFrame, frame: appKitFrame) else {
            RegionWaitFixtureDiagnostic.write(path: diagnosticPath, stage: "before_order",
                                              reason: "foreground_anchor_changed_before_order",
                                              report: beforeOrderReport, anchorID: anchorID,
                                              foregroundPID: foregroundPID,
                                              foregroundBundleID: foregroundBundleID)
            window.close()
            NSApplication.shared.terminate(nil)
            return
        }
        // Order relative to the exact verified front window; never alter any user window.
        window.order(.below, relativeTo: Int(anchorID))
        self.window = window
        RegionWaitFixtureDiagnostic.write(path: diagnosticPath, stage: "post_order_wait",
                                          reason: "waiting_for_runloop_window_server_publication",
                                          report: RegionWaitFixtureDesktop.report(), anchorID: anchorID,
                                          foregroundPID: foregroundPID,
                                          foregroundBundleID: foregroundBundleID)
        schedulePlacementVerification(window: window, view: view, anchorID: anchorID,
                                      foregroundPID: foregroundPID, bundleID: foregroundBundleID,
                                      frame: appKitFrame, expectedAnchorFrame: expectedAnchorFrame,
                                      diagnosticPath: diagnosticPath)
    }

    private func validateAnchor(report: [String: Any], anchorID: UInt32, foregroundPID: Int32,
                                 bundleID: String, expectedAnchorFrame: CGRect,
                                 frame: NSRect) -> Bool {
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == foregroundPID,
              frontmost.bundleIdentifier == bundleID,
              report["complete"] as? Bool == true,
              let windows = report["windows"] as? [[String: Any]],
              let displays = report["displays"] as? [[String: Any]] else { return false }
        let foregroundAnchors = windows.filter {
            ($0["owner_pid"] as? NSNumber)?.int32Value == foregroundPID
                && ($0["layer"] as? NSNumber)?.intValue == 0
        }
        guard let firstAnchor = foregroundAnchors.first,
              (firstAnchor["window_id"] as? NSNumber)?.uint32Value == anchorID else { return false }
        let matches = windows.filter { ($0["window_id"] as? NSNumber)?.uint32Value == anchorID }
        guard matches.count == 1, let anchor = matches.first,
              (anchor["owner_pid"] as? NSNumber)?.int32Value == foregroundPID,
              (anchor["layer"] as? NSNumber)?.intValue == 0,
              (anchor["on_screen"] as? NSNumber)?.boolValue == true,
              let alpha = (anchor["alpha"] as? NSNumber)?.doubleValue, alpha >= 0.999,
              let anchorFrame = RegionWaitFixtureDesktop.rect(anchor),
              occlusionFramesMatch(anchorFrame, expectedAnchorFrame),
              let display = displays.first(where: { displayContains($0, rect: anchorFrame) }),
              let quartzFrame = appKitToQuartz(frame, display: display),
              RegionWaitFixtureDesktop.contains(anchorFrame, quartzFrame, clearance: 4) else { return false }
        return true
    }

    private func schedulePlacementVerification(window: NSWindow, view: RegionWaitFixtureView,
                                               anchorID: UInt32, foregroundPID: Int32,
                                               bundleID: String, frame: NSRect,
                                               expectedAnchorFrame: CGRect,
                                               diagnosticPath: String) {
        let deadline = ProcessInfo.processInfo.systemUptime + 1.0
        placementTimer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: true) {
            [weak self, weak window, weak view] timer in
            guard let self else { timer.invalidate(); return }
            guard let window, let view else {
                self.rejectPlacement(timer: timer, window: window, diagnosticPath: diagnosticPath,
                                     stage: "post_order", reason: "fixture_window_or_view_disappeared",
                                     report: RegionWaitFixtureDesktop.report(), anchorID: anchorID,
                                     foregroundPID: foregroundPID, bundleID: bundleID)
                return
            }
            let report = RegionWaitFixtureDesktop.report()
            let verification = self.verifyPlacedWindow(window, report: report, anchorID: anchorID,
                                                       foregroundPID: foregroundPID, bundleID: bundleID,
                                                       expectedAnchorFrame: expectedAnchorFrame,
                                                       frame: frame)
            switch verification {
            case .verified:
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    self.rejectPlacement(timer: timer, window: window, diagnosticPath: diagnosticPath,
                                         stage: "post_order", reason: "fixture_exact_frame_not_verified_before_deadline",
                                         report: report, anchorID: anchorID,
                                         foregroundPID: foregroundPID, bundleID: bundleID)
                    return
                }
                timer.invalidate()
                self.placementTimer = nil
                RegionWaitFixtureDiagnostic.write(path: diagnosticPath, stage: "placed",
                                                  reason: "anchor_coverage_and_z_order_verified",
                                                  report: report, anchorID: anchorID,
                                                  foregroundPID: foregroundPID,
                                                  foregroundBundleID: bundleID)
                self.startAnimationTimer(window: window, view: view)
                return
            case .safeCoveredTransition:
                guard ProcessInfo.processInfo.systemUptime >= deadline else { return }
                self.rejectPlacement(timer: timer, window: window, diagnosticPath: diagnosticPath,
                                     stage: "post_order",
                                     reason: "fixture_exact_frame_not_verified_before_deadline",
                                     report: report, anchorID: anchorID,
                                     foregroundPID: foregroundPID, bundleID: bundleID)
                return
            case .rejected(let reason):
                self.rejectPlacement(timer: timer, window: window, diagnosticPath: diagnosticPath,
                                     stage: "post_order", reason: reason,
                                     report: report, anchorID: anchorID,
                                     foregroundPID: foregroundPID, bundleID: bundleID)
                return
            }
        }
    }

    private func startAnimationTimer(window: NSWindow, view: RegionWaitFixtureView) {
        animationTimer = Timer.scheduledTimer(withTimeInterval: 0.045, repeats: true) {
            [weak self, weak window, weak view] timer in
            guard let self, let window, let view else {
                timer.invalidate()
                NSApplication.shared.terminate(nil)
                return
            }
            guard view.advance() else {
                timer.invalidate()
                self.animationTimer = nil
                NSApplication.shared.terminate(nil)
                return
            }
            view.needsDisplay = true
            window.displayIfNeeded()
        }
    }

    private func rejectPlacement(timer: Timer, window: NSWindow?, diagnosticPath: String,
                                 stage: String, reason: String, report: [String: Any],
                                 anchorID: UInt32, foregroundPID: Int32, bundleID: String) {
        timer.invalidate()
        placementTimer = nil
        RegionWaitFixtureDiagnostic.write(path: diagnosticPath, stage: stage, reason: reason,
                                          report: report, anchorID: anchorID,
                                          foregroundPID: foregroundPID,
                                          foregroundBundleID: bundleID)
        window?.close()
        self.window = nil
        NSApplication.shared.terminate(nil)
    }

    private func verifyPlacedWindow(_ window: NSWindow, report: [String: Any], anchorID: UInt32,
                                    foregroundPID: Int32, bundleID: String,
                                    expectedAnchorFrame: CGRect,
                                    frame: NSRect) -> RegionWaitPlacementVerification {
        let applicationWindows = NSApplication.shared.windows
        guard applicationWindows.count == 1, applicationWindows.first === window else {
            return .rejected("fixture_application_window_set_changed")
        }
        guard validateAnchor(report: report, anchorID: anchorID, foregroundPID: foregroundPID,
                             bundleID: bundleID, expectedAnchorFrame: expectedAnchorFrame,
                             frame: frame),
              let windows = report["windows"] as? [[String: Any]],
              let displays = report["displays"] as? [[String: Any]] else {
            return .rejected("foreground_anchor_or_report_changed")
        }
        let ids = windows.compactMap { ($0["window_id"] as? NSNumber)?.uint32Value }
        let anchorMatches = windows.filter { ($0["window_id"] as? NSNumber)?.uint32Value == anchorID }
        guard anchorMatches.count == 1, let anchor = anchorMatches.first,
              let anchorFrame = RegionWaitFixtureDesktop.rect(anchor),
              let anchorIndex = ids.firstIndex(of: anchorID) else {
            return .rejected("anchor_record_missing_or_ambiguous")
        }
        let fixtureRecords = windows.filter { ($0["owner_pid"] as? NSNumber)?.int32Value == getpid() }
        guard !fixtureRecords.isEmpty else {
            return .rejected("fixture_window_not_proven_onscreen")
        }

        let fixtureID = UInt32(exactly: window.windowNumber)
        guard let fixtureID, fixtureID > 0 else {
            return .rejected("fixture_window_id_missing_or_ambiguous")
        }
        let fixtureMatches = fixtureRecords.filter {
            ($0["window_id"] as? NSNumber)?.uint32Value == fixtureID
                && ($0["layer"] as? NSNumber)?.intValue == 0
        }
        guard fixtureMatches.count == 1, let fixture = fixtureMatches.first else {
            return .rejected("fixture_window_id_missing_or_ambiguous")
        }
        for record in fixtureRecords {
            guard let recordID = (record["window_id"] as? NSNumber)?.uint32Value,
                  ids.filter({ $0 == recordID }).count == 1,
                  let recordIndex = ids.firstIndex(of: recordID), recordIndex > anchorIndex,
                  (record["on_screen"] as? NSNumber)?.boolValue == true,
                  let alpha = (record["alpha"] as? NSNumber)?.doubleValue, alpha >= 0.999,
                  let recordFrame = RegionWaitFixtureDesktop.rect(record),
                  displays.contains(where: { displayContains($0, rect: recordFrame) }),
                  RegionWaitFixtureDesktop.contains(anchorFrame, recordFrame, clearance: 4) else {
                return .rejected("fixture_window_failed_onscreen_anchor_coverage_or_z_order")
            }
        }
        guard let measuredFixtureFrame = RegionWaitFixtureDesktop.rect(fixture),
              let display = displays.first(where: { displayContains($0, rect: anchorFrame) }),
              let expectedFrame = appKitToQuartz(frame, display: display) else {
            return .rejected("fixture_expected_frame_unavailable")
        }
        if occlusionFramesMatch(measuredFixtureFrame, expectedFrame, tolerance: 0.01) { return .verified }
        // Any intermediate frame is waitable only after the strict coverage, display,
        // opacity, foreground, and z-order proofs above have passed for this sample.
        return .safeCoveredTransition
    }

    private func displayContains(_ display: [String: Any], rect: CGRect) -> Bool {
        guard let bounds = RegionWaitFixtureDesktop.rect(display) else { return false }
        return bounds.minX <= rect.minX && bounds.minY <= rect.minY
            && bounds.maxX >= rect.maxX && bounds.maxY >= rect.maxY
    }

    private func appKitToQuartz(_ frame: NSRect, display: [String: Any]) -> CGRect? {
        guard let x = display["x"] as? NSNumber, let y = display["y"] as? NSNumber,
              let height = display["height"] as? NSNumber,
              let appKitX = display["appkit_x"] as? NSNumber,
              let appKitY = display["appkit_y"] as? NSNumber else { return nil }
        let quartz = CGRect(x: x.doubleValue + (frame.minX - appKitX.doubleValue),
                            y: y.doubleValue + height.doubleValue - ((frame.minY - appKitY.doubleValue) + frame.height),
                            width: frame.width, height: frame.height)
        return RegionWaitFixtureDesktop.isValid(quartz) ? quartz : nil
    }

    private func occlusionFramesMatch(_ first: CGRect, _ second: CGRect,
                                     tolerance: CGFloat = 0.01) -> Bool {
        abs(first.minX - second.minX) <= tolerance && abs(first.minY - second.minY) <= tolerance
            && abs(first.width - second.width) <= tolerance && abs(first.height - second.height) <= tolerance
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private enum RegionWaitFixtureImageInspector {
    static func report(_ data: Data) -> [String: Any]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard
              bitmap.pixelsWide == Int(RegionWaitFixtureGeometry.windowSize.width),
              bitmap.pixelsHigh == Int(RegionWaitFixtureGeometry.windowSize.height),
              let target = sample(bitmap, in: RegionWaitFixtureGeometry.target),
              let animation = sample(bitmap, in: RegionWaitFixtureGeometry.animation) else { return nil }
        return ["width": bitmap.pixelsWide, "height": bitmap.pixelsHigh,
                "target_rgb": target, "outside_animation_rgb": animation]
    }

    private static func sample(_ bitmap: NSBitmapImageRep, in region: CGRect) -> [Double]? {
        let x = Int(region.midX.rounded(.down))
        let topLeftY = Int(region.midY.rounded(.down))
        guard x >= Int(region.minX), x < Int(region.maxX),
              topLeftY >= Int(region.minY), topLeftY < Int(region.maxY) else { return nil }
        guard x >= 0, x < bitmap.pixelsWide,
              topLeftY >= 0, topLeftY < bitmap.pixelsHigh,
              let color = bitmap.colorAt(x: x, y: topLeftY)?.usingColorSpace(NSColorSpace.sRGB) else { return nil }
        return [Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent)]
    }
}

@main
private enum RegionWaitFixtureMain {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 2, arguments[1] == "--inspect-jpeg" {
            guard let report = RegionWaitFixtureImageInspector.report(FileHandle.standardInput.readDataToEndOfFile()),
                  JSONSerialization.isValidJSONObject(report),
                  let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
                exit(1)
            }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
            return
        }
        if arguments.count == 2, arguments[1] == "--register" {
            exit(LSRegisterURL(Bundle.main.bundleURL as CFURL, true) == noErr ? 0 : 1)
        }
        if arguments.count == 2, arguments[1] == "--occlusion-desktop" {
            let report = RegionWaitFixtureDesktop.report()
            guard JSONSerialization.isValidJSONObject(report),
                  let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { exit(2) }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
            exit(report["complete"] as? Bool == true ? 0 : 1)
        }
        let app = NSApplication.shared
        // mac_computer_use resolves target PIDs only for regular applications. The
        // parent launches this fixture with background:true and verifies focus stays put.
        app.setActivationPolicy(.regular)
        let delegate = RegionWaitFixtureDelegate()
        app.delegate = delegate
        app.run()
    }
}
