import AppKit
import CoreGraphics
import CoreServices
import Foundation
import ImageIO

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

private enum FixtureScreenshotMarker {
    static let origin = NSPoint(x: 20, y: 216)
    static let squareSize: CGFloat = 18
    static let gap: CGFloat = 6
    static let markerCount = 10
    static let sampleTolerance: CGFloat = 0.36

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

    static var rowFrame: NSRect {
        NSRect(x: origin.x, y: origin.y,
               width: CGFloat(markerCount) * squareSize + CGFloat(markerCount - 1) * gap,
               height: squareSize)
    }

    static func orderedColors(for suffix: String) -> [FixtureMarkerColor] {
        let uuidColors = suffix.utf8.prefix(markerCount - 2).compactMap(hexNibble)
            .map { palette[$0 % palette.count] }
        return Array(palette.prefix(2)) + uuidColors
    }

    static func verify(imageData: Data, suffix: String, windowFrameWidth: Double,
                       windowFrameHeight: Double, expectedPixelWidth: Int,
                       expectedPixelHeight: Int) -> Bool {
        guard isUUIDSuffix(suffix), windowFrameWidth.isFinite, windowFrameHeight.isFinite,
              windowFrameWidth > 0, windowFrameHeight > 0,
              expectedPixelWidth > 0, expectedPixelHeight > 0,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let contentType = CGImageSourceGetType(source) as String?,
              contentType == "public.png" || contentType == "public.jpeg",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return false
        }

        let bitmap = NSBitmapImageRep(cgImage: image)
        guard bitmap.pixelsWide == expectedPixelWidth, bitmap.pixelsHigh == expectedPixelHeight else { return false }
        let scaleX = Double(bitmap.pixelsWide) / windowFrameWidth
        let scaleY = Double(bitmap.pixelsHigh) / windowFrameHeight
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return false }

        let colors = orderedColors(for: suffix)
        for (index, expected) in colors.enumerated() {
            let centerX = Double(origin.x + CGFloat(index) * (squareSize + gap) + squareSize / 2)
            let centerY = Double(origin.y + squareSize / 2)
            let pixelX = Int((centerX * scaleX).rounded(.down))
            let pixelYFromBottom = Int((centerY * scaleY).rounded(.down))
            let pixelY = bitmap.pixelsHigh - 1 - pixelYFromBottom
            guard pixelX >= 0, pixelX < bitmap.pixelsWide,
                  pixelY >= 0, pixelY < bitmap.pixelsHigh,
                  let color = bitmap.colorAt(x: pixelX, y: pixelY)?.usingColorSpace(.deviceRGB) else {
                return false
            }

            let actual = FixtureMarkerColor(red: color.redComponent, green: color.greenComponent,
                                            blue: color.blueComponent)
            let tolerance = contentType == "public.jpeg" ? CGFloat(0.48) : sampleTolerance
            guard let nearest = palette.min(by: { actual.distance(to: $0) < actual.distance(to: $1) }),
                  nearest == expected, actual.distance(to: expected) <= tolerance else {
                return false
            }
        }
        return true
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

private enum FixtureMouseTarget {
    static let size = NSSize(width: 234, height: 64)
    static let startingColor = FixtureMarkerColor(red: 0.94, green: 0.16, blue: 0.52)
    static let clickedColor = FixtureMarkerColor(red: 0.02, green: 0.78, blue: 0.64)
    static let textColor = FixtureMarkerColor(red: 0.92, green: 0.94, blue: 0.20)
    static let enterColor = FixtureMarkerColor(red: 0.98, green: 0.16, blue: 0.92)
    static let sampleTolerance: CGFloat = 0.16

    static func frame(for suffix: String) -> NSRect {
        let hash = suffix.utf8.prefix(8).reduce(UInt64(0)) { ($0 &* 33) &+ UInt64($1) }
        let x = 18 + CGFloat(hash % 255)
        let y = 56 + CGFloat((hash / 257) % 8)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    static func inspect(png: Data) -> (x: Double, y: Double, width: Double, height: Double,
                                       clicked: Bool, textVisible: Bool, enterVisible: Bool)? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetType(source) as String? == "public.png",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { return nil }

        var bounds: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
        var clicked = false
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let actual = FixtureMarkerColor(red: color.redComponent, green: color.greenComponent,
                                                blue: color.blueComponent)
                if actual.distance(to: startingColor) <= sampleTolerance {
                    if let old = bounds {
                        bounds = (min(old.minX, x), min(old.minY, y), max(old.maxX, x), max(old.maxY, y))
                    } else {
                        bounds = (x, y, x, y)
                    }
                } else if actual.distance(to: clickedColor) <= sampleTolerance {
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
        let textVisible = badgeColorVisible(textColor, at: NSPoint(x: size.width - 23.5, y: 29.5),
                                            targetBounds: bounds, bitmap: bitmap)
        let enterVisible = badgeColorVisible(enterColor, at: NSPoint(x: size.width - 9.5, y: 29.5),
                                             targetBounds: bounds, bitmap: bitmap)
        return (Double(bounds.minX + bounds.maxX + 1) / 2,
                Double(bounds.minY + bounds.maxY + 1) / 2,
                Double(bounds.maxX - bounds.minX + 1), Double(bounds.maxY - bounds.minY + 1),
                clicked, textVisible, enterVisible)
    }

    private static func badgeColorVisible(_ expected: FixtureMarkerColor, at point: NSPoint,
                                          targetBounds: (minX: Int, minY: Int, maxX: Int, maxY: Int),
                                          bitmap: NSBitmapImageRep) -> Bool {
        let targetPixelWidth = targetBounds.maxX - targetBounds.minX + 1
        let targetPixelHeight = targetBounds.maxY - targetBounds.minY + 1
        guard targetPixelWidth > 0, targetPixelHeight > 0 else { return false }
        let scaleX = CGFloat(targetPixelWidth) / size.width
        let scaleY = CGFloat(targetPixelHeight) / size.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return false }

        let centerX = targetBounds.minX + Int((point.x * scaleX).rounded(.down))
        let centerY = targetBounds.maxY - Int((point.y * scaleY).rounded(.down))
        // The badges are solid 9×9 point rectangles. Sampling only a tiny interior patch around
        // each scaled center avoids matching similarly colored UUID palette swatches elsewhere.
        let radiusX = max(1, Int(scaleX.rounded(.down)))
        let radiusY = max(1, Int(scaleY.rounded(.down)))
        for y in (centerY - radiusY)...(centerY + radiusY) {
            for x in (centerX - radiusX)...(centerX + radiusX) {
                guard x >= targetBounds.minX, x <= targetBounds.maxX,
                      y >= targetBounds.minY, y <= targetBounds.maxY,
                      let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    continue
                }
                let actual = FixtureMarkerColor(red: color.redComponent, green: color.greenComponent,
                                                blue: color.blueComponent)
                if actual.distance(to: expected) <= sampleTolerance { return true }
            }
        }
        return false
    }
}

private final class FixtureMarkerView: NSView {
    let colors: [FixtureMarkerColor]

    init(colors: [FixtureMarkerColor]) {
        self.colors = colors
        super.init(frame: FixtureScreenshotMarker.rowFrame)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        for (index, color) in colors.enumerated() {
            let square = NSRect(x: CGFloat(index) * (FixtureScreenshotMarker.squareSize + FixtureScreenshotMarker.gap),
                                y: 0, width: FixtureScreenshotMarker.squareSize,
                                height: FixtureScreenshotMarker.squareSize)
            color.appKitColor.setFill()
            NSBezierPath(rect: square).fill()
        }
    }
}

private final class FixtureMouseTargetView: NSView {
    private let receiptURL: URL
    private let expectedTargetFrame: NSRect
    private var mouseDownCount = 0
    private var mouseUpCount = 0
    private var clickCount = 0
    private var enterCount = 0
    private var enteredText = ""
    private var awaitingMouseUp = false
    private var observedMouseEvents: [[String: Any]] = []
    private var observedKeyboardEvents: [[String: Any]] = []
    private var hitTestIsTarget: Bool?
    private var hitTestResultClass: String?
    private var lifecycleCounts: [String: Int] = [:]
    private var lifecycleNotifications: [[String: Any]] = []
    private var nativeToggleCenterWindow: [String: Double]?

    init(frame: NSRect, receiptURL: URL, suffix: String) {
        self.receiptURL = receiptURL
        self.expectedTargetFrame = frame
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Codex fixture visual input \(suffix)")
        writeReceipt()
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
        ("ENTER: \(enterCount)" as NSString).draw(at: NSPoint(x: 10, y: 6),
                                                  withAttributes: [.font: NSFont.systemFont(ofSize: 11),
                                                                   .foregroundColor: NSColor.white])
        if !enteredText.isEmpty {
            FixtureMouseTarget.textColor.appKitColor.setFill()
            NSBezierPath(rect: NSRect(x: bounds.width - 28, y: 25, width: 9, height: 9)).fill()
        }
        if enterCount > 0 {
            FixtureMouseTarget.enterColor.appKitColor.setFill()
            NSBezierPath(rect: NSRect(x: bounds.width - 14, y: 25, width: 9, height: 9)).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownCount += 1
        awaitingMouseUp = true
        _ = window?.makeFirstResponder(self)
        writeReceipt()
    }

    override func mouseUp(with event: NSEvent) {
        guard awaitingMouseUp else { return }
        awaitingMouseUp = false
        mouseUpCount += 1
        clickCount += 1
        needsDisplay = true
        _ = window?.makeFirstResponder(self)
        writeReceipt()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 || event.characters?.contains("\r") == true {
            enterCount += 1
        } else if let characters = event.characters, !characters.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) }) {
            enteredText.append(characters)
        }
        needsDisplay = true
        writeReceipt()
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
                "window_local_x": point.x,
                "window_local_y": point.y
            ])
            if observedMouseEvents.count > 24 { observedMouseEvents.removeFirst() }
        } else {
            let characters = event.characters
            observedKeyboardEvents.append([
                "type": name,
                "window_number": event.windowNumber,
                "characters": characters ?? "",
                "characters_length": characters?.utf16.count ?? 0,
                "key_code": Int(event.keyCode)
            ])
            if observedKeyboardEvents.count > 32 { observedKeyboardEvents.removeFirst() }
        }
        writeReceipt()
    }

    func refreshReceipt() { writeReceipt() }

    func recordHitTestIdentity(_ view: NSView?) {
        hitTestIsTarget = view === self
        hitTestResultClass = view.map { NSStringFromClass(type(of: $0)) }
        writeReceipt()
    }

    func recordNativeToggleCenterWindow(_ point: NSPoint) {
        nativeToggleCenterWindow = ["x": Double(point.x), "y": Double(point.y)]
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
            "text": enteredText,
            "enter_count": enterCount,
            "focused": window?.firstResponder === self,
            "expected_target_rect_content": ["x": expectedTargetFrame.minX, "y": expectedTargetFrame.minY,
                                             "width": expectedTargetFrame.width, "height": expectedTargetFrame.height],
            "expected_target_rect_window": ["x": windowRect.minX, "y": windowRect.minY,
                                            "width": windowRect.width, "height": windowRect.height],
            "native_toggle_center_window": nativeToggleCenterWindow as Any? ?? NSNull(),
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
            "hit_test_is_target": hitTestIsTarget as Any? ?? NSNull(),
            "hit_test_result_class": hitTestResultClass as Any? ?? NSNull()
        ]
        guard JSONSerialization.isValidJSONObject(receipt),
              let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) else { return }
        try? data.write(to: receiptURL, options: .atomic)
    }
}

private final class BackgroundFixtureDelegate: NSObject, NSApplicationDelegate {
    private var fixtureWindow: NSWindow?
    private var stopTimer: Timer?
    private var mouseEventMonitor: Any?
    private var stateNotificationObservers: [NSObjectProtocol] = []
    private weak var visualTarget: FixtureMouseTargetView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let suffix = ProcessInfo.processInfo.environment["MACCONTROL_FIXTURE_SUFFIX"]
            ?? Bundle.main.bundleIdentifier?.split(separator: ".").last.map(String.init) ?? "isolated"
        let title = "Codex Background Input Fixture \(suffix)"
        let windowMode = Bundle.main.object(forInfoDictionaryKey: "MACCONTROLFixtureWindowMode") as? String ?? "panel"
        let windowFrame = NSRect(x: 120, y: 120, width: 520, height: 280)
        let window: NSWindow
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
        window.title = title
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .fullScreenAuxiliary]
        window.animationBehavior = .none
        if let panel = window as? NSPanel {
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
        }

        let content = NSView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        let marker = String(suffix.prefix(6)).uppercased()
        let heading = NSTextField(labelWithString: "MACCONTROL FIXTURE \(marker)")
        heading.frame = NSRect(x: 20, y: 238, width: 470, height: 24)
        heading.font = .systemFont(ofSize: 18, weight: .bold)
        heading.setAccessibilityLabel("Codex fixture heading \(suffix)")

        let fieldA = NSTextField(string: "")
        fieldA.frame = NSRect(x: 150, y: 184, width: 340, height: 28)
        fieldA.placeholderString = "Input A"
        fieldA.setAccessibilityLabel("Codex fixture input A \(suffix)")
        fieldA.identifier = NSUserInterfaceItemIdentifier("codex-fixture-input-a-\(suffix)")

        let fieldB = NSTextField(string: "")
        fieldB.frame = NSRect(x: 150, y: 132, width: 340, height: 28)
        fieldB.placeholderString = "Input B"
        fieldB.setAccessibilityLabel("Codex fixture input B \(suffix)")
        fieldB.identifier = NSUserInterfaceItemIdentifier("codex-fixture-input-b-\(suffix)")

        let receiptURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("fixture-receipt.json", isDirectory: false)
        let visualTarget = FixtureMouseTargetView(frame: FixtureMouseTarget.frame(for: suffix),
                                                   receiptURL: receiptURL, suffix: suffix)

        let toggle = NSButton(checkboxWithTitle: "Toggle fixture state", target: self,
                              action: #selector(toggleChanged(_:)))
        toggle.frame = NSRect(x: 20, y: 12, width: 300, height: 32)
        toggle.setAccessibilityLabel("Codex fixture toggle \(suffix)")
        toggle.identifier = NSUserInterfaceItemIdentifier("codex-fixture-toggle-\(suffix)")

        content.addSubview(heading)
        content.addSubview(FixtureMarkerView(colors: FixtureScreenshotMarker.orderedColors(for: suffix)))
        content.addSubview(visualTarget)
        content.addSubview(fieldA)
        content.addSubview(fieldB)
        content.addSubview(toggle)
        window.contentView = content
        NSApplication.shared.setAccessibilityWindows([window])
        visualTarget.recordNativeToggleCenterWindow(
            toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil)
        )
        window.initialFirstResponder = fieldA
        let targetCenter = visualTarget.convert(NSPoint(x: visualTarget.bounds.midX, y: visualTarget.bounds.midY),
                                                to: content)
        visualTarget.recordHitTestIdentity(content.hitTest(targetCenter))
        visualTarget.refreshReceipt()
        self.visualTarget = visualTarget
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
        mouseEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp]) { [weak self] event in
            self?.visualTarget?.recordObservedInputEvent(event)
            return event
        }

        // Both modes start behind other windows and leave application activation untouched. The ordinary
        // NSWindow mode can become key through the supported targeted-input path; panel mode preserves the
        // non-activating panel behavior for comparison. Neither mode forwards or synthesizes input locally.
        _ = window.makeFirstResponder(fieldA)
        window.orderBack(nil)
        self.fixtureWindow = window
        let stopPath = ProcessInfo.processInfo.environment["MACCONTROL_FIXTURE_STOP_PATH"]
            ?? Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("stop-fixture").path
        let fixtureDirectory = URL(fileURLWithPath: stopPath).deletingLastPathComponent().path
        let appBundlePath = Bundle.main.bundleURL.path
        stopTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            let manager = FileManager.default
            let stopRequested = manager.fileExists(atPath: stopPath)
            let fixtureRemoved = !manager.fileExists(atPath: fixtureDirectory)
                || !manager.fileExists(atPath: appBundlePath)
            guard stopRequested || fixtureRemoved else { return }
            timer.invalidate()
            self?.fixtureWindow?.close()
            NSApplication.shared.terminate(nil)
        }
    }

    @objc private func toggleChanged(_ sender: NSButton) {
        sender.title = sender.state == .on ? "Fixture toggle is on" : "Toggle fixture state"
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mouseEventMonitor { NSEvent.removeMonitor(mouseEventMonitor) }
        mouseEventMonitor = nil
        for observer in stateNotificationObservers { NotificationCenter.default.removeObserver(observer) }
        stateNotificationObservers.removeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
private enum BackgroundInputFixtureMain {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--verify-marker") {
            guard arguments.count == 7, arguments[1] == "--verify-marker",
                  let frameWidth = Double(arguments[3]), let frameHeight = Double(arguments[4]),
                  let pixelWidth = Int(arguments[5]), let pixelHeight = Int(arguments[6]) else {
                exit(2)
            }
            let imageData = FileHandle.standardInput.readDataToEndOfFile()
            guard FixtureScreenshotMarker.verify(imageData: imageData, suffix: arguments[2],
                                                 windowFrameWidth: frameWidth,
                                                 windowFrameHeight: frameHeight,
                                                 expectedPixelWidth: pixelWidth,
                                                 expectedPixelHeight: pixelHeight) else {
                exit(1)
            }
            return
        }
        if arguments.contains("--inspect-target") {
            guard arguments.count == 2, arguments[1] == "--inspect-target",
                  let result = FixtureMouseTarget.inspect(png: FileHandle.standardInput.readDataToEndOfFile()),
                  let data = try? JSONSerialization.data(withJSONObject: [
                    "x": result.x, "y": result.y, "width": result.width, "height": result.height,
                    "clicked": result.clicked, "text_visible": result.textVisible,
                    "enter_visible": result.enterVisible
                  ], options: [.sortedKeys]),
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
