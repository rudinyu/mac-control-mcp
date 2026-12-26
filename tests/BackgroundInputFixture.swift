import AppKit
import CoreGraphics
import CoreServices
import Darwin
import Foundation
import ImageIO

private func fixtureSRGBBitmap(from image: CGImage) -> NSBitmapImageRep? {
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                                    | CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return nil
    }
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let converted = context.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: converted)
}

private struct FixtureMarkerColor: Equatable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    var appKitColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    func distance(to other: FixtureMarkerColor) -> CGFloat {
        let redDelta = red - other.red
        let greenDelta = green - other.green
        let blueDelta = blue - other.blue
        return (redDelta * redDelta + greenDelta * greenDelta + blueDelta * blueDelta).squareRoot()
    }
}

private struct FixtureMarkerLayout {
    let origin: NSPoint
    let squareSize: CGFloat
    let gap: CGFloat

    var rowFrame: NSRect {
        NSRect(x: origin.x, y: origin.y,
               width: CGFloat(FixtureScreenshotMarker.markerCount) * squareSize
                    + CGFloat(FixtureScreenshotMarker.markerCount - 1) * gap,
               height: squareSize)
    }
}

private enum FixtureScreenshotMarker {
    static let markerCount = 10
    static let sampleTolerance: CGFloat = 0.36

    static func layout(compact: Bool) -> FixtureMarkerLayout {
        compact
            ? FixtureMarkerLayout(origin: NSPoint(x: 12, y: 102), squareSize: 10, gap: 3)
            : FixtureMarkerLayout(origin: NSPoint(x: 20, y: 216), squareSize: 18, gap: 6)
    }

    private static let palette: [FixtureMarkerColor] = [
        FixtureMarkerColor(red: 0.95, green: 0.08, blue: 0.10),
        FixtureMarkerColor(red: 1.00, green: 0.42, blue: 0.00),
        FixtureMarkerColor(red: 0.95, green: 0.78, blue: 0.05),
        FixtureMarkerColor(red: 0.05, green: 0.68, blue: 0.10),
        FixtureMarkerColor(red: 0.00, green: 0.75, blue: 0.90),
        FixtureMarkerColor(red: 0.04, green: 0.24, blue: 0.95),
        FixtureMarkerColor(red: 0.84, green: 0.08, blue: 0.75),
        FixtureMarkerColor(red: 0.42, green: 0.12, blue: 0.82)
    ]

    static var rowFrame: NSRect { layout(compact: false).rowFrame }

    static func orderedColors(for suffix: String, mutated: Bool = false) -> [FixtureMarkerColor] {
        let uuidColors = suffix.utf8.prefix(markerCount - 2).compactMap(hexNibble)
            .map { palette[$0 % palette.count] }
        let ordered = Array(palette.prefix(2)) + uuidColors
        guard mutated else { return ordered }
        return ordered.map { color in
            let index = palette.firstIndex(of: color) ?? 0
            return palette[(index + 1) % palette.count]
        }
    }

    static func diagnostic(imageData: Data, suffix: String, windowFrameWidth: Double,
                           windowFrameHeight: Double, expectedPixelWidth: Int,
                           expectedPixelHeight: Int, mutated: Bool = false,
                           compact: Bool = false) -> [String: Any] {
        var report: [String: Any] = [
            "image_byte_count": imageData.count,
            "expected_pixel_size": ["width": expectedPixelWidth, "height": expectedPixelHeight],
            "expected_window_points": ["width": windowFrameWidth, "height": windowFrameHeight],
            "expected_marker_squares": markerCount,
            "detected_marker_squares": 0,
            "sampled_squares": [],
            "sampling_color_space": "sRGB"
        ]
        guard isUUIDSuffix(suffix), windowFrameWidth.isFinite, windowFrameHeight.isFinite,
              windowFrameWidth > 0, windowFrameHeight > 0,
              expectedPixelWidth > 0, expectedPixelHeight > 0,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let contentType = CGImageSourceGetType(source) as String?,
              contentType == "public.png" || contentType == "public.jpeg",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            report["reason"] = "image_decode_or_metadata"
            report["valid"] = false
            return report
        }

        guard let bitmap = fixtureSRGBBitmap(from: image) else {
            report["reason"] = "srgb_conversion_failed"
            report["valid"] = false
            return report
        }
        report["actual_pixel_size"] = ["width": bitmap.pixelsWide, "height": bitmap.pixelsHigh]
        guard bitmap.pixelsWide == expectedPixelWidth, bitmap.pixelsHigh == expectedPixelHeight else {
            report["reason"] = "pixel_dimensions_mismatch"
            report["valid"] = false
            return report
        }
        let scaleX = Double(bitmap.pixelsWide) / windowFrameWidth
        let scaleY = Double(bitmap.pixelsHigh) / windowFrameHeight
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else {
            report["reason"] = "invalid_point_to_pixel_scale"
            report["valid"] = false
            return report
        }

        let colors = orderedColors(for: suffix, mutated: mutated)
        let markerLayout = layout(compact: compact)
        let tolerance = contentType == "public.jpeg" ? CGFloat(0.18) : sampleTolerance
        var matchedCount = 0
        var samples: [[String: Any]] = []
        for (index, expected) in colors.enumerated() {
            let centerX = Double(markerLayout.origin.x + CGFloat(index) * (markerLayout.squareSize + markerLayout.gap)
                                 + markerLayout.squareSize / 2)
            let centerY = Double(markerLayout.origin.y + markerLayout.squareSize / 2)
            let pixelX = Int((centerX * scaleX).rounded(.down))
            let pixelYFromBottom = Int((centerY * scaleY).rounded(.down))
            let pixelY = bitmap.pixelsHigh - 1 - pixelYFromBottom
            let expectedPaletteIndex = palette.firstIndex(of: expected) ?? -1
            guard pixelX >= 0, pixelX < bitmap.pixelsWide,
                  pixelY >= 0, pixelY < bitmap.pixelsHigh,
                  let color = bitmap.colorAt(x: pixelX, y: pixelY)?.usingColorSpace(NSColorSpace.sRGB) else {
                samples.append(["index": index, "pixel_x": pixelX, "pixel_y": pixelY,
                                "expected_palette_index": expectedPaletteIndex, "in_bounds": false,
                                "matched": false])
                continue
            }

            let actual = FixtureMarkerColor(red: color.redComponent, green: color.greenComponent,
                                            blue: color.blueComponent)
            let nearest = palette.enumerated().min {
                actual.distance(to: $0.element) < actual.distance(to: $1.element)
            }
            let distance = actual.distance(to: expected)
            let matched = nearest?.element == expected && distance <= tolerance
            if matched { matchedCount += 1 }
            samples.append(["index": index, "pixel_x": pixelX, "pixel_y": pixelY,
                            "expected_palette_index": expectedPaletteIndex,
                            "nearest_palette_index": nearest?.offset ?? -1,
                            "actual_rgb_bin": [Int((actual.red * 10).rounded()),
                                               Int((actual.green * 10).rounded()),
                                               Int((actual.blue * 10).rounded())],
                            "distance": Double(distance), "matched": matched])
        }
        report["detected_marker_squares"] = matchedCount
        report["sampled_squares"] = samples
        report["valid"] = matchedCount == markerCount
        if matchedCount != markerCount { report["reason"] = "randomized_marker_color_mismatch" }
        return report
    }

    private static func isUUIDSuffix(_ suffix: String) -> Bool {
        let bytes = Array(suffix.utf8)
        return bytes.count == 32 && bytes.allSatisfy { hexNibble($0) != nil }
    }

    private static func hexNibble(_ byte: UInt8) -> Int? {
        switch byte {
        case 48...57: return Int(byte - 48)
        case 65...70: return Int(byte - 65 + 10)
        case 97...102: return Int(byte - 97 + 10)
        default: return nil
        }
    }
}

private struct FixtureBadgeSample {
    let visible: Bool
    let tolerance: CGFloat
    let distance: CGFloat
    let expectedPixel: (x: Int, y: Int)
    let closestPixel: (x: Int, y: Int)
    let actualColor: FixtureMarkerColor

    var diagnostic: [String: Any] {
        ["visible": visible, "tolerance": Double(tolerance), "distance": Double(distance),
         "expected_pixel": ["x": expectedPixel.x, "y": expectedPixel.y],
         "closest_pixel": ["x": closestPixel.x, "y": closestPixel.y],
         "actual_rgb_bin": [Int((actualColor.red * 255).rounded()),
                            Int((actualColor.green * 255).rounded()),
                            Int((actualColor.blue * 255).rounded())]
        ]
    }
}

private enum FixtureMouseTarget {
    static let size = NSSize(width: 234, height: 64)
    static let startingColor = FixtureMarkerColor(red: 0.94, green: 0.16, blue: 0.52)
    static let clickedColor = FixtureMarkerColor(red: 0.02, green: 0.78, blue: 0.64)
    static let textColor = FixtureMarkerColor(red: 0.92, green: 0.94, blue: 0.20)
    static let enterColor = FixtureMarkerColor(red: 0.98, green: 0.16, blue: 0.92)
    static let focusLineColor = FixtureMarkerColor(red: 1, green: 1, blue: 1)
    static let sampleTolerance: CGFloat = 0.16

    static func frame(for suffix: String) -> NSRect {
        let hash = suffix.utf8.prefix(8).reduce(UInt64(0)) { ($0 &* 33) &+ UInt64($1) }
        let x = 18 + CGFloat(hash % 255)
        let y = 56 + CGFloat((hash / 257) % 8)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    static func inspect(png: Data) -> (x: Double, y: Double, width: Double, height: Double,
                                       clicked: Bool, textVisible: Bool, enterVisible: Bool,
                                       textSample: FixtureBadgeSample?, enterSample: FixtureBadgeSample?,
                                       focusLineSample: FixtureBadgeSample?,
                                       scaleX: Double, scaleY: Double,
                                       bounds: (minX: Int, minY: Int, maxX: Int, maxY: Int))? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let contentType = CGImageSourceGetType(source) as String?,
              contentType == "public.png" || contentType == "public.jpeg",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        guard let bitmap = fixtureSRGBBitmap(from: image) else { return nil }
        guard bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { return nil }
        // After color-managed sRGB conversion, the 0.9-quality JPEG retains target fills within
        // this bound. A broad JPEG threshold also classifies cyan UUID swatches as the clicked
        // teal target and merges unrelated parts of the window into one false component.
        let tolerance: CGFloat = contentType == "public.jpeg" ? 0.12 : sampleTolerance
        // Badge sampling is constrained to a 3×3 pixel patch around each known interior point.
        // The separate magenta Enter badge measures a 0.151 sRGB distance in the recorded JPEG.
        let badgeTolerance: CGFloat = contentType == "public.jpeg" ? 0.18 : sampleTolerance

        var bounds: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
        var clicked = false
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(NSColorSpace.sRGB) else { continue }
                let actual = FixtureMarkerColor(red: color.redComponent, green: color.greenComponent,
                                                blue: color.blueComponent)
                if actual.distance(to: startingColor) <= tolerance {
                    if let old = bounds {
                        bounds = (min(old.minX, x), min(old.minY, y), max(old.maxX, x), max(old.maxY, y))
                    } else {
                        bounds = (x, y, x, y)
                    }
                } else if actual.distance(to: clickedColor) <= tolerance {
                    clicked = true
                    if let old = bounds {
                        bounds = (min(old.minX, x), min(old.minY, y), max(old.maxX, x), max(old.maxY, y))
                    } else {
                        bounds = (x, y, x, y)
                    }
                }
            }
        }
        guard let bounds, bounds.maxX - bounds.minX >= 40, bounds.maxY - bounds.minY >= 12 else { return nil }
        let targetPixelWidth = bounds.maxX - bounds.minX + 1
        let targetPixelHeight = bounds.maxY - bounds.minY + 1
        let scaleX = CGFloat(targetPixelWidth) / size.width
        let scaleY = CGFloat(targetPixelHeight) / size.height
        let scale = max(scaleX, scaleY)
        guard scaleX.isFinite, scaleY.isFinite, scale >= 0.5, scale <= 4,
              abs(scaleX - scaleY) <= max(0.05, scale * 0.12) else {
            return nil
        }
        let textSample = badgeColorSample(textColor, at: NSPoint(x: size.width - 23.5, y: 29.5),
                                          targetBounds: bounds, bitmap: bitmap, tolerance: badgeTolerance)
        let enterSample = badgeColorSample(enterColor, at: NSPoint(x: size.width - 9.5, y: 29.5),
                                           targetBounds: bounds, bitmap: bitmap, tolerance: badgeTolerance)
        let focusLineSample = badgeColorSample(
            focusLineColor, at: NSPoint(x: size.width - 47, y: 31),
            targetBounds: bounds, bitmap: bitmap, tolerance: badgeTolerance)
        return (Double(bounds.minX + bounds.maxX + 1) / 2,
                Double(bounds.minY + bounds.maxY + 1) / 2,
                Double(bounds.maxX - bounds.minX + 1), Double(bounds.maxY - bounds.minY + 1),
                clicked, textSample?.visible ?? false, enterSample?.visible ?? false,
                textSample, enterSample, focusLineSample, Double(scaleX), Double(scaleY), bounds)
    }

    private static func badgeColorSample(_ expected: FixtureMarkerColor, at point: NSPoint,
                                         targetBounds: (minX: Int, minY: Int, maxX: Int, maxY: Int),
                                         bitmap: NSBitmapImageRep, tolerance: CGFloat) -> FixtureBadgeSample? {
        let targetPixelWidth = targetBounds.maxX - targetBounds.minX + 1
        let targetPixelHeight = targetBounds.maxY - targetBounds.minY + 1
        guard targetPixelWidth > 0, targetPixelHeight > 0 else { return nil }
        let scaleX = CGFloat(targetPixelWidth) / size.width
        let scaleY = CGFloat(targetPixelHeight) / size.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return nil }

        let centerX = targetBounds.minX + Int((point.x * scaleX).rounded(.down))
        let centerY = targetBounds.maxY - Int((point.y * scaleY).rounded(.down))
        // The badges are solid 9×9 point rectangles. Sampling only a tiny interior patch around
        // each scaled center avoids matching similarly colored UUID palette swatches elsewhere.
        let radiusX = max(1, Int(scaleX.rounded(.down)))
        let radiusY = max(1, Int(scaleY.rounded(.down)))
        var closest: (point: (x: Int, y: Int), color: FixtureMarkerColor, distance: CGFloat)?
        for y in (centerY - radiusY)...(centerY + radiusY) {
            for x in (centerX - radiusX)...(centerX + radiusX) {
                guard x >= targetBounds.minX, x <= targetBounds.maxX,
                      y >= targetBounds.minY, y <= targetBounds.maxY,
                      let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(NSColorSpace.sRGB) else {
                    continue
                }
                let actual = FixtureMarkerColor(red: color.redComponent, green: color.greenComponent,
                                                blue: color.blueComponent)
                let distance = actual.distance(to: expected)
                if closest == nil || distance < closest!.distance {
                    closest = ((x, y), actual, distance)
                }
            }
        }
        guard let closest else { return nil }
        return FixtureBadgeSample(visible: closest.distance <= tolerance, tolerance: tolerance,
                                  distance: closest.distance, expectedPixel: (centerX, centerY),
                                  closestPixel: closest.point, actualColor: closest.color)
    }
}

private final class FixtureMarkerView: NSView {
    private(set) var colors: [FixtureMarkerColor]
    private let markerLayout: FixtureMarkerLayout

    init(colors: [FixtureMarkerColor], compact: Bool = false) {
        let layout = FixtureScreenshotMarker.layout(compact: compact)
        self.colors = colors
        self.markerLayout = layout
        super.init(frame: layout.rowFrame)
    }

    required init?(coder: NSCoder) { nil }

    func update(colors: [FixtureMarkerColor]) {
        self.colors = colors
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, color) in colors.enumerated() {
            let square = NSRect(x: CGFloat(index) * (markerLayout.squareSize + markerLayout.gap),
                                y: 0, width: markerLayout.squareSize, height: markerLayout.squareSize)
            color.appKitColor.setFill()
            NSBezierPath(rect: square).fill()
        }
    }
}

private enum FixtureFocusVisualScenario: String, CaseIterable {
    case focusedBlinking = "focused_blinking"
    case unfocusedStatic = "unfocused_static"
    case unfocusedBlinking = "unfocused_blinking"

    var blinks: Bool {
        self != .unfocusedStatic
    }

    var targetIsFirstResponder: Bool {
        self == .focusedBlinking
    }

    static let phaseTimesSeconds: [Double] = [0, 0.25, 0.5, 0.75]

    var expectedPixelSeries: [Bool] {
        Self.phaseTimesSeconds.indices.map { index in
            blinks ? index.isMultiple(of: 2) : true
        }
    }

    static func contractReport() -> [String: Any] {
        let scenarios = Dictionary(uniqueKeysWithValues: allCases.map { scenario in
            (scenario.rawValue, [
                "line_pixel_series": scenario.expectedPixelSeries,
                "first_responder_is_target": scenario.targetIsFirstResponder,
                // The test window stays behind the preflighted foreground app in all three modes.
                "window_is_key": false,
                "blinks": scenario.blinks
            ] as [String: Any])
        })
        let focused = focusedBlinking.expectedPixelSeries
        let unfocused = unfocusedBlinking.expectedPixelSeries
        return [
            "phase_times_seconds": phaseTimesSeconds,
            "scenarios": scenarios,
            "same_pixel_changes_with_different_focus_truth": focused == unfocused
                && focusedBlinking.targetIsFirstResponder != unfocusedBlinking.targetIsFirstResponder,
            "receipt_ground_truth_fields": [
                "first_responder_is_target", "window_is_key", "mouse_down_count",
                "mouse_up_count", "click_count", "mouse_down_modifier_masks",
                "mouse_up_modifier_masks", "receiver_mouse_gesture_events",
                "mouse_hold_durations_seconds", "receiver_key_down_count",
                "receiver_key_up_count", "receiver_key_hold_durations",
                "text_input_event_count", "text", "initial_responder_set_request_succeeded"
            ]
        ]
    }
}

private final class FixtureMouseTargetView: NSView {
    private let receiptURL: URL
    private let expectedTargetFrame: NSRect
    private let enterVisualDelayMilliseconds: Int
    private let accessibilityWindowsExposedCount: Int
    private let focusVisualScenario: FixtureFocusVisualScenario?
    private var focusLineTimer: Timer?
    private var focusLineVisible = true
    private var initialResponderSetRequestSucceeded: Bool?
    private var mouseDownCount = 0
    private var mouseUpCount = 0
    private var clickCount = 0
    private var mouseDownModifierMasks: [Int] = []
    private var mouseUpModifierMasks: [Int] = []
    private var receiverMouseGestureEvents: [[String: Any]] = []
    private var mouseHoldDurationsSeconds: [Double] = []
    private var mouseDownReceiverUptime: Double?
    private var scrollWheelCount = 0
    private var scrollWheelEvents: [[String: Any]] = []
    private var enterCount = 0
    private var visibleEnterCount = 0
    private var enteredText = ""
    private var receiverKeyDownCount = 0
    private var receiverKeyUpCount = 0
    private var textInputEventCount = 0
    private var receiverKeyDownUptimes: [UInt16: Double] = [:]
    private var receiverKeyDownEventTimestamps: [UInt16: Double] = [:]
    private var receiverKeyHoldDurations: [[String: Any]] = []
    private var awaitingMouseUp = false
    private var observedMouseEvents: [[String: Any]] = []
    private var observedKeyboardEvents: [[String: Any]] = []
    private var hitTestIsTarget: Bool?
    private var hitTestResultClass: String?
    private var lifecycleCounts: [String: Int] = [:]
    private var lifecycleNotifications: [[String: Any]] = []
    private var nativeToggleCenterWindow: [String: Double]?
    private var nativeToggleActionCount = 0
    private var nativeToggleActionState: Bool?
    private var nativeToggleActionWindowIsKey: Bool?
    private var nativeToggleActionAppIsActive: Bool?

    init(frame: NSRect, receiptURL: URL, suffix: String, axOpaque: Bool,
         enterVisualDelayMilliseconds: Int = 0,
         focusVisualScenario: FixtureFocusVisualScenario? = nil) {
        self.receiptURL = receiptURL
        self.expectedTargetFrame = frame
        self.enterVisualDelayMilliseconds = enterVisualDelayMilliseconds
        self.accessibilityWindowsExposedCount = axOpaque ? 0 : 1
        self.focusVisualScenario = focusVisualScenario
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Codex fixture visual input \(suffix)")
        writeReceipt()
        if focusVisualScenario?.blinks == true {
            focusLineTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.focusLineVisible.toggle()
                self.needsDisplay = true
                self.writeReceipt()
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let color = clickCount > 0 ? FixtureMouseTarget.clickedColor : FixtureMouseTarget.startingColor
        color.appKitColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        NSColor.white.setFill()
        let title = clickCount > 0 ? "CLICK RECEIVED" : "CLICK TARGET"
        (title as NSString).draw(at: NSPoint(x: 10, y: 43),
                                 withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .bold),
                                                  .foregroundColor: NSColor.white])
        let focusText = "FOCUS TEXT: \(enteredText.isEmpty ? "READY" : enteredText)"
        (focusText as NSString).draw(at: NSPoint(x: 10, y: 23),
                                     withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium),
                                                      .foregroundColor: NSColor.white])
        ("ENTER: \(visibleEnterCount)" as NSString).draw(at: NSPoint(x: 10, y: 6),
                                                  withAttributes: [.font: NSFont.systemFont(ofSize: 11),
                                                                   .foregroundColor: NSColor.white])
        if !enteredText.isEmpty {
            FixtureMouseTarget.textColor.appKitColor.setFill()
            NSBezierPath(rect: NSRect(x: bounds.width - 28, y: 25, width: 9, height: 9)).fill()
        }
        if visibleEnterCount > 0 {
            FixtureMouseTarget.enterColor.appKitColor.setFill()
            NSBezierPath(rect: NSRect(x: bounds.width - 14, y: 25, width: 9, height: 9)).fill()
        }
        if focusVisualScenario != nil, focusLineVisible {
            NSColor.white.setFill()
            NSBezierPath(rect: NSRect(x: bounds.width - 48, y: 21, width: 2, height: 20)).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let receiverUptime = ProcessInfo.processInfo.systemUptime
        mouseDownCount += 1
        mouseDownModifierMasks.append(Int(event.modifierFlags.rawValue))
        awaitingMouseUp = true
        mouseDownReceiverUptime = receiverUptime
        recordMouseGestureEvent(event, type: "leftMouseDown", receiverUptime: receiverUptime)
        _ = window?.makeFirstResponder(self)
        writeReceipt()
    }

    override func mouseDragged(with event: NSEvent) {
        recordMouseGestureEvent(event, type: "leftMouseDragged")
        writeReceipt()
    }

    override func mouseUp(with event: NSEvent) {
        guard awaitingMouseUp else { return }
        let receiverUptime = ProcessInfo.processInfo.systemUptime
        awaitingMouseUp = false
        mouseUpCount += 1
        mouseUpModifierMasks.append(Int(event.modifierFlags.rawValue))
        if let mouseDownReceiverUptime {
            mouseHoldDurationsSeconds.append(receiverUptime - mouseDownReceiverUptime)
        }
        mouseDownReceiverUptime = nil
        recordMouseGestureEvent(event, type: "leftMouseUp", receiverUptime: receiverUptime)
        clickCount += 1
        needsDisplay = true
        _ = window?.makeFirstResponder(self)
        writeReceipt()
    }

    override func scrollWheel(with event: NSEvent) {
        scrollWheelCount += 1
        let point = event.locationInWindow
        scrollWheelEvents.append([
            "window_number": event.windowNumber,
            "scrolling_delta_y": Double(event.scrollingDeltaY),
            "scrolling_delta_x": Double(event.scrollingDeltaX),
            "delta_y": Double(event.deltaY),
            "delta_x": Double(event.deltaX),
            "has_precise_scrolling_deltas": event.hasPreciseScrollingDeltas,
            "window_local_x": point.x,
            "window_local_y": point.y
        ])
        if scrollWheelEvents.count > 16 { scrollWheelEvents.removeFirst() }
        writeReceipt()
    }

    override func keyDown(with event: NSEvent) {
        let receiverUptime = ProcessInfo.processInfo.systemUptime
        receiverKeyDownCount += 1
        if receiverKeyDownUptimes[event.keyCode] == nil {
            receiverKeyDownUptimes[event.keyCode] = receiverUptime
            receiverKeyDownEventTimestamps[event.keyCode] = event.timestamp
        }
        if event.keyCode == 36 || event.keyCode == 76 || event.characters?.contains("\r") == true {
            enterCount += 1
            let receivedEnterCount = enterCount
            if enterVisualDelayMilliseconds == 0 {
                visibleEnterCount = receivedEnterCount
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(enterVisualDelayMilliseconds)) { [weak self] in
                    guard let self else { return }
                    self.visibleEnterCount = max(self.visibleEnterCount, receivedEnterCount)
                    self.needsDisplay = true
                }
            }
        } else if let characters = event.characters, !characters.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) }) {
            enteredText.append(characters)
            textInputEventCount += 1
        }
        needsDisplay = true
        writeReceipt()
    }

    override func keyUp(with event: NSEvent) {
        let receiverUptime = ProcessInfo.processInfo.systemUptime
        receiverKeyUpCount += 1
        if let keyDownReceiverUptime = receiverKeyDownUptimes.removeValue(forKey: event.keyCode) {
            let keyDownEventTimestamp = receiverKeyDownEventTimestamps.removeValue(forKey: event.keyCode)
            receiverKeyHoldDurations.append([
                "key_code": Int(event.keyCode),
                "key_down_event_timestamp_seconds": keyDownEventTimestamp as Any? ?? NSNull(),
                "key_up_event_timestamp_seconds": event.timestamp,
                "key_down_receiver_uptime_seconds": keyDownReceiverUptime,
                "key_up_receiver_uptime_seconds": receiverUptime,
                "duration_seconds": receiverUptime - keyDownReceiverUptime
            ])
            if receiverKeyHoldDurations.count > 32 { receiverKeyHoldDurations.removeFirst() }
        }
        writeReceipt()
    }

    /// The two events that make a window key before a SkyLight click have no position. JSON cannot hold a NaN, and
    /// one of them in the lists below would stop every later receipt from being written.
    private static func coordinate(_ value: CGFloat) -> Any { value.isFinite ? Double(value) : NSNull() }

    private func recordMouseGestureEvent(_ event: NSEvent, type: String,
                                         receiverUptime: Double = ProcessInfo.processInfo.systemUptime) {
        let point = event.locationInWindow
        receiverMouseGestureEvents.append([
            "type": type,
            "window_number": event.windowNumber,
            "window_local_x": Self.coordinate(point.x),
            "window_local_y": Self.coordinate(point.y),
            "event_timestamp_seconds": event.timestamp,
            "receiver_uptime_seconds": receiverUptime
        ])
        if receiverMouseGestureEvents.count > 128 { receiverMouseGestureEvents.removeFirst() }
    }

    func recordObservedInputEvent(_ event: NSEvent) {
        let name: String
        switch event.type {
        case .leftMouseDown: name = "leftMouseDown"
        case .leftMouseUp: name = "leftMouseUp"
        case .keyDown: name = "keyDown"
        case .keyUp: name = "keyUp"
        default: return
        }
        if event.type == .leftMouseDown || event.type == .leftMouseUp {
            let point = event.locationInWindow
            observedMouseEvents.append([
                "type": name,
                "window_number": event.windowNumber,
                "window_local_x": Self.coordinate(point.x),
                "window_local_y": Self.coordinate(point.y),
                "event_timestamp_seconds": event.timestamp
            ])
            if observedMouseEvents.count > 64 { observedMouseEvents.removeFirst() }
        } else {
            let characters = event.characters
            observedKeyboardEvents.append([
                "type": name,
                "window_number": event.windowNumber,
                "characters": characters ?? "",
                "characters_length": characters?.utf16.count ?? 0,
                "key_code": Int(event.keyCode),
                "event_timestamp_seconds": event.timestamp,
                "receiver_uptime_seconds": ProcessInfo.processInfo.systemUptime
            ])
            if observedKeyboardEvents.count > 32 { observedKeyboardEvents.removeFirst() }
        }
        writeReceipt()
    }

    func refreshReceipt() { writeReceipt() }

    func recordInitialResponderSetRequest(_ succeeded: Bool) {
        initialResponderSetRequestSucceeded = succeeded
        writeReceipt()
    }

    func recordHitTestIdentity(_ view: NSView?) {
        hitTestIsTarget = view === self
        hitTestResultClass = view.map { NSStringFromClass(type(of: $0)) }
        writeReceipt()
    }

    func recordNativeToggleCenterWindow(_ point: NSPoint) {
        nativeToggleCenterWindow = ["x": Double(point.x), "y": Double(point.y)]
        writeReceipt()
    }

    func recordNativeToggleAction(isOn: Bool, windowIsKey: Bool, appIsActive: Bool) {
        nativeToggleActionCount += 1
        nativeToggleActionState = isOn
        nativeToggleActionWindowIsKey = windowIsKey
        nativeToggleActionAppIsActive = appIsActive
        writeReceipt()
    }

    func recordLifecycleNotification(_ name: String) {
        let count = (lifecycleCounts[name] ?? 0) + 1
        lifecycleCounts[name] = count
        lifecycleNotifications.append([
            "name": name,
            "count": count,
            "uptime": ProcessInfo.processInfo.systemUptime,
            "app_is_active": NSApplication.shared.isActive,
            "window_exists": window != nil,
            "window_is_key": window?.isKeyWindow ?? false,
            "first_responder_exists": window?.firstResponder != nil,
            "first_responder_is_target": window?.firstResponder === self
        ])
        if lifecycleNotifications.count > 32 { lifecycleNotifications.removeFirst() }
        writeReceipt()
    }

    private func writeReceipt() {
        let windowRect = convert(bounds, to: nil)
        let receipt: [String: Any] = [
            "mouse_down_count": mouseDownCount,
            "mouse_up_count": mouseUpCount,
            "click_count": clickCount,
            "mouse_down_modifier_masks": mouseDownModifierMasks,
            "mouse_up_modifier_masks": mouseUpModifierMasks,
            "receiver_mouse_gesture_events": receiverMouseGestureEvents,
            "receiver_mouse_gesture_event_count": receiverMouseGestureEvents.count,
            "mouse_hold_durations_seconds": mouseHoldDurationsSeconds,
            "mouse_hold_duration_count": mouseHoldDurationsSeconds.count,
            "scroll_wheel_count": scrollWheelCount,
            "scroll_wheel_events": scrollWheelEvents,
            "text": enteredText,
            "receiver_key_down_count": receiverKeyDownCount,
            "receiver_key_up_count": receiverKeyUpCount,
            "receiver_held_key_codes": receiverKeyDownUptimes.keys.sorted().map(Int.init),
            "receiver_key_hold_durations": receiverKeyHoldDurations,
            "receiver_key_hold_duration_count": receiverKeyHoldDurations.count,
            "text_input_event_count": textInputEventCount,
            "mouse_button_is_down": awaitingMouseUp,
            "enter_count": enterCount,
            "focused": window?.firstResponder === self,
            "expected_target_rect_content": ["x": expectedTargetFrame.minX, "y": expectedTargetFrame.minY,
                                             "width": expectedTargetFrame.width, "height": expectedTargetFrame.height],
            "expected_target_rect_window": ["x": windowRect.minX, "y": windowRect.minY,
                                            "width": windowRect.width, "height": windowRect.height],
            "native_toggle_center_window": nativeToggleCenterWindow as Any? ?? NSNull(),
            "native_toggle_action_count": nativeToggleActionCount,
            "native_toggle_action_state": nativeToggleActionState as Any? ?? NSNull(),
            "native_toggle_action_window_is_key": nativeToggleActionWindowIsKey as Any? ?? NSNull(),
            "native_toggle_action_app_is_active": nativeToggleActionAppIsActive as Any? ?? NSNull(),
            "fixture_window_number": window?.windowNumber ?? 0,
            "window_is_visible": window?.isVisible ?? false,
            "window_is_on_active_space": window?.isOnActiveSpace ?? false,
            "observed_mouse_events": observedMouseEvents,
            "observed_keyboard_events": observedKeyboardEvents,
            "lifecycle_counts": lifecycleCounts,
            "lifecycle_notifications": lifecycleNotifications,
            "app_is_active": NSApplication.shared.isActive,
            "window_exists": window != nil,
            "window_is_key": window?.isKeyWindow ?? false,
            "first_responder_exists": window?.firstResponder != nil,
            "first_responder_is_target": window?.firstResponder === self,
            "initial_responder_set_request_succeeded": initialResponderSetRequestSucceeded as Any? ?? NSNull(),
            "focus_line_scenario": focusVisualScenario?.rawValue as Any? ?? NSNull(),
            "focus_line_visible": focusVisualScenario.map { _ in focusLineVisible as Any } ?? NSNull(),
            "hit_test_is_target": hitTestIsTarget as Any? ?? NSNull(),
            "hit_test_result_class": hitTestResultClass as Any? ?? NSNull(),
            "ax_opaque": accessibilityWindowsExposedCount == 0,
            "accessibility_windows_exposed_count": accessibilityWindowsExposedCount
        ]
        guard JSONSerialization.isValidJSONObject(receipt),
              let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) else {
            NSLog("The fixture receipt is not valid JSON and was not written.")
            return
        }
        try? data.write(to: receiptURL, options: .atomic)
    }
}

private enum FixtureOcclusionSafetyCheck {
    case ready
    case covered(FixtureOcclusionCoverProof)
    case pending(String)
    case refused(String)
}

private enum FixtureOcclusionCoverGeometry {
    static let requestedMargin: CGFloat = 2
    static let minimumMeasuredClearance: CGFloat = 1

    static func expanded(_ frame: CGRect) -> CGRect {
        frame.insetBy(dx: -requestedMargin, dy: -requestedMargin)
    }

    static func contains(_ outer: CGRect, _ inner: CGRect) -> Bool {
        outer.minX <= inner.minX && outer.minY <= inner.minY
            && outer.maxX >= inner.maxX && outer.maxY >= inner.maxY
    }

    static func hasMinimumClearance(_ outer: CGRect, around inner: CGRect) -> Bool {
        outer.minX <= inner.minX - minimumMeasuredClearance
            && outer.minY <= inner.minY - minimumMeasuredClearance
            && outer.maxX >= inner.maxX + minimumMeasuredClearance
            && outer.maxY >= inner.maxY + minimumMeasuredClearance
    }
}

private struct FixtureOcclusionCoverProof {
    let fixturePID: Int32
    let targetWindowID: Int
    let targetOwnerPID: Int32
    let targetLayer: Int
    let targetOnScreen: Bool
    let targetFrame: CGRect
    let coverWindowID: Int
    let coverOwnerPID: Int32
    let coverLayer: Int
    let coverOnScreen: Bool
    let coverWindowServerAlpha: Double
    let coverFrame: CGRect
    let coverInsideDisplay: Bool
    let coverIndex: Int
    let targetIndex: Int
    let foregroundWindowsAheadAndDisjoint: Bool
    let targetAppKitOcclusionVisible: Bool
    let coverAppKitVisible: Bool
    let coverAppKitOpaque: Bool
    let coverAppKitAlphaValue: Double
    let coverBackgroundIsOpaqueBlack: Bool

    private var measuredClearance: Double {
        let clearances = [
            targetFrame.minX - coverFrame.minX,
            targetFrame.minY - coverFrame.minY,
            coverFrame.maxX - targetFrame.maxX,
            coverFrame.maxY - targetFrame.maxY
        ]
        return Double(clearances.min() ?? -.infinity)
    }

    var refusalReason: String? {
        guard fixturePID > 0, targetWindowID > 0, coverWindowID > 0,
              targetWindowID != coverWindowID,
              targetOwnerPID == fixturePID, coverOwnerPID == fixturePID else {
            return "cover_window_identity_changed"
        }
        guard targetOnScreen, coverOnScreen else { return "cover_or_target_not_on_screen" }
        guard targetLayer == 0, coverLayer == 0 else { return "fixture_window_layer_changed" }
        guard coverWindowServerAlpha.isFinite,
              abs(coverWindowServerAlpha - 1) <= 0.001 else { return "cover_window_server_alpha_not_opaque" }
        guard FixtureOcclusionCoverGeometry.hasMinimumClearance(coverFrame, around: targetFrame) else {
            return "cover_quartz_frame_does_not_contain_target"
        }
        guard coverInsideDisplay else { return "cover_quartz_frame_outside_display" }
        guard coverIndex + 1 == targetIndex else { return "cover_not_immediately_above_target" }
        guard foregroundWindowsAheadAndDisjoint else { return "foreground_window_overlap_or_order_changed" }
        guard coverAppKitVisible else { return "cover_not_visible" }
        guard coverAppKitOpaque else { return "cover_not_opaque" }
        guard coverAppKitAlphaValue.isFinite,
              abs(coverAppKitAlphaValue - 1) <= 0.001 else { return "cover_appkit_alpha_not_opaque" }
        guard coverBackgroundIsOpaqueBlack else { return "cover_background_not_opaque_black" }
        // AppKit's target occlusion flag may remain stale after the WindowServer cover is ordered.
        // It is reported as an observation, but never participates in the cover proof.
        return nil
    }

    var report: [String: Any] {
        [
            "target_window_id": targetWindowID,
            "target_window_server_owner_pid": Int(targetOwnerPID),
            "target_window_server_layer": targetLayer,
            "target_window_server_on_screen": targetOnScreen,
            "target_window_server_frame": Self.frameJSON(targetFrame),
            "cover_window_id": coverWindowID,
            "cover_window_server_owner_pid": Int(coverOwnerPID),
            "cover_window_server_layer": coverLayer,
            "cover_window_server_on_screen": coverOnScreen,
            "cover_window_server_alpha": coverWindowServerAlpha,
            "cover_window_server_frame": Self.frameJSON(coverFrame),
            "cover_inside_display": coverInsideDisplay,
            "cover_immediately_above_target": coverIndex + 1 == targetIndex,
            "foreground_windows_ahead_and_disjoint": foregroundWindowsAheadAndDisjoint,
            "measured_cover_clearance": measuredClearance,
            "minimum_measured_clearance": Double(FixtureOcclusionCoverGeometry.minimumMeasuredClearance),
            "target_appkit_occlusion_visible": targetAppKitOcclusionVisible,
            "cover_appkit_is_visible": coverAppKitVisible,
            "cover_appkit_is_opaque": coverAppKitOpaque,
            "cover_appkit_alpha_value": coverAppKitAlphaValue,
            "cover_appkit_background_is_opaque_black": coverBackgroundIsOpaqueBlack
        ]
    }

    private static func frameJSON(_ rect: CGRect) -> [String: Double] {
        ["x": Double(rect.minX), "y": Double(rect.minY),
         "width": Double(rect.width), "height": Double(rect.height)]
    }

    static func isOpaqueBlack(_ color: NSColor?) -> Bool {
        guard let rgb = color?.usingColorSpace(.deviceRGB) else { return false }
        return abs(rgb.redComponent) <= 0.001
            && abs(rgb.greenComponent) <= 0.001
            && abs(rgb.blueComponent) <= 0.001
            && abs(rgb.alphaComponent - 1) <= 0.001
    }

    static func contractReport() -> [String: Any] {
        func proof(targetAppKitOcclusionVisible: Bool = true,
                   coverAppKitVisible: Bool = true,
                   coverOnScreen: Bool = true,
                   coverWindowServerAlpha: Double = 1,
                   coverAppKitOpaque: Bool = true,
                   coverAppKitAlphaValue: Double = 1,
                   coverBackgroundIsOpaqueBlack: Bool = true,
                   coverIndex: Int = 1,
                   coverFrame: CGRect = CGRect(x: 199, y: 199, width: 222, height: 182)) -> FixtureOcclusionCoverProof {
            FixtureOcclusionCoverProof(
                fixturePID: 200,
                targetWindowID: 2, targetOwnerPID: 200, targetLayer: 0,
                targetOnScreen: true, targetFrame: CGRect(x: 200, y: 200, width: 220, height: 180),
                coverWindowID: 4, coverOwnerPID: 200, coverLayer: 0,
                coverOnScreen: coverOnScreen, coverWindowServerAlpha: coverWindowServerAlpha,
                coverFrame: coverFrame,
                coverInsideDisplay: true, coverIndex: coverIndex, targetIndex: 2,
                foregroundWindowsAheadAndDisjoint: true,
                targetAppKitOcclusionVisible: targetAppKitOcclusionVisible,
                coverAppKitVisible: coverAppKitVisible, coverAppKitOpaque: coverAppKitOpaque,
                coverAppKitAlphaValue: coverAppKitAlphaValue,
                coverBackgroundIsOpaqueBlack: coverBackgroundIsOpaqueBlack)
        }

        let staleVisible = proof(targetAppKitOcclusionVisible: true)
        return [
            "authoritative_cover_accepted_when_appkit_reports_visible":
                staleVisible.refusalReason == nil && staleVisible.targetAppKitOcclusionVisible,
            "invisible_cover_rejected": proof(coverAppKitVisible: false).refusalReason != nil,
            "window_server_off_screen_cover_rejected": proof(coverOnScreen: false).refusalReason != nil,
            "window_server_translucency_rejected": proof(coverWindowServerAlpha: 0.5).refusalReason != nil,
            "appkit_translucency_rejected": proof(coverAppKitAlphaValue: 0.5).refusalReason != nil,
            "nonopaque_cover_rejected": proof(coverAppKitOpaque: false).refusalReason != nil,
            "nonblack_background_rejected": proof(coverBackgroundIsOpaqueBlack: false).refusalReason != nil,
            "partial_measured_cover_rejected": proof(
                coverFrame: CGRect(x: 201, y: 199, width: 218, height: 182)).refusalReason != nil,
            "insufficient_edge_clearance_rejected": proof(
                coverFrame: CGRect(x: 199, y: 200, width: 222, height: 180)).refusalReason != nil,
            "incorrect_order_rejected": proof(coverIndex: 0).refusalReason != nil
        ]
    }
}

private final class BackgroundFixtureDelegate: NSObject, NSApplicationDelegate {
    private var fixtureWindow: NSWindow?
    private var occlusionCoverWindow: NSWindow?
    private var occlusionMarkerView: FixtureMarkerView?
    private var occlusionCommandID: String?
    private var occlusionCommandDeadline: TimeInterval?
    private var occlusionMutationPending = false
    private var occlusionCommandURL: URL?
    private var occlusionResultURL: URL?
    private var occlusionForegroundAnchorWindowID: Int?
    private var occlusionExpectedForegroundBundleID: String?
    private var occlusionExpectedForegroundPID: Int32?
    private var occlusionExpectedAppKitFrame: CGRect?
    private var occlusionExpectedQuartzFrame: CGRect?
    private var stopTimer: Timer?
    private var mouseEventMonitor: Any?
    private var stateNotificationObservers: [NSObjectProtocol] = []
    private weak var visualTarget: FixtureMouseTargetView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let suffix = ProcessInfo.processInfo.environment["MACCONTROL_FIXTURE_SUFFIX"]
            ?? Bundle.main.bundleIdentifier?.split(separator: ".").last.map(String.init) ?? "isolated"
        let title = "Codex Background Input Fixture \(suffix)"
        let compactMode = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureCompact") as? Bool ?? false
        let windowMode = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureWindowMode") as? String ?? "panel"
        let focusScenarioName = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureFocusVisualScenario") as? String
        let focusVisualScenario = focusScenarioName.flatMap(FixtureFocusVisualScenario.init(rawValue:))
        if (focusScenarioName != nil && focusVisualScenario == nil) || (compactMode && focusVisualScenario != nil) {
            NSLog("Unsupported MACCONTROLFixtureFocusVisualScenario: %@", focusScenarioName ?? "<missing>")
            NSApplication.shared.terminate(nil)
            return
        }
        let enterVisualDelayMilliseconds = Bundle.main.object(
            forInfoDictionaryKey: "MACCONTROLFixtureEnterVisualDelayMilliseconds") as? Int ?? 0
        guard (0...60_000).contains(enterVisualDelayMilliseconds) else {
            NSLog("Unsupported MACCONTROLFixtureEnterVisualDelayMilliseconds: %@", String(enterVisualDelayMilliseconds))
            NSApplication.shared.terminate(nil)
            return
        }
        let frameInfo = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionFrame") as? [String: NSNumber]
        let quartzFrameInfo = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionQuartzFrame") as? [String: NSNumber]
        let windowFrame: NSRect
        if compactMode {
            guard let frameInfo,
                  let x = frameInfo["x"], let y = frameInfo["y"],
                  let width = frameInfo["width"], let height = frameInfo["height"],
                  x.doubleValue.isFinite, y.doubleValue.isFinite,
                  width.doubleValue == 220, height.doubleValue == 180,
                  let anchor = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionFrontWindowID") as? NSNumber,
                  anchor.int64Value > 0, anchor.int64Value <= Int64(Int32.max),
                  let foregroundPID = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionFrontPID") as? NSNumber,
                  foregroundPID.int32Value > 0,
                  let foregroundBundle = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionFrontBundleID") as? String,
                  !foregroundBundle.isEmpty,
                  let quartzFrameInfo,
                  let quartzX = quartzFrameInfo["x"], let quartzY = quartzFrameInfo["y"],
                  let quartzWidth = quartzFrameInfo["width"], let quartzHeight = quartzFrameInfo["height"],
                  quartzX.doubleValue.isFinite, quartzY.doubleValue.isFinite,
                  quartzWidth.doubleValue == 220, quartzHeight.doubleValue == 180,
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier == foregroundPID.int32Value,
                  front.bundleIdentifier == foregroundBundle else {
                NSLog("Compact occlusion fixture refused invalid frame or foreground identity")
                NSApplication.shared.terminate(nil)
                return
            }
            let desktop = FixtureOcclusionDesktop.report()
            guard desktop["complete"] as? Bool == true,
                  let windows = desktop["windows"] as? [[String: Any]],
                  windows.contains(where: {
                      ($0["window_id"] as? Int) == anchor.intValue
                          && ($0["owner_pid"] as? Int32) == foregroundPID.int32Value
                  }) else {
                NSLog("Compact occlusion fixture refused an unverified foreground anchor window")
                NSApplication.shared.terminate(nil)
                return
            }
            self.occlusionForegroundAnchorWindowID = anchor.intValue
            self.occlusionExpectedAppKitFrame = CGRect(x: x.doubleValue, y: y.doubleValue,
                                                       width: width.doubleValue, height: height.doubleValue)
            self.occlusionExpectedQuartzFrame = CGRect(x: quartzX.doubleValue, y: quartzY.doubleValue,
                                                       width: quartzWidth.doubleValue, height: quartzHeight.doubleValue)
            windowFrame = NSRect(x: x.doubleValue, y: y.doubleValue,
                                 width: width.doubleValue, height: height.doubleValue)
        } else {
            windowFrame = NSRect(x: 120, y: 120, width: 520, height: 280)
        }
        let window: NSWindow
        if compactMode {
            window = NSWindow(contentRect: windowFrame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        } else {
            switch windowMode {
            case "window":
                window = NSWindow(contentRect: windowFrame, styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false)
            case "panel":
                window = NSPanel(contentRect: windowFrame,
                                 styleMask: [.titled, .closable, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            default:
                NSLog("Unsupported MACCONTROLFixtureWindowMode: %@", windowMode)
                NSApplication.shared.terminate(nil)
                return
            }
        }
        window.title = title
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.collectionBehavior = compactMode
            ? [.managed]
            : [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .fullScreenAuxiliary]
        window.animationBehavior = .none
        window.ignoresMouseEvents = compactMode
        if compactMode { window.hasShadow = false }
        if let panel = window as? NSPanel {
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
        }

        let content = NSView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        let marker = String(suffix.prefix(6)).uppercased()
        let heading = NSTextField(labelWithString: "MACCONTROL FIXTURE \(marker)")
        heading.frame = compactMode ? NSRect(x: 12, y: 146, width: 196, height: 20)
                                    : NSRect(x: 20, y: 238, width: 470, height: 24)
        heading.font = .systemFont(ofSize: compactMode ? 11 : 18, weight: .bold)
        heading.setAccessibilityLabel("Codex fixture heading \(suffix)")

        content.addSubview(heading)
        let markerView = FixtureMarkerView(colors: FixtureScreenshotMarker.orderedColors(for: suffix), compact: compactMode)
        content.addSubview(markerView)
        let axOpaque = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureAXOpaque") as? Bool ?? false
        let visualTarget: FixtureMouseTargetView?
        let fieldA: NSTextField?
        let nativeToggle: NSButton?
        if compactMode {
            visualTarget = nil
            fieldA = nil
            nativeToggle = nil
        } else {
            let fieldAView = NSTextField(string: "")
            fieldAView.frame = NSRect(x: 150, y: 184, width: 340, height: 28)
            fieldAView.placeholderString = "Input A"
            fieldAView.setAccessibilityLabel("Codex fixture input A \(suffix)")
            fieldAView.identifier = NSUserInterfaceItemIdentifier("codex-fixture-input-a-\(suffix)")
            let fieldB = NSTextField(string: "")
            fieldB.frame = NSRect(x: 150, y: 132, width: 340, height: 28)
            fieldB.placeholderString = "Input B"
            fieldB.setAccessibilityLabel("Codex fixture input B \(suffix)")
            fieldB.identifier = NSUserInterfaceItemIdentifier("codex-fixture-input-b-\(suffix)")
            let toggle = NSButton(checkboxWithTitle: "Toggle fixture state", target: self,
                                  action: #selector(toggleChanged(_:)))
            // A checkbox ignores clicks beyond its title, so its center must lie on the box and title.
            toggle.frame = NSRect(x: 20, y: 12, width: toggle.fittingSize.width, height: 32)
            toggle.setAccessibilityLabel("Codex fixture toggle \(suffix)")
            toggle.identifier = NSUserInterfaceItemIdentifier("codex-fixture-toggle-\(suffix)")
            let receiptURL = Bundle.main.bundleURL.deletingLastPathComponent()
                .appendingPathComponent("fixture-receipt.json", isDirectory: false)
            let target = FixtureMouseTargetView(frame: FixtureMouseTarget.frame(for: suffix),
                                                 receiptURL: receiptURL, suffix: suffix, axOpaque: axOpaque,
                                                 enterVisualDelayMilliseconds: enterVisualDelayMilliseconds,
                                                 focusVisualScenario: focusVisualScenario)
            content.addSubview(target)
            content.addSubview(fieldAView)
            content.addSubview(fieldB)
            content.addSubview(toggle)
            visualTarget = target
            fieldA = fieldAView
            nativeToggle = toggle
        }
        window.contentView = content
        if let visualTarget, let nativeToggle {
            let center = NSPoint(x: nativeToggle.bounds.midX, y: nativeToggle.bounds.midY)
            visualTarget.recordNativeToggleCenterWindow(nativeToggle.convert(center, to: nil))
        }
        // In visual-only acceptance mode the app deliberately exposes no AX windows. The
        // screenshot and input test must still work using rendered pixels and the responder.
        NSApplication.shared.setAccessibilityWindows(axOpaque ? [] : [window])
        var initialResponderSetRequestSucceeded: Bool?
        if let visualTarget, let fieldA {
            let initialResponder: NSView
            if focusVisualScenario?.targetIsFirstResponder == true {
                initialResponder = visualTarget
            } else {
                initialResponder = fieldA
            }
            window.initialFirstResponder = initialResponder
            let targetCenter = visualTarget.convert(NSPoint(x: visualTarget.bounds.midX, y: visualTarget.bounds.midY),
                                                    to: content)
            visualTarget.recordHitTestIdentity(content.hitTest(targetCenter))
            visualTarget.refreshReceipt()
        }
        self.visualTarget = visualTarget
        self.occlusionMarkerView = markerView
        let notificationCenter = NotificationCenter.default
        let windowNotifications: [(Notification.Name, String)] = [
            (NSWindow.didBecomeKeyNotification, "window_did_become_key"),
            (NSWindow.didResignKeyNotification, "window_did_resign_key")
        ]
        for (name, label) in windowNotifications {
            stateNotificationObservers.append(notificationCenter.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak visualTarget] _ in
                visualTarget?.recordLifecycleNotification(label)
            })
        }
        let applicationNotifications: [(Notification.Name, String)] = [
            (NSApplication.didBecomeActiveNotification, "app_did_become_active"),
            (NSApplication.didResignActiveNotification, "app_did_resign_active")
        ]
        for (name, label) in applicationNotifications {
            stateNotificationObservers.append(notificationCenter.addObserver(
                forName: name, object: NSApplication.shared, queue: .main
            ) { [weak visualTarget] _ in
                visualTarget?.recordLifecycleNotification(label)
            })
        }
        mouseEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown, .keyUp]) { [weak self] event in
            self?.visualTarget?.recordObservedInputEvent(event)
            return event
        }

        // Compact mode is ordered directly below a preflighted foreground window without activation.
        // Legacy fixture modes keep their established back-of-stack behavior.
        if let visualTarget, let fieldA {
            let initialResponder: NSView
            if focusVisualScenario?.targetIsFirstResponder == true {
                initialResponder = visualTarget
            } else {
                initialResponder = fieldA
            }
            initialResponderSetRequestSucceeded = window.makeFirstResponder(initialResponder)
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if compactMode {
            guard let anchorWindowID = occlusionForegroundAnchorWindowID else {
                window.close()
                NSApplication.shared.terminate(nil)
                return
            }
            window.order(.below, relativeTo: anchorWindowID)
        } else {
            window.orderBack(nil)
        }
        self.fixtureWindow = window
        if let visualTarget, let initialResponderSetRequestSucceeded {
            // Record the API result and the live first-responder identity after the window
            // reaches its final background order. The view-construction receipt is not final.
            visualTarget.recordInitialResponderSetRequest(initialResponderSetRequestSucceeded)
        }
        let stopPath = ProcessInfo.processInfo.environment["MACCONTROL_FIXTURE_STOP_PATH"]
            ?? Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("stop-fixture").path
        let fixtureDirectory = URL(fileURLWithPath: stopPath).deletingLastPathComponent().path
        let appBundlePath = Bundle.main.bundleURL.path
        stopTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            self?.processOcclusionCommand(suffix: suffix)
            let manager = FileManager.default
            let stopRequested = manager.fileExists(atPath: stopPath)
            let fixtureRemoved = !manager.fileExists(atPath: fixtureDirectory)
                || !manager.fileExists(atPath: appBundlePath)
            guard stopRequested || fixtureRemoved else { return }
            timer.invalidate()
            self?.occlusionCoverWindow?.close()
            self?.occlusionCoverWindow = nil
            self?.fixtureWindow?.close()
            NSApplication.shared.terminate(nil)
        }
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
        let commandPath = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionCommandPath") as? String
            ?? folder.appendingPathComponent("occlusion-command.json").path
        let resultPath = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureOcclusionResultPath") as? String
            ?? folder.appendingPathComponent("occlusion-result.json").path
        occlusionCommandURL = URL(fileURLWithPath: commandPath)
        occlusionResultURL = URL(fileURLWithPath: resultPath)
    }

    @objc private func toggleChanged(_ sender: NSButton) {
        sender.title = sender.state == .on ? "Fixture toggle is on" : "Toggle fixture state"
        visualTarget?.recordNativeToggleAction(isOn: sender.state == .on,
                                               windowIsKey: sender.window?.isKeyWindow ?? false,
                                               appIsActive: NSApplication.shared.isActive)
    }

    private func processOcclusionCommand(suffix: String) {
        guard let commandURL = occlusionCommandURL,
              let commandData = try? Data(contentsOf: commandURL),
              let command = try? JSONSerialization.jsonObject(with: commandData) as? [String: Any],
              let identifier = command["id"] as? String, !identifier.isEmpty,
              let operation = command["operation"] as? String else { return }
        if identifier != occlusionCommandID {
            occlusionCommandID = identifier
            switch operation {
            case "cover_and_mutate":
                let expectedBundleID = command["frontmost_bundle_id"] as? String
                let expectedPID = (command["frontmost_pid"] as? NSNumber)?.int32Value
                let currentFront = NSWorkspace.shared.frontmostApplication
                guard occlusionCoverWindow == nil, let fixtureWindow,
                      let expectedBundleID, !expectedBundleID.isEmpty, let expectedPID,
                      currentFront?.bundleIdentifier == expectedBundleID,
                      currentFront?.processIdentifier == expectedPID,
                      currentFront?.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                    writeOcclusionResult(["id": identifier, "ok": false,
                                          "reason": "foreground_changed_before_cover"])
                    return
                }
                occlusionExpectedForegroundBundleID = expectedBundleID
                occlusionExpectedForegroundPID = expectedPID
                guard fixtureWindow.windowNumber > 0, !fixtureWindow.isKeyWindow else {
                    writeOcclusionResult(["id": identifier, "ok": false, "reason": "cover_already_present"])
                    return
                }
                let safety = occlusionSafetyCheck(targetWindowID: fixtureWindow.windowNumber,
                                                  expectedForegroundPID: expectedPID,
                                                  expectedForegroundBundleID: expectedBundleID)
                if case let .refused(reason) = safety {
                    writeOcclusionResult(["id": identifier, "ok": false, "reason": reason])
                    return
                }
                if case let .pending(reason) = safety {
                    writeOcclusionResult(["id": identifier, "ok": false, "reason": reason])
                    return
                }
                let coverFrame = FixtureOcclusionCoverGeometry.expanded(fixtureWindow.frame)
                let cover = NSWindow(contentRect: coverFrame, styleMask: [.borderless],
                                     backing: .buffered, defer: false)
                cover.isReleasedWhenClosed = false
                cover.backgroundColor = .black
                cover.isOpaque = true
                cover.hasShadow = false
                cover.ignoresMouseEvents = true
                cover.level = fixtureWindow.level
                cover.collectionBehavior = fixtureWindow.collectionBehavior
                cover.order(.above, relativeTo: fixtureWindow.windowNumber)
                cover.displayIfNeeded()
                fixtureWindow.contentView?.displayIfNeeded()
                occlusionCoverWindow = cover
                occlusionMutationPending = true
                occlusionCommandDeadline = ProcessInfo.processInfo.systemUptime + 5
            case "uncover":
                occlusionCoverWindow?.close()
                occlusionCoverWindow = nil
                occlusionMutationPending = false
                occlusionCommandDeadline = nil
                occlusionExpectedForegroundBundleID = nil
                occlusionExpectedForegroundPID = nil
                writeOcclusionResult([
                    "id": identifier, "ok": true, "covered": false,
                    "target_window_id": fixtureWindow?.windowNumber ?? 0,
                    "app_is_active": NSApplication.shared.isActive
                ])
            default:
                writeOcclusionResult(["id": identifier, "ok": false, "reason": "unknown_operation"])
            }
        }

        guard occlusionMutationPending, let fixtureWindow, let cover = occlusionCoverWindow else { return }
        let targetID = CGWindowID(fixtureWindow.windowNumber)
        guard let expectedPID = occlusionExpectedForegroundPID,
              let expectedBundleID = occlusionExpectedForegroundBundleID else {
            cover.close()
            occlusionCoverWindow = nil
            occlusionMutationPending = false
            occlusionCommandDeadline = nil
            writeOcclusionResult(["id": identifier, "ok": false, "reason": "foreground_identity_unavailable"])
            return
        }
        let safety = occlusionSafetyCheck(targetWindowID: fixtureWindow.windowNumber,
                                          expectedForegroundPID: expectedPID,
                                          expectedForegroundBundleID: expectedBundleID,
                                          coverWindowID: cover.windowNumber)
        let coverProof: FixtureOcclusionCoverProof
        switch safety {
        case .pending(let reason):
            guard let deadline = occlusionCommandDeadline else {
                cover.close()
                occlusionCoverWindow = nil
                occlusionMutationPending = false
                writeOcclusionResult(["id": identifier, "ok": false,
                                      "reason": "cover_deadline_unavailable"])
                return
            }
            if ProcessInfo.processInfo.systemUptime > deadline {
                cover.close()
                occlusionCoverWindow = nil
                occlusionMutationPending = false
                occlusionCommandDeadline = nil
                writeOcclusionResult(["id": identifier, "ok": false,
                                      "reason": "cover_registration_timeout: \(reason)"])
            }
            return
        case .refused(let reason):
            cover.close()
            occlusionCoverWindow = nil
            occlusionMutationPending = false
            occlusionCommandDeadline = nil
            writeOcclusionResult(["id": identifier, "ok": false, "reason": reason])
            return
        case .covered(let proof):
            coverProof = proof
        case .ready:
            cover.close()
            occlusionCoverWindow = nil
            occlusionMutationPending = false
            occlusionCommandDeadline = nil
            writeOcclusionResult(["id": identifier, "ok": false,
                                  "reason": "cover_proof_unavailable"])
            return
        }
        guard let deadline = occlusionCommandDeadline else {
            cover.close()
            occlusionCoverWindow = nil
            occlusionMutationPending = false
            writeOcclusionResult(["id": identifier, "ok": false,
                                  "reason": "cover_deadline_unavailable"])
            return
        }
        if ProcessInfo.processInfo.systemUptime > deadline {
            cover.close()
            occlusionCoverWindow = nil
            occlusionMutationPending = false
            occlusionCommandDeadline = nil
            writeOcclusionResult(["id": identifier, "ok": false,
                                  "reason": "cover_registration_timeout_after_proof"])
            return
        }
        let coverID = CGWindowID(cover.windowNumber)
        occlusionMarkerView?.update(colors: FixtureScreenshotMarker.orderedColors(for: suffix, mutated: true))
        fixtureWindow.contentView?.displayIfNeeded()
        occlusionMutationPending = false
        occlusionCommandDeadline = nil
        writeOcclusionResult([
            "id": identifier, "ok": true, "covered": true,
            "target_window_id": Int(targetID), "cover_window_id": Int(coverID),
            "target_frame": frameJSON(fixtureWindow.frame), "cover_frame": frameJSON(cover.frame),
            "target_occluded": true, "marker_state": "mutated", "app_is_active": NSApplication.shared.isActive,
            "occlusion_evidence": coverProof.report,
            "target_window_is_key": fixtureWindow.isKeyWindow,
            "cover_window_is_key": cover.isKeyWindow,
            "frontmost_bundle_id": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "",
            "frontmost_pid": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        ])
    }

    private func writeOcclusionResult(_ report: [String: Any]) {
        guard let occlusionResultURL, JSONSerialization.isValidJSONObject(report),
              let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        try? data.write(to: occlusionResultURL, options: .atomic)
    }

    private func frameJSON(_ rect: NSRect) -> [String: Double] {
        ["x": Double(rect.minX), "y": Double(rect.minY),
         "width": Double(rect.width), "height": Double(rect.height)]
    }

    private func occlusionSafetyCheck(targetWindowID: Int, expectedForegroundPID: Int32,
                                      expectedForegroundBundleID: String,
                                      coverWindowID: Int? = nil) -> FixtureOcclusionSafetyCheck {
        guard let currentFront = NSWorkspace.shared.frontmostApplication,
              currentFront.processIdentifier == expectedForegroundPID,
              currentFront.bundleIdentifier == expectedForegroundBundleID,
              currentFront.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return .refused("foreground_changed_before_cover")
        }
        guard let fixtureWindow, !fixtureWindow.isKeyWindow, !NSApplication.shared.isActive else {
            return .refused("fixture_app_or_target_became_active")
        }
        let desktop = FixtureOcclusionDesktop.report()
        guard desktop["complete"] as? Bool == true,
              let windows = desktop["windows"] as? [[String: Any]] else {
            return .refused("on_screen_window_geometry_unavailable")
        }
        var entries: [(id: Int, ownerPID: Int32, layer: Int, alpha: Double,
                       onScreen: Bool, frame: CGRect)] = []
        var seenIDs = Set<Int>()
        for window in windows {
            guard let id = (window["window_id"] as? NSNumber)?.intValue, id > 0,
                  seenIDs.insert(id).inserted,
                  let ownerPID = (window["owner_pid"] as? NSNumber)?.int32Value, ownerPID > 0,
                  let layer = (window["layer"] as? NSNumber)?.intValue,
                  let alpha = (window["alpha"] as? NSNumber)?.doubleValue, alpha.isFinite,
                  window["on_screen"] as? Bool == true,
                  let frame = occlusionFrame(window) else {
                return .refused("visible_window_identity_or_geometry_unavailable")
            }
            entries.append((id, ownerPID, layer, alpha, true, frame))
        }
        let targetIndices = entries.indices.filter {
            entries[$0].id == targetWindowID
                && entries[$0].ownerPID == ProcessInfo.processInfo.processIdentifier
        }
        guard targetIndices.count == 1, let targetIndex = targetIndices.first,
              fixtureWindow.windowNumber == targetWindowID, fixtureWindow.isVisible,
              entries[targetIndex].layer == 0 else {
            return .refused("target_window_geometry_unavailable")
        }
        let targetFrame = entries[targetIndex].frame
        let appKitTargetFrame = CGRect(x: fixtureWindow.frame.minX, y: fixtureWindow.frame.minY,
                                       width: fixtureWindow.frame.width, height: fixtureWindow.frame.height)
        guard let expectedQuartzFrame = occlusionExpectedQuartzFrame,
              let expectedAppKitFrame = occlusionExpectedAppKitFrame else {
            return .refused("expected_fixture_frames_unavailable")
        }
        guard occlusionFramesMatch(appKitTargetFrame, expectedAppKitFrame) else {
            return .refused("target_appkit_frame_changed expected=\(occlusionFrameDescription(expectedAppKitFrame)) "
                + "actual=\(occlusionFrameDescription(appKitTargetFrame))")
        }
        guard occlusionFramesMatch(targetFrame, expectedQuartzFrame) else {
            return .refused("target_quartz_frame_changed expected=\(occlusionFrameDescription(expectedQuartzFrame)) "
                + "actual=\(occlusionFrameDescription(targetFrame))")
        }
        let expectedAppKitCoverFrame = FixtureOcclusionCoverGeometry.expanded(expectedAppKitFrame)
        let expectedQuartzCoverClearanceFrame = FixtureOcclusionCoverGeometry.expanded(expectedQuartzFrame)
        guard NSScreen.screens.contains(where: { $0.visibleFrame.contains(expectedAppKitCoverFrame) }) else {
            return .refused("cover_margin_outside_visible_screen")
        }
        let foregroundIndices = entries.indices.filter { entries[$0].ownerPID == expectedForegroundPID }
        guard let anchorID = occlusionForegroundAnchorWindowID,
              !foregroundIndices.isEmpty,
              foregroundIndices.contains(where: { entries[$0].id == anchorID }) else {
            return .refused("foreground_window_order_unavailable")
        }
        for index in foregroundIndices {
            guard index < targetIndex else { return .refused("foreground_not_ahead_of_target") }
            if entries[index].frame.intersects(expectedQuartzCoverClearanceFrame) {
                return .refused("foreground_window_overlap")
            }
        }

        if let coverWindowID {
            guard let cover = occlusionCoverWindow else {
                return .refused("cover_window_identity_changed")
            }
            let appKitCoverFrame = CGRect(x: cover.frame.minX, y: cover.frame.minY,
                                          width: cover.frame.width, height: cover.frame.height)
            guard occlusionFramesMatch(appKitCoverFrame, expectedAppKitCoverFrame) else {
                return .refused("cover_appkit_frame_changed expected=\(occlusionFrameDescription(expectedAppKitCoverFrame)) "
                    + "actual=\(occlusionFrameDescription(appKitCoverFrame))")
            }
            guard !cover.isKeyWindow else { return .refused("cover_became_key") }
            guard cover.isVisible else { return .refused("cover_not_visible") }
            guard cover.isOpaque else { return .refused("cover_not_opaque") }
            guard abs(Double(cover.alphaValue) - 1) <= 0.001 else {
                return .refused("cover_appkit_alpha_not_opaque")
            }
            guard FixtureOcclusionCoverProof.isOpaqueBlack(cover.backgroundColor) else {
                return .refused("cover_background_not_opaque_black")
            }

            guard coverWindowID > 0, cover.windowNumber == coverWindowID else {
                guard coverWindowID <= 0, cover.windowNumber <= 0 else {
                    return .refused("cover_window_identity_changed")
                }
                for entry in entries[..<targetIndex] where entry.frame.intersects(targetFrame) {
                    return .refused("visible_window_overlap_ahead_of_target")
                }
                return .pending("cover_native_window_id_not_assigned")
            }

            let coverIndices = entries.indices.filter { entries[$0].id == coverWindowID }
            guard coverIndices.count <= 1 else { return .refused("cover_window_identity_ambiguous") }
            guard let coverIndex = coverIndices.first else {
                for entry in entries[..<targetIndex] where entry.frame.intersects(targetFrame) {
                    return .refused("visible_window_overlap_ahead_of_target")
                }
                return .pending("cover_not_yet_listed_or_visible")
            }
            guard entries[coverIndex].ownerPID == ProcessInfo.processInfo.processIdentifier else {
                return .refused("cover_window_owner_changed")
            }
            guard entries[coverIndex].layer == 0 else { return .refused("cover_window_layer_changed") }
            guard abs(entries[coverIndex].alpha - 1) <= 0.001 else {
                return .refused("cover_window_server_alpha_not_opaque")
            }
            let measuredCoverFrame = entries[coverIndex].frame
            guard FixtureOcclusionCoverGeometry.contains(measuredCoverFrame, targetFrame),
                  FixtureOcclusionCoverGeometry.hasMinimumClearance(measuredCoverFrame, around: targetFrame) else {
                return .refused("cover_quartz_frame_does_not_contain_target expected_target=\(occlusionFrameDescription(targetFrame)) "
                    + "actual_cover=\(occlusionFrameDescription(measuredCoverFrame))")
            }
            guard let displays = desktop["displays"] as? [[String: Any]],
                  displays.contains(where: { display in
                      guard let displayFrame = occlusionFrame(display) else { return false }
                      return FixtureOcclusionCoverGeometry.contains(displayFrame, measuredCoverFrame)
                  }) else {
                return .refused("cover_quartz_frame_outside_display actual=\(occlusionFrameDescription(measuredCoverFrame))")
            }
            for index in foregroundIndices where entries[index].frame.intersects(measuredCoverFrame) {
                return .refused("foreground_window_overlap")
            }
            guard coverIndex + 1 == targetIndex else { return .refused("cover_not_immediately_above_target") }
            for index in foregroundIndices where index >= coverIndex {
                return .refused("cover_not_behind_foreground")
            }
            for entry in entries[..<coverIndex] where entry.frame.intersects(targetFrame) {
                return .refused(entry.ownerPID == expectedForegroundPID
                    ? "foreground_window_overlap" : "visible_window_overlap_ahead_of_cover"
                )
            }
            let coverInsideDisplay = (desktop["displays"] as? [[String: Any]])?.contains(where: { display in
                guard let displayFrame = occlusionFrame(display) else { return false }
                return FixtureOcclusionCoverGeometry.contains(displayFrame, measuredCoverFrame)
            }) == true
            let foregroundWindowsAheadAndDisjoint = foregroundIndices.allSatisfy { index in
                index < coverIndex && !entries[index].frame.intersects(measuredCoverFrame)
            } && entries[..<coverIndex].allSatisfy { entry in
                !entry.frame.intersects(targetFrame)
            }
            let proof = FixtureOcclusionCoverProof(
                fixturePID: ProcessInfo.processInfo.processIdentifier,
                targetWindowID: targetWindowID, targetOwnerPID: entries[targetIndex].ownerPID,
                targetLayer: entries[targetIndex].layer, targetOnScreen: entries[targetIndex].onScreen,
                targetFrame: targetFrame,
                coverWindowID: coverWindowID, coverOwnerPID: entries[coverIndex].ownerPID,
                coverLayer: entries[coverIndex].layer, coverOnScreen: entries[coverIndex].onScreen,
                coverWindowServerAlpha: entries[coverIndex].alpha, coverFrame: measuredCoverFrame,
                coverInsideDisplay: coverInsideDisplay, coverIndex: coverIndex, targetIndex: targetIndex,
                foregroundWindowsAheadAndDisjoint: foregroundWindowsAheadAndDisjoint,
                targetAppKitOcclusionVisible: fixtureWindow.occlusionState.contains(.visible),
                coverAppKitVisible: cover.isVisible, coverAppKitOpaque: cover.isOpaque,
                coverAppKitAlphaValue: Double(cover.alphaValue),
                coverBackgroundIsOpaqueBlack: FixtureOcclusionCoverProof.isOpaqueBlack(cover.backgroundColor))
            if let reason = proof.refusalReason { return .refused(reason) }
            return .covered(proof)
        } else {
            for entry in entries[..<targetIndex] where entry.frame.intersects(targetFrame) {
                return .refused(entry.ownerPID == expectedForegroundPID
                    ? "foreground_window_overlap" : "visible_window_overlap_ahead_of_target"
                )
            }
        }
        return .ready
    }

    private func occlusionFrame(_ window: [String: Any]) -> CGRect? {
        guard let x = (window["x"] as? NSNumber)?.doubleValue,
              let y = (window["y"] as? NSNumber)?.doubleValue,
              let width = (window["width"] as? NSNumber)?.doubleValue,
              let height = (window["height"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func occlusionFramesMatch(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) <= 0.75 && abs(first.minY - second.minY) <= 0.75
            && abs(first.width - second.width) <= 0.75 && abs(first.height - second.height) <= 0.75
    }

    private func occlusionFrameDescription(_ frame: CGRect) -> String {
        String(format: "(%.2f,%.2f,%.2f,%.2f)", frame.minX, frame.minY, frame.width, frame.height)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mouseEventMonitor { NSEvent.removeMonitor(mouseEventMonitor) }
        mouseEventMonitor = nil
        for observer in stateNotificationObservers { NotificationCenter.default.removeObserver(observer) }
        stateNotificationObservers.removeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Read-only WindowServer geometry used by the opt-in occlusion acceptance. Missing metadata fails closed.
private enum FixtureOcclusionDesktop {
    static func report() -> [String: Any] {
        var complete = true
        var problems: [String] = []
        var visibleWindows: [[String: Any]] = []
        guard let rawWindows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return ["complete": false, "reason": "window_list_unavailable", "windows": [], "displays": []]
        }

        for item in rawWindows {
            guard let layerNumber = item[kCGWindowLayer as String] as? NSNumber else {
                complete = false
                problems.append("window_layer_missing")
                continue
            }
            let layer = layerNumber.intValue
            // Negative layers contain the desktop backdrop and do not cover app windows.
            guard layer >= 0 else { continue }
            guard let alphaNumber = item[kCGWindowAlpha as String] as? NSNumber,
                  let onScreenNumber = item[kCGWindowIsOnscreen as String] as? NSNumber else {
                complete = false
                problems.append("visible_window_state_missing")
                continue
            }
            let alpha = alphaNumber.doubleValue
            guard alpha.isFinite else {
                complete = false
                problems.append("visible_window_alpha_invalid")
                continue
            }
            guard onScreenNumber.boolValue, alpha > 0.01 else { continue }
            guard let pidNumber = item[kCGWindowOwnerPID as String] as? NSNumber,
                  let windowNumber = item[kCGWindowNumber as String] as? NSNumber,
                  let boundsInfo = item[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
                  isValid(frame) else {
                complete = false
                problems.append("visible_window_geometry_missing")
                continue
            }
            visibleWindows.append([
                "window_id": Int(windowNumber.uint32Value), "owner_pid": pidNumber.int32Value,
                "layer": layer, "alpha": alpha, "on_screen": onScreenNumber.boolValue,
                "x": Double(frame.minX), "y": Double(frame.minY),
                "width": Double(frame.width), "height": Double(frame.height)
            ])
        }

        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return ["complete": false, "reason": "display_list_unavailable",
                    "windows": visibleWindows, "displays": []]
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return ["complete": false, "reason": "display_list_unavailable",
                    "windows": visibleWindows, "displays": []]
        }
        var displays: [[String: Any]] = []
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        for displayID in displayIDs.prefix(Int(displayCount)) where CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplay {
            let bounds = CGDisplayBounds(displayID)
            let width = Int(CGDisplayPixelsWide(displayID))
            let height = Int(CGDisplayPixelsHigh(displayID))
            let mode = CGDisplayCopyDisplayMode(displayID)
            let rotation = abs(CGDisplayRotation(displayID)).truncatingRemainder(dividingBy: 180)
            let swapsAxes = abs(rotation - 90) <= 0.01
            guard isValid(bounds), width > 0, height > 0,
                  let mode, mode.pixelWidth > 0, mode.pixelHeight > 0,
                  let screen = NSScreen.screens.first(where: {
                      ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == displayID
                  }), isValid(screen.frame), isValid(screen.visibleFrame),
                  screen.backingScaleFactor.isFinite, screen.backingScaleFactor >= 1,
                  abs(CGFloat(swapsAxes ? mode.pixelHeight : mode.pixelWidth) / bounds.width
                       - screen.backingScaleFactor) <= 0.01,
                  abs(CGFloat(swapsAxes ? mode.pixelWidth : mode.pixelHeight) / bounds.height
                       - screen.backingScaleFactor) <= 0.01 else {
                complete = false
                problems.append("display_or_appkit_geometry_invalid")
                continue
            }
            displays.append([
                "display_id": Int(displayID), "x": Double(bounds.minX), "y": Double(bounds.minY),
                "width": Double(bounds.width), "height": Double(bounds.height),
                "pixel_width": width, "pixel_height": height,
                "scale_x": Double(screen.backingScaleFactor),
                "scale_y": Double(screen.backingScaleFactor),
                "backing_scale": Double(screen.backingScaleFactor),
                "appkit_x": Double(screen.frame.minX), "appkit_y": Double(screen.frame.minY),
                "appkit_width": Double(screen.frame.width), "appkit_height": Double(screen.frame.height),
                "visible_appkit_x": Double(screen.visibleFrame.minX),
                "visible_appkit_y": Double(screen.visibleFrame.minY),
                "visible_appkit_width": Double(screen.visibleFrame.width),
                "visible_appkit_height": Double(screen.visibleFrame.height)
            ])
        }
        if displays.isEmpty {
            complete = false
            problems.append("no_active_display_geometry")
        }
        return ["complete": complete, "reason": problems.first as Any? ?? NSNull(),
                "problems": problems, "windows": visibleWindows, "displays": displays,
                "raw_on_screen_window_count": rawWindows.count]
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
            && rect.width > 0 && rect.height > 0
            && abs(rect.minX) < 100_000 && abs(rect.minY) < 100_000
            && rect.width < 100_000 && rect.height < 100_000
    }
}

/// Reversibly reads the private notification flag, restricted to this unique synthetic fixture app.
private enum FixtureOcclusionNotificationProbe {
    private static let bundlePrefix = "tw.com.eaman.MacControlTest.occlusion."
    private static let frameworkPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

    private typealias MainConnection = @convention(c) () -> UInt32
    private typealias SetNotifications = @convention(c)
        (UInt32, CGWindowID, UInt8, UnsafeMutablePointer<UInt8>?) -> Int32

    static func run(bundleID: String, pid: pid_t, windowID: CGWindowID) -> [String: Any] {
        guard isAllowedIdentity(bundleID: bundleID, currentBundleID: Bundle.main.bundleIdentifier,
                                pid: pid, currentPID: getpid(), windowID: windowID) else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_refused_non_fixture_or_mismatched_process_identity")
        }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == bundleID, !app.isTerminated else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_refused_bundle_pid_mismatch")
        }
        guard let rawWindows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_window_list_unavailable")
        }
        let matchingWindows = rawWindows.filter {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
        }
        guard matchingWindows.count == 1, let window = matchingWindows.first,
              (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0.01,
              (window[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              let bounds = window[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              isValid(frame) else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_refused_window_id_not_owned_and_visible_in_exact_fixture_pid")
        }
        guard let framework = dlopen(frameworkPath, RTLD_LAZY | RTLD_LOCAL) else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_private_framework_unavailable")
        }
        defer { dlclose(framework) }
        guard let connectionAddress = dlsym(framework, "SLSMainConnectionID"),
              let setterAddress = dlsym(framework, "SLSPackagesEnableWindowOcclusionNotifications") else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_private_symbols_unavailable")
        }
        let mainConnection = unsafeBitCast(connectionAddress, to: MainConnection.self)
        let setNotifications = unsafeBitCast(setterAddress, to: SetNotifications.self)
        let connection = mainConnection()

        func set(_ enabled: Bool, previous: inout UInt8) -> Int32 {
            setNotifications(connection, windowID, enabled ? 1 : 0, &previous)
        }

        var previousBeforeProbe: UInt8 = 0
        let enableStatus = set(true, previous: &previousBeforeProbe)
        guard enableStatus == 0 else {
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          reason: "probe_set_true_failed_status_\(enableStatus)")
        }
        let originalEnabled = previousBeforeProbe != 0

        var previousDuringRestore: UInt8 = 0
        let restoreStatus = set(originalEnabled, previous: &previousDuringRestore)
        guard restoreStatus == 0 else {
            var rescuePrevious: UInt8 = 0
            let rescueStatus = set(originalEnabled, previous: &rescuePrevious)
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          originalEnabled: originalEnabled,
                          reason: "probe_restore_failed_status_\(restoreStatus)_rescue_status_\(rescueStatus)")
        }

        var previousAfterRestore: UInt8 = 0
        let verifyStatus = set(originalEnabled, previous: &previousAfterRestore)
        guard verifyStatus == 0 else {
            var rescuePrevious: UInt8 = 0
            let rescueStatus = set(originalEnabled, previous: &rescuePrevious)
            return result(ok: false, bundleID: bundleID, pid: pid, windowID: windowID,
                          originalEnabled: originalEnabled,
                          restorePreviousEnabled: previousDuringRestore != 0,
                          reason: "probe_readback_failed_status_\(verifyStatus)_rescue_status_\(rescueStatus)")
        }

        let restorePreviousEnabled = previousDuringRestore != 0
        let restoredEnabled = previousAfterRestore != 0
        let verified = restorePreviousEnabled && restoredEnabled == originalEnabled
        return result(ok: verified, bundleID: bundleID, pid: pid, windowID: windowID,
                      originalEnabled: originalEnabled,
                      restorePreviousEnabled: restorePreviousEnabled,
                      restoredEnabled: restoredEnabled,
                      reason: verified ? nil : "probe_restore_readback_mismatch")
    }

    private static func isAllowedIdentity(bundleID: String, currentBundleID: String?,
                                          pid: pid_t, currentPID: pid_t,
                                          windowID: CGWindowID) -> Bool {
        guard bundleID == currentBundleID, bundleID.hasPrefix(bundlePrefix) else { return false }
        let suffix = bundleID.dropFirst(bundlePrefix.count)
        guard suffix.utf8.count == 32,
              suffix.allSatisfy({ ("0123456789abcdef" as String).contains($0) }),
              pid > 0, pid != currentPID, windowID > 0 else { return false }
        return true
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
            && rect.width > 0 && rect.height > 0
    }

    private static func result(ok: Bool, bundleID: String, pid: pid_t, windowID: CGWindowID,
                               originalEnabled: Bool? = nil, restorePreviousEnabled: Bool? = nil,
                               restoredEnabled: Bool? = nil, reason: String? = nil) -> [String: Any] {
        ["ok": ok, "bundle_id": bundleID, "pid": Int(pid), "window_id": Int(windowID),
         "original_enabled": originalEnabled as Any? ?? NSNull(),
         "restore_previous_enabled": restorePreviousEnabled as Any? ?? NSNull(),
         "restored_enabled": restoredEnabled as Any? ?? NSNull(),
         "reason": reason as Any? ?? NSNull()]
    }
}

@main
private enum BackgroundInputFixtureMain {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments == [arguments.first ?? "", "--focus-visual-contract"] {
            let report = FixtureFocusVisualScenario.contractReport()
            guard JSONSerialization.isValidJSONObject(report),
                  let encoded = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
                exit(2)
            }
            FileHandle.standardOutput.write(encoded)
            FileHandle.standardOutput.write(Data([0x0A]))
            exit(report["same_pixel_changes_with_different_focus_truth"] as? Bool == true ? 0 : 1)
        }
        if arguments == [arguments.first ?? "", "--occlusion-cover-proof-contract"] {
            let report = FixtureOcclusionCoverProof.contractReport()
            guard JSONSerialization.isValidJSONObject(report),
                  let encoded = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
                exit(2)
            }
            FileHandle.standardOutput.write(encoded)
            FileHandle.standardOutput.write(Data([0x0A]))
            let allPassed = report.values.allSatisfy { $0 as? Bool == true }
            exit(allPassed ? 0 : 1)
        }
        if arguments == [arguments.first ?? "", "--occlusion-desktop"] {
            let report = FixtureOcclusionDesktop.report()
            guard JSONSerialization.isValidJSONObject(report),
                  let encoded = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
                exit(2)
            }
            FileHandle.standardOutput.write(encoded)
            FileHandle.standardOutput.write(Data([0x0A]))
            guard report["complete"] as? Bool == true else { exit(1) }
            return
        }
        if arguments.contains("--probe-occlusion-notifications") {
            guard arguments.count == 5, arguments[1] == "--probe-occlusion-notifications",
                  let pidValue = Int32(arguments[3]), pidValue > 0,
                  let windowValue = UInt32(arguments[4]), windowValue > 0 else { exit(2) }
            let report = FixtureOcclusionNotificationProbe.run(
                bundleID: arguments[2], pid: pidValue, windowID: windowValue)
            guard JSONSerialization.isValidJSONObject(report),
                  let encoded = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
                exit(2)
            }
            FileHandle.standardOutput.write(encoded)
            FileHandle.standardOutput.write(Data([0x0A]))
            exit(report["ok"] as? Bool == true ? 0 : 1)
        }
        if arguments.contains("--verify-marker") {
            guard arguments.count >= 7, arguments.count <= 9, arguments[1] == "--verify-marker",
                  let frameWidth = Double(arguments[3]), let frameHeight = Double(arguments[4]),
                  let pixelWidth = Int(arguments[5]), let pixelHeight = Int(arguments[6]) else {
                exit(2)
            }
            let options = Array(arguments.dropFirst(7))
            guard options.allSatisfy({ ["initial", "mutated", "compact"].contains($0) }),
                  Set(options).count == options.count,
                  !(options.contains("initial") && options.contains("mutated")) else { exit(2) }
            let mutated = options.contains("mutated")
            let compact = options.contains("compact")
            let imageData = FileHandle.standardInput.readDataToEndOfFile()
            let report = FixtureScreenshotMarker.diagnostic(
                imageData: imageData, suffix: arguments[2], windowFrameWidth: frameWidth,
                windowFrameHeight: frameHeight, expectedPixelWidth: pixelWidth,
                expectedPixelHeight: pixelHeight, mutated: mutated, compact: compact)
            guard JSONSerialization.isValidJSONObject(report),
                  let encoded = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else {
                exit(2)
            }
            FileHandle.standardOutput.write(encoded)
            FileHandle.standardOutput.write(Data([0x0A]))
            guard report["valid"] as? Bool == true else { exit(1) }
            return
        }
        if arguments.contains("--inspect-target") || arguments.contains("--inspect-target-diagnostic") {
            let diagnosticMode = arguments.count == 2 && arguments[1] == "--inspect-target-diagnostic"
            guard arguments.count == 2,
                  arguments[1] == "--inspect-target" || diagnosticMode,
                  let result = FixtureMouseTarget.inspect(png: FileHandle.standardInput.readDataToEndOfFile()) else {
                exit(1)
            }
            var report: [String: Any] = [
                "x": result.x, "y": result.y, "width": result.width, "height": result.height,
                "clicked": result.clicked, "text_visible": result.textVisible,
                "enter_visible": result.enterVisible,
                "focus_line_visible": result.focusLineSample?.visible ?? false
            ]
            if diagnosticMode {
                report["target_bounds_pixels"] = ["min_x": result.bounds.minX, "min_y": result.bounds.minY,
                                                   "max_x": result.bounds.maxX, "max_y": result.bounds.maxY]
                report["scale_x"] = result.scaleX
                report["scale_y"] = result.scaleY
                report["text_badge_sample"] = result.textSample?.diagnostic as Any? ?? NSNull()
                report["enter_badge_sample"] = result.enterSample?.diagnostic as Any? ?? NSNull()
                report["focus_line_sample"] = result.focusLineSample?.diagnostic as Any? ?? NSNull()
            }
            guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
                  let output = String(data: data, encoding: .utf8) else { exit(1) }
            print(output)
            return
        }
        if arguments.contains("--register") {
            if LSRegisterURL(Bundle.main.bundleURL as CFURL, true) != noErr { exit(1) }
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = BackgroundFixtureDelegate()
        app.delegate = delegate
        app.run()
    }
}
