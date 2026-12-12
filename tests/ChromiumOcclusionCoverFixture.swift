import AppKit
import CoreGraphics
import Foundation
import ImageIO

private let coverMargin: CGFloat = 2
private let minimumClearance: CGFloat = 1

private func emit(_ report: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(report),
          let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
        FileHandle.standardError.write(Data("invalid fixture JSON\n".utf8))
        exit(2)
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0A]))
}

private func rectangle(_ value: CGRect) -> [String: Double] {
    ["x": Double(value.minX), "y": Double(value.minY),
     "width": Double(value.width), "height": Double(value.height)]
}

private func rect(_ record: [String: Any]) -> CGRect? {
    guard let x = (record["x"] as? NSNumber)?.doubleValue,
          let y = (record["y"] as? NSNumber)?.doubleValue,
          let width = (record["width"] as? NSNumber)?.doubleValue,
          let height = (record["height"] as? NSNumber)?.doubleValue,
          [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else {
        return nil
    }
    return CGRect(x: x, y: y, width: width, height: height)
}

private func close(_ first: CGRect, _ second: CGRect, tolerance: CGFloat = 0.75) -> Bool {
    abs(first.minX - second.minX) <= tolerance && abs(first.minY - second.minY) <= tolerance
        && abs(first.width - second.width) <= tolerance && abs(first.height - second.height) <= tolerance
}

private func contains(_ outer: CGRect, _ inner: CGRect, clearance: CGFloat = 0) -> Bool {
    outer.minX <= inner.minX - clearance && outer.minY <= inner.minY - clearance
        && outer.maxX >= inner.maxX + clearance && outer.maxY >= inner.maxY + clearance
}

private struct DesktopSnapshot {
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
                  let onScreenNumber = item[kCGWindowIsOnscreen as String] as? NSNumber else {
                problems.append("visible_window_state_missing")
                continue
            }
            let alpha = alphaNumber.doubleValue
            guard alpha.isFinite else {
                problems.append("visible_window_alpha_invalid")
                continue
            }
            guard onScreenNumber.boolValue, alpha > 0.01 else { continue }
            guard let pidNumber = item[kCGWindowOwnerPID as String] as? NSNumber,
                  let idNumber = item[kCGWindowNumber as String] as? NSNumber,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  isValid(frame) else {
                problems.append("visible_window_geometry_missing")
                continue
            }
            let ownerPID = pidNumber.int32Value
            let ownerBundle = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier ?? ""
            windows.append([
                "window_id": Int(idNumber.uint32Value), "owner_pid": Int(ownerPID),
                "owner_bundle_id": ownerBundle, "layer": layer, "alpha": alpha,
                "on_screen": onScreenNumber.boolValue,
                "x": Double(frame.minX), "y": Double(frame.minY),
                "width": Double(frame.width), "height": Double(frame.height),
            ])
        }

        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return ["complete": false, "reason": "display_list_unavailable",
                    "windows": windows, "displays": []]
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return ["complete": false, "reason": "display_list_unavailable",
                    "windows": windows, "displays": []]
        }
        var displays: [[String: Any]] = []
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        for displayID in displayIDs.prefix(Int(displayCount)) where CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplay {
            let bounds = CGDisplayBounds(displayID)
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == displayID
            }), isValid(bounds), isValid(screen.frame), isValid(screen.visibleFrame),
                  screen.backingScaleFactor.isFinite, screen.backingScaleFactor >= 1 else {
                problems.append("display_or_appkit_geometry_invalid")
                continue
            }
            displays.append([
                "display_id": Int(displayID),
                "x": Double(bounds.minX), "y": Double(bounds.minY),
                "width": Double(bounds.width), "height": Double(bounds.height),
                "scale_x": Double(screen.backingScaleFactor), "scale_y": Double(screen.backingScaleFactor),
                "appkit_x": Double(screen.frame.minX), "appkit_y": Double(screen.frame.minY),
                "appkit_width": Double(screen.frame.width), "appkit_height": Double(screen.frame.height),
                "visible_appkit_x": Double(screen.visibleFrame.minX),
                "visible_appkit_y": Double(screen.visibleFrame.minY),
                "visible_appkit_width": Double(screen.visibleFrame.width),
                "visible_appkit_height": Double(screen.visibleFrame.height),
            ])
        }
        if displays.isEmpty { problems.append("no_active_display_geometry") }

        let frontmost = NSWorkspace.shared.frontmostApplication
        let cursor = CGEvent(source: nil)?.location
        let cursorRecord: Any
        if let cursor {
            cursorRecord = ["x": Double(cursor.x), "y": Double(cursor.y)]
        } else {
            problems.append("cursor_location_unavailable")
            cursorRecord = NSNull()
        }
        return [
            "complete": problems.isEmpty,
            "reason": problems.first as Any? ?? NSNull(), "problems": problems,
            "frontmost_pid": frontmost.map { Int($0.processIdentifier) } as Any? ?? NSNull(),
            "frontmost_bundle_id": frontmost?.bundleIdentifier as Any? ?? NSNull(),
            "cursor": cursorRecord,
            "windows": windows, "displays": displays,
        ]
    }

    private static func isValid(_ frame: CGRect) -> Bool {
        !frame.isNull && !frame.isInfinite
            && [frame.minX, frame.minY, frame.width, frame.height, frame.maxX, frame.maxY].allSatisfy(\.isFinite)
            && frame.width > 0 && frame.height > 0
            && abs(frame.minX) < 100_000 && abs(frame.minY) < 100_000
            && frame.width < 100_000 && frame.height < 100_000
    }
}

private final class CoverServer: NSObject, NSApplicationDelegate {
    private let commandURL: URL
    private let resultURL: URL
    private var timer: Timer?
    private var lastCommandID: String?
    private var pendingCoverID: String?
    private var pendingDeadline: TimeInterval?
    private var coverWindow: NSWindow?
    private var targetPID: pid_t?
    private var targetWindowID: CGWindowID?
    private var foregroundPID: pid_t?
    private var foregroundBundleID: String?
    private var expectedCursor: CGPoint?

    init(commandPath: String, resultPath: String) {
        commandURL = URL(fileURLWithPath: commandPath)
        resultURL = URL(fileURLWithPath: resultPath)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        coverWindow?.orderOut(nil)
        coverWindow?.close()
        coverWindow = nil
    }

    private func poll() {
        if let pendingCoverID { completeCoverWhenReady(identifier: pendingCoverID); return }
        guard let data = try? Data(contentsOf: commandURL),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let identifier = payload["id"] as? String, !identifier.isEmpty,
              identifier != lastCommandID, let action = payload["action"] as? String else { return }
        lastCommandID = identifier
        switch action {
        case "cover": beginCover(identifier: identifier, payload: payload)
        case "prove": writeProof(identifier: identifier)
        case "uncover": uncover(identifier: identifier)
        case "exit":
            uncover(identifier: identifier)
            NSApplication.shared.terminate(nil)
        default:
            write(["id": identifier, "ok": false, "reason": "unknown_command"])
        }
    }

    private func beginCover(identifier: String, payload: [String: Any]) {
        guard coverWindow == nil,
              let targetPIDNumber = payload["target_pid"] as? NSNumber,
              let targetIDNumber = payload["target_window_id"] as? NSNumber,
              let foregroundPIDNumber = payload["foreground_pid"] as? NSNumber,
              let bundleID = payload["foreground_bundle_id"] as? String,
              let expectedCursorInfo = payload["expected_cursor"] as? [String: Any],
              let cursorX = (expectedCursorInfo["x"] as? NSNumber)?.doubleValue,
              let cursorY = (expectedCursorInfo["y"] as? NSNumber)?.doubleValue else {
            write(["id": identifier, "ok": false, "reason": "malformed_or_duplicate_cover_command"])
            return
        }
        targetPID = targetPIDNumber.int32Value
        targetWindowID = targetIDNumber.uint32Value
        foregroundPID = foregroundPIDNumber.int32Value
        foregroundBundleID = bundleID
        expectedCursor = CGPoint(x: cursorX, y: cursorY)

        let report = DesktopSnapshot.report()
        guard let target = targetRecord(in: report), let targetFrame = rect(target),
              foregroundUnchanged(report), cursorUnchanged(report),
              preCoverGeometrySafe(report, targetFrame: targetFrame) else {
            write(["id": identifier, "ok": false,
                   "reason": "pre_cover_foreground_identity_or_window_geometry_not_proven"])
            clearTarget()
            return
        }
        let coverQuartzFrame = targetFrame.insetBy(dx: -coverMargin, dy: -coverMargin)
        guard let appKitCoverFrame = quartzToAppKit(coverQuartzFrame, displays: report["displays"] as? [[String: Any]] ?? []) else {
            write(["id": identifier, "ok": false, "reason": "cover_frame_conversion_failed"])
            clearTarget()
            return
        }
        let cover = NSWindow(contentRect: appKitCoverFrame, styleMask: .borderless,
                             backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false
        cover.backgroundColor = .black
        cover.isOpaque = true
        cover.alphaValue = 1
        cover.hasShadow = false
        cover.ignoresMouseEvents = true
        cover.hidesOnDeactivate = false
        cover.level = .normal
        cover.collectionBehavior = []
        coverWindow = cover
        cover.order(.above, relativeTo: Int(targetWindowID ?? 0))
        pendingCoverID = identifier
        pendingDeadline = ProcessInfo.processInfo.systemUptime + 5
        completeCoverWhenReady(identifier: identifier)
    }

    private func completeCoverWhenReady(identifier: String) {
        guard let report = makeProof(identifier: identifier) else {
            if let deadline = pendingDeadline, ProcessInfo.processInfo.systemUptime >= deadline {
                coverWindow?.orderOut(nil)
                coverWindow?.close()
                coverWindow = nil
                write(["id": identifier, "ok": false, "reason": "WindowServer cover proof timed out"])
                clearTarget()
            }
            return
        }
        pendingCoverID = nil
        pendingDeadline = nil
        write(report)
    }

    private func writeProof(identifier: String) {
        guard coverWindow != nil, let report = makeProof(identifier: identifier) else {
            write(["id": identifier, "ok": false, "reason": "cover_or_foreground_readback_unavailable"])
            return
        }
        write(report)
    }

    private func makeProof(identifier: String) -> [String: Any]? {
        guard let cover = coverWindow,
              let targetPID, let targetWindowID, let foregroundPID,
              foregroundBundleID != nil, expectedCursor != nil,
              let coverID = UInt32(exactly: cover.windowNumber), coverID > 0 else { return nil }
        let desktop = DesktopSnapshot.report()
        guard desktop["complete"] as? Bool == true,
              foregroundUnchanged(desktop), cursorUnchanged(desktop),
              let windows = desktop["windows"] as? [[String: Any]],
              let displays = desktop["displays"] as? [[String: Any]] else { return nil }
        let targetMatches = windows.filter { ($0["window_id"] as? Int) == Int(targetWindowID) }
        let coverMatches = windows.filter { ($0["window_id"] as? Int) == Int(coverID) }
        guard targetMatches.count == 1, coverMatches.count == 1,
              let targetFrame = rect(targetMatches[0]), let coverQuartzFrame = rect(coverMatches[0]) else { return nil }
        let targetIndex = windows.firstIndex { ($0["window_id"] as? Int) == Int(targetWindowID) }
        let coverIndex = windows.firstIndex { ($0["window_id"] as? Int) == Int(coverID) }
        guard let targetIndex, let coverIndex else { return nil }
        let foregroundIndices = windows.indices.filter { (windows[$0]["owner_pid"] as? Int) == Int(foregroundPID) }
        let foregroundClear = !foregroundIndices.isEmpty && foregroundIndices.allSatisfy { index in
            index < coverIndex && rect(windows[index]).map { !$0.intersects(coverQuartzFrame) } == true
        }
        let allAheadClear = windows[..<coverIndex].allSatisfy { record in
            rect(record).map { !$0.intersects(targetFrame) } == true
        }
        let coverInsideDisplay = displays.contains { record in
            guard let bounds = rect(record) else { return false }
            return contains(bounds, coverQuartzFrame)
        }
        let appKitOpaqueBlack = isOpaqueBlack(cover.backgroundColor)
        let coverAppKitFrame = CGRect(x: cover.frame.minX, y: cover.frame.minY,
                                      width: cover.frame.width, height: cover.frame.height)
        let expectedQuartzCover = targetFrame.insetBy(dx: -coverMargin, dy: -coverMargin)
        let convertedQuartzCover = appKitToQuartz(coverAppKitFrame, displays: displays)
        let appKitGeometryMatches = convertedQuartzCover.map { close($0, expectedQuartzCover) } == true
        let targetOnScreen = targetMatches[0]["on_screen"] as? Bool == true
        let coverOnScreen = coverMatches[0]["on_screen"] as? Bool == true
        let coverLayer = coverMatches[0]["layer"] as? Int
        let coverAlpha = (coverMatches[0]["alpha"] as? NSNumber)?.doubleValue ?? .nan
        let appKitVisible = cover.isVisible
        let appKitOpaque = cover.isOpaque
        let appKitAlpha = Double(cover.alphaValue)
        let adjacent = coverIndex + 1 == targetIndex
        let allTrue = targetOnScreen && coverOnScreen && coverInsideDisplay && adjacent
            && foregroundClear && allAheadClear && appKitVisible && appKitOpaque
            && appKitOpaqueBlack && appKitGeometryMatches && coverLayer == 0
            && coverAlpha.isFinite && abs(coverAlpha - 1) <= 0.001
            && abs(appKitAlpha - 1) <= 0.001
            && (targetMatches[0]["owner_pid"] as? Int) == Int(targetPID)
            && (coverMatches[0]["owner_pid"] as? Int) == Int(getpid())
            && (targetMatches[0]["layer"] as? Int) == 0
            && contains(coverQuartzFrame, targetFrame, clearance: minimumClearance)
        var result = desktop
        result["id"] = identifier
        result["ok"] = allTrue
        result["target_pid"] = Int(targetPID)
        result["target_window_id"] = Int(targetWindowID)
        result["cover_pid"] = Int(getpid())
        result["cover_window_id"] = Int(coverID)
        result["target_frame"] = rectangle(targetFrame)
        result["cover_frame"] = rectangle(coverQuartzFrame)
        result["evidence"] = [
            "target_on_screen": targetOnScreen,
            "cover_on_screen": coverOnScreen,
            "cover_inside_display": coverInsideDisplay,
            "cover_immediately_above_target": adjacent,
            "foreground_windows_ahead_and_disjoint": foregroundClear,
            "all_windows_ahead_of_cover_clear_of_target": allAheadClear,
            "cover_appkit_visible": appKitVisible,
            "cover_appkit_opaque": appKitOpaque,
            "cover_appkit_alpha": appKitAlpha,
            "cover_appkit_background_is_opaque_black": appKitOpaqueBlack,
            "cover_appkit_frame_matches_window_server": appKitGeometryMatches,
            "target_window_server_owner_pid": targetMatches[0]["owner_pid"] ?? NSNull(),
            "cover_window_server_owner_pid": coverMatches[0]["owner_pid"] ?? NSNull(),
            "target_window_server_layer": targetMatches[0]["layer"] ?? NSNull(),
            "cover_window_server_layer": coverMatches[0]["layer"] ?? NSNull(),
            "cover_window_server_alpha": coverAlpha,
            "minimum_measured_clearance": Double(minimumClearance),
            "measured_cover_clearance": Double(minimumEdgeClearance(coverQuartzFrame, around: targetFrame)),
        ] as [String: Any]
        if !allTrue { result["reason"] = "opaque_cover_window_server_proof_incomplete" }
        return result
    }

    private func preCoverGeometrySafe(_ report: [String: Any], targetFrame: CGRect) -> Bool {
        guard let windows = report["windows"] as? [[String: Any]],
              let displays = report["displays"] as? [[String: Any]],
              let targetWindowID,
              let targetIndex = windows.firstIndex(where: { ($0["window_id"] as? Int) == Int(targetWindowID) }),
              (windows[targetIndex]["owner_pid"] as? Int) == Int(targetPID ?? 0),
              (windows[targetIndex]["layer"] as? Int) == 0 else { return false }
        let expandedTarget = targetFrame.insetBy(dx: -coverMargin, dy: -coverMargin)
        guard displays.contains(where: { rect($0).map { contains($0, expandedTarget) } == true }) else { return false }
        let foregroundIndices = windows.indices.filter { (windows[$0]["owner_pid"] as? Int) == Int(foregroundPID ?? 0) }
        guard !foregroundIndices.isEmpty,
              foregroundIndices.allSatisfy({ $0 < targetIndex }),
              foregroundIndices.allSatisfy({ rect(windows[$0]).map { !$0.intersects(expandedTarget) } == true }) else {
            return false
        }
        return windows[..<targetIndex].allSatisfy { rect($0).map { !$0.intersects(targetFrame) } == true }
    }

    private func targetRecord(in report: [String: Any]) -> [String: Any]? {
        guard report["complete"] as? Bool == true,
              let windows = report["windows"] as? [[String: Any]],
              let targetPID, let targetWindowID else { return nil }
        let matches = windows.filter {
            ($0["window_id"] as? Int) == Int(targetWindowID)
                && ($0["owner_pid"] as? Int) == Int(targetPID)
                && ($0["layer"] as? Int) == 0
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func foregroundUnchanged(_ report: [String: Any]) -> Bool {
        guard let foregroundPID, let foregroundBundleID else { return false }
        return (report["frontmost_pid"] as? Int) == Int(foregroundPID)
            && (report["frontmost_bundle_id"] as? String) == foregroundBundleID
    }

    private func cursorUnchanged(_ report: [String: Any]) -> Bool {
        guard let expectedCursor, let info = report["cursor"] as? [String: Any],
              let x = (info["x"] as? NSNumber)?.doubleValue,
              let y = (info["y"] as? NSNumber)?.doubleValue else { return false }
        return abs(CGFloat(x) - expectedCursor.x) <= 0.5 && abs(CGFloat(y) - expectedCursor.y) <= 0.5
    }

    private func quartzToAppKit(_ quartz: CGRect, displays: [[String: Any]]) -> CGRect? {
        for display in displays {
            guard let qbounds = rect(display), contains(qbounds, quartz),
                  let appKitX = (display["appkit_x"] as? NSNumber)?.doubleValue,
                  let appKitY = (display["appkit_y"] as? NSNumber)?.doubleValue else { continue }
            let x = CGFloat(appKitX) + (quartz.minX - qbounds.minX)
            let y = CGFloat(appKitY) + qbounds.height - ((quartz.minY - qbounds.minY) + quartz.height)
            return CGRect(x: x, y: y, width: quartz.width, height: quartz.height)
        }
        return nil
    }

    private func appKitToQuartz(_ appKit: CGRect, displays: [[String: Any]]) -> CGRect? {
        for display in displays {
            guard let qbounds = rect(display),
                  let appKitX = (display["appkit_x"] as? NSNumber)?.doubleValue,
                  let appKitY = (display["appkit_y"] as? NSNumber)?.doubleValue,
                  let appKitWidth = (display["appkit_width"] as? NSNumber)?.doubleValue,
                  let appKitHeight = (display["appkit_height"] as? NSNumber)?.doubleValue else { continue }
            let appKitBounds = CGRect(x: appKitX, y: appKitY, width: appKitWidth, height: appKitHeight)
            guard appKitBounds.width.isFinite, appKitBounds.height.isFinite,
                  contains(appKitBounds, appKit) else { continue }
            let x = qbounds.minX + (appKit.minX - appKitBounds.minX)
            let y = qbounds.minY + qbounds.height - ((appKit.minY - appKitBounds.minY) + appKit.height)
            return CGRect(x: x, y: y, width: appKit.width, height: appKit.height)
        }
        return nil
    }

    private func isOpaqueBlack(_ color: NSColor?) -> Bool {
        guard let color = color?.usingColorSpace(.deviceRGB) else { return false }
        return color.alphaComponent >= 0.999 && color.redComponent <= 0.001
            && color.greenComponent <= 0.001 && color.blueComponent <= 0.001
    }

    private func minimumEdgeClearance(_ outer: CGRect, around inner: CGRect) -> CGFloat {
        min(inner.minX - outer.minX, inner.minY - outer.minY,
            outer.maxX - inner.maxX, outer.maxY - inner.maxY)
    }

    private func uncover(identifier: String) {
        coverWindow?.orderOut(nil)
        coverWindow?.close()
        coverWindow = nil
        pendingCoverID = nil
        pendingDeadline = nil
        clearTarget()
        write(["id": identifier, "ok": true, "action": "uncovered"])
    }

    private func clearTarget() {
        targetPID = nil
        targetWindowID = nil
        foregroundPID = nil
        foregroundBundleID = nil
        expectedCursor = nil
    }

    private func write(_ report: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(report),
              let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        try? data.write(to: resultURL, options: .atomic)
    }
}

private enum ScreenshotMarkerVerifier {
    private static let colors: [String: [Int]] = [
        "before": [18, 112, 170],
        "after": [223, 76, 29],
    ]

    static func report(marker: String, data: Data) -> [String: Any] {
        guard let expected = colors[marker],
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                                        | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return ["valid": false, "reason": "jpeg_decode_or_bitmap_creation_failed"]
        }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            return ["valid": false, "reason": "pixel_buffer_unavailable"]
        }
        let centerX, centerY: Int
        centerX = image.width / 2
        centerY = image.height / 2
        var sums = [Int](repeating: 0, count: 3)
        var count = 0
        for y in max(0, centerY - 4)..<min(image.height, centerY + 5) {
            for x in max(0, centerX - 4)..<min(image.width, centerX + 5) {
                let offset = y * image.width * 4 + x * 4
                for channel in 0..<3 { sums[channel] += Int(pixels[offset + channel]) }
                count += 1
            }
        }
        guard count > 0 else { return ["valid": false, "reason": "empty_center_sample"] }
        let actual = sums.map { $0 / count }
        let valid = zip(actual, expected).allSatisfy { abs($0 - $1) <= 34 }
        let reason: Any = valid ? NSNull() : "center_pixel_did_not_match_marker"
        return ["valid": valid, "marker": marker, "expected_rgb": expected,
                "sampled_rgb": actual, "sample_count": count,
                "pixel_size": ["width": image.width, "height": image.height],
                "reason": reason]
    }
}

@main
private enum ChromiumOcclusionCoverFixtureMain {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 2, arguments[1] == "--snapshot" {
            let report = DesktopSnapshot.report()
            emit(report)
            exit(report["complete"] as? Bool == true ? 0 : 1)
        }
        if arguments.count == 3, arguments[1] == "--verify-marker" {
            let report = ScreenshotMarkerVerifier.report(
                marker: arguments[2], data: FileHandle.standardInput.readDataToEndOfFile())
            emit(report)
            exit(report["valid"] as? Bool == true ? 0 : 1)
        }
        if arguments.count == 4, arguments[1] == "--serve" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = CoverServer(commandPath: arguments[2], resultPath: arguments[3])
            app.delegate = delegate
            app.run()
            return
        }
        FileHandle.standardError.write(Data("usage: --snapshot | --verify-marker before|after | --serve command.json result.json\n".utf8))
        exit(2)
    }
}
