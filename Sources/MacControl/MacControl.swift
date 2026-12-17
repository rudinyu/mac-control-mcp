import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ColorSync
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit

private struct BackgroundField {
    let element: AXUIElement
    let ref: AXRef?
    let refName: String?
    let role: String
    let value: String?
    let selection: CFRange?
    let window: String?
}

private struct ForegroundObservation {
    let before: NSRunningApplication?
    let after: NSRunningApplication?

    var fields: [String: Any] {
        let changed: Any
        if let before, let after {
            changed = before.processIdentifier != after.processIdentifier
        } else {
            changed = NSNull()
        }
        return ["foreground_app_before": before?.localizedName ?? NSNull(),
                "foreground_app_after": after?.localizedName ?? NSNull(),
                "foreground_changed": changed]
    }
}

private final class CaptureBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

// Internal signal used only when AX conclusively did not send a press and window-targeted mouse input may proceed.
private struct AXMouseUnavailable: Error {}

private struct MenuPathAXIdentity: Hashable {
    let element: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

private struct MenuPathAXMenuBarUnavailable: Error {
    let absence: MenuPathAXMenuBarAbsence
}

/// Reads only complete, direct AX children from the process that began this resolution.
private struct MenuPathAXReader: MenuPathNodeReader {
    let expectedPID: pid_t
    let expectedStart: timeval
    let cancellation: Cancellation
    let operationDeadline: UInt64

    func menuBarElement(from appElement: AXUIElement) throws -> AXUIElement {
        var rawValue: CFTypeRef?
        let error = try checkedAXCall(appElement, context: nil) {
            AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &rawValue)
        }
        guard error == .success, let rawValue,
              CFGetTypeID(rawValue) == AXUIElementGetTypeID() else {
            if error == .noValue { throw MenuPathAXMenuBarUnavailable(absence: .noValue) }
            if error == .attributeUnsupported { throw MenuPathAXMenuBarUnavailable(absence: .attributeUnsupported) }
            if error != .success { throw readFailure(error) }
            throw MenuPathReadFailure(kind: .readError)
        }
        let menuBar = rawValue as! AXUIElement
        try verifyOwner(menuBar, context: nil)
        return menuBar
    }

    func identity(of node: AXUIElement, context: MenuPathReadContext) throws -> MenuPathAXIdentity {
        try verifyOwner(node, context: context)
        return MenuPathAXIdentity(element: node)
    }

    func role(of node: AXUIElement, context: MenuPathReadContext) throws -> MenuPathRoleRead {
        var value: CFTypeRef?
        let error = try checkedAXCall(node, context: context) {
            AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &value)
        }
        switch error {
        case .success:
            guard let role = value as? String else { throw MenuPathReadFailure(kind: .readError) }
            return .value(role)
        case .noValue, .attributeUnsupported:
            return .unavailable
        default:
            throw readFailure(error)
        }
    }

    func label(of node: AXUIElement, context: MenuPathReadContext) throws -> MenuPathLabelRead {
        var value: CFTypeRef?
        let error = try checkedAXCall(node, context: context) {
            AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &value)
        }
        switch error {
        case .success:
            guard let title = value as? String else { throw MenuPathReadFailure(kind: .readError) }
            return .value(title)
        case .noValue, .attributeUnsupported:
            return .unavailable
        default:
            throw readFailure(error)
        }
    }

    func children(of node: AXUIElement,
                  maximumCount: Int,
                  context: MenuPathReadContext) throws -> MenuPathChildrenRead<AXUIElement> {
        var initialCount: CFIndex = 0
        let initialError = try checkedAXCall(node, context: context) {
            AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &initialCount)
        }
        switch initialError {
        case .success: break
        case .noValue, .attributeUnsupported: return .incomplete
        default: throw readFailure(initialError)
        }
        guard initialCount >= 0 else { throw MenuPathReadFailure(kind: .readError) }
        guard initialCount <= CFIndex(maximumCount) else {
            return .exceededLimit(observedAtLeast: Int(initialCount))
        }

        if initialCount == 0 {
            var confirmedCount: CFIndex = -1
            let confirmationError = try checkedAXCall(node, context: context) {
                AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &confirmedCount)
            }
            guard confirmationError == .success, confirmedCount == 0 else {
                if confirmationError != .success && confirmationError != .noValue
                    && confirmationError != .attributeUnsupported {
                    throw readFailure(confirmationError)
                }
                return .incomplete
            }
            return .complete([])
        }

        let first = try copyChildren(of: node, count: initialCount, context: context)
        guard let firstChildren = first else { return .incomplete }

        var middleCount: CFIndex = -1
        let middleError = try checkedAXCall(node, context: context) {
            AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &middleCount)
        }
        guard middleError == .success, middleCount == initialCount else {
            if middleError != .success && middleError != .noValue
                && middleError != .attributeUnsupported {
                throw readFailure(middleError)
            }
            return .incomplete
        }

        let second = try copyChildren(of: node, count: initialCount, context: context)
        guard let secondChildren = second else { return .incomplete }

        var finalCount: CFIndex = -1
        let finalError = try checkedAXCall(node, context: context) {
            AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &finalCount)
        }
        guard finalError == .success, finalCount == initialCount,
              sameChildren(firstChildren, secondChildren) else {
            if finalError != .success && finalError != .noValue
                && finalError != .attributeUnsupported {
                throw readFailure(finalError)
            }
            return .incomplete
        }
        return .complete(firstChildren)
    }

    func focusedWindowElement(from appElement: AXUIElement) throws -> AXUIElement? {
        var value: CFTypeRef?
        let error = try checkedAXCall(appElement, context: nil) {
            AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value)
        }
        switch error {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
                throw MenuPathReadFailure(kind: .readError)
            }
            let window = value as! AXUIElement
            try verifyOwner(window, context: nil)
            return window
        case .noValue, .attributeUnsupported:
            return nil
        default:
            throw readFailure(error)
        }
    }

    /// AXPress is allowed only for a resolved menu item with one complete AXMenu child
    /// whose complete child list is empty. This rejects ordinary leaf actions and avoids
    /// toggling an already-exposed submenu.
    func canOpenSubmenu(_ node: AXUIElement) throws -> Bool {
        var roleValue: CFTypeRef?
        let roleError = try checkedAXCall(node, context: nil) {
            AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
        }
        guard roleError == .success, let nodeRole = roleValue as? String else {
            if roleError != .success && roleError != .noValue && roleError != .attributeUnsupported {
                throw readFailure(roleError)
            }
            return false
        }
        guard nodeRole == "AXMenuBarItem" || nodeRole == "AXMenuItem" else { return false }

        let context = MenuPathReadContext(
            check: { try self.check(context: nil) },
            remaining: { try self.remainingNanoseconds(context: nil) })
        let submenu: AXUIElement
        switch try children(of: node, maximumCount: 128, context: context) {
        case .complete(let exposedChildren) where exposedChildren.count == 1:
            submenu = exposedChildren[0]
        case .complete, .incomplete, .exceededLimit:
            return false
        }
        guard case .value("AXMenu") = try role(of: submenu, context: context) else { return false }
        switch try children(of: submenu, maximumCount: 128, context: context) {
        case .complete(let items) where items.isEmpty:
            break
        case .complete, .incomplete, .exceededLimit:
            return false
        }

        var rawActions: CFArray?
        let actionError = try checkedAXCall(node, context: nil) {
            AXUIElementCopyActionNames(node, &rawActions)
        }
        guard actionError == .success, let rawActions, let actions = rawActions as? [String] else {
            if actionError != .success && actionError != .noValue && actionError != .attributeUnsupported {
                throw readFailure(actionError)
            }
            return false
        }
        return actions.contains(kAXPressAction as String)
    }

    /// AXPress is allowed on a requested final target only when it is an AXMenuItem,
    /// its complete direct children prove it is not a submenu, and AXPress is available.
    func canPressLeafTarget(_ node: AXUIElement) throws -> Bool {
        guard case .value("AXMenuItem") = try role(of: node, context: targetPressContext()) else {
            return false
        }
        let context = targetPressContext()
        let childRoles: [String]
        switch try children(of: node, maximumCount: 128, context: context) {
        case .complete(let children):
            var roles: [String] = []
            for child in children {
                switch try role(of: child, context: context) {
                case .value(let role):
                    guard let role else { return false }
                    roles.append(role)
                case .unavailable:
                    return false
                }
            }
            childRoles = roles
        case .incomplete, .exceededLimit:
            return false
        }

        var rawActions: CFArray?
        let actionError = try checkedAXCall(node, context: context) {
            AXUIElementCopyActionNames(node, &rawActions)
        }
        guard actionError == .success, let rawActions, let actions = rawActions as? [String] else {
            if actionError != .success && actionError != .noValue && actionError != .attributeUnsupported {
                throw readFailure(actionError)
            }
            return false
        }
        return MenuPathTargetPressPolicy.isEligible(role: "AXMenuItem", childrenComplete: true,
                                                    childRoles: childRoles,
                                                    pressActionAvailable: actions.contains(kAXPressAction as String))
    }

    func pressTarget(_ node: AXUIElement,
                     validateBeforeSend: () throws -> AXUIElement,
                     authorizeBeforeSend: () throws -> Void,
                     willSend: () -> Void,
                     didReturn: (Bool) -> Void) throws {
        guard try canPressLeafTarget(node) else { throw MenuPathReadFailure(kind: .staleElement) }
        try verifyOwner(node, context: nil)
        try setMessagingTimeout(node, context: nil)
        try check(context: nil)
        let dispatchNode = try validateBeforeSend()
        guard CFEqual(node, dispatchNode), try canPressLeafTarget(dispatchNode) else {
            throw MenuPathReadFailure(kind: .staleElement)
        }
        try verifyOwner(dispatchNode, context: nil)
        try check(context: nil)
        try authorizeBeforeSend()
        willSend()
        let error = AXUIElementPerformAction(dispatchNode, kAXPressAction as CFString)
        didReturn(error == .success)
        guard error == .success else { throw readFailure(error) }
        try check(context: nil)
        try verifyProcessStart()
        try verifyOwner(dispatchNode, context: nil)
    }

    private func targetPressContext() -> MenuPathReadContext {
        MenuPathReadContext(
            check: { try self.check(context: nil) },
            remaining: { try self.remainingNanoseconds(context: nil) })
    }

    func pressSubmenu(_ node: AXUIElement,
                      validateBeforeSend: () throws -> AXUIElement,
                      authorizeBeforeSend: () throws -> Void,
                      willSend: () -> Void) throws {
        guard try canOpenSubmenu(node) else { throw MenuPathReadFailure(kind: .staleElement) }
        try verifyOwner(node, context: nil)
        try setMessagingTimeout(node, context: nil)
        try check(context: nil)
        let dispatchNode = try validateBeforeSend()
        guard CFEqual(node, dispatchNode) else { throw MenuPathReadFailure(kind: .staleElement) }
        guard try canOpenSubmenu(dispatchNode) else { throw MenuPathReadFailure(kind: .staleElement) }
        try verifyOwner(dispatchNode, context: nil)
        try check(context: nil)
        try authorizeBeforeSend()
        willSend()
        let error = AXUIElementPerformAction(dispatchNode, kAXPressAction as CFString)
        try check(context: nil)
        try verifyProcessStart()
        try verifyOwner(dispatchNode, context: nil)
        guard error == .success else { throw readFailure(error) }
    }

    private func copyChildren(of node: AXUIElement, count: CFIndex,
                              context: MenuPathReadContext) throws -> [AXUIElement]? {
        var rawChildren: CFArray?
        let error = try checkedAXCall(node, context: context) {
            AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, count, &rawChildren)
        }
        switch error {
        case .success:
            guard let rawChildren, CFGetTypeID(rawChildren) == CFArrayGetTypeID(),
                  let children = rawChildren as? [AXUIElement], children.count == Int(count) else {
                return nil
            }
            return children
        case .noValue, .attributeUnsupported:
            return nil
        default:
            throw readFailure(error)
        }
    }

    private func sameChildren(_ first: [AXUIElement], _ second: [AXUIElement]) -> Bool {
        first.count == second.count && zip(first, second).allSatisfy(CFEqual)
    }

    private func checkedAXCall(_ element: AXUIElement,
                               context: MenuPathReadContext?,
                               _ call: () -> AXError) throws -> AXError {
        try verifyOwner(element, context: context)
        try setMessagingTimeout(element, context: context)
        let error = call()
        try check(context: context)
        guard error != .cannotComplete else {
            throw MenuPathReadFailure(kind: .appNotAnswering)
        }
        try verifyProcessStart()
        try verifyOwner(element, context: context)
        return error
    }

    private func verifyOwner(_ element: AXUIElement, context: MenuPathReadContext?) throws {
        try setMessagingTimeout(element, context: context)
        var ownerPID: pid_t = 0
        let error = AXUIElementGetPid(element, &ownerPID)
        try check(context: context)
        guard error == .success else { throw readFailure(error) }
        guard ownerPID == expectedPID else { throw MenuPathReadFailure(kind: .staleElement) }
        try verifyProcessStart()
    }

    private func setMessagingTimeout(_ element: AXUIElement,
                                    context: MenuPathReadContext?) throws {
        let remaining = try remainingNanoseconds(context: context)
        let seconds = min(0.25, Double(remaining) / 1_000_000_000)
        guard seconds > 0 else { throw MenuPathReadInterruption.timedOut }
        AXUIElementSetMessagingTimeout(element, Float(seconds))
    }

    private func remainingNanoseconds(context: MenuPathReadContext?) throws -> UInt64 {
        try check(context: context)
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < operationDeadline else { throw MenuPathReadInterruption.timedOut }
        let operationRemaining = operationDeadline - now
        let contextRemaining = try context?.remainingNanoseconds() ?? UInt64.max
        return min(operationRemaining, contextRemaining)
    }

    private func check(context: MenuPathReadContext?) throws {
        try context?.checkActive()
        if cancellation.isCancelled { throw MenuPathReadInterruption.cancelled }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < operationDeadline else { throw MenuPathReadInterruption.timedOut }
        try verifyProcessStart()
    }

    private func verifyProcessStart() throws {
        guard let current = processStartTime(expectedPID),
              current.tv_sec == expectedStart.tv_sec,
              current.tv_usec == expectedStart.tv_usec else {
            throw MenuPathReadFailure(kind: .staleElement)
        }
    }

    private func readFailure(_ error: AXError) -> MenuPathReadFailure {
        switch error {
        case .apiDisabled: return MenuPathReadFailure(kind: .permissionDenied)
        case .cannotComplete: return MenuPathReadFailure(kind: .appNotAnswering)
        case .invalidUIElement: return MenuPathReadFailure(kind: .staleElement)
        default: return MenuPathReadFailure(kind: .readError)
        }
    }
}

// CoreGraphics exports this window-local coordinate setter on current macOS releases, but omits it from the
// public SDK headers. Resolve it only for the explicit visual mouse path; if absent, fail before posting.
private enum QuartzWindowLocation {
    typealias Setter = @convention(c) (UnsafeRawPointer, Double, Double) -> Void
    private static let framework = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL)
    private static let symbol = framework.flatMap { dlsym($0, "CGEventSetWindowLocation") }

    static func set(_ event: CGEvent, topLeftPoint: CGPoint) -> Bool {
        guard let symbol else { return false }
        let setter = unsafeBitCast(symbol, to: Setter.self)
        setter(Unmanaged.passUnretained(event).toOpaque(), Double(topLeftPoint.x), Double(topLeftPoint.y))
        return true
    }
}

private final class MouseEventNumberCounter {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value = value == Int.max ? 1 : value + 1
        return value
    }
}

private let mouseEventNumberCounter = MouseEventNumberCounter()

private struct DisplayGeometry: Equatable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let modePixelWidth: Int
    let modePixelHeight: Int
    let backingScaleFactor: CGFloat?
    let rotation: Double
}

private struct ScreenshotWindowTarget {
    let pid: pid_t
    let processStart: timeval
    let appName: String
    let appQuery: String
    let windowID: CGWindowID
    let accessibilityWindowID: CGWindowID?
    let windowRef: String?
    let element: AXUIElement?
    let screenWindow: SCWindow
    var quartzWindow: SkyLightWindowCapture.QuartzWindow?
    let accessibilityMinimized: Bool?
    let title: String?
    let accessibilityTitle: String?
    let frame: CGRect
    var captureMethod: BackgroundWindowCaptureMethod? = nil
}

private enum BackgroundWindowCapturePreference: String {
    case auto
    case skyLight = "skylight"
}

private enum BackgroundWindowCaptureMethod: String {
    case screenCaptureKit = "screen_capture_kit"
    case skyLight = "skylight"
}

private struct BackgroundWindowCapture {
    let image: CGImage
    let method: BackgroundWindowCaptureMethod
    let quartzWindow: SkyLightWindowCapture.QuartzWindow?
}

private enum ScreenCaptureKitWindowAttempt {
    case image(CGImage)
    case geometryMismatch(String)
}

private enum ScreenshotCoordinateSpace {
    case display(id: CGDirectDisplayID, bounds: CGRect, topology: [DisplayGeometry])
    case window(ScreenshotWindowTarget, topology: [DisplayGeometry])
}

private struct CaptureSize {
    let screenshotID: String
    let width: Int
    let height: Int
    let coordinates: ScreenshotCoordinateSpace
    // The app in front and its window when the screenshot was taken, so a click aimed at an app can be
    // refused when the screen it lands on is no longer the one in the screenshot.
    let focusedPID: pid_t?
    let focusedProcessStart: timeval?
    let windowFrame: CGRect?
    let focusedWindowElement: AXUIElement?
    let generationStamp: TargetProcessObservationStamp
    var redactedRects: [CGRect] = []
    var ocrMarkerRects: [CGRect] = []
    // Retain only indexed numeric bounds, tied to this exact marked screenshot; never store OCR text here.
    var numberedOCRCandidateScreenshotID: String?
    var ocrCandidateBoundsByIndex: [Int: ScreenshotMarkup.PixelRect] = [:]
}

private struct VisualMouseAuthorizationEntry {
    let screenshotID: String
    let windowID: CGWindowID
    let targetIdentity: AppAccessPolicyAXProcessIdentity?
}

private struct ScreenshotCapture {
    let screenshotID: String
    let image: NSBitmapImageRep
    let jpeg: Data
    let info: [String: Any]
    let coordinateCapture: CaptureSize?
}

private struct ComputerUseSession {
    let screenshotID: String
    let appQuery: String
    let frame: ComputerUseScreen.Frame
    let keyboardReady: Bool
    let targetIdentity: TargetProcessIdentity
    let generationStamp: TargetProcessObservationStamp

    var screenshotIdentity: ComputerUseScreenshotIdentity {
        let surface = frame.surface
        return ComputerUseScreenshotIdentity(
            screenshotID: screenshotID, pid: surface.pid,
            processStartSeconds: Int64(surface.processStart.tv_sec),
            processStartMicroseconds: Int64(surface.processStart.tv_usec),
            windowID: surface.windowID, background: surface.background,
            fullResolution: surface.fullResolution
        )
    }
}

private struct ComputerUseRegionWaitRequest {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    let stableForMilliseconds: Int
    let timeoutMilliseconds: Int
    let requiresChange: Bool
    let includeTextDiff: Bool
    let includePixelDiff: Bool
    let normalizedExpectedText: String?
}

private struct ComputerUseRegionWaitContext {
    let request: ComputerUseRegionWaitRequest
    let startedAtNanoseconds: UInt64
    let deadline: ComputerUseWaitDeadline
}

private struct ComputerUseRegionSample {
    let frame: ComputerUseScreen.Frame
    let fingerprint: String
    let expectedTextObserved: Bool?
    let textObservation: ExpectedTextRegion.TextObservation?
    let capturedAtNanoseconds: UInt64
    let foregroundBefore: NSRunningApplication
}

private struct ComputerUseRegionFinalization {
    let screenshotID: String?
    let estimatedImageBytes: Int?
    let frame: ComputerUseScreen.Frame
    let targetIdentity: TargetProcessIdentity?
    let generationStamp: TargetProcessObservationStamp?
    let response: [String: Any]
}

private struct ComputerUseAccessibilityObservation {
    let complete: Bool?
    let stoppedBy: String?
    let pairedToImage: Bool
    let windowID: CGWindowID?
    let matchReason: String?
    let reason: String?
    let tree: [String: Any]?
    let code: String?
    let retry: String?

    init(complete: Bool?, stoppedBy: String?, pairedToImage: Bool, windowID: CGWindowID? = nil,
         matchReason: String?, reason: String?, tree: [String: Any]?,
         code: String? = nil, retry: String? = nil) {
        self.complete = complete
        self.stoppedBy = stoppedBy
        self.pairedToImage = pairedToImage
        self.windowID = windowID
        self.matchReason = matchReason
        self.reason = reason
        self.tree = tree
        self.code = code
        self.retry = retry
    }

    var status: String {
        guard tree != nil else { return "unavailable" }
        return complete == true ? "complete" : "partial"
    }

    var json: [String: Any] {
        ["status": status,
         "complete": complete.map { $0 as Any } ?? NSNull(),
         "stopped_by": stoppedBy.map { $0 as Any } ?? NSNull(),
         "paired_to_image": pairedToImage,
         "window_id": windowID.map { Int($0) as Any } ?? NSNull(),
         "match_reason": matchReason.map { $0 as Any } ?? NSNull(),
         "reason": reason.map { $0 as Any } ?? NSNull(),
         "code": code.map { $0 as Any } ?? NSNull(),
         "retry": retry.map { $0 as Any } ?? NSNull(),
         "tree": tree.map { $0 as Any } ?? NSNull()]
    }
}

private typealias VisualKeyboardExpectation = (
    targetPID: pid_t,
    windowID: CGWindowID,
    foregroundPID: pid_t,
    responder: AXUIElement?
)

// The app parameter: a running app with a Dock icon, and what the tool does with it.
private func appProperty(_ use: String) -> [String: Any] {
    ["type": "string", "description": "A running app with a Dock icon, by name or bundle ID, such as TextEdit. \(use)"]
}

private func screenshotValidWindowFrame(_ frame: CGRect) -> Bool {
    frame.origin.x.isFinite && frame.origin.y.isFinite && frame.width.isFinite && frame.height.isFinite
        && frame.width > 0 && frame.height > 0
}

private func screenshotFramesMatch(_ first: CGRect, _ second: CGRect) -> Bool {
    screenshotValidWindowFrame(first) && screenshotValidWindowFrame(second)
        && abs(first.minX - second.minX) <= 1 && abs(first.minY - second.minY) <= 1
        && abs(first.width - second.width) <= 1 && abs(first.height - second.height) <= 1
}

private func screenshotWindowTitle(_ title: String?) -> String? {
    guard let title else { return nil }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func screenshotWindowTitlesMatch(_ screenTitle: String?, _ accessibilityTitle: String?) -> Bool {
    screenshotWindowTitle(screenTitle) == screenshotWindowTitle(accessibilityTitle)
}

private let activationTimeout: TimeInterval = 2
private let focusPollInterval: TimeInterval = 0.05
// Gives the target app time to read the clipboard before the previous contents are restored.
private let pasteSettleMicroseconds: useconds_t = 500_000
// Background input goes straight to the app's process, a little apart so it keeps the order, and the field is read
// back after a moment.
private let backgroundKeyMicroseconds: useconds_t = 5_000
private let backgroundSettleMicroseconds: useconds_t = 300_000
// The most UTF-16 units one key event carries; a character longer than this cannot be typed in the background.
private let backgroundUnitsPerEvent = 20
// How much of a field's text is read back to check background input.
private let backgroundValueLimit = 1_000_000
// Focused roles that take typed text, so background keys cannot press a button or toggle a box instead.
private let backgroundTextRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

// The process of the running recording (recordingScript), or 0. It is stopped when the server ends, so a recording
// does not go on after the client has quit. A signal handler reads it, so it is a plain global.
private var runningRecordingPID: pid_t = 0

// Asks the running recording to stop. Safe to call from a signal handler.
private func stopRunningRecording() {
    let pid = runningRecordingPID
    if pid > 0 { kill(pid, SIGINT) }
}

private struct Recording {
    // Nil for a recording that ended before this version took over from the one that made it.
    let process: Process?
    let path: URL
    let duration: Int
    let startedAt: Date
    var isRunning: Bool { process?.isRunning ?? false }
}

private final class ApplicationOpenResult: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?
    private var errorDescription: String?
    private var didComplete = false

    func finish(_ application: NSRunningApplication?, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        self.application = application
        self.errorDescription = error?.localizedDescription
        didComplete = true
    }

    var result: (application: NSRunningApplication?, errorDescription: String?, didComplete: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (application, errorDescription, didComplete)
    }
}

// How much of an app mac_ui_tree reads, and why it stopped early. Elements whose children are not all listed
// carry more_children and a ref, so the agent can read below them with root.
private struct TreeBudget {
    var remaining: Int
    let deadline: Date
    // "element_limit", "time_limit", or "app_not_answering" once the read was cut short.
    var stopped: String?
    var observed = 0
    // Elements the app did not answer for in time.
    var unanswered = 0
    // AX calls that failed without being a normal missing/unsupported attribute.
    var readErrors = 0

    // Whether another element may be read, recording why not.
    mutating func allows() -> Bool {
        if stopped != nil { return false }
        // An app that did not answer once is busy, and every further question would wait out the timeout.
        if unanswered > 0 { stopped = "app_not_answering" } else if remaining <= 0 { stopped = "element_limit" } else if Date() >= deadline { stopped = "time_limit" }
        return stopped == nil
    }
}

private typealias WebAccessibilityRequest = (report: [String: Any], stoppedBy: String?, unanswered: Int, readErrors: Int)

// An Accessibility call that fails with cannotComplete only counts as the app not answering when it took at
// least this long; apps also return that error at once for other reasons.
private let axSlowCall: TimeInterval = 1

// Whether an Accessibility call failed because the app did not answer in time.
private func timedOut(_ call: () -> AXError) -> (error: AXError, timedOut: Bool) {
    let started = Date()
    let error = call()
    return (error, error == .cannotComplete && Date().timeIntervalSince(started) >= axSlowCall)
}

// mac_ui_tree reads at most this many elements, for at most this long, so a huge or slow app cannot stall it.
private let treeElementLimit = 200
private let treeDirectChildPageLimit = treeElementLimit - 1
private let treeTimeLimit: TimeInterval = 5

// mac_find and mac_wait stop after this many elements or this depth, so a huge app cannot stall them.
private let searchNodeLimit = 5000
private let searchDepthLimit = 40

// Limits and choices that the tool schemas, their descriptions, and the argument checks all use.
private let treeDepthLimit = 8
private let treeDefaultDepth = 5
private let findMatchLimit = 50
private let findDefaultLimit = 20
private let waitMinSeconds = 0.5
private let waitMaxSeconds = 30.0
private let waitDefaultSeconds = 10.0
private let textLimit = 2000
private let recordingSecondsLimit = 120

// screencapture takes about half a second to start recording, so the time limit is that much longer, and a
// recording is at least as long as asked for.
private let recordingStartAllowance = 1
// How long mac_record_stop waits for screencapture to finish the file: until the recording script has killed it.
private let recordingStopSeconds = Double(recordingKillSeconds + 5)
private let scrollLimit = 20
private let mouseActions = ["move", "click", "double_click", "right_click", "drag"]
private let computerUseActions = ["screenshot", "zoom", "wait_region", "click", "double_click", "triple_click", "right_click", "middle_click", "move", "drag", "scroll", "type", "key"]
private let windowActions = ["list", "focus", "move", "resize", "minimize", "restore"]
private let keyModifiers = ["cmd", "shift", "alt", "ctrl"]
// Tools that send input or perform a bounded per-app mutation, and how long another server's operation is serialized.
private let inputTools: Set<String> = ["mac_mouse", "mac_scroll", "mac_type_text", "mac_paste_file", "mac_paste_clipboard", "mac_key", "mac_ax_action", "mac_ax_select_text", "mac_browser_action", "mac_browser_navigate", "mac_browser_download", "mac_screenshot", "mac_computer_use", "mac_agent_display", "mac_record_start", "mac_record_stop", "mac_request_screen_recording", "mac_launch_app", "mac_prepare_web_accessibility", "mac_curtain_enable"]
private let appLaunchWaitSeconds: TimeInterval = 10
private let inputLockSeconds: TimeInterval = 10
// MacControl.app, whose screen-saver-level windows are the Screen Curtain's panels.
private let curtainAppBundleID = "tw.com.eaman.MacControl"

// mac_key names of keys that do not type a character, and their virtual key codes, which are the same on
// every layout.
private let namedKeyCodes: [String: CGKeyCode] = [
    "enter": 36, "return": 36, "tab": 48, "space": 49, "backspace": 51,
    "escape": 53, "esc": 53, "delete": 117, "forwarddelete": 117, "help": 114, "home": 115, "end": 119,
    "pageup": 116, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
    "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90
]
// Key names for the schema, in a readable order.
private let namedKeys = namedKeyCodes.keys.sorted { a, b in
    let (fa, fb) = (Int(a.dropFirst()) , Int(b.dropFirst()))
    if a.hasPrefix("f"), b.hasPrefix("f"), let fa, let fb { return fa < fb }
    return a < b
}

// Where characters are on a US keyboard, used only when the current layout cannot be read.
private let usKeyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8,
    "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
    "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50
]

// The key that types each character without modifiers on the keyboard layout in use, so cmd+z presses the key
// marked Z on AZERTY or Dvorak too. macOS matches cmd shortcuts on non-Latin layouts, such as Russian, against
// the Latin layout it uses with them, so that layout is the one read.
private func layoutKeyCodes() -> [String: CGKeyCode]? {
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
    // The layout data belongs to the input source, so the source must stay alive while it is read.
    return withExtendedLifetime(source) { () -> [String: CGKeyCode]? in
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            func character(_ code: Int, shift: Bool) -> String? {
                var deadKeys: UInt32 = 0
                var length = 0
                var characters = [UniChar](repeating: 0, count: 4)
                let modifiers = shift ? UInt32(shiftKey >> 8) & 0xFF : 0
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count, &length, &characters)
                guard status == noErr, length > 0 else { return nil }
                let text = String(utf16CodeUnits: characters, count: length).lowercased()
                guard text.count == 1, text.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }) else { return nil }
                return text
            }
            let keypad: Set<Int> = [65, 67, 69, 75, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
            let mainKeys = (0..<128).filter { !keypad.contains($0) && !namedKeyCodes.values.contains(CGKeyCode($0)) }
            var codes: [String: CGKeyCode] = [:]
            for code in mainKeys { if let text = character(code, shift: false), codes[text] == nil { codes[text] = CGKeyCode(code) } }
            // On AZERTY the top row types digits only with shift, and macOS matches cmd+1 to that key, so it is
            // preferred over the keypad.
            for code in mainKeys {
                if let text = character(code, shift: true), text.count == 1, text.first!.isASCII, text.first!.isNumber, codes[text] == nil {
                    codes[text] = CGKeyCode(code)
                }
            }
            for code in keypad.sorted() { if let text = character(code, shift: false), codes[text] == nil { codes[text] = CGKeyCode(code) } }
            return codes.isEmpty ? nil : codes
        }
    }
}

// mac_ax_action names and the Accessibility actions they perform. set_value and focus set attributes instead.
private let axActionNames: [String: String] = [
    "press": kAXPressAction, "show_menu": kAXShowMenuAction,
    "increment": kAXIncrementAction, "decrement": kAXDecrementAction,
    "confirm": kAXConfirmAction, "cancel": kAXCancelAction, "raise": kAXRaiseAction,
    "scroll_to_visible": "AXScrollToVisible"
]
// Actions that set a true-or-false attribute, with the attributes to try in order. Outline rows use
// AXDisclosing; other expandable elements use AXExpanded.
private let axStateActions: [String: (attributes: [String], value: Bool)] = [
    "select": (["AXSelected"], true), "deselect": (["AXSelected"], false),
    "expand": (["AXExpanded", "AXDisclosing"], true), "collapse": (["AXExpanded", "AXDisclosing"], false)
]
// Every mac_ax_action action, in the order shown to agents.
private let axAllActions = ["press", "show_menu", "increment", "decrement", "confirm", "cancel", "raise",
                            "scroll_to_visible", "set_value", "focus", "select", "deselect", "expand", "collapse",
                            "check", "uncheck"]
// Web content offers these on nearly every node, so they alone do not earn a ref.
private let axWeakActions: Set<String> = ["show_menu", "focus", "scroll_to_visible"]
// Some menus and pop-ups only return from an action after they close; without a limit the server would hang.
private let axMessagingTimeout: Float = 2

private final class MacControlServer: MCPServer {
    private static let dialogInspectFilenameOptInError =
        "include_filenames must be an exact boolean; pass true only to inspect selected AX filenames."

    let name = "mac-control"
    private var operationPromptClientName = OperationPromptPresenter.localizedUnknownClientName
    private let occlusionKeepAliveOwnerID = UUID()
    private var occlusionKeepAliveWasUsed = false
    let instructions = "Use mac_status first. If Accessibility has no usable tree for a named app while OS Accessibility permission is granted, use mac_computer_use with action=screenshot; optionally set include_accessibility=true for a bounded AX tree paired only when process, window ID, and position match. If AX succeeds without pixels, the result has no screenshot_id. Inspect the image, then perform one action with that screenshot's unexpired screenshot_id; every action returns a fresh image and one-use ID. Up to six background-window observations can remain available independently for 60 seconds within a bounded image-memory budget; another window's screenshot does not invalidate them. A foreground capture or existing global safety invalidation clears them. Default background:true preserves the real foreground app and pointer. Use background:false only when deliberately choosing visible desktop input on the screenshot call, and repeat that mode with every action. Typing and keys require a visual click in that same window and are refused during Secure Event Input or for protected authentication apps. AX-less visual input does not inspect control password roles; a third-party secure field may be unidentifiable if it does not enable Secure Event Input. For other named-app work, use mac_find or mac_ui_tree without activating it, then mac_ax_action with the same app and background:true. To select exact text or place a caret in an already focused native text field, use mac_ax_select_text with its current ref and the exact expected full field text; it never changes field contents or focus. If a Chromium/Electron app has a sparse Accessibility tree, call mac_prepare_web_accessibility for that named app, then inspect its returned tree. If AX cannot locate or operate a visible control, prefer mac_computer_use with the exact target app and action=screenshot, background:true; inspect the returned image, then issue one mac_computer_use action at a time against the same app/window and background:true using that image's fresh, unexpired screenshot_id. Inspect the returned image before any next action; each action consumes its ID and returns a new one-use ID, so never reuse a stale ID. mac_computer_use screenshot IDs are distinct from mac_screenshot/mac_screenshot_markup IDs used by mac_mouse and must never be interchanged. Before each later action, inspect the latest image; preserve the secure-input, protected-authentication, and password protections below, and never blindly retry an action whose outcome may be unknown. Keep mac_screenshot or mac_screenshot_markup followed by mac_mouse as a secondary fallback only when mac_computer_use is unavailable; use that screenshot's exact fresh ID with mac_mouse background:true, method=mouse, at the visible control's image coordinates. mac_mouse method=sky_click is an explicit experimental SkyLight route for a left click or double-click in that exact visible background window; it requires its exact fresh screenshot_id, app, and background:true. mac_computer_use action=click or action=double_click may separately set method=sky_click to use that tool’s exact one-use screenshot_id and process/window identity without AX point lookup; it requires background:true and leaves the physical cursor in place. The two tools’ screenshot IDs are not interchangeable. This route refuses protected authentication processes, active Secure Event Input, changed foreground, and unavailable SkyLight SPI. It does no per-control AX lookup, so third-party password fields may be unidentifiable if they do not enable Secure Event Input. For the preferred mac_computer_use path, inspect the click's returned image, then type or press a key only by issuing the next single mac_computer_use action=type or action=key with the latest fresh screenshot_id against the same app/window and background:true; inspect its returned image before continuing. Keep mac_key and mac_type_text only in the secondary legacy path: before each legacy input, capture and inspect a fresh screenshot with mac_screenshot or mac_screenshot_markup, then use that screenshot's exact fresh screenshot_id only for one legacy mac_mouse, mac_key, or mac_type_text action with the same app and background:true. Inspect the app before any next action and obtain a new legacy screenshot_id for it. Never pass a mac_computer_use screenshot_id to legacy mac_mouse/mac_key/mac_type_text. key_method=auto keeps existing AX/process routing. Explicit key_method=sky_key uses a temporary target-only key-window state and ordinary process-targeted key events for a non-secure text field or focused AXGroup in the captured window. For an AXGroup or AX-less custom editor with only a proven sole window, it uses the existing window-numbered process route and reports key_method=windowed unless the AX window positively confirms key focus. It is limited to editing keys and does not support menu shortcuts. Secure Event Input must be off. The real foreground app must be known and unchanged from the screenshot. SkyLight input requires runtime SPI support and macOS event-post authorization and may be unavailable. Posting is not receipt confirmation; each visual screenshot authorizes only one input attempt. Default visual keyboard input and key_method=windowed consume the screenshot on the first key post; sky_key consumes it when the target-only focus attempt begins. Never use a display screenshot ID or reuse an older ID. SkyLight keyboard results have verified=false; inspect the app before another effect and do not blindly repeat Enter, Return, or a call whose retry is \"check\", since it may have happened. Protected authentication UI, hidden/minimized windows, and stale scope are refused. The AX-less visual route cannot confirm a per-control password role; inspect the target type before sending sensitive keys. Default display screenshots use display coordinates. Never use a window screenshot's coordinates as desktop coordinates. A failed call also returns JSON with code, delivered, and retry; follow retry, and check the app before repeating an action whose retry is \"check\", since it may have happened. A mac_ax_action result says whether it was verified; when verified is false, read the app before relying on the result. Ask the user before irreversible actions."

    private var lastCapture: CaptureSize?
    private var computerUseSessions = ComputerUseSessionRegistry<ComputerUseSession>()
    private var userHandoffObservationHistory = UserHandoffObservationHistory()
    private lazy var lastCurtainPhase = curtainCheck().phase
    private var recordings: [String: Recording] = [:]
    private var parkedAgentDisplayRecordIDs: Set<UUID> = []
    private let parkedAgentDisplayLock = NSLock()
    // A new version could not stop a recording this one started, so a running one is waited for. Ended ones are
    // handed over, so they can still be found; the newest are enough, and keep the handoff small.
    var canUpdate: Bool {
        !recordings.values.contains { $0.isRunning }
            && (!occlusionKeepAliveWasUsed || !WindowOcclusionKeepAlive.shared.hasManagedState)
    }

    deinit {
        if occlusionKeepAliveWasUsed {
            let keepAlive = WindowOcclusionKeepAlive.shared
            let released = keepAlive.release(owner: occlusionKeepAliveOwnerID)
            if !released || keepAlive.hasManagedState { keepAlive.releaseAll() }
        }
    }

    private func releaseComputerUseOcclusionKeepAlive() {
        guard occlusionKeepAliveWasUsed else { return }
        let keepAlive = WindowOcclusionKeepAlive.shared
        let released = keepAlive.release(owner: occlusionKeepAliveOwnerID)
        if keepAlive.hasManagedState { keepAlive.releaseAll() }
        if released && !keepAlive.hasManagedState {
            occlusionKeepAliveWasUsed = false
        }
    }
    private static let recordingsHandedOver = 100
    var updateState: [String: Any] {
        let newest = recordings.sorted { $0.value.startedAt > $1.value.startedAt }.prefix(Self.recordingsHandedOver)
        return ["recordings": newest.map { id, entry -> [String: Any] in
            ["id": id, "path": entry.path.path, "duration": entry.duration, "started_at": entry.startedAt.timeIntervalSince1970]
        }]
    }

    func restore(_ updateState: [String: Any]) {
        for saved in updateState["recordings"] as? [[String: Any]] ?? [] {
            guard let id = saved["id"] as? String, let path = saved["path"] as? String, let duration = saved["duration"] as? Int,
                  let startedAt = saved["started_at"] as? Double else { continue }
            recordings[id] = Recording(process: nil, path: URL(fileURLWithPath: path), duration: duration,
                                       startedAt: Date(timeIntervalSince1970: startedAt))
        }
    }
    private let refs = RefRegistry()
    private let browserControl = BrowserControl()
    // Shared with the other mac-control servers of this user, which other clients start.
    private let inputLock = SharedLock("input")
    private let targetProcessScheduler = TargetProcessScheduler()
    // The one connection is single-threaded; this pins app-name handlers to the process that owns the lease.
    private var activeTargetProcessIdentity: TargetProcessIdentity?
    private var activeObservationStamp: TargetProcessObservationStamp?
    // The running call's cancellation; calls run one at a time.
    private var cancellation = Cancellation()
    // The app this server runs under, such as the terminal, Claude, or Codex: the nearest parent process with a
    // Dock icon. Input that reaches it without being aimed at it could answer the agent's own prompts. There is
    // none when the server runs under tmux or another process that launchd started.
    // The parent is read at startup: if it exits later, the server is moved under launchd and the host is lost.
    private let parentPID = getppid()
    private lazy var hostApp: NSRunningApplication? = {
        var pid = parentPID
        while pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular { return app }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
            pid = info.kp_eproc.e_ppid
        }
        return nil
    }()

    let tools: [[String: Any]] = {
        let role: [String: Any] = ["type": "string", "description": "Accessibility role, with or without the AX prefix, such as button or AXTextField."]
        let text: [String: Any] = ["type": "string", "description": "Text to look for in the title, description, or value, ignoring case."]
        let exact: [String: Any] = ["type": "boolean", "description": "Match the whole text instead of part of it. Default false."]
        let searchRoot: [String: Any] = ["type": "string", "description": "A ref to search below instead of all of the app's windows."]
        let searchArea: [String: Any] = ["type": "string", "enum": ["windows", "menubar"],
                                         "description": "windows (default) searches the app's windows; menubar searches its menu bar menus, whose items can be pressed with mac_ax_action without opening the menu. Not used with root."]
        let readApp = appProperty("Default is the frontmost app.")
        let recordingID: [String: Any] = ["type": "string", "description": "The ID from mac_record_start."]
        // Input tools can do anything the user could, in any app.
        let sendsInput: [String: Any] = ["readOnlyHint": false, "destructiveHint": true, "openWorldHint": true]
        let localAction: [String: Any] = ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": false]
        let readsOnly: [String: Any] = ["readOnlyHint": true, "openWorldHint": false]

        // Output schemas name the fields agents rely on. Objects stay open, so a field added later is no error.
        func output(_ properties: [String: Any], required: [String]) -> [String: Any] {
            ["type": "object", "properties": properties, "required": required]
        }
        func strictObject(_ properties: [String: Any], required: [String]) -> [String: Any] {
            ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
        }
        let string: [String: Any] = ["type": "string"]
        let boolean: [String: Any] = ["type": "boolean"]
        let integer: [String: Any] = ["type": "integer"]
        let optionalString: [String: Any] = ["type": ["string", "null"]]
        let message: [String: Any] = ["type": "string", "description": "What happened, in a sentence."]
        let recognizedTextCandidate: [String: Any] = [
            "type": "object",
            "properties": [
                "text": ["type": "string", "maxLength": ScreenshotMarkup.maximumCandidateTextLength,
                         "description": "OCR text, limited to 512 characters per candidate and a bounded total."],
                "bounds": ["type": "object", "properties": [
                    "x": ["type": "integer", "minimum": 0], "y": ["type": "integer", "minimum": 0],
                    "width": ["type": "integer", "minimum": 1], "height": ["type": "integer", "minimum": 1]
                ], "required": ["x", "y", "width", "height"]],
                "confidence": ["type": "number", "minimum": 0, "maximum": 1],
                "source": ["type": "string", "enum": ["apple_vision"]],
                "screenshot_id": ["type": "string"],
                "verified": ["type": "boolean", "description": "Always false; this is only an OCR suggestion."],
                "text_truncated": ["type": "boolean"],
                "index": ["type": "integer", "minimum": 1, "maximum": ScreenshotMarkup.maximumTextCandidates,
                          "description": "Optional one-based visible marker index; present only when number_ocr_candidates:true."],
                "marker_bounds": ["type": "object", "properties": [
                    "x": ["type": "integer", "minimum": 0], "y": ["type": "integer", "minimum": 0],
                    "width": ["type": "integer", "minimum": 1], "height": ["type": "integer", "minimum": 1]
                ], "required": ["x", "y", "width", "height"],
                   "description": "Optional top-left pixel bounds of the visible input-protected marker; present only when number_ocr_candidates:true."]
            ],
            "required": ["text", "bounds", "confidence", "source", "screenshot_id", "verified", "text_truncated"]
        ]
        let inputApp: [String: Any] = ["type": "string", "description": "The selected target app or frontmost app when input was sent."]
        let keyReceiverApp: [String: Any] = ["type": "string", "description": "The app process the tool targeted with the key event; this does not confirm receipt."]
        let inputWindow: [String: Any] = ["type": ["string", "null"], "description": "The title of the current AX key window, or the captured sole-window route when AX does not expose one; null when unavailable."]
        let keyboardWindow: [String: Any] = ["type": "string", "description": "A window ref from mac_window list. Nothing is sent unless it is the focused window of its app; use mac_window focus with it first. Its app is used when app is left out."]
        let backgroundProperty: [String: Any] = ["type": "boolean", "description": "With no screenshot_id, send to the app's focused, non-password AX text field without bringing it to the front; it must take text and is read back afterwards. With screenshot_id, explicitly use the visual keyboard fallback for the exact latest background window screenshot; the app's current key window or sole-window routing must match, no AX text field is required, another known app must be in front, and Secure Event Input must be off. Requires app. Works while the local Screen Curtain is active only for the legacy AX path; visual fallback requires the curtain off. Default false."]
        let expectedField: [String: Any] = ["type": "string", "description": "Optional expected AX ref from mac_ui_tree, mac_find, or mac_wait. Requires background and app; input is sent only if this exact, current, non-password text field is focused in that app. Mutually exclusive with screenshot_id. It never focuses or presses the field for you. If focus is missing, use set_value for direct content changes when available; use press only if you know it enters edit mode. A focus action may activate the app. For Enter, verify focus first or use an exposed AX submit control."]
        let visualScreenshotID: [String: Any] = ["type": "string", "description": "Explicit visual keyboard fallback only: the opaque ID from the latest successful mac_screenshot or mac_screenshot_markup of this app with background:true. Requires background:true and app; mutually exclusive with field and window. Capture and inspect a fresh window screenshot after a visual mouse click, then use that new ID. Its first keyboard post consumes it; get a new screenshot before another key or text call. A stale or different target is refused."]
        let verified: [String: Any] = ["type": "boolean", "description": "True only when Accessibility read-back shows the expected observable field change for the legacy background AX field path; background shortcuts, visual keyboard fallback, and foreground input always return false. False does not confirm that a posted event was ignored."]
        let eventPosted: [String: Any] = ["type": "boolean", "description": "Whether the tool called the Core Graphics event posting API. This is not confirmation that the process received or handled the event."]
        let foregroundApp: [String: Any] = ["type": ["string", "null"], "description": "The foreground app observed before or after the operation; null means it could not be determined."]
        let foregroundChanged: [String: Any] = ["type": ["boolean", "null"], "description": "Whether the foreground process changed; null means either observation was unavailable."]
        let snapshot: [String: Any] = ["type": ["string", "null"], "description": "The snapshot the refs belong to."]
        let webAXFlag = output([
            "status": ["type": "string", "enum": ["already_enabled", "accepted", "unsupported", "failed", "timed_out", "permission_denied", "not_attempted"]],
            "readback": ["type": "string", "enum": ["enabled", "disabled", "unknown"]]
        ], required: ["status", "readback"])
        let webAXRole = output([
            "status": ["type": "string", "enum": ["read", "unsupported", "failed", "timed_out", "permission_denied", "not_attempted"]],
            "value": optionalString
        ], required: ["status", "value"])
        let webAccessibility = output([
            "status": ["type": "string", "enum": ["complete", "app_not_answering", "permission_denied", "read_error", "time_limit"]],
            "AXManualAccessibility": webAXFlag,
            "AXEnhancedUserInterface": webAXFlag,
            "AXRole": webAXRole
        ], required: ["status", "AXManualAccessibility", "AXEnhancedUserInterface", "AXRole"])
        let elementProperties: [String: Any] = [
            "role": string, "title": string, "value": string, "description": string,
            "ref": ["type": "string", "description": "Given when the element can be acted on, or has children not listed."],
            "actions": ["type": "array", "items": string, "description": "What mac_ax_action can do with the ref."],
            "children": ["type": "array", "description": "The elements below it, each like this one."],
            "more_children": ["type": "integer", "description": "Children not listed. For a wide parent, pass its ref as root with children_offset to page through direct children."],
            "unanswered": ["type": "boolean", "description": "The app did not answer for this element."]
        ]
        let element: [String: Any] = ["type": "object", "properties": elementProperties, "required": ["role"]]
        let elements: [String: Any] = ["type": "array", "items": element]
        let kind: [String: Any] = ["type": "string", "enum": ["menu", "sheet", "dialog", "popover", "panel", "window"]]
        var openedProperties = elementProperties
        openedProperties["kind"] = kind
        let openedSurface: [String: Any] = ["type": "object", "properties": openedProperties, "required": ["kind", "role"]]
        let closedSurface: [String: Any] = ["type": "object", "properties": ["kind": kind, "title": optionalString], "required": ["kind", "title"]]
        let number: [String: Any] = ["type": "number"]
        let point: [String: Any] = ["type": "object", "properties": ["x": number, "y": number]]
        let rectangleProperties: [String: Any] = ["x": number, "y": number, "width": number, "height": number]
        let rectangleFields = ["x", "y", "width", "height"]
        let rectangle: [String: Any] = ["type": "object", "properties": rectangleProperties,
                                        "required": rectangleFields]
        let nullableRectangle: [String: Any] = ["type": ["object", "null"],
                                                "properties": rectangleProperties,
                                                "required": rectangleFields,
                                                "additionalProperties": false]
        let window: [String: Any] = [
            "type": "object",
            "properties": ["app": string, "bundle_id": string, "title": string, "frame": ["type": ["object", "null"], "description": "x, y, width, and height in screen points."],
                           "minimized": boolean, "main": boolean, "focused": boolean, "ref": string]
        ]
        let runningApp: [String: Any] = [
            "type": "object", "properties": [
                "name": string, "bundle_id": string, "pid": integer,
                "activation_policy": ["type": "string", "enum": ["regular", "accessory"]],
                "active": boolean, "hidden": boolean
            ], "required": ["name", "bundle_id", "pid", "activation_policy", "active", "hidden"]
        ]
        let recording = output([
            "recording_id": string, "state": ["type": "string", "enum": ["recording", "ready", "failed"]],
            "duration_seconds": integer, "elapsed_seconds": integer,
            "path": ["type": "string", "description": "The MOV file, once state is ready."], "bytes": integer
        ], required: ["recording_id", "state", "duration_seconds", "elapsed_seconds", "path", "bytes"])
        let agentDisplayRecord = output([
            "record_id": string,
            "pid": integer,
            "window_id": integer,
            "phase": ["type": "string", "enum": ["preparing", "parked", "restoring", "recovery_required"]],
            "source_display_id": integer,
            "original_frame": rectangle,
            "agent_display_id": ["type": ["integer", "null"]],
            "agent_display_frame": nullableRectangle,
            "placed_frame": nullableRectangle
        ], required: ["record_id", "pid", "window_id", "phase", "source_display_id", "original_frame",
                     "agent_display_id", "agent_display_frame", "placed_frame"])
        return BrowserControl.tools + [
            [
                "name": "mac_list_apps",
                "description": "List running GUI apps independently of their windows. Includes regular Dock apps and accessory GUI apps; mac_window targets only regular apps. Requires neither Screen Recording nor Accessibility permission.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "outputSchema": output(["apps": ["type": "array", "items": runningApp], "count": integer], required: ["apps", "count"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_launch_app",
                "description": "Open an installed app selected by its exact registered bundle ID, using Launch Services only. Does not accept a path, URL, or command. Defaults to background launch to preserve the current foreground app; set background false to opt into activation. Refuses a locked session, Screen Curtain, or ambiguous installed/running copies, and returns only with a confirmed PID.",
                "inputSchema": ["type": "object", "properties": [
                    "bundle_id": ["type": "string", "description": "Exact registered bundle ID of one installed app, such as com.apple.TextEdit."],
                    "background": ["type": "boolean", "description": "Do not activate the app or take foreground focus. Default true; set false to opt into activation after a unique process is confirmed."]
                ], "required": ["bundle_id"], "additionalProperties": false],
                "outputSchema": output([
                    "launched": ["type": "boolean", "description": "True for a newly opened process; false when the unique existing process was reused without a reopen event."],
                    "name": string, "bundle_id": string,
                    "pid": ["type": "integer", "description": "The confirmed running process ID."],
                    "active": ["type": "boolean", "description": "True only when Accessibility confirms this PID is in front; false when inactive or unconfirmed."],
                    "message": message
                ], required: ["launched", "name", "bundle_id", "pid", "active", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false]
            ],
            [
                "name": "mac_status",
                "description": "Report macOS Screen Recording and Accessibility permission, whether the screen is locked, the frontmost app, the displays, and this responding Helper's retained computer-use screenshot observation count and estimated image bytes. The observation counts are local to this Helper, not a cross-client total; tokens and target identities are omitted. Call this before controlling the Mac. While screen_locked is true, mouse and keyboard tools refuse to send input.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "outputSchema": output([
                    "screen_recording": boolean, "accessibility": boolean, "display_available": boolean,
                    "screen_locked": ["type": "boolean", "description": "While true, mouse and keyboard tools refuse to send input."],
                    "curtain_state": ["type": "string", "enum": ["off", "preparing", "active", "releasing", "fault"]],
                    "screen_locked_reason": optionalString, "frontmost_app": optionalString, "frontmost_bundle_id": optionalString,
                    "main_display": rectangle.merging(["description": "In screen points."]) { $1 },
                    "displays": ["type": "array", "description": "Displays in use, main display first; pass index as mac_screenshot display. Frames are in screen points.",
                                 "items": ["type": "object", "properties": ["index": integer, "id": integer, "main": boolean, "x": number, "y": number, "width": number, "height": number],
                                           "required": ["index", "id", "main", "x", "y", "width", "height"]]],
                    "last_screenshot": ["type": ["object", "null"], "properties": ["width": integer, "height": integer],
                                        "description": "The image size of the last mac_screenshot."],
                    "computer_use_observations": strictObject([
                        "scope": ["type": "string", "enum": ["responding_helper"],
                                  "description": "Counts only the observations retained by this responding Helper."],
                        "retained_observations": integer,
                        "estimated_image_bytes": integer,
                        "maximum_observations": integer,
                        "maximum_estimated_image_bytes": integer,
                        "maximum_age_seconds": number
                    ], required: ["scope", "retained_observations", "estimated_image_bytes",
                                 "maximum_observations", "maximum_estimated_image_bytes",
                                 "maximum_age_seconds"]),
                    "cursor_display": point, "cursor_screenshot": point
                ], required: ["screen_recording", "accessibility", "display_available", "screen_locked", "curtain_state", "main_display", "displays", "computer_use_observations"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_diagnostics",
                "description": "Return a privacy-bounded local capability report. This read-only check does not request TCC permissions, capture the screen, construct a virtual display, or contact browser extensions. Browser connection stays unknown; the report may include this process's in-memory Chrome or Firefox handshake registration and Safari poller-count registration as unverified evidence. The installed Helper version is included only when this process's main bundle identifier and exact path match the standalone installed Helper; no other app's Application Support contents are read. Agent-display App/helper paths are included but not runtime-verified; virtual-display diagnostics probe runtime class presence only and do not establish that a display can be created or safely restored.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "outputSchema": strictObject([
                    "schema_version": integer,
                    "runtime": strictObject(["version": string], required: ["version"]),
                    "installed_helper": strictObject([
                        "status": ["type": "string", "enum": ["unknown", "verified"],
                                   "description": "verified means this MCP process's main bundle identifier and exact path match the standalone installed Helper."],
                        "version": ["type": ["string", "null"],
                                    "description": "The current process's own bundle version, included only for the verified installed Helper identity."],
                        "matches_runtime": ["type": ["boolean", "null"]],
                        "error_code": ["type": "string", "enum": ["none", "installed_helper_identity_not_verified", "installed_helper_version_invalid"]]
                    ], required: ["status", "version", "matches_runtime", "error_code"]),
                    "permissions": strictObject([
                        "accessibility": ["type": "string", "enum": ["granted", "not_granted"]],
                        "screen_recording": ["type": "string", "enum": ["granted", "not_granted"]]
                    ], required: ["accessibility", "screen_recording"]),
                    "browser_bridges": strictObject([
                        "chrome": strictObject([
                            "server_component_status": ["type": "string", "enum": ["included"], "description": "Only the MCP server-side bridge code is included; this does not show whether a browser extension is installed."],
                            "extension_connection_status": ["type": "string", "enum": ["unknown"]],
                            "in_memory_registration_evidence": ["type": "string", "enum": ["unknown", "no_peer_registered", "peer_registered_unverified"], "description": "Anonymous snapshot of this process's owner registry only. A registered peer can be stale; no peer is not a live reachability test. Unknown when this process is a proxy, the snapshot lock is busy, or bridge setup failed."],
                            "error_code": ["type": "string", "enum": ["extension_connection_not_probed"]]
                        ], required: ["server_component_status", "extension_connection_status", "in_memory_registration_evidence", "error_code"]),
                        "firefox": strictObject([
                            "server_component_status": ["type": "string", "enum": ["included"], "description": "Only the MCP server-side bridge code is included; this does not show whether a browser extension is installed."],
                            "extension_connection_status": ["type": "string", "enum": ["unknown"]],
                            "in_memory_registration_evidence": ["type": "string", "enum": ["unknown", "no_peer_registered", "peer_registered_unverified"], "description": "Anonymous snapshot of this process's owner registry only. A registered peer can be stale; no peer is not a live reachability test. Unknown when this process is a proxy, the snapshot lock is busy, or bridge setup failed."],
                            "error_code": ["type": "string", "enum": ["extension_connection_not_probed"]]
                        ], required: ["server_component_status", "extension_connection_status", "in_memory_registration_evidence", "error_code"]),
                        "safari": strictObject([
                            "server_component_status": ["type": "string", "enum": ["included"], "description": "Only the MCP server-side bridge code is included; this does not show whether a browser extension is installed."],
                            "extension_connection_status": ["type": "string", "enum": ["unknown"]],
                            "in_memory_registration_evidence": ["type": "string", "enum": ["unknown", "no_peer_registered", "peer_registered_unverified"], "description": "Anonymous momentary snapshot of this process's Safari poller count. A positive count is unverified and does not prove extension reachability; zero means no poller was registered at snapshot time. Unknown if owner/setup is unavailable or the nonblocking snapshot lock is busy."],
                            "error_code": ["type": "string", "enum": ["extension_connection_not_probed"]]
                        ], required: ["server_component_status", "extension_connection_status", "in_memory_registration_evidence", "error_code"])
                    ], required: ["chrome", "firefox", "safari"]),
                    "capture_methods": strictObject([
                        "screen_capture_kit": strictObject([
                            "component_status": ["type": "string", "enum": ["included"]],
                            "runtime_loadability": ["type": "string", "enum": ["available", "unavailable"]],
                            "test_status": ["type": "string", "enum": ["not_tested"]],
                            "error_code": optionalString
                        ], required: ["component_status", "runtime_loadability", "test_status", "error_code"]),
                        "skylight_window": strictObject([
                            "component_status": ["type": "string", "enum": ["included"]],
                            "runtime_loadability": ["type": "string", "enum": ["available", "unavailable"]],
                            "test_status": ["type": "string", "enum": ["not_tested"]],
                            "error_code": optionalString
                        ], required: ["component_status", "runtime_loadability", "test_status", "error_code"])
                    ], required: ["screen_capture_kit", "skylight_window"]),
                    "virtual_display": strictObject([
                        "runtime_class_presence": ["type": "string", "enum": ["all_present", "one_or_more_missing"],
                                                  "description": "Aggregate Objective-C runtime class presence only; all_present does not mean that a virtual display can be created or restored."],
                        "evidence_scope": ["type": "string", "enum": ["class_presence_only"]],
                        "implementation_status": ["type": "string", "enum": ["path_present_unverified"],
                                                  "description": "App/helper creation, movement, and restoration code paths are included, but runtime class presence is the only evidence; this does not mean virtual display operations are usable."],
                        "test_status": ["type": "string", "enum": ["not_tested"],
                                       "description": "Virtual display creation, movement, and restoration have not been tested; this status does not describe the class lookup unit test."],
                        "error_code": ["type": "string", "enum": ["none", "required_runtime_class_unavailable"]]
                    ], required: ["runtime_class_presence", "evidence_scope", "implementation_status", "test_status", "error_code"]),
                    "client_approval": strictObject([
                        "status": ["type": "string", "enum": ["unknown"]],
                        "error_code": ["type": "string", "enum": ["client_approval_state_not_exposed"]]
                    ], required: ["status", "error_code"]),
                    "app_verifications": strictObject([
                        "status": ["type": "string", "enum": ["unknown"]],
                        "verified_count": ["type": ["integer", "null"]],
                        "error_code": ["type": "string", "enum": ["no_persisted_app_results"]]
                    ], required: ["status", "verified_count", "error_code"])
                ], required: ["schema_version", "runtime", "installed_helper", "permissions", "browser_bridges",
                              "capture_methods", "virtual_display", "client_approval", "app_verifications"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_curtain_status",
                "description": "Report the local Screen Curtain state. The curtain is a visual cover, not the macOS lock screen.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "outputSchema": output([
                    "state": ["type": "string", "enum": ["off", "preparing", "active", "releasing", "fault"]],
                    "native_screen_locked": boolean, "display_count": integer, "message": message
                ], required: ["state", "native_screen_locked", "display_count", "message"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_curtain_enable",
                "description": "Ask the already-running MacControl.app to cover every display. Returns only after full coverage is verified; this tool cannot uncover displays. Control-Option-Command-F12 at the Mac remains the recovery shortcut.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "outputSchema": output([
                    "state": ["type": "string", "enum": ["active"]],
                    "native_screen_locked": boolean, "display_count": integer, "message": message
                ], required: ["state", "native_screen_locked", "display_count", "message"]),
                "annotations": localAction
            ],
            [
                "name": "mac_screenshot_markup",
                "description": "Capture a display or one app window as a PNG, add rectangles or arrows, cover private regions with opaque black pixels, and run local Apple Vision OCR on the final redacted image. Optionally return unverified text candidate boxes; number_ocr_candidates:true also draws visible numbered badges and returns their pixel bounds. Set background:true with app to capture its window without bringing it forward; pass window from mac_window list when needed. The returned screenshot_id binds background mouse and visual keyboard actions to these pixels. Annotation points and redaction rectangles use normalized 0-to-1 coordinates from the image's top-left. Redactions and numbered candidate badges cannot be clicked or dragged through. Requires Screen Recording and Accessibility permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required with background:true. That mode does not activate the app and captures one window. Without it, the existing foreground capture behavior applies."),
                        "background": ["type": "boolean", "description": "With app, capture one app window without bringing it to the front. Coordinates are relative to the image of that window for background mouse and visual keyboard input. Requires Accessibility; curtain mode is refused. Default false."],
                        "capture_method": ["type": "string", "enum": ["auto", "skylight"], "description": "Select the background-window capture path. auto uses the supported default; skylight requests the experimental SkyLight capture and fails closed if unavailable. Requires app and background:true. Default auto."],
                        "window": ["type": "string", "description": "Optional AXWindow ref from mac_window list to select one window when app has more than one matching window. Used only with background:true."],
                        "display": ["type": "integer", "minimum": 1, "description": "The index of a display in mac_status displays. Default 1, the main display. Not used with background:true."],
                        "full_resolution": ["type": "boolean", "description": "Keep the background window's native ScreenCaptureKit pixel resolution; otherwise the image uses screen-point dimensions. Default false. Large PNG outputs may be refused."],
                        "annotations": ["type": "array", "maxItems": ScreenshotMarkup.maximumShapes,
                                        "description": "Optional rectangle or arrow marks. Each item has type, x1, y1, x2, y2, and optional color and line_width. Points are normalized to 0...1 from the top-left.",
                                        "items": ["type": "object", "properties": [
                                            "type": ["type": "string", "enum": ["rectangle", "arrow"], "description": "Draw an outlined rectangle or an arrow from point 1 to point 2."],
                                            "x1": ["type": "number", "description": "Start point x, normalized from 0 at left to 1 at right."],
                                            "y1": ["type": "number", "description": "Start point y, normalized from 0 at top to 1 at bottom."],
                                            "x2": ["type": "number", "description": "End point x, normalized from 0 at left to 1 at right."],
                                            "y2": ["type": "number", "description": "End point y, normalized from 0 at top to 1 at bottom."],
                                            "color": ["type": "string", "enum": ["red", "orange", "yellow", "green", "blue", "white"], "description": "Stroke color. Default red."],
                                            "line_width": ["type": "number", "minimum": 1, "maximum": 32, "description": "Stroke width in output pixels. Default 4."]
                                        ], "required": ["type", "x1", "y1", "x2", "y2"], "additionalProperties": false]],
                        "redactions": ["type": "array", "maxItems": ScreenshotMarkup.maximumShapes,
                                       "description": "Optional opaque black rectangles. Each item has normalized x, y, width, and height from the image's top-left; every region must stay within 0...1.",
                                       "items": ["type": "object", "properties": [
                                           "x": ["type": "number", "description": "Left edge, normalized from 0 to 1."],
                                           "y": ["type": "number", "description": "Top edge, normalized from 0 to 1."],
                                           "width": ["type": "number", "description": "Positive width as a fraction of the image."],
                                           "height": ["type": "number", "description": "Positive height as a fraction of the image."]
                                       ], "required": ["x", "y", "width", "height"], "additionalProperties": false]],
                        "ocr": ["type": "boolean", "description": "Run local Apple Vision OCR on the final rendered image after redactions. Default true."],
                        "include_ocr_candidates": ["type": "boolean", "description": "Include up to \(ScreenshotMarkup.maximumTextCandidates) unverified OCR text candidates with pixel bounds, confidence, source, and this capture's screenshot_id. Requires ocr:true. Candidate bounds refer to the complete returned image and never authorize an input action. Default false."],
                        "number_ocr_candidates": ["type": "boolean", "description": "Draw a visible one-based numbered badge for each returned OCR candidate and include its index and marker_bounds in that candidate. Requires include_ocr_candidates:true and ocr:true. Badge rectangles are protected from mouse and drag input. Default false."]
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "width": integer, "height": integer, "full_resolution": boolean,
                    "screenshot_id": ["type": "string", "description": "Opaque ID for this capture. Pass it to background mouse or visual keyboard input to bind the action to these exact pixels."],
                    "display": ["type": ["integer", "null"], "description": "Display index, or null for a window screenshot."],
                    "display_id": ["type": ["integer", "null"], "description": "Captured display ID, or null for a window screenshot."],
                    "coordinate_space": ["type": "string", "enum": ["display", "window"]], "background": boolean,
                    "window": optionalString, "window_id": ["type": ["integer", "null"]],
                    "window_frame": ["type": ["object", "null"], "properties": ["x": number, "y": number, "width": number, "height": number]],
                    "capture_method": ["type": "string", "enum": ["screen_capture_kit", "skylight"], "description": "The actual background-window capture path. Display screenshots omit this field."],
                    "front_app": optionalString, "changed_during_capture": boolean,
                    "ocr": boolean, "recognized_text": ["type": "array", "items": string],
                    "recognized_text_candidates": ["type": "array", "maxItems": ScreenshotMarkup.maximumTextCandidates,
                                                    "items": recognizedTextCandidate], "message": message
                ], required: ["width", "height", "full_resolution", "display", "display_id", "coordinate_space", "background",
                             "screenshot_id", "window", "window_id", "window_frame", "front_app", "ocr", "recognized_text",
                             "recognized_text_candidates", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_screenshot",
                "description": "Capture a display, or opt in to a single app window with background:true. Background capture never activates the app, has window-relative image coordinates, and requires app; pass window from mac_window list when needed. The returned screenshot_id binds background mouse and visual keyboard actions to these pixels. Background input is targeted to the named app and never posts to the global pointer. Display images keep the existing display coordinate behavior. Screen Curtain display capture leaves out the curtain and pauses pointer input. Requires Screen Recording; Accessibility is required for app windows.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required with background:true. That mode captures one matching window without raising the app. Without it, the existing foreground capture behavior applies."),
                        "background": ["type": "boolean", "description": "With app, capture one window without bringing it to the front. Coordinates are relative to the image of that window for background mouse and visual keyboard input. Requires Accessibility; refused while the Screen Curtain is active. Default false."],
                        "capture_method": ["type": "string", "enum": ["auto", "skylight"], "description": "Select the background-window capture path. auto uses the supported default; skylight requests the experimental SkyLight capture and fails closed if unavailable. Requires app and background:true. Default auto."],
                        "window": ["type": "string", "description": "Optional AXWindow ref from mac_window list to select one window when app has more than one matching window. Used only with background:true."],
                        "display": ["type": "integer", "minimum": 1, "description": "The index of a display in mac_status displays. Default 1, the main display. Not used with background:true."],
                        "full_resolution": ["type": "boolean", "description": "Keep the background window's native ScreenCaptureKit pixel resolution. Coordinates use the returned image's pixel or point units. Default false."]
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "width": ["type": "integer", "description": "Image width, the x range for mac_mouse."],
                    "height": ["type": "integer", "description": "Image height, the y range for mac_mouse."],
                    "screenshot_id": ["type": "string", "description": "Opaque ID for this capture. Pass it to background mouse or visual keyboard input to bind the action to these exact pixels."],
                    "full_resolution": ["type": "boolean", "description": "The image keeps every pixel, so its positions are pixels, not screen points."],
                    "display": ["type": ["integer", "null"], "description": "Index of the captured display, or null for a window screenshot."],
                    "display_id": ["type": ["integer", "null"]],
                    "coordinate_space": ["type": "string", "enum": ["display", "window"]], "background": boolean,
                    "window": optionalString, "window_id": ["type": ["integer", "null"]],
                    "window_frame": ["type": ["object", "null"], "properties": ["x": number, "y": number, "width": number, "height": number]],
                    "capture_method": ["type": "string", "enum": ["screen_capture_kit", "skylight"], "description": "The actual background-window capture path. Display screenshots omit this field."],
                    "front_app": optionalString,
                    "changed_during_capture": ["type": "boolean", "description": "The front app or its window changed during the capture; take another screenshot before clicking with app. Missing without Accessibility permission."],
                    "message": message
                ], required: ["width", "height", "full_resolution", "display", "display_id", "coordinate_space", "background",
                             "screenshot_id", "window", "window_id", "window_frame", "front_app", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_request_screen_recording",
                "description": "Ask macOS to show its Screen Recording permission prompt for this local server. The user must grant access in macOS and restart the host app if required.",
                "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
                "outputSchema": output(["granted": boolean, "message": message], required: ["granted", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_menu_resolve",
                "description": "Resolve menu paths; ambiguity/incomplete fails closed. Read-only by default. open_submenus:true/press_target:true are opt-ins; never activate the app. Re-resolve after every submenu press and before the final target press. AXPress ack unverified; final_leaf_activated=false. Inspect each result; attempted/unknown press: inspect only, never retry. A closed submenu may not be exposed. Structural ACTION_UNSUPPORTED with zero submenu/target AXPress attempts adds error-only fallback=computer_use_visual and fallback_guidance. Take fresh same-app mac_computer_use screenshot, background:true; inspect; stop without input if unclear. Caller authorization within requested scope; one action per fresh screenshot_id.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required. Reads only this running app and does not bring it forward."),
                        "open_submenus": ["type": "boolean", "default": false, "description": "Optional, defaults to false. If true, open only uniquely resolved intermediate items that expose one empty AXMenu child and support AXPress; requires the named app to already be frontmost, changes the visible desktop, never activates the app, and never presses the final path item."],
                        "press_target": ["type": "boolean", "default": false, "description": "Optional, defaults to false. If true, AXPress only the final uniquely resolved AXMenuItem after a fresh full-path re-resolution proves its complete direct children contain no AXMenu and AXPress is available. Requires the exact named app already in the foreground with the same process and focused window, unlocked/TCC/curtain checks, and changes the visible desktop without activating the app. Attempt/AX acknowledgment are reported separately; neither verifies the app effect. Any failure after dispatch is OUTCOME_UNKNOWN. Can be combined with open_submenus."],
                        "path": ["type": "array", "minItems": 1, "maxItems": 16,
                                 "description": "Exact, case-sensitive menu labels from AXMenuBarItem to the target menu item. Each component is matched only among its direct menu children.",
                                 "items": ["type": "string", "minLength": 1, "maxLength": 200,
                                           "description": "One exact menu label; do not include AXMenu container labels."]]
                    ],
                    "required": ["app", "path"], "additionalProperties": false
                ],
                "outputSchema": output([
                    "app": string, "bundle_id": string, "pid": integer, "snapshot": string,
                    "complete": ["type": "boolean", "description": "Always true for a returned path; incomplete AX reads fail instead."],
                    "path": ["type": "array", "items": strictObject([
                        "component": string, "role": string, "ref": string
                    ], required: ["component", "role", "ref"])],
                    "target_ref": ["type": "string", "description": "Ref is snapshot-bound; the menu structure may change."], "target_role": string,
                    "open_submenus": ["type": "boolean", "description": "Whether the caller opted in to opening intermediate submenus."],
                    "press_target": ["type": "boolean", "description": "Whether the caller opted in to AXPress the final AXMenuItem."],
                    "submenu_press_attempts": ["type": "array", "items": string,
                                               "description": "Path components whose AXPress was attempted. An attempt does not prove the menu opened."],
                    "submenu_press_acknowledged": ["type": "array", "items": string,
                                                   "description": "Path components whose AXPress returned success; the path was re-resolved afterward, but this is not application-level confirmation."],
                    "target_press_attempted": ["type": "boolean", "description": "Whether the final target AXPress call began. An attempt does not prove the app handled it."],
                    "target_press_acknowledged": ["type": "boolean", "description": "Whether AXUIElementPerformAction returned success for the final target; this does not verify application-level effect."],
                    "final_leaf_activated": ["type": "boolean", "description": "Always false: application-level effect is not verified, even if AXPress is acknowledged."],
                    "message": message
                ], required: ["app", "bundle_id", "pid", "snapshot", "complete", "path", "target_ref", "target_role", "open_submenus", "press_target", "submenu_press_attempts", "submenu_press_acknowledged", "target_press_attempted", "target_press_acknowledged", "final_leaf_activated", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": false, "openWorldHint": false]
            ],
            [
                "name": "mac_dialog_inspect",
                "description": "Read a window's direct AXChildren. Reports one same-process AXWindow/AXDialog or owner-bound AXSheet; cross-process sheets require AXParent CFEqual to the exact owner and stable process-start identity. Exact AXIdentifier open-panel/save-panel values classify, but Apple does not guarantee them. Rechecks owner, child list, role/subrole, identifier and identity; ambiguity=unknown, failed/changed=unavailable. Exact include_filenames:true enables bounded AXSelectedChildren and selected-node AXFilename reads only on one stable open_panel; basenames only. Save target unsupported without a stable public ID; never read generic AXValue or arbitrary text. No raw paths/IDs, panel contents, file operations, activation, AX action or reused refs/screenshots. Read-only; Accessibility required.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required. Must be the running app that owns owner_window_ref; the app is not activated."),
                        "owner_window_ref": ["type": "string", "description": "Required current AXWindow ref from mac_window list or mac_ui_tree for this exact app."],
                        "include_filenames": ["type": "boolean", "description": "Exact true opts into bounded selected AXFilename basename reads on a stable open panel; omitted or false reads no filenames. Save target text remains unsupported unless a stable public identifier exists."]
                    ],
                    "required": ["app", "owner_window_ref"],
                    "additionalProperties": false
                ],
                "outputSchema": strictObject([
                    "status": ["type": "string", "enum": ["found", "none", "unknown", "unavailable"]],
                    "surface_kind": ["type": "string", "enum": ["sheet", "dialog", "none", "unknown"]],
                    "panel_kind": ["type": "string", "enum": ["open_panel", "save_panel", "generic", "none", "unknown"],
                                   "description": "Classification from the verified candidate AXIdentifier only. Exact observed open-panel and save-panel values map to open_panel and save_panel; other or missing values are generic. Raw identifiers are never returned; Apple does not guarantee these values."],
                    "owner_match": ["type": ["boolean", "null"], "description": "True only for one direct owner-bound AXSheet or same-process AXWindow with AXDialog subrole; false when a complete stable read finds none; null when ownership or the read is uncertain."],
                    "fallback": ["type": "string", "enum": [AXDialogInspectSummary.visualFallbackKind],
                                 "description": "Present only for status=found and surface_kind=sheet or dialog, with a verified owner-bound direct sheet or same-process AXDialog."],
                    "guidance": ["type": "string", "enum": [AXDialogInspectSummary.visualFallbackGuidance],
                                 "description": "Fixed background screenshot-bound handoff; present only for a found owner-bound sheet or same-process dialog. Contains no panel content, path, or ref."],
                    "selected_filenames_status": ["type": "string", "enum": ["not_requested", "found", "none", "unknown", "unavailable", "not_applicable"],
                                                  "description": "Status of bounded AXSelectedChildren plus selected-node AXFilename inspection. Found values are basenames from a stable open panel; not_requested means the opt-in was omitted or false."],
                    "selected_filenames": ["type": "array", "maxItems": AXDialogFilenameInspection.selectedFilenameLimit,
                                           "items": ["type": "string", "maxLength": AXDialogFilenameInspection.basenameUTF8Limit]],
                    "save_target_filename_status": ["type": "string", "enum": ["not_requested", "unsupported", "unavailable", "not_applicable"],
                                                    "description": "Save-panel target filename is unsupported unless a stable public AX identifier can identify its exact filename control; arbitrary text is never read."],
                    "save_target_filename": optionalString
                ], required: ["status", "surface_kind", "panel_kind", "owner_match", "selected_filenames_status",
                             "selected_filenames", "save_target_filename_status", "save_target_filename"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_ui_tree",
                "description": "Read an app's focused-window Accessibility tree, up to 200 elements/5 seconds. If focus is absent, try main then AXWindows; if no window is found, read the app root and report discovery errors. Actionable or truncated elements get stable refs until the app/tree changes or its 5000-ref snapshot is replaced. Page wide parents with more_children: pass its ref as root and children_offset; continue with next_offset or follow a child ref to expand. Returns complete, truncated, stopped_by, elements_read, unanswered; stopped_by: element_limit, time_limit, app_not_answering, read_error. max_depth omissions do not make complete false. Password values are omitted. Incomplete reads include visual_recovery; don't treat unreadable controls as absent. Does not activate the app; requires Accessibility.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "max_depth": ["type": "integer", "minimum": 0, "maximum": treeDepthLimit, "description": "Levels to read below the window or root. Default \(treeDefaultDepth). Deeper children are counted in more_children."],
                        "root": ["type": "string", "description": "A ref to read below instead of the focused window, such as one with more_children. This adds to the app's current snapshot instead of starting a new one."],
                        "children_offset": ["type": "integer", "minimum": 0, "maximum": 1000000, "description": "With root, read a shallow page of its direct children starting here. Use the returned next_offset with the same root ref to continue; follow a child ref as root to expand it."],
                        "app": readApp
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "app": string, "bundle_id": string, "snapshot": snapshot, "tree": element,
                    "focused": ["type": ["object", "null"], "description": "The focused element, read separately."],
                    "root": string,
                    "children_offset": integer,
                    "next_offset": ["type": ["integer", "null"], "description": "Next direct-child offset for a paginated root read; null when the page reaches the end."],
                    "complete": ["type": "boolean", "description": "false when the read stopped early or an element is unanswered; children left out only by max_depth do not count."],
                    "truncated": boolean,
                    "stopped_by": ["type": ["string", "null"], "description": "element_limit, time_limit, app_not_answering, or read_error when the read stopped early."],
                    "elements_read": integer, "unanswered": integer,
                    "visual_recovery": ["type": "array", "items": string, "description": "Fresh background screenshot, inspect, optional visual mouse click, recapture and inspect, then visual keyboard with the new screenshot_id; present when AX reading failed or the app did not answer."]
                ], required: ["app", "snapshot", "tree", "complete", "truncated", "stopped_by", "elements_read", "unanswered"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_prepare_web_accessibility",
                "description": "For a sparse Chromium/Electron Accessibility tree, request AXManualAccessibility and AXEnhancedUserInterface on the explicitly named running app, read its AXRole, then return its bounded tree and per-flag status/readback. Unsupported flags do not stop the tree read; acceptance does not guarantee more controls. Does not activate the app or change global settings. Requires Accessibility, an unlocked desktop, and the Screen Curtain off.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required. The runtime flags are requested only for this app; it is not activated."),
                        "max_depth": ["type": "integer", "minimum": 0, "maximum": treeDepthLimit, "description": "Levels to read below the window or root. Default \(treeDefaultDepth). Deeper children are counted in more_children."]
                    ],
                    "required": ["app"],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "app": string, "bundle_id": string, "snapshot": snapshot, "tree": element,
                    "focused": ["type": ["object", "null"], "description": "The focused element, read separately."],
                    "complete": ["type": "boolean", "description": "false when the read stopped early or an element is unanswered; children left out only by max_depth do not count."],
                    "truncated": boolean,
                    "stopped_by": ["type": ["string", "null"], "description": "element_limit, time_limit, app_not_answering, or read_error when the read stopped early."],
                    "elements_read": integer, "unanswered": integer,
                    "web_accessibility": ["type": "object", "description": "Per-flag status/readback and the app's AXRole; accepted flags do not guarantee that additional controls are exposed.", "properties": webAccessibility["properties"]!, "required": webAccessibility["required"]!],
                    "visual_recovery": ["type": "array", "items": string, "description": "Fresh background screenshot, inspect, optional visual mouse click, recapture and inspect, then visual keyboard with the new screenshot_id; present when AX reading failed or the app did not answer."],
                    "message": message
                ], required: ["app", "bundle_id", "snapshot", "tree", "complete", "truncated", "stopped_by", "elements_read", "unanswered", "web_accessibility"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_find",
                "description": "Search an app's verified AXWindow roots and other role-confirmed AXWindows roots such as Finder's desktop surface; a windowless app falls back to its app root. Searches by role and/or text, up to \(searchNodeLimit) elements deep. With scope menubar it searches menus instead, such as for File > Export. Matches get refs for mac_ax_action. complete is false when cut short; stopped_by includes match_limit, read_error, or app_not_answering. A partial AX result never proves an element is absent. An empty result includes visual_recovery steps for a visible control that cannot be reached through AX. Does not activate the app; requires Accessibility permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "role": role, "text": text, "exact": exact,
                        "limit": ["type": "integer", "minimum": 1, "maximum": findMatchLimit, "description": "Most matches to return. Default \(findDefaultLimit)."],
                        "root": searchRoot, "scope": searchArea, "app": readApp
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "app": string, "snapshot": snapshot, "matches": elements,
                    "complete": ["type": "boolean", "description": "false when the search was cut short, so a missing match is not certain."],
                    "stopped_by": ["type": ["string", "null"], "description": "element_limit, time_limit, match_limit, app_not_answering, or read_error when the search stopped early. null with complete false means it went no deeper than 40 levels."],
                    "visual_recovery": ["type": "array", "items": string, "description": "Fresh background screenshot, inspect, optional visual mouse click, recapture and inspect, then visual keyboard with the new screenshot_id; present for an empty result or when AX search failed or the app did not answer."]
                ], required: ["app", "snapshot", "matches", "complete", "stopped_by"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_wait",
                "description": "Wait until an element matching role and/or text is present, or until none is left, checking about four times a second. Use it after an action instead of polling with mac_ui_tree, such as to wait for a dialog or spinner to go away. With absent, a partial read, match_limit, or read_error never confirms absence. Returns matches with refs, or fails with TIMEOUT, or APP_UNRESPONSIVE when the app stopped answering. AX read failures and no-match timeouts include visual_recovery steps; unknown action outcomes must be inspected before another effect. Does not change which app is in front. Requires Accessibility permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "role": role, "text": text, "exact": exact,
                        "state": ["type": "string", "enum": ["present", "absent"], "description": "present (default) waits for a match; absent waits until there is none."],
                        "timeout_seconds": ["type": "number", "minimum": waitMinSeconds, "maximum": waitMaxSeconds, "description": "How long to wait. Default \(Int(waitDefaultSeconds))."],
                        "root": searchRoot, "scope": searchArea, "app": readApp
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "app": string, "state": ["type": "string", "enum": ["present", "absent"]],
                    "waited_seconds": ["type": "number"], "snapshot": snapshot,
                    "matches": ["type": "array", "items": element, "description": "The matches, when state is present."]
                ], required: ["app", "state", "waited_seconds"]),
                "annotations": readsOnly
            ],
            [
                "name": "mac_window",
                "description": "List or arrange windows. Listing verifies roles and orders focused, main, and AXWindows AXWindow results, deduplicated; AXChildren is checked only when those sources yield no AXWindow. complete and stopped_by report failed reads, and truncated is true only when a 101st window exists. If no windows are reported, use mac_list_apps to confirm the app is running; a running app can be windowless or expose no AXWindow. Frames are in screen points. Requires Accessibility permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": windowActions, "description": "list returns each window's title, frame, state, and a ref. focus brings the window and its app to the front, restoring it if minimized. move sets its top-left corner to x, y; resize sets width and height; both report the frame the app actually took, which can differ. minimize and restore change whether it is minimized."],
                        "window": ["type": "string", "description": "A window ref from mac_window list, mac_find, or mac_ui_tree. Without it, the action applies to the focused window of app."],
                        "x": ["type": "number", "description": "For move: the left edge, in screen points."],
                        "y": ["type": "number", "description": "For move: the top edge, in screen points."],
                        "width": ["type": "number", "minimum": 1, "description": "For resize, in screen points."],
                        "height": ["type": "number", "minimum": 1, "description": "For resize, in screen points."],
                        "app": appProperty("For list, the app whose windows to list; without it, every app with a Dock icon. For the other actions, the app whose focused window is used when window is left out.")
                    ],
                    "required": ["action"], "additionalProperties": false
                ],
                "outputSchema": output((window["properties"] as! [String: Any]).merging([
                    "windows": ["type": "array", "items": window, "description": "For list."],
                    "truncated": boolean, "complete": boolean, "stopped_by": optionalString,
                    "failed_apps": ["type": "array", "items": ["type": "object", "properties": ["app": string, "bundle_id": string, "stopped_by": string], "required": ["app", "bundle_id", "stopped_by"]]],
                    "action": string,
                    "delivered": ["type": "boolean", "description": "false when the window was already in the state asked for, so nothing was sent."],
                    "as_requested": ["type": "boolean", "description": "For move and resize: whether the app took the frame asked for."],
                    "message": message
                ]) { $1 }, required: []),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_agent_display",
                "description": "Explicitly park or restore one exact top-level AX window using the opt-in MacControl.app-owned agent display. The app setting defaults off. Moving a window temporarily removes it from its original desktop; inspect a fresh screenshot after moving because every move or restore invalidates old screenshot IDs. Requires the exact bundle_id, PID, and window_id from a recent observation. The window must expose a writable AXPosition. Private macOS runtime support is checked at use time and unsupported systems fail closed. Use action=list to inspect local restore records; action=restore only restores a record whose same process, window ID, and agent-placed geometry still match. Recovery after user movement requires the local MacControl.app restore control.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["list", "move", "restore"],
                                   "description": "List restore records, move a window to the agent display, or restore a saved window."],
                        "bundle_id": ["type": "string", "description": "Exact bundle ID returned by mac_list_apps for the target process. Required for move."],
                        "pid": ["type": "integer", "minimum": 1, "maximum": Int32.max, "description": "Exact process ID from the same fresh observation. Required for move."],
                        "window_id": ["type": "integer", "minimum": 1, "maximum": 4294967295, "description": "Exact top-level window ID from mac_computer_use screenshot. Required for move."],
                        "record_id": ["type": "string", "description": "Restore record ID returned by action=move or action=list. Required for restore."]
                    ],
                    "required": ["action"], "additionalProperties": false
                ],
                "outputSchema": output([
                    "action": string, "enabled": boolean,
                    "records": ["type": "array", "items": agentDisplayRecord],
                    "record": agentDisplayRecord,
                    "message": message
                ], required: ["action", "enabled", "records", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false,
                                "idempotentHint": false, "openWorldHint": false]
            ],
            [
                "name": "mac_ax_action",
                "description": "Act on a current Accessibility ref without activating its app, moving the pointer, or using the clipboard. With app, actions other than focus and raise use the background AX path by default; background:false opts out. focus and raise stay deliberate. Results report delivered, verified, checked, opened/closed surfaces, and foreground_app_before, foreground_app_after, and foreground_changed. Some apps may activate themselves; focus is never restored. Expired refs are refused. AX errors include ax_error; ambiguous failures include visual_recovery steps. OUTCOME_UNKNOWN means the action may have happened; inspect the app before trying again. Requires Accessibility permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ref": ["type": "string", "description": "A ref such as k3f9q2.12, which names snapshot k3f9q2 and element 12 in it."],
                        "action": ["type": "string", "enum": axAllActions, "description": "press, show_menu, confirm, cancel, raise, and scroll_to_visible leave nothing to read back, so they are never verified; read the app again to see their result. select, deselect, expand, collapse, check, and uncheck do nothing when the element is already in that state. These, focus, and set_value with text fail with OUTCOME_UNKNOWN when the element reads back differently. set_value with a number, increment, decrement, and a focus the element does not report return verified false instead, since a slider can round and a stepper can be at its limit."],
                        "value": ["type": "string", "maxLength": textLimit, "description": "For set_value: the text, or a number for an element that holds one, such as a slider."],
                        "app": appProperty("If given, it must be the ref's app. Required with background true."),
                        "background": ["type": "boolean", "description": "Act on the ref without activating its app. Requires app to match the ref and a known app in front; with explicit background:true the target app must not already be frontmost. focus and raise are refused. Structured foreground_app_before, foreground_app_after, and foreground_changed fields report any foreground change; Accessibility may still activate the target, and focus is never restored. When omitted, app-named actions other than focus and raise use this mode by default; target already frontmost is allowed. Default false when app is omitted."]
                    ],
                    "required": ["ref", "action"], "additionalProperties": false
                ],
                "outputSchema": output([
                    "delivered": ["type": "boolean", "description": "Whether anything was sent to the app."],
                    "verified": ["type": "boolean", "description": "Whether the element was read back afterwards and shows the result."],
                    "checked": ["type": ["string", "null"], "description": "The attribute read back."],
                    "opened": ["type": "array", "items": openedSurface,
                               "description": "Menus, sheets, dialogs, popovers, panels, and windows the action opened, each with a ref and its direct children."],
                    "closed": ["type": "array", "items": closedSurface,
                               "description": "Those it closed."],
                    "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                    "foreground_changed": foregroundChanged,
                    "message": message
                ], required: ["delivered", "verified", "checked", "opened", "closed", "foreground_app_before", "foreground_app_after", "foreground_changed", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_ax_select_text",
                "description": "Select one exact literal occurrence or place a caret in an already focused editable AX text field. Requires the current field ref, named app, and exact expected full field text. Prefix and suffix match immediately around target. Uses UTF-16 ranges with a 10,000,000 comparison-work limit; checks field value, identity, process, focus, and password status immediately before and after, and reads AXSelectedTextRange back. It changes selection only; AX has no atomic compare-and-set, so a change can race between the last check and the setter. Text contents are never returned.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required; the running app that owns ref."),
                        "ref": ["type": "string", "description": "Current text-field ref from mac_ui_tree, mac_find, or mac_wait."],
                        "expected_full_text": ["type": "string", "maxLength": TextSelectionResolver.maxSourceUTF16Units,
                                               "description": "Exact full AXValue observed for this field. Runtime limit is measured in UTF-16 units."],
                        "target": ["type": "string", "maxLength": TextSelectionResolver.maxPatternUTF16Units,
                                   "description": "Non-empty literal text to select or place the caret around. Compared exactly, without normalization."],
                        "prefix": ["type": "string", "maxLength": TextSelectionResolver.maxPatternUTF16Units,
                                   "description": "Optional exact text immediately before target, to disambiguate repeated occurrences."],
                        "suffix": ["type": "string", "maxLength": TextSelectionResolver.maxPatternUTF16Units,
                                   "description": "Optional exact text immediately after target, to disambiguate repeated occurrences."],
                        "placement": ["type": "string", "enum": ["select", "before", "after"],
                                      "description": "Select target, or place a zero-length caret immediately before or after it. Default select."]
                    ],
                    "required": ["app", "ref", "expected_full_text", "target"], "additionalProperties": false
                ],
                "outputSchema": output([
                    "app": inputApp,
                    "placement": ["type": "string", "enum": ["select", "before", "after"]],
                    "range_utf16": ["type": "object", "properties": ["location": integer, "length": integer], "required": ["location", "length"]],
                    "delivered": ["type": "boolean", "description": "Whether AXSelectedTextRange was set successfully."],
                    "verified": ["type": "boolean", "description": "True only when independent read-back matches and field value, ref, process, focus, and password status still match."],
                    "checked": ["type": "string", "description": "AXSelectedTextRange plus the unchanged field state; no text values are returned."],
                    "message": message
                ], required: ["app", "placement", "range_utf16", "delivered", "verified", "checked", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_record_start",
                "description": "Start recording the main display to a local MOV file. Returns an ID; use mac_record_status to get the file's path when it is done. Requires Screen Recording permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": ["duration_seconds": ["type": "integer", "minimum": 1, "maximum": recordingSecondsLimit, "description": "How long to record."]],
                    "required": ["duration_seconds"], "additionalProperties": false
                ],
                "outputSchema": output(["recording_id": string, "state": string, "duration_seconds": integer], required: ["recording_id", "state", "duration_seconds"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": false]
            ],
            [
                "name": "mac_record_status",
                "description": "Check whether a screen recording is still running and get the MOV file path when complete.",
                "inputSchema": [
                    "type": "object",
                    "properties": ["recording_id": recordingID],
                    "required": ["recording_id"], "additionalProperties": false
                ],
                "outputSchema": recording,
                "annotations": readsOnly
            ],
            [
                "name": "mac_record_stop",
                "description": "Stop an active recording early and keep what was recorded. Waits for the file to be finished and returns the same fields as mac_record_status.",
                "inputSchema": [
                    "type": "object",
                    "properties": ["recording_id": recordingID],
                    "required": ["recording_id"], "additionalProperties": false
                ],
                "outputSchema": recording,
                "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
            ],
            [
                "name": "mac_mouse",
                "description": "Display screenshots use global pointer events. For background windows, auto tries AXPress first for click and falls back to window-targeted mouse only when AX has no usable target or explicitly rejects before delivery; other gestures use window-targeted mouse. Unknown outcomes are never retried. method=mouse skips AX and requires the latest screenshot_id. method=sky_click opts into experimental per-window SkyLight for a left click or double-click without moving the cursor; it requires app, background:true, and the latest screenshot_id. The captured window and known foreground must remain unchanged. Redacted points and stale IDs are refused. event_posted reports attempted posting, not receipt or handling. Requires Accessibility, event-post authorization, and runtime SkyLight support.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": mouseActions, "description": "What to do at x, y; drag goes from x, y to to_x, to_y. ocr_candidate_index supports click only."],
                        "x": ["type": "number", "description": "Coordinate form only: from the left of the most recent mac_screenshot image, in its units: screen points, or pixels with full_resolution."],
                        "y": ["type": "number", "description": "Coordinate form only: from the top of the most recent mac_screenshot image, in the same units."],
                        "to_x": ["type": "number", "description": "For drag: where it ends, in the same units."],
                        "to_y": ["type": "number", "description": "For drag: where it ends, in the same units."],
                        "ocr_candidate_index": ["type": "integer", "minimum": 1, "maximum": ScreenshotMarkup.maximumTextCandidates,
                                                "description": "For one background click only: choose a one-based candidate from the exact latest mac_screenshot_markup image created with number_ocr_candidates:true. Use this instead of x/y; the click targets the center of the candidate's original OCR bounds. Requires its screenshot_id. No OCR text is returned by the click."],
                        "app": appProperty("For display screenshots, it is brought to the front before global pointer input and then checked against the screenshot. With background:true, it must match the app owning the latest background window screenshot; no activation or global pointer event is sent."),
                        "background": ["type": "boolean", "description": "Use the captured app window without activating it or posting to the global pointer. A known different app must be in front for window-targeted mouse events. Default false."],
                        "screenshot_id": ["type": "string", "description": "Optional guard returned by mac_screenshot or mac_screenshot_markup. It must match the latest capture. Required with background:true and method=mouse, and required for ocr_candidate_index."],
                        "method": ["type": "string", "enum": ["auto", "mouse", "sky_click"], "description": "With background:true, auto tries AXPress first for click and falls back only when AX cannot provide a target or explicitly rejects the press before delivery; other gestures use window-targeted mouse directly. It never retries an unknown outcome. mouse skips AXPress and requires screenshot_id. sky_click explicitly uses SkyLight for a left click or double-click in the exact visible captured window, without moving the hardware cursor; it requires app, background:true, and the latest screenshot_id. A known unchanged app must remain in front. Default auto."]
                    ],
                    "required": ["action"],
                    "oneOf": [
                        ["required": ["x", "y"], "not": ["required": ["ocr_candidate_index"]]],
                        ["required": ["ocr_candidate_index"],
                         "not": ["anyOf": [["required": ["x"]], ["required": ["y"]],
                                           ["required": ["to_x"]], ["required": ["to_y"]]]]]
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output(["action": string, "app": inputApp,
                                         "method": ["type": "string", "enum": ["ax_press", "mouse", "sky_click"], "description": "AXPress or a window-targeted mouse attempt. Does not imply that a posted mouse event was received."],
                                         "event_posted": ["type": "boolean", "description": "Whether Core Graphics mouse events were posted. False for AXPress."],
                                         "delivered": ["type": ["boolean", "string"], "enum": [true, false, "unknown"],
                                                       "description": "Whether an AX action was delivered; unknown for posted mouse events because receipt and handling are not confirmed."], "verified": boolean,
                                         "window": optionalString,
                                         "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                                         "foreground_changed": foregroundChanged, "message": message],
                                       required: ["action", "app", "method", "event_posted", "delivered", "verified", "window",
                                                  "foreground_app_before", "foreground_app_after", "foreground_changed", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_scroll",
                "description": "Scroll by lines at the current pointer position. Requires Accessibility permission.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "vertical": ["type": "integer", "minimum": -scrollLimit, "maximum": scrollLimit, "description": "Lines to scroll; positive scrolls up."],
                        "horizontal": ["type": "integer", "minimum": -scrollLimit, "maximum": scrollLimit, "description": "Lines to scroll; positive scrolls left."],
                        "app": appProperty("It is brought to the front first, and nothing is scrolled unless it is still in front and the pointer is over it. Without app, the pointer may not be over the app running this agent.")
                    ],
                    "additionalProperties": false
                ],
                "outputSchema": output(["vertical": integer, "horizontal": integer, "app": inputApp, "message": message], required: ["vertical", "horizontal", "app", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_paste_file",
                "description": "Paste one explicitly selected local PNG or RTF file into a focused, non-password field of the exact window in the latest background screenshot. Requires background:true and a fresh mac_screenshot or mac_screenshot_markup screenshot_id. Use field for a currently focused AX text-field ref from the same window, or omit it after visually selecting the target with the existing screenshot-guided input flow. The target is never activated. File contents, clipboard preservation, and Cmd+V are bounded; newer clipboard changes are left untouched. Posting is unverified; inspect before another effect.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file_path": ["type": "string", "maxLength": 4096,
                                      "description": "Absolute path to an explicitly selected local regular .png or .rtf file. PNG is limited to 16 MiB and 16,777,216 decoded pixels; RTF is limited to 4 MiB and 1,000,000 parsed characters. Symlinks and non-local volumes are refused."],
                        "app": appProperty("Must match the process owning the exact latest background screenshot. The target is never activated."),
                        "background": ["type": "boolean", "enum": [true],
                                       "description": "Must be true. This tool never activates the target or posts to the global keyboard."],
                        "screenshot_id": ["type": "string", "description": "Required opaque ID from the latest successful background mac_screenshot or mac_screenshot_markup of this exact window. Unlike the visual keyboard schema, this token may be paired with field; it still must be the latest unconsumed MacControl screenshot token."],
                        "field": expectedField.merging(["description": "Optional currently focused AX text-field ref for a non-password field within the exact screenshot window. It may be paired with the required screenshot_id. If AX is unavailable, omit this after visually selecting the field and taking a fresh background screenshot."]) { $1 }
                    ],
                    "required": ["file_path", "app", "background", "screenshot_id"],
                    "additionalProperties": false
                ],
                "outputSchema": output(["format": ["type": "string", "enum": ["png", "rtf"]],
                                         "bytes": integer, "app": inputApp, "window": inputWindow,
                                         "background": boolean, "event_posted": eventPosted,
                                         "delivered": ["type": "string", "enum": ["unknown"]],
                                         "verified": verified, "clipboard_restored": boolean,
                                         "clipboard_change_preserved": boolean,
                                         "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                                         "foreground_changed": foregroundChanged, "message": message],
                                       required: ["format", "bytes", "app", "window", "background", "event_posted",
                                                  "delivered", "verified", "clipboard_restored", "foreground_app_before",
                                                  "foreground_app_after", "foreground_changed", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_paste_clipboard",
                "description": "Paste the current clipboard's explicitly selected PNG or RTF format from exactly one item into the focused field of the exact window in the latest background screenshot. Reads only the selected type for the source payload, with bounded content validation and change-count checks; source contents are never returned. The existing clipboard is saved for restoration, and newer clipboard changes are preserved. Requires background:true and a fresh mac_screenshot or mac_screenshot_markup screenshot_id. The target is never activated; posting is unverified, so inspect before another effect.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "format": ["type": "string", "enum": ["png", "rtf"], "description": "Required exact source type. The current pasteboard must contain exactly one item with this type. PNG is limited to 16 MiB and 16,777,216 decoded pixels; RTF is limited to 4 MiB and 1,000,000 parsed characters."],
                        "app": appProperty("Must match the process owning the exact latest background screenshot. The target is never activated."),
                        "background": ["type": "boolean", "enum": [true],
                                       "description": "Must be true. This tool never activates the target or posts to the global keyboard."],
                        "screenshot_id": ["type": "string", "description": "Required fresh MacControl screenshot token from the latest successful background mac_screenshot or mac_screenshot_markup of this exact window. It must be the latest unconsumed token."],
                        "field": expectedField.merging(["description": "Optional currently focused AX text-field ref for a non-password field within the exact screenshot window. It may be paired with the required screenshot_id. If AX is unavailable, omit this after visually selecting the field and taking a fresh background screenshot."]) { $1 }
                    ],
                    "required": ["format", "app", "background", "screenshot_id"],
                    "additionalProperties": false
                ],
                "outputSchema": output(["format": ["type": "string", "enum": ["png", "rtf"]],
                                         "bytes": integer, "app": inputApp, "window": inputWindow,
                                         "background": boolean, "event_posted": eventPosted,
                                         "delivered": ["type": "string", "enum": ["unknown"]],
                                         "verified": verified, "clipboard_restored": boolean,
                                         "clipboard_change_preserved": boolean,
                                         "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                                         "foreground_changed": foregroundChanged, "message": message],
                                       required: ["format", "bytes", "app", "window", "background", "event_posted",
                                                  "delivered", "verified", "clipboard_restored", "clipboard_change_preserved",
                                                  "foreground_app_before", "foreground_app_after", "foreground_changed", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_type_text",
                "description": "Insert Unicode via clipboard paste, restoring prior contents when possible. Without screenshot_id, background input uses the focused AX field without clipboard or activation. With screenshot_id, auto keeps visual process routing and consumes on the first key post. sky_key targets only the captured window and consumes on focus setup; runtime support may be unavailable. A non-secure text field uses sky_key. For an AXGroup or AX-less editor with only sole-window proof, the existing window-numbered route is used and reported as key_method=windowed. Requires background:true, named app, and exact screenshot_id. Menu shortcuts are unsupported. Posting is unverified; inspect before another effect.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "maxLength": textLimit, "description": "The text to insert."],
                        "app": appProperty("It is brought to the front first, and nothing is pasted unless it is still in front; with background it stays where it is. Without app or window, nothing is pasted while the app running this agent is in front."),
                        "window": keyboardWindow,
                        "background": backgroundProperty,
                        "field": expectedField,
                        "screenshot_id": visualScreenshotID,
                        "key_method": ["type": "string", "enum": ["auto", "sky_key"], "description": "auto retains AX/process behavior and consumes on the first key post. sky_key targets only the latest captured window and consumes on focus setup. For an AXGroup or AX-less editor with only sole-window proof, it uses window-numbered process keys once and returns key_method=windowed. Requires background:true, app, exact screenshot_id, and runtime support; text fields must be non-secure."]
                    ],
                    "required": ["text"], "additionalProperties": false
                ],
                "outputSchema": output(["characters": integer, "app": inputApp, "window": inputWindow, "background": boolean,
                                         "key_method": ["type": "string", "enum": ["auto", "sky_key", "windowed"]],
                                         "delivered": ["type": "string", "enum": ["unknown"], "description": "Events were posted, but receipt or handling was not confirmed."],
                                         "verified": verified, "event_posted": eventPosted,
                                         "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                                         "foreground_changed": foregroundChanged, "message": message],
                                       required: ["characters", "app", "window", "background", "verified", "event_posted",
                                                  "foreground_app_before", "foreground_app_after", "foreground_changed", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_key",
                "description": "Press a key with optional modifiers. With background:true and screenshot_id, auto keeps visual process-targeted routing, consumes on first key post, and some windows may ignore it. sky_key targets only the captured window and consumes on focus setup. For an AXGroup or AX-less editor with only sole-window proof, sky_key uses the existing window-numbered process route once and reports key_method=windowed. Requires named app and exact fresh screenshot. Text fields must be non-secure; menu shortcuts are unsupported. Posting is unverified. Inspect before another effect.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "key": ["type": "string", "description": "A character typed by one key without modifiers on the current keyboard layout, such as a, 7, or /, found by what it types, so cmd+z works on AZERTY and Dvorak too; or one of \(namedKeys.joined(separator: ", ")). delete is forward delete."],
                        "modifiers": ["type": "array", "items": ["type": "string", "enum": keyModifiers], "uniqueItems": true, "description": "Keys to hold down while pressing key."],
                        "app": appProperty("It is brought to the front first, and no key is sent unless it is still in front; with background it stays where it is. Without app or window, no key is sent while the app running this agent is in front."),
                        "window": keyboardWindow,
                        "field": expectedField,
                        "screenshot_id": visualScreenshotID,
                        "key_method": ["type": "string", "enum": ["auto", "sky_key"], "description": "auto retains existing behavior and consumes on the first key post; some windows may ignore it. sky_key targets only the captured window and consumes on focus setup. For an AXGroup or AX-less editor with only sole-window proof, it uses window-numbered process keys once and reports key_method=windowed. Requires background:true, app, exact screenshot_id, and runtime support. Text fields must be non-secure; menu shortcuts are out of scope."],
                        "background": backgroundProperty.merging(["description": "Without screenshot_id, ordinary keys and combinations containing only shift and/or alt use the app's focused, non-password AX text field. Without screenshot_id, cmd/ctrl shortcuts retain the process-targeted background shortcut behavior. With screenshot_id, all modifiers use the explicit visual path and post a window-numbered key pair only to the named process after confirming the latest screenshot, session, and matching focused/sole window; no AX field is required, and another known app must be in front. Secure Event Input must be off. It does not activate the app or send system-wide input, and it cannot confirm receipt or handling. The default visual path consumes the screenshot on its first key post; sky_key consumes on its target-only focus attempt. Some windows may ignore the events. Enter or Return may submit a form or send a message; inspect before any further effect. Requires app. The visual path requires the Screen Curtain off. Default false."]) { $1 }
                    ],
                    "required": ["key"], "additionalProperties": false
                ],
                "outputSchema": output(["keys": ["type": "string", "description": "The key combination the server attempted to send, such as cmd+c."],
                                         "key_method": ["type": "string", "enum": ["auto", "sky_key", "windowed"]],
                                         "delivered": ["type": "string", "enum": ["unknown"], "description": "Events were posted, but receipt or handling was not confirmed."],
                                         "app": keyReceiverApp, "window": inputWindow, "background": boolean,
                                         "verified": verified, "event_posted": eventPosted,
                                         "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                                         "foreground_changed": foregroundChanged, "message": message],
                                       required: ["keys", "app", "window", "background", "verified", "event_posted",
                                                  "foreground_app_before", "foreground_app_after", "foreground_changed", "message"]),
                "annotations": sendsInput
            ],
            [
                "name": "mac_computer_use",
                "description": "Capture a window. Up to 6 background one-use screenshot_id tokens last 60 seconds (384 MiB estimated image memory). Another window's screenshot leaves them valid; a new capture replaces the same window's token. A background input consumes its token and invalidates tokens for that PID/process start; unrelated processes remain. Foreground input and global safety invalidations clear all. Actions return a fresh token; posting is unverified, so inspect before retry. wait_region uses local Vision and pixel checks; it returns no OCR text or pixel data. background:true preserves foreground/cursor; background:false clears sessions. full_resolution uses native pixels. sky_click targets the captured window without AX hit-testing or moving the cursor; its IDs are separate from mac_mouse.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": appProperty("Required; this same running app and exact PID/process/window are required for every action."),
                        "pid": ["type": "integer", "minimum": 1, "maximum": Int32.max,
                                "description": "Optional exact running process ID from mac_list_apps or a prior result. It must match app."],
                        "action": ["type": "string", "enum": computerUseActions, "description": "Capture a screenshot, return a read-only zoom crop, wait for stable pixels, or perform one input action against its matching unexpired screenshot_id."],
                        "screenshot_id": ["type": "string", "description": "Required for every action except screenshot. Use the unexpired, unconsumed ID returned with that exact screenshot; observing a different background window does not revoke it."],
                        "method": ["type": "string", "enum": ["sky_click"], "description": "Optional explicit SkyLight route for action=click or action=double_click only. Requires background:true and the exact fresh mac_computer_use screenshot_id. Targets the exact captured PID/window without AX point lookup or moving the physical cursor. It is not interchangeable with mac_mouse method=sky_click. Protected authentication processes, active Secure Event Input, stale identity, or unavailable runtime SPI are refused. No per-control AX lookup is done, so third-party password fields may be unidentifiable if they do not enable Secure Event Input. A click that activates Secure Event Input may be reported as unknown after posting."],
                        "x": ["type": "number", "description": "Image pixel coordinate from the top-left of the returned screenshot. Required for mouse and scroll actions."],
                        "y": ["type": "number", "description": "Image pixel coordinate from the top-left of the returned screenshot. Required for mouse and scroll actions."],
                        "to_x": ["type": "number", "description": "Drag destination x in returned-image pixels."],
                        "to_y": ["type": "number", "description": "Drag destination y in returned-image pixels."],
                        "path": ["type": "array", "minItems": 1, "maxItems": ComputerUseDragPath.maximumWaypointCount,
                                 "items": ["type": "object", "properties": [
                                     "x": ["type": "number", "description": "Intermediate waypoint x in the same screenshot pixels as the drag endpoints."],
                                     "y": ["type": "number", "description": "Intermediate waypoint y in the same screenshot pixels as the drag endpoints."]
                                 ], "required": ["x", "y"], "additionalProperties": false],
                                 "description": "Optional intermediate image-pixel waypoints for drag only, in order. Each point must be inside the exact latest screenshot. The server sends one mouse-down, interpolates through each waypoint and the destination, then one mouse-up."],
                        "vertical": ["type": "integer", "minimum": -scrollLimit, "maximum": scrollLimit, "description": "For scroll, positive values scroll up. Requires x and y."],
                        "horizontal": ["type": "integer", "minimum": -scrollLimit, "maximum": scrollLimit, "description": "For scroll, positive values scroll left. Requires x and y."],
                        "text": ["type": "string", "maxLength": textLimit, "description": "For type: Unicode text entered with direct key events; the system clipboard is not changed."],
                        "key": ["type": "string", "description": "For key: a character on the active keyboard layout or a named key such as enter, return, tab, escape, backspace, delete, arrows, or F1-F20."],
                        "repeat": ["type": "integer", "minimum": 1, "maximum": ComputerUseInputHold.maximumRepeatCount,
                                   "default": 1, "description": "For action=key with key only: repeat one key down/up pair 1–100 times in this single action. Omitted or 1 preserves one press; values above 1 cannot be combined with hold_ms or the held multi-key keys chord."],
                        "keys": ["type": "array", "minItems": 2, "maxItems": 4,
                                 "items": ["type": "string"], "uniqueItems": true,
                                 "description": "For action=key only: 2–4 unique ordinary key names, in key-down order. Requires hold_ms and is mutually exclusive with key. Modifiers belong in the modifiers field. Names that alias the same physical key are rejected."],
                        "modifiers": ["type": "array", "items": ["type": "string", "enum": keyModifiers], "uniqueItems": true, "description": "For click, double_click, triple_click, right_click, or middle_click, applies the same cmd, shift, alt, or ctrl flags to mouse down and mouse up. For drag, applies the same flags to mouse-down, every interpolated drag event, mouse-up, and best-effort abort release. For scroll, applies the same flags to the single event in background window-numbered and visible desktop routing. Nonempty modifiers are unsupported with method=sky_click, which only supports click or double_click. For key, applies key modifiers; with hold_ms, presses the unique modifiers before one key or a 2–4 ordinary-key chord, then releases all held keys on success or abort. Other actions do not accept this field."],
                        "hold_ms": ["type": "integer", "minimum": 1, "maximum": ComputerUseInputHold.maximumMilliseconds,
                                    "description": "Optional for action=click or action=key. Holds the left mouse button or key chord down for 1–1000 ms before release, revalidating cancellation, window identity, foreground and input safety at intervals no longer than 25 ms. For action=key, use either key for one ordinary key or keys for a unique 2–4 ordinary-key chord; keys requires hold_ms. Optional modifiers form a modifier chord: they are pressed first and released last. Every posted key and modifier is released on success and best-effort on abort. Omitted preserves immediate click/key behavior. Unsupported with method=sky_click."],
                        "background": ["type": "boolean", "description": "Must match the screenshot's mode. Default true; background actions do not activate the app or move the hardware pointer. Set false explicitly on the screenshot call to opt into visible desktop input."],
                        "window_id": ["type": "integer", "minimum": 1, "maximum": 4294967295, "description": "Optional exact window ID from mac_window list or a prior candidate list; the same ID is pinned for every action."],
                        "full_resolution": ["type": "boolean", "description": "Capture native pixels instead of one image pixel per point. Must match the screenshot mode. Default false."],
                        "wait_after_ms": ["type": "integer", "minimum": 0, "maximum": ComputerUsePostActionWait.maximumMilliseconds, "default": 0,
                                          "description": "Input actions only: wait this many milliseconds after posting the one action and before its fresh capture. 0–5000; default 0. Does not repeat input."],
                        "region": ["type": "object", "properties": [
                            "x": ["type": "integer", "minimum": 0], "y": ["type": "integer", "minimum": 0],
                            "width": ["type": "integer", "minimum": 1], "height": ["type": "integer", "minimum": 1]
                        ], "required": ["x", "y", "width", "height"], "additionalProperties": false,
                                   "description": "For wait_region: pixel rectangle within the immediately preceding screenshot. For zoom: exact half-open crop rectangle in the same screenshot coordinate space; zoom is read-only and does not change future action coordinates."],
                        "expected_text": ["type": "string", "minLength": 1,
                                          "maxLength": ExpectedTextRegion.maximumExpectedTextLength,
                                          "description": "For wait_region only: optional substring to detect with local Apple Vision OCR inside region. Matching is case- and diacritic-insensitive with Unicode compatibility and whitespace normalization. Blank text is rejected. The recognized text is never returned or sent to a remote service."],
                        "stable_for_ms": ["type": "integer", "minimum": 100, "maximum": 5000, "default": 500,
                                          "description": "For wait_region only: required duration of unchanged region pixels. Default 500."],
                        "require_change": ["type": "boolean", "default": false,
                                            "description": "For wait_region only: require pixels to differ from the consumed screenshot before waiting for stability. If unchanged, wait until timeout_ms. Default false."],
                        "include_text_diff": ["type": "boolean", "default": false,
                                               "description": "For wait_region only: compare local OCR of the consumed ROI and final stable ROI. Returns only region_stability.text_changed; recognized text is never returned. Default false."],
                        "include_pixel_diff": ["type": "boolean", "default": false,
                                               "description": "For wait_region only: compare RGBA8 pixels in the consumed and final stable ROI. Returns the exact changed_pixel_count and half-open screenshot-pixel bounds; unchanged bounds are null. Also returns up to 64 individual 8-connected changed regions in top-left order. regions_truncated is true when more regions exist or the bounded region-detail scratch budget is exceeded; on scratch exhaustion the region list is empty. Pixel data is never returned. Default false; both crops share the 64 MiB bound."],
                        "timeout_ms": ["type": "integer", "minimum": 1000, "maximum": 10000, "default": 5000,
                                       "description": "For wait_region only: deadline starts before shared input-lock waiting and includes queue, capture, and stability checks. Synchronous WindowServer calls can return late; a late result has no screenshot ID. Must exceed stable_for_ms. Default 5000."],
                        "include_accessibility": ["type": "boolean", "description": "For action=screenshot only, also read a bounded Accessibility tree without activating the app. It is marked paired only if it matches the captured process, window ID, and position. If screenshot capture fails but AX succeeds, returns the tree and capture reason without a screenshot_id. Default false."],
                        "keep_alive_when_occluded": ["type": "boolean", "description": "For action=screenshot only, opt in to suppressing WindowServer occlusion notifications for this exact background window after a complete visible screenshot. Requires background:true and runtime SkyLight support. Cleanup and startup recovery attempt to restore the prior value when the helper ends or the window closes; recovery waits when process or window identity cannot be verified. If an app remains running but WindowServer returns no usable row for a closed window, cleanup can remain pending until metadata returns or the app exits. The value is saved after changing SkyLight, so abrupt termination in between can leave notifications disabled without a recovery record. Default false. This experimental option does not guarantee that every app or Space keeps rendering."]
                    ],
                    "required": ["app", "action"],
                    "additionalProperties": false
                ],
                "outputSchema": output([
                    "action": ["type": "string", "enum": computerUseActions], "app": string, "bundle_id": optionalString, "pid": integer,
                    "window_id": ["type": ["integer", "null"]], "background": boolean,
                    "mode": ["type": "string", "enum": ["background_window", "visible_desktop"]],
                    "full_resolution": boolean, "capture_method": string,
                    "coordinate_space": ["type": ["string", "null"], "enum": ["image_pixels_top_left", NSNull()]],
                    "window_frame": ["type": ["object", "null"], "properties": rectangle["properties"]],
                    "presentation_frame": ["type": ["object", "null"], "properties": rectangle["properties"]],
                    "width": ["type": ["integer", "null"]], "height": ["type": ["integer", "null"]],
                    "image_width": ["type": ["integer", "null"], "description": "Pixel width of the JPEG image block. For zoom this is the bounded crop image size; width remains the full screenshot token coordinate width."],
                    "image_height": ["type": ["integer", "null"], "description": "Pixel height of the JPEG image block. For zoom this is the bounded crop image size; height remains the full screenshot token coordinate height."],
                    "screenshot_id": ["type": ["string", "null"]], "keyboard_ready": boolean,
                    "event_posted": eventPosted,
                    "delivered": ["type": ["boolean", "string"], "enum": [true, false, "unknown"], "description": "unknown after a posted input attempt; posting does not confirm receipt or handling."],
                    "verified": ["type": "boolean", "description": "Always false for input events because receipt or the resulting UI state is not read back."],
                    "foreground_app_before": foregroundApp, "foreground_app_after": foregroundApp,
                    "foreground_changed": foregroundChanged, "message": message,
                    "code": ["type": ["string", "null"], "description": "Optional structured result code. OUTCOME_UNKNOWN means events were posted but their effect was not verified."],
                    "retry": ["type": ["string", "null"], "enum": ["fix", "user", "refresh", "safe", "check", NSNull()]],
                    "reason": ["type": ["string", "null"]],
                    "evidence": ["type": "array", "items": string],
                    "next_step": ["type": ["string", "null"]],
                    "observation": ["type": "object", "properties": [
                        "status": ["type": "string", "enum": ["paired", "partial", "unpaired", "image_only", "accessibility_only", "invalidated"]],
                        "paired": boolean, "image_available": boolean, "baseline_valid": boolean,
                        "accessibility_available": boolean,
                        "reason": optionalString, "evidence": ["type": "array", "items": string], "next_step": string
                    ], "required": ["status", "paired", "image_available", "baseline_valid", "accessibility_available", "reason", "evidence", "next_step"]],
                    "accessibility": ["type": ["object", "null"], "properties": [
                        "status": ["type": "string", "enum": ["complete", "partial", "unavailable", "stale"]],
                        "complete": ["type": ["boolean", "null"]], "stopped_by": optionalString,
                        "paired_to_image": boolean, "window_id": ["type": ["integer", "null"]],
                        "match_reason": optionalString, "reason": optionalString,
                        "code": optionalString, "retry": optionalString,
                        "tree": ["type": ["object", "null"]]
                    ], "required": ["status", "complete", "stopped_by", "paired_to_image", "window_id", "match_reason", "reason"]],
                    "occlusion_keep_alive": ["type": "object", "properties": ["status": string, "reason": optionalString],
                                              "required": ["status", "reason"]],
                    "region_stability": ["type": "object", "properties": [
                        "status": ["type": "string", "enum": ["stable"]], "pixels_changed": boolean,
                        "text_changed": ["type": "boolean", "description": "Present only when include_text_diff was true; local OCR text differed between the consumed screenshot ROI and final stable ROI. No recognized text is returned."],
                        "pixel_diff": ["type": "object", "properties": [
                            "changed_pixel_count": integer,
                            "bounds": ["type": ["object", "null"], "properties": [
                                "x": integer, "y": integer, "width": integer, "height": integer
                            ], "required": ["x", "y", "width", "height"], "additionalProperties": false,
                                "description": "Optional half-open bounding rectangle in full screenshot pixels; null when no RGBA8 pixel changed."],
                            "regions": ["type": "array", "items": ["type": "object", "properties": [
                                "changed_pixel_count": integer,
                                "bounds": ["type": "object", "properties": [
                                    "x": integer, "y": integer, "width": integer, "height": integer
                                ], "required": ["x", "y", "width", "height"], "additionalProperties": false,
                                  "description": "Half-open bounds in full screenshot pixels for one 8-connected changed region."]
                            ], "required": ["changed_pixel_count", "bounds"], "additionalProperties": false]],
                            "regions_truncated": ["type": "boolean", "description": "True when the 64-region output cap omits components or bounded scratch prevents complete enumeration; in the latter case regions is empty."],
                        ], "required": ["changed_pixel_count", "bounds", "regions", "regions_truncated"],
                            "description": "Present only when include_pixel_diff was true; exact aggregate count and bounds plus bounded 8-connected region details, never pixel data."],
                        "stable_observation_count": integer, "observation_count": integer
                    ], "required": ["status", "pixels_changed", "stable_observation_count", "observation_count"]],
                    "expected_text_observed": ["type": "boolean", "description": "Present only when expected_text was requested; true means local Vision matched text inside the requested region after the pixels were stable. OCR text is not returned."],
                    "capture_reason": optionalString,
                    "capture_details": ["type": "object", "properties": [
                        "candidates": ["type": "array", "items": ["type": "object", "properties": [
                            "window_id": integer, "bounds": rectangle, "title": string
                        ], "required": ["window_id", "bounds", "title"]]]
                    ]]
                ], required: ["action", "app", "bundle_id", "pid", "window_id", "background", "mode", "full_resolution",
                              "capture_method", "coordinate_space", "window_frame", "presentation_frame", "width", "height", "image_width", "image_height", "screenshot_id",
                              "keyboard_ready", "event_posted", "delivered", "verified", "foreground_app_before",
                    "foreground_app_after", "foreground_changed", "message"]),
                "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": false, "openWorldHint": true]
            ]
        ]
    }()

    // Answers tools/call; a failure is described by failureResult.
    func answer(tool name: String, arguments: [String: Any], cancellation: Cancellation) -> [String: Any] {
        self.cancellation = cancellation
        do {
            try validateToolArgumentNames(name, arguments)
            if tools.contains(where: { $0["name"] as? String == name }),
               let context = OperationPromptPresentationPolicy.context(
                toolName: name, arguments: arguments, clientName: operationPromptClientName,
                targetApp: operationPromptTargetApp(arguments),
                desktopName: OperationPromptPresenter.localizedDesktopName) {
                do {
                    try OperationPromptPresenter.shared.present(context)
                } catch {
                    throw ToolFailure("The visible operation prompt could not be shown, so the operation was not performed.", .setup)
                }
                defer { OperationPromptPresenter.shared.clear() }
                return try callTool(name, arguments)
            }
            return try callTool(name, arguments)
        } catch {
            return failureResult(error)
        }
    }

    private func validateToolArgumentNames(_ name: String, _ args: [String: Any]) throws {
        // Reject unknown keys before answer() can present a visible operation prompt. callTool() repeats
        // this check for its direct callers, keeping dispatch validation in force as well.
        if let schema = tools.first(where: { $0["name"] as? String == name })?["inputSchema"] as? [String: Any],
           let properties = schema["properties"] as? [String: Any] {
            let unknown = Set(args.keys).subtracting(properties.keys)
            if !unknown.isEmpty {
                let accepted = properties.keys.sorted().joined(separator: ", ")
                throw ToolFailure("\(name) does not take \(unknown.sorted().joined(separator: ", ")). It accepts: \(accepted.isEmpty ? "no parameters" : accepted).")
            }
        }
        if name == "mac_dialog_inspect" {
            guard let app = args["app"] as? String,
                  !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolFailure("app is required and must identify the running app that owns owner_window_ref.")
            }
            guard let ownerRef = args["owner_window_ref"] as? String,
                  !ownerRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolFailure("owner_window_ref must be a ref from mac_ui_tree.")
            }
            guard parseRef(ownerRef) != nil else {
                throw ToolFailure("\(ownerRef.count > 40 ? ownerRef.prefix(40) + "…" : ownerRef) is not a ref; no dialog summary was returned. Refs look like k3f9q2.12; use one from mac_ui_tree, mac_find, mac_wait, or mac_window list.")
            }
            guard AXDialogFilenameInspection.exactBoolean(args["include_filenames"]) != nil else {
                throw ToolFailure(Self.dialogInspectFilenameOptInError)
            }
        }
    }

    func initialized(_ params: [String: Any]) {
        operationPromptClientName = OperationPromptPresentationPolicy.clientName(
            initializeParams: params,
            fallback: OperationPromptPresenter.localizedUnknownClientName)
    }

    func retireOperationPromptForExit() {
        OperationPromptPresenter.shared.stopRegistrationReaper()
        OperationPromptPresenter.shared.retireRegistrationForExit()
    }

    private func operationPromptTargetApp(_ arguments: [String: Any]) -> String? {
        OperationPromptPresentationPolicy.resolvedTargetApp(
            arguments: arguments,
            resolveExplicitTarget: { [weak self] target in self?.operationPromptLocalizedName(for: target) },
            resolveReference: { [weak self] reference in
                guard let self, case .found(let ref) = self.refs.lookup(reference) else { return nil }
                return self.operationPromptLocalizedName(pid: ref.pid, processStart: ref.processStart,
                                                         bundleIdentifier: ref.bundleIdentifier)
            },
            resolveScreenshot: { [weak self] screenshotID in
                self?.operationPromptScreenshotTargetName(screenshotID: screenshotID)
            })
    }

    private func operationPromptLocalizedName(for target: String) -> String? {
        let query = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        if let application = NSWorkspace.shared.runningApplications.first(where: {
            !$0.isTerminated && ($0.bundleIdentifier == query
                || $0.localizedName?.localizedCaseInsensitiveCompare(query) == .orderedSame)
        }) {
            return application.localizedName
        }
        guard let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query),
              let bundle = Bundle(url: applicationURL) else { return nil }
        return (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
    }

    private func operationPromptLocalizedName(pid: pid_t, processStart expectedStart: timeval,
                                              bundleIdentifier expectedBundleIdentifier: String?) -> String? {
        guard pid > 0, pid != getpid(),
              let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated,
              application.bundleIdentifier != OperationPromptWindowPolicy.helperBundleIdentifier,
              expectedBundleIdentifier != OperationPromptWindowPolicy.helperBundleIdentifier,
              let currentStart = processStartTime(pid),
              currentStart.tv_sec == expectedStart.tv_sec, currentStart.tv_usec == expectedStart.tv_usec,
              expectedBundleIdentifier.map({ application.bundleIdentifier == $0 }) ?? true else { return nil }
        if let localizedName = application.localizedName { return localizedName }
        guard let bundleIdentifier = application.bundleIdentifier,
              let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
              let bundle = Bundle(url: applicationURL) else { return nil }
        return (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
    }

    private func operationPromptScreenshotTargetName(screenshotID: String) -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        if let session = computerUseSessions.lookup(screenshotID, now: now) {
            let surface = session.frame.surface
            return operationPromptLocalizedName(pid: surface.pid, processStart: surface.processStart,
                                                bundleIdentifier: nil)
        }
        guard let capture = lastCapture, capture.screenshotID == screenshotID else { return nil }
        switch capture.coordinates {
        case .window(let target, _):
            return operationPromptLocalizedName(pid: target.pid, processStart: target.processStart,
                                                bundleIdentifier: nil)
        case .display:
            guard let pid = capture.focusedPID, let processStart = capture.focusedProcessStart else { return nil }
            return operationPromptLocalizedName(pid: pid, processStart: processStart,
                                                bundleIdentifier: nil)
        }
    }

    private func invalidateUserHandoffObservations() {
        lastCapture = nil
        computerUseSessions.removeAll()
        refs.invalidateAllForUserHandoff()
    }

    private func isUserHandoffMutation(_ name: String, args: [String: Any],
                                       mutatingMenuOperation: Bool) -> Bool {
        if mutatingMenuOperation { return true }
        switch name {
        case "mac_mouse", "mac_scroll", "mac_type_text", "mac_paste_file", "mac_paste_clipboard",
             "mac_key", "mac_ax_action", "mac_ax_select_text", "mac_browser_action",
             "mac_browser_navigate", "mac_browser_download", "mac_launch_app",
             "mac_request_screen_recording":
            return true
        case "mac_computer_use":
            return ["click", "double_click", "triple_click", "right_click", "middle_click",
                    "move", "drag", "scroll", "type", "key"].contains(args["action"] as? String ?? "")
        case "mac_agent_display":
            return ["move", "restore"].contains(args["action"] as? String ?? "")
        case "mac_window":
            return args["action"] as? String != "list"
        default:
            return false
        }
    }

    private func userHandoffObservationScope(_ name: String, args: [String: Any],
                                             mutatingMenuOperation: Bool)
        -> UserHandoffObservationScope? {
        switch name {
        case "mac_screenshot", "mac_screenshot_markup": return .screenshot
        case "mac_ui_tree", "mac_find", "mac_dialog_inspect": return .accessibility
        case "mac_browser_snapshot": return .browserSnapshot
        case "mac_browser_tabs": return .browserTabs
        case "mac_menu_resolve":
            return mutatingMenuOperation ? nil : .menu
        case "mac_window":
            return args["action"] as? String == "list" ? .windowList : nil
        case "mac_agent_display":
            return args["action"] as? String == "list" ? .agentDisplayList : nil
        case "mac_computer_use":
            return args["action"] as? String == "screenshot" ? .computerUseScreenshot : nil
        default:
            return nil
        }
    }

    private func userHandoffRequiredObservationScopes(_ name: String, args: [String: Any],
                                                      mutatingMenuOperation: Bool)
        -> Set<UserHandoffObservationScope> {
        if mutatingMenuOperation { return [.menu] }
        switch name {
        case "mac_mouse", "mac_scroll", "mac_type_text", "mac_paste_file", "mac_paste_clipboard", "mac_key":
            return [.screenshot, .accessibility]
        case "mac_ax_action", "mac_ax_select_text":
            return [.accessibility, .menu]
        case "mac_browser_action", "mac_browser_navigate", "mac_browser_download":
            return [.browserSnapshot]
        case "mac_computer_use":
            return ["click", "double_click", "triple_click", "right_click", "middle_click",
                    "move", "drag", "scroll", "type", "key"].contains(args["action"] as? String ?? "")
                ? [.computerUseScreenshot] : []
        case "mac_agent_display":
            switch args["action"] as? String {
            case "move": return [.windowList, .screenshot, .computerUseScreenshot]
            case "restore": return [.agentDisplayList]
            default: return []
            }
        case "mac_window":
            return args["action"] as? String == "list" ? [] : [.windowList]
        default:
            return []
        }
    }

    private func callTool(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
        try validateToolArgumentNames(name, args)
        let mutatingMenuOperation = name == "mac_menu_resolve"
            && MenuPathMutationPolicy.mutatesMenu(openSubmenus: args["open_submenus"],
                                                  pressTarget: args["press_target"])
        let handoffObservationScope = userHandoffObservationScope(name, args: args,
                                                                 mutatingMenuOperation: mutatingMenuOperation)
        if name != "mac_computer_use",
           inputTools.contains(name) || name == "mac_screenshot_markup"
            || (name == "mac_window" && args["action"] as? String != "list")
            || mutatingMenuOperation {
            releaseComputerUseOcclusionKeepAlive()
        }
        let curtainState = curtainCheck()
        let curtainPhase = curtainState.phase
        if curtainPhase != lastCurtainPhase {
            lastCapture = nil
            computerUseSessions.removeAll()
            releaseComputerUseOcclusionKeepAlive()
            lastCurtainPhase = curtainPhase
        }
        // Keep non-pixel diagnostics callable so a transition or fault can be diagnosed without resuming actions.
        if !CurtainTransitionToolPolicy.allows(name, during: curtainPhase),
           !(curtainPhase == .fault && ["mac_record_status", "mac_record_stop"].contains(name)) {
            let message: String
            if let problem = curtainState.problem {
                message = "\(problem) Agent actions are paused."
            } else if curtainPhase == .fault {
                message = "The local Screen Curtain cannot be confirmed. Agent actions are paused; open MacControl.app at the Mac to recover its saved state or restore the desktop."
            } else {
                message = "The local Screen Curtain is \(curtainPhase.rawValue). Agent actions are paused while it changes. Check mac_curtain_status; if it stays there, reopen MacControl.app at the Mac."
            }
            throw ToolFailure(message, .setup)
        }
        if curtainPhase == .active && name == "mac_request_screen_recording" {
            throw ToolFailure("Screen Recording permission prompts are unavailable while the local Screen Curtain is active.", .unsupported)
        }
        let regionWaitContext: ComputerUseRegionWaitContext?
        if name == "mac_computer_use", args["action"] as? String == "wait_region" {
            let request = try computerUseRegionWaitRequest(args)
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let timeout = UInt64(request.timeoutMilliseconds) * 1_000_000
            regionWaitContext = ComputerUseRegionWaitContext(
                request: request, startedAtNanoseconds: startedAt,
                deadline: ComputerUseWaitDeadline(uptimeNanoseconds: startedAt &+ timeout))
        } else {
            regionWaitContext = nil
        }
        // Input and the opt-in app mutation are serialized across server instances; every mac_window action but
        // list changes a window, and a call without a valid action is locked to be safe.
        let lockPlan = TargetProcessOperationLockPlan.make(
            tool: name, arguments: args, isInputTool: inputTools.contains(name),
            hasObservationScope: handoffObservationScope != nil,
            mutatingMenuOperation: mutatingMenuOperation)
        let requiresMutationLock = lockPlan.requiresLock
        let targetRoute = lockPlan.targetRoute
        let targetIdentity = targetRoute.flatMap(resolveScheduledTargetIdentity)
        let plannedMutationScope = TargetProcessRoutePolicy.mutationScope(
            tool: name, arguments: args, mutatingMenuOperation: mutatingMenuOperation)
        let mutationScope: TargetProcessGenerationMutationScope =
            plannedMutationScope == .target && targetIdentity == nil ? .global : plannedMutationScope
        let previousTargetIdentity = activeTargetProcessIdentity
        let previousObservationStamp = activeObservationStamp
        var targetLease: TargetProcessLockLease?
        var globalLockHeld = false
        activeObservationStamp = nil
        defer {
            activeTargetProcessIdentity = previousTargetIdentity
            activeObservationStamp = previousObservationStamp
            refs.setGenerationStampProvider(nil)
            targetLease?.release()
            if globalLockHeld { inputLock.unlock() }
        }
        if requiresMutationLock {
            if let targetRoute, let targetIdentity {
                guard let lease = try targetProcessScheduler.acquire(
                    targetIdentity, timeout: inputLockSeconds, cancellation: cancellation) else {
                    throw ToolFailure("Another mac-control server is using this app or the shared input channel. Try again.", .busy)
                }
                targetLease = lease
                guard scheduledTargetStillMatches(targetRoute, identity: targetIdentity) else {
                    throw ToolFailure("The target process changed while waiting for its shared operation lease. Refresh the app observation; no handler ran.", .staleRef)
                }
                activeTargetProcessIdentity = targetIdentity
            } else if let regionWaitContext {
                do {
                    guard try computerUseWaitRegionLock(deadline: regionWaitContext.deadline) else {
                        throw ToolFailure("The region wait expired while waiting for the shared input lock; no screenshot token was issued.", .timeout)
                    }
                    globalLockHeld = true
                } catch let cancellationError as CancelledError {
                    computerUseWaitRegionExpireQueuedToken(arguments: args)
                    throw cancellationError
                } catch let failure as ToolFailure where failure.kind == .timeout {
                    computerUseWaitRegionExpireQueuedToken(arguments: args)
                    throw failure
                }
            } else {
                guard try inputLock.lock(timeout: inputLockSeconds, cancellation: cancellation) else {
                    throw ToolFailure("Another mac-control server, started by another client, has been sending input for \(Int(inputLockSeconds)) seconds; nothing was sent. Try again.", .busy)
                }
                globalLockHeld = true
            }
            try cancellation.check()
        }
        if requiresMutationLock {
            let stampBeforeMutation = try targetIdentity.map {
                try targetProcessScheduler.generations.observationStamp(for: $0)
            } ?? targetProcessScheduler.generations.observationStamp()
            try validatePriorObservations(args, tool: name, under: stampBeforeMutation)
        }
        if requiresMutationLock {
            let handoff: UserHandoffState
            do {
                handoff = try UserHandoffStateStore.read()
            } catch {
                invalidateUserHandoffObservations()
                throw ToolFailure("The local user-control handoff state could not be verified. MacControl input is paused until the state is repaired.", .setup)
            }
            if userHandoffObservationHistory.synchronize(to: handoff.epoch) {
                invalidateUserHandoffObservations()
            }
            if isUserHandoffMutation(name, args: args, mutatingMenuOperation: mutatingMenuOperation) {
                if UserHandoffInputGate.blocksMutation(state: handoff) {
                    invalidateUserHandoffObservations()
                    throw ToolFailure("MacControl input is paused because the user has taken control. Return control from the MacControl menu bar before sending input; capture a fresh screenshot or Accessibility observation afterward.", .setup)
                }
                let requiredScopes = userHandoffRequiredObservationScopes(
                    name, args: args, mutatingMenuOperation: mutatingMenuOperation)
                guard userHandoffObservationHistory.allowsMutation(state: handoff,
                                                                   requiringAnyOf: requiredScopes,
                                                                   browser: args["browser"] as? String,
                                                                   tabID: args["tab_id"] as? Int) else {
                    throw ToolFailure("The local user-control handoff changed the target baseline. Request a fresh observation for this input path before sending input.", .staleScreenshot)
                }
            }
        }
        if requiresMutationLock {
            switch mutationScope {
            case .none:
                break
            case .target:
                guard let targetIdentity else {
                    throw ToolFailure("The target process identity was not stable; no action was dispatched.", .staleRef)
                }
                try targetProcessScheduler.generations.advanceTargetGeneration(for: targetIdentity)
            case .global:
                try targetProcessScheduler.generations.advanceGlobalEpoch()
            }
            activeObservationStamp = try targetIdentity.map {
                try targetProcessScheduler.generations.observationStamp(for: $0)
            } ?? targetProcessScheduler.generations.observationStamp()
            refs.setGenerationStampProvider { [weak self] pid, start, bundleID in
                self?.generationStampForRef(pid: pid, processStart: start,
                                            bundleIdentifier: bundleID)
            }
        }
        let result = try { () throws -> [String: Any] in
        switch name {
        case "mac_list_apps": return toolResult(listApps())
        case "mac_launch_app": return toolResult(try launchApp(args))
        case "mac_status": return toolResult(status())
        case "mac_diagnostics":
            return toolResult(CapabilityDiagnostics.currentReport(
                runtimeVersion: productVersion,
                skyLightCaptureLoadable: SkyLightWindowCapture.isAvailable,
                browserBridgeEvidence: browserControl.diagnosticRegistrationEvidence))
        case "mac_curtain_status": return toolResult(curtainStatus())
        case "mac_curtain_enable": return toolResult(try enableCurtain())
        case "mac_browser_tabs", "mac_browser_snapshot", "mac_browser_action", "mac_browser_navigate", "mac_browser_download", "mac_browser_download_status":
            return try browserControl.call(name, arguments: args, cancellation: cancellation)
        case "mac_screenshot": return try screenshot(args)
        case "mac_screenshot_markup": return try screenshotMarkup(args)
        case "mac_menu_resolve": return toolResult(try menuResolve(args))
        case "mac_request_screen_recording":
            // Request access for this server's TCC identity, then run the ScreenCaptureKit probe in the background.
            _ = CGRequestScreenCaptureAccess()
            _ = startScreenRecordingAccessProbe()
            let granted = CGPreflightScreenCaptureAccess()
            return toolResult(["granted": granted, "message": granted ? "Screen Recording access is granted." : "Screen Recording access is not yet granted. Complete the macOS permission prompt if shown. \(PermissionHint.screenRecording)"])
        case "mac_ui_tree": return toolResult(try uiTree(args))
        case "mac_dialog_inspect": return toolResult(try dialogInspect(args))
        case "mac_prepare_web_accessibility": return toolResult(try prepareWebAccessibility(args))
        case "mac_ax_action": return toolResult(try axAction(args).report)
        case "mac_ax_select_text": return toolResult(try axSelectText(args))
        case "mac_find": return toolResult(try find(args))
        case "mac_window": return toolResult(try window(args))
        case "mac_agent_display": return toolResult(try agentDisplay(args))
        case "mac_wait": return toolResult(try wait(args))
        case "mac_record_start": return toolResult(try recordStart(args))
        case "mac_record_status": return toolResult(try recordStatus(args))
        case "mac_record_stop": return toolResult(try recordStop(args))
        case "mac_mouse": return toolResult(try mouse(args))
        case "mac_scroll": return toolResult(try scroll(args))
        case "mac_type_text": return toolResult(try typeText(args))
        case "mac_paste_file": return toolResult(try pasteFile(args))
        case "mac_paste_clipboard": return toolResult(try pasteClipboard(args))
        case "mac_key": return toolResult(try key(args))
        case "mac_computer_use":
            do { return try computerUse(args, regionWaitContext: regionWaitContext) }
            catch { throw computerUseFailure(error) }
        default: throw ToolFailure("Unknown tool: \(name)")
        }
        }()
        if let handoffObservationScope {
            if handoffObservationScope == .browserSnapshot {
                let browser = args["browser"] as? String ?? ""
                let requestedTabID = args["tab_id"] as? Int ?? -1
                _ = userHandoffObservationHistory.recordBrowserSnapshotResult(
                    result, browser: browser, requestedTabID: requestedTabID,
                    at: userHandoffObservationHistory.currentEpoch)
            } else {
                userHandoffObservationHistory.record(
                    handoffObservationScope, at: userHandoffObservationHistory.currentEpoch)
            }
        }
        return result
    }

    private struct AgentDisplayAXWindow {
        let element: AXUIElement
        let identity: AgentDisplayWindowIdentity
        let frame: AgentDisplayRect
    }

    private func agentDisplay(_ args: [String: Any]) throws -> [String: Any] {
        guard let action = args["action"] as? String, ["list", "move", "restore"].contains(action) else {
            throw ToolFailure("action must be list, move, or restore.")
        }
        if action == "list" {
            let response = try agentDisplayRequest(action: .list)
            return ["action": action, "enabled": response.enabled,
                    "records": response.records.map(agentDisplayRecordSummary),
                    "message": response.records.isEmpty
                        ? "MacControl.app has no agent-display restore records."
                        : "MacControl.app retains \(response.records.count) local agent-display restore record(s)."]
        }

        try requireAccessibility()
        try requireUnlocked()
        try requireCurtainOff("Agent Display window placement")
        if action == "move" {
            guard let bundleID = args["bundle_id"] as? String,
                  let rawPID = args["pid"] as? NSNumber,
                  let rawWindowID = args["window_id"] as? NSNumber else {
                throw ToolFailure("move requires bundle_id, pid, and window_id from a fresh observation.")
            }
            let pidValue = rawPID.doubleValue
            let windowValue = rawWindowID.doubleValue
            guard pidValue.rounded() == pidValue, pidValue > 0, pidValue <= Double(Int32.max),
                  windowValue.rounded() == windowValue, windowValue > 0,
                  windowValue <= Double(UInt32.max) else {
                throw ToolFailure("pid and window_id must be valid positive integers.")
            }
            return try moveAgentDisplayWindow(bundleID: bundleID, pid: pid_t(pidValue),
                                              windowID: CGWindowID(windowValue))
        }
        guard let rawRecordID = args["record_id"] as? String,
              let recordID = UUID(uuidString: rawRecordID) else {
            throw ToolFailure("restore requires a record_id returned by mac_agent_display.")
        }
        _ = try restoreAgentDisplayRecord(recordID, localRecoveryConfirmed: false)
        let current = try agentDisplayRequest(action: .list)
        return ["action": action, "enabled": current.enabled,
                "records": current.records.map(agentDisplayRecordSummary),
                "message": "The same process and window were restored to the saved display position and size. Capture a fresh screenshot before any next action."]
    }

    private func moveAgentDisplayWindow(bundleID: String, pid: pid_t,
                                        windowID: CGWindowID) throws -> [String: Any] {
        let initial = try agentDisplayAXWindow(bundleID: bundleID, pid: pid, windowID: windowID)
        guard isSettable(initial.element, kAXPositionAttribute as CFString) else {
            throw ToolFailure("The exact top-level AX window does not expose a writable position; nothing was moved.", .unsupported)
        }
        let centerX = initial.frame.x + initial.frame.width / 2
        let centerY = initial.frame.y + initial.frame.height / 2
        let sourceDisplays = displayList().filter {
            AgentDisplayRect(CGDisplayBounds($0)).contains(centerX: centerX, centerY: centerY)
        }
        guard sourceDisplays.count == 1, let sourceDisplayID = sourceDisplays.first else {
            throw ToolFailure("The window's original display could not be identified unambiguously; nothing was moved.", .unsupported)
        }
        let sourceDisplayBounds = AgentDisplayRect(CGDisplayBounds(sourceDisplayID))
        guard initial.frame.isContained(in: sourceDisplayBounds),
              let sourceDisplayUUID = agentDisplayDisplayUUID(sourceDisplayID) else {
            throw ToolFailure("The original display identity or full window geometry could not be saved; nothing was moved.", .unsupported)
        }

        let prepared = try agentDisplayRequest(action: .movePrepare, identity: initial.identity,
                                               sourceDisplayID: sourceDisplayID,
                                               sourceDisplayUUID: sourceDisplayUUID,
                                               sourceDisplayBounds: sourceDisplayBounds,
                                               originalFrame: initial.frame)
        guard let record = prepared.record, let displayID = prepared.displayID,
              let displayBounds = prepared.displayBounds, let target = prepared.targetFrame,
              record.identity == initial.identity, record.originalFrame.approximatelyEquals(initial.frame),
              record.sourceDisplayID == sourceDisplayID, record.sourceDisplayUUID == sourceDisplayUUID,
              record.sourceDisplayBounds.approximatelyEquals(sourceDisplayBounds),
              record.agentDisplayID == displayID,
              target.isContained(in: displayBounds), displayID != sourceDisplayID else {
            throw ToolFailure("MacControl.app did not return a verified agent-display placement record.", .setup)
        }
        do {
            let current = try agentDisplayAXWindow(bundleID: bundleID, pid: pid, windowID: windowID)
            guard current.identity == initial.identity,
                  current.frame.approximatelyEquals(initial.frame) else {
                throw ToolFailure("The target process, window, or geometry changed before movement; nothing was sent.", .staleRef)
            }
            try cancellation.check()
            try setAgentDisplayPosition(current.element, target)
            let placed = try waitForAgentDisplayFrame(bundleID: bundleID, pid: pid, windowID: windowID,
                                                      identity: initial.identity, target: target)
            let confirmation = try agentDisplayRequest(action: .moveConfirm, recordID: record.recordID,
                                                       identity: initial.identity, observedFrame: placed)
            guard confirmation.succeeded, let parked = confirmation.record,
                  parked.phase == .parked else {
                throw ToolFailure("MacControl.app could not confirm the parked window. Use its local Restore Parked Windows control before continuing.", .outcomeUnknown, delivered: true)
            }
            parkedAgentDisplayLock.lock()
            parkedAgentDisplayRecordIDs.insert(record.recordID)
            parkedAgentDisplayLock.unlock()
            lastCapture = nil
            computerUseSessions.removeAll()
            return ["action": "move", "enabled": true, "records": [],
                    "record": agentDisplayRecordSummary(parked),
                    "message": "The exact AX window was moved without resizing and its new position was verified. Capture a fresh screenshot before any next action; the old screenshot IDs are invalid."]
        } catch {
            if let failure = error as? ToolFailure, failure.kind == .outcomeUnknown {
                throw failure
            }
            let observed = try? agentDisplayAXWindow(bundleID: bundleID, pid: pid, windowID: windowID)
            if let observed, observed.identity == initial.identity,
               observed.frame.approximatelyEquals(target) {
                let parked = try? agentDisplayRequest(action: .moveConfirm, recordID: record.recordID,
                                                      identity: initial.identity, observedFrame: observed.frame,
                                                      checkCancellation: false)
                if parked?.succeeded == true {
                    _ = try? restoreAgentDisplayRecord(record.recordID, localRecoveryConfirmed: false,
                                                       checkCancellation: false)
                } else {
                    _ = try? agentDisplayRequest(action: .moveAbort, recordID: record.recordID,
                                                 identity: observed.identity, observedFrame: observed.frame,
                                                 checkCancellation: false)
                }
            } else {
                _ = try? agentDisplayRequest(action: .moveAbort, recordID: record.recordID,
                                             identity: observed?.identity, observedFrame: observed?.frame,
                                             checkCancellation: false)
            }
            if let failure = error as? ToolFailure { throw failure }
            if error is CancelledError { throw CancelledError() }
            throw ToolFailure("Window movement did not complete with a verified result. MacControl.app kept the restore record; inspect mac_agent_display action=list and use the local recovery control if needed.", .outcomeUnknown, delivered: true)
        }
    }

    private func restoreAgentDisplayRecord(_ recordID: UUID,
                                           localRecoveryConfirmed: Bool,
                                           checkCancellation: Bool = true) throws {
        let listed = try agentDisplayRequest(action: .list, checkCancellation: checkCancellation)
        guard let record = listed.records.first(where: { $0.recordID == recordID }) else {
            throw ToolFailure("MacControl.app has no restore record with that ID.", .staleRef)
        }
        let target = try agentDisplayAXWindow(bundleID: nil, pid: pid_t(record.identity.process.pid),
                                              windowID: CGWindowID(record.identity.windowID),
                                              expectedIdentity: record.identity)
        guard localRecoveryConfirmed || (record.phase == .parked
                && record.placedFrame?.approximatelyEquals(target.frame) == true) else {
            throw ToolFailure("The exact window is no longer at its verified agent-display position. Automatic restoration stopped; use the local MacControl.app recovery control.", .staleRef)
        }
        let prepared = try agentDisplayRequest(action: .restorePrepare, recordID: recordID,
                                               identity: target.identity, currentFrame: target.frame,
                                               localRecoveryConfirmed: localRecoveryConfirmed,
                                               checkCancellation: checkCancellation)
        guard prepared.succeeded, let restoring = prepared.record,
              restoring.phase == .restoring,
              let destination = prepared.targetFrame,
              destination.approximatelyEquals(record.originalFrame) else {
            throw ToolFailure("MacControl.app refused automatic restoration because the saved identity, display, or geometry could not be confirmed.", .unsupported)
        }
        var positionAttempted = false
        do {
            let current = try agentDisplayAXWindow(bundleID: nil, pid: pid_t(record.identity.process.pid),
                                                   windowID: CGWindowID(record.identity.windowID),
                                                   expectedIdentity: record.identity)
            guard current.identity == record.identity,
                  localRecoveryConfirmed || current.frame.approximatelyEquals(record.placedFrame!) else {
                throw ToolFailure("The target window changed before restore; no automatic movement was sent.", .staleRef)
            }
            if checkCancellation { try cancellation.check() }
            guard isSettable(current.element, kAXPositionAttribute as CFString) else {
                throw ToolFailure("The exact AX window no longer exposes a writable position; its restore record was kept.", .unsupported)
            }
            positionAttempted = true
            try setAgentDisplayPosition(current.element, destination)
            let restoredFrame = try waitForAgentDisplayFrame(bundleID: nil,
                                                              pid: pid_t(record.identity.process.pid),
                                                              windowID: CGWindowID(record.identity.windowID),
                                                              identity: record.identity, target: destination,
                                                              checkCancellation: checkCancellation)
            let confirmation = try agentDisplayRequest(action: .restoreConfirm, recordID: recordID,
                                                       identity: record.identity, observedFrame: restoredFrame,
                                                       localRecoveryConfirmed: localRecoveryConfirmed,
                                                       checkCancellation: checkCancellation)
            guard confirmation.succeeded else {
                throw ToolFailure("The restored geometry could not be committed by MacControl.app; its local recovery record was retained.", .outcomeUnknown, delivered: true)
            }
            parkedAgentDisplayLock.lock()
            parkedAgentDisplayRecordIDs.remove(recordID)
            parkedAgentDisplayLock.unlock()
            lastCapture = nil
            computerUseSessions.removeAll()
            return
        } catch {
            if let failure = error as? ToolFailure, failure.kind == .outcomeUnknown {
                throw failure
            }
            let observed = try? agentDisplayAXWindow(bundleID: nil, pid: pid_t(record.identity.process.pid),
                                                     windowID: CGWindowID(record.identity.windowID),
                                                     expectedIdentity: record.identity)
            if positionAttempted, let observed, observed.identity == record.identity,
               observed.frame.approximatelyEquals(destination) {
                _ = try? agentDisplayRequest(action: .restoreConfirm, recordID: recordID,
                                             identity: record.identity, observedFrame: observed.frame,
                                             localRecoveryConfirmed: localRecoveryConfirmed,
                                             checkCancellation: false)
                parkedAgentDisplayLock.lock()
                parkedAgentDisplayRecordIDs.remove(recordID)
                parkedAgentDisplayLock.unlock()
            } else {
                _ = try? agentDisplayRequest(action: positionAttempted ? .restoreAbort : .restoreCancel,
                                             recordID: recordID,
                                             localRecoveryConfirmed: !positionAttempted && localRecoveryConfirmed,
                                             checkCancellation: false)
            }
            if let failure = error as? ToolFailure { throw failure }
            if error is CancelledError { throw CancelledError() }
            throw ToolFailure("The window restore could not be verified. The app-owned record remains available for local recovery.", .outcomeUnknown, delivered: true)
        }
    }

    private func agentDisplayAXWindow(bundleID: String?, pid: pid_t, windowID: CGWindowID,
                                      expectedIdentity: AgentDisplayWindowIdentity? = nil) throws -> AgentDisplayAXWindow {
        guard let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated,
              application.activationPolicy == .regular,
              bundleID == nil || application.bundleIdentifier == bundleID,
              let start = processStartTime(pid) else {
            throw ToolFailure("The exact target process is unavailable or has changed; nothing was moved.", .staleRef)
        }
        let identity = AgentDisplayWindowIdentity(
            process: AgentDisplayProcessIdentity(pid: pid, startSeconds: Int64(start.tv_sec),
                                                 startMicroseconds: start.tv_usec),
            windowID: windowID
        )
        guard identity.isValid, expectedIdentity == nil || expectedIdentity == identity else {
            throw ToolFailure("The target PID was reused or the saved process start identity changed.", .staleRef)
        }
        let appElement = AXUIElementCreateApplication(pid)
        let (windows, status) = readWindowElements(appElement, kAXWindowsAttribute)
        guard status == .success else {
            throw ToolFailure("The target app does not provide a complete top-level AX window list.", .unsupported)
        }
        let matches = windows.filter { SkyLightWindowCapture.nativeWindowID(for: $0) == windowID }
        guard matches.count == 1, let element = matches.first,
              readWindowRole(element).0 == kAXWindowRole else {
            throw ToolFailure("The exact window ID does not map to one top-level AXWindow; nothing was moved.", .staleRef)
        }
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(element, &ownerPID) == .success, ownerPID == pid,
              let cgFrame = frame(of: element) else {
            throw ToolFailure("The exact AX window owner or geometry could not be verified.", .staleRef)
        }
        let currentStart = processStartTime(pid)
        guard currentStart?.tv_sec == start.tv_sec, currentStart?.tv_usec == start.tv_usec else {
            throw ToolFailure("The target process exited or relaunched while its window was inspected.", .staleRef)
        }
        let geometry = AgentDisplayRect(cgFrame)
        guard geometry.isValid, geometry.width >= 1, geometry.height >= 1 else {
            throw ToolFailure("The exact AX window has invalid or empty geometry.", .unsupported)
        }
        return AgentDisplayAXWindow(element: element, identity: identity, frame: geometry)
    }

    private func setAgentDisplayPosition(_ element: AXUIElement, _ frame: AgentDisplayRect) throws {
        guard frame.isValid else { throw ToolFailure("The requested window position is invalid.") }
        var point = CGPoint(x: frame.x, y: frame.y)
        guard let value = AXValueCreate(.cgPoint, &point) else {
            throw ToolFailure("Could not encode the requested AX window position.", .internalError)
        }
        let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
        guard result == .success else {
            throw ToolFailure("The target AX window rejected its position change (AX error \(result.rawValue)).", .outcomeUnknown, delivered: true)
        }
    }

    private func waitForAgentDisplayFrame(bundleID: String?, pid: pid_t, windowID: CGWindowID,
                                          identity: AgentDisplayWindowIdentity,
                                          target: AgentDisplayRect,
                                          checkCancellation: Bool = true) throws -> AgentDisplayRect {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            if checkCancellation { try cancellation.check() }
            let current = try agentDisplayAXWindow(bundleID: bundleID, pid: pid, windowID: windowID,
                                                   expectedIdentity: identity)
            if current.frame.approximatelyEquals(target) { return current.frame }
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
        } while Date() < deadline
        throw ToolFailure("The window did not report the requested geometry within two seconds; its outcome is unknown.", .outcomeUnknown, delivered: true)
    }

    private func agentDisplayRecordSummary(_ record: AgentDisplayRestoreRecord) -> [String: Any] {
        ["record_id": record.recordID.uuidString,
         "pid": Int(record.identity.process.pid), "window_id": Int(record.identity.windowID),
         "phase": record.phase.rawValue, "source_display_id": Int(record.sourceDisplayID),
         "original_frame": agentDisplayRectJSON(record.originalFrame),
         "agent_display_id": record.agentDisplayID.map { Int($0) } as Any? ?? NSNull(),
         "agent_display_frame": record.agentDisplayBounds.map(agentDisplayRectJSON) as Any? ?? NSNull(),
         "placed_frame": record.placedFrame.map(agentDisplayRectJSON) as Any? ?? NSNull()]
    }

    private func agentDisplayRectJSON(_ rect: AgentDisplayRect) -> [String: Double] {
        ["x": rect.x, "y": rect.y, "width": rect.width, "height": rect.height]
    }

    private func agentDisplayRequest(action: AgentDisplayIPCAction,
                                     recordID: UUID? = nil,
                                     identity: AgentDisplayWindowIdentity? = nil,
                                     sourceDisplayID: UInt32? = nil,
                                     sourceDisplayUUID: String? = nil,
                                     sourceDisplayBounds: AgentDisplayRect? = nil,
                                     originalFrame: AgentDisplayRect? = nil,
                                     currentFrame: AgentDisplayRect? = nil,
                                     observedFrame: AgentDisplayRect? = nil,
                                     localRecoveryConfirmed: Bool = false,
                                     checkCancellation: Bool = true) throws -> AgentDisplayIPCResponse {
        let check = curtainCheck()
        guard check.phase == .off else {
            throw ToolFailure("Agent-display placement requires the local Screen Curtain to be off.", .setup)
        }
        let publication: CurtainPublication?
        do { publication = try CurtainIPCStore.readPublication() }
        catch { throw ToolFailure("MacControl.app's private coordinator state could not be verified.", .setup) }
        guard let publication, publication.phase == .off,
              CurtainPublicationOwnerDecision.evaluate(publication, running: curtainProcessIdentities()) == .currentCoordinator else {
            throw ToolFailure("MacControl.app must be running as the current owner before using its agent display.", .setup)
        }
        let request = AgentDisplayIPCRequest(coordinatorID: publication.coordinatorID, action: action,
                                             recordID: recordID, identity: identity,
                                             sourceDisplayID: sourceDisplayID,
                                             sourceDisplayUUID: sourceDisplayUUID,
                                             sourceDisplayBounds: sourceDisplayBounds,
                                             originalFrame: originalFrame,
                                             currentFrame: currentFrame, observedFrame: observedFrame,
                                             localRecoveryConfirmed: localRecoveryConfirmed)
        do {
            let token = checkCancellation ? cancellation : nil
            let response = try AgentDisplayIPCStore.send(request, cancellationCheck: {
                if let token { try token.check() }
            })
            guard response.succeeded else {
                if action != .list, response.errorCode == "owner_operation_failed" {
                    throw ToolFailure("MacControl.app claimed the agent-display request but could not confirm its saved state. Inspect mac_agent_display action=list or use the local recovery control before retrying.", .outcomeUnknown, delivered: true)
                }
                throw ToolFailure("MacControl.app refused the agent-display request (\(response.errorCode ?? "owner_operation_failed")). The restore journal remains app-owned.", .unsupported)
            }
            return response
        } catch let interrupted as AgentDisplayIPCStore.Interrupted {
            var rollbackConfirmed = true
            if let response = interrupted.response, response.succeeded {
                if action == .movePrepare, let record = response.record {
                    do {
                        let rollback = try agentDisplayRequest(action: .moveAbort, recordID: record.recordID,
                                                              identity: record.identity,
                                                              observedFrame: record.originalFrame,
                                                              checkCancellation: false)
                        rollbackConfirmed = rollback.succeeded
                    } catch { rollbackConfirmed = false }
                } else if action == .restorePrepare, let record = response.record {
                    do {
                        let rollback = try agentDisplayRequest(action: .restoreCancel, recordID: record.recordID,
                                                              localRecoveryConfirmed: localRecoveryConfirmed,
                                                              checkCancellation: false)
                        rollbackConfirmed = rollback.succeeded
                    } catch { rollbackConfirmed = false }
                }
            }
            if interrupted.cancelled {
                guard interrupted.requestWasClaimed || interrupted.response != nil else {
                    throw CancelledError()
                }
                let message = rollbackConfirmed
                    ? "Cancellation raced with an app-owned agent-display request that had already been claimed. Its state is unknown; inspect mac_agent_display action=list before taking another action. No retry was issued."
                    : "Cancellation raced with a claimed app-owned agent-display request and its best-effort rollback was not confirmed. Its state is unknown; use MacControl.app's local recovery control. No retry was issued."
                throw ToolFailure(message, .outcomeUnknown, delivered: true)
            }
            let unknown = interrupted.requestWasClaimed || interrupted.response != nil
            throw ToolFailure(unknown
                              ? "The app-owned agent-display request was claimed but its final state was not confirmed. Inspect mac_agent_display action=list before retrying."
                              : "The request expired before MacControl.app claimed it and was withdrawn; no window movement was started.",
                              unknown ? .outcomeUnknown : .timeout,
                              delivered: unknown ? true : false)
        } catch let failure as ToolFailure {
            throw failure
        } catch is CancelledError {
            throw CancelledError()
        } catch {
            throw ToolFailure("MacControl.app did not complete the private agent-display request; no unverified result was accepted.", .timeout)
        }
    }

    func restoreParkedAgentWindowsOnSessionEnd() {
        parkedAgentDisplayLock.lock()
        let recordIDs = parkedAgentDisplayRecordIDs
        parkedAgentDisplayRecordIDs.removeAll()
        parkedAgentDisplayLock.unlock()
        let cleanupCancellation = Cancellation()
        guard (try? inputLock.lock(timeout: 8, cancellation: cleanupCancellation)) == true else { return }
        defer { inputLock.unlock() }
        for recordID in recordIDs {
            do { _ = try restoreAgentDisplayRecord(recordID, localRecoveryConfirmed: false,
                                                   checkCancellation: false) }
            catch { continue }
        }
    }

    func restoreAgentDisplayWindows(localRecoveryConfirmed: Bool) -> Bool {
        let preflight = AgentDisplayLocalRestorePreflight.evaluate(
            accessibilityTrusted: AXIsProcessTrusted(),
            sessionAvailable: inputBlockReason() == nil,
            curtainIsOff: curtainCheck().phase == .off
        )
        guard preflight == .ready else {
            let message: String
            switch preflight {
            case .accessibilityRequired:
                message = "Local agent-display recovery skipped: Accessibility permission is missing. No window movement was attempted; the restore record remains in MacControl.app.\n"
            case .sessionUnavailable:
                message = "Local agent-display recovery skipped: the user session is locked or unavailable. No window movement was attempted; the restore record remains in MacControl.app.\n"
            case .curtainUnavailable:
                message = "Local agent-display recovery skipped: Screen Curtain is not off. No window movement was attempted; the restore record remains in MacControl.app.\n"
            case .ready:
                message = ""
            }
            FileHandle.standardError.write(Data(message.utf8))
            return false
        }
        let cleanupCancellation = Cancellation()
        guard (try? inputLock.lock(timeout: 10, cancellation: cleanupCancellation)) == true else {
            FileHandle.standardError.write(Data("Local agent-display recovery skipped: another input task holds the shared lock. No window movement was attempted.\n".utf8))
            return false
        }
        defer { inputLock.unlock() }
        do {
            let response = try agentDisplayRequest(action: .list, checkCancellation: false)
            var succeeded = true
            for record in response.records {
                do { _ = try restoreAgentDisplayRecord(record.recordID,
                                                       localRecoveryConfirmed: localRecoveryConfirmed,
                                                       checkCancellation: false) }
                catch {
                    succeeded = false
                    FileHandle.standardError.write(Data("A local agent-display restore could not be verified; its MacControl.app recovery record was kept.\n".utf8))
                }
            }
            return succeeded
        } catch {
            FileHandle.standardError.write(Data("Local agent-display recovery did not complete; the MacControl.app restore journal remains available.\n".utf8))
            return false
        }
    }

    private func status() -> [String: Any] {
        let display = CGMainDisplayID()
        let bounds = CGDisplayBounds(display)
        let app = frontmostFromWorkspace()
        var info: [String: Any] = [
            "screen_recording": CGPreflightScreenCaptureAccess(),
            "accessibility": AXIsProcessTrusted(),
            "frontmost_app": app?.localizedName ?? NSNull(),
            "frontmost_bundle_id": app?.bundleIdentifier ?? NSNull(),
            "display_available": bounds.width > 0 && bounds.height > 0,
            "main_display": ["x": bounds.origin.x, "y": bounds.origin.y, "width": bounds.width, "height": bounds.height],
            "last_screenshot": lastCapture.map { ["width": $0.width, "height": $0.height] } ?? NSNull()
        ]
        info["computer_use_observations"] = computerUseSessions.status(
            now: ProcessInfo.processInfo.systemUptime
        ).json
        let blockReason = inputBlockReason()
        info["screen_locked"] = blockReason != nil
        info["screen_locked_reason"] = blockReason ?? NSNull()
        info["curtain_state"] = curtainCheck().phase.rawValue
        info["displays"] = displayList().enumerated().map { index, id -> [String: Any] in
            let frame = CGDisplayBounds(id)
            return ["index": index + 1, "id": Int(id), "main": id == display, "x": frame.origin.x, "y": frame.origin.y,
                    "width": frame.width, "height": frame.height]
        }
        if let cursor = CGEvent(source: nil)?.location {
            info["cursor_display"] = ["x": cursor.x, "y": cursor.y]
            if let capture = lastCapture,
               case .display(_, let bounds, _) = capture.coordinates,
               bounds.width > 0, bounds.height > 0 {
                info["cursor_screenshot"] = [
                    "x": (cursor.x - bounds.origin.x) * Double(capture.width) / bounds.width,
                    "y": (cursor.y - bounds.origin.y) * Double(capture.height) / bounds.height
                ]
            }
        }
        return info
    }

    private func curtainStatus() -> [String: Any] {
        let check = curtainCheck()
        let phase = check.phase
        let locked = inputBlockReason() != nil
        let message: String
        switch phase {
        case .fault where check.problem != nil:
            message = "\(check.problem ?? "") Agent actions are paused."
        case .off:
            message = "The local Screen Curtain is off."
        case .active:
            message = "The local Screen Curtain is active. AX actions remain available while macOS is unlocked, and mac_screenshot leaves out the curtain; coordinate input, keyboard input, and recording are paused."
        case .preparing, .releasing, .fault:
            message = "Curtain coverage is changing or could not be confirmed. Agent actions are paused; check mac_curtain_status, then reopen MacControl.app at the Mac if it stays there."
        }
        return ["state": phase.rawValue, "native_screen_locked": locked,
                "display_count": NSScreen.screens.count, "message": message]
    }

    private func enableCurtain() throws -> [String: Any] {
        if let reason = inputBlockReason() { throw ToolFailure(reason, .screenLocked) }
        let initialCheck = curtainCheck()
        switch initialCheck.phase {
        case .active:
            return try confirmedActiveCurtainResult(initialCheck)
        case .off:
            break
        case .preparing, .releasing, .fault:
            throw ToolFailure("The local Screen Curtain is changing or cannot be confirmed. Check mac_curtain_status before trying again.", .setup)
        }

        guard let runningApp = runningCurtainApps().first else {
            throw ToolFailure("MacControl.app is not running, so it cannot cover the displays. Open MacControl.app at the Mac, then try again.", .setup)
        }

        let publication: CurtainPublication
        do {
            guard let current = try CurtainIPCStore.readPublication(),
                  current.phase == .off,
                  current.ownerPID == runningApp.processIdentifier,
                  CurtainPublicationOwnerDecision.evaluate(current, running: curtainProcessIdentities())
                    == .currentCoordinator else {
                throw ToolFailure("MacControl.app is running without a ready Screen Curtain coordinator. Update or relaunch MacControl.app and MacControlHelper so their versions match; actions remain paused.", .setup)
            }
            publication = current
        } catch let failure as ToolFailure {
            throw failure
        } catch {
            throw ToolFailure("Could not read MacControl.app's private Screen Curtain status: \(error.localizedDescription). Actions remain paused.", .setup)
        }

        let requestDeadline: Date
        do {
            requestDeadline = try CurtainIPCStore.writeEnableRequest(coordinatorID: publication.coordinatorID)
        } catch {
            throw ToolFailure("Could not send a private Screen Curtain request to MacControl.app: \(error.localizedDescription)", .setup)
        }

        // Do not take inputLock here. MacControl.app needs that lock to cover the displays safely.
        let waitDeadline = requestDeadline.addingTimeInterval(1)
        while Date() < waitDeadline {
            try cancellation.check()
            if let reason = inputBlockReason() { throw ToolFailure(reason, .screenLocked) }

            let check = curtainCheck()
            if check.phase == .active {
                return try confirmedActiveCurtainResult(check)
            }
            if check.phase == .fault || check.phase == .releasing {
                throw ToolFailure(check.problem ?? "MacControl.app could not confirm full-display curtain coverage. Check mac_curtain_status.", .setup)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        if let reason = inputBlockReason() { throw ToolFailure(reason, .screenLocked) }
        let finalCheck = curtainCheck()
        if finalCheck.phase == .active { return try confirmedActiveCurtainResult(finalCheck) }
        throw ToolFailure("MacControl.app did not report verified coverage of every display before the request expired. No success is claimed; check mac_curtain_status.", .timeout)
    }

    private func confirmedActiveCurtainResult(_ check: CurtainCheck) throws -> [String: Any] {
        guard check.phase == .active, check.problem == nil else {
            throw ToolFailure(check.problem ?? "MacControl.app could not confirm full-display curtain coverage.", .setup)
        }
        if let reason = inputBlockReason() { throw ToolFailure(reason, .screenLocked) }
        let status = curtainStatus()
        guard status["state"] as? String == CurtainPhase.active.rawValue,
              status["native_screen_locked"] as? Bool == false else {
            throw ToolFailure("The native session locked or full-display curtain coverage changed before confirmation.", .screenLocked)
        }
        return status
    }

    private func computerUse(_ args: [String: Any],
                             regionWaitContext: ComputerUseRegionWaitContext?) throws -> [String: Any] {
        guard let action = args["action"] as? String, computerUseActions.contains(action) else {
            throw ToolFailure("action must be one of \(computerUseActions.joined(separator: ", ")).")
        }
        guard let rawApp = args["app"] as? String else {
            throw ToolFailure("app is required and must name one running app.")
        }
        let appQuery = rawApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appQuery.isEmpty else { throw ToolFailure("app must be a non-empty app name or bundle ID.") }
        let requestedPID = try computerUsePID(args["pid"])
        if action == "scroll", let rawModifiers = args["modifiers"] {
            guard let modifiers = rawModifiers as? [String],
                  ComputerUseMouseModifiers.flags(for: modifiers) != nil else {
                throw ToolFailure("scroll modifiers must be a unique list from cmd, shift, alt, ctrl; no scroll event was sent.")
            }
        }
        let background = try markupBoolean(args["background"], name: "background", defaultValue: true)
        guard let requiredPolicyOperations = AppAccessPolicyEnforcement.requiredComputerUseOperations(
            action: action, background: background) else {
            throw ToolFailure("action is not supported by the local computer-use policy mapping.", .invalidArgs)
        }
        let requestEntryPolicyState: AppAccessPolicyStoreState?
        if requiredPolicyOperations.contains(.backgroundInput)
            || requiredPolicyOperations.contains(.foregroundInput) {
            // Capture input policy before resolving the screenshot session or target process.
            requestEntryPolicyState = AppAccessPolicyStore.load()
        } else {
            requestEntryPolicyState = nil
        }
        let fullResolution = try markupBoolean(args["full_resolution"], name: "full_resolution", defaultValue: false)
        let requestedWindowID = try computerUseWindowID(args["window_id"])
        let skyLightClick = try ComputerUseSkyClickPolicy.isRequested(args["method"],
                                                                     action: action,
                                                                     background: background)
        let holdMilliseconds = try ComputerUseInputHold.milliseconds(args["hold_ms"])
        let keyRepeatCount = try ComputerUseInputHold.repeatCount(action == "key" ? args["repeat"] : nil)
        guard keyRepeatCount == 1 || holdMilliseconds == 0 else {
            throw ToolFailure("repeat above 1 cannot be combined with hold_ms or a held key chord; no input was sent.")
        }
        guard args["hold_ms"] == nil || action == "click" || action == "key" else {
            throw ToolFailure("hold_ms is only used with action=click or action=key; no input was sent.")
        }
        guard holdMilliseconds == 0 || !skyLightClick else {
            throw ToolFailure("hold_ms is unsupported with method=sky_click; no mouse event was sent.")
        }
        if holdMilliseconds > 0, action == "key", let rawModifiers = args["modifiers"] {
            guard let modifiers = rawModifiers as? [String] else {
                throw ToolFailure("modifiers must be an array of names.")
            }
            guard modifiers.count <= keyModifiers.count, Set(modifiers).count == modifiers.count,
                  modifiers.allSatisfy(keyModifiers.contains) else {
                throw ToolFailure("A held key chord accepts unique modifiers from \(keyModifiers.joined(separator: ", ")).")
            }
        }
        if holdMilliseconds > 0, action == "key",
           let rawKey = args["key"] as? String {
            let keyName = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !keyName.isEmpty else {
                throw ToolFailure("key must be a character or named key.")
            }
            guard !keyModifiers.contains(keyName) else {
                throw ToolFailure("hold_ms requires one non-modifier key; modifier-only holds are unsupported.")
            }
        }
        let resolvedMultiKeys: [ComputerUseResolvedKey]?
        if let rawKeys = args["keys"] {
            guard action == "key" else {
                throw ToolFailure("keys is only used with action=key; no input was sent.")
            }
            guard args["key"] == nil else {
                throw ToolFailure("key and keys are mutually exclusive; no input was sent.")
            }
            guard holdMilliseconds > 0 else {
                throw ToolFailure("keys requires hold_ms from 1 to \(ComputerUseInputHold.maximumMilliseconds); no input was sent.")
            }
            resolvedMultiKeys = try computerUseResolveMultiKeys(rawKeys)
        } else {
            resolvedMultiKeys = nil
        }

        if action == "screenshot" {
            let includeAccessibility = try markupBoolean(args["include_accessibility"],
                                                         name: "include_accessibility", defaultValue: false)
            let keepAliveWhenOccluded = try markupBoolean(args["keep_alive_when_occluded"],
                                                          name: "keep_alive_when_occluded", defaultValue: false)
            try computerUseRejectUnusedArguments(args, allowed: ["app", "action", "background", "window_id",
                                                                  "pid", "full_resolution", "include_accessibility",
                                                                  "keep_alive_when_occluded"])
            return try computerUseScreenshot(appQuery: appQuery, requestedPID: requestedPID,
                                             windowID: requestedWindowID,
                                             background: background, fullResolution: fullResolution,
                                             requiredPolicyOperations: requiredPolicyOperations,
                                             includeAccessibility: includeAccessibility,
                                             keepAliveWhenOccluded: keepAliveWhenOccluded)
        }
        guard args["keep_alive_when_occluded"] == nil else {
            throw ToolFailure("keep_alive_when_occluded is only used with action=screenshot.")
        }
        guard args["include_accessibility"] == nil else {
            throw ToolFailure("include_accessibility is only used with action=screenshot.")
        }
        let waitAfterMilliseconds = try ComputerUsePostActionWait.milliseconds(args["wait_after_ms"])
        let regionWaitRequest: ComputerUseRegionWaitRequest?
        if action == "wait_region" {
            guard let regionWaitContext else {
                throw ToolFailure("The bounded region wait deadline was not initialized.", .internalError)
            }
            regionWaitRequest = regionWaitContext.request
        } else {
            regionWaitRequest = nil
        }
        guard let screenshotID = args["screenshot_id"] as? String, !screenshotID.isEmpty else {
            throw ToolFailure("Call mac_computer_use with action=screenshot first and pass its fresh screenshot_id; no input was sent.", .staleScreenshot)
        }
        guard let session = computerUseSessions.lookup(screenshotID,
                                                       now: ProcessInfo.processInfo.systemUptime) else {
            throw ToolFailure("screenshot_id is missing, stale, already consumed, or from another tool. Capture the exact app again with mac_computer_use action=screenshot; no input was sent.", .staleScreenshot)
        }
        let surface = session.frame.surface
        guard session.appQuery.caseInsensitiveCompare(appQuery) == .orderedSame else {
            computerUseSessions.remove(screenshotID)
            throw ToolFailure("app must name the same app used for this screenshot; the captured process/window token was invalidated and no input was sent.", .staleScreenshot)
        }
        guard requestedPID == nil || requestedPID == surface.pid else {
            computerUseSessions.remove(screenshotID)
            throw ToolFailure("pid must match the exact process pinned by screenshot_id; the token was invalidated and no input was sent.", .staleScreenshot)
        }
        let target: NSRunningApplication
        do {
            target = try computerUseTargetApp(appQuery, pid: surface.pid)
        } catch {
            computerUseSessions.remove(screenshotID)
            throw error
        }
        guard target.processIdentifier == surface.pid,
              let liveStart = processStartTime(target.processIdentifier),
              liveStart.tv_sec == surface.processStart.tv_sec,
              liveStart.tv_usec == surface.processStart.tv_usec else {
            computerUseSessions.remove(screenshotID)
            throw ToolFailure("The named app no longer resolves to the exact PID and process start captured by screenshot_id; capture it again before input.", .staleScreenshot)
        }
        guard background == surface.background, fullResolution == surface.fullResolution,
              requestedWindowID == nil || requestedWindowID == surface.windowID else {
            computerUseSessions.remove(screenshotID)
            throw ToolFailure("background, full_resolution, or window_id conflicts with the screenshot token. Capture again using the intended exact window and mode; no input was sent.", .staleScreenshot)
        }

        if let requestEntryPolicyState {
            let keyboard = action == "type" || action == "key"
            try ComputerUseScreen.validate(surface, for: target, points: [], keyboard: keyboard)
            try requireComputerUseInputPolicyAfterEntry(
                entryPolicyState: requestEntryPolicyState, action: action, background: background,
                requiredPolicyOperations: requiredPolicyOperations, target: target, session: session,
                screenTargetValidated: true)
        } else {
            try requireAppAccessPolicy(AppAccessPolicyStore.load(), bundleIdentifier: target.bundleIdentifier,
                                       operations: requiredPolicyOperations)
        }

        try computerUseRejectUnusedArguments(args, allowed: computerUseAllowedArguments(for: action))
        if action == "wait_region", let request = regionWaitRequest,
           let regionWaitContext {
            guard request.x < session.frame.image.width, request.y < session.frame.image.height,
                  request.width <= session.frame.image.width - request.x,
                  request.height <= session.frame.image.height - request.y else {
                throw ToolFailure("region must be a positive pixel rectangle fully inside the screenshot.")
            }
            guard request.width <= Int.max / 4 else {
                throw ToolFailure("region exceeds the bounded pixel comparison size.")
            }
            let pixelRowsPerBuffer = VisualRegionFingerprint.maximumPixelInputBytes / (request.width * 4)
            let requiredBufferCount = request.includePixelDiff ? 2 : 1
            guard request.height <= pixelRowsPerBuffer / requiredBufferCount else {
                throw ToolFailure("region exceeds the bounded pixel comparison size.")
            }
            // The one-use token is consumed before the first safety check or pixel observation.
            computerUseSessions.remove(screenshotID)
            return try computerUseWaitRegion(appQuery: appQuery, target: target,
                                             session: session, context: regionWaitContext)
        }
        if action == "zoom" {
            let region = try computerUseZoomRegion(args["region"], frame: session.frame)
            // Unlike input actions, zoom consumes the token before recapture starts. A failed or
            // cancelled read cannot leave the prior screenshot available for later input.
            computerUseSessions.remove(screenshotID)
            return try computerUseZoom(region: region, appQuery: appQuery,
                                       target: target, session: session)
        }
        guard let requestEntryPolicyState else {
            throw ToolFailure("The computer-use input policy entry state is unavailable.", .internalError)
        }
        return try computerUseAction(action, args: args, target: target, session: session,
                                     skyLightClick: skyLightClick,
                                     requiredPolicyOperations: requiredPolicyOperations,
                                     entryPolicyState: requestEntryPolicyState,
                                     holdMilliseconds: holdMilliseconds,
                                     repeatCount: keyRepeatCount,
                                     resolvedMultiKeys: resolvedMultiKeys,
                                     waitAfterMilliseconds: waitAfterMilliseconds)
    }

    private func computerUseFailure(_ error: Error) -> Error {
        guard var failure = error as? ToolFailure else { return error }
        failure.details["reason"] = failure.details["reason"] ?? failure.kind.rawValue.lowercased()
        if failure.details["evidence"] == nil {
            failure.details["evidence"] = (failure.details["event_posted"] as? Bool == true)
                ? ["input_events_posted"] : []
        }
        if failure.details["next_step"] == nil {
            switch failure.kind.retry {
            case "check": failure.details["next_step"] = "Observe the target state before any retry or further effect."
            case "refresh": failure.details["next_step"] = "Capture a fresh screenshot or AX tree, then reselect the target."
            case "safe": failure.details["next_step"] = "Retry after the target and session are ready."
            case "fix": failure.details["next_step"] = "Correct the app target or arguments before retrying."
            default: failure.details["next_step"] = "Resolve the macOS permission or session requirement before retrying."
            }
        }
        return failure
    }

    private func resolveScheduledTargetIdentity(_ candidate: TargetProcessRouteCandidate) -> TargetProcessIdentity? {
        switch candidate {
        case .appQuery(let query, let pid):
            let applications = regularApps().compactMap { application -> TargetProcessAppDescriptor? in
                guard let identity = processIdentityForScheduling(application) else { return nil }
                return TargetProcessAppDescriptor(identity: identity, localizedName: application.localizedName)
            }
            return TargetProcessIdentityResolver.unique(query: query, pid: pid, from: applications)
        case .accessibilityRef(let reference):
            guard case .found(let ref) = refs.lookup(reference),
                  refs.confirmCurrentRun(ref),
                  let app = NSRunningApplication(processIdentifier: ref.pid),
                  let identity = processIdentityForScheduling(app),
                  identity.matches(bundleIdentifier: ref.bundleIdentifier,
                                   pid: Int32(ref.pid),
                                   processStartSeconds: Int64(ref.processStart.tv_sec),
                                   processStartMicroseconds: ref.processStart.tv_usec) else { return nil }
            return identity
        }
    }

    private func processIdentityForScheduling(_ application: NSRunningApplication) -> TargetProcessIdentity? {
        guard let resolved = appAccessPolicyIdentity(application)?.identity,
              let bundleIdentifier = resolved.bundleIdentifier else { return nil }
        return TargetProcessIdentity(bundleIdentifier: bundleIdentifier, pid: resolved.pid,
                                     processStartSeconds: resolved.processStartSeconds,
                                     processStartMicroseconds: resolved.processStartMicroseconds)
    }

    private func processIdentity(pid: pid_t, processStart: timeval,
                                  bundleIdentifier: String?) -> TargetProcessIdentity? {
        TargetProcessIdentity(bundleIdentifier: bundleIdentifier, pid: Int32(pid),
                              processStartSeconds: Int64(processStart.tv_sec),
                              processStartMicroseconds: processStart.tv_usec)
    }

    private func generationStampForRef(pid: pid_t, processStart: timeval,
                                       bundleIdentifier: String?) -> TargetProcessObservationStamp? {
        guard activeObservationStamp != nil,
              let identity = processIdentity(pid: pid, processStart: processStart,
                                             bundleIdentifier: bundleIdentifier),
              activeTargetProcessIdentity == nil || activeTargetProcessIdentity == identity else { return nil }
        return try? targetProcessScheduler.generations.observationStamp(for: identity)
    }

    private func captureGenerationStamp(for identity: TargetProcessIdentity?,
                                        includeAllRunningApps: Bool) throws -> TargetProcessObservationStamp {
        guard activeObservationStamp != nil else {
            throw ToolFailure("No shared operation lease protects this observation; no screenshot token was issued.", .staleScreenshot)
        }
        if includeAllRunningApps {
            let applications = regularApps()
            let identities = applications.compactMap(processIdentityForScheduling)
            guard identities.count == applications.count else {
                throw ToolFailure("A stable process identity could not be recorded for every running app; no screenshot token was issued.", .staleScreenshot)
            }
            return try targetProcessScheduler.generations.observationStamp(
                for: identity, including: identities)
        }
        guard let identity else {
            throw ToolFailure("A stable target process identity could not be recorded; no screenshot token was issued.", .staleScreenshot)
        }
        return try targetProcessScheduler.generations.observationStamp(for: identity)
    }

    private func observationStampIsCurrent(_ stamp: TargetProcessObservationStamp) throws -> Bool {
        guard try targetProcessScheduler.generations.isCurrent(stamp) else { return false }
        return stamp.targets.allSatisfy { currentScheduledApplication($0.identity) != nil }
    }

    private func validatePriorObservations(_ arguments: [String: Any], tool: String,
                                           under currentStamp: TargetProcessObservationStamp) throws {
        // `window` and `field` are input AX refs for screenshot/window selection and background input.
        // Only request arguments reach this method; response fields are not inspected here.
        let referenceKeys = ["ref", "root", "owner_window_ref", "window_ref", "window", "field"]
        for key in referenceKeys {
            guard let reference = arguments[key] as? String,
                  case .found(let ref) = refs.lookup(reference) else { continue }
            guard let stamp = ref.generationStamp,
                  let identity = processIdentity(pid: ref.pid, processStart: ref.processStart,
                                                bundleIdentifier: ref.bundleIdentifier),
                  stamp.globalEpoch == currentStamp.globalEpoch,
                  try TargetProcessObservationPolicy.accepts(
                    stamp, for: identity, using: targetProcessScheduler.generations),
                  try observationStampIsCurrent(stamp) else {
                refs.forget(reference)
                throw ToolFailure("This Accessibility ref was observed before the target app changed. Read a fresh AX observation; no action was dispatched.", .staleRef)
            }
        }

        let screenshotID = arguments["screenshot_id"] as? String
        if let screenshotID {
            let now = ProcessInfo.processInfo.systemUptime
            if computerUseSessions.contains(screenshotID, now: now) {
                guard let session = computerUseSessions.lookup(
                    screenshotID, now: now,
                    isGenerationCurrent: { [weak self] stamp in
                        guard let self else { return false }
                        return (try? self.observationStampIsCurrent(stamp)) == true
                    }) else {
                    throw ToolFailure("This screenshot session is stale because its target app changed or relaunched. Capture a fresh screenshot before acting.", .staleScreenshot)
                }
                guard try TargetProcessObservationPolicy.accepts(
                        session.generationStamp, for: session.targetIdentity,
                        using: targetProcessScheduler.generations),
                      try observationStampIsCurrent(session.generationStamp),
                      session.generationStamp.globalEpoch == currentStamp.globalEpoch,
                      currentScheduledApplication(session.targetIdentity, query: session.appQuery) != nil else {
                    computerUseSessions.remove(screenshotID)
                    throw ToolFailure("This screenshot session is stale because its target app changed or relaunched. Capture a fresh screenshot before acting.", .staleScreenshot)
                }
            }
        }
        if let capture = lastCapture,
           TargetProcessObservationPolicy.shouldValidateLastCapture(
               tool: tool, requestScreenshotID: screenshotID,
               captureScreenshotID: capture.screenshotID),
           !(try observationStampIsCurrent(capture.generationStamp)) {
            lastCapture = nil
            throw ToolFailure("This screenshot is stale because a target process changed after capture. Capture a fresh screenshot before acting.", .staleScreenshot)
        }
    }

    private func currentScheduledApplication(_ identity: TargetProcessIdentity,
                                            query: String? = nil) -> NSRunningApplication? {
        guard let application = NSRunningApplication(processIdentifier: pid_t(identity.pid)),
              !application.isTerminated,
              application.activationPolicy == .regular,
              processIdentityForScheduling(application) == identity else { return nil }
        if let query {
            let matchesBundle = application.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame
            let matchesName = application.localizedName?.caseInsensitiveCompare(query) == .orderedSame
            guard matchesBundle || matchesName else { return nil }
        }
        return application
    }

    private func scheduledTargetStillMatches(_ candidate: TargetProcessRouteCandidate,
                                             identity: TargetProcessIdentity) -> Bool {
        guard currentScheduledApplication(identity) != nil else { return false }
        switch candidate {
        case .appQuery(let query, let pid):
            guard pid == nil || pid == identity.pid,
                  currentScheduledApplication(identity, query: query) != nil else { return false }
            // A name that became ambiguous while waiting no longer identifies this process uniquely.
            return resolveScheduledTargetIdentity(candidate) == identity
        case .accessibilityRef:
            return resolveScheduledTargetIdentity(candidate) == identity
        }
    }

    private func pinnedScheduledApplication(query: String) throws -> NSRunningApplication {
        guard let identity = activeTargetProcessIdentity,
              let application = currentScheduledApplication(identity, query: query) else {
            throw ToolFailure("The process pinned by the operation lease is no longer the exact named app. No action was sent.", .staleRef)
        }
        return application
    }

    private func computerUseTargetApp(_ query: String, pid requestedPID: pid_t? = nil) throws -> NSRunningApplication {
        if let identity = activeTargetProcessIdentity {
            guard requestedPID == nil || requestedPID == pid_t(identity.pid),
                  let application = currentScheduledApplication(identity, query: query) else {
                throw ToolFailure("The process pinned by the operation lease no longer matches the requested app and PID.", .staleScreenshot)
            }
            return application
        }
        if let requestedPID {
            guard let app = NSRunningApplication(processIdentifier: requestedPID),
                  !app.isTerminated, app.activationPolicy == .regular else {
                throw ToolFailure("PID \(requestedPID) is not a running regular app.", .appNotFound)
            }
            guard app.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame
                    || app.localizedName?.caseInsensitiveCompare(query) == .orderedSame else {
                throw ToolFailure("The running app with PID \(requestedPID) does not match \"\(query)\" by bundle ID or localized name.", .appNotFound)
            }
            return app
        }
        let apps = regularApps()
        let byBundle = apps.filter { $0.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame }
        let matches = byBundle.isEmpty
            ? apps.filter { $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame }
            : byBundle
        guard !matches.isEmpty else {
            throw ToolFailure("No running app with a Dock icon matches \"\(query)\". Launch it first.", .appNotFound)
        }
        guard matches.count == 1, let app = matches.first else {
            let listed = matches.map { "\($0.localizedName ?? "?") (\($0.bundleIdentifier ?? "no bundle ID"), pid \($0.processIdentifier))" }
            throw ToolFailure("\"\(query)\" matches multiple running apps: \(listed.joined(separator: ", ")). Use a bundle ID or quit the extra copies; no app was selected.", .appAmbiguous)
        }
        return app
    }

    private func computerUsePID(_ raw: Any?) throws -> pid_t? {
        guard let raw else { return nil }
        let value = try markupNumber(raw, name: "pid")
        guard value >= 1, value <= Double(Int32.max), value.rounded(.towardZero) == value else {
            throw ToolFailure("pid must be a positive Int32 process ID.")
        }
        return pid_t(value)
    }

    private func computerUseWindowID(_ raw: Any?) throws -> CGWindowID? {
        guard let raw else { return nil }
        let value = try markupNumber(raw, name: "window_id")
        guard value >= 1, value <= Double(UInt32.max), value.rounded(.towardZero) == value else {
            throw ToolFailure("window_id must be a positive integer window ID.")
        }
        return CGWindowID(value)
    }

    private func computerUseRejectUnusedArguments(_ args: [String: Any], allowed: Set<String>) throws {
        let unexpected = Set(args.keys).subtracting(allowed)
        guard unexpected.isEmpty else {
            throw ToolFailure("\(unexpected.sorted().joined(separator: ", ")) is not used with this mac_computer_use action.")
        }
    }

    private func computerUseAllowedArguments(for action: String) -> Set<String> {
        let common: Set<String> = ["app", "action", "screenshot_id", "background", "window_id", "full_resolution", "pid", "wait_after_ms"]
        switch action {
        case "zoom":
            return ["app", "action", "screenshot_id", "background", "window_id", "full_resolution", "pid", "region"]
        case "wait_region":
            return ["app", "action", "screenshot_id", "background", "window_id", "full_resolution", "pid",
                    "region", "stable_for_ms", "timeout_ms", "require_change", "expected_text", "include_text_diff",
                    "include_pixel_diff"]
        case "click": return common.union(["x", "y", "method", "modifiers", "hold_ms"])
        case "double_click": return common.union(["x", "y", "method", "modifiers"])
        case "triple_click": return common.union(["x", "y", "modifiers"])
        case "right_click", "middle_click": return common.union(["x", "y", "modifiers"])
        case "move": return common.union(["x", "y"])
        case "drag": return common.union(["x", "y", "to_x", "to_y", "path", "modifiers"])
        case "scroll": return common.union(["x", "y", "vertical", "horizontal", "modifiers"])
        case "type": return common.union(["text"])
        case "key": return common.union(["key", "keys", "modifiers", "hold_ms", "repeat"])
        default: return common
        }
    }

    private func computerUseScreenshot(appQuery: String, requestedPID: pid_t? = nil,
                                       windowID: CGWindowID?, background: Bool,
                                       fullResolution: Bool,
                                       requiredPolicyOperations: [AppAccessPolicyOperation],
                                       includeAccessibility: Bool = false,
                                       keepAliveWhenOccluded: Bool = false) throws -> [String: Any] {
        guard !keepAliveWhenOccluded || background else {
            throw ToolFailure("keep_alive_when_occluded requires background:true.")
        }
        if !keepAliveWhenOccluded { releaseComputerUseOcclusionKeepAlive() }
        if !background { computerUseSessions.removeAll() }
        try requireUnlocked()
        try requireCurtainOff("mac_computer_use screenshots")
        let appAccessPolicy = AppAccessPolicyStore.load()
        if case .unavailable = appAccessPolicy {
            throw ToolFailure("The local app access policy could not be validated; no screenshot was captured.", .permissionDenied)
        }
        let target = try computerUseTargetApp(appQuery, pid: requestedPID)
        try requireAppAccessPolicy(appAccessPolicy, bundleIdentifier: target.bundleIdentifier,
                                   operations: requiredPolicyOperations)
        guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
            throw ToolFailure("Screenshot-driven control is disabled for a system authentication app.", .unsupported)
        }
        let foregroundBefore = frontmostFromWorkspace()
        let frame: ComputerUseScreen.Frame
        do {
            frame = try ComputerUseScreen.capture(app: target, windowID: windowID,
                                                  background: background, fullResolution: fullResolution,
                                                  allowActivation: !background)
        } catch {
            releaseComputerUseOcclusionKeepAlive()
            let keepAliveOutcome: WindowOcclusionKeepAliveOutcome? = keepAliveWhenOccluded
                ? .refused("The screenshot did not pass the existing full-window capture checks; keep-alive was not armed.")
                : nil
            guard includeAccessibility,
                  let accessibility = computerUseAXOnlyObservation(app: target, appQuery: appQuery,
                                                                   requestedWindowID: windowID) else {
                throw error
            }
            let foregroundAfter = frontmostFromWorkspace()
            return computerUseAccessibilityOnlyResponse(appQuery: appQuery, app: target,
                                                         background: background, fullResolution: fullResolution,
                                                         accessibility: accessibility, captureError: error,
                                                         before: foregroundBefore, after: foregroundAfter,
                                                         occlusionKeepAlive: keepAliveOutcome)
        }
        guard frame.surface.pid == target.processIdentifier,
              frame.surface.background == background,
              frame.surface.fullResolution == fullResolution,
              windowID == nil || frame.surface.windowID == windowID,
              frame.image.width > 0, frame.image.height > 0 else {
            releaseComputerUseOcclusionKeepAlive()
            throw ToolFailure("The native screenshot did not preserve the requested app, window, or capture mode; no input token was issued.", .staleScreenshot)
        }
        do {
            try ComputerUseScreen.validate(frame.surface, for: target, points: [], keyboard: false)
        } catch {
            releaseComputerUseOcclusionKeepAlive()
            throw error
        }
        var foregroundAfter = frontmostFromWorkspace()
        var accessibility = includeAccessibility
            ? computerUseAccessibilityObservation(app: target, appQuery: appQuery, frame: frame)
            : nil
        // An opt-in AX read can take long enough for the target or desktop to change. Never issue an input token
        // against a screenshot whose baseline stopped passing the existing visual-input guards meanwhile.
        if includeAccessibility {
            do {
                try ComputerUseScreen.validate(frame.surface, for: target, points: [], keyboard: false)
            } catch {
                // The failed capture only makes this observation unusable; unrelated background
                // windows keep their own independently validated screenshot tokens.
                releaseComputerUseOcclusionKeepAlive()
                if let current = accessibility {
                    accessibility = ComputerUseAccessibilityObservation(
                        complete: current.complete, stoppedBy: current.stoppedBy,
                        pairedToImage: false,
                        windowID: current.windowID,
                        matchReason: error.localizedDescription, reason: current.reason,
                        tree: current.tree, code: current.code, retry: current.retry)
                }
                foregroundAfter = frontmostFromWorkspace()
                return try computerUseResponse(action: "screenshot", appQuery: appQuery, app: target,
                                               frame: frame, keyboardReady: false, eventPosted: false,
                                               before: foregroundBefore, after: foregroundAfter,
                                               message: "Returned the captured pixels, but the screenshot baseline changed during the optional AX read. No screenshot_id was issued; observe again before any visual input.",
                                               accessibility: accessibility, captureError: error,
                                               occlusionKeepAlive: keepAliveWhenOccluded
                                                   ? .refused("The screenshot baseline changed before registration.") : nil,
                                               issueScreenshotID: false)
            }
        }
        foregroundAfter = frontmostFromWorkspace()
        let keepAliveOutcome = keepAliveWhenOccluded
            ? ComputerUseScreen.armOcclusionKeepAlive(for: frame, owner: occlusionKeepAliveOwnerID)
            : nil
        if let keepAliveOutcome {
            switch keepAliveOutcome {
            case .enabled, .alreadyEnabled:
                occlusionKeepAliveWasUsed = true
            case .refused, .unavailable, .failed:
                releaseComputerUseOcclusionKeepAlive()
                if WindowOcclusionKeepAlive.shared.hasManagedState { occlusionKeepAliveWasUsed = true }
            }
        }
        do {
            return try computerUseResponse(action: "screenshot", appQuery: appQuery, app: target,
                                           frame: frame, keyboardReady: false, eventPosted: false,
                                           before: foregroundBefore, after: foregroundAfter,
                                           message: computerUseScreenshotMessage(app: target, frame: frame),
                                           accessibility: accessibility,
                                           occlusionKeepAlive: keepAliveOutcome)
        } catch {
            releaseComputerUseOcclusionKeepAlive()
            throw error
        }
    }

    private func computerUseScreenshotMessage(app: NSRunningApplication, frame: ComputerUseScreen.Frame) -> String {
        let mode = frame.surface.background ? "background window" : "visible desktop window"
        return "Captured the exact \(mode) for \(app.localizedName ?? "the app") using \(frame.surface.captureMethod), at \(frame.image.width) x \(frame.image.height) image pixels. Use x/y from the image's top-left. This screenshot_id permits one action; its result will contain a fresh image and ID."
    }

    private func computerUseZoomRegion(_ raw: Any?, frame: ComputerUseScreen.Frame) throws -> ComputerUseZoom.PixelRect {
        guard let region = raw as? [String: Any] else {
            throw ToolFailure("region is required for zoom and must contain integer x, y, width, and height.")
        }
        let unexpected = Set(region.keys).subtracting(["x", "y", "width", "height"])
        guard unexpected.isEmpty else {
            throw ToolFailure("region contains unsupported zoom fields.")
        }
        let x = try computerUseZoomInteger(region["x"], name: "region.x")
        let y = try computerUseZoomInteger(region["y"], name: "region.y")
        let width = try computerUseZoomInteger(region["width"], name: "region.width")
        let height = try computerUseZoomInteger(region["height"], name: "region.height")
        guard width > 0, height > 0,
              x <= frame.image.width, y <= frame.image.height,
              width <= frame.image.width - x, height <= frame.image.height - y else {
            throw ToolFailure("zoom region must be a positive half-open pixel rectangle fully inside the current screenshot.")
        }
        return ComputerUseZoom.PixelRect(x: x, y: y, width: width, height: height)
    }

    private func computerUseZoomInteger(_ raw: Any?, name: String) throws -> Int {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw ToolFailure("\(name) must be an exact non-negative integer.")
        }
        let numberType = String(cString: number.objCType)
        guard numberType != "f", numberType != "d",
              number.doubleValue.isFinite,
              number.doubleValue >= 0,
              number.doubleValue <= Double(Int32.max),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else {
            throw ToolFailure("\(name) must be an exact non-negative integer.")
        }
        return number.intValue
    }

    private func computerUseZoom(region: ComputerUseZoom.PixelRect, appQuery: String,
                                 target: NSRunningApplication,
                                 session: ComputerUseSession) throws -> [String: Any] {
        let original = session.frame
        let originalSurface = original.surface
        guard originalSurface.background else {
            throw ToolFailure("zoom requires a background-window screenshot; no screenshot token was issued.", .unsupported)
        }
        guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
            throw ToolFailure("Screenshot-driven control is disabled for a system authentication app.", .unsupported)
        }
        try requireUnlocked()
        try requireCurtainOff("mac_computer_use zoom")
        try ComputerUseScreen.validate(originalSurface, for: target, points: [], keyboard: false)
        let foregroundBefore = frontmostFromWorkspace()
        guard computerUseForegroundMatches(foregroundBefore, surface: originalSurface) else {
            throw ToolFailure("The foreground app changed since the screenshot; no zoom image or replacement token is safe.", .focusLost)
        }

        // Capture once at native resolution, without activation. Both the crop and the renewed
        // coordinate-frame image below are derived from this exact verified capture.
        let nativeFrame = try ComputerUseScreen.capture(app: target, windowID: originalSurface.windowID,
                                                        background: true, fullResolution: true,
                                                        allowActivation: false)
        guard computerUseZoomSurfacesMatch(originalSurface, nativeFrame.surface) else {
            throw ToolFailure("The zoom capture no longer matches the exact screenshot process, window, geometry, foreground, or display; no replacement token was issued.", .staleScreenshot)
        }
        try ComputerUseScreen.validate(nativeFrame.surface, for: target, points: [], keyboard: false)
        guard let nativeRegion = ComputerUseZoom.nativePixelRect(
            x: region.x, y: region.y, width: region.width, height: region.height,
            coordinateWidth: original.image.width, coordinateHeight: original.image.height,
            imageWidth: nativeFrame.image.width, imageHeight: nativeFrame.image.height),
              let crop = ComputerUseZoom.crop(nativeFrame.image, to: nativeRegion),
              let preparedImage = ComputerUseZoom.prepareAnthropicImage(
                crop, maximumWidth: original.image.width, maximumHeight: original.image.height) else {
            throw ToolFailure("The requested zoom crop could not be mapped and encoded within the bounded native-pixel and Anthropic image limits; no replacement token was issued.", .unsupported)
        }
        let coordinateFrame = try ComputerUseScreen.coordinateFrame(
            from: nativeFrame, width: original.image.width, height: original.image.height,
            fullResolution: originalSurface.fullResolution)
        guard computerUseZoomSurfacesMatch(originalSurface, coordinateFrame.surface) else {
            throw ToolFailure("The renewed screenshot token could not preserve the original coordinate-frame identity or mode.", .staleScreenshot)
        }
        try ComputerUseScreen.validate(coordinateFrame.surface, for: target, points: [], keyboard: false)
        let foregroundAfter = frontmostFromWorkspace()
        guard computerUseForegroundMatches(foregroundAfter, surface: originalSurface) else {
            throw ToolFailure("The foreground app changed during zoom; no replacement screenshot token was issued.", .focusLost)
        }

        let message = "Returned a read-only crop from the same exact background-window capture. The crop image dimensions are separate from the full-window screenshot token; future coordinates remain in the original full-window image-pixel space. No input or Accessibility action was performed."
        return try computerUseResponse(
            action: "zoom", appQuery: appQuery, app: target, frame: coordinateFrame,
            keyboardReady: session.keyboardReady, eventPosted: false,
            before: foregroundBefore, after: foregroundAfter, message: message,
            preEncodedJPEG: preparedImage.jpeg,
            imageDimensions: (preparedImage.image.width, preparedImage.image.height),
            validateBeforeScreenshotToken: {
                try self.requireUnlocked()
                try self.requireCurtainOff("mac_computer_use zoom token registration")
                try ComputerUseScreen.validate(nativeFrame.surface, for: target, points: [], keyboard: false)
                try ComputerUseScreen.validate(coordinateFrame.surface, for: target, points: [], keyboard: false)
                guard self.computerUseZoomSurfacesMatch(originalSurface, nativeFrame.surface),
                      self.computerUseForegroundMatches(self.frontmostFromWorkspace(), surface: originalSurface) else {
                    throw ToolFailure("The target window or foreground changed before the zoom token could be registered.", .staleScreenshot)
                }
            })
    }

    private func computerUseZoomSurfacesMatch(_ expected: ComputerUseScreen.Surface,
                                              _ observed: ComputerUseScreen.Surface) -> Bool {
        expected.pid == observed.pid
            && expected.processStart.tv_sec == observed.processStart.tv_sec
            && expected.processStart.tv_usec == observed.processStart.tv_usec
            && expected.windowID == observed.windowID
            && expected.frame == observed.frame
            && expected.presentationFrame == observed.presentationFrame
            && observed.background
            && expected.topology == observed.topology
            && expected.displayID == observed.displayID
            && expected.nativeScale == observed.nativeScale
            && expected.foregroundPID == observed.foregroundPID
            && expected.foregroundProcessStart.tv_sec == observed.foregroundProcessStart.tv_sec
            && expected.foregroundProcessStart.tv_usec == observed.foregroundProcessStart.tv_usec
    }

    private func computerUseAccessibilityObservation(app: NSRunningApplication, appQuery: String,
                                                     frame screenshot: ComputerUseScreen.Frame) -> ComputerUseAccessibilityObservation {
        do {
            try requireUnlocked()
            try requireCurtainOff("mac_computer_use Accessibility observation")
            try requireAccessibility()
        } catch {
            return computerUseUnavailableAXObservation(error, matchReason: "Accessibility permission or setup is unavailable.")
        }

        let selected: ScreenshotWindowTarget
        do {
            selected = try selectScreenshotWindow(app: app, appQuery: appQuery, windowRef: nil,
                                                  matchingWindowID: screenshot.surface.windowID)
        } catch {
            // A timeout is evidence that AX stopped answering. Do not send another AX query to a busy app.
            if (error as? ToolFailure)?.kind == .appUnresponsive {
                return computerUseUnavailableAXObservation(error,
                                                            matchReason: "AX window matching stopped because the app did not answer.")
            }
            do {
                let tree = try uiTree(["app": appQuery], appOverride: app)
                return computerUseAXTreeObservation(tree, paired: false,
                                                    matchReason: "No exact AX window match was proven for the captured window.",
                                                    reason: error.localizedDescription)
            } catch {
                return computerUseUnavailableAXObservation(error,
                                                            matchReason: "No exact AX window match was proven for the captured window.")
            }
        }

        guard let element = selected.element, let ref = selected.windowRef else {
            do {
                let tree = try uiTree(["app": appQuery], appOverride: app)
                return computerUseAXTreeObservation(tree, paired: false,
                                                    matchReason: "The target window has no corresponding AX window.",
                                                    reason: nil)
            } catch {
                return computerUseUnavailableAXObservation(error,
                                                            matchReason: "The target window has no corresponding AX window.")
            }
        }

        let imageIdentity = ComputerUseObservationIdentity(pid: screenshot.surface.pid,
                                                           processStart: screenshot.surface.processStart,
                                                           windowID: screenshot.surface.windowID,
                                                           frame: screenshot.surface.presentationFrame)
        let initialIdentity = ComputerUseObservationIdentity(pid: selected.pid,
                                                             processStart: selected.processStart,
                                                             windowID: selected.accessibilityWindowID ?? selected.windowID,
                                                             frame: selected.frame)
        let initialMatch = ComputerUseObservationAssociation.compare(imageIdentity, initialIdentity)
        do {
            let tree = try uiTree(["root": ref], appOverride: app)
            let liveStart = processStartTime(selected.pid)
            let liveNativeWindowID = SkyLightWindowCapture.nativeWindowID(for: element)
            let currentIdentity = ComputerUseObservationIdentity(
                pid: liveStart == nil ? 0 : selected.pid,
                processStart: liveStart ?? timeval(tv_sec: 0, tv_usec: 0),
                windowID: liveNativeWindowID ?? selected.windowID,
                frame: frame(of: element))
            let currentMatch = ComputerUseObservationAssociation.compare(imageIdentity, currentIdentity)
            let match = initialMatch == .paired ? currentMatch : initialMatch
            let paired = match == .paired
            let matchReason = paired ? nil : computerUsePairingReason(match)
            return computerUseAXTreeObservation(tree, paired: paired,
                                                windowID: selected.accessibilityWindowID ?? selected.windowID,
                                                matchReason: matchReason, reason: nil)
        } catch {
            return computerUseUnavailableAXObservation(error,
                                                        matchReason: initialMatch == .paired
                                                            ? nil : computerUsePairingReason(initialMatch))
        }
    }

    private func computerUseAXOnlyObservation(app: NSRunningApplication, appQuery: String,
                                              requestedWindowID: CGWindowID?) -> ComputerUseAccessibilityObservation? {
        do {
            try requireUnlocked()
            try requireCurtainOff("mac_computer_use Accessibility fallback")
            try requireAccessibility()

            if let requestedWindowID {
                // Keep the AX fallback scoped to the requested visual window. The generic app tree
                // starts from the focused/main AX window and may describe another window.
                let selected = try selectScreenshotWindow(app: app, appQuery: appQuery, windowRef: nil,
                                                          matchingWindowID: requestedWindowID)
                guard let element = selected.element, let ref = selected.windowRef,
                      selected.pid == app.processIdentifier,
                      ComputerUseObservationAssociation.matchesRequestedWindow(
                        requestedWindowID: requestedWindowID,
                        screenWindowID: selected.windowID,
                        accessibilityWindowID: selected.accessibilityWindowID,
                        framesMatch: screenshotFramesMatch(selected.screenWindow.frame, selected.frame)) else {
                    return nil
                }

                let tree = try uiTree(["root": ref], appOverride: app)
                guard let liveStart = processStartTime(selected.pid),
                      liveStart.tv_sec == selected.processStart.tv_sec,
                      liveStart.tv_usec == selected.processStart.tv_usec,
                      ComputerUseObservationAssociation.compare(
                        ComputerUseObservationIdentity(pid: selected.pid, processStart: selected.processStart,
                                                       windowID: selected.accessibilityWindowID ?? selected.windowID,
                                                       frame: selected.frame),
                        ComputerUseObservationIdentity(pid: selected.pid, processStart: liveStart,
                                                       windowID: SkyLightWindowCapture.nativeWindowID(for: element)
                                                            ?? selected.windowID,
                                                       frame: frame(of: element))) == .paired else {
                    return nil
                }
                return computerUseAXTreeObservation(
                    tree, paired: false, windowID: selected.windowID,
                    matchReason: "AX belongs to the requested window_id \(requestedWindowID); no screenshot was captured, so there is no pixel association.",
                    reason: nil)
            }

            let tree = try uiTree(["app": appQuery], appOverride: app)
            return computerUseAXTreeObservation(tree, paired: false,
                                                matchReason: "No screenshot was captured, so this AX tree has no pixel association.",
                                                reason: nil)
        } catch {
            return nil
        }
    }

    private func computerUseAXTreeObservation(_ tree: [String: Any], paired: Bool,
                                             windowID: CGWindowID? = nil,
                                             matchReason: String?, reason: String?) -> ComputerUseAccessibilityObservation {
        ComputerUseAccessibilityObservation(complete: tree["complete"] as? Bool,
                                            stoppedBy: tree["stopped_by"] as? String,
                                            pairedToImage: paired, windowID: windowID, matchReason: matchReason,
                                            reason: reason, tree: tree)
    }

    private func computerUseUnavailableAXObservation(_ error: Error,
                                                      matchReason: String?) -> ComputerUseAccessibilityObservation {
        let failure = error as? ToolFailure
        return ComputerUseAccessibilityObservation(complete: nil, stoppedBy: nil,
                                                    pairedToImage: false, matchReason: matchReason,
                                                    reason: error.localizedDescription, tree: nil,
                                                    code: failure?.kind.rawValue ?? FailureKind.outcomeUnknown.rawValue,
                                                    retry: failure?.kind.retry ?? FailureKind.outcomeUnknown.retry)
    }

    private func computerUsePairingReason(_ result: ComputerUseObservationAssociation.Result) -> String? {
        guard case .unpaired(let reason) = result else { return nil }
        switch reason {
        case .processChanged: return "The process ID or process start changed between the screenshot and AX read."
        case .windowChanged: return "The Accessibility window ID did not match the screenshot window ID."
        case .positionUnavailable: return "The Accessibility window position could not be read."
        case .positionChanged: return "The Accessibility window moved or resized between the screenshot and AX read."
        }
    }

    private func computerUseObservationSummary(imageAvailable: Bool,
                                               accessibility: ComputerUseAccessibilityObservation?,
                                               captureError: Error? = nil,
                                               screenshotBaselineValid: Bool = true) -> [String: Any] {
        ComputerUseObservationSummary.make(
            imageAvailable: imageAvailable,
            accessibilityAvailable: accessibility?.tree != nil,
            accessibilityPairedToImage: accessibility?.pairedToImage == true,
            accessibilityComplete: accessibility?.complete,
            accessibilityReason: accessibility?.reason,
            accessibilityMatchReason: accessibility?.matchReason,
            captureError: captureError,
            screenshotBaselineValid: screenshotBaselineValid)
    }

    private func computerUseAccessibilityOnlyResponse(appQuery: String, app: NSRunningApplication,
                                                       background: Bool, fullResolution: Bool,
                                                       accessibility: ComputerUseAccessibilityObservation,
                                                       captureError: Error,
                                                       before: NSRunningApplication?,
                                                       after: NSRunningApplication?,
                                                       occlusionKeepAlive: WindowOcclusionKeepAliveOutcome? = nil) -> [String: Any] {
        let observation = computerUseObservationSummary(imageAvailable: false,
                                                        accessibility: accessibility,
                                                        captureError: captureError)
        let failure = captureError as? ToolFailure
        let foreground = ForegroundObservation(before: before, after: after)
        let name = app.localizedName ?? appQuery
        var data: [String: Any] = [
            "action": "screenshot", "app": name, "bundle_id": app.bundleIdentifier ?? NSNull(),
            "pid": Int(app.processIdentifier), "window_id": NSNull(),
            "background": background, "mode": background ? "background_window" : "visible_desktop",
            "full_resolution": fullResolution, "capture_method": "unavailable",
            "coordinate_space": NSNull(), "window_frame": NSNull(), "presentation_frame": NSNull(),
            "width": NSNull(), "height": NSNull(), "image_width": NSNull(), "image_height": NSNull(),
            "screenshot_id": NSNull(),
            "keyboard_ready": false, "event_posted": false, "delivered": false, "verified": false,
            "code": failure?.kind.rawValue ?? FailureKind.outcomeUnknown.rawValue,
            "retry": failure?.kind.retry ?? FailureKind.outcomeUnknown.retry,
            "reason": captureError.localizedDescription,
            "evidence": observation["evidence"] ?? ["accessibility_tree"],
            "next_step": observation["next_step"] ?? "Use the AX tree and resolve the screenshot capture reason.",
            "observation": observation, "accessibility": accessibility.json,
            "capture_reason": captureError.localizedDescription,
            "message": "Screen pixels were unavailable: \(captureError.localizedDescription) AX data is returned without a screenshot_id; no visual input token was issued."
        ].merging(foreground.fields) { $1 }
        if let captureDetails = ComputerUseCaptureRecovery.details(from: captureError) {
            data["capture_details"] = captureDetails
        }
        if let occlusionKeepAlive { data["occlusion_keep_alive"] = occlusionKeepAlive.json }
        return toolResult(data)
    }

    private func computerUseResponse(action: String, appQuery: String, app: NSRunningApplication,
                                     frame: ComputerUseScreen.Frame, keyboardReady: Bool,
                                     eventPosted: Bool, before: NSRunningApplication?, after: NSRunningApplication?,
                                     message: String,
                                     accessibility: ComputerUseAccessibilityObservation? = nil,
                                     captureError: Error? = nil,
                                     occlusionKeepAlive: WindowOcclusionKeepAliveOutcome? = nil,
                                     preEncodedJPEG: Data? = nil,
                                     imageDimensions: (width: Int, height: Int)? = nil,
                                     additionalFields: [String: Any] = [:],
                                     validateBeforeScreenshotToken: (() throws -> Void)? = nil,
                                     issueScreenshotID: Bool = true,
                                     preparedScreenshotID: String? = nil,
                                     registerScreenshotSession: Bool = true) throws -> [String: Any] {
        let jpeg: Data
        if let preEncodedJPEG {
            jpeg = preEncodedJPEG
        } else {
            guard let encoded = NSBitmapImageRep(cgImage: frame.image).representation(using: .jpeg,
                                                                                       properties: [.compressionFactor: 0.9]) else {
                throw ToolFailure("The screenshot pixels could not be encoded as JPEG.", .internalError)
            }
            jpeg = encoded
        }
        let estimatedImageBytes = computerUseEstimatedImageBytes(frame)
        let canRetainSession = estimatedImageBytes.map {
            $0 <= ComputerUseSessionRegistryLimits.maximumEstimatedBytes
        } ?? false
        let surface = frame.surface
        let targetIdentity = processIdentityForScheduling(app)
        let surfaceStart = surface.processStart
        let targetIdentityMatchesSurface = targetIdentity.map {
            $0.pid == Int32(surface.pid)
                && $0.processStartSeconds == Int64(surfaceStart.tv_sec)
                && $0.processStartMicroseconds == surfaceStart.tv_usec
        } == true
        let generationStamp: TargetProcessObservationStamp? = targetIdentityMatchesSurface
            ? try captureGenerationStamp(for: targetIdentity,
                                         includeAllRunningApps: !surface.background)
            : nil
        let screenshotID = issueScreenshotID && canRetainSession
            && generationStamp != nil
            ? (preparedScreenshotID ?? UUID().uuidString.lowercased()) : nil
        let name = app.localizedName ?? appQuery
        let foreground = ForegroundObservation(before: before, after: after)
        let observation = (accessibility != nil || captureError != nil)
            ? computerUseObservationSummary(imageAvailable: true, accessibility: accessibility,
                                            captureError: captureError,
                                            screenshotBaselineValid: screenshotID != nil)
            : nil
        let responseFailure = ComputerUseObservationResponseFailure.resolve(
            eventPosted: eventPosted, captureError: captureError,
            accessibilityCode: accessibility?.code, accessibilityRetry: accessibility?.retry)
        let responseCode: Any = responseFailure.code.map { $0 as Any } ?? NSNull()
        let responseRetry: Any = responseFailure.retry.map { $0 as Any } ?? NSNull()
        let responseReason: Any = eventPosted ? "Input events were posted, but their effect was not read back."
            : (captureError?.localizedDescription as Any? ?? accessibility?.reason as Any? ?? NSNull())
        let responseEvidence: Any = screenshotID == nil
            ? (observation?["evidence"] ?? [])
            : (eventPosted ? ["input_events_posted", "post_action_window_pixels"]
                : (observation?["evidence"] ?? ["validated_window_pixels"]))
        let responseNextStep: Any = screenshotID == nil
            ? (observation?["next_step"]
                ?? (canRetainSession
                    ? "Discard the returned pixels and all AX refs from this observation. Request a fresh screenshot and AX observation before any visual or AX action; no screenshot_id was issued."
                    : "The captured image exceeds the bounded screenshot-session memory budget, so no screenshot_id was issued. Use a smaller capture if visual input is needed."))
            : (eventPosted ? "Inspect the returned screenshot or AX state before any retry or further effect."
                : (observation?["next_step"] ?? "Inspect the returned screenshot before choosing an action."))
        var responseMessage = message
        if let observation, let status = observation["status"] as? String {
            responseMessage += " Combined observation status: \(status)."
        }
        if !issueScreenshotID {
            responseMessage += " No screenshot_id was issued because the screenshot baseline was no longer current."
        } else if !canRetainSession {
            responseMessage += " No screenshot_id was issued because the captured image exceeds the bounded session memory budget."
        }
        var info: [String: Any] = [
            "action": action,
            "app": name,
            "bundle_id": app.bundleIdentifier ?? NSNull(),
            "pid": Int(surface.pid),
            "window_id": Int(surface.windowID),
            "background": surface.background,
            "mode": surface.background ? "background_window" : "visible_desktop",
            "full_resolution": surface.fullResolution,
            "capture_method": surface.captureMethod,
            "coordinate_space": "image_pixels_top_left",
            "window_frame": ["x": Double(surface.frame.minX), "y": Double(surface.frame.minY),
                             "width": Double(surface.frame.width), "height": Double(surface.frame.height)],
            "presentation_frame": ["x": Double(surface.presentationFrame.minX),
                                   "y": Double(surface.presentationFrame.minY),
                                   "width": Double(surface.presentationFrame.width),
                                   "height": Double(surface.presentationFrame.height)],
            "width": frame.image.width,
            "height": frame.image.height,
            "image_width": imageDimensions?.width ?? frame.image.width,
            "image_height": imageDimensions?.height ?? frame.image.height,
            "screenshot_id": screenshotID as Any? ?? NSNull(),
            "keyboard_ready": keyboardReady,
            "event_posted": eventPosted,
            "delivered": eventPosted ? "unknown" : false,
            "verified": false,
            "message": responseMessage,
            "code": responseCode,
            "retry": responseRetry,
            "reason": responseReason,
            "evidence": responseEvidence,
            "next_step": responseNextStep
        ].merging(additionalFields) { $1 }.merging(foreground.fields) { $1 }
        if let observation { info["observation"] = observation }
        if let accessibility {
            var accessibilityJSON = accessibility.json
            if !issueScreenshotID {
                // The optional AX read returned refs, but the screenshot baseline changed before the
                // observation could be registered. Keep the stale diagnosis, not refs callers could use.
                accessibilityJSON["status"] = "stale"
                accessibilityJSON["complete"] = NSNull()
                accessibilityJSON["paired_to_image"] = false
                accessibilityJSON["match_reason"] = captureError?.localizedDescription
                    ?? "The screenshot baseline changed during the AX read; discard these refs."
                accessibilityJSON["reason"] = captureError?.localizedDescription ?? NSNull()
                accessibilityJSON["code"] = responseFailure.code.map { $0 as Any } ?? NSNull()
                accessibilityJSON["retry"] = responseFailure.retry.map { $0 as Any } ?? NSNull()
                accessibilityJSON["tree"] = NSNull()
            }
            info["accessibility"] = accessibilityJSON
        }
        if let captureError { info["capture_reason"] = captureError.localizedDescription }
        if let occlusionKeepAlive { info["occlusion_keep_alive"] = occlusionKeepAlive.json }
        let response = toolResult(info, images: [["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"]])
        try validateBeforeScreenshotToken?()
        if registerScreenshotSession {
            let surface = frame.surface
            _ = computerUseSessions.removeAll { existing in
                let existingSurface = existing.frame.surface
                return existingSurface.pid == surface.pid
                    && existingSurface.processStart.tv_sec == surface.processStart.tv_sec
                    && existingSurface.processStart.tv_usec == surface.processStart.tv_usec
                    && existingSurface.windowID == surface.windowID
            }
            if let screenshotID, let estimatedImageBytes,
               let targetIdentity, let generationStamp {
                let registered = computerUseSessions.register(
                    ComputerUseSession(screenshotID: screenshotID, appQuery: appQuery,
                                       frame: frame, keyboardReady: keyboardReady,
                                       targetIdentity: targetIdentity,
                                       generationStamp: generationStamp),
                    screenshotID: screenshotID, estimatedBytes: estimatedImageBytes,
                    now: ProcessInfo.processInfo.systemUptime,
                    generationStamp: generationStamp)
                assert(registered, "a validated screenshot session must fit its preflighted registry budget")
            }
        }
        return response
    }

    private func computerUseEstimatedImageBytes(_ frame: ComputerUseScreen.Frame) -> Int? {
        guard frame.image.bytesPerRow > 0, frame.image.height > 0,
              frame.image.bytesPerRow <= Int.max / frame.image.height else { return nil }
        return frame.image.bytesPerRow * frame.image.height
    }

    private func computerUseInvalidateSessionsForInput(surface: ComputerUseScreen.Surface) {
        guard surface.background else {
            computerUseSessions.removeAll()
            return
        }
        _ = computerUseSessions.removeAll { existing in
            let existingSurface = existing.frame.surface
            return existingSurface.pid == surface.pid
                && existingSurface.processStart.tv_sec == surface.processStart.tv_sec
                && existingSurface.processStart.tv_usec == surface.processStart.tv_usec
        }
    }

    private struct ComputerUsePoint {
        let image: CGPoint
        let window: CGPoint
        let global: CGPoint
    }

    private struct ComputerUseSkyClickPlan {
        let point: ComputerUsePoint
        let clickCount: Int
    }

    private struct ComputerUseResolvedKey {
        let name: String
        let code: CGKeyCode
    }

    private struct ComputerUseEventGroup {
        let events: [CGEvent]
        let points: [CGPoint]
        let keyboard: Bool
        let beginsHeldInput: Bool
        let endsHeldInput: Bool
        let releaseHeldInputIfAborted: [CGEvent]?
        let holdMilliseconds: Int?

        init(events: [CGEvent], points: [CGPoint], keyboard: Bool,
             beginsHeldInput: Bool, endsHeldInput: Bool,
             releaseHeldInputIfAborted: [CGEvent]?, holdMilliseconds: Int? = nil) {
            self.events = events
            self.points = points
            self.keyboard = keyboard
            self.beginsHeldInput = beginsHeldInput
            self.endsHeldInput = endsHeldInput
            self.releaseHeldInputIfAborted = releaseHeldInputIfAborted
            self.holdMilliseconds = holdMilliseconds
        }
    }

    private func computerUsePoint(_ args: [String: Any], xKey: String = "x", yKey: String = "y",
                                  frame: ComputerUseScreen.Frame) throws -> ComputerUsePoint {
        let x = try markupNumber(args[xKey], name: xKey)
        let y = try markupNumber(args[yKey], name: yKey)
        guard x >= 0, y >= 0, x < Double(frame.image.width), y < Double(frame.image.height) else {
            throw ToolFailure("\(xKey)/\(yKey) must be inside the exact returned screenshot (\(frame.image.width) x \(frame.image.height) pixels). No input was sent.")
        }
        let unitX = CGFloat(x / Double(frame.image.width))
        let unitY = CGFloat(y / Double(frame.image.height))
        let local = CGPoint(x: unitX * frame.surface.frame.width,
                            y: unitY * frame.surface.frame.height)
        let global = CGPoint(x: frame.surface.presentationFrame.minX + unitX * frame.surface.presentationFrame.width,
                             y: frame.surface.presentationFrame.minY + unitY * frame.surface.presentationFrame.height)
        guard [local.x, local.y, global.x, global.y].allSatisfy(\.isFinite),
              local.x >= 0, local.y >= 0,
              local.x < frame.surface.frame.width, local.y < frame.surface.frame.height else {
            throw ToolFailure("The screenshot point did not map to finite coordinates inside the captured window; no input was sent.", .invalidArgs)
        }
        return ComputerUsePoint(image: CGPoint(x: x, y: y), window: local, global: global)
    }

    private func computerUseNSEventType(_ type: CGEventType) throws -> NSEvent.EventType {
        switch type {
        case .leftMouseDown: return .leftMouseDown
        case .leftMouseUp: return .leftMouseUp
        case .rightMouseDown: return .rightMouseDown
        case .rightMouseUp: return .rightMouseUp
        case .otherMouseDown: return .otherMouseDown
        case .otherMouseUp: return .otherMouseUp
        case .mouseMoved: return .mouseMoved
        case .leftMouseDragged: return .leftMouseDragged
        case .rightMouseDragged: return .rightMouseDragged
        default: throw ToolFailure("This mouse event type cannot be routed through an exact window-numbered AppKit event.", .unsupported)
        }
    }

    private func computerUseWindowedMouseEvent(_ type: CGEventType, point: ComputerUsePoint,
                                               surface: ComputerUseScreen.Surface,
                                               clickCount: Int64, eventNumber: Int64,
                                               modifierFlags: CGEventFlags = []) throws -> CGEvent {
        let windowNumber = Int(surface.windowID)
        let lowerLeftLocation = CGPoint(x: point.window.x, y: surface.frame.height - point.window.y)
        guard lowerLeftLocation.x.isFinite, lowerLeftLocation.y.isFinite,
              lowerLeftLocation.x >= 0, lowerLeftLocation.y >= 0,
              let source = CGEventSource(stateID: .combinedSessionState),
              let appKitEvent = NSEvent.mouseEvent(with: try computerUseNSEventType(type),
                                                   location: lowerLeftLocation, modifierFlags: appKitModifiers(modifierFlags),
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: windowNumber, context: nil,
                                                   eventNumber: Int(eventNumber), clickCount: Int(clickCount),
                                                   pressure: type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp ? 0 : 1),
              appKitEvent.windowNumber == windowNumber,
              let event = appKitEvent.cgEvent else {
            throw ToolFailure("Could not create a mouse event bound to the exact captured window; no input was sent.", .unsupported)
        }
        event.setSource(source)
        event.flags = modifierFlags
        event.location = point.global
        event.setIntegerValueField(.mouseEventClickState, value: clickCount)
        event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        if type == .otherMouseDown || type == .otherMouseUp {
            event.setIntegerValueField(.mouseEventButtonNumber,
                                       value: Int64(CGMouseButton.center.rawValue))
        }
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(surface.windowID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(surface.windowID))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(surface.pid))
        // Keep this last: changing the public screen location clears AppKit's window-local point.
        guard QuartzWindowLocation.set(event, topLeftPoint: point.window),
              let roundTrip = NSEvent(cgEvent: event), roundTrip.windowNumber == windowNumber else {
            throw ToolFailure("This macOS version could not preserve the exact window number and local coordinate in a background mouse event; no input was posted.", .unsupported)
        }
        return event
    }

    private func computerUseMouseEvent(_ type: CGEventType, point: ComputerUsePoint,
                                       surface: ComputerUseScreen.Surface, button: CGMouseButton,
                                       clickCount: Int64 = 1, eventNumber: Int64,
                                       modifierFlags: CGEventFlags = []) throws -> CGEvent {
        if surface.background {
            return try computerUseWindowedMouseEvent(type, point: point, surface: surface,
                                                     clickCount: clickCount, eventNumber: eventNumber,
                                                     modifierFlags: modifierFlags)
        }
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point.global, mouseButton: button) else {
            throw ToolFailure("Could not create a mouse event for the captured window; no input was sent.", .internalError)
        }
        event.setSource(source)
        event.flags = modifierFlags
        event.location = point.global
        event.setIntegerValueField(.mouseEventClickState, value: clickCount)
        event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        return event
    }

    private func computerUseScrollEvent(vertical: Int, horizontal: Int, point: ComputerUsePoint,
                                        surface: ComputerUseScreen.Surface,
                                        modifiers: [String]) throws -> CGEvent {
        guard let plan = ComputerUseMouseModifiers.scrollEventPlan(background: surface.background,
                                                                    modifiers: modifiers) else {
            throw ToolFailure("scroll modifiers must be a unique list from cmd, shift, alt, ctrl; no scroll event was sent.")
        }
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let canonical = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                  wheel1: Int32(vertical), wheel2: Int32(horizontal), wheel3: 0) else {
            throw ToolFailure("Could not create a scroll event; no input was sent.", .internalError)
        }
        if plan.route == .backgroundWindow {
            let event = try computerUseWindowedMouseEvent(.mouseMoved, point: point, surface: surface,
                                                          clickCount: 1,
                                                          eventNumber: Int64(mouseEventNumberCounter.next()))
            event.type = .scrollWheel
            let scrollFields: [CGEventField] = [
                .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventDeltaAxis3,
                .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
                .scrollWheelEventFixedPtDeltaAxis3,
                .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                .scrollWheelEventPointDeltaAxis3, .scrollWheelEventScrollPhase,
                .scrollWheelEventScrollCount, .scrollWheelEventMomentumPhase,
                .scrollWheelEventIsContinuous, .scrollWheelEventMomentumOptionPhase,
                .scrollWheelEventAcceleratedDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis2,
                .scrollWheelEventRawDeltaAxis1, .scrollWheelEventRawDeltaAxis2
            ]
            for field in scrollFields {
                event.setIntegerValueField(field, value: canonical.getIntegerValueField(field))
            }
            event.setSource(source)
            event.flags = plan.modifierFlags
            event.location = point.global
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(surface.pid))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(surface.windowID))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(surface.windowID))
            guard QuartzWindowLocation.set(event, topLeftPoint: point.window),
                  let roundTrip = NSEvent(cgEvent: event), roundTrip.type == .scrollWheel,
                  roundTrip.windowNumber == Int(surface.windowID) else {
                throw ToolFailure("This macOS version could not preserve the exact window number and local coordinate in a background scroll event; no scroll event was posted.", .unsupported)
            }
            return event
        }
        let event = canonical
        event.flags = plan.modifierFlags
        event.location = point.global
        return event
    }

    private func computerUseKeyEvent(surface: ComputerUseScreen.Surface, keyDown: Bool,
                                     characters: String, charactersIgnoringModifiers: String,
                                     unicodePayload: String? = nil, keyCode: CGKeyCode,
                                     flags: CGEventFlags) throws -> CGEvent {
        let windowNumber = Int(surface.windowID)
        guard let source = NSEvent.keyEvent(with: keyDown ? .keyDown : .keyUp, location: .zero,
                                            modifierFlags: appKitModifiers(flags),
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: windowNumber, context: nil,
                                            characters: characters,
                                            charactersIgnoringModifiers: charactersIgnoringModifiers,
                                            isARepeat: false, keyCode: keyCode),
              source.windowNumber == windowNumber,
              let event = source.cgEvent else {
            throw ToolFailure("Could not create a key event for the exact captured window; no keyboard input was sent.", .internalError)
        }
        event.flags = flags
        if let unicodePayload {
            var units = Array(unicodePayload.utf16)
            guard !units.isEmpty else { throw ToolFailure("The Unicode key chunk is empty; no input was sent.") }
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        }
        return event
    }

    private func computerUseTextEventGroups(_ value: String, surface: ComputerUseScreen.Surface) throws -> [ComputerUseEventGroup] {
        var chunks: [String] = []
        var chunk = ""
        for character in value {
            let piece = String(character)
            let units = piece.utf16.count
            guard units <= backgroundUnitsPerEvent else {
                throw ToolFailure("The text contains a character sequence too long for one Unicode key event; split the text before typing.")
            }
            if chunk.utf16.count + units > backgroundUnitsPerEvent, !chunk.isEmpty {
                chunks.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        var groups: [ComputerUseEventGroup] = []
        for piece in chunks {
            let pair = [
                try computerUseKeyEvent(surface: surface, keyDown: true,
                                        characters: piece, charactersIgnoringModifiers: piece,
                                        unicodePayload: piece, keyCode: 0, flags: []),
                try computerUseKeyEvent(surface: surface, keyDown: false,
                                        characters: piece, charactersIgnoringModifiers: piece,
                                        unicodePayload: piece, keyCode: 0, flags: [])
            ]
            groups.append(ComputerUseEventGroup(events: pair, points: [], keyboard: true,
                                                beginsHeldInput: false, endsHeldInput: false,
                                                releaseHeldInputIfAborted: nil))
        }
        return groups
    }

    private func computerUseResolveMultiKeys(_ raw: Any) throws -> [ComputerUseResolvedKey] {
        guard let names = raw as? [String], (2...4).contains(names.count) else {
            throw ToolFailure("keys must contain 2–4 ordinary key names.")
        }
        let modifierCodes: Set<CGKeyCode> = [55, 56, 58, 59]
        var normalizedNames = Set<String>()
        var keyCodes = Set<CGKeyCode>()
        var resolved: [ComputerUseResolvedKey] = []
        for rawName in names {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else { throw ToolFailure("keys cannot contain an empty key name.") }
            guard !keyModifiers.contains(name) else {
                throw ToolFailure("keys accepts ordinary keys only; put modifiers in modifiers.")
            }
            guard normalizedNames.insert(name).inserted else {
                throw ToolFailure("keys cannot contain duplicate normalized key names.")
            }
            let code: CGKeyCode
            if let named = namedKeyCodes[name] {
                code = named
            } else if name.count == 1, let typed = (layoutKeyCodes() ?? usKeyCodes)[name] {
                code = typed
            } else if name.count == 1 {
                throw ToolFailure("No key on the current keyboard layout types \(name) without modifiers.")
            } else {
                throw ToolFailure("Unsupported key in keys: \(name). Use one character or a named key.")
            }
            guard !modifierCodes.contains(code) else {
                throw ToolFailure("keys accepts ordinary keys only; modifier keys are unsupported.")
            }
            guard keyCodes.insert(code).inserted else {
                throw ToolFailure("keys cannot contain aliases for the same physical key.")
            }
            resolved.append(ComputerUseResolvedKey(name: name, code: code))
        }
        return resolved
    }

    private func computerUseMultiKeyChordEvents(_ keys: [ComputerUseResolvedKey], modifiers: [String],
                                                holdMilliseconds: Int,
                                                surface: ComputerUseScreen.Surface) throws
        -> ([ComputerUseEventGroup], String) {
        let modifierFlagValues: [String: UInt64] = [
            "cmd": CGEventFlags.maskCommand.rawValue,
            "shift": CGEventFlags.maskShift.rawValue,
            "alt": CGEventFlags.maskAlternate.rawValue,
            "ctrl": CGEventFlags.maskControl.rawValue
        ]
        let plan = try ComputerUseInputHold.multiKeyChordEventPlan(
            keyCodes: keys.map { UInt16($0.code) }, modifiers: modifiers,
            modifierFlagValues: modifierFlagValues, milliseconds: holdMilliseconds)
        var charactersByCode: [CGKeyCode: (String, String)] = [:]
        let chordFlags = modifiers.reduce(CGEventFlags()) { flags, name in
            var next = flags
            switch name {
            case "cmd": next.insert(.maskCommand)
            case "shift": next.insert(.maskShift)
            case "alt": next.insert(.maskAlternate)
            case "ctrl": next.insert(.maskControl)
            default: break
            }
            return next
        }
        for key in keys {
            guard let characters = visualKeyCharacters(key.name, code: key.code, flags: chordFlags) else {
                throw ToolFailure("Could not translate \(key.name) for the current keyboard layout; no key was sent.", .unsupported)
            }
            charactersByCode[key.code] = (characters.characters, characters.charactersIgnoringModifiers)
        }
        let makeEvent: (ComputerUsePlannedKeyEvent) throws -> CGEvent = { item in
            let characters = item.isModifier ? ("", "") : (charactersByCode[CGKeyCode(item.keyCode)] ?? ("", ""))
            guard item.isModifier || charactersByCode[CGKeyCode(item.keyCode)] != nil else {
                throw ToolFailure("Could not map a planned key event; no key was sent.", .internalError)
            }
            return try self.computerUseKeyEvent(surface: surface, keyDown: item.isKeyDown,
                                                characters: characters.0,
                                                charactersIgnoringModifiers: characters.1,
                                                keyCode: item.keyCode,
                                                flags: CGEventFlags(rawValue: item.modifierFlags))
        }
        let groups = try plan.map { group in
            ComputerUseEventGroup(events: try group.events.map(makeEvent), points: [], keyboard: true,
                                  beginsHeldInput: group.beginsHeldInput,
                                  endsHeldInput: group.endsHeldInput,
                                  releaseHeldInputIfAborted: try group.releaseHeldInputIfAborted?.map(makeEvent),
                                  holdMilliseconds: group.holdMilliseconds)
        }
        let orderedModifiers = ["cmd", "shift", "alt", "ctrl"].filter(modifiers.contains)
        let chord = orderedModifiers + keys.map { $0.name }
        return (groups, "\(chord.joined(separator: "+")) held for \(holdMilliseconds) ms")
    }

    private func computerUseKeyEvents(_ keyName: String, modifiers: [String], holdMilliseconds: Int,
                                      repeatCount: Int,
                                      surface: ComputerUseScreen.Surface) throws -> ([ComputerUseEventGroup], String) {
        guard repeatCount == 1 || holdMilliseconds == 0 else {
            throw ToolFailure("repeat above 1 cannot be combined with hold_ms; no input was sent.")
        }
        let code: CGKeyCode
        if let named = namedKeyCodes[keyName] {
            code = named
        } else if keyName.count == 1, let typed = (layoutKeyCodes() ?? usKeyCodes)[keyName] {
            code = typed
        } else if keyName.count == 1 {
            throw ToolFailure("No key on the current keyboard layout types \(keyName) without modifiers. Use mac_computer_use action=type for text.")
        } else {
            throw ToolFailure("Unsupported key. Use one character or a named key such as enter, return, escape, arrows, or F1-F20.")
        }
        var flags: CGEventFlags = []
        if modifiers.contains("cmd") { flags.insert(.maskCommand) }
        if modifiers.contains("shift") { flags.insert(.maskShift) }
        if modifiers.contains("alt") { flags.insert(.maskAlternate) }
        if modifiers.contains("ctrl") { flags.insert(.maskControl) }
        guard let characters = visualKeyCharacters(keyName, code: code, flags: flags) else {
            throw ToolFailure("Could not translate \(keyName) for the current keyboard layout; no key was sent.", .unsupported)
        }
        if holdMilliseconds > 0, !modifiers.isEmpty {
            let modifierFlagValues: [String: UInt64] = [
                "cmd": CGEventFlags.maskCommand.rawValue,
                "shift": CGEventFlags.maskShift.rawValue,
                "alt": CGEventFlags.maskAlternate.rawValue,
                "ctrl": CGEventFlags.maskControl.rawValue
            ]
            let plan = try ComputerUseInputHold.keyChordEventPlan(keyCode: code,
                                                                  modifiers: modifiers,
                                                                  modifierFlagValues: modifierFlagValues,
                                                                  milliseconds: holdMilliseconds)
            let makeEvent: (ComputerUsePlannedKeyEvent) throws -> CGEvent = { item in
                try self.computerUseKeyEvent(surface: surface, keyDown: item.isKeyDown,
                                             characters: item.isModifier ? "" : characters.characters,
                                             charactersIgnoringModifiers: item.isModifier ? "" : characters.charactersIgnoringModifiers,
                                             keyCode: item.keyCode,
                                             flags: CGEventFlags(rawValue: item.modifierFlags))
            }
            let groups = try plan.map { group in
                ComputerUseEventGroup(events: try group.events.map(makeEvent), points: [], keyboard: true,
                                      beginsHeldInput: group.beginsHeldInput,
                                      endsHeldInput: group.endsHeldInput,
                                      releaseHeldInputIfAborted: try group.releaseHeldInputIfAborted?.map(makeEvent),
                                      holdMilliseconds: group.holdMilliseconds)
            }
            let description = (modifiers + [keyName]).joined(separator: "+")
            return (groups, "\(description) held for \(holdMilliseconds) ms")
        }
        let eventPlan: [ComputerUseInputHoldEventGroupPlan<CGEvent>]
        if repeatCount > 1 {
            eventPlan = try ComputerUseInputHold.repeatedKeyEventPlan(repeatCount: repeatCount) {
                let keyDown = try self.computerUseKeyEvent(surface: surface, keyDown: true,
                                                           characters: characters.characters,
                                                           charactersIgnoringModifiers: characters.charactersIgnoringModifiers,
                                                           keyCode: code, flags: flags)
                let keyUp = try self.computerUseKeyEvent(surface: surface, keyDown: false,
                                                         characters: characters.characters,
                                                         charactersIgnoringModifiers: characters.charactersIgnoringModifiers,
                                                         keyCode: code, flags: flags)
                return (keyDown, keyUp)
            }
        } else {
            let keyDown = try computerUseKeyEvent(surface: surface, keyDown: true,
                                                  characters: characters.characters,
                                                  charactersIgnoringModifiers: characters.charactersIgnoringModifiers,
                                                  keyCode: code, flags: flags)
            let keyUp = try computerUseKeyEvent(surface: surface, keyDown: false,
                                                characters: characters.characters,
                                                charactersIgnoringModifiers: characters.charactersIgnoringModifiers,
                                                keyCode: code, flags: flags)
            eventPlan = try ComputerUseInputHold.eventPlan(milliseconds: holdMilliseconds,
                                                           downEvent: keyDown, upEvent: keyUp)
        }
        let groups = eventPlan.map { plan in
            ComputerUseEventGroup(events: plan.events, points: [], keyboard: true,
                                  beginsHeldInput: plan.beginsHeldInput,
                                  endsHeldInput: plan.endsHeldInput,
                                  releaseHeldInputIfAborted: plan.releaseHeldInputIfAborted,
                                  holdMilliseconds: plan.holdMilliseconds)
        }
        let description = (modifiers + [keyName]).joined(separator: "+")
        let holdDetail = holdMilliseconds > 0 ? " held for \(holdMilliseconds) ms" : ""
        return (groups, "\(description)\(holdDetail)")
    }

    private func requireComputerUseInputPolicyAfterEntry(
        entryPolicyState: AppAccessPolicyStoreState,
        action: String,
        background: Bool,
        requiredPolicyOperations: [AppAccessPolicyOperation],
        target: NSRunningApplication,
        session: ComputerUseSession,
        screenTargetValidated: Bool
    ) throws {
        let surface = session.frame.surface
        let expectedTargetIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(surface.pid),
            processStartSeconds: Int64(surface.processStart.tv_sec),
            processStartMicroseconds: Int32(surface.processStart.tv_usec),
            bundleIdentifier: target.bundleIdentifier)
        let currentTargetIdentity = appAccessPolicyIdentity(target)?.identity
        guard AppAccessPolicyEnforcement.allowsComputerUseInputAfterEntry(
            entryState: entryPolicyState,
            currentState: AppAccessPolicyStore.load(),
            action: action,
            background: background,
            requiredOperations: requiredPolicyOperations,
            expectedTargetIdentity: expectedTargetIdentity,
            currentTargetIdentity: currentTargetIdentity,
            screenTargetValidated: screenTargetValidated) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
    }

    private func computerUseValidate(_ group: ComputerUseEventGroup, target: NSRunningApplication,
                                     session: ComputerUseSession,
                                     action: String,
                                     entryPolicyState: AppAccessPolicyStoreState,
                                     requiredPolicyOperations: [AppAccessPolicyOperation]) throws {
        let surface = session.frame.surface
        try cancellation.check()
        try requireAccessibility()
        try requireUnlocked()
        try requireCurtainOff("mac_computer_use input")
        try SkyLightInputSPI.shared.requirePostEventAccess()
        if group.keyboard {
            guard !IsSecureEventInputEnabled() else {
                throw ToolFailure("Secure Event Input became active; the requested keyboard action was stopped.", .unsupported)
            }
            guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
                throw ToolFailure("Keyboard input is disabled for a system authentication app.", .unsupported)
            }
        }
        try ComputerUseScreen.validate(surface, for: target, points: group.points, keyboard: group.keyboard)
        guard let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
              foreground.processIdentifier == surface.foregroundPID,
              let start = processStartTime(foreground.processIdentifier),
              start.tv_sec == surface.foregroundProcessStart.tv_sec,
              start.tv_usec == surface.foregroundProcessStart.tv_usec else {
            throw ToolFailure("The foreground app or process start changed since the screenshot; no further events were sent.", .focusLost)
        }
        // Re-read the managed grant at each safe event-group boundary. A held down/up pair
        // remains indivisible; a failed safety check during its hold uses best-effort release.
        try requireComputerUseInputPolicyAfterEntry(
            entryPolicyState: entryPolicyState, action: action, background: surface.background,
            requiredPolicyOperations: requiredPolicyOperations, target: target, session: session,
            screenTargetValidated: true)
    }

    private func computerUseValidateSkyLightClick(_ group: ComputerUseEventGroup,
                                                   target: NSRunningApplication,
                                                   session: ComputerUseSession,
                                                   action: String,
                                                   entryPolicyState: AppAccessPolicyStoreState,
                                                   requiredPolicyOperations: [AppAccessPolicyOperation]) throws {
        guard session.frame.surface.background else {
            throw ToolFailure("method=sky_click requires the captured background window; no mouse event was sent.")
        }
        guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
            throw ToolFailure("method=sky_click is disabled for a system authentication process; no mouse event was sent.", .unsupported)
        }
        guard !IsSecureEventInputEnabled() else {
            throw ToolFailure("Secure Event Input is active, so method=sky_click is refused; no mouse event was sent.", .unsupported)
        }
        guard SkyLightInputSPI.shared.mouseCapability.isAvailable else {
            throw ToolFailure("method=sky_click is unavailable: \(SkyLightInputSPI.shared.mouseCapability.unavailableReason); no mouse event was sent.", .unsupported)
        }
        try computerUseValidate(group, target: target, session: session, action: action,
                                entryPolicyState: entryPolicyState,
                                requiredPolicyOperations: requiredPolicyOperations)
    }

    private func computerUsePostSkyLightClick(_ plan: ComputerUseSkyClickPlan,
                                               action: String, actionDetail: String,
                                               target: NSRunningApplication,
                                               session: ComputerUseSession,
                                               entryPolicyState: AppAccessPolicyStoreState,
                                               requiredPolicyOperations: [AppAccessPolicyOperation]) throws -> Int {
        let surface = session.frame.surface
        let group = ComputerUseEventGroup(events: [], points: [plan.point.global], keyboard: false,
                                          beginsHeldInput: false, endsHeldInput: false,
                                          releaseHeldInputIfAborted: nil)
        let spi = SkyLightInputSPI.shared
        guard spi.keyboardCapability.isAvailable else {
            throw ToolFailure("method=sky_click cannot establish target-only window focus: \(spi.keyboardCapability.unavailableReason); no mouse event was sent.", .unsupported)
        }

        // The private route uses only the screenshot-bound image, process, and native window identity.
        // It deliberately does not resolve an AX element at the click point.
        try computerUseValidateSkyLightClick(group, target: target, session: session,
                                             action: action, entryPolicyState: entryPolicyState,
                                             requiredPolicyOperations: requiredPolicyOperations)
        let clickGroupID = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000) % 1_000_000_000
        var pairs: [(down: CGEvent, up: CGEvent)] = []
        for state in 1...plan.clickCount {
            let down = try spi.makeMouseEvent(type: .leftMouseDown, pid: target.processIdentifier,
                                              windowID: surface.windowID,
                                              screenPoint: plan.point.global,
                                              windowPoint: plan.point.window,
                                              clickState: Int64(state), clickGroupID: clickGroupID)
            let up = try spi.makeMouseEvent(type: .leftMouseUp, pid: target.processIdentifier,
                                            windowID: surface.windowID,
                                            screenPoint: plan.point.global,
                                            windowPoint: plan.point.window,
                                            clickState: Int64(state), clickGroupID: clickGroupID)
            pairs.append((down, up))
        }

        try cancellation.check()
        let focus = try spi.makeTargetFocus(pid: target.processIdentifier, windowID: surface.windowID)
        // Temporary target-only focus can affect event routing, so the exact process identity's
        // visual tokens are consumed before that attempt.
        computerUseInvalidateSessionsForInput(surface: surface)
        var activeFocus: SkyLightTargetFocus? = focus
        var posted = 0
        var restorationError: Error?
        do {
            try spi.beginTargetFocus(focus)
            for pair in pairs {
                try cancellation.check()
                try computerUseValidateSkyLightClick(group, target: target, session: session,
                                                     action: action, entryPolicyState: entryPolicyState,
                                                     requiredPolicyOperations: requiredPolicyOperations)
                try spi.requirePostEventAccess()
                try spi.postMouseEvent(pair.down, to: target.processIdentifier)
                posted += 1
                usleep(backgroundKeyMicroseconds)
                // Always release a posted down before another guard can interrupt the click pair.
                try spi.postMouseEvent(pair.up, to: target.processIdentifier)
                posted += 1
                usleep(backgroundKeyMicroseconds)
            }
            // Check Secure Event Input while the target-only focus is still in place, before
            // restoring it. A click that focused a secure field must not authorize follow-up keys.
            try computerUseValidateSkyLightClick(group, target: target, session: session,
                                                 action: action, entryPolicyState: entryPolicyState,
                                                 requiredPolicyOperations: requiredPolicyOperations)
            try restoreSkyLightTargetFocus(focus)
            activeFocus = nil
            try computerUseValidateSkyLightClick(group, target: target, session: session,
                                                 action: action, entryPolicyState: entryPolicyState,
                                                 requiredPolicyOperations: requiredPolicyOperations)
        } catch {
            if let activeFocus {
                do {
                    try restoreSkyLightTargetFocus(activeFocus)
                    try computerUseValidateSkyLightClick(group, target: target, session: session,
                                                         action: action, entryPolicyState: entryPolicyState,
                                                         requiredPolicyOperations: requiredPolicyOperations)
                } catch {
                    restorationError = error
                }
            }
            if posted > 0 {
                throw computerUseUnknownFailure(action: action, actionDetail: actionDetail,
                                                target: target, surface: surface,
                                                cause: restorationError ?? error, eventCount: posted)
            }
            if let restorationError {
                throw ToolFailure("No mouse event was posted, but SkyLight target-focus restoration could not be confirmed. The screenshot token was consumed; capture again before input. Cause: \(restorationError.localizedDescription)", .staleScreenshot)
            }
            throw ToolFailure("SkyLight target-only focus was attempted but no mouse event was posted. The screenshot token was consumed; capture again before input. Cause: \(error.localizedDescription)", .staleScreenshot)
        }
        return posted
    }

    private func computerUseWaitRegionExpireQueuedToken(arguments: [String: Any]) {
        let requestedID = arguments["screenshot_id"] as? String
        let now = ProcessInfo.processInfo.systemUptime
        let currentID = requestedID.flatMap {
            computerUseSessions.contains($0, now: now) ? $0 : nil
        }
        _ = ComputerUseWaitQueuedToken.expireIfMatching(
            requestedID: requestedID,
            currentID: currentID) {
                if let requestedID { computerUseSessions.remove(requestedID) }
            }
    }

    private func computerUseWaitRegionLock(deadline: ComputerUseWaitDeadline) throws -> Bool {
        try ComputerUseWaitDeadlineLock.acquire(
            deadline: deadline, cancellation: cancellation,
            now: { DispatchTime.now().uptimeNanoseconds },
            tryLock: { try inputLock.tryLock() },
            unlock: { inputLock.unlock() },
            pause: { nanoseconds in
                usleep(useconds_t(max(1, nanoseconds / 1_000)))
            })
    }

    private func computerUseWaitRegion(appQuery: String, target: NSRunningApplication,
                                       session: ComputerUseSession,
                                       context: ComputerUseRegionWaitContext) throws -> [String: Any] {
        let request = context.request
        let startedAt = context.startedAtNanoseconds
        let deadline = context.deadline
        let timeoutNanoseconds = UInt64(request.timeoutMilliseconds) * 1_000_000
        let requestCancellation = cancellation
        let surface = session.frame.surface
        let expectedSize = (width: session.frame.image.width, height: session.frame.image.height)
        guard let regionFrame = VisualRegionPixelAdapter.windowRegionFrame(
            x: request.x, y: request.y, width: request.width, height: request.height,
            imageWidth: expectedSize.width, imageHeight: expectedSize.height,
            windowFrame: surface.frame) else {
            throw ToolFailure("The requested pixel rectangle could not be mapped safely into the selected window frame.", .invalidArgs)
        }
        let scope = VisualRegionScope(
            window: VisualRegionScope.WindowIdentity(
                pid: Int32(surface.pid),
                processStartSeconds: Int64(surface.processStart.tv_sec),
                processStartMicroseconds: Int32(surface.processStart.tv_usec),
                windowID: surface.windowID),
            windowFrame: surface.frame,
            regionFrame: regionFrame)
        let baseline = try computerUseWaitRegionRunBounded(deadline: deadline,
                                                           cancellation: requestCancellation) {
            guard let fingerprint = VisualRegionPixelAdapter.fingerprint(
                image: session.frame.image, x: request.x, y: request.y,
                width: request.width, height: request.height),
                  let metadata = VisualRegionFingerprint.metadataItems([]) else {
                throw ToolFailure("The requested region could not be fingerprinted within the pixel bound.", .unsupported)
            }
            let textObservation: ExpectedTextRegion.TextObservation?
            if request.includeTextDiff {
                do {
                    textObservation = try ExpectedTextRegion.visionTextObservation(
                        in: session.frame.image, x: request.x, y: request.y,
                        width: request.width, height: request.height)
                } catch {
                    throw ExpectedTextRegion.recognitionFailure()
                }
            } else {
                textObservation = nil
            }
            return (fingerprint, metadata, textObservation)
        }
        let baselineFingerprint = baseline.0
        let metadataFingerprint = baseline.1
        let baselineTextObservation = baseline.2

        let stableForNanoseconds = UInt64(request.stableForMilliseconds) * 1_000_000
        let policy = VisualRegionStabilityPolicy(
            stableForNanoseconds: stableForNanoseconds,
            noProgressAfterNanoseconds: ExpectedTextRegion.noProgressAfterNanoseconds(
                timeoutNanoseconds: timeoutNanoseconds,
                requiresChange: request.requiresChange,
                expectedText: request.normalizedExpectedText),
            timeoutAfterNanoseconds: timeoutNanoseconds,
            maximumObservationAgeNanoseconds: min(2_000_000_000, timeoutNanoseconds),
            minimumStableObservations: 2,
            minimumNoProgressObservations: 3,
            maximumObservations: ExpectedTextRegion.maximumObservationCount(
                timeoutNanoseconds: timeoutNanoseconds))
        var engine = VisualRegionStabilityEngine(expectedScope: scope, policy: policy,
                                                 startedAtNanoseconds: startedAt,
                                                 requiresPixelChange: request.requiresChange,
                                                 baselinePixelFingerprint: baselineFingerprint,
                                                 baselineMetadataFingerprint: metadataFingerprint)
        var firstForegroundBefore: NSRunningApplication?
        var finalSample: ComputerUseRegionSample?
        var finalDecision: VisualRegionStabilityDecision?

        while true {
            let sample = try computerUseWaitRegionRunBounded(deadline: deadline,
                                                            cancellation: requestCancellation) {
                let foregroundBefore = try self.computerUseWaitRegionValidate(
                    expected: surface, observed: surface, image: session.frame.image,
                    size: expectedSize, target: target, deadline: deadline,
                    cancellation: requestCancellation)
                let frame = try ComputerUseScreen.capture(app: target, windowID: surface.windowID,
                                                          background: surface.background,
                                                          fullResolution: surface.fullResolution,
                                                          allowActivation: false, deadline: deadline,
                                                          cancellation: requestCancellation)
                let capturedAt = DispatchTime.now().uptimeNanoseconds
                _ = try self.computerUseWaitRegionValidate(
                    expected: surface, observed: frame.surface, image: frame.image,
                    size: expectedSize, target: target, deadline: deadline,
                    cancellation: requestCancellation)
                guard let fingerprint = VisualRegionPixelAdapter.fingerprint(
                    image: frame.image, x: request.x, y: request.y,
                    width: request.width, height: request.height) else {
                    throw ToolFailure("The requested region could not be fingerprinted within the pixel bound.", .unsupported)
                }
                let textObservation: ExpectedTextRegion.TextObservation?
                let expectedTextObserved: Bool?
                if request.includeTextDiff || request.normalizedExpectedText != nil {
                    do {
                        let observed = try ExpectedTextRegion.visionTextObservation(
                            in: frame.image,
                            x: request.x, y: request.y, width: request.width, height: request.height)
                        textObservation = request.includeTextDiff ? observed : nil
                        expectedTextObserved = request.normalizedExpectedText.map {
                            observed.matches(normalizedExpectedText: $0)
                        }
                    } catch {
                        throw ExpectedTextRegion.recognitionFailure()
                    }
                } else {
                    textObservation = nil
                    expectedTextObserved = nil
                }
                try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
                return ComputerUseRegionSample(frame: frame, fingerprint: fingerprint,
                                               expectedTextObserved: expectedTextObserved,
                                               textObservation: textObservation,
                                               capturedAtNanoseconds: capturedAt,
                                               foregroundBefore: foregroundBefore)
            }
            if firstForegroundBefore == nil { firstForegroundBefore = sample.foregroundBefore }
            let observation = VisualRegionObservation(scope: scope,
                                                      pixelFingerprint: sample.fingerprint,
                                                      metadataFingerprint: metadataFingerprint,
                                                      isComplete: true,
                                                      capturedAtNanoseconds: sample.capturedAtNanoseconds)
            let conditionSatisfied = request.normalizedExpectedText == nil
                || sample.expectedTextObserved == true
            let decision = engine.observe(observation, conditionSatisfied: conditionSatisfied,
                                          nowNanoseconds: DispatchTime.now().uptimeNanoseconds)
            finalSample = sample
            finalDecision = decision
            switch decision.status {
            case .stable:
                break
            case .waiting:
                try computerUseWaitRegionPause(deadline: deadline, cancellation: requestCancellation)
                continue
            case .stopped:
                throw computerUseWaitRegionFailure(decision,
                                                   expectedTextRequested: request.normalizedExpectedText != nil)
            }
            break
        }

        guard let firstForegroundBefore, let finalSample, let finalDecision,
              case .stable = finalDecision.status else {
            throw ToolFailure(ExpectedTextRegion.timeoutMessage(
                expectedTextRequested: request.normalizedExpectedText != nil), .timeout)
        }
        var stability: [String: Any] = [
            "status": "stable",
            "pixels_changed": baselineFingerprint != finalSample.fingerprint,
            "stable_observation_count": finalDecision.stableObservationCount,
            "observation_count": finalDecision.observationCount
        ]
        if request.includeTextDiff {
            guard let baselineTextObservation, let finalTextObservation = finalSample.textObservation else {
                throw ToolFailure("Local Vision could not complete the requested region comparison; no screenshot token was issued.", .unsupported)
            }
            stability["text_changed"] = finalTextObservation.differs(from: baselineTextObservation)
        }
        if request.includePixelDiff {
            let pixelDiff = try computerUseWaitRegionRunBounded(deadline: deadline,
                                                                cancellation: requestCancellation) {
                guard let difference = VisualRegionPixelAdapter.pixelDiff(
                    baseline: session.frame.image, final: finalSample.frame.image,
                    x: request.x, y: request.y, width: request.width, height: request.height) else {
                    throw ToolFailure("The requested pixel difference could not be computed within the pixel bound; no screenshot token was issued.", .unsupported)
                }
                try self.computerUseWaitRegionCheckDeadline(deadline, cancellation: requestCancellation)
                return difference
            }
            let bounds: Any
            if let regionBounds = pixelDiff.bounds {
                bounds = [
                    "x": regionBounds.x,
                    "y": regionBounds.y,
                    "width": regionBounds.width,
                    "height": regionBounds.height
                ]
            } else {
                bounds = NSNull()
            }
            stability["pixel_diff"] = [
                "changed_pixel_count": pixelDiff.changedPixelCount,
                "bounds": bounds,
                "regions": pixelDiff.regions.map { region in
                    [
                        "changed_pixel_count": region.changedPixelCount,
                        "bounds": [
                            "x": region.bounds.x,
                            "y": region.bounds.y,
                            "width": region.bounds.width,
                            "height": region.bounds.height
                        ]
                    ] as [String: Any]
                },
                "regions_truncated": pixelDiff.regionsTruncated
            ]
        }
        let pixelStabilitySummary = request.requiresChange
            ? "The selected region's pixels changed from the consumed screenshot and then stayed stable through \(finalDecision.observationCount) complete observations."
            : "The selected region's pixels stayed unchanged through \(finalDecision.observationCount) complete observations."
        let expectedTextPixelSummary = request.requiresChange
            ? "its pixels changed from the consumed screenshot and then stayed stable"
            : "its pixels stayed unchanged"
        let message: String
        if request.normalizedExpectedText == nil && !request.includeTextDiff {
            message = "\(pixelStabilitySummary) This checks pixels only; it does not confirm text or the effect of an earlier action."
        } else if request.normalizedExpectedText == nil {
            message = "\(pixelStabilitySummary) A local OCR comparison completed; only a boolean text-change indicator is returned. This does not confirm the effect of an earlier action."
        } else {
            let comparisonNote = request.includeTextDiff
                ? " A local OCR comparison also completed; only its boolean text-change indicator is returned."
                : ""
            message = "Local Vision detected the requested text inside the selected region, and \(expectedTextPixelSummary) through \(finalDecision.observationCount) complete observations. OCR text is not returned.\(comparisonNote) This does not confirm the effect of an earlier action."
        }
        var additionalFields: [String: Any] = ["region_stability": stability]
        if request.normalizedExpectedText != nil {
            additionalFields["expected_text_observed"] = true
        }
        let finalization = try computerUseWaitRegionRunBounded(deadline: deadline,
                                                               cancellation: requestCancellation) {
            _ = try self.computerUseWaitRegionValidate(expected: surface,
                                                       observed: finalSample.frame.surface,
                                                       image: finalSample.frame.image,
                                                       size: expectedSize, target: target,
                                                       deadline: deadline,
                                                       cancellation: requestCancellation)
            guard let jpeg = NSBitmapImageRep(cgImage: finalSample.frame.image)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else {
                throw ToolFailure("The screenshot pixels could not be encoded as JPEG.", .internalError)
            }
            let foregroundAfter = try self.computerUseWaitRegionValidate(expected: surface,
                                                                           observed: finalSample.frame.surface,
                                                                           image: finalSample.frame.image,
                                                                           size: expectedSize, target: target,
                                                                           deadline: deadline,
                                                                           cancellation: requestCancellation)
            let estimatedImageBytes = self.computerUseEstimatedImageBytes(finalSample.frame)
            let canRetainSession = estimatedImageBytes.map {
                $0 <= ComputerUseSessionRegistryLimits.maximumEstimatedBytes
            } ?? false
            let targetIdentity = self.processIdentityForScheduling(target)
            let surface = finalSample.frame.surface
            let surfaceStart = surface.processStart
            let targetIdentityMatchesSurface = targetIdentity.map {
                $0.pid == Int32(surface.pid)
                    && $0.processStartSeconds == Int64(surfaceStart.tv_sec)
                    && $0.processStartMicroseconds == surfaceStart.tv_usec
            } == true
            let generationStamp = targetIdentityMatchesSurface
                ? try self.captureGenerationStamp(for: targetIdentity,
                                                  includeAllRunningApps: !surface.background)
                : nil
            let screenshotID = canRetainSession && generationStamp != nil
                ? UUID().uuidString.lowercased() : nil
            let response = try self.computerUseResponse(
                action: "wait_region", appQuery: appQuery, app: target,
                frame: finalSample.frame, keyboardReady: false, eventPosted: false,
                before: firstForegroundBefore, after: foregroundAfter,
                message: message, preEncodedJPEG: jpeg,
                additionalFields: additionalFields,
                validateBeforeScreenshotToken: {
                    try requestCancellation.check()
                    try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
                },
                preparedScreenshotID: screenshotID, registerScreenshotSession: false)
            // Payload JSON and image Base64 can take time. Reconfirm the same window, foreground,
            // curtain, lock state, and capture geometry after all response bytes are prepared.
            _ = try self.computerUseWaitRegionValidate(expected: surface,
                                                       observed: finalSample.frame.surface,
                                                       image: finalSample.frame.image,
                                                       size: expectedSize, target: target,
                                                       deadline: deadline,
                                                       cancellation: requestCancellation)
            try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
            return ComputerUseRegionFinalization(screenshotID: screenshotID,
                                                 estimatedImageBytes: estimatedImageBytes,
                                                 frame: finalSample.frame,
                                                 targetIdentity: targetIdentity,
                                                 generationStamp: generationStamp,
                                                 response: response)
        }
        try ComputerUseWaitTokenCommit.perform(validate: {
            try requestCancellation.check()
            try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
        }, issue: {
            guard let screenshotID = finalization.screenshotID,
                  let estimatedBytes = finalization.estimatedImageBytes,
                  let targetIdentity = finalization.targetIdentity,
                  let generationStamp = finalization.generationStamp else { return }
            _ = self.computerUseSessions.register(
                ComputerUseSession(screenshotID: screenshotID, appQuery: appQuery,
                                   frame: finalization.frame, keyboardReady: false,
                                   targetIdentity: targetIdentity,
                                   generationStamp: generationStamp),
                screenshotID: screenshotID, estimatedBytes: estimatedBytes,
                now: ProcessInfo.processInfo.systemUptime,
                generationStamp: generationStamp)
        }, rollback: {
            if let screenshotID = finalization.screenshotID {
                self.computerUseSessions.remove(screenshotID)
            }
        }, shouldIssue: finalization.screenshotID != nil)
        return finalization.response
    }

    private func computerUseWaitRegionValidate(expected: ComputerUseScreen.Surface,
                                               observed: ComputerUseScreen.Surface,
                                               image: CGImage,
                                               size: (width: Int, height: Int),
                                               target: NSRunningApplication,
                                               deadline: ComputerUseWaitDeadline,
                                               cancellation: Cancellation) throws -> NSRunningApplication {
        try computerUseWaitRegionCheckDeadline(deadline, cancellation: cancellation)
        try requireUnlocked()
        try requireCurtainOff("mac_computer_use region waits")
        guard computerUseWaitRegionSurfacesMatch(expected, observed),
              image.width == size.width, image.height == size.height else {
            throw ToolFailure("The window identity, geometry, capture mode, dimensions, or display topology changed during region waiting; no screenshot token was issued.", .staleScreenshot)
        }
        try ComputerUseScreen.validate(observed, for: target, points: [], keyboard: false)
        guard let foreground = frontmostFromWorkspace(),
              computerUseForegroundMatches(foreground, surface: expected) else {
            throw ToolFailure("The frontmost app or its process identity changed during region waiting; no screenshot token was issued.", .focusLost)
        }
        try requireUnlocked()
        try requireCurtainOff("mac_computer_use region waits")
        try computerUseWaitRegionCheckDeadline(deadline, cancellation: cancellation)
        return foreground
    }

    private func computerUseWaitRegionSurfacesMatch(_ expected: ComputerUseScreen.Surface,
                                                    _ observed: ComputerUseScreen.Surface) -> Bool {
        expected.pid == observed.pid
            && expected.processStart.tv_sec == observed.processStart.tv_sec
            && expected.processStart.tv_usec == observed.processStart.tv_usec
            && expected.windowID == observed.windowID
            && expected.frame == observed.frame
            && expected.presentationFrame == observed.presentationFrame
            && expected.background == observed.background
            && expected.fullResolution == observed.fullResolution
            && expected.topology == observed.topology
            && expected.displayID == observed.displayID
            && expected.nativeScale == observed.nativeScale
            && expected.foregroundPID == observed.foregroundPID
            && expected.foregroundProcessStart.tv_sec == observed.foregroundProcessStart.tv_sec
            && expected.foregroundProcessStart.tv_usec == observed.foregroundProcessStart.tv_usec
    }

    private func computerUseWaitRegionCheckDeadline(_ deadline: ComputerUseWaitDeadline,
                                                    cancellation: Cancellation) throws {
        try cancellation.check()
        try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
    }

    private func computerUseWaitRegionPause(deadline: ComputerUseWaitDeadline,
                                            cancellation: Cancellation) throws {
        var remainingPause = min(UInt64(100_000_000),
                                 deadline.remainingNanoseconds() ?? 0)
        while remainingPause > 0 {
            try cancellation.check()
            let interval = min(ExpectedTextRegion.observationPauseSliceNanoseconds, remainingPause)
            usleep(useconds_t(max(1, interval / 1_000)))
            remainingPause -= interval
            try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
        }
    }

    private func computerUseWaitRegionRunBounded<T>(deadline: ComputerUseWaitDeadline,
                                                    cancellation: Cancellation,
                                                    operation: @escaping () throws -> T) throws -> T {
        try cancellation.check()
        try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
        let captureLock = SharedLock("computer-use-region-capture")
        guard try captureLock.tryLock() else {
            throw ToolFailure("A previous read-only region capture is still completing; this wait did not start another capture.", .busy)
        }
        let done = DispatchSemaphore(value: 0)
        let box = CaptureBox<T>()
        let worker = Thread {
            let result: Result<T, Error>
            do { result = .success(try operation()) }
            catch { result = .failure(error) }
            box.result = result
            captureLock.unlock()
            done.signal()
        }
        worker.qualityOfService = .userInitiated
        worker.start()

        while true {
            try cancellation.check()
            guard let remaining = deadline.remainingNanoseconds() else {
                throw ToolFailure("The bounded region wait expired; no screenshot token was issued.", .timeout)
            }
            let interval = min(UInt64(25_000_000), remaining)
            if done.wait(timeout: .now() + .nanoseconds(Int(interval))) == .success {
                try cancellation.check()
                try deadline.check(message: "The bounded region wait expired; no screenshot token was issued.")
                guard let result = box.result else {
                    throw ToolFailure("The isolated read-only region capture returned no result.", .internalError)
                }
                return try result.get()
            }
        }
    }

    private func computerUseWaitRegionFailure(_ decision: VisualRegionStabilityDecision,
                                              expectedTextRequested: Bool) -> ToolFailure {
        ExpectedTextRegion.failure(decision: decision, expectedTextRequested: expectedTextRequested)
    }

    private func computerUseAction(_ action: String, args: [String: Any], target: NSRunningApplication,
                                   session: ComputerUseSession, skyLightClick: Bool,
                                   requiredPolicyOperations: [AppAccessPolicyOperation],
                                   entryPolicyState: AppAccessPolicyStoreState,
                                   holdMilliseconds: Int,
                                   repeatCount: Int,
                                   resolvedMultiKeys: [ComputerUseResolvedKey]?,
                                   waitAfterMilliseconds: Int) throws -> [String: Any] {
        let surface = session.frame.surface
        var mouseModifiers: [String] = []
        if let rawModifiers = args["modifiers"] {
            guard let names = rawModifiers as? [String] else {
                throw ToolFailure("modifiers must be an array of modifier names; no input was sent.")
            }
            mouseModifiers = names
        }
        guard let mouseModifierFlags = ComputerUseMouseModifiers.flags(for: mouseModifiers) else {
            throw ToolFailure("modifiers must contain unique names from cmd, shift, alt, ctrl; no input was sent.")
        }
        if skyLightClick && !mouseModifiers.isEmpty {
            throw ToolFailure("method=sky_click does not support mouse modifiers; no input was sent.", .unsupported)
        }
        if skyLightClick {
            let requestedBackground = try markupBoolean(args["background"], name: "background", defaultValue: true)
            let requestedFullResolution = try markupBoolean(args["full_resolution"],
                                                            name: "full_resolution", defaultValue: false)
            let requestedWindowID = try computerUseWindowID(args["window_id"])
            guard let liveStart = processStartTime(target.processIdentifier),
                  session.screenshotIdentity.matches(
                    screenshotID: args["screenshot_id"] as? String,
                    pid: target.processIdentifier,
                    processStartSeconds: Int64(liveStart.tv_sec),
                    processStartMicroseconds: Int64(liveStart.tv_usec),
                    windowID: requestedWindowID ?? surface.windowID,
                    background: requestedBackground,
                    fullResolution: requestedFullResolution) else {
                computerUseSessions.remove(args["screenshot_id"] as? String ?? "")
                throw ToolFailure("method=sky_click requires the exact fresh screenshot_id, PID/process start, window, and capture mode from this mac_computer_use session; no input was sent.", .staleScreenshot)
            }
        }
        let isKeyboard = action == "type" || action == "key"
        if isKeyboard {
            guard session.keyboardReady else {
                throw ToolFailure("Keyboard input requires a fresh screenshot returned after action=click or action=double_click in this exact window. Visually click the intended non-secure field first; no key was sent.", .focusLost)
            }
            guard !IsSecureEventInputEnabled() else {
                throw ToolFailure("Secure Event Input is active, so screenshot-driven keyboard input is refused; no key was sent.", .unsupported)
            }
            guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
                throw ToolFailure("Screenshot-driven keyboard input is disabled for a system authentication app.", .unsupported)
            }
        }

        var groups: [ComputerUseEventGroup] = []
        var clickContextPoints: [CGPoint] = []
        var skyClickPlan: ComputerUseSkyClickPlan?
        var actionDetail = action

        switch action {
        case "click", "double_click", "triple_click", "right_click", "middle_click", "move":
            let point = try computerUsePoint(args, frame: session.frame)
            if skyLightClick {
                guard let clickCount = SkyLightInputPolicy.clickCount(for: action) else {
                    throw ToolFailure("method=sky_click supports only left click and double-click; no input was sent.", .unsupported)
                }
                skyClickPlan = ComputerUseSkyClickPlan(point: point, clickCount: clickCount)
                clickContextPoints = [point.global]
                actionDetail = "SkyLight \(action) at image pixel (\(point.image.x), \(point.image.y))"
            } else {
                let number = Int64(mouseEventNumberCounter.next())
                switch action {
                case "click":
                    let down = try computerUseMouseEvent(.leftMouseDown, point: point, surface: surface,
                                                         button: .left, eventNumber: number,
                                                         modifierFlags: mouseModifierFlags)
                    let up = try computerUseMouseEvent(.leftMouseUp, point: point, surface: surface,
                                                       button: .left, eventNumber: number,
                                                       modifierFlags: mouseModifierFlags)
                    groups = try ComputerUseInputHold.eventPlan(milliseconds: holdMilliseconds,
                                                                 downEvent: down, upEvent: up).map { plan in
                        ComputerUseEventGroup(events: plan.events, points: [point.global], keyboard: false,
                                              beginsHeldInput: plan.beginsHeldInput,
                                              endsHeldInput: plan.endsHeldInput,
                                              releaseHeldInputIfAborted: plan.releaseHeldInputIfAborted,
                                              holdMilliseconds: plan.holdMilliseconds)
                    }
                    clickContextPoints = [point.global]
                case "double_click":
                    for clickState: Int64 in 1...2 {
                        let clickNumber = clickState == 1 ? number : Int64(mouseEventNumberCounter.next())
                        groups.append(ComputerUseEventGroup(events: [
                            try computerUseMouseEvent(.leftMouseDown, point: point, surface: surface,
                                                      button: .left, clickCount: clickState, eventNumber: clickNumber,
                                                      modifierFlags: mouseModifierFlags),
                            try computerUseMouseEvent(.leftMouseUp, point: point, surface: surface,
                                                      button: .left, clickCount: clickState, eventNumber: clickNumber,
                                                      modifierFlags: mouseModifierFlags)
                        ], points: [point.global], keyboard: false,
                           beginsHeldInput: false, endsHeldInput: false, releaseHeldInputIfAborted: nil))
                    }
                    clickContextPoints = [point.global]
                case "triple_click":
                    let clickEvents = ComputerUseMouseModifiers.tripleClickEventPlan(
                        modifierFlags: mouseModifierFlags
                    )
                    var clickNumber = number
                    for pairStart in stride(from: 0, to: clickEvents.count, by: 2) {
                        if pairStart > 0 {
                            clickNumber = Int64(mouseEventNumberCounter.next())
                        }
                        let pair = Array(clickEvents[pairStart..<(pairStart + 2)])
                        let events = try pair.map { plannedEvent in
                            try computerUseMouseEvent(plannedEvent.type, point: point, surface: surface,
                                                      button: .left, clickCount: plannedEvent.clickCount,
                                                      eventNumber: clickNumber,
                                                      modifierFlags: plannedEvent.modifierFlags)
                        }
                        groups.append(ComputerUseEventGroup(events: events, points: [point.global], keyboard: false,
                           beginsHeldInput: false, endsHeldInput: false, releaseHeldInputIfAborted: nil))
                    }
                    clickContextPoints = [point.global]
                case "right_click":
                    let rightClickEvents = ComputerUseMouseModifiers.rightClickEventPlan(
                        modifierFlags: mouseModifierFlags
                    )
                    let events = try rightClickEvents.map { plannedEvent in
                        try computerUseMouseEvent(plannedEvent.type, point: point, surface: surface,
                                                  button: .right, eventNumber: number,
                                                  modifierFlags: plannedEvent.modifierFlags)
                    }
                    groups = [ComputerUseEventGroup(events: events, points: [point.global], keyboard: false,
                       beginsHeldInput: false, endsHeldInput: false, releaseHeldInputIfAborted: nil)]
                    clickContextPoints = [point.global]
                case "middle_click":
                    let middleClickEvents = ComputerUseMouseModifiers.middleClickEventPlan(
                        modifierFlags: mouseModifierFlags
                    )
                    let events = try middleClickEvents.map { plannedEvent in
                        try computerUseMouseEvent(plannedEvent.type, point: point, surface: surface,
                                                  button: .center, eventNumber: number,
                                                  modifierFlags: plannedEvent.modifierFlags)
                    }
                    groups = [ComputerUseEventGroup(events: events, points: [point.global], keyboard: false,
                       beginsHeldInput: false, endsHeldInput: false, releaseHeldInputIfAborted: nil)]
                    clickContextPoints = [point.global]
                default:
                    groups = [ComputerUseEventGroup(events: [
                        try computerUseMouseEvent(.mouseMoved, point: point, surface: surface,
                                                  button: .left, eventNumber: number)
                    ], points: [point.global], keyboard: false,
                       beginsHeldInput: false, endsHeldInput: false, releaseHeldInputIfAborted: nil)]
                }
                let modifierDetail = mouseModifiers.isEmpty ? "" : " with modifiers \(mouseModifiers.joined(separator: "+"))"
                let holdDetail = action == "click" && holdMilliseconds > 0 ? " held for \(holdMilliseconds) ms" : ""
                actionDetail = "\(action) at image pixel (\(point.image.x), \(point.image.y))\(modifierDetail)\(holdDetail)"
            }

        case "drag":
            let start = try computerUsePoint(args, frame: session.frame)
            let end = try computerUsePoint(args, xKey: "to_x", yKey: "to_y", frame: session.frame)
            let waypoints: [ComputerUseDragWaypoint]
            do {
                waypoints = try ComputerUseDragPath.parse(args["path"],
                                                         imageWidth: session.frame.image.width,
                                                         imageHeight: session.frame.image.height)
            } catch {
                throw ToolFailure(error.localizedDescription)
            }
            let number = Int64(mouseEventNumberCounter.next())
            let plannedSteps = ComputerUseDragPath.eventPlan(
                from: ComputerUseDragWaypoint(x: Double(start.image.x), y: Double(start.image.y)),
                through: waypoints,
                to: ComputerUseDragWaypoint(x: Double(end.image.x), y: Double(end.image.y)),
                modifierFlags: mouseModifierFlags
            )
            for step in plannedSteps {
                let point = try computerUsePoint(["x": step.point.x, "y": step.point.y], frame: session.frame)
                let eventType: CGEventType
                let beginsHeldInput: Bool
                let endsHeldInput: Bool
                switch step.kind {
                case .mouseDown:
                    eventType = .leftMouseDown
                    beginsHeldInput = true
                    endsHeldInput = false
                case .mouseDragged:
                    eventType = .leftMouseDragged
                    beginsHeldInput = false
                    endsHeldInput = false
                case .mouseUp:
                    eventType = .leftMouseUp
                    beginsHeldInput = false
                    endsHeldInput = true
                }
                let event = try computerUseMouseEvent(eventType, point: point, surface: surface,
                                                      button: .left, eventNumber: number,
                                                      modifierFlags: step.modifierFlags)
                let releaseHeldInputIfAborted: [CGEvent]?
                if endsHeldInput {
                    releaseHeldInputIfAborted = nil
                } else {
                    releaseHeldInputIfAborted = [try computerUseMouseEvent(.leftMouseUp, point: point, surface: surface,
                                                                  button: .left, eventNumber: number,
                                                                  modifierFlags: step.abortReleaseModifierFlags)]
                }
                groups.append(ComputerUseEventGroup(events: [event], points: [point.global], keyboard: false,
                                                    beginsHeldInput: beginsHeldInput,
                                                    endsHeldInput: endsHeldInput,
                                                    releaseHeldInputIfAborted: releaseHeldInputIfAborted))
            }
            let dragDetail = "drag from image pixels (\(start.image.x), \(start.image.y)) to (\(end.image.x), \(end.image.y))"
            actionDetail = waypoints.isEmpty ? dragDetail : "\(dragDetail) via \(waypoints.count) intermediate waypoints"

        case "scroll":
            let point = try computerUsePoint(args, frame: session.frame)
            let vertical = try computerUseInteger(args["vertical"], name: "vertical", defaultValue: 0)
            let horizontal = try computerUseInteger(args["horizontal"], name: "horizontal", defaultValue: 0)
            guard (-scrollLimit...scrollLimit).contains(vertical), (-scrollLimit...scrollLimit).contains(horizontal),
                  vertical != 0 || horizontal != 0 else {
                throw ToolFailure("scroll requires nonzero vertical or horizontal integer values from -\(scrollLimit) to \(scrollLimit).")
            }
            groups = [ComputerUseEventGroup(events: [
                try computerUseScrollEvent(vertical: vertical, horizontal: horizontal,
                                           point: point, surface: surface,
                                           modifiers: mouseModifiers)
            ], points: [point.global], keyboard: false,
               beginsHeldInput: false, endsHeldInput: false, releaseHeldInputIfAborted: nil)]
            let modifierDetail = mouseModifiers.isEmpty ? "" : " with modifiers \(mouseModifiers.joined(separator: "+"))"
            actionDetail = "scroll at image pixel (\(point.image.x), \(point.image.y))\(modifierDetail)"

        case "type":
            guard let text = args["text"] as? String, !text.isEmpty, text.count <= textLimit else {
                throw ToolFailure("text must contain 1 to \(textLimit) characters.")
            }
            groups = try computerUseTextEventGroups(text, surface: surface)
            actionDetail = "Unicode text (\(text.count) characters)"

        case "key":
            var modifiers: [String] = []
            if let rawModifiers = args["modifiers"] {
                guard let values = rawModifiers as? [String] else { throw ToolFailure("modifiers must be an array of names.") }
                modifiers = values
            }
            guard modifiers.count <= keyModifiers.count, Set(modifiers).count == modifiers.count,
                  modifiers.allSatisfy(keyModifiers.contains) else {
                throw ToolFailure("modifiers may contain unique names from \(keyModifiers.joined(separator: ", ")).")
            }
            let keyGroups: [ComputerUseEventGroup]
            let description: String
            if let resolvedMultiKeys {
                guard args["key"] == nil, holdMilliseconds > 0 else {
                    throw ToolFailure("keys requires hold_ms and cannot be combined with key; no input was sent.")
                }
                (keyGroups, description) = try computerUseMultiKeyChordEvents(
                    resolvedMultiKeys, modifiers: modifiers,
                    holdMilliseconds: holdMilliseconds, surface: surface)
            } else {
                guard let rawKey = args["key"] as? String else {
                    throw ToolFailure("action=key requires key or keys.")
                }
                let keyName = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !keyName.isEmpty else { throw ToolFailure("key must be a character or named key.") }
                (keyGroups, description) = try computerUseKeyEvents(keyName, modifiers: modifiers,
                                                                      holdMilliseconds: holdMilliseconds,
                                                                      repeatCount: repeatCount,
                                                                      surface: surface)
            }
            groups = keyGroups
            actionDetail = description

        default:
            throw ToolFailure("Unsupported computer-use action.", .unsupported)
        }

        guard !groups.isEmpty || skyClickPlan != nil else {
            throw ToolFailure("No input events were created; no action was sent.", .internalError)
        }
        let foregroundBefore = frontmostFromWorkspace()
        guard computerUseForegroundMatches(foregroundBefore, surface: surface) else {
            computerUseSessions.removeAll()
            throw ToolFailure("The foreground app changed since the screenshot; no input was sent.", .focusLost)
        }

        var posted = 0
        if let skyClickPlan {
            posted = try computerUsePostSkyLightClick(skyClickPlan, action: action,
                                                      actionDetail: actionDetail,
                                                      target: target, session: session,
                                                      entryPolicyState: entryPolicyState,
                                                      requiredPolicyOperations: requiredPolicyOperations)
        } else {
            var heldInputIsActive = false
            var releaseHeldInputIfAborted: [CGEvent]?
            var holdRecentlyValidated = false
            for group in groups {
                do {
                    if !holdRecentlyValidated {
                        try computerUseValidate(group, target: target, session: session,
                                                action: action, entryPolicyState: entryPolicyState,
                                                requiredPolicyOperations: requiredPolicyOperations)
                    }
                    holdRecentlyValidated = false
                    if posted == 0 { computerUseInvalidateSessionsForInput(surface: surface) }
                    if group.beginsHeldInput { heldInputIsActive = true }
                    for event in group.events {
                        if surface.background { event.postToPid(target.processIdentifier) }
                        else { event.post(tap: .cghidEventTap) }
                        posted += 1
                    }
                    if group.endsHeldInput { heldInputIsActive = false }
                    if heldInputIsActive { releaseHeldInputIfAborted = group.releaseHeldInputIfAborted ?? releaseHeldInputIfAborted }
                    else { releaseHeldInputIfAborted = nil }
                    if let holdMilliseconds = group.holdMilliseconds {
                        try ComputerUseInputHold.wait(holdMilliseconds, validate: {
                            try computerUseValidate(group, target: target, session: session,
                                                    action: action, entryPolicyState: entryPolicyState,
                                                    requiredPolicyOperations: requiredPolicyOperations)
                        })
                        // The wait's final validation precedes at most one 25 ms sleep;
                        // reuse it for the immediately following mouse-up group.
                        holdRecentlyValidated = true
                    }
                } catch {
                    computerUseSessions.removeAll()
                    if heldInputIsActive, let releaseHeldInputIfAborted {
                        for releaseEvent in releaseHeldInputIfAborted {
                            if surface.background { releaseEvent.postToPid(target.processIdentifier) }
                            else { releaseEvent.post(tap: .cghidEventTap) }
                            posted += 1
                        }
                    }
                    if posted > 0 {
                        throw computerUseUnknownFailure(action: action, actionDetail: actionDetail,
                                                        target: target, surface: surface, cause: error,
                                                        eventCount: posted)
                    }
                    throw error
                }
            }
        }

        if waitAfterMilliseconds > 0 {
            do {
                try ComputerUsePostActionWait.wait(waitAfterMilliseconds, cancellation: cancellation)
            } catch {
                computerUseSessions.removeAll()
                throw computerUseUnknownFailure(action: action, actionDetail: actionDetail,
                                                target: target, surface: surface, cause: error,
                                                eventCount: posted)
            }
        }

        if !clickContextPoints.isEmpty {
            do {
                for point in clickContextPoints {
                    try cancellation.check()
                    try ComputerUseScreen.validateClickContext(surface, for: target, point: point)
                }
            } catch {
                computerUseSessions.removeAll()
                throw computerUseUnknownFailure(action: action, actionDetail: actionDetail,
                                                target: target, surface: surface, cause: error,
                                                eventCount: posted)
            }
        }

        let nextFrame: ComputerUseScreen.Frame
        let foregroundAfter: NSRunningApplication?
        do {
            try cancellation.check()
            try ComputerUseScreen.validate(surface, for: target, points: [], keyboard: false)
            try requireUnlocked()
            try requireCurtainOff("mac_computer_use post-action capture")
            let foregroundBeforeCapture = frontmostFromWorkspace()
            guard computerUseForegroundMatches(foregroundBeforeCapture, surface: surface) else {
                throw ToolFailure("The foreground app or process start changed before the post-action capture; no follow-on token is safe.", .focusLost)
            }
            nextFrame = try ComputerUseScreen.capture(app: target, windowID: surface.windowID,
                                                      background: surface.background,
                                                      fullResolution: surface.fullResolution,
                                                      allowActivation: false)
            try cancellation.check()
            guard nextFrame.surface.pid == surface.pid,
                  nextFrame.surface.windowID == surface.windowID,
                  nextFrame.surface.background == surface.background,
                  nextFrame.surface.fullResolution == surface.fullResolution else {
                throw ToolFailure("The post-action capture no longer matches the exact target window or mode.", .staleScreenshot)
            }
            try ComputerUseScreen.validate(nextFrame.surface, for: target, points: [], keyboard: false)
            foregroundAfter = frontmostFromWorkspace()
            guard nextFrame.surface.foregroundPID == surface.foregroundPID,
                  nextFrame.surface.foregroundProcessStart.tv_sec == surface.foregroundProcessStart.tv_sec,
                  nextFrame.surface.foregroundProcessStart.tv_usec == surface.foregroundProcessStart.tv_usec,
                  computerUseForegroundMatches(foregroundAfter, surface: surface) else {
                throw ToolFailure("The foreground app or process start changed during the action; no follow-on token is safe.", .focusLost)
            }
        } catch {
            computerUseSessions.removeAll()
            throw computerUseUnknownFailure(action: action, actionDetail: actionDetail,
                                            target: target, surface: surface, cause: error,
                                            eventCount: posted)
        }

        let postedKeyNames = resolvedMultiKeys?.map { $0.name }
            ?? ((args["key"] as? String).map { [$0] } ?? [])
        let nextKeyboardReady = ComputerUseKeyboardReadiness.next(
            after: action, current: session.keyboardReady, keyNames: postedKeyNames)
        let message: String
        if skyClickPlan != nil {
            message = "Posted \(actionDetail) to \(target.localizedName ?? "the app") PID \(surface.pid), window \(surface.windowID), through the explicit per-window SkyLight route. The physical cursor was not moved. Posting does not confirm receipt or effect. Returned pixels are the same exact window, captured without activation. Inspect before the next action."
        } else {
            message = "Posted \(actionDetail) to \(target.localizedName ?? "the app") PID \(surface.pid), window \(surface.windowID), through the \(surface.background ? "per-window background" : "explicit visible desktop") route. event_posted means only that Core Graphics was called; receipt and effect are unknown. Returned pixels are the same exact window, captured without activation. Inspect before the next action."
        }
        do {
            try cancellation.check()
            return try computerUseResponse(action: action, appQuery: session.appQuery, app: target,
                                           frame: nextFrame, keyboardReady: nextKeyboardReady,
                                           eventPosted: true, before: foregroundBefore, after: foregroundAfter,
                                           message: message)
        } catch {
            computerUseSessions.removeAll()
            throw computerUseUnknownFailure(action: action, actionDetail: actionDetail,
                                            target: target, surface: surface, cause: error,
                                            eventCount: posted)
        }
    }

    private func computerUseForegroundMatches(_ app: NSRunningApplication?,
                                             surface: ComputerUseScreen.Surface) -> Bool {
        guard let app, !app.isTerminated, app.processIdentifier == surface.foregroundPID,
              let start = processStartTime(app.processIdentifier) else { return false }
        return start.tv_sec == surface.foregroundProcessStart.tv_sec
            && start.tv_usec == surface.foregroundProcessStart.tv_usec
    }

    private func computerUseUnknownFailure(action: String, actionDetail: String,
                                           target: NSRunningApplication,
                                           surface: ComputerUseScreen.Surface,
                                           cause: Error, eventCount: Int) -> ToolFailure {
        var failure = ToolFailure("Posted \(actionDetail), but the app/window/foreground changed or a guard stopped the remaining action. The result is unknown; inspect the app and do not retry blindly. No updated token was issued. Cause: \(cause.localizedDescription)", .outcomeUnknown)
        failure.details["action"] = action
        failure.details["app"] = target.localizedName ?? "the app"
        failure.details["bundle_id"] = target.bundleIdentifier ?? NSNull()
        failure.details["pid"] = Int(surface.pid)
        failure.details["window_id"] = Int(surface.windowID)
        failure.details["event_posted"] = eventCount > 0
        failure.details["events_posted"] = eventCount
        failure.details["verified"] = false
        failure.details["reason"] = "input_effect_unverified"
        failure.details["evidence"] = eventCount > 0 ? ["input_events_posted"] : []
        failure.details["next_step"] = "Observe the target state before any retry or further effect."
        return failure
    }

    private func computerUseInteger(_ raw: Any?, name: String, defaultValue: Int) throws -> Int {
        guard let raw else { return defaultValue }
        let value = try markupNumber(raw, name: name)
        guard value.rounded(.towardZero) == value,
              value >= Double(Int32.min), value <= Double(Int32.max) else {
            throw ToolFailure("\(name) must be an integer.")
        }
        return Int(value)
    }

    private func computerUseRegionWaitRequest(_ args: [String: Any]) throws -> ComputerUseRegionWaitRequest {
        let normalizedExpectedText: String?
        if let rawExpectedText = args["expected_text"] {
            guard let expectedText = rawExpectedText as? String else {
                throw ToolFailure("expected_text must be a string.")
            }
            do {
                normalizedExpectedText = try ExpectedTextRegion.validatedExpectedText(expectedText)
            } catch let error as ExpectedTextRegionError {
                throw ToolFailure(error.localizedDescription)
            }
        } else {
            normalizedExpectedText = nil
        }
        guard let region = args["region"] as? [String: Any] else {
            throw ToolFailure("region is required and must contain integer x, y, width, and height pixel values.")
        }
        let unexpected = Set(region.keys).subtracting(["x", "y", "width", "height"])
        guard unexpected.isEmpty else {
            throw ToolFailure("region does not take \(unexpected.sorted().joined(separator: ", ")).")
        }
        let x = try computerUseRequiredInteger(region["x"], name: "region.x")
        let y = try computerUseRequiredInteger(region["y"], name: "region.y")
        let width = try computerUseRequiredInteger(region["width"], name: "region.width")
        let height = try computerUseRequiredInteger(region["height"], name: "region.height")
        guard x >= 0, y >= 0, width > 0, height > 0 else {
            throw ToolFailure("region x and y must be non-negative, and width and height must be positive.")
        }
        let stableForMilliseconds = try computerUseInteger(args["stable_for_ms"],
                                                           name: "stable_for_ms", defaultValue: 500)
        let timeoutMilliseconds = try computerUseInteger(args["timeout_ms"],
                                                        name: "timeout_ms", defaultValue: 5_000)
        let requiresChange = try markupBoolean(args["require_change"],
                                               name: "require_change", defaultValue: false)
        let includeTextDiff = try markupBoolean(args["include_text_diff"],
                                                name: "include_text_diff", defaultValue: false)
        let includePixelDiff = try markupBoolean(args["include_pixel_diff"],
                                                 name: "include_pixel_diff", defaultValue: false)
        guard (100...5_000).contains(stableForMilliseconds) else {
            throw ToolFailure("stable_for_ms must be from 100 to 5000.")
        }
        guard (1_000...10_000).contains(timeoutMilliseconds),
              timeoutMilliseconds > stableForMilliseconds else {
            throw ToolFailure("timeout_ms must be from 1000 to 10000 and greater than stable_for_ms.")
        }
        return ComputerUseRegionWaitRequest(x: x, y: y, width: width, height: height,
                                            stableForMilliseconds: stableForMilliseconds,
                                            timeoutMilliseconds: timeoutMilliseconds,
                                            requiresChange: requiresChange,
                                            includeTextDiff: includeTextDiff,
                                            includePixelDiff: includePixelDiff,
                                            normalizedExpectedText: normalizedExpectedText)
    }

    private func computerUseRequiredInteger(_ raw: Any?, name: String) throws -> Int {
        guard raw != nil else { throw ToolFailure("\(name) is required and must be an integer.") }
        let value = try markupNumber(raw, name: name)
        guard value.rounded(.towardZero) == value,
              value >= 0, value <= Double(Int32.max) else {
            throw ToolFailure("\(name) must be a non-negative integer.")
        }
        return Int(value)
    }

    private func screenshot(_ args: [String: Any]) throws -> [String: Any] {
        let capture = try captureScreenshot(args, rememberForInput: true)
        return toolResult(capture.info, images: [["type": "image", "data": capture.jpeg.base64EncodedString(), "mimeType": "image/jpeg"]])
    }

    private func requireAppAccessPolicy(_ state: AppAccessPolicyStoreState,
                                        bundleIdentifier: String?,
                                        operations: [AppAccessPolicyOperation]) throws {
        guard AppAccessPolicyEnforcement.allows(state, bundleIdentifier: bundleIdentifier,
                                                operations: operations) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
    }

    private struct ManagedAXPolicyTarget {
        let application: NSRunningApplication
        let bundleIdentifier: String
        let identity: AppAccessPolicyAXProcessIdentity
        let refOwnerIdentity: AppAccessPolicyAXProcessIdentity?
    }

    private func appAccessPolicyIdentity(_ application: NSRunningApplication)
        -> (application: NSRunningApplication, identity: AppAccessPolicyAXProcessIdentity)? {
        let pid = application.processIdentifier
        guard !application.isTerminated,
              let bundleIdentifier = application.bundleIdentifier,
              AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier),
              let start = processStartTime(pid),
              let current = NSRunningApplication(processIdentifier: pid),
              !current.isTerminated,
              current.bundleIdentifier == bundleIdentifier,
              let confirmedStart = processStartTime(pid),
              confirmedStart.tv_sec == start.tv_sec,
              confirmedStart.tv_usec == start.tv_usec else { return nil }
        return (current, AppAccessPolicyAXProcessIdentity(
            pid: Int32(pid), processStartSeconds: Int64(start.tv_sec),
            processStartMicroseconds: start.tv_usec, bundleIdentifier: bundleIdentifier))
    }

    /// In managed mode, the ref itself identifies the process. The supplied app label is only
    /// checked against that process; authorization always uses its stable bundle ID and ref start time.
    private func managedAXPolicyTarget(_ args: [String: Any],
                                       state: AppAccessPolicyStoreState,
                                       referenceKey: String = "ref") throws -> ManagedAXPolicyTarget? {
        switch state {
        case .legacy:
            return nil
        case .unavailable:
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        case .managed:
            break
        }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let refName = args[referenceKey] as? String, !refName.isEmpty,
              case .found(let ref) = refs.lookup(refName),
              refs.confirmCurrentRun(ref),
              let target = NSRunningApplication(processIdentifier: ref.pid),
              let resolved = appAccessPolicyIdentity(target),
              resolved.identity.pid == Int32(ref.pid),
              resolved.identity.processStartSeconds == Int64(ref.processStart.tv_sec),
              resolved.identity.processStartMicroseconds == ref.processStart.tv_usec,
              let bundleIdentifier = resolved.identity.bundleIdentifier,
              ref.bundleIdentifier == bundleIdentifier,
              let processStart = processStartTime(ref.pid),
              processStart.tv_sec == ref.processStart.tv_sec,
              processStart.tv_usec == ref.processStart.tv_usec else {
            throw deny()
        }

        if let rawApp = args["app"] {
            guard resolved.application.activationPolicy == .regular,
                  let query = rawApp as? String,
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  query.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
                    || query.caseInsensitiveCompare(resolved.application.localizedName ?? "") == .orderedSame else {
                throw deny()
            }
        }

        guard refs.confirmCurrentRun(ref),
              let current = appAccessPolicyIdentity(resolved.application),
              current.identity == resolved.identity else {
            throw deny()
        }
        let refOwnerIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(ref.pid), processStartSeconds: Int64(ref.processStart.tv_sec),
            processStartMicroseconds: ref.processStart.tv_usec, bundleIdentifier: ref.bundleIdentifier)
        return ManagedAXPolicyTarget(application: current.application, bundleIdentifier: bundleIdentifier,
                                     identity: current.identity, refOwnerIdentity: refOwnerIdentity)
    }

    /// Resolves and authorizes a target without reading any AX element. For default managed reads,
    /// NSWorkspace supplies the current frontmost process; legacy retains its AX focused-app resolver.
    private func requireAXObservationTarget(_ args: [String: Any],
                                           route: AppAccessPolicyAXObservationRoute,
                                           state: AppAccessPolicyStoreState,
                                           referenceKey: String? = nil,
                                           targetOverride: NSRunningApplication? = nil) throws -> ManagedAXPolicyTarget? {
        if case .legacy = state { return nil }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        if case .unavailable = state { throw deny() }
        guard route.requiredOperations != nil else { throw deny() }

        do {
            let target: ManagedAXPolicyTarget
            if route.requiresRefOwner {
                guard let referenceKey,
                      let resolved = try managedAXPolicyTarget(args, state: state, referenceKey: referenceKey) else {
                    throw deny()
                }
                target = resolved
            } else {
                guard referenceKey == nil else { throw deny() }
                let application: NSRunningApplication
                if let targetOverride {
                    application = targetOverride
                } else if args["app"] != nil {
                    guard let resolved = try targetApp(args) else { throw deny() }
                    application = resolved
                } else {
                    guard let frontmost = frontmostFromWorkspace() else { throw deny() }
                    application = frontmost
                }
                guard let resolved = appAccessPolicyIdentity(application),
                      let bundleIdentifier = resolved.identity.bundleIdentifier else { throw deny() }
                target = ManagedAXPolicyTarget(application: resolved.application,
                                               bundleIdentifier: bundleIdentifier,
                                               identity: resolved.identity, refOwnerIdentity: nil)
            }

            guard AppAccessPolicyEnforcement.allowsAXObservationRequest(
                state: state, route: route, target: .identified(target.identity),
                refOwner: target.refOwnerIdentity) else { throw deny() }
            return target
        } catch {
            throw deny()
        }
    }

    /// Revalidates the authorized process immediately before an AX read. When a route creates a
    /// ref owner, that snapshot must carry the same PID, start time, and bundle ID as the grant target.
    private func requireCurrentManagedAXPolicyTarget(_ target: ManagedAXPolicyTarget?,
                                                      owner: AXOwner? = nil,
                                                      requireOwner: Bool = false) throws {
        guard let target else { return }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let current = appAccessPolicyIdentity(target.application),
              current.identity == target.identity else { throw deny() }
        if requireOwner {
            guard owner != nil else { throw deny() }
        }
        if let owner {
            let ownerIdentity = AppAccessPolicyAXProcessIdentity(
                pid: Int32(owner.pid), processStartSeconds: Int64(owner.start.tv_sec),
                processStartMicroseconds: owner.start.tv_usec,
                bundleIdentifier: owner.bundleIdentifier)
            guard AppAccessPolicyEnforcement.matchesAXProcessIdentity(target.identity,
                                                                      ownerIdentity) else { throw deny() }
        }
    }

    /// Prepares a no-ref managed route's snapshot without AX reads, then verifies it still names
    /// the exact process that received the grant before the route starts reading elements.
    private func requireManagedAXPolicyOwnerSnapshot(_ target: ManagedAXPolicyTarget?,
                                                      pid: pid_t) throws {
        guard let target, target.refOwnerIdentity == nil else { return }
        guard let owner = refs.owner(pid) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        try requireCurrentManagedAXPolicyTarget(target, owner: owner, requireOwner: true)
    }

    private func requireManagedAXPolicy(_ state: AppAccessPolicyStoreState,
                                        target: ManagedAXPolicyTarget?,
                                        tool: String,
                                        background: Bool,
                                        action: String? = nil) throws {
        guard let target else { return }
        guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: tool, background: background, consumesScreenshotBaseline: false, action: action),
              AppAccessPolicyEnforcement.allows(state, bundleIdentifier: target.bundleIdentifier,
                                                operations: operations) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
    }

    /// Re-reads the current per-app grant immediately before a mutating AX API call. Managed mode
    /// must still identify the exact ref owner. Legacy retains its behavior only if the request
    /// also entered and remains in legacy mode.
    private func requireCurrentAXActionPolicy(_ args: [String: Any], ref: AXRef,
                                              entryState: AppAccessPolicyStoreState,
                                              background: Bool, action: String) throws {
        let state = AppAccessPolicyStore.load()

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        if case .legacy = state {
            guard AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
                entryState: entryState, currentState: state, tool: "mac_ax_action",
                background: background, action: action,
                targetIdentity: nil, refOwnerIdentity: nil) else { throw deny() }
            return
        }
        guard case .managed = state else { throw deny() }
        guard let target = try managedAXPolicyTarget(args, state: state),
              let refOwnerIdentity = target.refOwnerIdentity else { throw deny() }
        let expectedRefIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(ref.pid),
            processStartSeconds: Int64(ref.processStart.tv_sec),
            processStartMicroseconds: ref.processStart.tv_usec,
            bundleIdentifier: ref.bundleIdentifier)
        guard AppAccessPolicyEnforcement.matchesAXProcessIdentity(target.identity, expectedRefIdentity),
              AppAccessPolicyEnforcement.matchesAXProcessIdentity(refOwnerIdentity, expectedRefIdentity) else {
            throw deny()
        }
        try requireCurrentManagedAXPolicyTarget(target, owner: refs.owner(ref.pid), requireOwner: true)
        guard AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
            entryState: entryState, currentState: state, tool: "mac_ax_action",
            background: background, action: action,
            targetIdentity: target.identity, refOwnerIdentity: refOwnerIdentity) else { throw deny() }
    }

    /// Re-reads the current grant immediately before setting a text selection. The current
    /// foreground app chooses the route; the ref must still identify the exact granted process.
    private func requireCurrentAXTextSelectionPolicy(_ args: [String: Any], ref: AXRef,
                                                     entryState: AppAccessPolicyStoreState) throws {
        let state = AppAccessPolicyStore.load()

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        if case .legacy = state {
            guard AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
                entryState: entryState, currentState: state, tool: "mac_ax_select_text",
                background: false, targetIdentity: nil, refOwnerIdentity: nil) else { throw deny() }
            return
        }
        guard case .managed = state else { throw deny() }
        guard let target = try managedAXPolicyTarget(args, state: state),
              let refOwnerIdentity = target.refOwnerIdentity else { throw deny() }
        let expectedRefIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(ref.pid),
            processStartSeconds: Int64(ref.processStart.tv_sec),
            processStartMicroseconds: ref.processStart.tv_usec,
            bundleIdentifier: ref.bundleIdentifier)
        guard AppAccessPolicyEnforcement.matchesAXProcessIdentity(target.identity, expectedRefIdentity),
              AppAccessPolicyEnforcement.matchesAXProcessIdentity(refOwnerIdentity, expectedRefIdentity) else {
            throw deny()
        }
        try requireCurrentManagedAXPolicyTarget(target, owner: refs.owner(ref.pid), requireOwner: true)
        guard let foreground = focusedApp(), !foreground.isTerminated else { throw deny() }
        let background = foreground.processIdentifier != target.identity.pid
        guard AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
            entryState: entryState, currentState: state, tool: "mac_ax_select_text",
            background: background, targetIdentity: target.identity,
            refOwnerIdentity: refOwnerIdentity) else { throw deny() }
    }

    /// Resolves a stable process identity before applying a native-input policy. Legacy mode keeps
    /// the established resolver and behavior. Managed/unavailable mode never authorizes a display
    /// name by itself, and screenshot-bound paths bind the resolved process to the captured window
    /// or display focus baseline.
    private func nativeInputTarget(_ args: [String: Any],
                                  tool: String,
                                  background: Bool,
                                  consumesScreenshotBaseline: Bool,
                                  policyState: AppAccessPolicyStoreState? = nil,
                                  capturedWindow: ScreenshotWindowTarget? = nil,
                                  capturedCapture: CaptureSize? = nil,
                                  fallbackTarget: NSRunningApplication? = nil) throws -> NSRunningApplication? {
        let state = policyState ?? AppAccessPolicyStore.load()
        if case .legacy = state {
            return try targetApp(args) ?? fallbackTarget
        }

        do {
            guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: tool, background: background,
                consumesScreenshotBaseline: consumesScreenshotBaseline) else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            let target: NSRunningApplication
            if let rawApp = args["app"] {
                guard let query = rawApp as? String,
                      !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
                }
                if let capturedWindow {
                    target = try computerUseTargetApp(query, pid: capturedWindow.pid)
                } else {
                    target = try computerUseTargetApp(query)
                }
            } else if let fallbackTarget {
                target = fallbackTarget
            } else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }

            guard !target.isTerminated,
                  let bundleIdentifier = target.bundleIdentifier,
                  AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            if let capturedWindow {
                guard target.processIdentifier == capturedWindow.pid,
                      let current = NSRunningApplication(processIdentifier: capturedWindow.pid),
                      !current.isTerminated,
                      current.bundleIdentifier == bundleIdentifier,
                      let started = processStartTime(capturedWindow.pid),
                      started.tv_sec == capturedWindow.processStart.tv_sec,
                      started.tv_usec == capturedWindow.processStart.tv_usec else {
                    throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
                }
            } else if consumesScreenshotBaseline {
                guard let capturedCapture,
                      case .display = capturedCapture.coordinates,
                      let capturedPID = capturedCapture.focusedPID,
                      target.processIdentifier == capturedPID,
                      let capturedStart = capturedCapture.focusedProcessStart,
                      let currentStart = processStartTime(capturedPID),
                      currentStart.tv_sec == capturedStart.tv_sec,
                      currentStart.tv_usec == capturedStart.tv_usec else {
                    throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
                }
            }
            try requireAppAccessPolicy(state, bundleIdentifier: bundleIdentifier, operations: operations)
            return target
        } catch {
            // Do not disclose the user-supplied label, process list, window, clipboard, or policy contents.
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
    }

    private func requireScreenshotPolicy(_ state: AppAccessPolicyStoreState,
                                         bundleIdentifier: String?,
                                         isDisplayWide: Bool) throws {
        guard AppAccessPolicyEnforcement.allowsNamedCapture(state, bundleIdentifier: bundleIdentifier,
                                                            isDisplayWide: isDisplayWide) else {
            let message = isDisplayWide
                ? "Display-wide screenshots are blocked by the local app access policy."
                : "The requested app screenshot is blocked by the local app access policy."
            throw ToolFailure(message, .permissionDenied)
        }
    }

    private func screenshotMarkup(_ args: [String: Any]) throws -> [String: Any] {
        lastCapture = nil
        let annotations = try parseMarkupAnnotations(args["annotations"])
        let redactions = try parseMarkupRedactions(args["redactions"])
        let recognizeText = try markupBoolean(args["ocr"], name: "ocr", defaultValue: true)
        let includeTextCandidates = try markupBoolean(args["include_ocr_candidates"],
                                                      name: "include_ocr_candidates", defaultValue: false)
        let numberTextCandidates = try markupBoolean(args["number_ocr_candidates"],
                                                     name: "number_ocr_candidates", defaultValue: false)
        guard !includeTextCandidates || recognizeText else {
            throw ToolFailure("include_ocr_candidates requires ocr:true.")
        }
        guard !numberTextCandidates || includeTextCandidates else {
            throw ToolFailure("number_ocr_candidates requires include_ocr_candidates:true and ocr:true.")
        }
        // callTool holds either the legacy exclusive lock or the process-targeted lease for this capture.
        let capture = try captureScreenshot(args, rememberForInput: false)
        guard let source = capture.image.cgImage else {
            throw ToolFailure("The screenshot could not be read for annotation.", .internalError)
        }
        let rendered: ScreenshotMarkup.Rendered
        do {
            rendered = try ScreenshotMarkup.process(source: source, annotations: annotations, redactions: redactions,
                                                    recognizeText: recognizeText,
                                                    includeTextCandidates: includeTextCandidates,
                                                    numberTextCandidates: numberTextCandidates)
        } catch let error as ScreenshotMarkupError {
            let kind: FailureKind
            switch error {
            case .tooManyShapes, .invalidPoint, .invalidRectangle, .invalidLineWidth,
                 .numberedCandidatesRequireOCRCandidates, .imageTooLarge:
                kind = .invalidArgs
            case .candidateMarkerPlacementFailed:
                kind = .unsupported
            case .renderFailed, .encodeFailed, .recognitionFailed(_):
                kind = .internalError
            }
            throw ToolFailure(error.localizedDescription, kind)
        }

        var info = capture.info
        info["width"] = rendered.width
        info["height"] = rendered.height
        info["ocr"] = recognizeText
        info["recognized_text"] = rendered.recognizedText
        let screenshotID = capture.info["screenshot_id"] as? String
        guard !includeTextCandidates || screenshotID?.isEmpty == false else {
            throw ToolFailure("The screenshot has no valid ID to bind OCR candidates to.", .internalError)
        }
        info["recognized_text_candidates"] = rendered.recognizedTextCandidates.map { candidate in
            var result: [String: Any] = [
                "text": candidate.text,
                "bounds": ["x": candidate.bounds.x, "y": candidate.bounds.y,
                           "width": candidate.bounds.width, "height": candidate.bounds.height],
                "confidence": candidate.confidence,
                "source": "apple_vision",
                "screenshot_id": screenshotID ?? "",
                "verified": false,
                "text_truncated": candidate.textTruncated
            ]
            if let index = candidate.index, let marker = candidate.markerBounds {
                result["index"] = index
                result["marker_bounds"] = ["x": marker.x, "y": marker.y,
                                            "width": marker.width, "height": marker.height]
            }
            return result
        }
        var description = recognizeText
            ? "Returned a PNG with annotations and opaque black redactions. Apple Vision recognized text locally from the final redacted pixels."
            : "Returned a PNG with annotations and opaque black redactions. Local OCR was not requested."
        if includeTextCandidates {
            description += " recognized_text_candidates are unverified Apple Vision suggestions bound to this screenshot_id and the full returned image's pixel coordinates; they do not authorize input. Any visual input still requires this fresh screenshot_id and remains blocked from redacted pixels."
        }
        if numberTextCandidates {
            description += " Each OCR candidate has a one-based index matching the visible badge and marker_bounds; mouse clicks and drags that touch a badge are refused."
        }
        if capture.info["coordinate_space"] as? String == "window" {
            description += " This is a background window image; its screenshot_id can guard a window-targeted mouse action or visual keyboard input. Inspect a fresh screenshot after clicking and before typing."
        } else {
            description += " This marked display image remains the latest coordinate baseline; clicks and drags over its redactions are refused."
        }
        if capture.info["changed_during_capture"] as? Bool == true {
            description += " changed_during_capture is true; verify the app state and recapture before acting."
        }
        info["message"] = description
        if var coordinateCapture = capture.coordinateCapture {
            coordinateCapture.redactedRects = ScreenshotMarkup.redactionPixelRects(redactions,
                                                                                    width: rendered.width,
                                                                                    height: rendered.height)
            coordinateCapture.ocrMarkerRects = ScreenshotMarkup.candidateMarkerPixelRects(
                rendered.candidateMarkerRects
            )
            coordinateCapture.numberedOCRCandidateScreenshotID = nil
            coordinateCapture.ocrCandidateBoundsByIndex = [:]
            if numberTextCandidates {
                guard let screenshotID, coordinateCapture.screenshotID == screenshotID else {
                    throw ToolFailure("The numbered OCR candidates could not be bound to the exact screenshot capture.", .internalError)
                }
                coordinateCapture.numberedOCRCandidateScreenshotID = screenshotID
                for candidate in rendered.recognizedTextCandidates {
                    guard let index = candidate.index else { continue }
                    coordinateCapture.ocrCandidateBoundsByIndex[index] = candidate.bounds
                }
            }
            lastCapture = coordinateCapture
        }
        return toolResult(info, images: [["type": "image", "data": rendered.png.base64EncodedString(), "mimeType": "image/png"]])
    }

    private func captureScreenshot(_ args: [String: Any], rememberForInput: Bool) throws -> ScreenshotCapture {
        lastCapture = nil
        let background = try backgroundFlag(args)
        let requestedCaptureMethod: BackgroundWindowCapturePreference
        if let rawCaptureMethod = args["capture_method"] {
            guard background else { throw ToolFailure("capture_method is only used with background:true window screenshots.") }
            guard let value = rawCaptureMethod as? String,
                  let parsed = BackgroundWindowCapturePreference(rawValue: value) else {
                throw ToolFailure("capture_method must be auto or skylight.")
            }
            requestedCaptureMethod = parsed
        } else {
            requestedCaptureMethod = .auto
        }
        let windowRef: String?
        if let rawWindow = args["window"] {
            guard background else { throw ToolFailure("window is only used with background:true.") }
            guard let value = rawWindow as? String, !value.isEmpty else {
                throw ToolFailure("window must be a non-empty AXWindow ref from mac_window list.")
            }
            windowRef = value
        } else {
            windowRef = nil
        }
        let appAccessPolicy = AppAccessPolicyStore.load()
        if case .unavailable = appAccessPolicy {
            throw ToolFailure("The local app access policy could not be validated; no screenshot was captured.", .permissionDenied)
        }
        if !background {
            try requireScreenshotPolicy(appAccessPolicy, bundleIdentifier: nil, isDisplayWide: true)
        }
        // Under the curtain the panels are left out of the image, so the curtain may be active; any other phase
        // has already been refused before the call got here.
        let curtain = curtainCheck().phase
        guard curtain == .off || curtain == .active else {
            try requireCurtainOff("screenshots")
            throw ToolFailure("Screenshots are paused while the local Screen Curtain is changing.", .setup)
        }
        if let value = args["full_resolution"], !(value is Bool) { throw ToolFailure("full_resolution must be true or false.") }
        let fullResolution = args["full_resolution"] as? Bool ?? false
        if background {
            guard args["display"] == nil else { throw ToolFailure("display is not used with background:true.") }
            guard args["app"] != nil, let target = try targetApp(args),
                  let appQuery = args["app"] as? String else {
                throw ToolFailure("background:true requires app to name one running app.")
            }
            try requireScreenshotPolicy(appAccessPolicy, bundleIdentifier: target.bundleIdentifier,
                                        isDisplayWide: false)
            guard curtain == .off else {
                throw ToolFailure("Background app screenshots are paused while the local Screen Curtain is active or changing.", .unsupported)
            }
            try requireAccessibility()
            try requireUnlocked()
            guard CGPreflightScreenCaptureAccess() else {
                throw ToolFailure("Screen Recording permission is missing. \(PermissionHint.screenRecording)", .permissionDenied)
            }
            let topology = displayGeometryList()
            guard !topology.isEmpty else {
                throw ToolFailure("No Mac display is available to this process. Run the MCP host in a logged-in local desktop session.", .setup)
            }
            let selected = try selectScreenshotWindow(app: target, appQuery: appQuery, windowRef: windowRef)
            let before = focusedApp()
            let beforeFrame = before.flatMap(windowFrame)
            let beforeStart = before.flatMap { processStartTime($0.processIdentifier) }
            try requireUnlocked()
            try requireCurtainOff("background window screenshots")
            let capturedWindow = try captureBackgroundWindow(selected, topology: topology,
                                                              fullResolution: fullResolution,
                                                              preference: requestedCaptureMethod)
            var capturedTarget = selected
            capturedTarget.captureMethod = capturedWindow.method
            capturedTarget.quartzWindow = capturedWindow.quartzWindow ?? selected.quartzWindow
            try requireUnlocked()
            guard curtainCheck().phase == .off else {
                throw ToolFailure("The local Screen Curtain changed during the background window capture; no image was returned.", .unsupported)
            }
            _ = try validateBackgroundWindow(capturedTarget, topology: topology)
            let after = focusedApp()
            let afterFrame = after.flatMap(windowFrame)
            let afterStart = after.flatMap { processStartTime($0.processIdentifier) }
            let frontSteady: Bool
            if let before, let after, let beforeStart, let afterStart {
                frontSteady = after.processIdentifier == before.processIdentifier
                    && afterFrame == beforeFrame
                    && afterStart.tv_sec == beforeStart.tv_sec && afterStart.tv_usec == beforeStart.tv_usec
            } else {
                frontSteady = false
            }
            let image = NSBitmapImageRep(cgImage: capturedWindow.image)
            guard let jpeg = image.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
                throw ToolFailure("The background window screenshot could not be encoded.", .internalError)
            }
            let screenshotID = UUID().uuidString
            guard let targetApplication = NSRunningApplication(processIdentifier: capturedTarget.pid),
                  let targetIdentity = processIdentityForScheduling(targetApplication),
                  targetIdentity.processStartSeconds == Int64(capturedTarget.processStart.tv_sec),
                  targetIdentity.processStartMicroseconds == capturedTarget.processStart.tv_usec else {
                throw ToolFailure("The screenshot target process changed before its observation could be stamped; no input token was issued.", .staleScreenshot)
            }
            let generationStamp = try captureGenerationStamp(for: targetIdentity,
                                                             includeAllRunningApps: false)
            let coordinateCapture = CaptureSize(screenshotID: screenshotID,
                                                width: image.pixelsWide, height: image.pixelsHigh,
                                                coordinates: .window(capturedTarget, topology: topology),
                                                focusedPID: frontSteady ? before?.processIdentifier : nil,
                                                focusedProcessStart: frontSteady ? beforeStart : nil,
                                                windowFrame: selected.frame,
                                                focusedWindowElement: nil,
                                                generationStamp: generationStamp)
            if rememberForInput { lastCapture = coordinateCapture }
            let changed = !frontSteady
            let units = fullResolution ? "pixels" : "screen points"
            var description = "Captured \(selected.appName)'s window without bringing it to the front using \(capturedWindow.method.rawValue): \(image.pixelsWide) x \(image.pixelsHigh) \(units). Coordinates are relative to this window image. Use this screenshot_id for explicit window-targeted mouse or visual keyboard input; capture and inspect a fresh screenshot after clicking and before typing."
            if changed { description += " The foreground app or its window changed during capture; verify the current app before acting." }
            let info: [String: Any] = [
                "width": image.pixelsWide, "height": image.pixelsHigh, "full_resolution": fullResolution,
                "screenshot_id": screenshotID,
                "capture_method": capturedWindow.method.rawValue,
                "display": NSNull(), "display_id": NSNull(), "coordinate_space": "window", "background": true,
                "window": selected.windowRef.map { $0 as Any } ?? NSNull(), "window_id": Int(selected.windowID), "window_frame": frameJSON(selected.frame),
                "front_app": before?.localizedName ?? NSNull(), "changed_during_capture": changed, "message": description
            ]
            return ScreenshotCapture(screenshotID: screenshotID, image: image, jpeg: jpeg, info: info, coordinateCapture: coordinateCapture)
        }
        guard windowRef == nil else { throw ToolFailure("window is only used with background:true.") }
        let displays = displayList()
        var index = 1
        if let value = args["display"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.rounded() == number.doubleValue, number.intValue >= 1 else {
                throw ToolFailure("display must be an integer from 1 to \(max(displays.count, 1)), an index in mac_status displays.")
            }
            index = number.intValue
        }
        let target = try targetApp(args)
        guard let display = displays.first, CGDisplayBounds(display).width > 0 else {
            throw ToolFailure("No Mac display is available to this process. Run the MCP host in a logged-in local desktop session.", .setup)
        }
        guard index <= displays.count else {
            throw ToolFailure("There is no display \(index); mac_status displays lists \(displays.count).")
        }
        let chosen = displays[index - 1]
        if target != nil && curtain == .active {
            throw ToolFailure("While the local Screen Curtain is active, a display screenshot cannot bring an app to the front. Call it without app or restore the desktop at the Mac.", .unsupported)
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw ToolFailure("Screen Recording permission is missing. \(PermissionHint.screenRecording)", .permissionDenied)
        }
        if let target {
            try requireAccessibility()
            try bringToFront(target)
        }
        // Read before capturing, so a window that moves during the capture is not recorded as unchanged.
        let trusted = AXIsProcessTrusted()
        let focused = trusted ? focusedApp() : nil
        let focusedWindowElement = focused.flatMap(primaryAccessibleWindow)
        let frame = focused.flatMap(windowFrame)
        let bounds = CGDisplayBounds(chosen)
        let topology = displayGeometryList(displays)
        let captured: NSBitmapImageRep, data: Data
        if curtain == .off && chosen == display {
            (captured, data) = try captureMainDisplay()
        } else {
            (captured, data) = try captureLeavingOutCurtain(chosen, fullResolution: fullResolution, curtain: curtain)
        }
        // By default the image is scaled to the screen's size in points: a quarter of the data on a Retina
        // display, under the size clients shrink images to, and in the units of window frames.
        let (image, jpeg) = try fullResolution ? (captured, data) : scaled(captured, data, to: bounds.size)
        let after = trusted ? focusedApp() : nil
        let afterWindowElement = after.flatMap(primaryAccessibleWindow)
        let sameWindow: Bool
        if let focusedWindowElement, let afterWindowElement {
            sameWindow = CFEqual(focusedWindowElement, afterWindowElement)
        } else {
            sameWindow = focusedWindowElement == nil && afterWindowElement == nil
        }
        let steady = after?.processIdentifier == focused?.processIdentifier
            && after.flatMap(windowFrame) == frame && sameWindow
        let topologySteady = displayGeometryList() == topology
        let screenshotID = UUID().uuidString
        let coordinateCapture = topologySteady
            ? try CaptureSize(screenshotID: screenshotID, width: image.pixelsWide, height: image.pixelsHigh,
                              coordinates: .display(id: chosen, bounds: bounds, topology: topology),
                              focusedPID: steady ? focused?.processIdentifier : nil,
                              focusedProcessStart: steady ? focused.flatMap { processStartTime($0.processIdentifier) } : nil,
                              windowFrame: steady ? frame : nil,
                              focusedWindowElement: steady ? focusedWindowElement : nil,
                              generationStamp: captureGenerationStamp(for: nil,
                                                                     includeAllRunningApps: true))
            : nil
        if rememberForInput {
            lastCapture = coordinateCapture
        }
        let units = fullResolution ? "pixels" : "screen points"
        let name = chosen == display ? "Main display" : "Display \(index)"
        var description = "\(name) screenshot: \(image.pixelsWide) x \(image.pixelsHigh) \(units). Use these coordinates with mac_mouse."
        if curtain == .active {
            description = "\(name) screenshot beneath the local Screen Curtain: \(image.pixelsWide) x \(image.pixelsHigh) \(units). Mouse input stays paused while the curtain is active; act through mac_ax_action."
        }
        if let focused { description += " \(focused.localizedName ?? "An app") is in front." }
        if trusted, !steady { description += " The front app or its window changed during the capture; take another screenshot before clicking with app." }
        if !topologySteady { description += " The display topology changed during capture; no mouse coordinate baseline was kept." }
        var info: [String: Any] = ["width": image.pixelsWide, "height": image.pixelsHigh, "full_resolution": fullResolution,
                                   "screenshot_id": screenshotID,
                                   "display": index, "display_id": Int(chosen), "coordinate_space": "display", "background": false,
                                   "window": NSNull(), "window_id": NSNull(), "window_frame": NSNull(),
                                   "front_app": focused?.localizedName ?? NSNull(), "message": description]
        // Only known with Accessibility permission.
        if trusted { info["changed_during_capture"] = !steady || !topologySteady }
        return ScreenshotCapture(screenshotID: screenshotID, image: image, jpeg: jpeg, info: info, coordinateCapture: coordinateCapture)
    }

    private func parseMarkupAnnotations(_ raw: Any?) throws -> [ScreenshotMarkup.Annotation] {
        guard let raw else { return [] }
        guard let items = raw as? [Any] else { throw ToolFailure("annotations must be an array.") }
        guard items.count <= ScreenshotMarkup.maximumShapes else {
            throw ToolFailure("annotations can contain at most \(ScreenshotMarkup.maximumShapes) items.")
        }
        let accepted: Set<String> = ["type", "x1", "y1", "x2", "y2", "color", "line_width"]
        return try items.enumerated().map { index, rawItem in
            let prefix = "annotations[\(index)]"
            guard let item = rawItem as? [String: Any] else {
                throw ToolFailure("\(prefix) must be an object.")
            }
            let unknown = Set(item.keys).subtracting(accepted)
            guard unknown.isEmpty else {
                throw ToolFailure("\(prefix) does not take \(unknown.sorted().joined(separator: ", ")).")
            }
            guard let typeName = item["type"] as? String, let kind = ScreenshotMarkup.Kind(rawValue: typeName) else {
                throw ToolFailure("\(prefix).type must be rectangle or arrow.")
            }
            let start = ScreenshotMarkup.Point(x: try markupNumber(item["x1"], name: "\(prefix).x1"),
                                               y: try markupNumber(item["y1"], name: "\(prefix).y1"))
            let end = ScreenshotMarkup.Point(x: try markupNumber(item["x2"], name: "\(prefix).x2"),
                                             y: try markupNumber(item["y2"], name: "\(prefix).y2"))
            guard [start.x, start.y, end.x, end.y].allSatisfy({ $0 >= 0 && $0 <= 1 }) else {
                throw ToolFailure("\(prefix) points must stay inside the image, from 0 to 1.")
            }
            if start.x == end.x && start.y == end.y || (kind == .rectangle && (start.x == end.x || start.y == end.y)) {
                throw ToolFailure("\(prefix) must have a visible width and height, or a nonzero arrow length.")
            }
            let colorName: String
            if let rawColor = item["color"] {
                guard let value = rawColor as? String else { throw ToolFailure("\(prefix).color must be text.") }
                colorName = value
            } else {
                colorName = "red"
            }
            guard let color = ScreenshotMarkup.StrokeColor(rawValue: colorName) else {
                throw ToolFailure("\(prefix).color must be red, orange, yellow, green, blue, or white.")
            }
            let lineWidth = try item["line_width"].map { try markupNumber($0, name: "\(prefix).line_width") } ?? 4
            guard (1...32).contains(lineWidth) else { throw ToolFailure("\(prefix).line_width must be from 1 to 32 pixels.") }
            return ScreenshotMarkup.Annotation(kind: kind, start: start, end: end, color: color, lineWidth: lineWidth)
        }
    }

    private func parseMarkupRedactions(_ raw: Any?) throws -> [ScreenshotMarkup.UnitRect] {
        guard let raw else { return [] }
        guard let items = raw as? [Any] else { throw ToolFailure("redactions must be an array.") }
        guard items.count <= ScreenshotMarkup.maximumShapes else {
            throw ToolFailure("redactions can contain at most \(ScreenshotMarkup.maximumShapes) items.")
        }
        let accepted: Set<String> = ["x", "y", "width", "height"]
        return try items.enumerated().map { index, rawItem in
            let prefix = "redactions[\(index)]"
            guard let item = rawItem as? [String: Any] else {
                throw ToolFailure("\(prefix) must be an object.")
            }
            let unknown = Set(item.keys).subtracting(accepted)
            guard unknown.isEmpty else {
                throw ToolFailure("\(prefix) does not take \(unknown.sorted().joined(separator: ", ")).")
            }
            let x = try markupNumber(item["x"], name: "\(prefix).x")
            let y = try markupNumber(item["y"], name: "\(prefix).y")
            let width = try markupNumber(item["width"], name: "\(prefix).width")
            let height = try markupNumber(item["height"], name: "\(prefix).height")
            guard x >= 0, y >= 0, width > 0, height > 0, x + width <= 1, y + height <= 1 else {
                throw ToolFailure("\(prefix) must have positive width and height and stay inside the image, from 0 to 1.")
            }
            return ScreenshotMarkup.UnitRect(x: x, y: y, width: width, height: height)
        }
    }

    private func markupNumber(_ raw: Any?, name: String) throws -> Double {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else {
            throw ToolFailure("\(name) must be a finite number.")
        }
        return value.doubleValue
    }

    private func markupBoolean(_ raw: Any?, name: String, defaultValue: Bool) throws -> Bool {
        guard let raw else { return defaultValue }
        guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
            throw ToolFailure("\(name) must be true or false.")
        }
        return value.boolValue
    }

    private func selectScreenshotWindow(app: NSRunningApplication, appQuery: String,
                                        windowRef: String?, matchingWindowID: CGWindowID? = nil) throws -> ScreenshotWindowTarget {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        let discovery = discoverWindows(appElement)
        let axWindows = discovery.windows
        if windowRef == nil && axWindows.isEmpty {
            return try selectScreenshotWindowWithoutAX(app: app, appQuery: appQuery,
                                                       matchingWindowID: matchingWindowID)
        }
        if let stoppedBy = discovery.stoppedBy {
            throw ToolFailure("Accessibility window discovery stopped at \(stoppedBy), so the legacy screenshot path cannot prove a unique AX-to-ScreenCaptureKit window match. The app remains in the background; use mac_computer_use action=screenshot with the app and, if needed, an exact window_id to inspect pixels without AX tree or hit-test calls. It still requires Screen Recording, and input requires Accessibility and event-post permission.", .appUnresponsive)
        }

        let selectedRefElement: AXUIElement?
        if let windowRef {
            let ref = try resolveRef(["window": windowRef, "app": appQuery], key: "window", outcome: "no screenshot was captured")
            guard ref.role == kAXWindowRole else {
                throw ToolFailure("Ref \(windowRef) has role \(ref.role), not AXWindow. Use a ref from mac_window list.")
            }
            guard ref.pid == app.processIdentifier else {
                throw ToolFailure("Ref \(windowRef) is no longer one of \(app.localizedName ?? "the app")'s current windows; no screenshot was captured.", .staleRef)
            }
            selectedRefElement = ref.element
        } else {
            selectedRefElement = nil
        }

        let content = try screenshotShareableContent()
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == app.processIdentifier
                && (matchingWindowID == nil || $0.windowID == matchingWindowID)
        }
        var matches: [(window: SCWindow, element: AXUIElement, frame: CGRect,
                       screenTitle: String?, accessibilityTitle: String?, axIndex: Int,
                       accessibilityWindowID: CGWindowID?)] = []
        for screenWindow in candidates {
            for (axIndex, axWindow) in axWindows.enumerated() {
                guard let axFrame = frame(of: axWindow), screenshotValidWindowFrame(axFrame),
                      screenshotValidWindowFrame(screenWindow.frame) else { continue }
                let accessibilityWindowID = SkyLightWindowCapture.nativeWindowID(for: axWindow)
                // The runtime AX window-number bridge is authoritative when available, including when
                // Stage Manager exposes the same window as a reduced ScreenCaptureKit thumbnail. Keep
                // the old full-geometry pairing only when macOS does not expose that private symbol.
                guard accessibilityWindowID == screenWindow.windowID
                        || (accessibilityWindowID == nil && screenshotFramesMatch(screenWindow.frame, axFrame)) else {
                    continue
                }
                matches.append((screenWindow, axWindow, axFrame,
                                screenshotWindowTitle(screenWindow.title),
                                screenshotWindowTitle(attribute(axWindow, kAXTitleAttribute as CFString) as? String),
                                axIndex, accessibilityWindowID))
            }
        }
        let requestedAXIndex: Int?
        if let selectedRefElement {
            guard let index = axWindows.firstIndex(where: { CFEqual($0, selectedRefElement) }) else {
                throw ToolFailure("The supplied AXWindow ref is no longer in the complete Accessibility window list; no screenshot was captured.", .staleRef)
            }
            requestedAXIndex = index
        } else {
            requestedAXIndex = nil
        }
        let geometryPairs = matches.map {
            ScreenshotMarkup.WindowPair(accessibilityIndex: $0.axIndex, screenWindowID: $0.window.windowID)
        }
        let titleMatches = matches.filter {
            screenshotWindowTitlesMatch($0.screenTitle, $0.accessibilityTitle)
        }
        let titlePairs = titleMatches.map {
            ScreenshotMarkup.WindowPair(accessibilityIndex: $0.axIndex, screenWindowID: $0.window.windowID)
        }
        let pair = ScreenshotMarkup.selectedWindowPair(geometryPairs: geometryPairs, titlePairs: titlePairs,
                                                       selecting: requestedAXIndex)
        guard let pair,
              let match = matches.first(where: { $0.axIndex == pair.accessibilityIndex && $0.window.windowID == pair.screenWindowID }) else {
            if matches.count > 1 {
                throw ToolFailure("More than one AX window or ScreenCaptureKit window can match this screenshot by title and full frame, or by full frame alone when titles differ. Pass a current window ref only if it uniquely identifies one pair; duplicate windows remain ambiguous.", .unsupported)
            }
            let detail: String
            if candidates.isEmpty {
                detail = "ScreenCaptureKit does not expose a matching window."
            } else {
                detail = "ScreenCaptureKit exposes only a window whose owner or full frame does not match the Accessibility window. It may be represented as a Stage Manager thumbnail."
            }
            throw ToolFailure("Found \(app.localizedName ?? "the app") and its Accessibility window, but no safe legacy full-window screenshot is available. \(detail) The app remains in the background; try mac_computer_use action=screenshot with this app and an exact window_id to request native window pixels without AX hit-testing. It still requires Screen Recording; input requires Accessibility and event-post permission.", .unsupported)
        }
        if let selectedRefElement, !CFEqual(match.element, selectedRefElement) {
            throw ToolFailure("The supplied AXWindow ref does not uniquely match its current ScreenCaptureKit window. Refresh mac_window list and retry; no screenshot was captured.", .staleRef)
        }
        guard let owner = refs.owner(app.processIdentifier),
              let processStart = processStartTime(app.processIdentifier),
              owner.start.tv_sec == processStart.tv_sec, owner.start.tv_usec == processStart.tv_usec else {
            throw ToolFailure("Could not confirm the current run of \(app.localizedName ?? "the app"); no screenshot was captured.", .staleRef)
        }
        let quartzWindow = SkyLightWindowCapture.publicQuartzWindow(windowID: match.window.windowID,
                                                                     ownerPID: app.processIdentifier)
        let ref = refs.ref(for: match.element, role: kAXWindowRole, owner: owner)
        return ScreenshotWindowTarget(pid: app.processIdentifier, processStart: processStart,
                                      appName: app.localizedName ?? appQuery, appQuery: appQuery,
                                      windowID: match.window.windowID,
                                      accessibilityWindowID: match.accessibilityWindowID,
                                      windowRef: ref, element: match.element,
                                      screenWindow: match.window, quartzWindow: quartzWindow,
                                      accessibilityMinimized: boolState(match.element, kAXMinimizedAttribute),
                                      title: match.screenTitle,
                                      accessibilityTitle: match.accessibilityTitle, frame: match.frame)
    }

    // Some apps expose no AXWindow for a visible custom surface. In that case, only accept one public
    // ScreenCaptureKit window whose identity, title, and full frame also appear in the on-screen Quartz list.
    // This positive window-server match rejects Stage Manager thumbnails and minimized proxies without
    // guessing from a size threshold.
    private func selectScreenshotWindowWithoutAX(app: NSRunningApplication, appQuery: String,
                                                 matchingWindowID: CGWindowID? = nil) throws -> ScreenshotWindowTarget {
        let content = try screenshotShareableContent()
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == app.processIdentifier
                && (matchingWindowID == nil || $0.windowID == matchingWindowID)
        }
        let visible = onScreenQuartzWindows().filter {
            $0.pid == app.processIdentifier && (matchingWindowID == nil || $0.windowID == matchingWindowID)
        }
        let matches: [SCWindow] = candidates.filter { screenWindow in
            guard let title = screenshotWindowTitle(screenWindow.title),
                  screenshotValidWindowFrame(screenWindow.frame) else { return false }
            let pair = visible.filter {
                $0.windowID == screenWindow.windowID
                    && screenshotFramesMatch($0.frame, screenWindow.frame)
                    && screenshotWindowTitlesMatch($0.title, title)
            }
            return pair.count == 1
        }
        guard visible.count == 1, matches.count == 1, let match = matches.first else {
            throw ToolFailure("Found \(app.localizedName ?? appQuery), but the legacy path could not prove a unique visible window match. The app remains in the background; try mac_computer_use action=screenshot with this app and an exact window_id to request native window pixels without AX tree or hit-test calls. Screen Recording is required; input still needs Accessibility and event-post permission.", .unsupported)
        }
        guard let processStart = processStartTime(app.processIdentifier) else {
            throw ToolFailure("Could not confirm the current run of \(app.localizedName ?? appQuery); no screenshot was captured.", .staleRef)
        }
        let quartzWindow = SkyLightWindowCapture.publicQuartzWindow(windowID: match.windowID,
                                                                     ownerPID: app.processIdentifier)
        return ScreenshotWindowTarget(pid: app.processIdentifier, processStart: processStart,
                                      appName: app.localizedName ?? appQuery, appQuery: appQuery,
                                      windowID: match.windowID, accessibilityWindowID: nil,
                                      windowRef: nil, element: nil,
                                      screenWindow: match, quartzWindow: quartzWindow,
                                      accessibilityMinimized: nil,
                                      title: screenshotWindowTitle(match.title),
                                      accessibilityTitle: nil, frame: match.frame)
    }

    private struct OnScreenQuartzWindow {
        let pid: pid_t
        let windowID: CGWindowID
        let title: String?
        let frame: CGRect
    }

    private func onScreenQuartzWindows() -> [OnScreenQuartzWindow] {
        guard let raw = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return raw.compactMap { item in
            guard let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let number = (item[kCGWindowNumber as String] as? NSNumber),
                  let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let alpha = (item[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha > 0.01,
                  (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  screenshotValidWindowFrame(frame) else { return nil }
            return OnScreenQuartzWindow(pid: pid, windowID: number.uint32Value,
                                        title: screenshotWindowTitle(item[kCGWindowName as String] as? String), frame: frame)
        }
    }

    private func screenshotShareableContent() throws -> SCShareableContent {
        try awaitCapture {
            // Include occluded and other-space windows for exact app targeting; capture still uses only the
            // selected desktop-independent SCWindow and never falls back to a display or desktop image.
            try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        }
    }

    private func captureBackgroundWindow(_ target: ScreenshotWindowTarget, topology: [DisplayGeometry],
                                         fullResolution: Bool,
                                         preference: BackgroundWindowCapturePreference) throws -> BackgroundWindowCapture {
        guard screenshotValidWindowFrame(target.frame) else {
            throw ToolFailure("The selected window has no usable frame, so it cannot be captured safely.", .unsupported)
        }
        if preference == .skyLight {
            return try captureSkyLightWindow(target, topology: topology, fullResolution: fullResolution)
        }

        switch try captureScreenCaptureKitWindow(target, topology: topology, fullResolution: fullResolution) {
        case .image(let image):
            return BackgroundWindowCapture(image: image, method: .screenCaptureKit,
                                           quartzWindow: target.quartzWindow)
        case .geometryMismatch(let reason):
            guard preference == .auto else {
                throw ToolFailure("\(reason) No screenshot or coordinate baseline was kept.", .unsupported)
            }
            return try captureSkyLightWindow(target, topology: topology, fullResolution: fullResolution)
        }
    }

    private func captureScreenCaptureKitWindow(_ target: ScreenshotWindowTarget,
                                              topology: [DisplayGeometry],
                                              fullResolution: Bool) throws -> ScreenCaptureKitWindowAttempt {
        let screenFrameIsFull = screenshotFramesMatch(target.screenWindow.frame, target.frame)
        if !screenFrameIsFull {
            // Stage Manager can expose a reduced SCWindow.frame while a content filter still resolves
            // the native window's full content bounds. Probe that public SCK geometry before falling back.
            guard target.accessibilityWindowID == target.windowID,
                  let initialQuartz = target.quartzWindow, initialQuartz.isPubliclyShareable,
                  let currentQuartz = SkyLightWindowCapture.publicQuartzWindow(windowID: target.windowID,
                                                                               ownerPID: target.pid),
                  currentQuartz.isPubliclyShareable,
                  currentQuartz.sharingState == initialQuartz.sharingState,
                  screenshotFramesMatch(currentQuartz.frame, initialQuartz.frame) else {
                return .geometryMismatch("ScreenCaptureKit exposes a reduced window without matching public Quartz sharing evidence.")
            }
            let currentContent = try screenshotShareableContent()
            let currentMatches = currentContent.windows.filter {
                $0.windowID == target.windowID && $0.owningApplication?.processID == target.pid
                    && screenshotFramesMatch($0.frame, target.screenWindow.frame)
            }
            guard currentMatches.count == 1 else {
                return .geometryMismatch("ScreenCaptureKit no longer exposes the same exact reduced window.")
            }
        }
        let display = topology.filter { displayIntersectionArea($0.bounds, target.frame) > 0 }
            .max(by: { displayIntersectionArea($0.bounds, target.frame) < displayIntersectionArea($1.bounds, target.frame) })
        if fullResolution && display == nil {
            if #unavailable(macOS 14.0) {
                throw ToolFailure("Could not determine the Retina scale for this offscreen window; retry with full_resolution:false.", .unsupported)
            }
        }
        guard !OperationPromptWindowPolicy.excludesCaptureWindow(
            bundleIdentifier: target.screenWindow.owningApplication?.bundleIdentifier) else {
            throw ToolFailure("MacControlHelper prompt windows are excluded from capture.", .unsupported)
        }
        let filter = SCContentFilter(desktopIndependentWindow: target.screenWindow)
        let pointPixelScale: CGFloat
        if #available(macOS 14.0, *) {
            let contentRect = filter.contentRect
            guard screenshotValidWindowFrame(contentRect),
                  abs(contentRect.width - target.frame.width) <= 1,
                  abs(contentRect.height - target.frame.height) <= 1 else {
                return .geometryMismatch("ScreenCaptureKit's window content bounds do not match the selected Accessibility window.")
            }
            pointPixelScale = CGFloat(filter.pointPixelScale)
            if !screenFrameIsFull {
                guard let independentScale = independentDisplayScale(for: target.frame, topology: topology),
                      abs(pointPixelScale - independentScale) <= 0.01 else {
                    return .geometryMismatch("ScreenCaptureKit's native pixel scale does not agree with the independent active-display scale.")
                }
            }
        } else {
            let scaleX = display.map { CGFloat($0.pixelWidth) / $0.bounds.width } ?? 1
            let scaleY = display.map { CGFloat($0.pixelHeight) / $0.bounds.height } ?? 1
            guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0,
                  abs(scaleX - scaleY) <= 0.01 else {
                throw ToolFailure("Could not determine a consistent pixel scale for the selected window.", .unsupported)
            }
            pointPixelScale = scaleX
        }
        guard pointPixelScale.isFinite, pointPixelScale > 0 else {
            throw ToolFailure("ScreenCaptureKit did not provide a valid pixel scale for the selected window.", .unsupported)
        }
        let outputScale = fullResolution ? pointPixelScale : 1
        // When SCWindow.frame is a thumbnail but the filter proves full AX bounds, ask SCK for the native
        // backing dimensions first. Only verified full pixels may be reduced to point-sized output.
        let captureScale = fullResolution || !screenFrameIsFull ? pointPixelScale : 1
        let captureWidthValue = ceil(target.frame.width * captureScale)
        let captureHeightValue = ceil(target.frame.height * captureScale)
        let outputWidthValue = ceil(target.frame.width * outputScale)
        let outputHeightValue = ceil(target.frame.height * outputScale)
        guard captureWidthValue.isFinite, captureHeightValue.isFinite,
              outputWidthValue.isFinite, outputHeightValue.isFinite,
              captureWidthValue > 0, captureHeightValue > 0,
              outputWidthValue > 0, outputHeightValue > 0,
              captureWidthValue <= 16_384, captureHeightValue <= 16_384,
              outputWidthValue <= 16_384, outputHeightValue <= 16_384,
              captureWidthValue * captureHeightValue <= 40_000_000,
              outputWidthValue * outputHeightValue <= 40_000_000 else {
            throw ToolFailure("The selected window is too large to capture safely.", .unsupported)
        }
        let captureWidth = Int(captureWidthValue)
        let captureHeight = Int(captureHeightValue)
        let outputWidth = Int(outputWidthValue)
        let outputHeight = Int(outputHeightValue)

        guard let processStart = processStartTime(target.pid),
              processStart.tv_sec == target.processStart.tv_sec,
              processStart.tv_usec == target.processStart.tv_usec else {
            throw ToolFailure("The target app quit or relaunched before ScreenCaptureKit could capture its selected window; no image was returned.", .staleScreenshot)
        }
        let image = try awaitCapture { () async throws -> CGImage in
            if #available(macOS 26.0, *), fullResolution {
                let configuration = SCScreenshotConfiguration()
                configuration.showsCursor = false
                configuration.ignoreClipping = true
                configuration.ignoreShadows = true
                configuration.dynamicRange = .sdr
                let output: SCScreenshotOutput = try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<SCScreenshotOutput, Error>) in
                    SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration) { output, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let output {
                            continuation.resume(returning: output)
                        } else {
                            continuation.resume(throwing: ToolFailure("ScreenCaptureKit returned no screenshot output.", .unsupported))
                        }
                    }
                }
                guard let nativeImage = output.sdrImage else {
                    throw ToolFailure("ScreenCaptureKit did not return a native SDR window image; no screenshot or coordinate baseline was kept.", .unsupported)
                }
                return nativeImage
            }
            let configuration = SCStreamConfiguration()
            configuration.width = captureWidth
            configuration.height = captureHeight
            configuration.showsCursor = false
            configuration.captureResolution = .best
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreGlobalClipSingleWindow = true
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: configuration)
        }
        guard image.width > 0, image.height > 0,
              image.width <= 16_384, image.height <= 16_384,
              image.width <= 40_000_000 / image.height else {
            throw ToolFailure("ScreenCaptureKit returned an invalid or oversized window image.", .unsupported)
        }
        guard image.width == captureWidth, image.height == captureHeight else {
            return .geometryMismatch("ScreenCaptureKit returned a reduced or mismatched window image (\(image.width) x \(image.height)); the expected full Accessibility window is \(captureWidth) x \(captureHeight).")
        }
        if captureWidth != outputWidth || captureHeight != outputHeight {
            guard let resized = resizeWindowImage(image, width: outputWidth, height: outputHeight) else {
                throw ToolFailure("The verified ScreenCaptureKit window image could not be resized safely.", .internalError)
            }
            return .image(resized)
        }
        return .image(image)
    }

    private func captureSkyLightWindow(_ target: ScreenshotWindowTarget, topology: [DisplayGeometry],
                                       fullResolution: Bool) throws -> BackgroundWindowCapture {
        guard target.element != nil,
              target.accessibilityWindowID == target.windowID,
              target.accessibilityMinimized == false,
              NSRunningApplication(processIdentifier: target.pid)?.isHidden == false else {
            throw ToolFailure("SkyLight capture requires the exact current AX window identity, a non-hidden app, a non-minimized window, and public sharing permission.", .unsupported)
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw ToolFailure("Screen Recording permission is missing. \(PermissionHint.screenRecording)", .permissionDenied)
        }
        guard let currentQuartz = SkyLightWindowCapture.publicQuartzWindow(windowID: target.windowID,
                                                                           ownerPID: target.pid),
              currentQuartz.isEligibleForPrivateCapture else {
            throw ToolFailure("Quartz no longer confirms public sharing for the exact selected window; no screenshot was captured.", .unsupported)
        }
        if let initialQuartz = target.quartzWindow {
            guard initialQuartz.isEligibleForPrivateCapture else {
                throw ToolFailure("Quartz marked the selected window as excluded, non-shareable, or secure; no private capture was attempted.", .unsupported)
            }
            guard currentQuartz.sharingState == initialQuartz.sharingState,
                  currentQuartz.layer == initialQuartz.layer,
                  abs(currentQuartz.alpha - initialQuartz.alpha) <= 0.01,
                  screenshotFramesMatch(currentQuartz.frame, initialQuartz.frame) else {
                throw ToolFailure("Quartz window metadata changed before the private capture; no screenshot was captured.", .staleScreenshot)
            }
        }
        let currentContent = try screenshotShareableContent()
        let currentScreenWindows = currentContent.windows.filter {
            $0.windowID == target.windowID && $0.owningApplication?.processID == target.pid
        }
        guard currentScreenWindows.count == 1, let currentScreenWindow = currentScreenWindows.first,
              screenshotFramesMatch(currentScreenWindow.frame, target.screenWindow.frame),
              screenshotWindowTitlesMatch(currentScreenWindow.title, target.screenWindow.title) else {
            throw ToolFailure("ScreenCaptureKit no longer exposes the exact selected shareable window; no screenshot was captured.", .staleScreenshot)
        }
        guard let processStart = processStartTime(target.pid),
              processStart.tv_sec == target.processStart.tv_sec,
              processStart.tv_usec == target.processStart.tv_usec else {
            throw ToolFailure("The target app quit or relaunched before SkyLight could capture its selected window; no image was returned.", .staleScreenshot)
        }
        guard let displayScale = independentDisplayScale(for: target.frame, topology: topology),
              let expectedRawSize = SkyLightWindowCapture.expectedRawSize(windowFrame: target.frame,
                                                                         displayScale: displayScale) else {
            throw ToolFailure("Could not prove a bounded full-window pixel size from the AX frame and active display scale.", .unsupported)
        }
        guard let currentApp = NSRunningApplication(processIdentifier: target.pid),
              !currentApp.isHidden,
              let currentElement = target.element,
              boolState(currentElement, kAXMinimizedAttribute) == false else {
            throw ToolFailure("The target app became hidden or its AX window became minimized before private capture; no image was returned.", .unsupported)
        }
        guard SkyLightWindowCapture.nativeWindowID(for: currentElement) == target.windowID,
              let currentStart = processStartTime(target.pid),
              currentStart.tv_sec == target.processStart.tv_sec,
              currentStart.tv_usec == target.processStart.tv_usec else {
            throw ToolFailure("The target app or native AX window identity changed before private capture; take a fresh screenshot.", .staleScreenshot)
        }
        guard let rawImage = SkyLightWindowCapture.capture(windowID: target.windowID, ownerPID: target.pid) else {
            throw ToolFailure("SkyLight did not return a full-window backing image for the selected window.", .unsupported)
        }
        guard let outputSize = SkyLightWindowCapture.verifiedOutputSize(rawWidth: rawImage.width,
                                                                        rawHeight: rawImage.height,
                                                                        windowFrame: target.frame,
                                                                        displayScale: displayScale,
                                                                        fullResolution: fullResolution) else {
            throw ToolFailure("SkyLight returned \(rawImage.width) x \(rawImage.height) pixels, which do not prove the full AX window at display scale (expected \(expectedRawSize.width) x \(expectedRawSize.height)); no screenshot was returned.", .unsupported)
        }
        let image: CGImage
        if outputSize.width == rawImage.width && outputSize.height == rawImage.height {
            image = rawImage
        } else {
            guard let resized = resizeWindowImage(rawImage, width: outputSize.width, height: outputSize.height) else {
                throw ToolFailure("The verified SkyLight window image could not be resized safely.", .internalError)
            }
            image = resized
        }
        return BackgroundWindowCapture(image: image, method: .skyLight, quartzWindow: currentQuartz)
    }

    private func independentDisplayScale(for frame: CGRect, topology: [DisplayGeometry]) -> CGFloat? {
        let intersecting = topology.compactMap { display -> (display: DisplayGeometry, area: CGFloat, scaleX: CGFloat, scaleY: CGFloat)? in
            let area = displayIntersectionArea(display.bounds, frame)
            guard area > 0, display.bounds.width > 0, display.bounds.height > 0 else { return nil }
            var candidates: [CGFloat] = []
            if let backingScale = display.backingScaleFactor,
               backingScale.isFinite, backingScale > 0 {
                candidates.append(backingScale)
            }
            if display.modePixelWidth > 0, display.modePixelHeight > 0 {
                let normalizedRotation = abs(display.rotation).truncatingRemainder(dividingBy: 180)
                let swapsAxes = abs(normalizedRotation - 90) <= 0.01
                let modeWidth = swapsAxes ? display.modePixelHeight : display.modePixelWidth
                let modeHeight = swapsAxes ? display.modePixelWidth : display.modePixelHeight
                let modeScaleX = CGFloat(modeWidth) / display.bounds.width
                let modeScaleY = CGFloat(modeHeight) / display.bounds.height
                guard modeScaleX.isFinite, modeScaleY.isFinite, modeScaleX > 0, modeScaleY > 0,
                      abs(modeScaleX - modeScaleY) <= 0.01 else { return nil }
                candidates.append(modeScaleX)
            }
            guard let scale = candidates.first,
                  candidates.allSatisfy({ abs($0 - scale) <= 0.01 }) else { return nil }
            return (display, area, scale, scale)
        }.sorted { $0.area > $1.area }
        guard let selected = intersecting.first else { return nil }
        if intersecting.count > 1, abs(intersecting[0].area - intersecting[1].area) <= 1,
           abs(intersecting[0].scaleX - intersecting[1].scaleX) > 0.01 {
            return nil
        }
        return selected.scaleX
    }

    private func resizeWindowImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              width <= 40_000_000 / height,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private func validateBackgroundWindow(_ target: ScreenshotWindowTarget,
                                          topology: [DisplayGeometry]) throws -> AXRef? {
        guard displayGeometryList() == topology else {
            throw ToolFailure("The display topology changed during capture; take another screenshot before using coordinates.", .staleScreenshot)
        }
        guard let processStart = processStartTime(target.pid),
              processStart.tv_sec == target.processStart.tv_sec,
              processStart.tv_usec == target.processStart.tv_usec else {
            throw ToolFailure("The target app quit or relaunched during capture; take another screenshot.", .staleScreenshot)
        }
        let requiresPrivateChecks = target.captureMethod == .skyLight
        if requiresPrivateChecks {
            guard target.accessibilityWindowID == target.windowID,
                  target.accessibilityMinimized == false,
                  NSRunningApplication(processIdentifier: target.pid)?.isHidden == false,
                  let capturedQuartz = target.quartzWindow,
                  capturedQuartz.isEligibleForPrivateCapture,
                  let currentQuartz = SkyLightWindowCapture.publicQuartzWindow(windowID: target.windowID,
                                                                               ownerPID: target.pid),
                  currentQuartz.isEligibleForPrivateCapture,
                  currentQuartz.sharingState == capturedQuartz.sharingState,
                  screenshotFramesMatch(currentQuartz.frame, capturedQuartz.frame) else {
                throw ToolFailure("The selected window no longer has the same exact AX identity and public capture permission; no coordinate baseline was kept.", .staleScreenshot)
            }
        }
        let ref: AXRef?
        if let element = target.element, let windowRef = target.windowRef {
            let resolved = try resolveRef(["window": windowRef, "app": target.appQuery],
                                          key: "window", outcome: "no background input was sent")
            guard resolved.pid == target.pid, resolved.role == kAXWindowRole, CFEqual(resolved.element, element),
                  let axFrame = frame(of: resolved.element), screenshotFramesMatch(axFrame, target.frame),
                  target.accessibilityWindowID == nil
                    || SkyLightWindowCapture.nativeWindowID(for: resolved.element) == target.accessibilityWindowID,
                  !requiresPrivateChecks || boolState(resolved.element, kAXMinimizedAttribute) == false,
                  screenshotWindowTitlesMatch(target.accessibilityTitle,
                                              attribute(resolved.element, kAXTitleAttribute as CFString) as? String) else {
                throw ToolFailure("The selected AX window moved or changed during capture; take another screenshot.", .staleScreenshot)
            }
            let appElement = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
            let discovery = discoverWindows(appElement)
            guard discovery.stoppedBy == nil else {
                throw ToolFailure("Accessibility could not revalidate a unique app window after capture; no coordinate baseline was kept.", .staleScreenshot)
            }
            let matchingAX = discovery.windows.filter {
                guard let candidateFrame = frame(of: $0), screenshotFramesMatch(candidateFrame, target.frame) else { return false }
                if let expectedWindowID = target.accessibilityWindowID,
                   SkyLightWindowCapture.nativeWindowID(for: $0) != expectedWindowID { return false }
                return screenshotWindowTitlesMatch(attribute($0, kAXTitleAttribute as CFString) as? String,
                                                   target.accessibilityTitle)
            }
            guard matchingAX.count == 1, let currentAX = matchingAX.first, CFEqual(currentAX, resolved.element) else {
                throw ToolFailure("The selected AX window is no longer the unique window with this title and full frame; no coordinate baseline was kept.", .staleScreenshot)
            }
            ref = resolved
        } else {
            guard target.element == nil, target.windowRef == nil else {
                throw ToolFailure("The captured window has incomplete Accessibility identity; no background input was sent.", .staleScreenshot)
            }
            let visible = onScreenQuartzWindows().filter {
                $0.pid == target.pid && $0.windowID == target.windowID
                    && screenshotFramesMatch($0.frame, target.frame)
                    && screenshotWindowTitlesMatch($0.title, target.title)
            }
            guard visible.count == 1 else {
                throw ToolFailure("The captured custom window is no longer the same unique visible window; no background input was sent.", .staleScreenshot)
            }
            ref = nil
        }
        let content = try screenshotShareableContent()
        let sameID = content.windows.filter { $0.windowID == target.windowID }
        let sameOwner = sameID.filter { $0.owningApplication?.processID == target.pid }
        let sameFrame = sameOwner.filter { screenshotFramesMatch($0.frame, target.screenWindow.frame) }
        let sameTitle = sameFrame.filter { screenshotWindowTitlesMatch($0.title, target.title) }
        guard sameTitle.count == 1 else {
            throw ToolFailure("The selected window could not be revalidated after capture (SC window ID: \(sameID.count > 0 ? "present" : "missing"), owner PID: \(sameOwner.count > 0 ? "matched" : "changed"), full frame: \(sameFrame.count > 0 ? "matched" : "changed"), title: \(sameTitle.count == 1 ? "matched" : "changed or ambiguous")). No coordinate baseline was kept; capture the window again.", .staleScreenshot)
        }
        if target.element == nil {
            let visible = onScreenQuartzWindows().filter {
                $0.pid == target.pid && $0.windowID == target.windowID
                    && screenshotFramesMatch($0.frame, target.frame)
                    && screenshotWindowTitlesMatch($0.title, target.title)
            }
            guard visible.count == 1 else {
                throw ToolFailure("The selected custom window is no longer uniquely visible in the public window-server list; no input was sent.", .staleScreenshot)
            }
        }
        return ref
    }

    private func validateScreenshotID(_ args: [String: Any], required: Bool) throws {
        guard let capture = lastCapture else {
            throw ToolFailure("Call mac_screenshot or mac_screenshot_markup before background mouse input.", .staleScreenshot)
        }
        guard let raw = args["screenshot_id"] else {
            if required {
                throw ToolFailure("background:true with method=mouse requires screenshot_id from the latest mac_screenshot or mac_screenshot_markup result.", .staleScreenshot)
            }
            return
        }
        guard let screenshotID = raw as? String, !screenshotID.isEmpty else {
            throw ToolFailure("screenshot_id must be the opaque string returned by the latest screenshot.")
        }
        guard screenshotID == capture.screenshotID else {
            throw ToolFailure("screenshot_id does not match the latest successful screenshot; no input was sent. Capture the target window again.", .staleScreenshot)
        }
    }

    private func backgroundInputWindow(_ args: [String: Any], requireScreenshotID: Bool,
                                       forSkyLightInput: Bool = false,
                                       policyTool: String)
        throws -> (target: NSRunningApplication, window: ScreenshotWindowTarget) {
        guard try backgroundFlag(args) else {
            throw ToolFailure("Background window input requires background:true.")
        }
        guard let appQuery = args["app"] as? String,
              !appQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolFailure("background:true requires app to name one running app.", .appNotFound)
        }
        if forSkyLightInput {
            try validateScreenshotID(args, required: true)
            guard let capture = lastCapture, case .window = capture.coordinates else {
                throw ToolFailure("SkyLight background input requires the exact latest window screenshot; no input was sent.", .staleScreenshot)
            }
        }
        let policyState = AppAccessPolicyStore.load()
        let target: NSRunningApplication
        if case .legacy = policyState {
            do {
                guard let resolved = try targetApp(args) else {
                    throw ToolFailure("background:true requires app to name one running app.", .appNotFound)
                }
                target = resolved
            } catch let failure as ToolFailure where forSkyLightInput && failure.kind == .appNotFound {
                throw ToolFailure("The named app does not match a running owner for the exact latest window screenshot; capture that app again before input.", .staleScreenshot)
            }
        } else {
            if !forSkyLightInput { try validateScreenshotID(args, required: requireScreenshotID) }
            guard let capture = lastCapture, case .window(let capturedWindow, _) = capture.coordinates,
                  let resolved = try nativeInputTarget(
                    args, tool: policyTool, background: true, consumesScreenshotBaseline: true,
                    policyState: policyState, capturedWindow: capturedWindow) else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            target = resolved
        }
        if !forSkyLightInput { try validateScreenshotID(args, required: requireScreenshotID) }
        guard let capture = lastCapture, case .window(let window, let topology) = capture.coordinates else {
            throw ToolFailure("background:true requires the latest screenshot to be one app window; no global pointer event was sent.", .staleScreenshot)
        }
        guard target.processIdentifier == window.pid else {
            throw ToolFailure("background:true app must match the owner of the latest window screenshot; no input was sent.", .staleScreenshot)
        }
        try requireAccessibility()
        try requireUnlocked()
        try requireCurtainOff("background window input")
        _ = try validateBackgroundWindow(window, topology: topology)
        return (target, window)
    }

    // Shared with background keyboard tools. It validates a named app and the exact screenshot before a
    // caller targets the captured window, without activating the app or posting any event itself.
    private func visualInputWindow(_ args: [String: Any], forSkyLightInput: Bool = false,
                                   policyTool: String) throws
        -> (target: NSRunningApplication, window: ScreenshotWindowTarget) {
        try backgroundInputWindow(args, requireScreenshotID: true, forSkyLightInput: forSkyLightInput,
                                  policyTool: policyTool)
    }

    private func visualMouseAuthorizationEntry(target: NSRunningApplication,
                                               window: ScreenshotWindowTarget) -> VisualMouseAuthorizationEntry? {
        guard let capture = lastCapture,
              case .window(let capturedWindow, _) = capture.coordinates,
              capturedWindow.pid == window.pid,
              capturedWindow.windowID == window.windowID,
              capturedWindow.processStart.tv_sec == window.processStart.tv_sec,
              capturedWindow.processStart.tv_usec == window.processStart.tv_usec else { return nil }

        let identity = target.bundleIdentifier.flatMap { bundleIdentifier -> AppAccessPolicyAXProcessIdentity? in
            guard AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else { return nil }
            return AppAccessPolicyAXProcessIdentity(
                pid: Int32(target.processIdentifier),
                processStartSeconds: Int64(window.processStart.tv_sec),
                processStartMicroseconds: window.processStart.tv_usec,
                bundleIdentifier: bundleIdentifier)
        }
        return VisualMouseAuthorizationEntry(screenshotID: capture.screenshotID,
                                             windowID: window.windowID,
                                             targetIdentity: identity)
    }

    private func skyLightInputTarget(_ args: [String: Any], requireKeyboardRoute: Bool,
                                     policyTool: String) throws ->
        (target: NSRunningApplication, window: ScreenshotWindowTarget, capture: CaptureSize,
         foreground: NSRunningApplication, focusedWindow: AXUIElement?, responder: AXUIElement?,
         keyWindowConfirmed: Bool) {
        let (target, window) = try visualInputWindow(args, forSkyLightInput: true, policyTool: policyTool)
        let route = requireKeyboardRoute ? try visualKeyboardRoute(target, window) : nil
        guard let capture = lastCapture, capture.screenshotID == (args["screenshot_id"] as? String),
              case .window = capture.coordinates else {
            throw ToolFailure("SkyLight input requires the exact latest background-window screenshot; no input was sent.", .staleScreenshot)
        }
        let currentForeground = try validateSkyLightInputContext(target, window: window, capture: capture)
        guard route == nil || currentForeground.processIdentifier == route?.foregroundApp.processIdentifier else {
            throw ToolFailure("The foreground app changed while SkyLight input was being prepared; no input was sent.", .staleScreenshot)
        }
        return (target, window, capture, currentForeground, route?.window, route?.focusedElement,
                route?.keyWindowConfirmed ?? false)
    }

    private func validateSkyLightInputContext(_ target: NSRunningApplication, window: ScreenshotWindowTarget,
                                              capture: CaptureSize) throws -> NSRunningApplication {
        try requireAccessibility()
        try requireUnlocked()
        try requireCurtainOff("SkyLight background input")
        try SkyLightInputSPI.shared.requirePostEventAccess()
        guard let capturedForegroundPID = capture.focusedPID,
              let capturedForegroundStart = capture.focusedProcessStart,
              let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
              foreground.processIdentifier != target.processIdentifier,
              foreground.processIdentifier == capturedForegroundPID,
              let liveForegroundStart = processStartTime(capturedForegroundPID),
              liveForegroundStart.tv_sec == capturedForegroundStart.tv_sec,
              liveForegroundStart.tv_usec == capturedForegroundStart.tv_usec else {
            throw ToolFailure("The foreground app is unknown, changed since the screenshot, or is the named target; SkyLight input was not sent.", .staleScreenshot)
        }
        guard !target.isTerminated,
              let liveTarget = NSRunningApplication(processIdentifier: target.processIdentifier),
              !liveTarget.isTerminated, !liveTarget.isHidden,
              let targetStart = processStartTime(target.processIdentifier),
              targetStart.tv_sec == window.processStart.tv_sec,
              targetStart.tv_usec == window.processStart.tv_usec,
              window.accessibilityMinimized == false else {
            throw ToolFailure("The captured target is terminated, hidden, minimized, or its state cannot be confirmed; no SkyLight input was sent.", .staleScreenshot)
        }
        guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: liveTarget.bundleIdentifier) else {
            throw ToolFailure("SkyLight input is disabled for a system authentication process.", .unsupported)
        }
        let capturedQuartz = window.quartzWindow
        guard let currentQuartz = SkyLightWindowCapture.publicQuartzWindow(windowID: window.windowID,
                                                                            ownerPID: target.processIdentifier),
              currentQuartz.windowID == window.windowID,
              currentQuartz.ownerPID == target.processIdentifier,
              currentQuartz.isEligibleForPrivateCapture,
              (window.accessibilityWindowID == nil || window.accessibilityWindowID == window.windowID),
              capturedQuartz.map({
                  $0.windowID == currentQuartz.windowID && $0.ownerPID == currentQuartz.ownerPID
                      && currentQuartz.sharingState == $0.sharingState && currentQuartz.layer == $0.layer
                      && abs(currentQuartz.alpha - $0.alpha) <= 0.01
                      && screenshotFramesMatch(currentQuartz.frame, $0.frame)
              }) ?? screenshotFramesMatch(currentQuartz.frame, window.frame) else {
            throw ToolFailure("Quartz no longer confirms the same publicly shareable window and owner; no SkyLight input was sent.", .staleScreenshot)
        }
        guard let topology = windowTopology(capture) else {
            throw ToolFailure("SkyLight input requires a window screenshot; no input was sent.", .staleScreenshot)
        }
        _ = try validateBackgroundWindow(window, topology: topology)
        try requireSkyLightWindowIdentityNotProtected(target, window: window)
        return foreground
    }

    private func windowTopology(_ capture: CaptureSize) -> [DisplayGeometry]? {
        guard case .window(_, let topology) = capture.coordinates else { return nil }
        return topology
    }

    private func requireSkyLightWindowIdentityNotProtected(_ target: NSRunningApplication,
                                                           window: ScreenshotWindowTarget) throws {
        guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
            throw ToolFailure("SkyLight input is disabled for a system authentication process.", .unsupported)
        }
        guard let element = window.element else { return }
        let roleRead = readWindowRole(element)
        guard roleRead.1 == .success, let role = roleRead.0 else {
            throw ToolFailure("Accessibility could not confirm the captured window role; no SkyLight input was sent.", .appUnresponsive)
        }
        var rawSubrole: CFTypeRef?
        let subroleError = timedOut { AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &rawSubrole) }.error
        let subrole: String?
        switch subroleError {
        case .success:
            guard let value = rawSubrole as? String else {
                throw ToolFailure("Accessibility returned an unreadable window subrole; no SkyLight input was sent.", .appUnresponsive)
            }
            subrole = value
        case .noValue, .attributeUnsupported:
            subrole = nil
        default:
            throw ToolFailure("Accessibility could not confirm the captured window subrole; no SkyLight input was sent.", .appUnresponsive)
        }
        if SkyLightInputPolicy.isProtectedAXRole(role: role, subrole: subrole) {
            throw ToolFailure("SkyLight input is disabled for a protected system dialog.", .unsupported)
        }
    }

    private func requireSkyLightClickPointNotProtected(_ target: NSRunningApplication,
                                                       window: ScreenshotWindowTarget,
                                                       screenPoint: CGPoint,
                                                       capture: CaptureSize) throws {
        try requireSkyLightWindowIdentityNotProtected(target, window: window)
        guard let windowElement = window.element else { return }
        guard let topology = windowTopology(capture) else {
            throw ToolFailure("SkyLight click requires the exact captured window topology; no input was sent.", .staleScreenshot)
        }
        try revalidateSkyLightClickWindow(target, window: window, windowElement: windowElement,
                                          capture: capture, topology: topology)
        let appElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        var hitElement: AXUIElement?
        let hitError = AXUIElementCopyElementAtPosition(appElement, Float(screenPoint.x), Float(screenPoint.y), &hitElement)
        if hitError == .apiDisabled {
            throw ToolFailure("Accessibility permission is missing. \(PermissionHint.accessibility)", .permissionDenied)
        }
        if hitError == .cannotComplete {
            throw ToolFailure("The target app did not answer the screenshot-point AX check; no SkyLight click was sent.", .appUnresponsive)
        }
        if hitError != .success && hitError != .noValue && hitError != .attributeUnsupported {
            throw ToolFailure("Accessibility could not determine the screenshot-point control; no SkyLight click was sent.", .appUnresponsive)
        }
        if hitError == .success, let hitElement,
           isPreciseSkyLightClickHit(hitElement, target: target, window: window,
                                    windowElement: windowElement, screenPoint: screenPoint) {
            try requireSkyLightClickElementNotProtected(hitElement, target: target, window: window,
                                                       windowElement: windowElement, screenPoint: screenPoint)
            return
        }

        // App-wide hit testing can return a foreground/root element or a coarse node without useful geometry.
        // Reprove the exact captured AX window first, then inspect only that window's descendants.
        try revalidateSkyLightClickWindow(target, window: window, windowElement: windowElement,
                                          capture: capture, topology: topology)
        if let localHit = try skyLightAXElementAtPoint(windowElement, target: target, window: window,
                                                      screenPoint: screenPoint) {
            try requireSkyLightClickElementNotProtected(localHit, target: target, window: window,
                                                        windowElement: windowElement, screenPoint: screenPoint)
        }
    }

    private func isPreciseSkyLightClickHit(_ element: AXUIElement, target: NSRunningApplication,
                                           window: ScreenshotWindowTarget, windowElement: AXUIElement,
                                           screenPoint: CGPoint) -> Bool {
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(element, &hitPID) == .success,
              hitPID == target.processIdentifier,
              elementIsWithinWindow(element, windowElement),
              let hitFrame = frame(of: element), screenshotValidWindowFrame(hitFrame),
              hitFrame.intersection(window.frame).contains(screenPoint),
              let role = attribute(element, kAXRoleAttribute as CFString) as? String,
              !role.isEmpty else { return false }
        if role == kAXWindowRole as String || role == "AXApplication" { return false }
        if role == "AXGroup", screenshotFramesMatch(hitFrame, window.frame) { return false }
        return true
    }

    private func revalidateSkyLightClickWindow(_ target: NSRunningApplication,
                                               window: ScreenshotWindowTarget,
                                               windowElement: AXUIElement,
                                               capture: CaptureSize,
                                               topology: [DisplayGeometry]) throws {
        _ = try validateSkyLightInputContext(target, window: window, capture: capture)
        guard let current = try validateBackgroundWindow(window, topology: topology),
              CFEqual(current.element, windowElement),
              let currentFrame = frame(of: current.element),
              screenshotFramesMatch(currentFrame, window.frame) else {
            throw ToolFailure("The exact screenshot window or its AX frame changed during point resolution; no SkyLight click was sent.", .staleScreenshot)
        }
    }

    private func skyLightAXElementAtPoint(_ windowElement: AXUIElement, target: NSRunningApplication,
                                          window: ScreenshotWindowTarget,
                                          screenPoint: CGPoint) throws -> AXUIElement? {
        struct Candidate {
            let element: AXUIElement
            let depth: Int
            let ancestors: [AXUIElement]
        }
        let nodeLimit = 240
        let depthLimit = 32
        let timeLimit: TimeInterval = 0.8
        let deadline = Date().addingTimeInterval(timeLimit)
        AXUIElementSetMessagingTimeout(windowElement, 0.25)
        var stack: [(element: AXUIElement, depth: Int, ancestors: [AXUIElement])] = [(windowElement, 0, [])]
        var candidates: [Candidate] = []
        var visited = 0

        while let node = stack.popLast() {
            guard visited < nodeLimit, Date() <= deadline else {
                throw ToolFailure("The selected window's AX point search exceeded its bounded limit; no SkyLight click was sent.", .appUnresponsive)
            }
            visited += 1
            AXUIElementSetMessagingTimeout(node.element, 0.25)
            if node.depth > 0, let nodeFrame = frame(of: node.element), screenshotValidWindowFrame(nodeFrame),
               nodeFrame.contains(screenPoint) {
                guard nodeFrame.intersection(window.frame).contains(screenPoint) else {
                    throw ToolFailure("The selected window's AX point geometry conflicts with the captured frame; no SkyLight click was sent.", .staleScreenshot)
                }
                var pid: pid_t = 0
                guard AXUIElementGetPid(node.element, &pid) == .success else {
                    throw ToolFailure("Accessibility could not confirm ownership of the screenshot-point node; no SkyLight click was sent.", .appUnresponsive)
                }
                guard pid == target.processIdentifier else {
                    throw ToolFailure("The selected window's AX point tree contains a foreign-process node; no SkyLight click was sent.", .staleScreenshot)
                }
                if let index = candidates.firstIndex(where: { CFEqual($0.element, node.element) }) {
                    if node.depth > candidates[index].depth {
                        candidates[index] = Candidate(element: node.element, depth: node.depth,
                                                      ancestors: node.ancestors)
                    }
                } else {
                    candidates.append(Candidate(element: node.element, depth: node.depth,
                                                ancestors: node.ancestors))
                }
            }
            guard node.depth < depthLimit else { continue }
            var rawChildren: CFTypeRef?
            let childrenError = timedOut {
                AXUIElementCopyAttributeValue(node.element, kAXChildrenAttribute as CFString, &rawChildren)
            }.error
            switch childrenError {
            case .success:
                guard let children = rawChildren as? [AXUIElement] else {
                    throw ToolFailure("Accessibility returned an unreadable child list during screenshot-point resolution; no SkyLight click was sent.", .appUnresponsive)
                }
                let childAncestors = node.ancestors + [node.element]
                for child in children.reversed() {
                    stack.append((child, node.depth + 1, childAncestors))
                }
            case .noValue, .attributeUnsupported:
                continue
            case .apiDisabled:
                throw ToolFailure("Accessibility permission is missing. \(PermissionHint.accessibility)", .permissionDenied)
            default:
                throw ToolFailure("The selected window's AX point tree could not be confirmed; no SkyLight click was sent.", .appUnresponsive)
            }
        }
        guard let deepest = candidates.map(\.depth).max() else { return nil }
        let matches = candidates.filter { $0.depth == deepest }
        guard matches.count == 1, let match = matches.first,
              candidates.allSatisfy({ candidate in
                  candidate.depth == deepest || match.ancestors.contains(where: { CFEqual($0, candidate.element) })
                      || CFEqual(match.element, candidate.element)
              }) else {
            throw ToolFailure("The selected-window AX hit is on multiple overlapping branches at the screenshot point; no SkyLight click was sent.", .staleScreenshot)
        }
        return match.element
    }

    private func requireSkyLightClickElementNotProtected(_ hitElement: AXUIElement,
                                                          target: NSRunningApplication,
                                                          window: ScreenshotWindowTarget,
                                                          windowElement: AXUIElement,
                                                          screenPoint: CGPoint) throws {
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hitElement, &hitPID) == .success,
              hitPID == target.processIdentifier,
              elementIsWithinWindow(hitElement, windowElement),
              let hitFrame = frame(of: hitElement), screenshotValidWindowFrame(hitFrame),
              hitFrame.intersection(window.frame).contains(screenPoint) else {
            throw ToolFailure("The resolved AX point does not belong to the exact screenshot window and point; no SkyLight click was sent.", .staleScreenshot)
        }
        var current = hitElement
        for _ in 0..<64 {
            let roleRead = readWindowRole(current)
            guard roleRead.1 == .success, let role = roleRead.0 else {
                throw ToolFailure("Accessibility could not confirm the screenshot-point control role; no SkyLight click was sent.", .appUnresponsive)
            }
            var rawSubrole: CFTypeRef?
            let subroleError = timedOut { AXUIElementCopyAttributeValue(current, kAXSubroleAttribute as CFString, &rawSubrole) }.error
            let subrole: String?
            switch subroleError {
            case .success:
                guard let value = rawSubrole as? String else {
                    throw ToolFailure("Accessibility returned an unreadable control subrole; no SkyLight click was sent.", .appUnresponsive)
                }
                subrole = value
            case .noValue, .attributeUnsupported:
                subrole = nil
            default:
                throw ToolFailure("Accessibility could not confirm a control subrole that may mark secure input; no SkyLight click was sent.", .appUnresponsive)
            }
            if SkyLightInputPolicy.isProtectedAXRole(role: role, subrole: subrole) {
                throw ToolFailure("The screenshot point targets a secure or protected system control; SkyLight click was refused.", .unsupported)
            }
            if backgroundTextRoles.contains(role) {
                guard let secure = secureState(current, role: role) else {
                    throw ToolFailure("Accessibility could not confirm the screenshot-point text control's password status; no SkyLight click was sent.", .appUnresponsive)
                }
                guard !secure else {
                    throw ToolFailure("The screenshot point targets a password field; SkyLight click was refused.", .unsupported)
                }
            }
            if CFEqual(current, windowElement) { return }
            guard let parent = elementAttribute(current, kAXParentAttribute as CFString),
                  !CFEqual(parent, current) else { break }
            current = parent
        }
        throw ToolFailure("The screenshot-point control could not be proven to belong to the captured window; no SkyLight click was sent.", .staleScreenshot)
    }

    private func displayIntersectionArea(_ display: CGRect, _ window: CGRect) -> CGFloat {
        let intersection = display.intersection(window)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    // Displays in use, main display first, then by position; a display that mirrors another is left out.
    private func displayList() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let main = CGMainDisplayID()
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.sorted { a, b in
            if (a == main) != (b == main) { return a == main }
            let fa = CGDisplayBounds(a), fb = CGDisplayBounds(b)
            return (fa.minX, fa.minY) < (fb.minX, fb.minY)
        }
    }

    private func displayGeometryList(_ ids: [CGDirectDisplayID]? = nil) -> [DisplayGeometry] {
        (ids ?? displayList()).map { id in
            let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
            let screenScale = NSScreen.screens.first {
                ($0.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value == id
            }?.backingScaleFactor
            let mode = CGDisplayCopyDisplayMode(id)
            return DisplayGeometry(id: id, bounds: CGDisplayBounds(id), pixelWidth: Int(CGDisplayPixelsWide(id)),
                                   pixelHeight: Int(CGDisplayPixelsHigh(id)),
                                   modePixelWidth: mode?.pixelWidth ?? 0, modePixelHeight: mode?.pixelHeight ?? 0,
                                   backingScaleFactor: screenScale, rotation: CGDisplayRotation(id))
        }
    }

    private func captureMainDisplay() throws -> (NSBitmapImageRep, Data) {
        let image = try awaitCapture { () async throws -> CGImage in
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                    ?? content.displays.first else {
                throw ToolFailure("No display is available for a screenshot.", .setup)
            }
            let promptWindows = OperationPromptWindowPolicy.excludedWindows(from: content.windows) {
                $0.owningApplication?.bundleIdentifier
            }
            let mode = CGDisplayCopyDisplayMode(display.displayID)
            let pixelWidth = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(display.displayID))
            let pixelHeight = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(display.displayID))
            guard pixelWidth > 0, pixelHeight > 0 else {
                throw ToolFailure("The main display's native pixel dimensions are unavailable; no screenshot was captured.", .setup)
            }
            let configuration = SCStreamConfiguration()
            configuration.width = pixelWidth
            configuration.height = pixelHeight
            configuration.showsCursor = false
            return try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: promptWindows),
                configuration: configuration)
        }
        let representation = NSBitmapImageRep(cgImage: image)
        guard let data = representation.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw ToolFailure("The screenshot could not be encoded.", .internalError)
        }
        return (representation, data)
    }

    // Captures a display with ScreenCaptureKit, leaving out MacControl.app's curtain panels, at full resolution
    // or at the display's size in points. Under the curtain, an image that still shows only the curtain, or a
    // curtain that changed during the capture, is refused rather than returned.
    private func captureLeavingOutCurtain(_ id: CGDirectDisplayID, fullResolution: Bool,
                                          curtain: CurtainPhase) throws -> (NSBitmapImageRep, Data) {
        let level = Int(CGWindowLevelForKey(.screenSaverWindow))
        let result = try awaitCapture { () async throws -> (CGImage, Int) in
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw ToolFailure("The display went away during the capture; check mac_status displays.", .internalError)
            }
            let panels = content.windows.filter {
                $0.owningApplication?.bundleIdentifier == curtainAppBundleID && $0.windowLayer == level
            }
            let excluded = content.windows.filter {
                ($0.owningApplication?.bundleIdentifier == curtainAppBundleID && $0.windowLayer == level)
                    || OperationPromptWindowPolicy.excludesCaptureWindow(
                        bundleIdentifier: $0.owningApplication?.bundleIdentifier)
            }
            let configuration = SCStreamConfiguration()
            let mode = CGDisplayCopyDisplayMode(id)
            let pixelWidth = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id))
            let pixelHeight = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id))
            guard pixelWidth > 0, pixelHeight > 0 else {
                throw ToolFailure("The display's native pixel dimensions are unavailable; no screenshot was captured.", .setup)
            }
            configuration.width = fullResolution ? pixelWidth : display.width
            configuration.height = fullResolution ? pixelHeight : display.height
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: excluded), configuration: configuration)
            return (image, panels.count)
        }
        let (image, panelCount) = result
        if curtain == .active {
            guard panelCount > 0, curtainCheck().phase == .active else {
                throw ToolFailure("The local Screen Curtain changed during the capture; no image was returned. Check mac_curtain_status, then try again.", .internalError)
            }
            guard !isAllDark(image) else {
                throw ToolFailure("The capture beneath the local Screen Curtain came back black, so it may show the curtain instead of the desktop; no image was returned.", .internalError)
            }
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw ToolFailure("The screenshot could not be encoded.", .internalError)
        }
        return (rep, jpeg)
    }

    // Runs an async capture from this synchronous server, giving up after 10 seconds.
    private func awaitCapture<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = CaptureBox<T>()
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success, let result = box.result else {
            throw ToolFailure("Screen capture did not finish within 10 seconds.", .timeout)
        }
        if case .failure(let error) = result, !(error is ToolFailure) {
            throw ToolFailure("Screen capture failed: \(error.localizedDescription). Check Screen Recording permission.", .setup)
        }
        return try result.get()
    }

    // True when every pixel of a small copy of the image is close to black.
    private func isAllDark(_ image: CGImage) -> Bool {
        let side = 32
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = context.data else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let bytes = pixels.bindMemory(to: UInt8.self, capacity: side * side * 4)
        for i in 0..<(side * side) where bytes[i * 4] > 8 || bytes[i * 4 + 1] > 8 || bytes[i * 4 + 2] > 8 { return false }
        return true
    }

    // The capture redrawn at size, as JPEG. A capture already that size or smaller is kept as it is.
    private func scaled(_ image: NSBitmapImageRep, _ data: Data, to size: CGSize) throws -> (NSBitmapImageRep, Data) {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard image.pixelsWide > width || image.pixelsHigh > height else { return (image, data) }
        // No input has been sent, so the call is safe to repeat.
        let failure = ToolFailure("The screenshot could not be scaled. Try full_resolution.", .internalError)
        guard let source = image.cgImage,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw failure
        }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaledImage = context.makeImage() else { throw failure }
        let result = NSBitmapImageRep(cgImage: scaledImage)
        guard let jpeg = result.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { throw failure }
        return (result, jpeg)
    }

    private func recordStart(_ args: [String: Any]) throws -> [String: Any] {
        try requireCurtainOff("screen recording")
        let seconds = try number(args, "duration_seconds")
        guard seconds.rounded() == seconds, seconds >= 1, seconds <= Double(recordingSecondsLimit) else {
            throw ToolFailure("duration_seconds must be an integer from 1 to \(recordingSecondsLimit).")
        }
        guard CGDisplayBounds(CGMainDisplayID()).width > 0 else {
            throw ToolFailure("No Mac display is available to this process. Run the MCP host in a logged-in local desktop session.", .setup)
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw ToolFailure("Screen Recording permission is missing. \(PermissionHint.screenRecording)", .permissionDenied)
        }
        guard !recordings.values.contains(where: { $0.isRunning }) else {
            throw ToolFailure("A screen recording is already running.", .busy)
        }
        // Held while screencapture runs, so another client's server sees this recording too. Each recording has
        // its own holder, so the end of one recording cannot release the lock of the next.
        let lock = SharedLock("recording")
        guard try lock.tryLock() else {
            throw ToolFailure("Another mac-control server, started by another client, is recording the screen. Wait for it to finish.", .busy)
        }
        var started = false
        defer { if !started { lock.unlock() } }
        let directory = try Self.privateRecordingsFolder()
        let id = UUID().uuidString
        let path = directory.appendingPathComponent("\(id).mov")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", recordingScript, "mac-control-recording", "/usr/sbin/screencapture", path.path,
                             String(Int(seconds) + recordingStartAllowance)]
        // Not the server's own standard input, which carries the client's requests.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { ended in
            if runningRecordingPID == ended.processIdentifier { runningRecordingPID = 0 }
            lock.unlock()
        }
        do { try process.run() } catch {
            throw ToolFailure("Could not start screencapture; recording was not started: \(error.localizedDescription)", .setup)
        }
        started = true
        runningRecordingPID = process.processIdentifier
        // A screencapture that ended at once may have run its termination handler before the line above.
        if !process.isRunning { runningRecordingPID = 0 }
        recordings[id] = Recording(process: process, path: path, duration: Int(seconds), startedAt: Date())
        return ["recording_id": id, "state": "recording", "duration_seconds": Int(seconds)]
    }

    private func recording(_ args: [String: Any]) throws -> (String, Recording) {
        guard let id = args["recording_id"] as? String, let entry = recordings[id] else {
            throw ToolFailure("Unknown recording_id.")
        }
        return (id, entry)
    }

    // Inside MacControl.app, recordings go to ~/Movies/MacControl: the bundle is shared by every account,
    // is replaced on update, and writing into it breaks its signature. Removing MacControl keeps them.
    // A source build keeps .build/recordings.
    private static func recordingsFolder() -> URL {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Movies/MacControl", isDirectory: true)
        }
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath()
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        return executable.deletingLastPathComponent().appendingPathComponent("recordings", isDirectory: true)
    }

    // Only this user may read recordings; screencapture creates each file with the ordinary umask,
    // so the folder itself must be 0700. Folders above it keep their own modes.
    private static func privateRecordingsFolder() throws -> URL {
        let directory = recordingsFolder()
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        } catch {
            throw ToolFailure("Could not create \(directory.path); recording was not started: \(error.localizedDescription)", .setup)
        }
        // Check and change the folder through one descriptor, so a link swapped in cannot redirect the chmod.
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ToolFailure("\(directory.path) is not a folder; move it away and try again.", .setup) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else {
            throw ToolFailure("\(directory.path) is not a folder of yours; move it away and try again.", .setup)
        }
        if info.st_mode & 0o077 != 0, fchmod(fd, 0o700) != 0 {
            throw ToolFailure("Could not make \(directory.path) private; recordings were not started.", .setup)
        }
        return directory
    }

    private func recordStatus(_ args: [String: Any]) throws -> [String: Any] {
        let (id, entry) = try recording(args)
        if curtainCheck().phase != .off {
            throw ToolFailure("Recording results are unavailable while the local Screen Curtain is active. Use mac_record_stop to end it without retrieving its file.", .unsupported)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: entry.path.path)[.size] as? NSNumber)?.intValue ?? 0
        let state: String
        if entry.isRunning { state = "recording" }
        else if size > 0 { state = "ready" }
        else { state = "failed" }
        return [
            "recording_id": id, "state": state, "duration_seconds": entry.duration,
            "elapsed_seconds": Int(Date().timeIntervalSince(entry.startedAt)),
            "path": state == "ready" ? entry.path.path : "",
            "bytes": size
        ]
    }

    private func recordStop(_ args: [String: Any]) throws -> [String: Any] {
        let (id, entry) = try recording(args)
        if entry.isRunning {
            // The recording script passes this on to screencapture, which then finishes the file.
            entry.process?.interrupt()
            let deadline = Date().addingTimeInterval(recordingStopSeconds)
            while entry.isRunning, Date() < deadline { usleep(50_000) }
            if entry.isRunning {
                throw ToolFailure("The recording did not stop within \(Int(recordingStopSeconds)) seconds. Check mac_record_status; it may still finish.", .timeout)
            }
        }
        if curtainCheck().phase != .off {
            return ["recording_id": id, "state": "failed", "duration_seconds": entry.duration,
                    "elapsed_seconds": Int(Date().timeIntervalSince(entry.startedAt)), "path": "", "bytes": 0,
                    "message": "The recording was stopped; its file is unavailable while the local Screen Curtain is active."]
        }
        return try recordStatus(args)
    }

    // CGSessionCopyCurrentDictionary() is nil for a process outside a GUI login session.
    private func inputBlockReason() -> String? {
        sessionInputBlockReason(CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    private func curtainCheck() -> CurtainCheck {
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])
            .flatMap { ($0["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue } == true
        let coverage = curtainCoverage()
        do {
            let publication = try CurtainIPCStore.readPublication()
            let ownership = CurtainPublicationOwnerDecision.evaluate(publication, running: curtainProcessIdentities())
            switch ownership {
            case .noPublicationAndNoCoordinator:
                return CurtainCheck.evaluate(CurtainReading(recorded: .off, stale: false),
                                             sessionLocked: locked, coverage: coverage)
            case .coordinatorExitedWhileOff:
                guard let publication else { break }
                return CurtainCheck.evaluate(publication.reading, sessionLocked: locked, coverage: coverage)
            case .currentCoordinator:
                guard let publication else { break }
                return CurtainCheck.evaluate(publication.reading, sessionLocked: locked, coverage: coverage)
            case .noPublicationWhileCoordinatorRuns, .replacedCoordinatorWhileAppRuns:
                return CurtainCheck(phase: .fault,
                                    problem: "The Screen Curtain publication does not match the running MacControl.app. Relaunch the updated MacControl.app, then reconnect MCP so it starts the matching MacControlHelper.")
            case .coordinatorExitedWhileCurtainMayBeOn:
                return CurtainCheck(phase: .fault,
                                    problem: "The previous MacControl.app owner has exited while its published curtain state may still be active. Open MacControl.app at the Mac to reconcile and recover the saved state.")
            }
            return CurtainCheck(phase: .fault,
                                problem: "The Screen Curtain publication could not be matched to an owner.")
        } catch {
            return CurtainCheck(phase: .fault,
                                problem: "The private Screen Curtain status could not be read securely (\(error.localizedDescription)).")
        }
    }

    private func runningCurtainApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == curtainAppBundleID && !$0.isTerminated
        }
    }

    private func curtainProcessIdentities() -> [CurtainProcessIdentity] {
        runningCurtainApps().map { application in
            CurtainProcessIdentity(pid: application.processIdentifier,
                                   startedAt: application.launchDate?.timeIntervalSince1970)
        }
    }

    // Finds MacControl.app's curtain panels through the window server, which no file write can change: windows
    // at the screen saver level, owned by a running MacControl.app, each covering a whole display. Window
    // owners and bounds are listed without Screen Recording permission.
    private func curtainCoverage() -> CurtainCoverage {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return .unknown }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success, count > 0 else { return .unknown }
        let displayBounds = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return .unknown
        }
        let level = Int(CGWindowLevelForKey(.screenSaverWindow))
        var ownerIsApp: [pid_t: Bool] = [:]
        let panels: [CGRect] = windows.compactMap { window in
            guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == level,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsInfo = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
            let isApp = ownerIsApp[pid] ?? (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == curtainAppBundleID)
            ownerIsApp[pid] = isApp
            return isApp ? bounds : nil
        }
        if panels.isEmpty { return .none }
        let covered = displayBounds.allSatisfy { display in
            panels.contains { $0.insetBy(dx: -1, dy: -1).contains(display) }
        }
        return covered ? .full : .partial
    }

    private func requireUnlocked() throws {
        if let reason = inputBlockReason() { throw ToolFailure(reason, .screenLocked) }
    }

    private func requireCurtainOff(_ operation: String) throws {
        let phase = curtainCheck().phase
        guard phase == .off else {
            throw ToolFailure("The local Screen Curtain is \(phase.rawValue), so \(operation) cannot be used. Use Accessibility actions, or restore the desktop at the Mac.", .unsupported)
        }
    }

    private func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw ToolFailure("Accessibility permission is missing. \(PermissionHint.accessibility)", .permissionDenied)
        }
    }

    private func targetApp(_ args: [String: Any]) throws -> NSRunningApplication? {
        guard let raw = args["app"] else { return nil }
        guard let query = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            throw ToolFailure("app must be a non-empty app name or bundle ID.")
        }
        if activeTargetProcessIdentity != nil {
            return try pinnedScheduledApplication(query: query)
        }
        // Only regular apps (those with a Dock icon) can be brought to the front and take keyboard input.
        let apps = regularApps()
        let byBundle = apps.filter { $0.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame }
        let matches = byBundle.isEmpty
            ? apps.filter { $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame }
            : byBundle
        guard !matches.isEmpty else {
            throw ToolFailure("No running app with a Dock icon matches \"\(query)\". Launch it first.", .appNotFound)
        }
        if matches.count == 1 { return matches[0] }
        if let focused = focusedApp(), let match = matches.first(where: { $0.processIdentifier == focused.processIdentifier }) {
            return match
        }
        let listed = matches.map { "\($0.localizedName ?? "?") (\($0.bundleIdentifier ?? "no bundle ID"), pid \($0.processIdentifier))" }
        throw ToolFailure("\"\(query)\" matches \(matches.count) running apps: \(listed.joined(separator: ", ")). Use a bundle ID, or quit the extra copies.", .appAmbiguous)
    }

    // NSWorkspace updates its running apps and front app only while the main run loop runs, and between requests
    // the server waits without running it, so let it take the updates it has missed before reading them.
    private func catchUpWithWorkspace() {
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
    }

    private func frontmostFromWorkspace() -> NSRunningApplication? {
        catchUpWithWorkspace()
        return NSWorkspace.shared.frontmostApplication
    }

    private func regularApps() -> [NSRunningApplication] {
        catchUpWithWorkspace()
        return NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
    }

    private func guiApps() -> [NSRunningApplication] {
        catchUpWithWorkspace()
        return NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && ($0.activationPolicy == .regular || $0.activationPolicy == .accessory)
        }
    }

    private func listApps() -> [String: Any] {
        let apps = guiApps().sorted { lhs, rhs in
            let nameOrder = (lhs.localizedName ?? "").localizedCaseInsensitiveCompare(rhs.localizedName ?? "")
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            let bundleOrder = (lhs.bundleIdentifier ?? "").localizedCaseInsensitiveCompare(rhs.bundleIdentifier ?? "")
            if bundleOrder != .orderedSame { return bundleOrder == .orderedAscending }
            return lhs.processIdentifier < rhs.processIdentifier
        }.map { app -> [String: Any] in
            ["name": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "",
             "pid": app.processIdentifier,
             "activation_policy": app.activationPolicy == .regular ? "regular" : "accessory",
             "active": app.isActive, "hidden": app.isHidden]
        }
        return ["apps": apps, "count": apps.count]
    }

    private func launchApp(_ args: [String: Any]) throws -> [String: Any] {
        guard let rawBundleID = args["bundle_id"] as? String else { throw ToolFailure("bundle_id must be text.") }
        let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedBundleCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !bundleID.isEmpty, bundleID.count <= 255, bundleID.unicodeScalars.allSatisfy(allowedBundleCharacters.contains),
              bundleID.split(separator: ".", omittingEmptySubsequences: false).count >= 2,
              bundleID.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }) else {
            throw ToolFailure("bundle_id must be an exact registered bundle ID; paths, URLs, and commands are not accepted.")
        }
        let background: Bool
        if let rawBackground = args["background"] {
            guard let value = rawBackground as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                throw ToolFailure("background must be true or false.")
            }
            background = value.boolValue
        } else {
            background = true
        }
        try requireCurtainOff("launching apps")
        try requireUnlocked()

        let applicationURLs = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
            .map { $0.resolvingSymlinksInPath().standardizedFileURL }
        var uniqueURLs: [URL] = []
        for url in applicationURLs where !uniqueURLs.contains(url) { uniqueURLs.append(url) }
        guard !uniqueURLs.isEmpty else { throw ToolFailure("No installed app has bundle ID \(bundleID).", .appNotFound) }
        guard uniqueURLs.count == 1 else {
            throw ToolFailure("Bundle ID \(bundleID) resolves to \(uniqueURLs.count) installed app copies, so none was opened. Remove or disambiguate the duplicate copies.", .appAmbiguous)
        }
        let applicationURL = uniqueURLs[0]
        guard applicationURL.pathExtension == "app", Bundle(url: applicationURL)?.bundleIdentifier == bundleID else {
            throw ToolFailure("Launch Services did not resolve \(bundleID) to an exact GUI .app bundle; nothing was opened.", .appNotFound)
        }
        let existing = guiApps().filter { $0.bundleIdentifier == bundleID && !$0.isTerminated }
        guard existing.count <= 1 else {
            let pids = existing.map { String($0.processIdentifier) }.joined(separator: ", ")
            throw ToolFailure("Bundle ID \(bundleID) already has multiple running GUI processes (PIDs \(pids), so none was activated. Use mac_list_apps and close duplicate copies first.", .appAmbiguous)
        }
        if let running = existing.first {
            guard let runningURL = running.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
                  runningURL == applicationURL else {
                throw ToolFailure("A running process for \(bundleID) belongs to a different or unknown app copy, so it was not activated.", .appAmbiguous)
            }
            var activationMessage = "The app was already running, so no reopen event was sent."
            if !background {
                try cancellation.check()
                try requireCurtainOff("activating apps")
                try requireUnlocked()
                if running.isHidden { _ = running.unhide() }
                _ = running.activate()
                _ = waitUntilFocused(running)
                activationMessage = "The existing app process was activated only after its PID and bundle URL were confirmed."
            }
            let active = focusedApp()?.processIdentifier == running.processIdentifier
            let message = active
                ? "\(activationMessage) Accessibility confirmed \(running.localizedName ?? bundleID) is active at PID \(running.processIdentifier)."
                : "\(activationMessage) PID \(running.processIdentifier) is confirmed; foreground state was not confirmed."
            return ["launched": false, "name": running.localizedName ?? "Unknown", "bundle_id": bundleID,
                    "pid": running.processIdentifier, "active": active, "message": message]
        }

        let result = ApplicationOpenResult()
        let deadline = Date().addingTimeInterval(appLaunchWaitSeconds)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: applicationURL, configuration: configuration) { app, error in
            result.finish(app, error: error)
        }
        while !result.result.didComplete, Date() < deadline {
            try cancellation.check()
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        let opened = result.result
        guard opened.didComplete else {
            throw ToolFailure("Launch Services was asked to open \(bundleID), but did not confirm within \(Int(appLaunchWaitSeconds)) seconds. The app may have started; check mac_list_apps before retrying.", .outcomeUnknown, delivered: true)
        }
        if let error = opened.errorDescription {
            throw ToolFailure("Launch Services was asked to open \(bundleID) but returned an error: \(error). The process state may have changed; check mac_list_apps before retrying.", .outcomeUnknown, delivered: true)
        }
        guard let returnedApp = opened.application, returnedApp.bundleIdentifier == bundleID, !returnedApp.isTerminated,
              returnedApp.activationPolicy == .regular || returnedApp.activationPolicy == .accessory else {
            throw ToolFailure("Launch Services was asked to open \(bundleID), but did not return a running GUI process with that bundle ID. Check mac_list_apps before retrying.", .outcomeUnknown, delivered: true)
        }
        var matches = guiApps().filter { $0.bundleIdentifier == bundleID && !$0.isTerminated }
        while matches.isEmpty, Date() < deadline {
            try cancellation.check()
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
            matches = guiApps().filter { $0.bundleIdentifier == bundleID && !$0.isTerminated }
        }
        guard !matches.isEmpty else {
            throw ToolFailure("Launch Services returned PID \(returnedApp.processIdentifier) for \(bundleID), but the running GUI process list did not confirm it before the deadline. Check mac_list_apps before retrying.", .outcomeUnknown, delivered: true)
        }
        guard matches.count == 1, let app = matches.first, app.processIdentifier == returnedApp.processIdentifier,
              let appURL = app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL, appURL == applicationURL else {
            let pids = matches.map { String($0.processIdentifier) }.joined(separator: ", ")
            throw ToolFailure("Launch Services returned PID \(returnedApp.processIdentifier), but \(bundleID) now has an ambiguous or different app copy (PIDs \(pids)). Nothing was activated; check mac_list_apps before retrying.", .outcomeUnknown, delivered: true)
        }
        var activationMessage = "Launch Services opened the app without activating it."
        if !background {
            do {
                try cancellation.check()
                try requireCurtainOff("activating apps")
                try requireUnlocked()
                if app.isHidden { _ = app.unhide() }
                _ = app.activate()
                _ = waitUntilFocused(app)
                activationMessage = "Launch Services opened the app, then activation was requested for the confirmed PID."
            } catch let failure as ToolFailure where failure.kind == .screenLocked || failure.kind == .unsupported {
                activationMessage = "Launch Services opened the app, but activation was skipped because the session became unavailable: \(failure.description)"
            }
        }
        let active = focusedApp()?.processIdentifier == app.processIdentifier
        let message = active
            ? "\(activationMessage) Accessibility confirmed \(app.localizedName ?? bundleID) is active at PID \(app.processIdentifier)."
            : "\(activationMessage) PID \(app.processIdentifier) is confirmed; foreground state was not confirmed."
        return ["launched": true, "name": app.localizedName ?? "Unknown", "bundle_id": bundleID,
                "pid": app.processIdentifier, "active": active, "message": message]
    }

    // Asks Accessibility rather than NSWorkspace, whose frontmostApplication can be stale without a run loop.
    // Returns nil when focus is unknown, so focus checks before input fail closed.
    private func focusedApp() -> NSRunningApplication? {
        if let element = elementAttribute(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString) {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success else { return nil }
            return NSRunningApplication(processIdentifier: pid)
        }
        // The system-wide query can fail for every app, with kAXErrorCannotComplete, as on macOS 26. Then ask the
        // apps themselves: NSWorkspace's guess first, after letting it catch up, and the others only if that is wrong.
        // Hung apps could each take the timeout, so the search stops after a second, leaving focus unknown.
        let guess = frontmostFromWorkspace()
        let others = regularApps().filter { $0.processIdentifier != guess?.processIdentifier }
        let deadline = Date().addingTimeInterval(1)
        for app in [guess].compactMap({ $0 }) + others {
            guard Date() < deadline else { return nil }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.25)
            if (attribute(element, kAXFrontmostAttribute as CFString) as? Bool) == true { return app }
        }
        return nil
    }

    private func waitUntilFocused(_ app: NSRunningApplication) -> Bool {
        let deadline = Date().addingTimeInterval(activationTimeout)
        // A cancelled call stops waiting, and then sends nothing, as when the app did not come to the front.
        while Date() < deadline, !cancellation.isCancelled {
            if focusedApp()?.processIdentifier == app.processIdentifier { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(focusPollInterval))
        }
        return !cancellation.isCancelled && focusedApp()?.processIdentifier == app.processIdentifier
    }

    private func focusFailure(_ target: NSRunningApplication, _ current: NSRunningApplication?) -> ToolFailure {
        let name = target.localizedName ?? "the app"
        guard let current else {
            return ToolFailure("Could not determine which app has focus, so \(name) could not be confirmed in front; no input was sent. Check Accessibility permission.", .focusLost)
        }
        return ToolFailure("\(current.localizedName ?? "Another app") has focus instead of \(name); no input was sent.", .focusLost)
    }

    private func bringToFront(_ app: NSRunningApplication) throws {
        if focusedApp()?.processIdentifier == app.processIdentifier { return }
        // activate() can return false yet still take effect, so waitUntilFocused is the real check.
        if app.isHidden { _ = app.unhide() }
        _ = app.activate()
        if waitUntilFocused(app) { return }
        // With Stage Manager, or when the app has no open window, activate() may leave it behind. Opening
        // it again through Launch Services sends the reopen event that clicking its Dock icon does.
        if let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
            if waitUntilFocused(app) { return }
        }
        throw focusFailure(app, focusedApp())
    }

    private struct WindowDiscoveryReading {
        let windows: [AXUIElement]
        let searchRoots: [AXUIElement]
        let focused: AXUIElement?
        let statuses: [AXWindowReadStatus]
        var stoppedBy: String? { AXWindowDiscovery.stoppedBy(statuses) }
    }

    private func readWindowElement(_ appElement: AXUIElement, _ attribute: String) -> (AXUIElement?, AXWindowReadStatus) {
        var value: CFTypeRef?
        let call = timedOut { AXUIElementCopyAttributeValue(appElement, attribute as CFString, &value) }
        switch call.error {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
                return (nil, .readError)
            }
            let element = unsafeBitCast(value, to: AXUIElement.self)
            return (element, .success)
        case .noValue: return (nil, .noValue)
        case .attributeUnsupported: return (nil, .unsupported)
        case .cannotComplete: return (nil, call.timedOut ? .appNotAnswering : .readError)
        default: return (nil, .readError)
        }
    }

    private func readWindowElements(_ appElement: AXUIElement, _ attribute: String) -> ([AXUIElement], AXWindowReadStatus) {
        var value: CFTypeRef?
        let call = timedOut { AXUIElementCopyAttributeValue(appElement, attribute as CFString, &value) }
        switch call.error {
        case .success:
            guard let elements = value as? [AXUIElement] else { return ([], .readError) }
            return (elements, .success)
        case .noValue: return ([], .noValue)
        case .attributeUnsupported: return ([], .unsupported)
        case .cannotComplete: return ([], call.timedOut ? .appNotAnswering : .readError)
        default: return ([], .readError)
        }
    }

    private func readWindowRole(_ element: AXUIElement) -> (String?, AXWindowReadStatus) {
        var value: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        let call = timedOut { AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) }
        switch call.error {
        case .success:
            guard let role = value as? String else { return (nil, .readError) }
            return (role, .success)
        case .noValue: return (nil, .readError)
        case .attributeUnsupported: return (nil, .readError)
        case .cannotComplete: return (nil, call.timedOut ? .appNotAnswering : .readError)
        default: return (nil, .readError)
        }
    }

    // The standard window attributes are tried in order; app children are checked only if none found a
    // window. Once an AX request times out, no further request is made to that app.
    private func discoverWindows(_ appElement: AXUIElement) -> WindowDiscoveryReading {
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        let focused = readWindowElement(appElement, kAXFocusedWindowAttribute as String)
        var statuses = [focused.1]
        var main: (AXUIElement?, AXWindowReadStatus) = (nil, .noValue)
        var listed: ([AXUIElement], AXWindowReadStatus) = ([], .noValue)
        if focused.1 != .appNotAnswering {
            main = readWindowElement(appElement, kAXMainWindowAttribute as String)
            statuses.append(main.1)
        }
        if focused.1 != .appNotAnswering && main.1 != .appNotAnswering {
            listed = readWindowElements(appElement, kAXWindowsAttribute as String)
            statuses.append(listed.1)
        }
        let primaryCandidates = AXWindowDiscovery.ordered(focused: focused.0, main: main.0, windows: listed.0,
                                                          fallbackChildren: [], equals: { CFEqual($0, $1) })
        var checkedPrimary: [AXWindowRoleCandidate<AXUIElement>] = []
        var verifiedFocused: AXUIElement?
        for candidate in primaryCandidates {
            if statuses.contains(.appNotAnswering) { break }
            let role = readWindowRole(candidate)
            checkedPrimary.append(AXWindowRoleCandidate(element: candidate, role: role.0, status: role.1))
            if role.1 == .success, role.0 == kAXWindowRole, let focusedElement = focused.0,
               CFEqual(candidate, focusedElement) {
                verifiedFocused = candidate
            }
            if role.1 == .appNotAnswering { break }
        }
        let primary = AXWindowDiscovery.verifiedWindows(
            candidates: checkedPrimary, windowRole: kAXWindowRole as String,
            includeOtherRoles: { candidate in listed.0.contains(where: { CFEqual($0, candidate) }) },
            equals: { CFEqual($0, $1) })
        statuses.append(contentsOf: primary.statuses)
        guard primary.elements.isEmpty, !statuses.contains(.appNotAnswering) else {
            return WindowDiscoveryReading(windows: primary.elements,
                                          searchRoots: primary.elements + primary.otherSearchRoots,
                                          focused: verifiedFocused, statuses: statuses)
        }

        let children = readWindowElements(appElement, kAXChildrenAttribute as String)
        statuses.append(children.1)
        var checkedFallback: [AXWindowRoleCandidate<AXUIElement>] = []
        if children.1 != .appNotAnswering {
            for child in children.0 {
                let role = readWindowRole(child)
                checkedFallback.append(AXWindowRoleCandidate(element: child, role: role.0, status: role.1))
                if role.1 == .appNotAnswering { break }
            }
        }
        let fallback = AXWindowDiscovery.verifiedWindows(candidates: checkedFallback, windowRole: kAXWindowRole as String,
                                                         equals: { CFEqual($0, $1) })
        statuses.append(contentsOf: fallback.statuses)
        return WindowDiscoveryReading(windows: fallback.elements,
                                      searchRoots: fallback.elements + primary.otherSearchRoots,
                                      focused: nil, statuses: statuses)
    }

    // The focused window for input routing, or nil when the app has none or does not answer.
    private func focusedWindow(_ pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        return elementAttribute(appElement, kAXFocusedWindowAttribute as CFString)
    }

    // The frame of the app's focused or main window, in screen points.
    private func windowFrame(_ app: NSRunningApplication) -> CGRect? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = elementAttribute(appElement, kAXFocusedWindowAttribute as CFString)
                ?? elementAttribute(appElement, kAXMainWindowAttribute as CFString),
              let position = attribute(window, kAXPositionAttribute as CFString),
              let size = attribute(window, kAXSizeAttribute as CFString),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    private func primaryAccessibleWindow(_ app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        return discoverWindows(appElement).windows.first
    }

    // A click aimed at an app must land on the screen the agent saw: the app was in front for the last
    // screenshot and its window has not moved or resized since.
    private func requireUnchangedSinceScreenshot(_ app: NSRunningApplication) throws {
        let name = app.localizedName ?? "the app"
        guard let capture = lastCapture, capture.focusedPID == app.processIdentifier else {
            throw ToolFailure("\(name) was not steadily in front for the last mac_screenshot; no input was sent. Call mac_screenshot with app \"\(name)\" first.", .staleScreenshot)
        }
        guard case .display = capture.coordinates else {
            throw ToolFailure("The latest screenshot shows an app window, not the desktop; no global mouse input was sent. Use mac_mouse with background:true for an AX press.", .staleScreenshot)
        }
        guard let capturedStart = capture.focusedProcessStart,
              let currentStart = processStartTime(app.processIdentifier),
              capturedStart.tv_sec == currentStart.tv_sec, capturedStart.tv_usec == currentStart.tv_usec else {
            throw ToolFailure("\(name) quit or relaunched since the last mac_screenshot; no input was sent. Capture it again.", .staleScreenshot)
        }
        guard let frame = capture.windowFrame, windowFrame(app) == frame else {
            throw ToolFailure("\(name)'s window moved, resized, or changed since the last mac_screenshot, or could not be read; no input was sent. Call mac_screenshot with app \"\(name)\" again.", .staleScreenshot)
        }
        guard let originalWindow = capture.focusedWindowElement,
              let currentWindow = primaryAccessibleWindow(app), CFEqual(originalWindow, currentWindow) else {
            throw ToolFailure("\(name)'s focused window changed since the last mac_screenshot; no input was sent. Capture that window again before clicking.", .staleScreenshot)
        }
    }

    // Mouse events go to whatever is under the pointer, so ask Accessibility which app owns that spot. This
    // also covers the app's own menus and sheets, and refuses another app's window on top, the Dock, and
    // menu bar icons. Returns nil when Accessibility cannot tell.
    private func appAt(_ point: CGPoint) -> pid_t? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private func requirePoint(_ point: CGPoint, in app: NSRunningApplication, what: String) throws {
        let owner = appAt(point)
        guard owner == app.processIdentifier else {
            let name = app.localizedName ?? "the app"
            guard let owner else {
                throw ToolFailure("Accessibility could not tell which app is under \(what.lowercased()); no input was sent. Check Accessibility permission, or try again.", .appUnresponsive)
            }
            // Some panels, such as Open and Save in sandboxed apps, run in a separate process.
            let other = NSRunningApplication(processIdentifier: owner)?.localizedName ?? "another process"
            throw ToolFailure("\(what) is not over \(name) but over \(other); no input was sent. Use a point inside \(name) from a mac_screenshot taken with app \"\(name)\". If the point is in a panel that \(name) opened, leave out app.", .staleScreenshot)
        }
    }

    // Input that was not aimed at an app may not reach the app running this agent.
    private func refuseHost(_ pid: pid_t?, _ what: String) throws {
        guard let host = hostApp, let pid, pid == host.processIdentifier else { return }
        let name = host.localizedName ?? "the app running this agent"
        throw ToolFailure("\(what) would go to \(name), the app running this agent; no input was sent. Pass app with the app you mean to use, or app \"\(name)\" to send it there on purpose.")
    }

    // A click without app must still land on the screen the agent saw: the app that was in front for the last
    // screenshot is still in front, and its window has not moved or resized.
    private func requireSameFrontSinceScreenshot() throws {
        guard let capture = lastCapture, let pid = capture.focusedPID else {
            throw ToolFailure("The front app or its window changed during the last mac_screenshot, or Accessibility could not tell which app was in front; no input was sent. Call mac_screenshot again.", .staleScreenshot)
        }
        guard case .display = capture.coordinates else {
            throw ToolFailure("The latest screenshot shows an app window, not the desktop; no global mouse input was sent. Use mac_mouse with background:true for an AX press.", .staleScreenshot)
        }
        let front = focusedApp()
        guard front?.processIdentifier == pid, let app = front else {
            let was = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "another app"
            throw ToolFailure("\(front?.localizedName ?? "Another app") is in front, but \(was) was in front for the last mac_screenshot; no input was sent. Call mac_screenshot again, or pass app.", .staleScreenshot)
        }
        guard let capturedStart = capture.focusedProcessStart,
              let currentStart = processStartTime(pid),
              capturedStart.tv_sec == currentStart.tv_sec, capturedStart.tv_usec == currentStart.tv_usec else {
            throw ToolFailure("\(app.localizedName ?? "The front app") quit or relaunched since the last mac_screenshot; no input was sent. Capture it again.", .staleScreenshot)
        }
        guard windowFrame(app) == capture.windowFrame else {
            throw ToolFailure("\(app.localizedName ?? "The front app")'s window moved, resized, or changed since the last mac_screenshot; no input was sent. Call mac_screenshot again.", .staleScreenshot)
        }
        let currentWindow = primaryAccessibleWindow(app)
        if let originalWindow = capture.focusedWindowElement, let currentWindow, CFEqual(originalWindow, currentWindow) {
            return
        }
        if capture.focusedWindowElement == nil, currentWindow == nil { return }
        throw ToolFailure("\(app.localizedName ?? "The front app")'s focused window changed since the last mac_screenshot; no input was sent. Call mac_screenshot again.", .staleScreenshot)
    }

    // The window ref a keyboard tool was given, and its app.
    private func inputWindow(_ args: [String: Any]) throws -> (element: AXUIElement, app: NSRunningApplication)? {
        guard args["window"] != nil else { return nil }
        let ref = try resolveRef(args, key: "window", outcome: "no input was sent")
        guard ref.role == kAXWindowRole else {
            throw ToolFailure("Ref \(args["window"] as? String ?? "") has role \(ref.role), not AXWindow. Use a ref from mac_window list.")
        }
        guard let app = NSRunningApplication(processIdentifier: ref.pid) else {
            throw ToolFailure("The window's app has quit; no input was sent.", .staleRef)
        }
        return (ref.element, app)
    }

    // Re-checks focus immediately before posting input, since another app can take focus between tool calls.
    // A terminal hosting the agent may grab focus back right after activation, so re-activate once.
    // With window, that window must also be its app's focused window. Keyboard input without a target may not
    // go to the app running this agent. Returns the app and the title of its focused window.
    // This is best effort: focus can still change in the moment between this check and the posted event.
    private func confirmFocus(_ target: NSRunningApplication?, window: AXUIElement? = nil,
                              keyboard: Bool = false) throws -> (app: String, window: String?) {
        // The screen can lock while the target app is being brought to the front.
        try requireUnlocked()
        var current = focusedApp()
        if let target, current?.processIdentifier != target.processIdentifier {
            try bringToFront(target)
            current = focusedApp()
            guard current?.processIdentifier == target.processIdentifier else { throw focusFailure(target, current) }
        }
        if keyboard, target == nil {
            guard let current else {
                throw ToolFailure("Could not determine which app has focus, so the input could go anywhere; no input was sent. Pass app, or check Accessibility permission.", .focusLost)
            }
            try refuseHost(current.processIdentifier, "The input")
        }
        let focused = current.flatMap { focusedWindow($0.processIdentifier) }
        let title = focused.flatMap(windowTitle)
        if let window, !(focused.map { CFEqual($0, window) } ?? false) {
            let name = current?.localizedName ?? "The app"
            throw ToolFailure("The window given is not \(name)'s focused window\(title.map { "; \"\($0)\" is" } ?? ""); no input was sent. Use mac_window focus with it first.", .focusLost)
        }
        // The last moment a cancelled call can stop with nothing sent.
        try cancellation.check()
        return (current?.localizedName ?? "the frontmost app", title)
    }

    private func windowTitle(_ window: AXUIElement) -> String? {
        shortString(attribute(window, kAXTitleAttribute as CFString))
    }

    private func number(_ args: [String: Any], _ key: String) throws -> Double {
        guard let value = args[key] as? NSNumber else { throw ToolFailure("Missing or invalid \(key)") }
        let n = value.doubleValue
        guard n.isFinite else { throw ToolFailure("Invalid \(key)") }
        return n
    }

    private func validateDisplayCapture(_ capture: CaptureSize) throws {
        guard case .display(let id, let bounds, let topology) = capture.coordinates else {
            throw ToolFailure("The latest screenshot shows an app window, not the desktop; global mouse input was not sent. Use background:true for an AX press.", .staleScreenshot)
        }
        guard displayGeometryList() == topology,
              topology.contains(where: { $0.id == id && $0.bounds == bounds }) else {
            throw ToolFailure("The display identity or topology changed since the last screenshot; no mouse input was sent. Capture the display again.", .staleScreenshot)
        }
    }

    private func imagePoint(_ args: [String: Any], xKey: String = "x", yKey: String = "y") throws -> CGPoint {
        guard let capture = lastCapture else { throw ToolFailure("Call mac_screenshot before mac_mouse.", .staleScreenshot) }
        let x = try number(args, xKey)
        let y = try number(args, yKey)
        guard x >= 0, y >= 0, x < Double(capture.width), y < Double(capture.height) else {
            throw ToolFailure("Mouse coordinates are outside the last screenshot (\(capture.width) x \(capture.height)).")
        }
        return CGPoint(x: x, y: y)
    }

    private func point(_ args: [String: Any], xKey: String = "x", yKey: String = "y") throws -> CGPoint {
        guard let capture = lastCapture else { throw ToolFailure("Call mac_screenshot before mac_mouse.", .staleScreenshot) }
        let imagePoint = try imagePoint(args, xKey: xKey, yKey: yKey)
        let bounds: CGRect
        switch capture.coordinates {
        case .display(_, let displayBounds, _): bounds = displayBounds
        case .window(let window, _): bounds = window.frame
        }
        return CGPoint(
            x: bounds.origin.x + imagePoint.x * bounds.width / Double(capture.width),
            y: bounds.origin.y + imagePoint.y * bounds.height / Double(capture.height)
        )
    }

    private func requireUnredactedMousePath(action: String, start: CGPoint, end: CGPoint?, capture: CaptureSize) throws {
        let blockedByRedaction: Bool
        switch action {
        case "click", "double_click", "right_click":
            blockedByRedaction = ScreenshotMarkup.pointIntersectsRedaction(start, rects: capture.redactedRects)
        case "drag":
            guard let end else { throw ToolFailure("Missing drag destination.") }
            blockedByRedaction = ScreenshotMarkup.segmentIntersectsRedaction(
                from: start, to: end, rects: capture.redactedRects
            )
        default:
            blockedByRedaction = false
        }
        if blockedByRedaction {
            throw ToolFailure("The requested click or drag intersects an opaque redaction in the latest screenshot; no mouse input was sent.", .unsupported)
        }
        let blockedByMarker: Bool
        switch action {
        case "click", "double_click", "right_click":
            blockedByMarker = ScreenshotMarkup.pointIntersectsRedaction(start, rects: capture.ocrMarkerRects)
        case "drag":
            guard let end else { throw ToolFailure("Missing drag destination.") }
            blockedByMarker = ScreenshotMarkup.segmentIntersectsRedaction(
                from: start, to: end, rects: capture.ocrMarkerRects
            )
        default:
            blockedByMarker = false
        }
        if blockedByMarker {
            throw ToolFailure("The requested click or drag intersects a numbered OCR marker in the latest screenshot; no mouse input was sent.", .unsupported)
        }
    }

    private func backgroundMouse(_ args: [String: Any], action: String,
                                 target: NSRunningApplication?) throws -> [String: Any] {
        guard action == "click" else {
            throw AXMouseUnavailable()
        }
        for key in ["to_x", "to_y"] where args[key] != nil {
            throw ToolFailure("\(key) is not used with a background AX click.")
        }
        guard let capture = lastCapture, case .window(let window, let topology) = capture.coordinates else {
            throw ToolFailure("background:true requires the latest screenshot to be one app window; no global pointer event was sent.", .staleScreenshot)
        }
        guard args["app"] != nil, let appQuery = args["app"] as? String,
              let target, target.processIdentifier == window.pid else {
            throw ToolFailure("background:true app must match the owner of the latest window screenshot; no action was sent.", .staleScreenshot)
        }
        guard let windowElement = window.element else { throw AXMouseUnavailable() }
        let imagePoint = try imagePoint(args)
        try requireUnredactedMousePath(action: action, start: imagePoint, end: nil, capture: capture)
        let screenPoint = try point(args)
        try requireAccessibility()
        try requireUnlocked()
        try requireCurtainOff("background mouse input")
        _ = try validateBackgroundWindow(window, topology: topology)

        let appElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        var hitElement: AXUIElement?
        let hitError = AXUIElementCopyElementAtPosition(appElement, Float(screenPoint.x), Float(screenPoint.y), &hitElement)
        guard hitError == .success, let hitElement else {
            if hitError == .apiDisabled {
                throw ToolFailure("Accessibility permission is missing. \(PermissionHint.accessibility)", .permissionDenied)
            }
            if hitError == .noValue || hitError == .attributeUnsupported {
                try requireCapturedAXMouseWindowStillCurrent(window, element: windowElement, topology: topology)
                throw AXMouseUnavailable()
            }
            if hitError == .cannotComplete {
                guard let currentWindow = try validateBackgroundWindow(window, topology: topology),
                      CFEqual(currentWindow.element, windowElement) else {
                    throw ToolFailure("The read-only AX hit-test timed out and the captured window could not be revalidated; no input was sent.", .staleScreenshot)
                }
                throw AXMouseUnavailable()
            }
            throw ToolFailure("Accessibility could not determine the hit-test result for \(window.appName); no action was sent. Check the app before retrying.", .appUnresponsive)
        }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hitElement, &hitPID) == .success, hitPID == window.pid,
              elementIsWithinWindow(hitElement, windowElement) else {
            try requireCapturedAXMouseWindowStillCurrent(window, element: windowElement, topology: topology)
            throw AXMouseUnavailable()
        }
        guard let hitFrame = frame(of: hitElement), screenshotValidWindowFrame(hitFrame),
              hitFrame.intersection(window.frame).contains(screenPoint) else {
            // App-level point hit tests may return a coarse root/group with no usable bounds. Do not press it;
            // once the exact screenshot window and AX frame still match, let the window-targeted fallback act.
            try requireCapturedAXMouseWindowStillCurrent(window, element: windowElement, topology: topology)
            throw AXMouseUnavailable()
        }
        guard let role = attribute(hitElement, kAXRoleAttribute as CFString) as? String, !role.isEmpty else {
            try requireCapturedAXMouseWindowStillCurrent(window, element: windowElement, topology: topology)
            throw AXMouseUnavailable()
        }
        if role == kAXWindowRole as String || role == "AXApplication"
            || (role == "AXGroup" && screenshotFramesMatch(hitFrame, window.frame)) {
            try requireCapturedAXMouseWindowStillCurrent(window, element: windowElement, topology: topology)
            throw AXMouseUnavailable()
        }
        guard availableActions(hitElement, role: role).contains("press") else {
            throw AXMouseUnavailable()
        }

        guard let owner = refs.owner(window.pid) else {
            throw ToolFailure("Could not confirm the target app run; no background action was sent.", .staleRef)
        }
        let hitRef = refs.ref(for: hitElement, role: role, owner: owner)

        // Recheck every coordinate premise after hit-testing and immediately before the shared AX action path.
        try requireUnredactedMousePath(action: action, start: imagePoint, end: nil, capture: capture)
        try requireCurtainOff("background mouse input")
        try requireUnlocked()
        guard let currentWindow = try validateBackgroundWindow(window, topology: topology),
              CFEqual(currentWindow.element, windowElement), elementIsWithinWindow(hitElement, currentWindow.element),
              let currentHitFrame = frame(of: hitElement), screenshotValidWindowFrame(currentHitFrame),
              currentHitFrame.intersection(window.frame).contains(screenPoint) else {
            throw ToolFailure("The target control or its window changed after hit-testing; no action was sent. Capture the window again.", .staleScreenshot)
        }
        try cancellation.check()
        let outcome: AXActionOutcome
        do {
            outcome = try axAction(["action": "press", "ref": hitRef, "app": appQuery, "background": true])
        } catch {
            let failure = error as? ToolFailure
            let provenNotSentAXErrors: Set<Int> = [
                Int(AXError.actionUnsupported.rawValue),
                Int(AXError.notImplemented.rawValue),
                Int(AXError.illegalArgument.rawValue)
            ]
            if let failure, failure.kind == .unsupported, failure.delivered != true,
               let axError = failure.details["ax_error"] as? Int,
               provenNotSentAXErrors.contains(axError) {
                throw AXMouseUnavailable()
            }
            if failure?.delivered != false || failure?.kind == .outcomeUnknown || failure == nil {
                lastCapture = nil
            }
            throw error
        }
        guard outcome.delivered else {
            throw AXMouseUnavailable()
        }
        lastCapture = nil
        let foreground = outcome.foreground?.fields ?? ["foreground_app_before": NSNull(),
                                                          "foreground_app_after": NSNull(),
                                                          "foreground_changed": NSNull()]
        return ["action": action, "app": target.localizedName ?? appQuery, "method": "ax_press",
                "event_posted": false, "delivered": outcome.delivered,
                "verified": outcome.verified, "window": window.windowRef.map { $0 as Any } ?? NSNull(),
                "message": "Used AXPress on the \(role) exposed at the screenshot coordinate in \(window.appName)'s captured window. \(outcome.message)"]
            .merging(foreground) { $1 }
    }

    private func requireCapturedAXMouseWindowStillCurrent(_ window: ScreenshotWindowTarget,
                                                          element: AXUIElement,
                                                          topology: [DisplayGeometry]) throws {
        guard let current = try validateBackgroundWindow(window, topology: topology),
              CFEqual(current.element, element),
              let currentFrame = frame(of: current.element),
              screenshotFramesMatch(currentFrame, window.frame) else {
            throw ToolFailure("The captured window or its AX frame changed during the point hit-test; take a new screenshot before input.", .staleScreenshot)
        }
    }

    private func windowMouseEvent(_ type: NSEvent.EventType, at imagePoint: CGPoint,
                                  capture: CaptureSize, window: ScreenshotWindowTarget,
                                  clickCount: Int = 1) throws -> CGEvent {
        guard capture.width > 0, capture.height > 0,
              screenshotValidWindowFrame(window.frame),
              imagePoint.x >= 0, imagePoint.y >= 0,
              imagePoint.x < CGFloat(capture.width), imagePoint.y < CGFloat(capture.height) else {
            throw ToolFailure("The screenshot point or captured window geometry is invalid; no mouse event was sent.", .staleScreenshot)
        }
        // NSEvent's mouse constructor takes lower-left window coordinates. The capture is top-left image space;
        // scale from the returned pixels (including Retina) back to points, then invert y within this window.
        let windowPoint = CGPoint(x: imagePoint.x * window.frame.width / CGFloat(capture.width),
                                  y: imagePoint.y * window.frame.height / CGFloat(capture.height))
        let location = CGPoint(x: windowPoint.x, y: window.frame.height - windowPoint.y)
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let nsEvent = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: Int(window.windowID), context: nil,
                                              eventNumber: mouseEventNumberCounter.next(), clickCount: clickCount,
                                              pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1),
              nsEvent.windowNumber == Int(window.windowID),
              let event = nsEvent.cgEvent else {
            throw ToolFailure("Could not create a mouse event for the captured app window; no input was sent.", .internalError)
        }
        let screenPoint = CGPoint(x: window.frame.origin.x + windowPoint.x,
                                  y: window.frame.origin.y + windowPoint.y)
        event.setSource(source)
        event.location = screenPoint
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowID))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.pid))
        // This must be the final mutation: setting CGEvent.location after it clears AppKit's local point.
        guard QuartzWindowLocation.set(event, topLeftPoint: windowPoint) else {
            throw ToolFailure("This macOS version does not expose a window-local event coordinate setter; no mouse event was posted.", .unsupported)
        }
        return event
    }

    private func backgroundMouseEvents(action: String, start: CGPoint, end: CGPoint?,
                                       capture: CaptureSize, window: ScreenshotWindowTarget) throws -> [CGEvent] {
        switch action {
        case "move":
            let event = try windowMouseEvent(.mouseMoved, at: start, capture: capture, window: window)
            event.setIntegerValueField(.mouseEventNumber, value: Int64(mouseEventNumberCounter.next()))
            return [event]
        case "click":
            let number = Int64(mouseEventNumberCounter.next())
            return markMouseEventNumber([
                try windowMouseEvent(.leftMouseDown, at: start, capture: capture, window: window),
                try windowMouseEvent(.leftMouseUp, at: start, capture: capture, window: window)
            ], number: number)
        case "double_click":
            var events: [CGEvent] = []
            for count in 1...2 {
                let number = Int64(mouseEventNumberCounter.next())
                events += markMouseEventNumber([
                    try windowMouseEvent(.leftMouseDown, at: start, capture: capture, window: window, clickCount: count),
                    try windowMouseEvent(.leftMouseUp, at: start, capture: capture, window: window, clickCount: count)
                ], number: number)
            }
            return events
        case "right_click":
            let number = Int64(mouseEventNumberCounter.next())
            return markMouseEventNumber([
                try windowMouseEvent(.rightMouseDown, at: start, capture: capture, window: window),
                try windowMouseEvent(.rightMouseUp, at: start, capture: capture, window: window)
            ], number: number)
        case "drag":
            guard let end else { throw ToolFailure("Missing drag destination.") }
            var events = [try windowMouseEvent(.leftMouseDown, at: start, capture: capture, window: window)]
            for step in 1...12 {
                let t = CGFloat(step) / 12
                let point = CGPoint(x: start.x + (end.x - start.x) * t,
                                    y: start.y + (end.y - start.y) * t)
                events.append(try windowMouseEvent(.leftMouseDragged, at: point, capture: capture, window: window))
            }
            events.append(try windowMouseEvent(.leftMouseUp, at: end, capture: capture, window: window))
            return markMouseEventNumber(events, number: Int64(mouseEventNumberCounter.next()))
        default:
            throw ToolFailure("Unsupported background mouse action.", .unsupported)
        }
    }

    private func markMouseEventNumber(_ events: [CGEvent], number: Int64) -> [CGEvent] {
        for event in events { event.setIntegerValueField(.mouseEventNumber, value: number) }
        return events
    }

    private func backgroundVisualMouse(_ args: [String: Any], action: String,
                                       target: NSRunningApplication,
                                       window: ScreenshotWindowTarget,
                                       authorizationEntry: VisualMouseAuthorizationEntry?) throws -> [String: Any] {
        guard let capture = lastCapture else {
            throw ToolFailure("The screenshot baseline expired before mouse input; no event was sent.", .staleScreenshot)
        }
        guard case .window(_, let topology) = capture.coordinates else {
            throw ToolFailure("A window-targeted mouse event requires a background window screenshot.", .staleScreenshot)
        }
        if action != "drag" {
            for key in ["to_x", "to_y"] where args[key] != nil {
                throw ToolFailure("\(key) is only used with action=drag.")
            }
        }
        let start = try imagePoint(args)
        let end = action == "drag" ? try imagePoint(args, xKey: "to_x", yKey: "to_y") : nil
        try requireUnredactedMousePath(action: action, start: start, end: end, capture: capture)
        try requireUnlocked()
        try requireCurtainOff("background mouse input")
        _ = try validateBackgroundWindow(window, topology: topology)
        try cancellation.check()
        var events = try backgroundMouseEvents(action: action, start: start, end: end,
                                               capture: capture, window: window)
        if action != "move" {
            let move = try windowMouseEvent(.mouseMoved, at: start, capture: capture, window: window)
            move.setIntegerValueField(.mouseEventNumber, value: Int64(mouseEventNumberCounter.next()))
            events.insert(move, at: 0)
        }
        try requireUnlocked()
        try requireCurtainOff("background mouse input")
        _ = try validateBackgroundWindow(window, topology: topology)
        try cancellation.check()
        guard let before = focusedApp(), !before.isTerminated,
              before.processIdentifier != target.processIdentifier else {
            throw ToolFailure("The foreground app is unknown or is the named target, so background mouse routing cannot be confirmed; no event was sent and the screenshot_id remains available. Retry only while another app is known to be in front.", .focusLost)
        }
        if action == "move" || action == "click" || action == "double_click" || action == "right_click" || action == "drag" {
            _ = try recheckVisualMousePolicy(
                args, target: target, window: window, entry: authorizationEntry, action: action,
                actionDescription: action == "move" ? "move" : (action == "right_click" ? "right click" :
                    (action == "double_click" ? "double click" : (action == "drag" ? "drag" : "click"))),
                requireKnownBackgroundForeground: action != "click")
        }
        // The UI may change without moving the window. Never reuse these coordinates after any mouse event.
        lastCapture = nil
        for (index, event) in events.enumerated() {
            event.postToPid(target.processIdentifier)
            if index < events.count - 1 { usleep(5_000) }
            if action == "drag", index > 0, index < events.count - 1 { usleep(12_000) }
        }
        let after = focusedApp()
        let foreground = ForegroundObservation(before: before, after: after).fields
        var message = "Posted window-targeted mouse events to PID \(target.processIdentifier) for window \(window.windowID), at the screenshot-relative point. Core Graphics does not confirm event receipt or app handling; inspect the app before retrying."
        if after?.processIdentifier == target.processIdentifier {
            message += " The target became frontmost while handling the event; inspect the app before sending any further input."
        }
        return ["action": action, "app": target.localizedName ?? window.appName, "method": "mouse",
                "event_posted": true, "delivered": "unknown", "verified": false,
                "window": window.windowRef.map { $0 as Any } ?? NSNull(),
                "message": message]
            .merging(foreground) { $1 }
    }

    private func skyLightBackgroundMouse(_ args: [String: Any], action: String,
                                         target: NSRunningApplication,
                                         window: ScreenshotWindowTarget) throws -> [String: Any] {
        guard let clickCount = SkyLightInputPolicy.clickCount(for: action) else {
            throw ToolFailure("method=sky_click supports only left click and double-click; no input was sent.", .unsupported)
        }
        for key in ["to_x", "to_y"] where args[key] != nil {
            throw ToolFailure("\(key) is not used with method=sky_click; no input was sent.")
        }
        let (checkedTarget, checkedWindow, capture, foregroundBefore, _, _, _) =
            try skyLightInputTarget(args, requireKeyboardRoute: false, policyTool: "mac_mouse")
        let expectedTargetIdentity = appAccessPolicyIdentity(target)?.identity
        let expectedForegroundIdentity = appAccessPolicyIdentity(foregroundBefore)?.identity
        guard checkedTarget.processIdentifier == target.processIdentifier,
              checkedWindow.windowID == window.windowID,
              case .window = capture.coordinates else {
            throw ToolFailure("SkyLight click scope does not match the exact captured app window; no input was sent.", .staleScreenshot)
        }
        let image = try skyLightImagePoint(args, capture: capture)
        try requireUnredactedMousePath(action: action, start: image, end: nil, capture: capture)
        let windowPoint = CGPoint(x: image.x * window.frame.width / CGFloat(capture.width),
                                  y: image.y * window.frame.height / CGFloat(capture.height))
        let screenPoint = CGPoint(x: window.frame.minX + windowPoint.x,
                                  y: window.frame.minY + windowPoint.y)
        try requireSkyLightClickPointNotProtected(target, window: window, screenPoint: screenPoint, capture: capture)
        guard screenshotValidWindowFrame(window.frame),
              windowPoint.x >= 0, windowPoint.y >= 0,
              windowPoint.x < window.frame.width, windowPoint.y < window.frame.height,
              [windowPoint.x, windowPoint.y, screenPoint.x, screenPoint.y].allSatisfy(\.isFinite) else {
            throw ToolFailure("The SkyLight click point is outside the exact captured window; no input was sent.")
        }

        let spi = SkyLightInputSPI.shared
        guard spi.mouseCapability.isAvailable else {
            throw ToolFailure("method=sky_click is unavailable: \(spi.mouseCapability.unavailableReason); no input was sent.", .unsupported)
        }
        let clickGroupID = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000) % 1_000_000_000
        var pairs: [(down: CGEvent, up: CGEvent)] = []
        for state in 1...clickCount {
            let down = try spi.makeMouseEvent(type: .leftMouseDown, pid: target.processIdentifier,
                                              windowID: window.windowID, screenPoint: screenPoint,
                                              windowPoint: windowPoint, clickState: Int64(state),
                                              clickGroupID: clickGroupID)
            let up = try spi.makeMouseEvent(type: .leftMouseUp, pid: target.processIdentifier,
                                            windowID: window.windowID, screenPoint: screenPoint,
                                            windowPoint: windowPoint, clickState: Int64(state),
                                            clickGroupID: clickGroupID)
            pairs.append((down, up))
        }

        var focus: SkyLightTargetFocus?
        var posted = 0
        var restorationError: Error?
        do {
            try cancellation.check()
            let targetFocus = try spi.makeTargetFocus(pid: target.processIdentifier, windowID: window.windowID)
            let managedAuthorization = try recheckSkyLightMousePolicy(
                args, action: action, target: target, window: window, capture: capture,
                expectedTargetIdentity: expectedTargetIdentity,
                expectedForegroundIdentity: expectedForegroundIdentity)
            if managedAuthorization {
                guard consumeVisualScreenshot(args) else {
                    throw ToolFailure("The exact screenshot authorization changed before the SkyLight click; capture the target window again.", .staleScreenshot)
                }
            } else {
                consumeVisualScreenshot(args)
            }
            focus = targetFocus
            try spi.beginTargetFocus(targetFocus)
            _ = try validateSkyLightInputContext(target, window: window, capture: capture)
            for pair in pairs {
                try cancellation.check()
                _ = try validateSkyLightInputContext(target, window: window, capture: capture)
                try requireSkyLightClickPointNotProtected(target, window: window, screenPoint: screenPoint, capture: capture)
                try spi.requirePostEventAccess()
                try spi.postMouseEvent(pair.down, to: target.processIdentifier)
                posted += 1
                usleep(backgroundKeyMicroseconds)
                // Always pair an accepted down with its up before checking cancellation or focus again.
                try spi.postMouseEvent(pair.up, to: target.processIdentifier)
                posted += 1
                usleep(backgroundKeyMicroseconds)
            }
            guard let activeFocus = focus else {
                throw ToolFailure("SkyLight focus state was not created; no mouse event was sent.", .internalError)
            }
            try restoreSkyLightTargetFocus(activeFocus)
            _ = try validateSkyLightInputContext(target, window: window, capture: capture)
            focus = nil
        } catch {
            if let activeFocus = focus {
                focus = nil
                do {
                    try restoreSkyLightTargetFocus(activeFocus)
                    _ = try validateSkyLightInputContext(target, window: window, capture: capture)
                }
                catch { restorationError = error }
            }
            if posted > 0 {
                throw ToolFailure("SkyLight posted part or all of the click sequence, but its effect or focus restoration could not be confirmed. Inspect the app before retrying. Original error: \(error.localizedDescription)", .outcomeUnknown)
            }
            if let restorationError {
                throw ToolFailure("No click event was posted, but temporary target focus restoration or post-restoration validation failed: \(restorationError.localizedDescription)", .internalError)
            }
            throw error
        }

        let after = frontmostFromWorkspace()
        let foreground = ForegroundObservation(before: foregroundBefore, after: after)
        return ["action": action, "app": target.localizedName ?? window.appName, "method": "sky_click",
                "event_posted": posted > 0, "delivered": "unknown", "verified": false,
                "window": window.windowRef.map { $0 as Any } ?? NSNull()]
            .merging(foreground.fields) { $1 }
            .merging(["message": "Posted a left-click sequence to the captured window of \(target.localizedName ?? window.appName) through the per-PID SkyLight path. The hardware cursor was not moved. Posting does not confirm receipt or handling; inspect the app before another effect."]) { $1 }
    }

    /// Rechecks a managed screenshot-bound SkyLight mouse route immediately before consuming its token.
    /// Legacy keeps the established token and focus sequence; after authorization the complete click
    /// sequence remains indivisible and follows the existing SkyLight focus restoration path.
    private func recheckSkyLightMousePolicy(
        _ args: [String: Any], action: String, target: NSRunningApplication,
        window: ScreenshotWindowTarget, capture: CaptureSize,
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity?
    ) throws -> Bool {
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState { return false }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        func staleScreenshot() -> ToolFailure {
            ToolFailure("The exact screenshot authorization changed before the SkyLight click; capture the target window again.",
                        .staleScreenshot)
        }

        guard let screenshotID = args["screenshot_id"] as? String,
              screenshotID == capture.screenshotID,
              let currentCapture = lastCapture,
              currentCapture.screenshotID == capture.screenshotID,
              currentCapture.focusedPID == capture.focusedPID,
              currentCapture.focusedProcessStart?.tv_sec == capture.focusedProcessStart?.tv_sec,
              currentCapture.focusedProcessStart?.tv_usec == capture.focusedProcessStart?.tv_usec,
              case .window(let capturedWindow, _) = capture.coordinates,
              case .window(let currentCapturedWindow, _) = currentCapture.coordinates,
              capturedWindow.pid == window.pid,
              capturedWindow.processStart.tv_sec == window.processStart.tv_sec,
              capturedWindow.processStart.tv_usec == window.processStart.tv_usec,
              capturedWindow.windowID == window.windowID,
              screenshotFramesMatch(capturedWindow.frame, window.frame),
              currentCapturedWindow.pid == capturedWindow.pid,
              currentCapturedWindow.processStart.tv_sec == capturedWindow.processStart.tv_sec,
              currentCapturedWindow.processStart.tv_usec == capturedWindow.processStart.tv_usec,
              currentCapturedWindow.windowID == capturedWindow.windowID,
              screenshotFramesMatch(currentCapturedWindow.frame, capturedWindow.frame),
              let expectedTargetIdentity,
              expectedTargetIdentity.pid == Int32(target.processIdentifier),
              expectedTargetIdentity.pid == Int32(window.pid),
              expectedTargetIdentity.processStartSeconds == Int64(window.processStart.tv_sec),
              expectedTargetIdentity.processStartMicroseconds == window.processStart.tv_usec,
              let capturedForegroundPID = capture.focusedPID,
              let capturedForegroundStart = capture.focusedProcessStart,
              let expectedForegroundIdentity,
              expectedForegroundIdentity.pid == capturedForegroundPID,
              expectedForegroundIdentity.processStartSeconds == Int64(capturedForegroundStart.tv_sec),
              expectedForegroundIdentity.processStartMicroseconds == capturedForegroundStart.tv_usec,
              expectedForegroundIdentity.pid != expectedTargetIdentity.pid,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: action),
              operations == [.observation, .backgroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: "mac_mouse", background: true, consumesScreenshotBaseline: true,
                policyState: policyState, capturedWindow: window),
              currentTarget.processIdentifier == target.processIdentifier,
              appAccessPolicyIdentity(currentTarget)?.identity == expectedTargetIdentity,
              appAccessPolicyIdentity(target)?.identity == expectedTargetIdentity else {
            throw staleScreenshot()
        }

        let screenshotWindowIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(capturedWindow.pid),
            processStartSeconds: Int64(capturedWindow.processStart.tv_sec),
            processStartMicroseconds: capturedWindow.processStart.tv_usec,
            bundleIdentifier: expectedTargetIdentity.bundleIdentifier)
        let currentScreenshotWindowIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(currentCapturedWindow.pid),
            processStartSeconds: Int64(currentCapturedWindow.processStart.tv_sec),
            processStartMicroseconds: currentCapturedWindow.processStart.tv_usec,
            bundleIdentifier: expectedTargetIdentity.bundleIdentifier)
        guard AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, screenshotWindowIdentity),
              AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, currentScreenshotWindowIdentity) else {
            throw staleScreenshot()
        }

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy { return false }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedTargetIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }

        guard let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
              foreground.processIdentifier != target.processIdentifier,
              let foregroundIdentity = appAccessPolicyIdentity(foreground)?.identity,
              foregroundIdentity == expectedForegroundIdentity else {
            throw ToolFailure("The foreground app is unknown or changed from the screenshot baseline, so the SkyLight click is refused; the screenshot_id remains available.", .focusLost)
        }
        try cancellation.check()
        return true
    }

    private func skyLightImagePoint(_ args: [String: Any], capture: CaptureSize) throws -> CGPoint {
        let x = try markupNumber(args["x"], name: "x")
        let y = try markupNumber(args["y"], name: "y")
        guard x >= 0, y >= 0, x < Double(capture.width), y < Double(capture.height) else {
            throw ToolFailure("Mouse coordinates are outside the exact background screenshot; no input was sent.")
        }
        return CGPoint(x: x, y: y)
    }

    private func restoreSkyLightTargetFocus(_ focus: SkyLightTargetFocus) throws {
        // A real user switch to the target wins over cleanup of synthetic state; do not alter their foreground.
        guard let current = frontmostFromWorkspace(), !current.isTerminated,
              current.processIdentifier != focus.pid else { return }
        try SkyLightInputSPI.shared.restoreTargetFocus(focus)
    }

    private func elementIsWithinWindow(_ element: AXUIElement, _ window: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<64 {
            if CFEqual(current, window) { return true }
            guard let parent = elementAttribute(current, kAXParentAttribute as CFString),
                  !CFEqual(parent, current) else { return false }
            current = parent
        }
        return false
    }

    private func mouseEvent(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left, clickCount: Int64 = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            throw ToolFailure("Could not create a mouse event; no input was sent.", .internalError)
        }
        event.setIntegerValueField(.mouseEventClickState, value: clickCount)
        return event
    }

    private func indexedCandidateMouseArguments(_ rawArgs: [String: Any], action: String,
                                               method: String, background: Bool) throws -> [String: Any] {
        guard rawArgs.keys.contains("ocr_candidate_index") else { return rawArgs }
        guard let capture = lastCapture else {
            throw ToolFailure("ocr_candidate_index requires the exact latest numbered OCR screenshot.", .staleScreenshot)
        }
        let screenshotID = rawArgs["screenshot_id"] as? String
        let captureIdentityMatches: Bool
        if case .window(let window, _) = capture.coordinates {
            captureIdentityMatches = capture.screenshotID == screenshotID
                && capture.numberedOCRCandidateScreenshotID == capture.screenshotID
                && window.pid > 0 && window.windowID > 0
                && window.processStart.tv_sec > 0
                && (0..<1_000_000).contains(window.processStart.tv_usec)
                && screenshotValidWindowFrame(window.frame)
        } else {
            captureIdentityMatches = false
        }
        let coordinateArguments = Set(rawArgs.keys.filter { ["x", "y", "to_x", "to_y"].contains($0) })
        let point: CGPoint
        do {
            point = try ScreenshotMarkup.indexedCandidateClickPoint(
                rawIndex: rawArgs["ocr_candidate_index"], action: action, background: background,
                method: method, screenshotID: screenshotID,
                numberedScreenshotID: capture.numberedOCRCandidateScreenshotID,
                coordinateArgumentsPresent: coordinateArguments,
                candidateBoundsByIndex: capture.ocrCandidateBoundsByIndex,
                captureIdentityMatches: captureIdentityMatches,
                imageWidth: capture.width, imageHeight: capture.height,
                protectedRects: capture.redactedRects + capture.ocrMarkerRects)
        } catch let error as IndexedCandidateClickError {
            let kind: FailureKind
            switch error {
            case .screenshotMismatch, .staleCapture:
                kind = .staleScreenshot
            case .protectedPoint:
                kind = .unsupported
            default:
                kind = .invalidArgs
            }
            throw ToolFailure(error.errorDescription ?? "The numbered OCR candidate was refused before input.", kind)
        }
        var resolvedArgs = rawArgs
        resolvedArgs.removeValue(forKey: "ocr_candidate_index")
        resolvedArgs["x"] = Double(point.x)
        resolvedArgs["y"] = Double(point.y)
        return resolvedArgs
    }

    private func mouse(_ rawArgs: [String: Any]) throws -> [String: Any] {
        try requireCurtainOff("mouse input")
        guard let action = rawArgs["action"] as? String else { throw ToolFailure("Missing action") }
        guard mouseActions.contains(action) else {
            throw ToolFailure("Invalid mouse action")
        }
        let method: String
        if let raw = rawArgs["method"] {
            guard let value = raw as? String else { throw ToolFailure("method must be auto, mouse, or sky_click.") }
            method = value
        } else {
            method = "auto"
        }
        guard method == "auto" || method == "mouse" || method == "sky_click" else {
            throw ToolFailure("method must be auto, mouse, or sky_click.")
        }
        let background = try backgroundFlag(rawArgs)
        // Keep the coordinate path unchanged unless the caller explicitly supplied an OCR candidate index.
        let args = try indexedCandidateMouseArguments(rawArgs, action: action, method: method,
                                                      background: background)
        if method == "sky_click" {
            guard background else { throw ToolFailure("method=sky_click requires background:true.") }
            let (visualTarget, window) = try visualInputWindow(args, forSkyLightInput: true,
                                                               policyTool: "mac_mouse")
            return try skyLightBackgroundMouse(args, action: action, target: visualTarget, window: window)
        }
        if method == "mouse" {
            guard background else { throw ToolFailure("method=mouse is only available with background:true.") }
            let (visualTarget, window) = try visualInputWindow(args, policyTool: "mac_mouse")
            let authorizationEntry = action == "move" || action == "click" || action == "double_click" || action == "right_click" || action == "drag"
                ? visualMouseAuthorizationEntry(target: visualTarget, window: window) : nil
            return try backgroundVisualMouse(args, action: action, target: visualTarget, window: window,
                                             authorizationEntry: authorizationEntry)
        }
        if background {
            let (visualTarget, window) = try backgroundInputWindow(
                args, requireScreenshotID: false, policyTool: "mac_mouse")
            let authorizationEntry = action == "move" || action == "click" || action == "double_click" || action == "right_click" || action == "drag"
                ? visualMouseAuthorizationEntry(target: visualTarget, window: window) : nil
            do {
                return try backgroundMouse(args, action: action, target: visualTarget)
            } catch is AXMouseUnavailable {
                // AXPress is attempted only after all identity, window, redaction, and lock checks. Only an
                // explicit no-target result or AX error that proves no action ran reaches this fallback.
                return try backgroundVisualMouse(args, action: action, target: visualTarget, window: window,
                                                 authorizationEntry: authorizationEntry)
            }
        }
        let capture = lastCapture
        let target = try nativeInputTarget(args, tool: "mac_mouse", background: false,
                                           consumesScreenshotBaseline: true, capturedCapture: capture)
        let expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?
        if case .legacy = AppAccessPolicyStore.load() {
            expectedTargetIdentity = nil
        } else {
            expectedTargetIdentity = target.flatMap { appAccessPolicyIdentity($0)?.identity }
        }
        guard let capture else { throw ToolFailure("Call mac_screenshot before mac_mouse.", .staleScreenshot) }
        try validateScreenshotID(args, required: false)
        try validateDisplayCapture(capture)
        let startImage = try imagePoint(args)
        let endImage = action == "drag" ? try imagePoint(args, xKey: "to_x", yKey: "to_y") : nil
        try requireUnredactedMousePath(action: action, start: startImage, end: endImage, capture: capture)
        let start = try point(args)
        let end = action == "drag" ? try point(args, xKey: "to_x", yKey: "to_y") : nil
        try requireAccessibility()
        try requireUnlocked()
        let foregroundBefore = focusedApp()
        if let target {
            switch AppAccessPolicyStore.load() {
            case .legacy:
                break
            case .managed, .unavailable:
                try requireUnchangedSinceScreenshot(target)
            }
        }
        if let target { try bringToFront(target) }
        let focused = try confirmFocus(target)
        let receiver = focused.app
        if let target {
            try requireUnchangedSinceScreenshot(target)
            // Moving the pointer sends nothing to an app; a drag may end over another app, as a drop onto Finder does.
            if action != "move" { try requirePoint(start, in: target, what: "The point") }
        } else if action != "move" {
            // Only where it starts: a drag may drop onto any app, as with app.
            try requireSameFrontSinceScreenshot()
            try refuseHost(appAt(start), "The \(action.replacingOccurrences(of: "_", with: " "))")
        }
        try validateDisplayCapture(capture)
        // Every event is created before any is posted, so a failure cannot leave half a click or a button held down.
        var events: [CGEvent] = []
        switch action {
        case "move":
            events = [try mouseEvent(.mouseMoved, at: start)]
        case "click":
            events = [try mouseEvent(.leftMouseDown, at: start), try mouseEvent(.leftMouseUp, at: start)]
        case "double_click":
            for count in Int64(1)...2 {
                events += [try mouseEvent(.leftMouseDown, at: start, clickCount: count),
                           try mouseEvent(.leftMouseUp, at: start, clickCount: count)]
            }
        case "right_click":
            events = [try mouseEvent(.rightMouseDown, at: start, button: .right),
                      try mouseEvent(.rightMouseUp, at: start, button: .right)]
        case "drag":
            guard let end else { throw ToolFailure("Missing drag destination") }
            events = [try mouseEvent(.leftMouseDown, at: start)]
            for step in 1...12 {
                let t = CGFloat(step) / 12
                let current = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                events.append(try mouseEvent(.leftMouseDragged, at: current))
            }
            events.append(try mouseEvent(.leftMouseUp, at: end))
        default: break
        }
        try recheckForegroundMousePolicy(args, action: action, target: target,
                                         capture: capture, expectedIdentity: expectedTargetIdentity)
        for (index, event) in events.enumerated() {
            event.post(tap: .cghidEventTap)
            // Spaces the drag steps out so apps see movement rather than a jump.
            if action == "drag", index > 0, index < events.count - 1 { usleep(12_000) }
        }
        let foregroundAfter = focusedApp()
        let foreground = ForegroundObservation(before: foregroundBefore, after: foregroundAfter).fields
        return ["action": action, "app": receiver, "method": "mouse", "event_posted": true,
                "delivered": "unknown", "verified": false, "window": focused.window.map { $0 as Any } ?? NSNull(),
                "message": target == nil ? "Posted mouse \(action). Core Graphics does not confirm event receipt or app handling; inspect the app before retrying."
                    : "Posted mouse \(action) in \(receiver). Core Graphics does not confirm event receipt or app handling; inspect the app before retrying."]
            .merging(foreground) { $1 }
    }

    /// Rechecks the managed foreground mouse grant and exact receiver before the first event in its group.
    /// Legacy mode keeps the existing route and event behavior.
    private func recheckForegroundMousePolicy(_ args: [String: Any],
                                             action: String,
                                             target: NSRunningApplication?,
                                             capture: CaptureSize,
                                             expectedIdentity: AppAccessPolicyAXProcessIdentity?) throws {
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState { return }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let expectedIdentity,
              let target,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_mouse", background: false, consumesScreenshotBaseline: true, action: action),
              operations == [.observation, .foregroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: "mac_mouse", background: false, consumesScreenshotBaseline: true,
                policyState: policyState, capturedCapture: capture, fallbackTarget: target),
              currentTarget.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              let foreground = focusedApp(),
              let foregroundIdentity = appAccessPolicyIdentity(foreground)?.identity,
              currentTargetIdentity == expectedIdentity,
              dispatchedTargetIdentity == expectedIdentity,
              foregroundIdentity == expectedIdentity else {
            throw deny()
        }

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy { return }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
    }

    private func scroll(_ args: [String: Any]) throws -> [String: Any] {
        try requireCurtainOff("scroll input")
        let vertical = try args["vertical"].map { _ in try number(args, "vertical") } ?? 0
        let horizontal = try args["horizontal"].map { _ in try number(args, "horizontal") } ?? 0
        guard vertical.rounded() == vertical, horizontal.rounded() == horizontal,
              abs(vertical) <= Double(scrollLimit), abs(horizontal) <= Double(scrollLimit),
              vertical != 0 || horizontal != 0 else {
            throw ToolFailure("Scroll values must be nonzero integers from -\(scrollLimit) to \(scrollLimit).")
        }
        let target = try nativeInputTarget(args, tool: "mac_scroll", background: false,
                                           consumesScreenshotBaseline: false)
        let entryPolicy = AppAccessPolicyStore.load()
        let expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?
        if case .legacy = entryPolicy {
            expectedTargetIdentity = nil
        } else {
            expectedTargetIdentity = target.flatMap { appAccessPolicyIdentity($0)?.identity }
        }
        try requireAccessibility()
        try requireUnlocked()
        if let target { try bringToFront(target) }
        let receiver = try confirmFocus(target).app
        guard let pointer = CGEvent(source: nil)?.location else {
            throw ToolFailure("Could not read the pointer position; no input was sent.", .internalError)
        }
        if let target {
            try requirePoint(pointer, in: target, what: "The pointer")
        } else {
            try refuseHost(appAt(pointer), "The scroll")
        }
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                  wheel1: Int32(vertical), wheel2: Int32(horizontal), wheel3: 0) else {
            throw ToolFailure("Could not create a scroll event.", .internalError)
        }
        try recheckForegroundScrollPolicy(args, target: target, expectedIdentity: expectedTargetIdentity)
        event.post(tap: .cghidEventTap)
        return ["vertical": Int(vertical), "horizontal": Int(horizontal), "app": receiver,
                "message": target == nil ? "Scrolled." : "Scrolled in \(receiver)."]
    }

    /// Rechecks the managed foreground scroll grant and exact receiver immediately before its single event.
    /// Legacy mode keeps the existing route and event behavior.
    private func recheckForegroundScrollPolicy(_ args: [String: Any],
                                               target: NSRunningApplication?,
                                               expectedIdentity: AppAccessPolicyAXProcessIdentity?) throws {
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState { return }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let expectedIdentity,
              let target,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_scroll", background: false, consumesScreenshotBaseline: false),
              operations == [.foregroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: "mac_scroll", background: false, consumesScreenshotBaseline: false,
                policyState: policyState, fallbackTarget: target),
              currentTarget.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              let foreground = focusedApp(),
              let foregroundIdentity = appAccessPolicyIdentity(foreground)?.identity,
              currentTargetIdentity == expectedIdentity,
              dispatchedTargetIdentity == expectedIdentity,
              foregroundIdentity == expectedIdentity else {
            throw deny()
        }

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy { return }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
    }

    private func typeText(_ args: [String: Any]) throws -> [String: Any] {
        let background = try backgroundFlag(args)
        guard args["field"] == nil || background else {
            throw ToolFailure("field is only used with background: true; no input was sent.")
        }
        let keyMethod = try selectedKeyMethod(args)
        if !background { try requireCurtainOff("keyboard input") }
        guard let value = args["text"] as? String, !value.isEmpty, value.count <= textLimit else {
            throw ToolFailure("text must contain 1 to \(textLimit) characters.")
        }
        if keyMethod == "sky_key" {
            guard background else { throw ToolFailure("key_method=sky_key requires background:true.") }
            guard args["window"] == nil, args["field"] == nil else {
                throw ToolFailure("key_method=sky_key uses the exact screenshot window and cannot be combined with window or field.")
            }
            return try skyLightTypeText(value, args: args)
        }
        let visual = try visualInputRequested(args)
        if visual { return try visualTypeText(value, args: args) }
        if background {
            let entryPolicyState = AppAccessPolicyStore.load()
            let entryTarget = try nativeInputTarget(
                args, tool: "mac_type_text", background: true,
                consumesScreenshotBaseline: false, policyState: entryPolicyState)
            let expectedTargetIdentity = entryTarget.flatMap {
                appAccessPolicyIdentity($0)?.identity
            }
            let (target, field, foregroundBefore) = try backgroundTarget(
                args, policyTool: "mac_type_text", preauthorizedTarget: entryTarget)
            guard let requiredPolicyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_type_text", background: true, consumesScreenshotBaseline: false) else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            // Up to backgroundUnitsPerEvent UTF-16 units go in one key event, split only between characters.
            var chunks: [String] = [], chunk = ""
            for character in value {
                let units = String(character).utf16.count
                guard units <= backgroundUnitsPerEvent else {
                    throw ToolFailure("The text has a character of \(units) UTF-16 units, such as a long emoji sequence, which background input cannot type whole; no input was sent. Leave out background, or split the text around it.")
                }
                if chunk.utf16.count + units > backgroundUnitsPerEvent, !chunk.isEmpty { chunks.append(chunk); chunk = "" }
                chunk.append(character)
            }
            if !chunk.isEmpty { chunks.append(chunk) }
            var events: [(down: CGEvent, up: CGEvent)] = []
            for piece in chunks {
                var units = Array(piece.utf16)
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                    throw ToolFailure("Could not create a keyboard event; no input was sent.", .internalError)
                }
                for event in [down, up] {
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                }
                events.append((down, up))
            }
            try cancellation.check()
            // Each down/up pair stays together so an interrupted focus check cannot strand a key-down.
            var posted = 0
            for pair in events {
                do {
                    try cancellation.check()
                    try requireUnlocked()
                    try requireBackgroundFocus(target, field, sent: posted)
                    // Keep the request-entry policy mode, exact process identity, and current
                    // grant aligned immediately before each indivisible Unicode down/up pair.
                    try recheckBackgroundAXTypeTextPolicy(
                        args, target: target, entryState: entryPolicyState,
                        expectedIdentity: expectedTargetIdentity,
                        expectedOperations: requiredPolicyOperations)
                } catch {
                    throw partialBackgroundFailure(error, eventsPosted: posted)
                }
                pair.down.postToPid(target.processIdentifier); usleep(backgroundKeyMicroseconds)
                posted += 1
                pair.up.postToPid(target.processIdentifier); usleep(backgroundKeyMicroseconds)
                posted += 1
            }
            usleep(backgroundSettleMicroseconds)
            try requireBackgroundField(target, field, sent: posted)
            let after = backgroundState(field.element)
            let shown: Bool
            if let before = field.value, let current = after.value {
                if let selection = field.selection, selection.location >= 0, selection.length >= 0,
                   selection.location <= before.utf16.count,
                   selection.length <= before.utf16.count - selection.location {
                    let expected = (before as NSString).replacingCharacters(
                        in: NSRange(location: selection.location, length: selection.length), with: value)
                    shown = current == expected
                } else {
                    // No reliable selection range: require newly visible text and a changed value. This is
                    // conservative when the requested text was already present elsewhere in the field.
                    shown = current != before && current.contains(value) && !before.contains(value)
                }
            } else {
                shown = false
            }
            let foreground = ForegroundObservation(before: foregroundBefore, after: focusedApp())
            let name = target.localizedName ?? "the app"
            let verification: String
            if shown {
                verification = "AX read-back shows the field text changed and contains the requested text."
            } else if field.value == nil || after.value == nil {
                verification = "The field text was not readable both before and after, so the result is unverified."
            } else {
                verification = "AX read-back did not show the requested text as a new field value, so the result is unverified."
            }
            return ["characters": value.count, "app": name, "window": field.window ?? NSNull(), "background": true,
                    "verified": shown, "event_posted": true]
                .merging(foreground.fields) { $1 }
                .merging(["message": "Posted text events to \(name)'s focused \(field.role) in the background. \(verification) Core Graphics posting does not confirm event receipt; inspect the field before retrying."]) { $1 }
        }
        let window = try inputWindow(args)
        let target = try nativeInputTarget(args, tool: "mac_type_text", background: false,
                                           consumesScreenshotBaseline: false, fallbackTarget: window?.app)
        let expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?
        if case .legacy = AppAccessPolicyStore.load() {
            expectedTargetIdentity = nil
        } else {
            expectedTargetIdentity = target.flatMap { appAccessPolicyIdentity($0)?.identity }
        }
        try requireAccessibility()
        try requireUnlocked()
        if let target { try bringToFront(target) }
        let pasteboard = NSPasteboard.general
        var savedItems: [NSPasteboardItem] = []
        var totalBytes = 0
        for original in pasteboard.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in original.types {
                guard let data = original.data(forType: type) else {
                    throw ToolFailure("Cannot preserve the current clipboard contents; text entry was cancelled.", .clipboardUnsafe)
                }
                totalBytes += data.count
                guard totalBytes <= 40_000_000 else {
                    throw ToolFailure("The current clipboard is too large to preserve safely; text entry was cancelled.", .clipboardUnsafe)
                }
                copy.setData(data, forType: type)
            }
            savedItems.append(copy)
        }
        // The nspasteboard.org markers ask clipboard history tools not to save the text, which only passes through.
        let item = NSPasteboardItem()
        guard item.setString(value, forType: .string),
              item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")),
              item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) else {
            throw ToolFailure("Could not prepare the text for the clipboard.", .internalError)
        }
        _ = try recheckForegroundTypeTextPolicy(args, target: target,
                                                expectedIdentity: expectedTargetIdentity)
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            pasteboard.clearContents()
            if !savedItems.isEmpty { pasteboard.writeObjects(savedItems) }
            throw ToolFailure("Could not put text on the clipboard.", .internalError)
        }
        let temporaryChangeCount = pasteboard.changeCount
        defer {
            // Do not overwrite a clipboard update made by the user or another app during paste.
            if pasteboard.changeCount == temporaryChangeCount {
                pasteboard.clearContents()
                if !savedItems.isEmpty { pasteboard.writeObjects(savedItems) }
            }
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else {
            throw ToolFailure("Could not create a paste keyboard event.", .internalError)
        }
        let receiver = try confirmFocus(target, window: window?.element, keyboard: true)
        down.flags = .maskCommand
        up.flags = .maskCommand
        let foregroundBefore = try recheckForegroundTypeTextPolicy(
            args, target: target, expectedIdentity: expectedTargetIdentity) ?? focusedApp()
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        usleep(pasteSettleMicroseconds)
        let foreground = ForegroundObservation(before: foregroundBefore, after: focusedApp())
        return ["characters": value.count, "app": receiver.app, "window": receiver.window ?? NSNull(),
                "background": false, "verified": false, "event_posted": true]
            .merging(foreground.fields) { $1 }
            .merging(["message": "Posted Command-V after placing \(value.count) characters on the clipboard for \(receiver.app). Core Graphics does not confirm that the app received or handled the paste; inspect the field before retrying."]) { $1 }
    }

    /// Rechecks the managed foreground text grant and exact receiver before clipboard staging or paste dispatch.
    /// Legacy mode keeps the existing route and clipboard behavior.
    private func recheckForegroundTypeTextPolicy(_ args: [String: Any],
                                                 target: NSRunningApplication?,
                                                 expectedIdentity: AppAccessPolicyAXProcessIdentity?) throws
        -> NSRunningApplication? {
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState { return nil }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let expectedIdentity,
              let target,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_type_text", background: false, consumesScreenshotBaseline: false),
              operations == [.foregroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: "mac_type_text", background: false, consumesScreenshotBaseline: false,
                policyState: policyState, fallbackTarget: target),
              currentTarget.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              let foreground = focusedApp(),
              let foregroundIdentity = appAccessPolicyIdentity(foreground)?.identity,
              currentTargetIdentity == expectedIdentity,
              dispatchedTargetIdentity == expectedIdentity,
              foregroundIdentity == expectedIdentity else {
            throw deny()
        }

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy { return foreground }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
        return foreground
    }

    private func pasteFile(_ args: [String: Any]) throws -> [String: Any] {
        let allowed = Set(["file_path", "app", "background", "screenshot_id", "field"])
        let unexpected = Set(args.keys).subtracting(allowed)
        guard unexpected.isEmpty else {
            throw ToolFailure("\(unexpected.sorted().joined(separator: ", ")) is not used with mac_paste_file.")
        }
        guard let path = args["file_path"] as? String, !path.isEmpty, path.count <= 4096 else {
            throw ToolFailure("file_path must be an absolute local .png or .rtf file path no longer than 4096 characters.")
        }
        return try pastePayload(args, toolName: "mac_paste_file", loadPayload: {
            try ClipboardFilePayload.load(path: path)
        })
    }

    private func pasteClipboard(_ args: [String: Any]) throws -> [String: Any] {
        let allowed = Set(["format", "app", "background", "screenshot_id", "field"])
        let unexpected = Set(args.keys).subtracting(allowed)
        guard unexpected.isEmpty else {
            throw ToolFailure("\(unexpected.sorted().joined(separator: ", ")) is not used with mac_paste_clipboard.")
        }
        guard let formatName = args["format"] as? String,
              ClipboardFilePayload.Format(rawValue: formatName) != nil else {
            throw ToolFailure("format must be exactly png or rtf.", .invalidArgs, delivered: false)
        }
        return try pastePayload(args, toolName: "mac_paste_clipboard", loadPayload: {
            try ClipboardFilePayload.readClipboard(formatName: formatName, from: .general)
        })
    }

    private func pastePayload(_ args: [String: Any],
                              toolName: String,
                              loadPayload: () throws -> ClipboardFilePayload) throws -> [String: Any] {
        guard let rawBackground = args["background"] as? NSNumber,
              CFGetTypeID(rawBackground) == CFBooleanGetTypeID(), rawBackground.boolValue else {
            throw ToolFailure("\(toolName) requires background:true and never activates the target.")
        }
        guard let screenshotID = args["screenshot_id"] as? String, !screenshotID.isEmpty else {
            throw ToolFailure("Pass the fresh screenshot_id from the latest background mac_screenshot or mac_screenshot_markup call.", .staleScreenshot)
        }

        try validateScreenshotID(args, required: true)
        let (target, window) = try backgroundInputWindow(args, requireScreenshotID: true,
                                                         policyTool: toolName)
        guard let capture = lastCapture, capture.screenshotID == screenshotID,
              case .window(_, let topology) = capture.coordinates else {
            throw ToolFailure("\(toolName) requires the exact latest background window screenshot; no clipboard or input was changed.", .staleScreenshot)
        }
        guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
            throw ToolFailure("Clipboard paste is disabled for a system authentication app.", .unsupported)
        }
        guard let foregroundBefore = frontmostFromWorkspace(), !foregroundBefore.isTerminated else {
            throw ToolFailure("The foreground app could not be confirmed; no clipboard or input was changed.", .focusLost)
        }
        guard let capturedForegroundPID = capture.focusedPID,
              let capturedForegroundStart = capture.focusedProcessStart,
              foregroundBefore.processIdentifier == capturedForegroundPID,
              let foregroundStart = processStartTime(capturedForegroundPID),
              foregroundStart.tv_sec == capturedForegroundStart.tv_sec,
              foregroundStart.tv_usec == capturedForegroundStart.tv_usec else {
            throw ToolFailure("The foreground app changed since the screenshot; no clipboard or input was changed.", .staleScreenshot)
        }

        let entryPolicy = AppAccessPolicyStore.load()
        let expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?
        let expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity?
        switch entryPolicy {
        case .legacy:
            expectedTargetIdentity = nil
            expectedForegroundIdentity = nil
        case .unavailable:
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        case .managed:
            guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: toolName, background: true, consumesScreenshotBaseline: true),
                  operations == [.observation, .backgroundInput],
                  AppAccessPolicyEnforcement.allows(
                    entryPolicy, bundleIdentifier: target.bundleIdentifier, operations: operations),
                  let targetIdentity = appAccessPolicyIdentity(target)?.identity,
                  targetIdentity.pid == Int32(window.pid),
                  targetIdentity.processStartSeconds == Int64(window.processStart.tv_sec),
                  targetIdentity.processStartMicroseconds == window.processStart.tv_usec,
                  let foregroundIdentity = appAccessPolicyIdentity(foregroundBefore)?.identity,
                  foregroundIdentity.pid == capturedForegroundPID,
                  foregroundIdentity.processStartSeconds == Int64(capturedForegroundStart.tv_sec),
                  foregroundIdentity.processStartMicroseconds == capturedForegroundStart.tv_usec else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            expectedTargetIdentity = targetIdentity
            expectedForegroundIdentity = foregroundIdentity
        }

        let field: BackgroundField?
        let initialResponder: AXUIElement?
        if args["field"] != nil {
            let (fieldTarget, selectedField, observedForeground) =
                try backgroundTarget(args, policyTool: toolName, preauthorizedTarget: target)
            guard fieldTarget.processIdentifier == target.processIdentifier,
                  observedForeground?.processIdentifier == foregroundBefore.processIdentifier,
                  let captureWindow = window.element,
                  elementIsWithinWindow(selectedField.element, captureWindow) else {
                throw ToolFailure("The focused AX field is not proven to belong to the exact screenshot window; no clipboard or input was changed.", .staleRef)
            }
            field = selectedField
            initialResponder = selectedField.element
        } else {
            let visual = try visualBackgroundTarget(args, policyTool: toolName)
            guard visual.target.processIdentifier == target.processIdentifier,
                  visual.window.windowID == window.windowID,
                  visual.window.processStart.tv_sec == window.processStart.tv_sec,
                  visual.window.processStart.tv_usec == window.processStart.tv_usec,
                  visual.foregroundBefore.processIdentifier == foregroundBefore.processIdentifier else {
                throw ToolFailure("The visual target no longer matches the exact screenshot app, window, or foreground; no clipboard or input was changed.", .staleScreenshot)
            }
            field = nil
            initialResponder = visual.focusedElement
        }

        let payload: ClipboardFilePayload
        do {
            payload = try loadPayload()
        } catch let transferError as ClipboardFileTransferError {
            let failureKind: FailureKind = toolName == "mac_paste_clipboard" ? .clipboardUnsafe : .invalidArgs
            throw ToolFailure(transferError.localizedDescription, failureKind, delivered: false)
        } catch {
            throw ToolFailure(error.localizedDescription, .clipboardUnsafe, delivered: false)
        }
        let pasteboardItem: NSPasteboardItem
        do {
            pasteboardItem = try payload.makePasteboardItem()
        } catch {
            throw ToolFailure(error.localizedDescription, .internalError)
        }

        guard let pasteKeyCode = (layoutKeyCodes() ?? usKeyCodes)["v"] else {
            throw ToolFailure("The current keyboard layout does not expose the Command-V key; no clipboard or input was changed.", .unsupported)
        }
        let down = try windowBoundVisualEvent(window: window, keyDown: true, characters: "v",
                                              charactersIgnoringModifiers: "v", keyCode: pasteKeyCode,
                                              flags: .maskCommand)
        let up = try windowBoundVisualEvent(window: window, keyDown: false, characters: "v",
                                            charactersIgnoringModifiers: "v", keyCode: pasteKeyCode,
                                            flags: .maskCommand)

        func validateTarget(requireScreenshotToken: Bool) throws {
            try cancellation.check()
            try requireAccessibility()
            try requireUnlocked()
            try requireCurtainOff("clipboard paste")
            guard !IsSecureEventInputEnabled() else {
                throw ToolFailure("Secure Event Input is active; clipboard paste was stopped.", .unsupported)
            }
            guard !SkyLightInputPolicy.isProtectedAuthenticationTarget(bundleIdentifier: target.bundleIdentifier) else {
                throw ToolFailure("Clipboard paste is disabled for a system authentication app.", .unsupported)
            }
            if requireScreenshotToken {
                try validateScreenshotID(args, required: true)
                let current = try backgroundInputWindow(args, requireScreenshotID: true,
                                                        policyTool: toolName)
                guard current.target.processIdentifier == target.processIdentifier,
                      current.window.windowID == window.windowID,
                      current.window.processStart.tv_sec == window.processStart.tv_sec,
                      current.window.processStart.tv_usec == window.processStart.tv_usec,
                      screenshotFramesMatch(current.window.frame, window.frame) else {
                    throw ToolFailure("The exact screenshot app window changed before paste; no key was sent.", .staleScreenshot)
                }
            } else {
                _ = try validateBackgroundWindow(window, topology: topology)
            }
            guard let currentForeground = frontmostFromWorkspace(), !currentForeground.isTerminated,
                  currentForeground.processIdentifier == capturedForegroundPID,
                  let currentForegroundStart = processStartTime(currentForeground.processIdentifier),
                  currentForegroundStart.tv_sec == capturedForegroundStart.tv_sec,
                  currentForegroundStart.tv_usec == capturedForegroundStart.tv_usec else {
                throw ToolFailure("The foreground app changed since the screenshot or focus check; no further input was sent.", .focusLost)
            }
            if let field {
                try requireBackgroundFocus(target, field, sent: 0)
                guard let captureWindow = window.element,
                      elementIsWithinWindow(field.element, captureWindow) else {
                    throw ToolFailure("The focused AX field no longer belongs to the screenshot window; no key was sent.", .staleRef)
                }
            } else {
                let route = try visualKeyboardRoute(target, window,
                                                    expectedForegroundPID: capturedForegroundPID)
                guard sameVisualResponder(initialResponder, route.focusedElement) else {
                    throw ToolFailure("The keyboard responder changed since the screenshot focus check; no key was sent.", .focusLost)
                }
            }
        }

        try validateTarget(requireScreenshotToken: true)
        let pasteboard = NSPasteboard.general
        guard ClipboardSourceReadPolicy.sourceStillCurrent(sourceChangeCount: payload.sourceChangeCount,
                                                            currentChangeCount: pasteboard.changeCount) else {
            throw ToolFailure("The clipboard changed after the selected source was read; no payload was pasted and the newer contents were preserved.",
                              .clipboardUnsafe, delivered: false)
        }
        let clipboardSnapshot: ClipboardSnapshot
        do {
            clipboardSnapshot = try ClipboardSnapshot.capture(from: pasteboard)
        } catch {
            throw ToolFailure(error.localizedDescription, .clipboardUnsafe)
        }

        guard pasteboard.changeCount == clipboardSnapshot.changeCount,
              ClipboardSourceReadPolicy.sourceStillCurrent(sourceChangeCount: payload.sourceChangeCount,
                                                           currentChangeCount: clipboardSnapshot.changeCount) else {
            throw ToolFailure("The clipboard changed while its contents were being saved; no clipboard write or paste was attempted.", .clipboardUnsafe)
        }
        try recheckPastePayloadPolicyBeforeStaging(
            args, toolName: toolName, target: target, window: window, capture: capture,
            expectedTargetIdentity: expectedTargetIdentity,
            expectedForegroundIdentity: expectedForegroundIdentity)
        guard pasteboard.writeObjects([pasteboardItem]) else {
            throw ToolFailure("The selected payload could not be placed on the clipboard; no paste was attempted.", .clipboardUnsafe)
        }
        let temporaryChangeCount = pasteboard.changeCount
        let selectedPayloadStillOnClipboard = pasteboard.data(forType: payload.format.pasteboardType) == payload.data
        let countAfterClipboardRead = pasteboard.changeCount
        if !selectedPayloadStillOnClipboard || countAfterClipboardRead != temporaryChangeCount {
            let newerClipboardChangeObserved = ClipboardRestorePolicy.newerClipboardChangeObserved(
                temporaryChangeCount: temporaryChangeCount,
                currentChangeCount: countAfterClipboardRead
            )
            let clipboardRestored = !newerClipboardChangeObserved && clipboardSnapshot.restore(to: pasteboard)
            var failure = ToolFailure("The clipboard no longer contains the selected payload; no paste event was sent. Inspect the clipboard before retrying.", .clipboardUnsafe)
            failure.details["event_posted"] = false
            failure.details["delivered"] = false
            failure.details["verified"] = false
            failure.details["clipboard_restored"] = clipboardRestored
            failure.details["clipboard_change_preserved"] = newerClipboardChangeObserved
            throw failure
        }

        var eventPosted = false
        var result: [String: Any] = [:]
        var operationFailure: Error?
        do {
            try validateTarget(requireScreenshotToken: true)
            guard pasteboard.changeCount == temporaryChangeCount,
                  pasteboard.data(forType: payload.format.pasteboardType) == payload.data,
                  pasteboard.changeCount == temporaryChangeCount else {
                throw ToolFailure("The clipboard changed before Command-V; its newer contents were preserved and no paste event was sent.", .clipboardUnsafe)
            }
            consumeVisualScreenshot(args)
            down.event.postToPid(target.processIdentifier)
            usleep(backgroundKeyMicroseconds)
            up.event.postToPid(target.processIdentifier)
            eventPosted = true
            usleep(pasteSettleMicroseconds)
            try validateTarget(requireScreenshotToken: false)
            let foregroundAfter = frontmostFromWorkspace()
            result = ["format": payload.format.rawValue, "bytes": payload.byteCount,
                      "app": target.localizedName ?? window.appName,
                      "window": window.title ?? NSNull(), "background": true,
                      "event_posted": true, "delivered": "unknown", "verified": false]
                .merging(ForegroundObservation(before: foregroundBefore, after: foregroundAfter).fields) { $1 }
                .merging(["message": "Posted Command-V with the selected \(payload.format.rawValue.uppercased()) payload to the exact background window. App receipt and handling are unverified. The clipboard was restored only if its change count stayed unchanged; any newer clipboard content was left untouched. Inspect the target before retrying."]) { $1 }
        } catch {
            operationFailure = error
        }

        let mayRestoreClipboard = ClipboardRestorePolicy.shouldRestore(
            temporaryChangeCount: temporaryChangeCount,
            currentChangeCount: pasteboard.changeCount
        )
        var clipboardRestored = false
        if mayRestoreClipboard {
            clipboardRestored = clipboardSnapshot.restore(to: pasteboard)
        }
        if let operationFailure {
            if eventPosted {
                var failure = ToolFailure("The Command-V attempt may have reached the target, but its result is unknown. Inspect the exact window before retrying. \(operationFailure.localizedDescription)", .outcomeUnknown)
                failure.details["event_posted"] = true
                failure.details["delivered"] = "unknown"
                failure.details["clipboard_restored"] = clipboardRestored
                failure.details["clipboard_change_preserved"] = !mayRestoreClipboard
                throw failure
            }
            if mayRestoreClipboard && !clipboardRestored {
                throw ToolFailure("Paste was stopped before Command-V, but the original clipboard could not be restored safely. No application event was posted.", .clipboardUnsafe)
            }
            var failure = operationFailure as? ToolFailure
                ?? ToolFailure(String(describing: operationFailure), .outcomeUnknown)
            failure.details["event_posted"] = false
            failure.details["delivered"] = false
            failure.details["verified"] = false
            failure.details["clipboard_restored"] = clipboardRestored
            failure.details["clipboard_change_preserved"] = !mayRestoreClipboard
            throw failure
        }
        guard mayRestoreClipboard == clipboardRestored else {
            var failure = ToolFailure("Command-V was posted, but the original clipboard could not be restored. Inspect the target before retrying.", .outcomeUnknown)
            failure.details["event_posted"] = eventPosted
            failure.details["delivered"] = "unknown"
            failure.details["clipboard_restored"] = false
            failure.details["clipboard_change_preserved"] = !mayRestoreClipboard
            throw failure
        }
        result["clipboard_restored"] = clipboardRestored
        result["clipboard_change_preserved"] = !mayRestoreClipboard
        return result
    }

    /// Rechecks the screenshot-bound managed paste grant and exact identities immediately before
    /// writing the temporary payload. Legacy mode retains its existing clipboard and input flow.
    private func recheckPastePayloadPolicyBeforeStaging(
        _ args: [String: Any], toolName: String, target: NSRunningApplication,
        window: ScreenshotWindowTarget, capture: CaptureSize,
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity?
    ) throws {
        try cancellation.check()
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState {
            try cancellation.check()
            return
        }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        func staleScreenshot() -> ToolFailure {
            ToolFailure("The exact screenshot authorization changed before clipboard staging; no payload was written.",
                        .staleScreenshot)
        }
        func sameWindowIdentity(_ candidate: ScreenshotWindowTarget) -> Bool {
            candidate.pid == window.pid &&
                candidate.processStart.tv_sec == window.processStart.tv_sec &&
                candidate.processStart.tv_usec == window.processStart.tv_usec &&
                candidate.windowID == window.windowID &&
                screenshotFramesMatch(candidate.frame, window.frame)
        }

        guard let expectedTargetIdentity,
              let expectedForegroundIdentity,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: toolName, background: true, consumesScreenshotBaseline: true),
              operations == [.observation, .backgroundInput],
              expectedTargetIdentity.pid == Int32(target.processIdentifier),
              expectedTargetIdentity.pid == Int32(window.pid),
              expectedTargetIdentity.processStartSeconds == Int64(window.processStart.tv_sec),
              expectedTargetIdentity.processStartMicroseconds == window.processStart.tv_usec,
              expectedForegroundIdentity.pid == capture.focusedPID,
              expectedForegroundIdentity.processStartSeconds == capture.focusedProcessStart.map { Int64($0.tv_sec) },
              expectedForegroundIdentity.processStartMicroseconds == capture.focusedProcessStart?.tv_usec else {
            throw deny()
        }

        guard let screenshotID = args["screenshot_id"] as? String,
              screenshotID == capture.screenshotID,
              let currentCapture = lastCapture,
              currentCapture.screenshotID == capture.screenshotID,
              currentCapture.focusedPID == capture.focusedPID,
              currentCapture.focusedProcessStart?.tv_sec == capture.focusedProcessStart?.tv_sec,
              currentCapture.focusedProcessStart?.tv_usec == capture.focusedProcessStart?.tv_usec,
              case .window(let capturedWindow, _) = capture.coordinates,
              case .window(let currentCapturedWindow, _) = currentCapture.coordinates,
              sameWindowIdentity(capturedWindow),
              sameWindowIdentity(currentCapturedWindow) else {
            throw staleScreenshot()
        }
        try validateScreenshotID(args, required: true)

        let currentRoute = try backgroundInputWindow(args, requireScreenshotID: true,
                                                     policyTool: toolName)
        guard sameWindowIdentity(currentRoute.window),
              currentRoute.target.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentRoute.target)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              currentTargetIdentity == expectedTargetIdentity,
              dispatchedTargetIdentity == expectedTargetIdentity else {
            throw staleScreenshot()
        }

        let screenshotWindowIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(capturedWindow.pid),
            processStartSeconds: Int64(capturedWindow.processStart.tv_sec),
            processStartMicroseconds: capturedWindow.processStart.tv_usec,
            bundleIdentifier: expectedTargetIdentity.bundleIdentifier)
        let currentScreenshotWindowIdentity = AppAccessPolicyAXProcessIdentity(
            pid: Int32(currentCapturedWindow.pid),
            processStartSeconds: Int64(currentCapturedWindow.processStart.tv_sec),
            processStartMicroseconds: currentCapturedWindow.processStart.tv_usec,
            bundleIdentifier: expectedTargetIdentity.bundleIdentifier)
        guard AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, screenshotWindowIdentity),
              AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, currentScreenshotWindowIdentity) else {
            throw staleScreenshot()
        }

        guard let currentForeground = frontmostFromWorkspace(), !currentForeground.isTerminated,
              let currentForegroundIdentity = appAccessPolicyIdentity(currentForeground)?.identity,
              currentForegroundIdentity == expectedForegroundIdentity else {
            throw ToolFailure("The foreground app changed since the screenshot; clipboard staging was refused.",
                              .focusLost)
        }

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy {
            try cancellation.check()
            return
        }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedTargetIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
    }


    private func key(_ args: [String: Any]) throws -> [String: Any] {
        guard let keyName = (args["key"] as? String)?.lowercased(), !keyName.isEmpty else {
            throw ToolFailure("key must be a character or a key name.")
        }
        let code: CGKeyCode
        if let named = namedKeyCodes[keyName] {
            code = named
        } else if keyName.count == 1, let typed = (layoutKeyCodes() ?? usKeyCodes)[keyName] {
            code = typed
        } else if keyName.count == 1 {
            throw ToolFailure("No key on the current keyboard layout types \(keyName) without shift or option. Give the key that does, with modifiers, such as key 1 with modifiers [shift] for ! on a US keyboard, or use mac_type_text to type text.")
        } else {
            throw ToolFailure("Unsupported key. Use a character, such as a, 7, or /, or one of \(namedKeys.joined(separator: ", ")).")
        }
        guard args["modifiers"] == nil || args["modifiers"] is [String] else {
            throw ToolFailure("modifiers must be an array of modifier names; no key was sent.")
        }
        let names = args["modifiers"] as? [String] ?? []
        guard names.count <= keyModifiers.count, Set(names).count == names.count,
              names.allSatisfy({ keyModifiers.contains($0) }) else {
            throw ToolFailure("Invalid modifiers")
        }
        let background = try backgroundFlag(args)
        guard args["field"] == nil || background else {
            throw ToolFailure("field is only used with background: true; no key was sent.")
        }
        let keyMethod = try selectedKeyMethod(args)
        var flags: CGEventFlags = []
        if names.contains("cmd") { flags.insert(.maskCommand) }
        if names.contains("shift") { flags.insert(.maskShift) }
        if names.contains("alt") { flags.insert(.maskAlternate) }
        if names.contains("ctrl") { flags.insert(.maskControl) }
        if keyMethod == "sky_key" {
            guard background else { throw ToolFailure("key_method=sky_key requires background:true.") }
            guard args["window"] == nil, args["field"] == nil else {
                throw ToolFailure("key_method=sky_key uses the exact screenshot window and cannot be combined with window or field.")
            }
            guard SkyLightInputPolicy.supportsEditingKey(keyName, modifiers: names) else {
                throw ToolFailure("key_method=sky_key supports text editing keys with optional shift only; menu shortcuts and other chords are out of scope and no key was sent.", .unsupported)
            }
            return try skyLightKey(keyName, code: code, modifiers: names, flags: flags, args: args)
        }
        let visual = try visualInputRequested(args)
        if background {
            if visual { return try visualKey(keyName, code: code, modifiers: names, flags: flags, args: args) }
            let entryPolicyState = AppAccessPolicyStore.load()
            if names.contains(where: { ["cmd", "ctrl"].contains($0) }) {
                guard args["field"] == nil else {
                    throw ToolFailure("field cannot be combined with a background cmd/ctrl shortcut, which does not target a text field; no key was sent.")
                }
                let (target, targetIdentity) = try backgroundShortcutApp(
                    args, policyState: entryPolicyState)
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                    throw ToolFailure("Could not create a keyboard event.", .internalError)
                }
                try cancellation.check()
                guard let originalForeground = focusedApp() else {
                    throw ToolFailure("Could not determine which app is in front, so the background shortcut was not sent. Check Accessibility permission.", .focusLost)
                }
                guard originalForeground.processIdentifier != target.processIdentifier else {
                    throw ToolFailure("\(target.localizedName ?? "The target app") is already in front; background shortcuts require a different known app in front. No input was sent.", .unsupported)
                }
                try recheckBackgroundKeyPolicy(
                    args, target: target, entryState: entryPolicyState,
                    expectedIdentity: targetIdentity)
                down.flags = flags
                up.flags = flags
                down.postToPid(target.processIdentifier)
                usleep(backgroundKeyMicroseconds)
                up.postToPid(target.processIdentifier)
                usleep(backgroundSettleMicroseconds)
                let keys = (names + [keyName]).joined(separator: "+")
                let name = target.localizedName ?? "the app"
                let foreground = backgroundShortcutForegroundNote(original: originalForeground, target: target)
                return ["keys": keys, "app": name, "window": NSNull(), "background": true,
                        "verified": false, "event_posted": true]
                    .merging(foreground.evidence.fields) { $1 }
                    .merging(["message": "Posted a process-targeted attempt for \(keys) to \(name). Core Graphics does not confirm event receipt or app handling; inspect the app before retrying.\(foreground.note)"]) { $1 }
            }
            guard let initialTarget = try nativeInputTarget(
                args, tool: "mac_key", background: true, consumesScreenshotBaseline: false,
                policyState: entryPolicyState) else {
                throw ToolFailure("With background, app is required: it names the app whose focused field gets the input.")
            }
            let targetIdentity = appAccessPolicyIdentity(initialTarget)?.identity
            let (target, field, foregroundBefore) = try backgroundTarget(
                args, policyTool: "mac_key", preauthorizedTarget: initialTarget)
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                throw ToolFailure("Could not create a keyboard event.", .internalError)
            }
            down.flags = flags
            up.flags = flags
            try cancellation.check()
            try requireBackgroundFocus(target, field, sent: 0)
            try recheckBackgroundKeyPolicy(
                args, target: target, entryState: entryPolicyState,
                expectedIdentity: targetIdentity)
            down.postToPid(target.processIdentifier)
            usleep(backgroundKeyMicroseconds)
            up.postToPid(target.processIdentifier)
            usleep(backgroundSettleMicroseconds)
            try requireBackgroundField(target, field, sent: 2)
            let after = backgroundState(field.element)
            let valueChanged: Bool
            if let before = field.value, let current = after.value { valueChanged = current != before }
            else { valueChanged = false }
            let selectionChanged: Bool
            if let before = field.selection, let current = after.selection {
                selectionChanged = current.location != before.location || current.length != before.length
            } else { selectionChanged = false }
            let changed = valueChanged || selectionChanged
            let foreground = ForegroundObservation(before: foregroundBefore, after: focusedApp())
            let keys = (names + [keyName]).joined(separator: "+")
            let name = target.localizedName ?? "the app"
            let verification: String
            if changed {
                verification = "AX read-back shows the focused field's text or selection changed."
            } else if (field.value == nil || after.value == nil) && (field.selection == nil || after.selection == nil) {
                verification = "The field text and selection could not be compared before and after, so the result is unverified."
            } else {
                verification = "AX read-back shows no text or selection change; this does not confirm or rule out the key's effect."
            }
            return ["keys": keys, "app": name, "window": field.window ?? NSNull(), "background": true,
                    "verified": changed, "event_posted": true]
                .merging(foreground.fields) { $1 }
                .merging(["message": "Posted \(keys) to \(name)'s focused \(field.role) in the background. \(verification) Core Graphics posting does not confirm event receipt or app handling; inspect before retrying."]) { $1 }
        }
        try requireCurtainOff("keyboard input")
        let window = try inputWindow(args)
        let target = try nativeInputTarget(args, tool: "mac_key", background: false,
                                           consumesScreenshotBaseline: false, fallbackTarget: window?.app)
        let targetIdentity = target.flatMap { appAccessPolicyIdentity($0)?.identity }
        try requireAccessibility()
        try requireUnlocked()
        if let target { try bringToFront(target) }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw ToolFailure("Could not create a keyboard event.", .internalError)
        }
        let receiver = try confirmFocus(target, window: window?.element, keyboard: true)
        let foregroundBefore = focusedApp()
        down.flags = flags
        up.flags = flags
        try recheckForegroundKeyPolicy(args, target: target, expectedIdentity: targetIdentity)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        let foreground = ForegroundObservation(before: foregroundBefore, after: focusedApp())
        let keys = (names + [keyName]).joined(separator: "+")
        return ["keys": keys, "app": receiver.app, "window": receiver.window ?? NSNull(), "background": false,
                "verified": false, "event_posted": true]
            .merging(foreground.fields) { $1 }
            .merging(["message": "Posted key events for \(keys) to the system input stream while \(receiver.app) was focused. Core Graphics does not confirm event receipt or app handling; inspect before retrying."]) { $1 }
    }

    private func backgroundFlag(_ args: [String: Any]) throws -> Bool {
        guard let value = args["background"] else { return false }
        guard let flag = value as? Bool else { throw ToolFailure("background must be true or false.") }
        return flag
    }

    private func selectedKeyMethod(_ args: [String: Any]) throws -> String {
        guard let raw = args["key_method"] else { return "auto" }
        guard let value = raw as? String, value == "auto" || value == "sky_key" else {
            throw ToolFailure("key_method must be auto or sky_key.")
        }
        return value
    }

    private func visualInputRequested(_ args: [String: Any]) throws -> Bool {
        guard let rawID = args["screenshot_id"] else { return false }
        guard let screenshotID = rawID as? String,
              !screenshotID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolFailure("screenshot_id must be the opaque ID from a fresh successful background window screenshot; no key was sent.")
        }
        guard let rawBackground = args["background"] as? NSNumber,
              CFGetTypeID(rawBackground) == CFBooleanGetTypeID(), rawBackground.boolValue else {
            throw ToolFailure("screenshot_id is only used with background:true; no keyboard input was sent.")
        }
        guard args["app"] is String else {
            throw ToolFailure("The visual keyboard fallback requires app to name the screenshot's running app; no key was sent.")
        }
        guard args["window"] == nil else {
            throw ToolFailure("screenshot_id cannot be combined with window; it names the exact latest captured window. No keyboard input was sent.")
        }
        guard args["field"] == nil else {
            throw ToolFailure("screenshot_id and field are separate safeguards and cannot be combined. Use field for the exact AX ref path, or screenshot_id for the explicit visual path; no keyboard input was sent.")
        }
        return true
    }

    @discardableResult
    private func consumeVisualScreenshot(_ args: [String: Any]) -> Bool {
        guard let screenshotID = args["screenshot_id"] as? String,
              let capture = lastCapture, capture.screenshotID == screenshotID else { return false }
        // A visual screenshot authorizes one input attempt. Consume it before temporary focus or the first
        // posted event so a partial focus/error path cannot reuse the same visual baseline.
        lastCapture = nil
        return true
    }

    private func visualRecoverySteps(_ appName: String) -> [String] {
        [
            "If AX has no usable tree for a visible target, call mac_computer_use with app \"\(appName)\" and action=screenshot; the native visual path does not use AX tree or hit-test calls. Screen Recording is still required, and input still requires Accessibility and event-post permission.",
            "Inspect that image, then perform one mac_computer_use action with its screenshot_id; each action consumes the ID and returns updated pixels with a fresh ID. Typing requires a visual click in the same window.",
            "A partial AX result does not prove an element is absent. When AX exposes the control, inspect it with mac_ui_tree or mac_find and use mac_ax_action.",
            "Call mac_screenshot or mac_screenshot_markup with app \"\(appName)\" and background:true, then inspect the returned image and screenshot_id.",
            "If needed, use mac_mouse with background:true, method:\"mouse\", the same app, that screenshot_id, and coordinates from the image.",
            "After the click, capture and inspect a new background window screenshot; use its new screenshot_id for mac_key or mac_type_text.",
            "Inspect the app before another effect. Never repeat Enter, Return, or an OUTCOME_UNKNOWN action without checking whether it already happened."
        ]
    }

    private func visualKeyboardFailure(_ message: String, _ kind: FailureKind, appName: String) -> ToolFailure {
        var failure = ToolFailure(message, kind)
        failure.details["visual_recovery"] = visualRecoverySteps(appName)
        return failure
    }

    private func visualBackgroundTarget(_ args: [String: Any],
                                        policyTool: String,
                                        expectedRoute: VisualKeyboardExpectation? = nil) throws ->
        (target: NSRunningApplication, window: ScreenshotWindowTarget,
         foregroundBefore: NSRunningApplication, focusedElement: AXUIElement?) {
        let (target, window) = try visualInputWindow(args, policyTool: policyTool)
        if let expectedRoute,
           (target.processIdentifier != expectedRoute.targetPID || window.windowID != expectedRoute.windowID) {
            throw visualKeyboardFailure("The screenshot no longer identifies the exact app window selected for the visual key attempt; no key was sent.", .staleScreenshot, appName: target.localizedName ?? window.appName)
        }
        try requireAccessibility()
        try requireUnlocked()
        try requireCurtainOff("visual background keyboard input")
        let route = try visualKeyboardRoute(target, window,
                                            expectedForegroundPID: expectedRoute?.foregroundPID)
        if let expectedRoute, !sameVisualResponder(expectedRoute.responder, route.focusedElement) {
            throw visualKeyboardFailure("The keyboard responder changed after the visual target was selected; no key was sent.", .focusLost, appName: target.localizedName ?? window.appName)
        }
        return (target, window, route.foregroundApp, route.focusedElement)
    }

    // The visual path validates this exact current key window or the app's unique visible window before
    // each process-targeted event. The event carries the captured window number, but posting never confirms
    // that the app received or handled it.
    private func visualKeyboardRoute(_ target: NSRunningApplication, _ window: ScreenshotWindowTarget,
                                    expectedForegroundPID: pid_t? = nil) throws ->
        (window: AXUIElement?, focusedElement: AXUIElement?, foregroundApp: NSRunningApplication,
         keyWindowConfirmed: Bool) {
        let name = target.localizedName ?? window.appName
        guard target.processIdentifier == window.pid,
              let processStart = processStartTime(window.pid),
              processStart.tv_sec == window.processStart.tv_sec,
              processStart.tv_usec == window.processStart.tv_usec else {
            throw visualKeyboardFailure("The app quit or relaunched after the screenshot; no keyboard input was sent. Capture it again.", .staleScreenshot, appName: name)
        }
        try requireUnlocked()
        try requireCurtainOff("visual background keyboard input")
        guard !IsSecureEventInputEnabled() else {
            throw visualKeyboardFailure("Secure Event Input is active, so visual keyboard input is refused; no key was sent.", .unsupported, appName: name)
        }
        guard let foregroundApp = frontmostFromWorkspace(), !foregroundApp.isTerminated,
              foregroundApp.processIdentifier != target.processIdentifier else {
            throw visualKeyboardFailure("The foreground app is unknown or is the named target, so background routing cannot be confirmed; no keyboard input was sent. Check focus and retry only while another app is known to be in front.", .focusLost, appName: name)
        }
        if let expectedForegroundPID,
           foregroundApp.processIdentifier != expectedForegroundPID {
            throw visualKeyboardFailure("The foreground app changed during visual keyboard input; no later key was sent. Inspect the app before retrying.", .focusLost, appName: name)
        }
        let appElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)

        let focusWindowRead = readWindowElement(appElement, kAXFocusedWindowAttribute as String)
        let routeWindow: AXUIElement?
        var keyWindowConfirmed = false
        switch focusWindowRead.1 {
        case .success:
            guard let focusedWindow = focusWindowRead.0, try visualWindowMatches(focusedWindow, window) else {
                throw visualKeyboardFailure("\(name)'s current key window is not the exact window in the latest screenshot; no keyboard input was sent. Click the intended visible field, capture a fresh window screenshot, and inspect it.", .focusLost, appName: name)
            }
            routeWindow = focusedWindow
            keyWindowConfirmed = true
        case .noValue, .unsupported:
            try requireSoleVisualWindow(target, window, appElement: appElement)
            routeWindow = window.element
        case .appNotAnswering, .readError:
            throw visualKeyboardFailure("\(name) did not answer the focused-window Accessibility query, so keyboard routing is ambiguous; no input was sent. Inspect a fresh screenshot and try again only after confirming the target.", .appUnresponsive, appName: name)
        }

        let focusedRead = readWindowElement(appElement, kAXFocusedUIElementAttribute as String)
        let focusedElement: AXUIElement?
        switch focusedRead.1 {
        case .success:
            guard let focused = focusedRead.0,
                  let routeWindow,
                  elementIsWithinWindow(focused, routeWindow),
                  let role = shortString(attribute(focused, kAXRoleAttribute as CFString)), !role.isEmpty else {
                throw visualKeyboardFailure("\(name)'s reported keyboard responder cannot be proven to belong to the captured window; no keyboard input was sent. Check the app and recapture the intended window.", .focusLost, appName: name)
            }
            guard let secure = secureState(focused, role: role) else {
                throw visualKeyboardFailure("\(name)'s reported keyboard responder has an unreadable password status; no keyboard input was sent.", .appUnresponsive, appName: name)
            }
            guard !secure else {
                throw visualKeyboardFailure("\(name)'s reported keyboard responder is a password field; visual keyboard input is refused.", .unsupported, appName: name)
            }
            focusedElement = focused
        case .noValue, .unsupported:
            // Custom-drawn editors may have no AX focused element. The window route above is still mandatory.
            focusedElement = nil
        case .appNotAnswering, .readError:
            throw visualKeyboardFailure("\(name) did not answer the focused-element Accessibility query; the target may be a secure field, so no keyboard input was sent.", .appUnresponsive, appName: name)
        }
        let customResponder = focusedElement == nil
            || focusedElement.flatMap { shortString(attribute($0, kAXRoleAttribute as CFString)) } == "AXGroup"
        if let routeWindow, customResponder {
            keyWindowConfirmed = axWindowReportsFocused(routeWindow)
        }
        return (routeWindow, focusedElement, foregroundApp, keyWindowConfirmed)
    }

    private func axWindowReportsFocused(_ window: AXUIElement) -> Bool {
        var raw: CFTypeRef?
        guard timedOut({ AXUIElementCopyAttributeValue(window, kAXFocusedAttribute as CFString, &raw) }).error == .success,
              let value = raw as? NSNumber else { return false }
        return value.boolValue
    }

    private func sameVisualResponder(_ first: AXUIElement?, _ next: AXUIElement?) -> Bool {
        switch (first, next) {
        case (nil, nil): return true
        case let (first?, next?): return CFEqual(first, next)
        default: return false
        }
    }

    private func appKitModifiers(_ flags: CGEventFlags) -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if flags.contains(.maskCommand) { result.insert(.command) }
        if flags.contains(.maskShift) { result.insert(.shift) }
        if flags.contains(.maskAlternate) { result.insert(.option) }
        if flags.contains(.maskControl) { result.insert(.control) }
        return result
    }

    private func windowBoundVisualEvent(window: ScreenshotWindowTarget, keyDown: Bool,
                                        characters: String, charactersIgnoringModifiers: String,
                                        unicodePayload: String? = nil,
                                        keyCode: CGKeyCode, flags: CGEventFlags) throws -> (source: NSEvent, event: CGEvent) {
        let windowNumber = Int(window.windowID)
        guard let source = NSEvent.keyEvent(with: keyDown ? .keyDown : .keyUp,
                                            location: .zero,
                                            modifierFlags: appKitModifiers(flags),
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: windowNumber,
                                            context: nil,
                                            characters: characters,
                                            charactersIgnoringModifiers: charactersIgnoringModifiers,
                                            isARepeat: false,
                                            keyCode: keyCode),
              source.windowNumber == windowNumber,
              let event = source.cgEvent else {
            throw ToolFailure("Could not create a key event for the captured window; no keyboard input was sent.", .internalError)
        }
        event.flags = flags
        if let unicodePayload {
            var units = Array(unicodePayload.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        }
        return (source, event)
    }

    private func translatedVisualKeyCharacters(code: CGKeyCode, flags: CGEventFlags) ->
        (characters: String, charactersIgnoringModifiers: String)? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return withExtendedLifetime(source) {
            bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
                func translate(_ flags: CGEventFlags) -> (text: String, isDeadKey: Bool)? {
                    var modifiers: UInt32 = 0
                    if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey >> 8) & 0xFF }
                    if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey >> 8) & 0xFF }
                    if flags.contains(.maskControl) { modifiers |= UInt32(controlKey >> 8) & 0xFF }
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var characters = [UniChar](repeating: 0, count: 16)
                    let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), modifiers,
                                                UInt32(LMGetKbdType()), 0, &deadKeys,
                                                characters.count, &length, &characters)
                    guard status == noErr, length >= 0, length <= characters.count else { return nil }
                    return (String(utf16CodeUnits: characters, count: length), deadKeys != 0)
                }
                var noOptionOrControl = CGEventFlags()
                if flags.contains(.maskShift) { noOptionOrControl.insert(.maskShift) }
                guard let actual = translate(flags), let basic = translate(noOptionOrControl) else { return nil }
                return (actual.isDeadKey ? "" : actual.text, basic.text)
            }
        }
    }

    private func visualKeyCharacters(_ keyName: String, code: CGKeyCode, flags: CGEventFlags) ->
        (characters: String, charactersIgnoringModifiers: String)? {
        let special: String?
        switch keyName {
        case "enter", "return": special = "\r"
        case "tab": special = "\t"
        case "space": special = " "
        case "backspace": special = "\u{8}"
        case "escape", "esc": special = "\u{1B}"
        case "delete", "forwarddelete": special = "\u{F728}"
        case "help": special = "\u{F746}"
        case "home": special = "\u{F729}"
        case "end": special = "\u{F72B}"
        case "pageup": special = "\u{F72C}"
        case "pagedown": special = "\u{F72D}"
        case "up": special = "\u{F700}"
        case "down": special = "\u{F701}"
        case "left": special = "\u{F702}"
        case "right": special = "\u{F703}"
        default:
            if keyName.hasPrefix("f"), let number = Int(keyName.dropFirst()), (1...20).contains(number),
               let scalar = UnicodeScalar(UInt32(0xF703 + number)) {
                special = String(scalar)
            } else {
                special = nil
            }
        }
        if let special { return (special, special) }
        return translatedVisualKeyCharacters(code: code, flags: flags)
    }

    private func visualWindowMatches(_ candidate: AXUIElement, _ window: ScreenshotWindowTarget) throws -> Bool {
        guard let role = readWindowRole(candidate).0, role == kAXWindowRole,
              let candidateFrame = frame(of: candidate), screenshotFramesMatch(candidateFrame, window.frame),
              screenshotWindowTitlesMatch(attribute(candidate, kAXTitleAttribute as CFString) as? String,
                                           window.accessibilityTitle) else {
            return false
        }
        if let capturedElement = window.element { return CFEqual(candidate, capturedElement) }
        let appElement = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        let discovery = discoverWindows(appElement)
        guard discovery.stoppedBy == nil else { return false }
        let matching = discovery.windows.filter {
            guard let candidateFrame = frame(of: $0), screenshotFramesMatch(candidateFrame, window.frame) else { return false }
            return screenshotWindowTitlesMatch(attribute($0, kAXTitleAttribute as CFString) as? String,
                                               window.accessibilityTitle)
        }
        return matching.count == 1 && CFEqual(matching[0], candidate)
    }

    private func requireSoleVisualWindow(_ target: NSRunningApplication, _ window: ScreenshotWindowTarget,
                                         appElement: AXUIElement) throws {
        let name = target.localizedName ?? window.appName
        let visibleAppWindows = onScreenQuartzWindows().filter { $0.pid == target.processIdentifier }
        let matchingVisible = visibleAppWindows.filter {
            $0.windowID == window.windowID && screenshotFramesMatch($0.frame, window.frame)
                && screenshotWindowTitlesMatch($0.title, window.title)
        }
        guard visibleAppWindows.count == 1, matchingVisible.count == 1 else {
            throw visualKeyboardFailure("\(name) does not report a focused window, and the captured window is not its sole current visible window; no keyboard input was sent.", .focusLost, appName: name)
        }
        if let capturedElement = window.element {
            let discovery = discoverWindows(appElement)
            guard discovery.stoppedBy == nil, discovery.windows.count == 1,
                  CFEqual(discovery.windows[0], capturedElement) else {
                throw visualKeyboardFailure("\(name) does not report a focused window, and its captured window is not the sole current AXWindow; no keyboard input was sent.", .focusLost, appName: name)
            }
        }
    }

    private func skyLightTypeText(_ value: String, args: [String: Any]) throws -> [String: Any] {
        let entryPolicyState = AppAccessPolicyStore.load()
        let (target, window, capture, foreground, focusedWindow, responder, keyWindowConfirmed) =
            try skyLightInputTarget(args, requireKeyboardRoute: true, policyTool: "mac_type_text")
        _ = try requireSkyLightEditingResponder(responder, routeWindow: focusedWindow,
                                               appName: target.localizedName ?? window.appName)
        let expectedRoute: VisualKeyboardExpectation = (
            targetPID: target.processIdentifier,
            windowID: window.windowID,
            foregroundPID: foreground.processIdentifier,
            responder: responder
        )
        if shouldUseWindowedSkyLightRoute(keyWindowConfirmed: keyWindowConfirmed, responder: responder) {
            return try runWindowedSkyLightRoute(appName: target.localizedName ?? window.appName) {
                try visualTypeText(value, args: args, expectedRoute: expectedRoute,
                                   entryPolicyState: entryPolicyState)
            }
        }
        var chunks: [String] = []
        var chunk = ""
        for character in value {
            let piece = String(character)
            let units = piece.utf16.count
            guard units <= backgroundUnitsPerEvent else {
                throw ToolFailure("The text contains a character sequence too long for one process-targeted key event; no text was sent.")
            }
            if chunk.utf16.count + units > backgroundUnitsPerEvent, !chunk.isEmpty {
                chunks.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { chunks.append(chunk) }

        var pairFactories: [() throws -> (down: CGEvent, up: CGEvent)] = []
        for piece in chunks {
            pairFactories.append { try self.skyLightUnicodeKeyPair(piece) }
        }
        return try dispatchSkyLightKeyboard(pairFactories: pairFactories, args: args, policyTool: "mac_type_text",
                                            target: target, window: window,
                                            capture: capture, foreground: foreground, responder: responder,
                                            routeWindow: focusedWindow,
                                            entryPolicyState: entryPolicyState,
                                            report: ["characters": value.count], actionDescription: "Unicode text")
    }

    private func skyLightKey(_ keyName: String, code: CGKeyCode, modifiers: [String], flags: CGEventFlags,
                             args: [String: Any]) throws -> [String: Any] {
        let entryPolicyState = AppAccessPolicyStore.load()
        let (target, window, capture, foreground, focusedWindow, responder, keyWindowConfirmed) =
            try skyLightInputTarget(args, requireKeyboardRoute: true, policyTool: "mac_key")
        _ = try requireSkyLightEditingResponder(responder, routeWindow: focusedWindow,
                                               appName: target.localizedName ?? window.appName)
        let expectedRoute: VisualKeyboardExpectation = (
            targetPID: target.processIdentifier,
            windowID: window.windowID,
            foregroundPID: foreground.processIdentifier,
            responder: responder
        )
        if shouldUseWindowedSkyLightRoute(keyWindowConfirmed: keyWindowConfirmed, responder: responder) {
            return try runWindowedSkyLightRoute(appName: target.localizedName ?? window.appName) {
                try visualKey(keyName, code: code, modifiers: modifiers, flags: flags,
                              args: args, expectedRoute: expectedRoute,
                              entryPolicyState: entryPolicyState)
            }
        }
        guard let characters = visualKeyCharacters(keyName, code: code, flags: flags) else {
            throw ToolFailure("Could not translate the editing key for the current keyboard layout; no key was sent.", .unsupported)
        }
        let pairFactory: () throws -> (down: CGEvent, up: CGEvent) = {
            try self.skyLightEditingKeyPair(code: code, characters: characters.characters, flags: flags)
        }
        let keys = (modifiers + [keyName]).joined(separator: "+")
        return try dispatchSkyLightKeyboard(pairFactories: [pairFactory],
                                            args: args, policyTool: "mac_key", target: target, window: window,
                                            capture: capture,
                                            foreground: foreground, responder: responder,
                                            routeWindow: focusedWindow,
                                            entryPolicyState: entryPolicyState,
                                            report: ["keys": keys], actionDescription: keys)
    }

    private func shouldUseWindowedSkyLightRoute(keyWindowConfirmed: Bool, responder: AXUIElement?) -> Bool {
        guard !keyWindowConfirmed else { return false }
        guard let responder else { return true }
        return shortString(attribute(responder, kAXRoleAttribute as CFString)) == "AXGroup"
    }

    private func markWindowedSkyLightResult(_ result: [String: Any], appName: String) -> [String: Any] {
        var result = result
        result["key_method"] = "windowed"
        result["delivered"] = "unknown"
        result["verified"] = false
        let detail = result["message"] as? String ?? "The result is unverified; inspect the app before another effect."
        result["message"] = "AX did not positively confirm the target as key, so the existing window-numbered process route was selected before sending any event to \(appName). No private focus attempt was made. \(detail)"
        return result
    }

    private func runWindowedSkyLightRoute(appName: String,
                                          action: () throws -> [String: Any]) throws -> [String: Any] {
        do {
            return markWindowedSkyLightResult(try action(), appName: appName)
        } catch {
            var failure = error as? ToolFailure
                ?? ToolFailure("The window-numbered input attempt failed without a verifiable result: \(error.localizedDescription)", .outcomeUnknown)
            failure.details["key_method"] = "windowed"
            failure.details["verified"] = false
            if failure.details["event_posted"] == nil {
                failure.details["event_posted"] = (failure.details["events_posted"] as? Int ?? 0) > 0
            }
            throw failure
        }
    }

    private func skyLightUnicodeKeyPair(_ text: String) throws -> (down: CGEvent, up: CGEvent) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
            throw ToolFailure("Could not create Unicode events for the captured edit target; no key was sent.", .internalError)
        }
        var units = Array(text.utf16)
        guard !units.isEmpty else {
            throw ToolFailure("The Unicode key chunk is empty; no key was sent.", .invalidArgs)
        }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        return (down, up)
    }

    private func skyLightEditingKeyPair(code: CGKeyCode, characters: String,
                                        flags: CGEventFlags) throws -> (down: CGEvent, up: CGEvent) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw ToolFailure("Could not create editing-key events for the captured target; no key was sent.", .internalError)
        }
        down.flags = flags
        up.flags = flags
        if !characters.isEmpty {
            var units = Array(characters.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        }
        return (down, up)
    }

    private func requireSkyLightEditingResponder(_ responder: AXUIElement?, routeWindow: AXUIElement?,
                                                 appName: String) throws -> String? {
        // A missing focused AX element is valid for a custom-drawn editor only because visualKeyboardRoute
        // already proved the exact current key window (or sole-window route) from the fresh screenshot.
        guard let responder else { return nil }
        guard let role = shortString(attribute(responder, kAXRoleAttribute as CFString)), !role.isEmpty else {
            throw ToolFailure("\(appName)'s focused responder has no readable AX role; no key was sent.", .appUnresponsive)
        }
        let isTextRole = backgroundTextRoles.contains(role)
        let isGroup = role == "AXGroup"
        guard isTextRole || isGroup else {
            throw ToolFailure("\(appName)'s focused responder is \(role), not an editable text field or editor group; no SkyLight key was sent.", .unsupported)
        }
        guard let secure = secureState(responder, role: role) else {
            throw ToolFailure("\(appName)'s focused responder has an unreadable password status; no SkyLight key was sent.", .appUnresponsive)
        }
        guard !secure else {
            throw ToolFailure("\(appName)'s focused responder is a password field; SkyLight keyboard input was refused.", .unsupported)
        }
        try requireSkyLightResponderHasSafeAncestry(responder, routeWindow: routeWindow, appName: appName,
                                                    inspectAncestors: isGroup)
        return role
    }

    private func requireSkyLightResponderHasSafeAncestry(_ responder: AXUIElement,
                                                         routeWindow: AXUIElement?, appName: String,
                                                         inspectAncestors: Bool) throws {
        let confirmedRouteWindow: AXUIElement?
        if inspectAncestors {
            guard let routeWindow else {
                throw ToolFailure("\(appName)'s focused responder has no confirmed key-window route; no SkyLight key was sent.", .focusLost)
            }
            confirmedRouteWindow = routeWindow
        } else {
            confirmedRouteWindow = routeWindow
        }
        var current = responder
        let limit = inspectAncestors ? 64 : 1
        for _ in 0..<limit {
            let roleRead = readWindowRole(current)
            guard roleRead.1 == .success, let role = roleRead.0 else {
                throw ToolFailure("Accessibility could not confirm the focused responder's protected status; no SkyLight key was sent.", .appUnresponsive)
            }
            var rawSubrole: CFTypeRef?
            let subroleError = timedOut { AXUIElementCopyAttributeValue(current, kAXSubroleAttribute as CFString, &rawSubrole) }.error
            let subrole: String?
            switch subroleError {
            case .success:
                guard let value = rawSubrole as? String else {
                    throw ToolFailure("Accessibility returned an unreadable focused responder subrole; no SkyLight key was sent.", .appUnresponsive)
                }
                subrole = value
            case .noValue, .attributeUnsupported:
                subrole = nil
            default:
                throw ToolFailure("Accessibility could not confirm a protected focused responder subrole; no SkyLight key was sent.", .appUnresponsive)
            }
            guard !SkyLightInputPolicy.isProtectedAXRole(role: role, subrole: subrole) else {
                throw ToolFailure("The focused responder or its ancestry is secure or a protected system dialog; SkyLight keyboard input was refused.", .unsupported)
            }
            if backgroundTextRoles.contains(role) {
                guard let ancestorSecure = secureState(current, role: role) else {
                    throw ToolFailure("Accessibility could not confirm password status in the focused responder ancestry; no SkyLight key was sent.", .appUnresponsive)
                }
                guard !ancestorSecure else {
                    throw ToolFailure("The focused responder ancestry contains a password field; SkyLight keyboard input was refused.", .unsupported)
                }
            }
            if let confirmedRouteWindow, CFEqual(current, confirmedRouteWindow) { return }
            if !inspectAncestors { return }
            guard let parent = elementAttribute(current, kAXParentAttribute as CFString),
                  !CFEqual(parent, current) else {
                throw ToolFailure("The focused responder cannot be proven to belong to the exact captured key window; no SkyLight key was sent.", .focusLost)
            }
            current = parent
        }
        throw ToolFailure("The focused AXGroup ancestry did not reach the exact captured key window; no SkyLight key was sent.", .focusLost)
    }

    private func dispatchSkyLightKeyboard(
        pairFactories: [() throws -> (down: CGEvent, up: CGEvent)],
        args: [String: Any], policyTool: String, target: NSRunningApplication, window: ScreenshotWindowTarget,
        capture: CaptureSize, foreground: NSRunningApplication, responder: AXUIElement?,
        routeWindow: AXUIElement?,
        entryPolicyState: AppAccessPolicyStoreState,
        report: [String: Any], actionDescription: String
    ) throws -> [String: Any] {
        let spi = SkyLightInputSPI.shared
        guard spi.keyboardCapability.isAvailable else {
            throw ToolFailure("key_method=sky_key is unavailable: \(spi.keyboardCapability.unavailableReason); no key was sent.", .unsupported)
        }
        let expectedTargetIdentity = appAccessPolicyIdentity(target)?.identity
        let expectedForegroundIdentity = appAccessPolicyIdentity(foreground)?.identity
        var focus: SkyLightTargetFocus?
        var posted = 0
        var restorationError: Error?
        do {
            try cancellation.check()
            let targetFocus = try spi.makeTargetFocus(pid: target.processIdentifier, windowID: window.windowID)
            focus = targetFocus
            consumeVisualScreenshot(args)
            try spi.beginTargetFocus(targetFocus)
            _ = try validateSkyLightInputContext(target, window: window, capture: capture)
            guard let activeFocus = focus else {
                throw ToolFailure("SkyLight could not establish target-only temporary focus; no key was sent.", .unsupported)
            }
            try spi.makeTargetWindowKey(activeFocus)
            usleep(10_000)
            let focusedRoute = try visualKeyboardRoute(target, window,
                                                       expectedForegroundPID: foreground.processIdentifier)
            _ = try requireSkyLightEditingResponder(focusedRoute.focusedElement,
                                                    routeWindow: focusedRoute.window,
                                                    appName: target.localizedName ?? window.appName)
            guard sameVisualResponder(responder, focusedRoute.focusedElement) else {
                throw ToolFailure("The focused responder changed while SkyLight made the captured window key; no key was sent.", .focusLost)
            }

            for pairFactory in pairFactories {
                try cancellation.check()
                // Build ordinary process-addressed events after target-only key-window focus settles,
                // then perform the final window, foreground, responder, and policy checks before down.
                let pair = try pairFactory()
                _ = try validateSkyLightInputContext(target, window: window, capture: capture)
                let route = try visualKeyboardRoute(target, window,
                                                    expectedForegroundPID: foreground.processIdentifier)
                _ = try requireSkyLightEditingResponder(route.focusedElement,
                                                        routeWindow: route.window,
                                                        appName: target.localizedName ?? window.appName)
                guard sameVisualResponder(responder, route.focusedElement) else {
                    throw ToolFailure("The focused responder changed before the next SkyLight key chunk; no later key was sent.", .focusLost)
                }
                try spi.requirePostEventAccess()
                try recheckSkyLightKeyboardPolicy(
                    args, tool: policyTool, target: target, window: window, capture: capture,
                    entryPolicyState: entryPolicyState,
                    expectedTargetIdentity: expectedTargetIdentity,
                    expectedForegroundIdentity: expectedForegroundIdentity,
                    currentForeground: route.foregroundApp,
                    expectedRouteWindow: routeWindow, currentRouteWindow: route.window,
                    expectedResponder: responder, currentResponder: route.focusedElement)
                pair.down.postToPid(target.processIdentifier)
                posted += 1
                usleep(backgroundKeyMicroseconds)
                pair.up.postToPid(target.processIdentifier)
                posted += 1
                usleep(backgroundKeyMicroseconds)

                _ = try validateSkyLightInputContext(target, window: window, capture: capture)
                let afterRoute = try visualKeyboardRoute(target, window,
                                                         expectedForegroundPID: foreground.processIdentifier)
                _ = try requireSkyLightEditingResponder(afterRoute.focusedElement,
                                                        routeWindow: afterRoute.window,
                                                        appName: target.localizedName ?? window.appName)
                guard sameVisualResponder(responder, afterRoute.focusedElement) else {
                    throw ToolFailure("The focused responder changed after a SkyLight key event; stop and inspect the app before retrying.", .focusLost)
                }
            }
            usleep(backgroundSettleMicroseconds)
            guard let activeFocus = focus else {
                throw ToolFailure("SkyLight temporary focus state was lost; inspect the app.", .internalError)
            }
            try restoreSkyLightTargetFocus(activeFocus)
            _ = try validateSkyLightInputContext(target, window: window, capture: capture)
            focus = nil
        } catch {
            if let activeFocus = focus {
                focus = nil
                do {
                    try restoreSkyLightTargetFocus(activeFocus)
                    _ = try validateSkyLightInputContext(target, window: window, capture: capture)
                }
                catch { restorationError = error }
            }
            if posted > 0 {
                throw ToolFailure("SkyLight posted a key attempt for \(actionDescription), but its effect, current responder, or focus restoration could not be confirmed. Inspect the app before retrying. Original error: \(error.localizedDescription)", .outcomeUnknown)
            }
            if let restorationError {
                throw ToolFailure("No keyboard event was posted, but temporary target focus restoration or post-restoration validation failed: \(restorationError.localizedDescription)", .internalError)
            }
            throw error
        }
        let foregroundAfter = frontmostFromWorkspace()
        let foregroundObservation = ForegroundObservation(before: foreground, after: foregroundAfter)
        var result: [String: Any] = report
        result["app"] = target.localizedName ?? window.appName
        result["window"] = window.windowRef.map { $0 as Any } ?? NSNull()
        result["background"] = true
        result["key_method"] = "sky_key"
        result["delivered"] = "unknown"
        result["verified"] = false
        result["event_posted"] = posted > 0
        result.merge(foregroundObservation.fields) { $1 }
        result["message"] = "Posted \(actionDescription) only to \(target.localizedName ?? window.appName) after temporarily making the captured window key inside that app. The real foreground app was not activated. Posting does not confirm receipt or handling; inspect before another effect."
        return result
    }

    /// Rechecks the exact screenshot-bound SkyLight keyboard route immediately before each key-down.
    /// The screenshot token is consumed before temporary focus setup; this gate never restores it.
    private func recheckSkyLightKeyboardPolicy(
        _ args: [String: Any], tool: String, target: NSRunningApplication,
        window: ScreenshotWindowTarget, capture: CaptureSize,
        entryPolicyState: AppAccessPolicyStoreState,
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity?,
        currentForeground: NSRunningApplication,
        expectedRouteWindow: AXUIElement?, currentRouteWindow: AXUIElement?,
        expectedResponder: AXUIElement?, currentResponder: AXUIElement?
    ) throws {
        let policyState = AppAccessPolicyStore.load()

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: tool, background: true, consumesScreenshotBaseline: true),
              operations == [.observation, .backgroundInput] else {
            throw deny()
        }

        if case .legacy = policyState {
            guard case .legacy = entryPolicyState else { throw deny() }
            return
        }
        guard case .managed = policyState else { throw deny() }

        guard let screenshotID = args["screenshot_id"] as? String,
              screenshotID == capture.screenshotID,
              case .window(let capturedWindow, _) = capture.coordinates,
              capturedWindow.pid == window.pid,
              capturedWindow.processStart.tv_sec == window.processStart.tv_sec,
              capturedWindow.processStart.tv_usec == window.processStart.tv_usec,
              capturedWindow.windowID == window.windowID,
              let capturedForegroundPID = capture.focusedPID,
              let capturedForegroundStart = capture.focusedProcessStart,
              let expectedTargetIdentity,
              expectedTargetIdentity.pid == Int32(target.processIdentifier),
              expectedTargetIdentity.pid == Int32(window.pid),
              expectedTargetIdentity.processStartSeconds == Int64(window.processStart.tv_sec),
              expectedTargetIdentity.processStartMicroseconds == window.processStart.tv_usec,
              let expectedForegroundIdentity,
              expectedForegroundIdentity.pid == capturedForegroundPID,
              expectedForegroundIdentity.processStartSeconds == Int64(capturedForegroundStart.tv_sec),
              expectedForegroundIdentity.processStartMicroseconds == capturedForegroundStart.tv_usec,
              expectedForegroundIdentity.pid != expectedTargetIdentity.pid,
              sameVisualResponder(expectedRouteWindow, currentRouteWindow),
              sameVisualResponder(expectedResponder, currentResponder),
              let currentTarget = try nativeInputTarget(
                args, tool: tool, background: true, consumesScreenshotBaseline: true,
                policyState: policyState, capturedWindow: window),
              currentTarget.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              let currentForegroundIdentity = appAccessPolicyIdentity(currentForeground)?.identity,
              currentTargetIdentity == expectedTargetIdentity,
              dispatchedTargetIdentity == expectedTargetIdentity,
              currentForegroundIdentity == expectedForegroundIdentity else {
            throw deny()
        }

        let latestPolicy = AppAccessPolicyStore.load()
        guard AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
            entryState: entryPolicyState, currentState: latestPolicy,
            tool: tool, background: true,
            targetIdentity: expectedTargetIdentity,
            currentTargetIdentity: currentTargetIdentity),
              AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedTargetIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
    }

    private func visualTypeText(_ value: String, args: [String: Any],
                                expectedRoute: VisualKeyboardExpectation? = nil,
                                entryPolicyState: AppAccessPolicyStoreState? = nil) throws -> [String: Any] {
        let requestEntryPolicyState = entryPolicyState ??
            (expectedRoute == nil ? AppAccessPolicyStore.load() : nil)
        var chunks: [String] = []
        var chunk = ""
        for character in value {
            let units = String(character).utf16.count
            guard units <= backgroundUnitsPerEvent else {
                throw ToolFailure("The text has a character of \(units) UTF-16 units, which process-targeted input cannot type whole; no input was sent. Split the text around it.")
            }
            if chunk.utf16.count + units > backgroundUnitsPerEvent, !chunk.isEmpty {
                chunks.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { chunks.append(chunk) }

        let (target, window, foregroundBefore, initialResponder) = try visualBackgroundTarget(
            args, policyTool: "mac_type_text", expectedRoute: expectedRoute)
        let expectedScreenshotID = args["screenshot_id"] as? String
        let expectedTargetIdentity = appAccessPolicyIdentity(target)?.identity
        var events: [(downSource: NSEvent, down: CGEvent, upSource: NSEvent, up: CGEvent)] = []
        for piece in chunks {
            let down = try windowBoundVisualEvent(window: window, keyDown: true, characters: piece,
                                                  charactersIgnoringModifiers: piece, unicodePayload: piece,
                                                  keyCode: 0, flags: [])
            let up = try windowBoundVisualEvent(window: window, keyDown: false, characters: piece,
                                                charactersIgnoringModifiers: piece, unicodePayload: piece,
                                                keyCode: 0, flags: [])
            events.append((down.source, down.event, up.source, up.event))
        }

        var posted = 0
        var pinnedResponder = initialResponder
        var hasPinnedResponder = initialResponder != nil
        try cancellation.check()
        for pair in events {
            var screenshotConsumedBeforeFirstDown = false
            do {
                try cancellation.check()
                try requireUnlocked()
                let route = try visualKeyboardRoute(
                    target, window,
                    expectedForegroundPID: foregroundBefore.processIdentifier)
                if let expectedRoute,
                   !sameVisualResponder(expectedRoute.responder, route.focusedElement) {
                    throw visualKeyboardFailure("The keyboard responder changed after the visual target was selected; no later text was sent.", .focusLost, appName: target.localizedName ?? window.appName)
                }
                if !hasPinnedResponder {
                    pinnedResponder = route.focusedElement
                    hasPinnedResponder = true
                } else if !sameVisualResponder(pinnedResponder, route.focusedElement) {
                    throw visualKeyboardFailure("The keyboard responder changed after an earlier text chunk; no later text was sent. Inspect the app before retrying.", .focusLost, appName: target.localizedName ?? window.appName)
                }
                let firstPair = posted == 0
                if let expectedRoute {
                    // Window-numbered SkyLight keyboard input keeps its screenshot token until
                    // the first key-down is posted, but the first pair must still prove that
                    // the original capture is present. Later pairs recheck route/grants after
                    // the one-use capture has been consumed.
                    _ = try recheckVisualInputPolicy(
                        args, target: target, window: window, tool: "mac_type_text",
                        expectedScreenshotID: expectedScreenshotID,
                        expectedIdentity: expectedTargetIdentity,
                        requireScreenshotBaseline: firstPair,
                        operation: firstPair ? "the text chunk was sent" : "the next text chunk was sent",
                        expectedRoute: expectedRoute,
                        currentForeground: route.foregroundApp,
                        currentResponder: route.focusedElement,
                        entryPolicyState: requestEntryPolicyState)
                } else {
                    _ = try recheckVisualInputPolicy(
                        args, target: target, window: window, tool: "mac_type_text",
                        expectedScreenshotID: expectedScreenshotID,
                        expectedIdentity: expectedTargetIdentity,
                        requireScreenshotBaseline: firstPair,
                        operation: firstPair ? "the text chunk was sent" : "the next text chunk was sent",
                        entryPolicyState: requestEntryPolicyState)
                    if firstPair {
                        // Legacy and managed visual input both claim the one-use screenshot
                        // before down. A stale-token refusal must not leave an unmatched down.
                        guard consumeVisualScreenshot(args) else {
                            throw visualKeyboardFailure("The screenshot authorization changed before text input; capture the target window again.", .staleScreenshot, appName: target.localizedName ?? window.appName)
                        }
                        screenshotConsumedBeforeFirstDown = true
                    }
                }
            } catch {
                throw partialBackgroundFailure(error, eventsPosted: posted)
            }
            // Keep each down/up pair together. A focus change stops later chunks while preserving the key-up.
            pair.down.postToPid(target.processIdentifier)
            if posted == 0 && !screenshotConsumedBeforeFirstDown { consumeVisualScreenshot(args) }
            posted += 1
            usleep(backgroundKeyMicroseconds)
            pair.up.postToPid(target.processIdentifier)
            posted += 1
        }
        usleep(backgroundSettleMicroseconds)
        let name = target.localizedName ?? window.appName
        let foreground = ForegroundObservation(before: foregroundBefore, after: frontmostFromWorkspace())
        return ["characters": value.count, "app": name, "window": window.title ?? NSNull(), "background": true,
                "verified": false, "event_posted": posted > 0]
            .merging(foreground.fields) { $1 }
            .merging(["message": "Posted Unicode key events with the captured window number to the process for \(name). Posting does not confirm receipt or that the app applied the text; inspect it before another effect."]) { $1 }
    }

    private func visualKey(_ keyName: String, code: CGKeyCode, modifiers: [String], flags: CGEventFlags,
                           args: [String: Any],
                           expectedRoute: VisualKeyboardExpectation? = nil,
                           entryPolicyState: AppAccessPolicyStoreState? = nil) throws -> [String: Any] {
        let requestEntryPolicyState = entryPolicyState ??
            (expectedRoute == nil ? AppAccessPolicyStore.load() : nil)
        let expectedScreenshotID = args["screenshot_id"] as? String
        let (target, window, foregroundBefore, initialResponder) = try visualBackgroundTarget(
            args, policyTool: "mac_key", expectedRoute: expectedRoute)
        let expectedTargetIdentity = appAccessPolicyIdentity(target)?.identity
        guard let characters = visualKeyCharacters(keyName, code: code, flags: flags) else {
            throw visualKeyboardFailure("Could not translate the key for the current keyboard layout; no key was sent.", .unsupported, appName: target.localizedName ?? window.appName)
        }
        let down = try windowBoundVisualEvent(window: window, keyDown: true, characters: characters.characters,
                                              charactersIgnoringModifiers: characters.charactersIgnoringModifiers,
                                              keyCode: code, flags: flags)
        let up = try windowBoundVisualEvent(window: window, keyDown: false, characters: characters.characters,
                                            charactersIgnoringModifiers: characters.charactersIgnoringModifiers,
                                            keyCode: code, flags: flags)
        try cancellation.check()
        try requireUnlocked()
        let route = try visualKeyboardRoute(target, window,
                                            expectedForegroundPID: foregroundBefore.processIdentifier)
        if let expectedRoute,
           !sameVisualResponder(expectedRoute.responder, route.focusedElement) {
            throw visualKeyboardFailure("The keyboard responder changed after the visual target was selected; no key was sent.", .focusLost, appName: target.localizedName ?? window.appName)
        }
        if let initialResponder, !sameVisualResponder(initialResponder, route.focusedElement) {
            throw visualKeyboardFailure("The keyboard responder changed before the key was sent; no key was sent. Inspect the app and capture it again.", .focusLost, appName: target.localizedName ?? window.appName)
        }
        let keys = (modifiers + [keyName]).joined(separator: "+")
        let name = target.localizedName ?? window.appName
        var consumeScreenshotAfterKeyDown = false
        if let expectedRoute {
            _ = try recheckVisualInputPolicy(
                args, target: target, window: window, tool: "mac_key",
                expectedScreenshotID: expectedScreenshotID,
                expectedIdentity: expectedTargetIdentity,
                requireScreenshotBaseline: true, operation: "the key was sent",
                expectedRoute: expectedRoute,
                currentForeground: route.foregroundApp,
                currentResponder: route.focusedElement,
                entryPolicyState: requestEntryPolicyState)
            consumeScreenshotAfterKeyDown = true
        } else {
            guard let expectedScreenshotID else {
                throw visualKeyboardFailure("The visual screenshot ID is missing; no key was sent.", .staleScreenshot, appName: name)
            }
            _ = try recheckVisualInputPolicy(
                args, target: target, window: window, tool: "mac_key",
                expectedScreenshotID: expectedScreenshotID,
                expectedIdentity: expectedTargetIdentity,
                requireScreenshotBaseline: true, operation: "the key was sent",
                entryPolicyState: requestEntryPolicyState)
            // Claim the one-use screenshot before down in both managed and legacy modes so
            // a stale-token failure cannot leave the key pair half sent.
            guard consumeVisualScreenshot(args) else {
                throw visualKeyboardFailure("The screenshot authorization changed before the key was sent; capture the target window again.", .staleScreenshot, appName: name)
            }
        }
        down.event.postToPid(target.processIdentifier)
        let screenshotConsumptionSucceeded = consumeScreenshotAfterKeyDown
            ? consumeVisualScreenshot(args) : true
        usleep(backgroundKeyMicroseconds)
        up.event.postToPid(target.processIdentifier)
        usleep(backgroundSettleMicroseconds)
        guard screenshotConsumptionSucceeded else {
            var failure = visualKeyboardFailure(
                "The key-down was posted and its key-up completed, but the screenshot token could not be consumed. Inspect the app before trying another action.",
                .outcomeUnknown, appName: name)
            failure.details["event_posted"] = true
            failure.details["events_posted"] = 2
            failure.details["verified"] = false
            throw failure
        }
        let foreground = ForegroundObservation(before: foregroundBefore, after: frontmostFromWorkspace())
        return ["keys": keys, "app": name, "window": window.title ?? NSNull(), "background": true,
                "verified": false, "event_posted": true]
            .merging(foreground.fields) { $1 }
            .merging(["message": "Posted a process-targeted attempt for \(keys) to \(name) with the captured window number. Some windows may ignore process-targeted keys. Posting does not confirm receipt or handling; inspect the app before another effect, especially after Enter or Return."]) { $1 }
    }

    // Shortcut-like combinations do not need a focused text field, but still require an explicit
    // running app and the usual Accessibility and unlocked-session checks before targeting its PID.
    private func backgroundShortcutApp(
        _ args: [String: Any], policyState: AppAccessPolicyStoreState) throws ->
        (target: NSRunningApplication, identity: AppAccessPolicyAXProcessIdentity?) {
        guard args["window"] == nil else {
            throw ToolFailure("With background shortcut combinations, pass app instead of window; no input was sent.")
        }
        guard args["app"] != nil else {
            throw ToolFailure("With background shortcut combinations, app is required to name the target process; no input was sent.")
        }
        guard let target = try nativeInputTarget(args, tool: "mac_key", background: true,
                                                 consumesScreenshotBaseline: false,
                                                 policyState: policyState) else {
            throw ToolFailure("With background shortcut combinations, app is required to name the target process; no input was sent.")
        }
        let identity = appAccessPolicyIdentity(target)?.identity
        try requireAccessibility()
        try requireUnlocked()
        return (target, identity)
    }

    /// Rechecks the request-entry mode, exact named process, and backgroundInput grant immediately
    /// before a process-targeted pair. The caller posts the matching key-up without another gate.
    private func recheckBackgroundKeyPolicy(_ args: [String: Any],
                                            target: NSRunningApplication,
                                            entryState: AppAccessPolicyStoreState,
                                            expectedIdentity: AppAccessPolicyAXProcessIdentity?) throws {
        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: false),
              operations == [.backgroundInput] else {
            throw deny()
        }

        let currentState = AppAccessPolicyStore.load()
        if case .managed = currentState {
            guard let expectedIdentity,
                  let currentTarget = try? nativeInputTarget(
                    args, tool: "mac_key", background: true,
                    consumesScreenshotBaseline: false, policyState: currentState),
                  currentTarget.processIdentifier == target.processIdentifier,
                  let currentIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
                  let dispatchedIdentity = appAccessPolicyIdentity(target)?.identity,
                  currentIdentity == expectedIdentity,
                  dispatchedIdentity == expectedIdentity else {
                throw deny()
            }

            let latestState = AppAccessPolicyStore.load()
            guard AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryState, currentState: latestState,
                tool: "mac_key", background: true,
                targetIdentity: expectedIdentity, currentTargetIdentity: currentIdentity) else {
                throw deny()
            }
        } else {
            guard AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryState, currentState: currentState,
                tool: "mac_key", background: true,
                targetIdentity: expectedIdentity, currentTargetIdentity: nil) else {
                throw deny()
            }
        }
        try cancellation.check()
    }

    /// Rechecks the request-entry mode and exact target process before a background AX text pair.
    /// Legacy/legacy retains its established path; crossing into managed mode requires the current
    /// backgroundInput grant and the same live PID, process-start, and bundle identity.
    private func recheckBackgroundAXTypeTextPolicy(
        _ args: [String: Any],
        target: NSRunningApplication,
        entryState: AppAccessPolicyStoreState,
        expectedIdentity: AppAccessPolicyAXProcessIdentity?,
        expectedOperations: [AppAccessPolicyOperation]) throws {
        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard expectedOperations == [.backgroundInput],
              AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_type_text", background: true,
                consumesScreenshotBaseline: false) == expectedOperations else {
            throw deny()
        }

        let currentState = AppAccessPolicyStore.load()
        if case .managed = currentState {
            guard let expectedIdentity,
                  let currentTarget = try? nativeInputTarget(
                    args, tool: "mac_type_text", background: true,
                    consumesScreenshotBaseline: false, policyState: currentState),
                  currentTarget.processIdentifier == target.processIdentifier,
                  let currentIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
                  let dispatchedIdentity = appAccessPolicyIdentity(target)?.identity,
                  currentIdentity == expectedIdentity,
                  dispatchedIdentity == expectedIdentity else {
                throw deny()
            }

            let latestState = AppAccessPolicyStore.load()
            guard AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryState, currentState: latestState,
                tool: "mac_type_text", background: true,
                targetIdentity: expectedIdentity, currentTargetIdentity: currentIdentity) else {
                throw deny()
            }
        } else {
            guard AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryState, currentState: currentState,
                tool: "mac_type_text", background: true,
                targetIdentity: expectedIdentity, currentTargetIdentity: nil) else {
                throw deny()
            }
        }
        try cancellation.check()
    }

    /// Rechecks the named foreground process and its foregroundInput grant immediately before
    /// dispatching a global key pair. Once key-down starts, the matching key-up is not interrupted.
    private func recheckForegroundKeyPolicy(_ args: [String: Any],
                                            target: NSRunningApplication?,
                                            expectedIdentity: AppAccessPolicyAXProcessIdentity?) throws {
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState { return }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let expectedIdentity,
              let target,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_key", background: false, consumesScreenshotBaseline: false),
              operations == [.foregroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: "mac_key", background: false, consumesScreenshotBaseline: false,
                policyState: policyState, fallbackTarget: target),
              currentTarget.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              let foreground = focusedApp(),
              let foregroundIdentity = appAccessPolicyIdentity(foreground)?.identity,
              currentTargetIdentity == expectedIdentity,
              dispatchedTargetIdentity == expectedIdentity,
              foregroundIdentity == expectedIdentity else {
            throw deny()
        }

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy { return }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
    }

    /// Rechecks a screenshot-bound background button route before consuming its token.
    /// Managed refusal leaves the token available; once authorized, the caller posts the full
    /// event group without interruption. Legacy retains the established path.
    private func recheckVisualMousePolicy(_ args: [String: Any],
                                          target: NSRunningApplication,
                                          window: ScreenshotWindowTarget,
                                          entry: VisualMouseAuthorizationEntry?,
                                          action: String,
                                          actionDescription: String,
                                          requireKnownBackgroundForeground: Bool) throws -> Bool {
        let policyState = AppAccessPolicyStore.load()
        if case .legacy = policyState { return false }

        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        func staleScreenshot() -> ToolFailure {
            ToolFailure("The exact screenshot authorization changed before the mouse \(actionDescription); capture the target window again.",
                        .staleScreenshot)
        }

        if let rawScreenshotID = args["screenshot_id"] {
            guard let screenshotID = rawScreenshotID as? String,
                  screenshotID == entry?.screenshotID else { throw staleScreenshot() }
        }
        guard let entry,
              let expectedIdentity = entry.targetIdentity,
              let capture = lastCapture,
              capture.screenshotID == entry.screenshotID,
              case .window(let capturedWindow, let topology) = capture.coordinates,
              entry.windowID == window.windowID,
              capturedWindow.windowID == entry.windowID,
              capturedWindow.pid == window.pid,
              capturedWindow.processStart.tv_sec == window.processStart.tv_sec,
              capturedWindow.processStart.tv_usec == window.processStart.tv_usec,
              screenshotFramesMatch(capturedWindow.frame, window.frame),
              expectedIdentity.pid == Int32(window.pid),
              expectedIdentity.processStartSeconds == Int64(window.processStart.tv_sec),
              expectedIdentity.processStartMicroseconds == window.processStart.tv_usec,
              target.processIdentifier == window.pid else {
            throw staleScreenshot()
        }

        guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: action),
              operations == [.observation, .backgroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: "mac_mouse", background: true, consumesScreenshotBaseline: true,
                policyState: policyState, capturedWindow: window),
              currentTarget.processIdentifier == target.processIdentifier,
              appAccessPolicyIdentity(currentTarget)?.identity == expectedIdentity,
              appAccessPolicyIdentity(target)?.identity == expectedIdentity else {
            throw deny()
        }

        _ = try validateBackgroundWindow(window, topology: topology)

        let latestPolicy = AppAccessPolicyStore.load()
        if case .legacy = latestPolicy { return false }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        if requireKnownBackgroundForeground {
            guard let foreground = focusedApp(), !foreground.isTerminated,
                  foreground.processIdentifier != target.processIdentifier else {
                throw ToolFailure("The foreground app is unknown or is the named target, so background mouse routing cannot be confirmed; no \(actionDescription) event was sent and the screenshot_id remains available.", .focusLost)
            }
        }
        try cancellation.check()
        return true
    }

    /// Rechecks the exact visual keyboard route and its observation/backgroundInput grants.
    /// The first managed attempt also requires the original screenshot token; later text chunks
    /// keep checking the current grant and process identity after that one-use token is consumed.
    private func recheckVisualInputPolicy(_ args: [String: Any],
                                          target: NSRunningApplication,
                                          window: ScreenshotWindowTarget,
                                          tool: String,
                                          expectedScreenshotID: String?,
                                          expectedIdentity: AppAccessPolicyAXProcessIdentity?,
                                          requireScreenshotBaseline: Bool,
                                          operation: String,
                                          expectedRoute: VisualKeyboardExpectation? = nil,
                                          currentForeground: NSRunningApplication? = nil,
                                          currentResponder: AXUIElement? = nil,
                                          entryPolicyState: AppAccessPolicyStoreState? = nil) throws -> Bool {
        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        func staleScreenshot() -> ToolFailure {
            visualKeyboardFailure("The exact screenshot authorization changed before \(operation); capture the target window again.",
                                  .staleScreenshot, appName: target.localizedName ?? window.appName)
        }

        var policyState = AppAccessPolicyStore.load()
        if let entryPolicyState {
            if case .unavailable = entryPolicyState { throw deny() }
            switch policyState {
            case .unavailable:
                throw deny()
            case .legacy:
                guard case .legacy = entryPolicyState else { throw deny() }
                let latestState = AppAccessPolicyStore.load()
                switch latestState {
                case .legacy:
                    return false
                case .unavailable:
                    throw deny()
                case .managed:
                    // A legacy request that becomes managed during this check still needs the
                    // same screenshot-bound process identity and current route grant below.
                    policyState = latestState
                }
            case .managed:
                break
            }
        } else if case .legacy = policyState {
            // Preserve existing legacy behavior for text and windowed SkyLight callers, which do
            // not supply an operation-entry state to this shared visual-input gate.
            return false
        }

        guard let screenshotID = args["screenshot_id"] as? String,
              screenshotID == expectedScreenshotID else {
            throw staleScreenshot()
        }
        if requireScreenshotBaseline {
            guard let capture = lastCapture,
                  capture.screenshotID == expectedScreenshotID,
                  case .window(let capturedWindow, _) = capture.coordinates,
                  capturedWindow.pid == window.pid,
                  capturedWindow.windowID == window.windowID,
                  capturedWindow.processStart.tv_sec == window.processStart.tv_sec,
                  capturedWindow.processStart.tv_usec == window.processStart.tv_usec else {
                throw staleScreenshot()
            }
        }

        guard let expectedIdentity,
              expectedIdentity.pid == Int32(window.pid),
              expectedIdentity.processStartSeconds == Int64(window.processStart.tv_sec),
              expectedIdentity.processStartMicroseconds == window.processStart.tv_usec,
              let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: tool, background: true, consumesScreenshotBaseline: true),
              operations == [.observation, .backgroundInput],
              let currentTarget = try nativeInputTarget(
                args, tool: tool, background: true, consumesScreenshotBaseline: true,
                policyState: policyState, capturedWindow: window),
              currentTarget.processIdentifier == target.processIdentifier,
              let currentTargetIdentity = appAccessPolicyIdentity(currentTarget)?.identity,
              let dispatchedTargetIdentity = appAccessPolicyIdentity(target)?.identity,
              currentTargetIdentity == expectedIdentity,
              dispatchedTargetIdentity == expectedIdentity else {
            throw deny()
        }

        if let expectedRoute {
            guard expectedRoute.targetPID == target.processIdentifier,
                  expectedRoute.targetPID == window.pid,
                  expectedRoute.windowID == window.windowID,
                  let currentForeground,
                  !currentForeground.isTerminated,
                  currentForeground.processIdentifier == expectedRoute.foregroundPID,
                  sameVisualResponder(expectedRoute.responder, currentResponder) else {
                throw deny()
            }
        }

        let latestPolicy = AppAccessPolicyStore.load()
        switch latestPolicy {
        case .legacy:
            if let entryPolicyState {
                guard case .legacy = entryPolicyState else { throw deny() }
            }
            return false
        case .unavailable:
            throw deny()
        case .managed:
            break
        }
        guard AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: expectedIdentity.bundleIdentifier,
            operations: operations) else {
            throw deny()
        }
        try cancellation.check()
        return true
    }

    private func backgroundShortcutForegroundNote(original: NSRunningApplication, target: NSRunningApplication) -> (note: String, evidence: ForegroundObservation) {
        let originalName = original.localizedName ?? "the original foreground app"
        let current = focusedApp()
        let evidence = ForegroundObservation(before: original, after: current)
        guard let current else {
            return (" Could not determine which app is in front after the shortcut attempt; focus was not restored.", evidence)
        }
        if current.processIdentifier == original.processIdentifier {
            return (" The original foreground app \(originalName) is still in front.", evidence)
        }
        let currentName = current.localizedName ?? "another app"
        if current.processIdentifier == target.processIdentifier {
            return (" The target app \(currentName) is now in front; the original foreground app \(originalName) was not restored.", evidence)
        }
        return (" Foreground changed from \(originalName) to \(currentName); focus was not restored.", evidence)
    }

    // The app and its focused text field for background input, checked before anything is sent: the app is named,
    // the Mac is unlocked, and the field takes text and is not a password field.
    private func backgroundTarget(_ args: [String: Any], policyTool: String,
                                  preauthorizedTarget: NSRunningApplication? = nil) throws ->
        (NSRunningApplication, BackgroundField, NSRunningApplication?) {
        guard args["window"] == nil else {
            throw ToolFailure("With background, pass app instead of window; the input goes to app's focused field.")
        }
        let resolvedTarget: NSRunningApplication?
        if let preauthorizedTarget {
            resolvedTarget = preauthorizedTarget
        } else {
            resolvedTarget = try nativeInputTarget(args, tool: policyTool, background: true,
                                                   consumesScreenshotBaseline: false)
        }
        guard let target = resolvedTarget else {
            throw ToolFailure("With background, app is required: it names the app whose focused field gets the input.")
        }
        try requireAccessibility()
        try requireUnlocked()
        let foregroundBefore = focusedApp()
        let appElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        let name = target.localizedName ?? "The app"
        let expectedRef: AXRef?
        if args["field"] != nil {
            expectedRef = try resolveRef(args, key: "field", outcome: "no input was sent")
        } else {
            expectedRef = nil
        }
        let focused = elementAttribute(appElement, kAXFocusedUIElementAttribute as CFString)
        let element: AXUIElement
        if let expectedRef {
            guard expectedRef.pid == target.processIdentifier else {
                throw ToolFailure("The field ref belongs to another app; no input was sent. Use a current text-field ref from \(name)'s Accessibility tree.", .staleRef)
            }
            element = expectedRef.element
        } else if let focused {
            element = focused
        } else {
            throw visualKeyboardFailure("\(name) reports no focused element, so the AX keyboard path sent no input. Use mac_computer_use action=screenshot, visually inspect and click the intended field in the same window, then use the returned fresh screenshot_id for type or key.", .focusLost, appName: name)
        }
        let role = shortString(attribute(element, kAXRoleAttribute as CFString)) ?? "unknown"
        guard let secure = secureState(element, role: role) else {
            throw ToolFailure("\(name) did not provide a readable AXSubrole for the selected field, so its password status is unknown; no input was sent. Refresh the Accessibility tree and try again.", .appUnresponsive)
        }
        guard !secure else {
            throw ToolFailure("\(name)'s focused element is a password field; background input does not type into password fields. No input was sent.", .unsupported)
        }
        guard backgroundTextRoles.contains(role) else {
            throw visualKeyboardFailure("\(name)'s focused element is \(role), not a supported AX text field, so the AX keyboard path sent no input. If the intended field is visible, use mac_computer_use action=screenshot, visually click it in this same window, inspect the refreshed image, then use the fresh screenshot_id for type or key.", .unsupported, appName: name)
        }
        if let expectedRef, let focused, !CFEqual(focused, expectedRef.element) {
            let recovery = backgroundFieldRecovery(expectedRef.element, role: role)
            throw ToolFailure("The expected field ref is not currently focused in \(name); no input was sent. \(recovery) Retry with the current ref only after it is focused.", .focusLost)
        } else if let expectedRef, focused == nil {
            let recovery = backgroundFieldRecovery(expectedRef.element, role: role)
            throw ToolFailure("\(name) reports no focused element matching the expected field ref; no input was sent. \(recovery) Read the focused element again before retrying.", .focusLost)
        }
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(element, &ownerPID) == .success, ownerPID == target.processIdentifier else {
            throw ToolFailure("The selected text field is no longer owned by \(name); no input was sent. Refresh the Accessibility tree and use a current field ref.", .staleRef)
        }
        let window = elementAttribute(appElement, kAXFocusedWindowAttribute as CFString).flatMap(windowTitle)
        let field = BackgroundField(element: element, ref: expectedRef,
                                    refName: args["field"] as? String, role: role,
                                    value: nil, selection: nil, window: window)
        try requireBackgroundField(target, field, sent: 0)
        let confirmedState = backgroundState(element)
        return (target, BackgroundField(element: element, ref: expectedRef,
                                        refName: args["field"] as? String, role: role,
                                        value: confirmedState.value, selection: confirmedState.selection, window: window), foregroundBefore)
    }

    private func backgroundFieldRecovery(_ element: AXUIElement, role: String) -> String {
        var suggestions: [String] = []
        let actions = availableActions(element, role: role)
        if backgroundTextRoles.contains(role), isSettable(element, kAXValueAttribute as CFString) {
            suggestions.append("If you only need to change its contents, mac_ax_action set_value with this ref can update it directly without keyboard focus.")
        }
        if actions.contains("press") {
            suggestions.append("For keyboard input, use mac_ax_action press only if you know it enters edit mode, then verify this ref is focused.")
        }
        if actions.contains("focus") {
            suggestions.append("mac_ax_action focus is deliberate and may activate the app; use it only if that is acceptable, then verify focus.")
        }
        suggestions.append("To send Enter, verify this exact ref is focused first or use an exposed Accessibility submit control.")
        return suggestions.joined(separator: " ")
    }

    // Re-check the specific element, owner, role, enabled state, and password status both before posting and
    // before reading it back. A ref may have expired or the app may reuse its AX element during a request.
    private func requireBackgroundField(_ target: NSRunningApplication, _ field: BackgroundField, sent: Int) throws {
        let name = target.localizedName ?? "The app"
        func fail(_ message: String, _ kind: FailureKind) -> ToolFailure {
            var failure = ToolFailure(message, kind)
            if sent > 0 {
                failure.details["cause_code"] = kind.rawValue
                failure.details["event_posted"] = true
                failure.details["events_posted"] = sent
            }
            return failure
        }
        if let ref = field.ref, !refs.confirmCurrentRun(ref) {
            throw fail("The expected field ref expired before input or read-back; no more events were sent. Read the Accessibility tree again and check the field.",
                       sent == 0 ? .staleRef : .outcomeUnknown)
        }
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(field.element, &ownerPID) == .success, ownerPID == target.processIdentifier else {
            throw fail("The selected field is no longer owned by \(name); no more events were sent or field text read back. Refresh its Accessibility tree.",
                       sent == 0 ? .staleRef : .outcomeUnknown)
        }
        guard let role = shortString(attribute(field.element, kAXRoleAttribute as CFString)),
              role == field.role, backgroundTextRoles.contains(role),
              (attribute(field.element, kAXEnabledAttribute as CFString) as? NSNumber)?.boolValue != false else {
            throw fail("The selected field in \(name) is no longer an available non-password text field; no more events were sent or field text read back. Refresh its Accessibility tree and inspect the field.",
                       sent == 0 ? .focusLost : .outcomeUnknown)
        }
        guard let secure = secureState(field.element, role: role) else {
            throw fail("\(name) did not provide a readable AXSubrole for the selected field, so its password status is unknown; no more events were sent or field text read back.",
                       sent == 0 ? .appUnresponsive : .outcomeUnknown)
        }
        guard !secure else {
            throw fail("The selected field in \(name) is now a password field; no more events were sent or field text read back.",
                       sent == 0 ? .unsupported : .outcomeUnknown)
        }
    }

    // Called directly before each event. Key down/up are posted as one pair after this check, so an Enter or Tab
    // key that changes focus does not cause its release event to be stranded.
    private func requireBackgroundFocus(_ target: NSRunningApplication, _ field: BackgroundField, sent: Int) throws {
        try requireBackgroundField(target, field, sent: sent)
        let name = target.localizedName ?? "The app"
        let appElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        guard let now = elementAttribute(appElement, kAXFocusedUIElementAttribute as CFString), CFEqual(now, field.element) else {
            var failure = ToolFailure(sent == 0 ? "\(name)'s focus moved away from the field; no input was sent."
                                                : "\(name)'s focus moved away after part of the event sequence was posted; no more events were sent. Read the field before retrying.",
                                      sent == 0 ? .focusLost : .outcomeUnknown)
            if sent > 0 {
                failure.details["cause_code"] = FailureKind.outcomeUnknown.rawValue
                failure.details["event_posted"] = true
                failure.details["events_posted"] = sent
            }
            throw failure
        }
    }

    private func partialBackgroundFailure(_ error: Error, eventsPosted: Int) -> ToolFailure {
        let prior = error as? ToolFailure ?? ToolFailure(String(describing: error), .outcomeUnknown)
        let description = eventsPosted == 0 ? prior.description :
            "\(prior.description) Part of the background input event sequence was posted; whether the app accepted it is unknown. Read the field before retrying."
        var failure = ToolFailure(description, eventsPosted == 0 ? prior.kind : .outcomeUnknown)
        failure.details = prior.details
        if eventsPosted > 0 {
            failure.details["cause_code"] = prior.kind.rawValue
            failure.details["event_posted"] = true
            failure.details["events_posted"] = eventsPosted
        }
        return failure
    }

    private func backgroundState(_ element: AXUIElement) -> (value: String?, selection: CFRange?) {
        let value = shortString(attribute(element, kAXValueAttribute as CFString), limit: backgroundValueLimit)
        var range = CFRange()
        guard let raw = attribute(element, kAXSelectedTextRangeAttribute as CFString), CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return (value, nil) }
        return (value, range)
    }

    private func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    private func elementAttribute(_ element: AXUIElement, _ name: CFString) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func shortString(_ value: CFTypeRef?, limit: Int = 200) -> String? {
        guard let value else { return nil }
        let string: String
        if let plain = value as? String { string = plain }
        else if let number = value as? NSNumber { string = number.stringValue }
        else { return nil }
        return cleanCellText(string, limit: limit)
    }

    // Chromium/Electron apps sometimes expose almost no AX nodes until these per-process flags are requested.
    // Keep this opt-in bounded and scoped to the explicitly named running app; any cannotComplete response
    // stops the sequence so a busy app is not queried repeatedly.
    private func recheckWebAccessibilityPolicy(args: [String: Any],
                                               entryState: AppAccessPolicyStoreState,
                                               target: ManagedAXPolicyTarget?,
                                               tool: String,
                                               expectedOperations: [AppAccessPolicyOperation],
                                               checkCancellationBeforeReturn: Bool = false) throws {
        func deny() -> ToolFailure {
            ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }

        guard let route = AppAccessPolicyEnforcement.axObservationRoute(tool: tool),
              route.requiredOperations == expectedOperations else {
            throw deny()
        }
        let policyBeforeIdentityCheck = AppAccessPolicyStore.load()
        let entryTarget: AppAccessPolicyAXTargetResolution = target.map {
            .identified($0.identity)
        } ?? .unavailable
        guard AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
            entryState: entryState, currentState: policyBeforeIdentityCheck,
            route: route, target: entryTarget) else {
            throw deny()
        }

        // Legacy entry has no captured managed target. Preserve that path only while the
        // current policy is also legacy; a transition to managed must fail closed.
        guard let target else {
            if checkCancellationBeforeReturn { try cancellation.check() }
            return
        }

        guard let currentTarget = try requireAXObservationTarget(
                args, route: route, state: policyBeforeIdentityCheck,
                targetOverride: target.application),
              AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                target.identity, currentTarget.identity),
              currentTarget.identity.bundleIdentifier == target.bundleIdentifier else {
            throw deny()
        }
        try requireCurrentManagedAXPolicyTarget(currentTarget)

        // Identity resolution can take time. Reload once more after it so a grant revoked during
        // that check is visible at the setter/tree boundary.
        let latestPolicy = AppAccessPolicyStore.load()
        guard let latestRoute = AppAccessPolicyEnforcement.axObservationRoute(tool: tool),
              latestRoute.requiredOperations == expectedOperations,
              AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: entryState, currentState: latestPolicy, route: latestRoute,
                target: .identified(currentTarget.identity)) else {
            throw deny()
        }
        if checkCancellationBeforeReturn { try cancellation.check() }
        return
    }

    private func webAccessibilityFailure(_ error: Error,
                                         request: WebAccessibilityRequest) -> Error {
        let hasAcknowledgedSetter = ["AXManualAccessibility", "AXEnhancedUserInterface"].contains {
            (request.report[$0] as? [String: Any])?["status"] as? String == "accepted"
        }
        if error is CancelledError {
            guard hasAcknowledgedSetter else { return error }
            var report = request.report
            report["status"] = "cancelled"
            var failure = ToolFailure(
                "The request was cancelled after one or more Accessibility flag setters were acknowledged. Their final effect is not confirmed; no rollback or further setter was attempted.",
                .outcomeUnknown, delivered: true)
            failure.details["web_accessibility"] = report
            return failure
        }
        let prior = error as? ToolFailure ??
            ToolFailure("The requested operation could not be completed safely.", .outcomeUnknown)
        var failure = prior
        var report = request.report
        if prior.kind == .permissionDenied {
            report["status"] = "permission_denied"
            // Preserve an AXRole already read before this later policy refusal. Reports that
            // stopped before the role query already carry not_attempted and remain unchanged.
        }
        failure.details["web_accessibility"] = report
        return failure
    }

    private func requestWebAccessibility(_ args: [String: Any],
                                         _ app: NSRunningApplication,
                                         entryState: AppAccessPolicyStoreState,
                                         policyTarget: ManagedAXPolicyTarget?) throws -> WebAccessibilityRequest {
        let attributes = ["AXManualAccessibility", "AXEnhancedUserInterface"]
        var flagReports: [String: [String: Any]] = Dictionary(uniqueKeysWithValues: attributes.map {
            ($0, ["status": "not_attempted", "readback": "unknown"])
        })
        var roleReport: [String: Any] = ["status": "not_attempted", "value": NSNull()]
        var status = "complete"
        var stoppedBy: String?
        var unanswered = 0
        var readErrors = 0
        let deadline = Date().addingTimeInterval(2.5)
        let pid = app.processIdentifier
        let expectedStart = processStartTime(pid)
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.35)

        func currentRunMatches() -> Bool {
            guard let expectedStart,
                  let current = NSRunningApplication(processIdentifier: pid), !current.isTerminated,
                  current.bundleIdentifier == app.bundleIdentifier,
                  let currentStart = processStartTime(pid) else { return false }
            return currentStart.tv_sec == expectedStart.tv_sec && currentStart.tv_usec == expectedStart.tv_usec
        }

        func stopForTimeout(_ attribute: String) {
            flagReports[attribute] = ["status": "timed_out", "readback": flagReports[attribute]?["readback"] ?? "unknown"]
            status = "app_not_answering"
            stoppedBy = "app_not_answering"
            unanswered = 1
        }
        func stopForPermission(_ attribute: String) {
            flagReports[attribute] = ["status": "permission_denied", "readback": flagReports[attribute]?["readback"] ?? "unknown"]
            status = "permission_denied"
            stoppedBy = "read_error"
            readErrors = 1
        }
        func stopForPolicy(_ attribute: String) {
            flagReports[attribute] = ["status": "permission_denied", "readback": flagReports[attribute]?["readback"] ?? "unknown"]
            status = "permission_denied"
            stoppedBy = "policy_denied"
        }
        func stopForPolicyAfterAcknowledgement() {
            status = "permission_denied"
            stoppedBy = "policy_denied"
        }
        func cancellationFailureAfterAcknowledgement() -> ToolFailure? {
            let acknowledged = attributes.contains {
                flagReports[$0]?["status"] as? String == "accepted"
            }
            guard acknowledged else { return nil }
            status = "cancelled"
            roleReport = ["status": "not_attempted", "value": NSNull()]
            let report: [String: Any] = [
                "status": status,
                "AXManualAccessibility": flagReports[attributes[0]]!,
                "AXEnhancedUserInterface": flagReports[attributes[1]]!,
                "AXRole": roleReport
            ]
            var failure = ToolFailure(
                "The request was cancelled after one or more Accessibility flag setters were acknowledged. Their final effect is not confirmed; no rollback or further setter was attempted.",
                .outcomeUnknown, delivered: true)
            failure.details["web_accessibility"] = report
            return failure
        }
        func stopForTimeLimit(_ attribute: String) {
            if flagReports[attribute]?["status"] as? String == "not_attempted" {
                flagReports[attribute] = ["status": "not_attempted", "readback": "unknown"]
            }
            status = "time_limit"
            stoppedBy = "time_limit"
        }
        func stopForRunChange(_ attribute: String, status flagStatus: String = "failed") {
            flagReports[attribute] = ["status": flagStatus, "readback": flagReports[attribute]?["readback"] ?? "unknown"]
            status = "read_error"
            stoppedBy = "read_error"
            readErrors = 1
        }

        for attribute in attributes {
            guard Date() < deadline else { stopForTimeLimit(attribute); break }
            guard currentRunMatches() else { stopForRunChange(attribute); break }
            do {
                try recheckWebAccessibilityPolicy(
                    args: args, entryState: entryState, target: policyTarget, tool: "mac_ui_tree",
                    expectedOperations: [.observation])
            } catch let error as CancelledError {
                throw error
            } catch {
                stopForPolicy(attribute)
                break
            }
            var currentValue: CFTypeRef?
            let readError = AXUIElementCopyAttributeValue(element, attribute as CFString, &currentValue)
            var readback = "unknown"
            switch readError {
            case .success:
                guard let number = currentValue as? NSNumber,
                      CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    flagReports[attribute] = ["status": "failed", "readback": "unknown"]
                    continue
                }
                if number.boolValue {
                    flagReports[attribute] = ["status": "already_enabled", "readback": "enabled"]
                    continue
                }
                readback = "disabled"
            case .noValue, .attributeUnsupported:
                break
            case .cannotComplete:
                stopForTimeout(attribute)
                break
            case .apiDisabled:
                stopForPermission(attribute)
                break
            default:
                flagReports[attribute] = ["status": "failed", "readback": "unknown"]
                continue
            }
            if stoppedBy != nil { break }
            flagReports[attribute] = ["status": "not_attempted", "readback": readback]
            guard Date() < deadline else { stopForTimeLimit(attribute); break }
            guard currentRunMatches() else { stopForRunChange(attribute); break }

            do {
                try recheckWebAccessibilityPolicy(
                    args: args, entryState: entryState, target: policyTarget,
                    tool: "mac_prepare_web_accessibility",
                    expectedOperations: [.observation, .backgroundInput],
                    checkCancellationBeforeReturn: true)
            } catch let error as CancelledError {
                if let failure = cancellationFailureAfterAcknowledgement() {
                    throw failure
                }
                throw error
            } catch {
                stopForPolicy(attribute)
                break
            }

            let setError = AXUIElementSetAttributeValue(element, attribute as CFString, kCFBooleanTrue)
            switch setError {
            case .success:
                flagReports[attribute] = ["status": "accepted", "readback": "unknown"]
                guard Date() < deadline else { stopForTimeLimit(attribute); break }
                guard currentRunMatches() else { stopForRunChange(attribute, status: "accepted"); break }
                do {
                    try recheckWebAccessibilityPolicy(
                        args: args, entryState: entryState, target: policyTarget, tool: "mac_ui_tree",
                        expectedOperations: [.observation])
                } catch let error as CancelledError {
                    throw error
                } catch {
                    stopForPolicyAfterAcknowledgement()
                    break
                }
                var readbackValue: CFTypeRef?
                let readbackError = AXUIElementCopyAttributeValue(element, attribute as CFString, &readbackValue)
                switch readbackError {
                case .success:
                    var observedReadback = "unknown"
                    if let number = readbackValue as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                        observedReadback = number.boolValue ? "enabled" : "disabled"
                    }
                    flagReports[attribute] = ["status": "accepted", "readback": observedReadback]
                case .noValue, .attributeUnsupported:
                    flagReports[attribute] = ["status": "accepted", "readback": "unknown"]
                case .cannotComplete:
                    flagReports[attribute] = ["status": "accepted", "readback": "unknown"]
                    status = "app_not_answering"
                    stoppedBy = "app_not_answering"
                    unanswered = 1
                case .apiDisabled:
                    flagReports[attribute] = ["status": "accepted", "readback": "unknown"]
                    status = "permission_denied"
                    stoppedBy = "read_error"
                    readErrors = 1
                default:
                    flagReports[attribute] = ["status": "accepted", "readback": "unknown"]
                }
            case .attributeUnsupported, .actionUnsupported, .notImplemented, .illegalArgument, .noValue:
                flagReports[attribute] = ["status": "unsupported", "readback": readback]
            case .cannotComplete:
                stopForTimeout(attribute)
            case .apiDisabled:
                stopForPermission(attribute)
            case .invalidUIElement:
                flagReports[attribute] = ["status": "failed", "readback": readback]
                status = "read_error"
                stoppedBy = "read_error"
                readErrors = 1
            default:
                flagReports[attribute] = ["status": "failed", "readback": readback]
            }
            if stoppedBy != nil { break }
        }

        if stoppedBy == nil {
            do {
                try recheckWebAccessibilityPolicy(
                    args: args, entryState: entryState, target: policyTarget, tool: "mac_ui_tree",
                    expectedOperations: [.observation])
            } catch let error as CancelledError {
                throw error
            } catch {
                stopForPolicyAfterAcknowledgement()
            }
        }

        if stoppedBy == nil {
            guard Date() < deadline else {
                status = "time_limit"
                stoppedBy = "time_limit"
                return (["status": status,
                         "AXManualAccessibility": flagReports[attributes[0]]!,
                         "AXEnhancedUserInterface": flagReports[attributes[1]]!,
                         "AXRole": roleReport], stoppedBy, unanswered, readErrors)
            }
            guard currentRunMatches() else {
                status = "read_error"
                stoppedBy = "read_error"
                readErrors = 1
                roleReport = ["status": "failed", "value": NSNull()]
                let report: [String: Any] = ["status": status,
                                             "AXManualAccessibility": flagReports[attributes[0]]!,
                                             "AXEnhancedUserInterface": flagReports[attributes[1]]!,
                                             "AXRole": roleReport]
                return (report, stoppedBy, unanswered, readErrors)
            }
            var roleValue: CFTypeRef?
            let roleError = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)
            switch roleError {
            case .success:
                if let role = shortString(roleValue, limit: 100), !role.isEmpty {
                    roleReport = ["status": "read", "value": role]
                } else {
                    roleReport = ["status": "failed", "value": NSNull()]
                }
            case .noValue, .attributeUnsupported:
                roleReport = ["status": "unsupported", "value": NSNull()]
            case .cannotComplete:
                roleReport = ["status": "timed_out", "value": NSNull()]
                status = "app_not_answering"
                stoppedBy = "app_not_answering"
                unanswered = 1
            case .apiDisabled:
                roleReport = ["status": "permission_denied", "value": NSNull()]
                status = "permission_denied"
                stoppedBy = "read_error"
                readErrors = 1
            default:
                roleReport = ["status": "failed", "value": NSNull()]
            }
        }

        let report: [String: Any] = ["status": status,
                                     "AXManualAccessibility": flagReports[attributes[0]]!,
                                     "AXEnhancedUserInterface": flagReports[attributes[1]]!,
                                     "AXRole": roleReport]
        return (report, stoppedBy, unanswered, readErrors)
    }

    private func prepareWebAccessibility(_ args: [String: Any]) throws -> [String: Any] {
        let allowed = Set(["app", "max_depth"])
        let unknown = Set(args.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw ToolFailure("mac_prepare_web_accessibility does not take \(unknown.sorted().joined(separator: ", ")).")
        }
        guard let appName = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty else {
            throw ToolFailure("app must be a non-empty app name or bundle ID.")
        }
        let depth: Double
        if let rawDepth = args["max_depth"] {
            guard let number = rawDepth as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw ToolFailure("max_depth must be 0 to \(treeDepthLimit).")
            }
            depth = number.doubleValue
        } else {
            depth = Double(treeDefaultDepth)
        }
        guard depth.isFinite, depth.rounded() == depth, depth >= 0, depth <= Double(treeDepthLimit) else {
            throw ToolFailure("max_depth must be 0 to \(treeDepthLimit).")
        }

        let appAccessPolicy = AppAccessPolicyStore.load()
        guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_prepare_web_accessibility") else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        let policyTarget = try requireAXObservationTarget(args, route: policyRoute,
                                                          state: appAccessPolicy)
        let app: NSRunningApplication
        if let policyTarget {
            app = policyTarget.application
            try requireAccessibility()
        } else {
            // Legacy keeps its existing resolver and Accessibility preflight.
            app = try appToRead(args)
        }
        try requireUnlocked()
        try requireCurtainOff("web Accessibility setup")
        try requireCurrentManagedAXPolicyTarget(policyTarget)
        let report = try requestWebAccessibility(args, app, entryState: appAccessPolicy,
                                                 policyTarget: policyTarget)
        do {
            try recheckWebAccessibilityPolicy(args: args, entryState: appAccessPolicy,
                                              target: policyTarget,
                                              tool: "mac_ui_tree",
                                              expectedOperations: [.observation])
        } catch {
            throw webAccessibilityFailure(error, request: report)
        }

        // A failed background-input check can still leave observation authorized. In that case
        // return the tree and the per-flag partial acknowledgement; uiTree performs its own gate.
        var treeRequest = report
        if report.stoppedBy == "policy_denied" {
            treeRequest.stoppedBy = nil
        }
        do {
            return try uiTree(args, appOverride: app, webAccessibility: treeRequest,
                              policyEntryState: appAccessPolicy,
                              policyEntryTarget: policyTarget)
        } catch {
            throw webAccessibilityFailure(error, request: report)
        }
    }

    private func menuResolve(_ args: [String: Any]) throws -> [String: Any] {
        let openSubmenus: Bool
        if let rawOpen = args["open_submenus"] {
            guard let value = MenuPathMutationPolicy.booleanValue(rawOpen) else {
                throw ToolFailure("open_submenus must be a boolean; true opts into opening intermediate submenus.")
            }
            openSubmenus = value
        } else {
            openSubmenus = false
        }
        let pressTarget: Bool
        if let rawPress = args["press_target"] {
            guard let value = MenuPathMutationPolicy.booleanValue(rawPress) else {
                throw ToolFailure("press_target must be a boolean; true opts into pressing the final menu item.")
            }
            pressTarget = value
        } else {
            pressTarget = false
        }
        guard let appQuery = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !appQuery.isEmpty, appQuery.count <= 200 else {
            throw ToolFailure("app must be a running app name or bundle ID of 1 to 200 characters.")
        }
        guard let path = args["path"] as? [String], !path.isEmpty,
              path.count <= 16,
              path.allSatisfy({ !$0.isEmpty && $0.count <= 200 }) else {
            throw ToolFailure("path must contain 1 to 16 non-empty exact menu labels, each at most 200 characters.")
        }

        let appAccessPolicy = AppAccessPolicyStore.load()
        guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_menu_resolve", openSubmenus: openSubmenus,
            pressTarget: pressTarget) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        let policyTarget = try requireAXObservationTarget(args, route: policyRoute,
                                                          state: appAccessPolicy)
        let app: NSRunningApplication
        if let policyTarget {
            app = policyTarget.application
            try requireAccessibility()
        } else {
            app = try appToRead(args)
        }
        let pid = app.processIdentifier
        guard let owner = refs.owner(pid) else {
            throw ToolFailure("Could not confirm the selected app's process identity; no menu path was resolved.", .staleRef)
        }
        try requireCurrentManagedAXPolicyTarget(policyTarget, owner: owner,
                                                requireOwner: policyTarget != nil)
        guard menuPathProcessMatches(pid, owner.start) else {
            throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "process_changed")
        }
        if openSubmenus || pressTarget {
            try requireUnlocked()
            try requireCurtainOff(pressTarget ? "pressing an AX menu target" : "opening AX submenus")
            guard let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
                  foreground.processIdentifier == pid,
                  let foregroundStart = processStartTime(pid),
                  foregroundStart.tv_sec == owner.start.tv_sec,
                  foregroundStart.tv_usec == owner.start.tv_usec else {
                let operation = pressTarget ? "menu AXPress" : "open_submenus"
                throw ToolFailure("\(operation) requires the exact named app to already be frontmost; the app was not activated and no AXPress was sent.", .focusLost, delivered: false)
            }
        }

        let started = DispatchTime.now().uptimeNanoseconds
        let (deadline, overflow) = started.addingReportingOverflow(5_000_000_000)
        let operationDeadline = overflow ? UInt64.max : deadline
        let reader = MenuPathAXReader(expectedPID: pid, expectedStart: owner.start,
                                      cancellation: cancellation, operationDeadline: operationDeadline)
        let appElement = AXUIElementCreateApplication(pid)
        let root: AXUIElement
        do {
            root = try reader.menuBarElement(from: appElement)
        } catch {
            throw menuPathAXReadFailure(error, stage: "menu_bar", snapshot: owner.snapshot)
        }

        let limits = MenuPathLimits(maximumDepth: 16, maximumChildrenPerNode: 128,
                                    maximumTotalNodes: 512, timeoutNanoseconds: 2_000_000_000)
        let resolver = MenuPathResolver(limits: limits)
        var submenuPressAttempts: [String] = []
        var submenuPressAcknowledged: [String] = []
        var targetPressEvidence = MenuPathTargetPressEvidence()

        let initialFocusedWindow: MenuPathAXIdentity?
        if openSubmenus || pressTarget {
            do {
                initialFocusedWindow = try reader.focusedWindowElement(from: appElement).map(MenuPathAXIdentity.init(element:))
            } catch {
                throw menuPathAXReadFailure(error, stage: "focused_window", snapshot: owner.snapshot)
            }
            if pressTarget && initialFocusedWindow == nil {
                throw ToolFailure("press_target requires a provable focused window for the named app; no AXPress was sent.",
                                  .focusLost, delivered: false)
            }
        } else {
            initialFocusedWindow = nil
        }

        func recheckCurrentMenuMutationPolicy() throws {
            let currentPolicy = AppAccessPolicyStore.load()
            func deny() -> ToolFailure {
                ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }

            guard let currentRoute = AppAccessPolicyEnforcement.axObservationRoute(
                tool: "mac_menu_resolve", openSubmenus: openSubmenus,
                pressTarget: pressTarget) else {
                throw deny()
            }
            if case .legacy = currentPolicy {
                guard AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                    entryState: appAccessPolicy, currentState: currentPolicy,
                    route: currentRoute, target: .unavailable) else {
                    throw deny()
                }
                return
            }

            guard let currentTarget = try managedAXPolicyTarget(args, state: currentPolicy) else {
                throw deny()
            }
            let expectedOwnerIdentity = AppAccessPolicyAXProcessIdentity(
                pid: Int32(pid), processStartSeconds: Int64(owner.start.tv_sec),
                processStartMicroseconds: owner.start.tv_usec,
                bundleIdentifier: owner.bundleIdentifier)
            guard AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                    currentTarget.identity, expectedOwnerIdentity),
                  refs.snapshot(of: pid) == owner.snapshot,
                  menuPathProcessMatches(pid, owner.start) else {
                throw deny()
            }
            if let policyTarget, currentTarget.identity != policyTarget.identity {
                throw deny()
            }
            try requireCurrentManagedAXPolicyTarget(currentTarget, owner: refs.owner(pid), requireOwner: true)
            guard let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
                  foreground.processIdentifier == pid,
                  let currentStart = processStartTime(pid),
                  currentStart.tv_sec == owner.start.tv_sec,
                  currentStart.tv_usec == owner.start.tv_usec else {
                throw deny()
            }
            guard !cancellation.isCancelled else {
                throw ToolFailure("The menu operation was cancelled before AXPress; no additional AXPress was sent.",
                                  .timeout, delivered: false)
            }
            guard DispatchTime.now().uptimeNanoseconds < operationDeadline else {
                throw ToolFailure("The bounded menu operation expired before AXPress; no additional AXPress was sent.",
                                  .timeout, delivered: false)
            }
            let latestPolicy = AppAccessPolicyStore.load()
            guard AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: appAccessPolicy, currentState: latestPolicy,
                route: currentRoute, target: .identified(currentTarget.identity)) else {
                throw deny()
            }
        }

        func validateTargetPressState() throws {
            try requireUnlocked()
            try requireCurtainOff("pressing a resolved AX menu target")
            guard let initialFocusedWindow else {
                throw ToolFailure("press_target requires a focused window identity; no AXPress was sent.",
                                  .focusLost, delivered: false)
            }
            guard !cancellation.isCancelled else {
                throw ToolFailure("The target menu operation was cancelled before AXPress; no target press was sent.",
                                  .timeout, delivered: false)
            }
            guard DispatchTime.now().uptimeNanoseconds < operationDeadline else {
                throw ToolFailure("The bounded menu operation expired before target AXPress; no target press was sent.",
                                  .timeout, delivered: false)
            }
            guard refs.snapshot(of: pid) == owner.snapshot,
                  menuPathProcessMatches(pid, owner.start),
                  let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
                  foreground.processIdentifier == pid,
                  let foregroundStart = processStartTime(pid),
                  foregroundStart.tv_sec == owner.start.tv_sec,
                  foregroundStart.tv_usec == owner.start.tv_usec else {
                throw ToolFailure("The target process or foreground identity changed before AXPress; no target press was sent.",
                                  .staleRef, delivered: false)
            }
            let focusedWindow = try reader.focusedWindowElement(from: appElement).map(MenuPathAXIdentity.init(element:))
            guard focusedWindow == initialFocusedWindow else {
                throw ToolFailure("The target app's focused window changed before AXPress; no target press was sent.",
                                  .focusLost, delivered: false)
            }
        }

        if openSubmenus {
            var componentIndexByIdentity: [MenuPathAXIdentity: Int] = [:]
            var resolvedPrefixByCount: [Int: [MenuPathResolvedPrefixComponent<MenuPathAXIdentity>]] = [:]

            func validateSubmenuState() throws {
                try requireUnlocked()
                try requireCurtainOff("opening AX submenus")
                guard !cancellation.isCancelled else {
                    throw ToolFailure("The submenu operation was cancelled; no further AXPress was sent.", .timeout,
                                      delivered: submenuPressAttempts.isEmpty ? false : nil)
                }
                guard DispatchTime.now().uptimeNanoseconds < operationDeadline else {
                    throw ToolFailure("The bounded submenu operation timed out before another AXPress.", .timeout,
                                      delivered: submenuPressAttempts.isEmpty ? false : nil)
                }
                guard refs.snapshot(of: pid) == owner.snapshot,
                      menuPathProcessMatches(pid, owner.start),
                      let foreground = frontmostFromWorkspace(), !foreground.isTerminated,
                      foreground.processIdentifier == pid,
                      let currentStart = processStartTime(pid),
                      currentStart.tv_sec == owner.start.tv_sec,
                      currentStart.tv_usec == owner.start.tv_usec else {
                    throw ToolFailure("The named app process or foreground identity changed; no further submenu AXPress was sent.", .staleRef,
                                      delivered: submenuPressAttempts.isEmpty ? false : nil)
                }
                let focusedWindow = try reader.focusedWindowElement(from: appElement).map(MenuPathAXIdentity.init(element:))
                guard focusedWindow == initialFocusedWindow else {
                    throw ToolFailure("The target app's focused window changed; no further submenu AXPress was sent.", .focusLost,
                                      delivered: submenuPressAttempts.isEmpty ? false : nil)
                }
            }

            func freshSubmenuRoot(stage: String) throws -> AXUIElement {
                do {
                    try validateSubmenuState()
                } catch let failure as ToolFailure {
                    throw failure
                } catch {
                    throw menuPathAXReadFailure(error, stage: stage, snapshot: owner.snapshot)
                }
                let fresh: AXUIElement
                do {
                    fresh = try reader.menuBarElement(from: appElement)
                } catch {
                    throw menuPathAXReadFailure(error, stage: stage, snapshot: owner.snapshot)
                }
                guard CFEqual(root, fresh), refs.snapshot(of: pid) == owner.snapshot,
                      menuPathProcessMatches(pid, owner.start) else {
                    throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "snapshot_changed")
                }
                return fresh
            }

            func staleSubmenuPathBeforePress(_ issue: String) -> ToolFailure {
                var failure = ToolFailure("The exact submenu path changed immediately before AXPress; no additional AXPress was sent.",
                                          .staleRef, delivered: false)
                failure.details = ["issue": issue, "snapshot": owner.snapshot]
                return failure
            }

            do {
                _ = try MenuPathSubmenuOpener().open(
                    path,
                    resolvePrefix: { prefix in
                        let currentRoot = try freshSubmenuRoot(stage: "submenu_resolve")
                        let resolved = resolver.resolve(prefix, from: currentRoot, using: reader,
                                                        isCancelled: { self.cancellation.isCancelled })
                        switch resolved {
                        case .success(let value):
                            for (index, identity) in value.steps.map(\.identity).enumerated() {
                                componentIndexByIdentity[identity] = index
                            }
                            let components = value.steps.map {
                                MenuPathResolvedPrefixComponent(component: $0.component,
                                                                identity: $0.identity,
                                                                role: $0.role)
                            }
                            if resolvedPrefixByCount[prefix.count] == nil {
                                resolvedPrefixByCount[prefix.count] = components
                            }
                            return .resolved(components)
                        case .failure(let failure)
                            where failure.issue == .noMatch && failure.stepIndex == prefix.count - 1:
                            let parentPath = Array(prefix.dropLast())
                            guard !parentPath.isEmpty else {
                                throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                                          submenuPressAttemptCount: submenuPressAttempts.count,
                                                          targetPressAttempted: targetPressEvidence.attempted)
                            }
                            switch resolver.resolve(parentPath, from: currentRoot, using: reader,
                                                    isCancelled: { self.cancellation.isCancelled }) {
                            case .success(let parent):
                                for (index, identity) in parent.steps.map(\.identity).enumerated() {
                                    componentIndexByIdentity[identity] = index
                                }
                                let parentComponents = parent.steps.map {
                                    MenuPathResolvedPrefixComponent(component: $0.component,
                                                                    identity: $0.identity,
                                                                    role: $0.role)
                                }
                                if resolvedPrefixByCount[parentPath.count] == nil {
                                    resolvedPrefixByCount[parentPath.count] = parentComponents
                                }
                                return .missing(
                                    stepIndex: failure.stepIndex,
                                    resolvedPrefix: parentComponents
                                )
                            case .failure(let parentFailure):
                                throw menuPathToolFailure(parentFailure, snapshot: owner.snapshot,
                                                          submenuPressAttemptCount: submenuPressAttempts.count,
                                                          targetPressAttempted: targetPressEvidence.attempted)
                            }
                        case .failure(let failure):
                            throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                                      submenuPressAttemptCount: submenuPressAttempts.count,
                                                      targetPressAttempted: targetPressEvidence.attempted)
                        }
                    },
                    canOpen: { identity in
                        _ = try freshSubmenuRoot(stage: "submenu_preflight")
                        do {
                            return try reader.canOpenSubmenu(identity.element)
                        } catch {
                            throw menuPathAXReadFailure(error, stage: "submenu_preflight", snapshot: owner.snapshot)
                        }
                    },
                    press: { identity in
                        guard let index = componentIndexByIdentity[identity], path.indices.contains(index) else {
                            throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "identity_not_resolved")
                        }
                        guard let expectedParentPath = resolvedPrefixByCount[index + 1],
                              expectedParentPath.count == index + 1,
                              expectedParentPath.map(\.component) == Array(path.prefix(index + 1)),
                              expectedParentPath[index].identity == identity else {
                            throw staleSubmenuPathBeforePress("earlier_parent_path_unavailable")
                        }
                        try reader.pressSubmenu(identity.element,
                                                validateBeforeSend: {
                                                    let currentRoot = try freshSubmenuRoot(stage: "submenu_before_event")
                                                    let parentPath = Array(path.prefix(index + 1))
                                                    let parentResolution = resolver.resolve(
                                                        parentPath,
                                                        from: currentRoot,
                                                        using: reader,
                                                        isCancelled: { self.cancellation.isCancelled }
                                                    )
                                                    let freshParent: MenuPathResolvedPath<AXUIElement, MenuPathAXIdentity>
                                                    switch parentResolution {
                                                    case .success(let value):
                                                        freshParent = value
                                                    case .failure(let failure):
                                                        throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                                                                  submenuPressAttemptCount: submenuPressAttempts.count,
                                                                                  targetPressAttempted: targetPressEvidence.attempted)
                                                    }
                                                    let freshParentComponents = freshParent.steps.map {
                                                        MenuPathResolvedPrefixComponent(component: $0.component,
                                                                                        identity: $0.identity,
                                                                                        role: $0.role)
                                                    }
                                                    guard freshParentComponents == expectedParentPath,
                                                          let freshParentTarget = freshParent.steps.last,
                                                          freshParentTarget.identity == identity,
                                                          freshParentTarget.component == path[index] else {
                                                        throw staleSubmenuPathBeforePress("parent_identity_role_or_path_changed")
                                                    }

                                                    let nextPath = Array(path.prefix(index + 2))
                                                    switch resolver.resolve(
                                                        nextPath,
                                                        from: currentRoot,
                                                        using: reader,
                                                        isCancelled: { self.cancellation.isCancelled }
                                                    ) {
                                                    case .success:
                                                        throw staleSubmenuPathBeforePress("next_component_already_exposed")
                                                    case .failure(let failure)
                                                        where failure.issue == .noMatch && failure.stepIndex == index + 1:
                                                        let expectedEntries = expectedParentPath.map {
                                                            MenuPathPathEntry(component: $0.component,
                                                                              identity: $0.identity)
                                                        }
                                                        guard failure.resolvedPrefix == expectedEntries else {
                                                            throw staleSubmenuPathBeforePress("next_component_parent_path_changed")
                                                        }
                                                    case .failure(let failure):
                                                        throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                                                                  submenuPressAttemptCount: submenuPressAttempts.count,
                                                                                  targetPressAttempted: targetPressEvidence.attempted)
                                                    }

                                                    return freshParentTarget.node
                                                },
                                                authorizeBeforeSend: { try recheckCurrentMenuMutationPolicy() },
                                                willSend: { submenuPressAttempts.append(path[index]) })
                        submenuPressAcknowledged.append(path[index])
                        _ = try freshSubmenuRoot(stage: "submenu_after_press")
                    }
                )
            } catch {
                if !submenuPressAttempts.isEmpty {
                    throw menuPathMutationOutcomeUnknown(error, snapshot: owner.snapshot,
                                                         openSubmenus: openSubmenus,
                                                         pressTarget: pressTarget,
                                                         submenuAttempts: submenuPressAttempts,
                                                         submenuAcknowledged: submenuPressAcknowledged,
                                                         targetEvidence: targetPressEvidence)
                }
                if let openFailure = error as? MenuPathSubmenuOpeningFailure {
                    var failure = ToolFailure("Could not safely open the requested intermediate submenu; no AXPress was sent.", .unsupported, delivered: false)
                    failure.details = ["issue": String(describing: openFailure.issue),
                                       "press_attempt_step_indices": openFailure.pressAttemptStepIndices,
                                       "final_leaf_activated": false]
                    if let fallback = MenuPathVisualFallbackPolicy.errorDetails(
                        code: failure.kind.rawValue,
                        reason: MenuPathVisualFallbackPolicy.reason(for: openFailure.issue),
                        submenuPressAttemptCount: submenuPressAttempts.count,
                        targetPressAttempted: targetPressEvidence.attempted) {
                        failure.details.merge(fallback) { _, new in new }
                    }
                    if pressTarget {
                        failure.details.merge(menuPathTargetPressEvidenceDetails(
                            snapshot: owner.snapshot, openSubmenus: openSubmenus, pressTarget: pressTarget,
                            submenuAttempts: submenuPressAttempts, submenuAcknowledged: submenuPressAcknowledged,
                            targetEvidence: targetPressEvidence)) { current, _ in current }
                    }
                    throw failure
                }
                if pressTarget {
                    throw menuPathTargetPressNotSent(error, snapshot: owner.snapshot,
                                                     openSubmenus: openSubmenus,
                                                     submenuAttempts: submenuPressAttempts,
                                                     submenuAcknowledged: submenuPressAcknowledged,
                                                     targetEvidence: targetPressEvidence,
                                                     stage: "submenu_preflight")
                }
                if let failure = error as? ToolFailure { throw failure }
                throw menuPathAXReadFailure(error, stage: "submenu_preflight", snapshot: owner.snapshot)
            }
        }

        do {
        let first = resolver.resolve(path, from: root, using: reader,
                                     isCancelled: { self.cancellation.isCancelled })
        let firstResolved: MenuPathResolvedPath<AXUIElement, MenuPathAXIdentity>
        switch first {
        case .success(let resolved): firstResolved = resolved
        case .failure(let failure):
            throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                      submenuPressAttemptCount: submenuPressAttempts.count,
                                      targetPressAttempted: targetPressEvidence.attempted)
        }

        let middleRoot: AXUIElement
        do {
            middleRoot = try reader.menuBarElement(from: appElement)
        } catch {
            throw menuPathAXReadFailure(error, stage: "snapshot_check", snapshot: owner.snapshot)
        }
        guard CFEqual(root, middleRoot), refs.snapshot(of: pid) == owner.snapshot,
              menuPathProcessMatches(pid, owner.start) else {
            throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "snapshot_changed")
        }

        let verified = resolver.resolve(path, from: middleRoot, using: reader,
                                        isCancelled: { self.cancellation.isCancelled })
        let verifiedPath: MenuPathResolvedPath<AXUIElement, MenuPathAXIdentity>
        switch verified {
        case .success(let resolved): verifiedPath = resolved
        case .failure(let failure):
            switch failure.issue {
            case .cancelled, .timedOut, .readerFailed:
                throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                          submenuPressAttemptCount: submenuPressAttempts.count,
                                          targetPressAttempted: targetPressEvidence.attempted)
            default:
                throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "snapshot_changed")
            }
        }

        let finalRoot: AXUIElement
        do {
            finalRoot = try reader.menuBarElement(from: appElement)
        } catch {
            throw menuPathAXReadFailure(error, stage: "snapshot_check", snapshot: owner.snapshot)
        }
        guard CFEqual(middleRoot, finalRoot),
              firstResolved.identities == verifiedPath.identities,
              firstResolved.steps.map(\.role) == verifiedPath.steps.map(\.role),
              firstResolved.steps.map(\.component) == verifiedPath.steps.map(\.component),
              firstResolved.inspectedNodeCount == verifiedPath.inspectedNodeCount,
              refs.snapshot(of: pid) == owner.snapshot,
              menuPathProcessMatches(pid, owner.start) else {
            throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "snapshot_changed")
        }
        guard !cancellation.isCancelled else {
            throw ToolFailure("The menu path read was cancelled before refs were issued; nothing was opened or clicked.", .timeout,
                              delivered: false)
        }

        let resultPath = try MenuPathToolResultMapping.path(from: verifiedPath) { step in
            refs.ref(for: step.node, role: step.role, owner: owner)
        }
        guard let target = verifiedPath.steps.last,
              refs.snapshot(of: pid) == owner.snapshot,
              menuPathProcessMatches(pid, owner.start) else {
            throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "snapshot_changed")
        }
        guard DispatchTime.now().uptimeNanoseconds < operationDeadline else {
            throw menuPathAXReadFailure(MenuPathReadInterruption.timedOut,
                                        stage: "ref_issue", snapshot: owner.snapshot)
        }
        let targetRef = resultPath.targetRef
        guard !cancellation.isCancelled else {
            throw ToolFailure("The menu path read was cancelled before completion; no menu was opened or clicked.", .timeout,
                              delivered: false)
        }
        guard DispatchTime.now().uptimeNanoseconds < operationDeadline else {
            throw menuPathAXReadFailure(MenuPathReadInterruption.timedOut,
                                        stage: "ref_issue", snapshot: owner.snapshot)
        }
        if pressTarget {
            let expectedComponents = verifiedPath.steps.map {
                MenuPathResolvedPrefixComponent(component: $0.component,
                                                identity: $0.identity,
                                                role: $0.role)
            }

            func targetPressRefusal(_ issue: String, _ message: String) -> ToolFailure {
                var failure = ToolFailure(message, .unsupported, delivered: false)
                failure.details = ["issue": issue, "snapshot": owner.snapshot]
                if let fallback = MenuPathVisualFallbackPolicy.errorDetails(
                    code: failure.kind.rawValue,
                    reason: .unsupportedTargetLeaf,
                    submenuPressAttemptCount: submenuPressAttempts.count,
                    targetPressAttempted: targetPressEvidence.attempted) {
                    failure.details.merge(fallback) { _, new in new }
                }
                return failure
            }

            func freshLeafTargetForPress() throws -> AXUIElement {
                try validateTargetPressState()
                let freshRoot: AXUIElement
                do {
                    freshRoot = try reader.menuBarElement(from: appElement)
                } catch {
                    throw menuPathAXReadFailure(error, stage: "target_prepress_menu_bar", snapshot: owner.snapshot)
                }
                guard CFEqual(root, freshRoot),
                      refs.snapshot(of: pid) == owner.snapshot,
                      menuPathProcessMatches(pid, owner.start) else {
                    throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "target_prepress_snapshot_changed")
                }
                let freshResolution = resolver.resolve(path, from: freshRoot, using: reader,
                                                       isCancelled: { self.cancellation.isCancelled })
                let freshPath: MenuPathResolvedPath<AXUIElement, MenuPathAXIdentity>
                switch freshResolution {
                case .success(let resolved): freshPath = resolved
                case .failure(let failure):
                    throw menuPathToolFailure(failure, snapshot: owner.snapshot,
                                              submenuPressAttemptCount: submenuPressAttempts.count,
                                              targetPressAttempted: targetPressEvidence.attempted)
                }
                let freshComponents = freshPath.steps.map {
                    MenuPathResolvedPrefixComponent(component: $0.component,
                                                    identity: $0.identity,
                                                    role: $0.role)
                }
                guard freshComponents == expectedComponents,
                      let freshTarget = freshPath.steps.last,
                      freshTarget.identity == target.identity,
                      CFEqual(freshTarget.node, target.node) else {
                    throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "target_prepress_path_changed")
                }
                let currentTargetRef = refs.ref(for: freshTarget.node, role: freshTarget.role, owner: owner)
                guard MenuPathTargetPressPolicy.matchesFreshResolution(
                    expected: expectedComponents,
                    current: freshComponents,
                    expectedSnapshot: owner.snapshot,
                    currentSnapshot: refs.snapshot(of: pid) ?? "",
                    expectedTargetRef: targetRef,
                    currentTargetRef: currentTargetRef
                ) else {
                    throw menuPathSnapshotFailure(snapshot: owner.snapshot, issue: "target_prepress_ref_or_snapshot_changed")
                }
                guard freshTarget.role == "AXMenuItem" else {
                    throw targetPressRefusal("target_role_unsupported",
                                             "press_target requires the final path item to have role AXMenuItem; no AXPress was sent.")
                }
                guard try reader.canPressLeafTarget(freshTarget.node) else {
                    throw targetPressRefusal("target_not_a_pressable_leaf",
                                             "The final AXMenuItem did not expose complete children proving it is not a submenu and an available AXPress action; no AXPress was sent.")
                }
                return freshTarget.node
            }

            do {
                let freshTarget = try freshLeafTargetForPress()
                try reader.pressTarget(freshTarget,
                                       validateBeforeSend: { try freshLeafTargetForPress() },
                                       authorizeBeforeSend: { try recheckCurrentMenuMutationPolicy() },
                                       willSend: { targetPressEvidence.willSend() },
                                       didReturn: { targetPressEvidence.actionReturned(success: $0) })
                try validateTargetPressState()
            } catch {
                if targetPressEvidence.attempted || !submenuPressAttempts.isEmpty {
                    throw menuPathMutationOutcomeUnknown(error, snapshot: owner.snapshot,
                                                         openSubmenus: openSubmenus,
                                                         pressTarget: pressTarget,
                                                         submenuAttempts: submenuPressAttempts,
                                                         submenuAcknowledged: submenuPressAcknowledged,
                                                         targetEvidence: targetPressEvidence)
                }
                throw menuPathTargetPressNotSent(error, snapshot: owner.snapshot,
                                                 openSubmenus: openSubmenus,
                                                 submenuAttempts: submenuPressAttempts,
                                                 submenuAcknowledged: submenuPressAcknowledged,
                                                 targetEvidence: targetPressEvidence,
                                                 stage: "target_preflight")
            }
        }

        let summary = MenuPathToolResultMapping.summary(
            for: resultPath,
            snapshot: owner.snapshot,
            openSubmenus: openSubmenus,
            pressTarget: pressTarget,
            submenuPressAttempts: submenuPressAttempts,
            submenuPressAcknowledged: submenuPressAcknowledged,
            targetPressEvidence: targetPressEvidence)
        return [
            "app": app.localizedName ?? appQuery,
            "bundle_id": app.bundleIdentifier ?? "",
            "pid": pid,
            "snapshot": owner.snapshot
        ].merging(summary) { _, mapped in mapped }
        } catch {
            if targetPressEvidence.attempted || !submenuPressAttempts.isEmpty {
                throw menuPathMutationOutcomeUnknown(error, snapshot: owner.snapshot,
                                                     openSubmenus: openSubmenus,
                                                     pressTarget: pressTarget,
                                                     submenuAttempts: submenuPressAttempts,
                                                     submenuAcknowledged: submenuPressAcknowledged,
                                                     targetEvidence: targetPressEvidence)
            }
            if pressTarget {
                throw menuPathTargetPressNotSent(error, snapshot: owner.snapshot,
                                                 openSubmenus: openSubmenus,
                                                 submenuAttempts: submenuPressAttempts,
                                                 submenuAcknowledged: submenuPressAcknowledged,
                                                 targetEvidence: targetPressEvidence,
                                                 stage: "target_preflight")
            }
            throw error
        }
    }

    private func menuPathTargetPressEvidenceDetails(snapshot: String,
                                                    openSubmenus: Bool,
                                                    pressTarget: Bool,
                                                    submenuAttempts: [String],
                                                    submenuAcknowledged: [String],
                                                    targetEvidence: MenuPathTargetPressEvidence) -> [String: Any] {
        ["snapshot": snapshot,
         "open_submenus": openSubmenus,
         "press_target": pressTarget,
         "submenu_press_attempts": submenuAttempts,
         "submenu_press_acknowledged": submenuAcknowledged,
         "target_press_attempted": targetEvidence.attempted,
         "target_press_acknowledged": targetEvidence.acknowledged,
         "final_leaf_activated": false]
    }

    private func menuPathMutationOutcomeUnknown(_ error: Error,
                                                snapshot: String,
                                                openSubmenus: Bool,
                                                pressTarget: Bool,
                                                submenuAttempts: [String],
                                                submenuAcknowledged: [String],
                                                targetEvidence: MenuPathTargetPressEvidence) -> ToolFailure {
        if let existing = error as? ToolFailure,
           MenuPathMutationOutcomePolicy.isAlreadyWrappedUnknownOutcome(code: existing.kind.rawValue,
                                                                         details: existing.details) {
            return existing
        }
        var failure = ToolFailure("A menu AXPress was attempted, but the application outcome is unknown. Inspect the app before calling again; do not retry this press.", .outcomeUnknown)
        var details = menuPathTargetPressEvidenceDetails(snapshot: snapshot,
                                                        openSubmenus: openSubmenus,
                                                        pressTarget: pressTarget,
                                                        submenuAttempts: submenuAttempts,
                                                        submenuAcknowledged: submenuAcknowledged,
                                                        targetEvidence: targetEvidence)
        details["issue"] = "menu_press_outcome_unknown"
        details["cause"] = String(describing: error)
        failure.details = details
        return failure
    }

    private func menuPathTargetPressNotSent(_ error: Error,
                                            snapshot: String,
                                            openSubmenus: Bool,
                                            submenuAttempts: [String],
                                            submenuAcknowledged: [String],
                                            targetEvidence: MenuPathTargetPressEvidence,
                                            stage: String) -> ToolFailure {
        let original = error as? ToolFailure ?? menuPathAXReadFailure(error, stage: stage, snapshot: snapshot)
        var failure = ToolFailure(original.description, original.kind, delivered: false)
        failure.details = original.details
        failure.details.merge(menuPathTargetPressEvidenceDetails(snapshot: snapshot,
                                                                 openSubmenus: openSubmenus,
                                                                 pressTarget: true,
                                                                 submenuAttempts: submenuAttempts,
                                                                 submenuAcknowledged: submenuAcknowledged,
                                                                 targetEvidence: targetEvidence)) { _, new in new }
        failure.details["stage"] = stage
        return failure
    }

    private func menuPathProcessMatches(_ pid: pid_t, _ expected: timeval) -> Bool {
        guard let current = processStartTime(pid) else { return false }
        return current.tv_sec == expected.tv_sec && current.tv_usec == expected.tv_usec
    }

    private func menuPathSnapshotFailure(snapshot: String, issue: String) -> ToolFailure {
        var failure = ToolFailure("The app process or AX menu snapshot changed during resolution; no menu was opened or clicked. Retry with a fresh mac_menu_resolve call.", .staleRef)
        failure.details = ["issue": issue, "snapshot": snapshot]
        return failure
    }

    private func menuPathAXReadFailure(_ error: Error, stage: String, snapshot: String) -> ToolFailure {
        if let unavailable = error as? MenuPathAXMenuBarUnavailable {
            let fallbackReason = MenuPathAXMenuBarFallbackPolicy.reason(for: unavailable.absence, stage: stage)
            let kind: FailureKind = fallbackReason == nil ? .staleRef : .unsupported
            var failure = ToolFailure(
                fallbackReason == nil
                    ? "The app's AXMenuBar became unavailable during resolution; retry with a fresh menu path."
                    : "The app does not expose a supported AXMenuBar; no menu path was resolved.",
                kind,
                delivered: false)
            failure.details = ["issue": fallbackReason == nil ? "menu_bar_changed" : "menu_bar_unavailable",
                               "stage": stage, "snapshot": snapshot]
            if let fallback = MenuPathVisualFallbackPolicy.errorDetails(
                code: failure.kind.rawValue,
                reason: fallbackReason,
                submenuPressAttemptCount: 0,
                targetPressAttempted: false) {
                failure.details.merge(fallback) { _, new in new }
            }
            return failure
        }
        let kind: FailureKind
        let issue: String
        if let interruption = error as? MenuPathReadInterruption {
            switch interruption {
            case .cancelled: kind = .timeout; issue = "cancelled"
            case .timedOut: kind = .timeout; issue = "timeout"
            }
        } else if let readFailure = error as? MenuPathReadFailure {
            switch readFailure.kind {
            case .permissionDenied: kind = .permissionDenied; issue = "permission_denied"
            case .appNotAnswering: kind = .appUnresponsive; issue = "app_not_answering"
            case .staleElement: kind = .staleRef; issue = "process_or_element_changed"
            case .readError: kind = .internalError; issue = "read_error"
            }
        } else {
            kind = .internalError
            issue = "read_error"
        }
        var failure = ToolFailure("Could not safely read the app's AX menu bar (\(issue)); no menu was opened or clicked.", kind)
        failure.details = ["issue": issue, "stage": stage, "snapshot": snapshot]
        return failure
    }

    private func menuPathToolFailure(_ failure: MenuPathResolutionFailure<MenuPathAXIdentity>,
                                     snapshot: String,
                                     submenuPressAttemptCount: Int,
                                     targetPressAttempted: Bool) -> ToolFailure {
        let issue: String
        let kind: FailureKind
        let message: String
        switch failure.issue {
        case .emptyPath, .emptyComponent, .invalidLimits, .depthLimitExceeded:
            issue = "invalid_path"; kind = .invalidArgs
            message = "The requested menu path is invalid or exceeds the supported depth."
        case .invalidRootRole:
            issue = "invalid_menu_bar"; kind = .unsupported
            message = "The selected app did not expose an AXMenuBar root."
        case .childrenIncomplete:
            issue = "children_incomplete"; kind = .unsupported
            message = "The app did not expose a complete direct-child snapshot. A closed submenu may not be readable."
        case .childrenLimitExceeded, .totalNodeLimitExceeded:
            issue = "limit_exceeded"; kind = .unsupported
            message = "The menu structure exceeded the bounded read limits; no path was resolved."
        case .labelUnavailable:
            issue = "label_unavailable"; kind = .unsupported
            message = "A menu item label could not be read, so uniqueness could not be established."
        case .roleUnavailable:
            issue = "role_unavailable"; kind = .unsupported
            message = "A direct child role could not be read, so menu structure could not be established."
        case .noMatch:
            issue = "no_match"; kind = .unsupported
            message = "No exact direct-child menu item matched this path component."
        case .ambiguousMatch:
            issue = "ambiguous_match"; kind = .unsupported
            message = "More than one direct menu item has this exact label; no target was selected."
        case .ambiguousMenuContainer:
            issue = "ambiguous_menu_container"; kind = .unsupported
            message = "More than one AXMenu container was exposed at this level; no target was selected."
        case .mixedMenuStructure:
            issue = "mixed_menu_structure"; kind = .unsupported
            message = "The app exposed both an AXMenu container and direct AXMenuItem children; no target was selected."
        case .duplicateIdentity, .cycleDetected:
            issue = "tree_cycle_or_duplicate"; kind = .staleRef
            message = "The AX menu tree contained a repeated or cyclic element; no target was selected."
        case .readerFailed(let stage, let readKind):
            switch readKind {
            case .permissionDenied:
                issue = "permission_denied"; kind = .permissionDenied
                message = "Accessibility permission is unavailable; no menu path was resolved."
            case .appNotAnswering:
                issue = "app_not_answering"; kind = .appUnresponsive
                message = "The app did not answer an Accessibility read in time; no menu path was resolved."
            case .staleElement:
                issue = "process_or_element_changed"; kind = .staleRef
                message = "The app process or AX element changed during the read; retry with a fresh resolution."
            case .readError:
                issue = "read_error"; kind = .internalError
                message = "An Accessibility read failed; the path was not resolved."
            }
            var result = ToolFailure("\(message) No menu was opened or clicked.", kind)
            result.details = ["issue": issue, "stage": String(describing: stage),
                              "step_index": failure.stepIndex,
                              "component": failure.component ?? NSNull(),
                              "resolved_prefix": failure.resolvedPrefix.map(\.component),
                              "inspected_nodes": failure.inspectedNodeCount,
                              "snapshot": snapshot]
            return result
        case .cancelled:
            issue = "cancelled"; kind = .timeout
            message = "The menu path read was cancelled."
        case .timedOut:
            issue = "timeout"; kind = .timeout
            message = "The bounded menu path read timed out."
        }
        var result = ToolFailure("\(message) No menu was opened or clicked.", kind)
        result.details = ["issue": issue,
                          "step_index": failure.stepIndex,
                          "component": failure.component ?? NSNull(),
                          "resolved_prefix": failure.resolvedPrefix.map(\.component),
                          "inspected_nodes": failure.inspectedNodeCount,
                          "snapshot": snapshot]
        switch failure.issue {
        case .ambiguousMatch(let count): result.details["match_count"] = count
        case .ambiguousMenuContainer(let count): result.details["container_count"] = count
        case .mixedMenuStructure(let containers, let items):
            result.details["container_count"] = containers
            result.details["direct_item_count"] = items
        default: break
        }
        if let fallback = MenuPathVisualFallbackPolicy.errorDetails(
            code: result.kind.rawValue,
            reason: MenuPathVisualFallbackPolicy.reason(for: failure.issue),
            submenuPressAttemptCount: submenuPressAttemptCount,
            targetPressAttempted: targetPressAttempted) {
            result.details.merge(fallback) { _, new in new }
        }
        return result
    }

    private let dialogInspectDirectChildLimit = 64
    private let dialogInspectTimeLimit: TimeInterval = 4

    private func dialogInspectSameProcessStart(_ first: timeval, _ second: timeval) -> Bool {
        first.tv_sec == second.tv_sec && first.tv_usec == second.tv_usec
    }

    private func dialogInspectChildren(_ owner: AXUIElement, deadline: Date) -> [AXUIElement]? {
        func prepare(_ element: AXUIElement) -> Bool {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining)))
            return true
        }

        guard prepare(owner) else { return nil }
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(owner, kAXChildrenAttribute as CFString, &count) == .success,
              count >= 0, count <= dialogInspectDirectChildLimit else { return nil }
        guard count > 0 else { return [] }
        guard prepare(owner) else { return nil }
        var rawChildren: CFArray?
        guard AXUIElementCopyAttributeValues(owner, kAXChildrenAttribute as CFString, 0, count, &rawChildren) == .success,
              let rawChildren, CFGetTypeID(rawChildren) == CFArrayGetTypeID(),
              let children = rawChildren as? [AXUIElement], children.count == Int(count),
              deadline.timeIntervalSinceNow > 0 else { return nil }
        return children
    }

    private func dialogInspectFilenameElements(_ element: AXUIElement, attribute: CFString, limit: Int,
                                               deadline: Date)
        -> AXDialogFilenameRead<[AXUIElement]> {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return .unavailable }
        AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining)))
        var count: CFIndex = 0
        let countError = AXUIElementGetAttributeValueCount(element, attribute, &count)
        guard deadline.timeIntervalSinceNow > 0 else { return .unavailable }
        switch countError {
        case .success: break
        case .noValue: return .absent
        case .attributeUnsupported: return .unsupported
        default: return .unavailable
        }
        guard count >= 0 else { return .unavailable }
        guard count <= limit else { return .limitExceeded }
        guard count > 0 else { return .value([]) }

        let copyRemaining = deadline.timeIntervalSinceNow
        guard copyRemaining > 0 else { return .unavailable }
        AXUIElementSetMessagingTimeout(element, Float(min(0.25, copyRemaining)))
        var rawValues: CFArray?
        let copyError = AXUIElementCopyAttributeValues(element, attribute, 0, count, &rawValues)
        guard deadline.timeIntervalSinceNow > 0 else { return .unavailable }
        guard copyError == .success,
              let rawValues, CFGetTypeID(rawValues) == CFArrayGetTypeID(),
              let values = rawValues as? [AXUIElement], values.count == Int(count) else {
            return .unavailable
        }
        return .value(values)
    }

    private func dialogInspectFilename(_ element: AXUIElement, deadline: Date) -> AXDialogFilenameRead<String> {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return .unavailable }
        AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining)))
        var rawFilename: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXFilenameAttribute as CFString, &rawFilename)
        guard deadline.timeIntervalSinceNow > 0 else { return .unavailable }
        switch error {
        case .success:
            guard let filename = rawFilename as? String else { return .unavailable }
            return .value(filename)
        case .noValue, .attributeUnsupported:
            return .unsupported
        default:
            return .unavailable
        }
    }

    private func dialogInspectFilenameReader(expectedPID: pid_t, deadline: Date)
        -> AXDialogFilenameReader<AXUIElement> {
        AXDialogFilenameReader(
            children: { [self] element in
                dialogInspectFilenameElements(element, attribute: kAXChildrenAttribute as CFString,
                                              limit: AXDialogFilenameInspection.directChildLimit,
                                              deadline: deadline)
            },
            selectedChildren: { [self] element in
                dialogInspectFilenameElements(element, attribute: kAXSelectedChildrenAttribute as CFString,
                                              limit: AXDialogFilenameInspection.selectedFilenameLimit,
                                              deadline: deadline)
            },
            filename: { [self] element in dialogInspectFilename(element, deadline: deadline) },
            belongsToSurfaceProcess: { element in
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { return nil }
                AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining)))
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success, deadline.timeIntervalSinceNow > 0 else {
                    return nil
                }
                return pid == expectedPID
            },
            equals: { CFEqual($0, $1) }
        )
    }

    private func dialogInspectSubrole(_ element: AXUIElement, deadline: Date) -> (available: Bool, value: String?) {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return (false, nil) }
        AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining)))
        var rawSubrole: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &rawSubrole)
        guard deadline.timeIntervalSinceNow > 0 else { return (false, nil) }
        switch error {
        case .success:
            guard let subrole = rawSubrole as? String else { return (false, nil) }
            return (true, subrole)
        case .noValue:
            return (true, nil)
        default:
            return (false, nil)
        }
    }

    private func dialogInspectPanelIdentifier(_ element: AXUIElement, deadline: Date)
        -> (available: Bool, value: String?) {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return (false, nil) }
        AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining)))
        var rawIdentifier: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &rawIdentifier)
        guard deadline.timeIntervalSinceNow > 0 else { return (false, nil) }
        switch error {
        case .success:
            guard let identifier = rawIdentifier as? String else { return (false, nil) }
            return (true, identifier)
        case .noValue, .attributeUnsupported:
            return (true, nil)
        default:
            return (false, nil)
        }
    }

    private func dialogInspectCandidateIndex(_ children: [AXDialogInspectChildEvidence]) -> Int? {
        let sheetIndices = children.indices.filter { children[$0].role == "AXSheet" }
        guard !sheetIndices.contains(where: { index in
            let sheet = children[index]
            return sheet.processMatchesOwner == false
                && (sheet.parentMatchesOwner != true || sheet.processStartStable != true)
        }) else { return nil }
        let dialogIndices = children.indices.filter {
            children[$0].processMatchesOwner == true
                && children[$0].role == kAXWindowRole
                && children[$0].subrole == "AXDialog"
        }
        let candidates = sheetIndices + dialogIndices
        return candidates.count == 1 ? candidates.first : nil
    }

    private func dialogInspect(_ args: [String: Any]) throws -> [String: Any] {
        guard let includeFilenames = AXDialogFilenameInspection.exactBoolean(args["include_filenames"]) else {
            throw ToolFailure(Self.dialogInspectFilenameOptInError)
        }
        var result = try dialogInspectCore(args, includeFilenames: includeFilenames)
        if includeFilenames, result["selected_filenames_status"] as? String == "not_requested" {
            result["selected_filenames_status"] = "unavailable"
            result["selected_filenames"] = []
            result["save_target_filename_status"] = "unavailable"
            result["save_target_filename"] = NSNull()
        }
        return result
    }

    private func dialogInspectCore(_ args: [String: Any], includeFilenames: Bool) throws -> [String: Any] {
        guard let appName = args["app"] as? String,
              !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolFailure("app is required and must identify the running app that owns owner_window_ref.")
        }
        let appAccessPolicy = AppAccessPolicyStore.load()
        guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_dialog_inspect") else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        let policyTarget = try requireAXObservationTarget(args, route: policyRoute,
                                                          state: appAccessPolicy,
                                                          referenceKey: "owner_window_ref")
        let owner: AXRef
        do {
            owner = try resolveRef(args, key: "owner_window_ref", outcome: "no dialog summary was returned",
                                   exactTarget: policyTarget?.application,
                                   verifyOwnerPID: policyTarget != nil)
        } catch let failure as ToolFailure where failure.kind == .appAmbiguous {
            throw ToolFailure("app must identify exactly one running app that owns owner_window_ref; no dialog summary was returned.", .appAmbiguous)
        }
        guard owner.role == kAXWindowRole else {
            throw ToolFailure("owner_window_ref must identify a current AXWindow; no dialog summary was returned.")
        }
        let deadline = Date().addingTimeInterval(dialogInspectTimeLimit)
        var ownerPID: pid_t = 0
        guard refs.confirmCurrentRun(owner) else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard deadline.timeIntervalSinceNow > 0 else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        AXUIElementSetMessagingTimeout(owner.element, Float(min(0.25, deadline.timeIntervalSinceNow)))
        guard AXUIElementGetPid(owner.element, &ownerPID) == .success else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard ownerPID == owner.pid else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard let firstChildren = dialogInspectChildren(owner.element, deadline: deadline) else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }

        var evidence: [AXDialogInspectChildEvidence] = []
        var crossProcessSheetStarts: [(pid: pid_t, start: timeval)] = []
        evidence.reserveCapacity(firstChildren.count)
        for child in firstChildren {
            guard deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            AXUIElementSetMessagingTimeout(child, Float(min(0.25, max(0.001, deadline.timeIntervalSinceNow))))
            var childPID: pid_t = 0
            guard AXUIElementGetPid(child, &childPID) == .success else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            guard deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            AXUIElementSetMessagingTimeout(child, Float(min(0.25, max(0.001, deadline.timeIntervalSinceNow))))
            var rawRole: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &rawRole) == .success,
                  let role = rawRole as? String, deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            let processMatchesOwner = childPID == owner.pid
            guard processMatchesOwner || role == "AXSheet" else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
            }
            var subrole: String?
            if processMatchesOwner, role == kAXWindowRole {
                let result = dialogInspectSubrole(child, deadline: deadline)
                guard result.available else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                subrole = result.value
            }
            var parentMatchesOwner: Bool?
            var processStartStable: Bool?
            if role == "AXSheet", !processMatchesOwner {
                guard deadline.timeIntervalSinceNow > 0,
                      let startBeforeParentRead = processStartTime(childPID),
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                AXUIElementSetMessagingTimeout(child, Float(min(0.25, deadline.timeIntervalSinceNow)))
                var rawParent: CFTypeRef?
                guard AXUIElementCopyAttributeValue(child, kAXParentAttribute as CFString, &rawParent) == .success,
                      let rawParent, CFGetTypeID(rawParent) == AXUIElementGetTypeID() else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                let parent = rawParent as! AXUIElement
                parentMatchesOwner = CFEqual(parent, owner.element)
                guard deadline.timeIntervalSinceNow > 0,
                      let startAfterParentRead = processStartTime(childPID),
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                processStartStable = dialogInspectSameProcessStart(startBeforeParentRead, startAfterParentRead)
                crossProcessSheetStarts.append((childPID, startAfterParentRead))
            }
            evidence.append(AXDialogInspectChildEvidence(processMatchesOwner: processMatchesOwner, role: role,
                                                         subrole: subrole,
                                                         parentMatchesOwner: parentMatchesOwner,
                                                         processStartStable: processStartStable,
                                                         processID: Int32(childPID)))
        }

        let candidateIndex = dialogInspectCandidateIndex(evidence)
        if let candidateIndex {
            let identifier = dialogInspectPanelIdentifier(firstChildren[candidateIndex], deadline: deadline)
            guard identifier.available else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            evidence[candidateIndex].panelIdentifierBefore = identifier.value
        }

        var childRolesStable = true
        for index in evidence.indices where evidence[index].processMatchesOwner == true
            && evidence[index].role == kAXWindowRole {
            let child = firstChildren[index]
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            AXUIElementSetMessagingTimeout(child, Float(min(0.25, remaining)))
            var rawRole: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &rawRole) == .success,
                  let role = rawRole as? String, deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            guard role == kAXWindowRole else {
                childRolesStable = false
                continue
            }
            let subrole = dialogInspectSubrole(child, deadline: deadline)
            guard subrole.available else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            if subrole.value != evidence[index].subrole { childRolesStable = false }
        }
        if let candidateIndex {
            let identifier = dialogInspectPanelIdentifier(firstChildren[candidateIndex], deadline: deadline)
            guard identifier.available else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            evidence[candidateIndex].panelIdentifierAfter = identifier.value
            evidence[candidateIndex].panelIdentifierReadAvailable =
                evidence[candidateIndex].panelIdentifierBefore == identifier.value

            let candidate = firstChildren[candidateIndex]
            guard deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            AXUIElementSetMessagingTimeout(candidate, Float(min(0.25, deadline.timeIntervalSinceNow)))
            var confirmedCandidatePID: pid_t = 0
            guard AXUIElementGetPid(candidate, &confirmedCandidatePID) == .success,
                  deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            AXUIElementSetMessagingTimeout(candidate, Float(min(0.25, deadline.timeIntervalSinceNow)))
            var confirmedCandidateRole: CFTypeRef?
            guard AXUIElementCopyAttributeValue(candidate, kAXRoleAttribute as CFString, &confirmedCandidateRole) == .success,
                  let role = confirmedCandidateRole as? String,
                  deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            if Int32(confirmedCandidatePID) != evidence[candidateIndex].processID
                || role != evidence[candidateIndex].role {
                evidence[candidateIndex].surfaceIdentityStable = false
            }
            if evidence[candidateIndex].role == "AXSheet",
               evidence[candidateIndex].processMatchesOwner == false,
               evidence[candidateIndex].surfaceIdentityStable {
                guard let candidateProcessID = evidence[candidateIndex].processID else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                let candidatePID = pid_t(candidateProcessID)
                guard let originalStart = crossProcessSheetStarts.first(where: { $0.pid == candidatePID })?.start,
                      deadline.timeIntervalSinceNow > 0,
                      let startBeforeParentRead = processStartTime(candidatePID),
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard dialogInspectSameProcessStart(originalStart, startBeforeParentRead) else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                }
                AXUIElementSetMessagingTimeout(candidate, Float(min(0.25, deadline.timeIntervalSinceNow)))
                var confirmedParent: CFTypeRef?
                guard AXUIElementCopyAttributeValue(candidate, kAXParentAttribute as CFString, &confirmedParent) == .success,
                      let confirmedParent, CFGetTypeID(confirmedParent) == AXUIElementGetTypeID(),
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                let parentMatchesOwnerAfterIdentifier = CFEqual(confirmedParent as! AXUIElement, owner.element)
                guard let startAfterParentRead = processStartTime(candidatePID),
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                evidence[candidateIndex].parentMatchesOwnerAfterIdentifier = parentMatchesOwnerAfterIdentifier
                evidence[candidateIndex].processStartStableAfterIdentifier =
                    dialogInspectSameProcessStart(startBeforeParentRead, startAfterParentRead)
                    && dialogInspectSameProcessStart(originalStart, startAfterParentRead)
            }
        }

        var filenameInspection = includeFilenames
            ? AXDialogFilenameInspectionResult.unavailable
            : AXDialogFilenameInspectionResult.notRequested
        var saveTargetFilenameStatus = includeFilenames ? "unavailable" : "not_requested"
        let candidateSummary = AXDialogInspectSummary.summarize(ownerVerified: true, children: evidence, stable: true)
        if includeFilenames, candidateSummary.status == "found", let candidateIndex {
            switch candidateSummary.panelKind {
            case "open_panel":
                let candidate = firstChildren[candidateIndex]
                guard let candidateProcessID = evidence[candidateIndex].processID else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard refs.confirmCurrentRun(owner) else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard let preFilenameChildren = dialogInspectChildren(owner.element, deadline: deadline) else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard preFilenameChildren.count == firstChildren.count,
                      zip(preFilenameChildren, firstChildren).allSatisfy({ CFEqual($0, $1) }) else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                }
                let ownerRemaining = deadline.timeIntervalSinceNow
                guard ownerRemaining > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                AXUIElementSetMessagingTimeout(owner.element, Float(min(0.25, ownerRemaining)))
                var preFilenameOwnerRole: CFTypeRef?
                guard AXUIElementCopyAttributeValue(owner.element, kAXRoleAttribute as CFString,
                                                    &preFilenameOwnerRole) == .success,
                      let preFilenameOwnerRole = preFilenameOwnerRole as? String,
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                var preFilenameOwnerPID: pid_t = 0
                guard AXUIElementGetPid(owner.element, &preFilenameOwnerPID) == .success,
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard preFilenameOwnerRole == kAXWindowRole, preFilenameOwnerPID == owner.pid,
                      refs.confirmCurrentRun(owner) else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                }
                filenameInspection = AXDialogFilenameInspection.inspectStable(
                    requested: true, ownerVerified: candidateSummary.ownerMatch == true,
                    surfaceStable: evidence[candidateIndex].surfaceIdentityStable
                        && evidence[candidateIndex].panelIdentifierReadAvailable,
                    panelKind: candidateSummary.panelKind, surface: candidate,
                    reader: dialogInspectFilenameReader(expectedPID: pid_t(candidateProcessID), deadline: deadline))
                saveTargetFilenameStatus = "not_applicable"

                // Recheck the exact surface classification and identity after reading selected rows.
                let repeatedIdentifier = dialogInspectPanelIdentifier(candidate, deadline: deadline)
                guard repeatedIdentifier.available else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard repeatedIdentifier.value == evidence[candidateIndex].panelIdentifierAfter else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                AXUIElementSetMessagingTimeout(candidate, Float(min(0.25, remaining)))
                var repeatedPID: pid_t = 0
                guard AXUIElementGetPid(candidate, &repeatedPID) == .success,
                      deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                AXUIElementSetMessagingTimeout(candidate, Float(min(0.25, deadline.timeIntervalSinceNow)))
                var repeatedRole: CFTypeRef?
                guard AXUIElementCopyAttributeValue(candidate, kAXRoleAttribute as CFString, &repeatedRole) == .success,
                      let repeatedRole = repeatedRole as? String, deadline.timeIntervalSinceNow > 0 else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                }
                guard repeatedPID == pid_t(candidateProcessID), repeatedRole == evidence[candidateIndex].role else {
                    return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                }
                if evidence[candidateIndex].role == "AXSheet",
                   evidence[candidateIndex].processMatchesOwner == false {
                    guard let originalStart = crossProcessSheetStarts.first(where: { $0.pid == repeatedPID })?.start,
                          deadline.timeIntervalSinceNow > 0,
                          let startBeforeParentRead = processStartTime(repeatedPID),
                          deadline.timeIntervalSinceNow > 0 else {
                        return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                    }
                    guard dialogInspectSameProcessStart(originalStart, startBeforeParentRead) else {
                        return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                    }
                    AXUIElementSetMessagingTimeout(candidate, Float(min(0.25, deadline.timeIntervalSinceNow)))
                    var repeatedParent: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(candidate, kAXParentAttribute as CFString, &repeatedParent) == .success,
                          let repeatedParent, CFGetTypeID(repeatedParent) == AXUIElementGetTypeID(),
                          deadline.timeIntervalSinceNow > 0 else {
                        return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                    }
                    guard CFEqual(repeatedParent as! AXUIElement, owner.element) else {
                        return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                    }
                    guard let startAfterParentRead = processStartTime(repeatedPID),
                          deadline.timeIntervalSinceNow > 0 else {
                        return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
                    }
                    guard dialogInspectSameProcessStart(originalStart, startAfterParentRead) else {
                        return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
                    }
                }
            case "save_panel":
                // AXValue on a generic text field is not a sound filename source without a verified public identifier.
                filenameInspection = AXDialogFilenameInspectionResult(status: "not_applicable", filenames: [])
                saveTargetFilenameStatus = "unsupported"
            default:
                filenameInspection = .unavailable
                saveTargetFilenameStatus = "unavailable"
            }
        }
        guard let finalChildren = dialogInspectChildren(owner.element, deadline: deadline) else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard refs.confirmCurrentRun(owner) else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
        }
        for process in crossProcessSheetStarts {
            guard deadline.timeIntervalSinceNow > 0,
                  let currentStart = processStartTime(process.pid),
                  deadline.timeIntervalSinceNow > 0 else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
            }
            guard dialogInspectSameProcessStart(process.start, currentStart) else {
                return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
            }
        }
        guard deadline.timeIntervalSinceNow > 0 else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        AXUIElementSetMessagingTimeout(owner.element, Float(min(0.25, deadline.timeIntervalSinceNow)))
        var confirmedOwnerRole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner.element, kAXRoleAttribute as CFString, &confirmedOwnerRole) == .success,
              deadline.timeIntervalSinceNow > 0 else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard confirmedOwnerRole as? String == kAXWindowRole else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
        }
        var confirmedOwnerPID: pid_t = 0
        guard AXUIElementGetPid(owner.element, &confirmedOwnerPID) == .success,
              deadline.timeIntervalSinceNow > 0 else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard confirmedOwnerPID == owner.pid else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard refs.confirmCurrentRun(owner) else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil))
        }
        guard deadline.timeIntervalSinceNow > 0 else {
            return Self.dialogInspectResult(AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil))
        }
        let stable = firstChildren.count == finalChildren.count
            && zip(firstChildren, finalChildren).allSatisfy { CFEqual($0, $1) }
            && childRolesStable
        let summary = AXDialogInspectSummary.summarize(ownerVerified: true, children: evidence, stable: stable)
        if includeFilenames, !stable {
            filenameInspection = .unavailable
            saveTargetFilenameStatus = "unavailable"
        }
        return Self.dialogInspectResult(summary, filenameInspection: filenameInspection,
                                        saveTargetFilenameStatus: saveTargetFilenameStatus)
    }

    private static func dialogInspectResult(_ summary: AXDialogInspectSummary,
                                            filenameInspection: AXDialogFilenameInspectionResult = .notRequested,
                                            saveTargetFilenameStatus: String = "not_requested") -> [String: Any] {
        var result: [String: Any] = ["status": summary.status, "surface_kind": summary.surfaceKind,
                                     "panel_kind": summary.panelKind,
                                     "owner_match": summary.ownerMatch.map { $0 as Any } ?? NSNull(),
                                     "selected_filenames_status": filenameInspection.status,
                                     "selected_filenames": filenameInspection.filenames,
                                     "save_target_filename_status": saveTargetFilenameStatus,
                                     "save_target_filename": NSNull()]
        if let fallback = summary.fallback, let guidance = summary.guidance {
            result["fallback"] = fallback
            result["guidance"] = guidance
        }
        return result
    }

    private func uiTree(_ args: [String: Any], appOverride: NSRunningApplication? = nil,
                        webAccessibility: WebAccessibilityRequest? = nil,
                        policyEntryState: AppAccessPolicyStoreState? = nil,
                        policyEntryTarget: ManagedAXPolicyTarget? = nil) throws -> [String: Any] {
        guard args["enable_web_accessibility"] == nil else {
            throw ToolFailure("mac_ui_tree does not take enable_web_accessibility; use mac_prepare_web_accessibility with a named app.")
        }
        let depth = try args["max_depth"].map { _ in try number(args, "max_depth") } ?? Double(treeDefaultDepth)
        guard depth.rounded() == depth, depth >= 0, depth <= Double(treeDepthLimit) else { throw ToolFailure("max_depth must be 0 to \(treeDepthLimit).") }
        let childrenOffset: Int?
        if let rawOffset = args["children_offset"] {
            guard args["root"] != nil else { throw ToolFailure("children_offset requires root.") }
            guard let offsetNumber = rawOffset as? NSNumber, CFGetTypeID(offsetNumber) != CFBooleanGetTypeID() else {
                throw ToolFailure("children_offset must be an integer from 0 to 1000000.")
            }
            let value = try number(args, "children_offset")
            guard value.rounded() == value, value >= 0, value <= 1_000_000 else {
                throw ToolFailure("children_offset must be an integer from 0 to 1000000.")
            }
            guard args["max_depth"] == nil || depth == 1 else {
                throw ToolFailure("A paginated read is shallow and requires max_depth 1; follow a child ref as root to read deeper.")
            }
            childrenOffset = Int(value)
        } else {
            childrenOffset = nil
        }
        let appAccessPolicy = AppAccessPolicyStore.load()
        guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_ui_tree", hasRef: args["root"] != nil) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        if let policyEntryState {
            let entryTarget: AppAccessPolicyAXTargetResolution = policyEntryTarget.map {
                .identified($0.identity)
            } ?? .unavailable
            guard AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: policyEntryState, currentState: appAccessPolicy,
                route: policyRoute, target: entryTarget) else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
        }
        let policyTarget = try requireAXObservationTarget(
            args, route: policyRoute, state: appAccessPolicy,
            referenceKey: args["root"] == nil ? nil : "root", targetOverride: appOverride)
        if let policyEntryTarget {
            guard let policyTarget,
                  AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                    policyEntryTarget.identity, policyTarget.identity),
                  policyEntryTarget.bundleIdentifier == policyTarget.bundleIdentifier else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
        }
        var budget = TreeBudget(remaining: treeElementLimit, deadline: Date().addingTimeInterval(treeTimeLimit))
        guard args["root"] != nil else {
            let app: NSRunningApplication
            if let policyTarget {
                app = policyTarget.application
                try requireAccessibility()
            } else if let appOverride {
                app = appOverride
            } else {
                app = try appToRead(args)
            }
            let pid = app.processIdentifier
            if let webAccessibility, let stoppedBy = webAccessibility.stoppedBy {
                budget.observed = 1
                budget.unanswered = webAccessibility.unanswered
                budget.readErrors = webAccessibility.readErrors
                budget.stopped = stoppedBy == "read_error" ? nil : stoppedBy
                var result: [String: Any] = ["app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "",
                                             "snapshot": NSNull(), "focused": NSNull(),
                                             "tree": ["role": "AXApplication", "unanswered": webAccessibility.unanswered > 0],
                                             "message": stoppedBy == "app_not_answering"
                                                ? "The opted-in Accessibility setup timed out. No tree snapshot or further Accessibility reads were requested."
                                                : stoppedBy == "time_limit"
                                                    ? "The opted-in Accessibility setup reached its time limit. No tree snapshot was read."
                                                    : "The opted-in Accessibility setup could not safely continue. No tree snapshot or further Accessibility reads were requested.",
                                             "web_accessibility": webAccessibility.report]
                result.merge(treeStatus(budget)) { $1 }
                if stoppedBy == "app_not_answering" { result["visual_recovery"] = visualRecoverySteps(app.localizedName ?? "Unknown") }
                return result
            }
            let owner = refs.owner(pid)
            try requireCurrentManagedAXPolicyTarget(policyTarget, owner: owner,
                                                    requireOwner: policyTarget != nil)
            let appElement = AXUIElementCreateApplication(pid)
            // Elements obtained through the app element use its timeout, so a hung app cannot stall the tree.
            AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
            let discovery = discoverWindows(appElement)
            if discovery.stoppedBy == "app_not_answering" {
                budget.observed = 1
                budget.unanswered = 1
                budget.stopped = "app_not_answering"
                var result: [String: Any] = ["app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "",
                                             "snapshot": owner?.snapshot ?? NSNull(), "focused": NSNull(),
                                             "tree": ["role": "AXApplication", "unanswered": true],
                                             "message": "Window discovery stopped because the app did not answer. No further Accessibility reads were sent; inspect a fresh background screenshot before deciding what to do next."]
                if let webAccessibility { result["web_accessibility"] = webAccessibility.report }
                result.merge(treeStatus(budget)) { $1 }
                result["visual_recovery"] = visualRecoverySteps(app.localizedName ?? "Unknown")
                return result
            }
            let root = discovery.windows.first ?? appElement
            let tree = describeElement(root, depth: Int(depth), budget: &budget, owner: owner)
            // The focused element has its own small allowance, but not past the time limit.
            var focusBudget = TreeBudget(remaining: 20, deadline: budget.deadline)
            let focusedRead = budget.stopped == "time_limit" || budget.unanswered > 0
                ? (nil, AXWindowReadStatus.appNotAnswering)
                : readWindowElement(appElement, kAXFocusedUIElementAttribute as String)
            let focused = focusedRead.0.map { describeElement($0, depth: 1, budget: &focusBudget, owner: owner) }
            if focusedRead.1 == .appNotAnswering { focusBudget.unanswered += 1 }
            if focusedRead.1 == .readError { focusBudget.readErrors += 1 }
            budget.unanswered += focusBudget.unanswered
            budget.readErrors += focusBudget.readErrors
            if budget.stopped == nil, let stopped = focusBudget.stopped, stopped != "element_limit" { budget.stopped = stopped }
            if budget.stopped == nil, let stopped = discovery.stoppedBy { budget.stopped = stopped }
            var result: [String: Any] = ["app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "",
                                         "snapshot": owner?.snapshot ?? NSNull(), "focused": focused ?? NSNull(), "tree": tree]
            if let webAccessibility { result["web_accessibility"] = webAccessibility.report }
            if discovery.windows.isEmpty {
                result["message"] = discovery.stoppedBy == nil
                    ? "The app reports no Accessibility windows. It may be windowless; use mac_list_apps to confirm it is running, or try mac_computer_use action=screenshot with its app and a window_id to inspect native pixels without AX tree or hit-test calls. Screen Recording is required; input still needs Accessibility and event-post permission."
                    : "Window discovery could not be completed (stopped_by: \(discovery.stoppedBy!)); do not treat the missing window as proof that the app is windowless. Check mac_window list and retry."
            }
            var output = result.merging(treeStatus(budget)) { $1 }
            if let stoppedBy = output["stopped_by"] as? String,
               ["app_not_answering", "read_error"].contains(stoppedBy) {
                output["visual_recovery"] = visualRecoverySteps(app.localizedName ?? "Unknown")
            }
            return output
        }
        // Reading below a ref keeps the app's refs, so the agent can map a large window first and then open
        // one part of it.
        let ref = try resolveRef(args, key: "root", outcome: "nothing was read",
                                 exactTarget: policyTarget?.application,
                                 verifyOwnerPID: policyTarget != nil)
        let app = NSRunningApplication(processIdentifier: ref.pid)
        let owner = refs.owner(ref.pid)
        try requireCurrentManagedAXPolicyTarget(policyTarget, owner: owner)
        let tree = describeElement(ref.element, depth: childrenOffset == nil ? Int(depth) : 1, budget: &budget,
                                  owner: owner, childPageOffset: childrenOffset)
        var result: [String: Any] = ["app": app?.localizedName ?? "Unknown", "bundle_id": app?.bundleIdentifier ?? "",
                                     "snapshot": owner?.snapshot ?? NSNull(), "root": args["root"] ?? NSNull(), "tree": tree]
        if let childrenOffset {
            result["children_offset"] = childrenOffset
            result["next_offset"] = tree["next_offset"] ?? NSNull()
        }
        var output = result.merging(treeStatus(budget)) { $1 }
        if let stoppedBy = output["stopped_by"] as? String,
           ["app_not_answering", "read_error"].contains(stoppedBy) {
            output["visual_recovery"] = visualRecoverySteps(app?.localizedName ?? "Unknown")
        }
        return output
    }

    // complete is false when the read stopped early or the app did not answer for some elements; elements
    // left out only because of max_depth do not count.
    private func treeStatus(_ budget: TreeBudget) -> [String: Any] {
        let stoppedBy = budget.stopped ?? (budget.readErrors > 0 ? "read_error" : nil)
        return ["complete": stoppedBy == nil && budget.unanswered == 0, "truncated": stoppedBy != nil,
                "stopped_by": stoppedBy ?? NSNull(), "elements_read": budget.observed, "unanswered": budget.unanswered]
    }

    // The app named by app, otherwise the frontmost app. A stale NSWorkspace answer is acceptable here
    // because reading sends no input.
    private func appToRead(_ args: [String: Any]) throws -> NSRunningApplication {
        let target = try targetApp(args)
        try requireAccessibility()
        guard let app = target ?? focusedApp() ?? frontmostFromWorkspace() else {
            throw ToolFailure("No frontmost app found.", .internalError)
        }
        return app
    }

    private func describeElement(_ element: AXUIElement, depth: Int, budget: inout TreeBudget, owner: AXOwner?,
                                 alwaysRef: Bool = false, childPageOffset: Int? = nil) -> [String: Any] {
        budget.remaining -= 1
        budget.observed += 1
        // Elements do not reliably take the timeout of the app element they came from.
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        // An app that does not answer in time is likely busy, so nothing more is asked about this element.
        var answered = true
        func read(_ name: String) -> CFTypeRef? {
            guard answered else { return nil }
            var value: CFTypeRef?
            let call = timedOut { AXUIElementCopyAttributeValue(element, name as CFString, &value) }
            if call.timedOut { answered = false }
            else if call.error != .success && call.error != .noValue && call.error != .attributeUnsupported { budget.readErrors += 1 }
            return call.error == .success ? value : nil
        }
        let role = shortString(read(kAXRoleAttribute)) ?? "unknown"
        var result: [String: Any] = ["role": role]
        if let title = shortString(read(kAXTitleAttribute)) { result["title"] = title }
        if let description = shortString(read(kAXDescriptionAttribute)) { result["description"] = description }
        // A password field reports AXSecureTextField as its role or subrole. The value is read only when both
        // were read, or the element plainly has no subrole, so a failed read cannot let a password through.
        var subroleValue: CFTypeRef?
        let subrole = answered ? timedOut { AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue) } : (.cannotComplete, false)
        if subrole.timedOut { answered = false }
        else if subrole.error != .success && subrole.error != .noValue && subrole.error != .attributeUnsupported { budget.readErrors += 1 }
        let subroleKnown = subrole.error == .success || subrole.error == .noValue || subrole.error == .attributeUnsupported
        if answered, role != "unknown", subroleKnown, role != "AXSecureTextField",
           shortString(subrole.error == .success ? subroleValue : nil) != "AXSecureTextField",
           let value = shortString(read(kAXValueAttribute)) {
            result["value"] = value
        }
        guard answered else {
            budget.unanswered += 1
            result["unanswered"] = true
            return result
        }
        // Children not listed here, because of max_depth or because the read stopped early, can be read with
        // this element's ref as root.
        var hidden: CFIndex = 0
        var count: CFIndex = 0
        let counted = timedOut { AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) }
        switch counted.error {
        case .success where count > 0:
            hidden = max(0, count - CFIndex(childPageOffset ?? 0))
            // The budget is only spent on an element that has children, so a whole tree that ends exactly at
            // the limit is still complete.
            guard depth > 0, budget.allows() else { break }
            let children: [AXUIElement]
            let pageSize: Int?
            let copied: (error: AXError, timedOut: Bool)?
            if let childPageOffset {
                let limit = min(treeDirectChildPageLimit, max(0, budget.remaining))
                let page = AXWindowDiscovery.pageRange(totalCount: Int(count), offset: childPageOffset, limit: limit)
                pageSize = page.count
                if page.count == 0 {
                    children = []
                    copied = nil
                } else {
                    var values: CFArray?
                    let read = timedOut {
                        AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString,
                                                        CFIndex(page.offset), CFIndex(page.count), &values)
                    }
                    copied = read
                    children = read.error == .success ? (values as? [AXUIElement] ?? []) : []
                }
            } else {
                pageSize = nil
                var values: CFTypeRef?
                let read = timedOut { AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &values) }
                copied = read
                children = read.error == .success ? (values as? [AXUIElement] ?? []) : []
            }
            if let copied, copied.error != .success {
                if copied.timedOut {
                    budget.unanswered += 1
                    result["unanswered"] = true
                } else {
                    budget.readErrors += 1
                }
                break
            }
            if let pageSize, children.count < pageSize,
               AXWindowDiscovery.pageRange(totalCount: Int(count), offset: childPageOffset ?? 0,
                                           limit: children.count).remaining > 0 { budget.readErrors += 1 }
            var entries: [[String: Any]] = []
            for child in children {
                guard budget.allows() else { break }
                entries.append(describeElement(child, depth: childPageOffset == nil ? depth - 1 : 0,
                                               budget: &budget, owner: owner, alwaysRef: childPageOffset != nil))
            }
            result["children"] = entries
            if let childPageOffset {
                let page = AXWindowDiscovery.pageRange(totalCount: Int(count), offset: childPageOffset, limit: entries.count)
                hidden = CFIndex(page.remaining)
                result["children_offset"] = childPageOffset
                result["next_offset"] = page.nextOffset ?? NSNull()
            } else {
                hidden = CFIndex(max(0, children.count - entries.count))
            }
        case .cannotComplete where counted.timedOut:
            budget.unanswered += 1
            result["unanswered"] = true
        case .success, .noValue, .attributeUnsupported: break
        case .cannotComplete: budget.readErrors += 1
        default: budget.readErrors += 1
        }
        if hidden > 0 { result["more_children"] = hidden }
        // The ref is given after the children are read, since only then is it known whether some were left out.
        // Once the app has stopped answering, its actions are not asked for, but an element with children left
        // out still gets a ref, so they can be read later.
        if let owner, role != "unknown", budget.unanswered > 0 {
            if alwaysRef || hidden > 0 { result["ref"] = refs.ref(for: element, role: role, owner: owner) }
        } else if let owner, role != "unknown" {
            let actions = availableActions(element, role: role)
            if alwaysRef || actions.contains(where: { !axWeakActions.contains($0) }) || hidden > 0 {
                result["ref"] = refs.ref(for: element, role: role, owner: owner)
                result["actions"] = actions
            }
        }
        return result
    }

    // Looks up the ref in args[key] and checks that it still names the same kind of element in the same
    // running app. outcome says what did not happen when it does not, such as "no action was sent".
    private func resolveRef(_ args: [String: Any], key: String, outcome: String,
                            exactTarget: NSRunningApplication? = nil,
                            verifyOwnerPID: Bool = false) throws -> AXRef {
        guard let refName = args[key] as? String, !refName.isEmpty else {
            throw ToolFailure("\(key) must be a ref from mac_ui_tree.")
        }
        let ref: AXRef
        switch refs.lookup(refName) {
        case .found(let found): ref = found
        case .notARef:
            throw ToolFailure("\(refName.count > 40 ? refName.prefix(40) + "…" : refName) is not a ref; \(outcome). Refs look like k3f9q2.12; use one from mac_ui_tree, mac_find, mac_wait, or mac_window list.")
        case .retired(let snapshot, let reason):
            throw ToolFailure("Expired ref \(refName): snapshot \(snapshot) \(reason); \(outcome). Use a ref from the newest mac_ui_tree, or call it again.", .staleRef)
        case .missing(let snapshot, let element, let existed):
            let detail = existed ? "that element no longer exists" : "it has no element \(element)"
            throw ToolFailure("Unknown or expired ref \(refName): snapshot \(snapshot) is current, but \(detail); \(outcome). Call mac_ui_tree again.", .staleRef)
        case .unknownSnapshot(let snapshot):
            throw ToolFailure("Unknown or expired ref \(refName): snapshot \(snapshot) is unknown to this mac-control session, as when it is from before mac-control restarted or was replaced long ago; \(outcome). Call mac_ui_tree again and use a ref from it.", .staleRef)
        }
        let target: NSRunningApplication?
        if let exactTarget {
            target = exactTarget
        } else {
            target = try targetApp(args)
        }
        try requireAccessibility()
        let name = NSRunningApplication(processIdentifier: ref.pid)?.localizedName ?? "The app"
        if let target, target.processIdentifier != ref.pid {
            throw ToolFailure("Ref \(refName) belongs to \(name), not \(target.localizedName ?? "that app"); \(outcome).")
        }
        guard refs.confirmCurrentRun(ref) else {
            throw ToolFailure("\(name) has quit or relaunched since mac_ui_tree; \(outcome). Call mac_ui_tree again.", .staleRef)
        }
        if verifyOwnerPID {
            var elementPID: pid_t = 0
            guard AXUIElementGetPid(ref.element, &elementPID) == .success, elementPID == ref.pid else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
        }
        AXUIElementSetMessagingTimeout(ref.element, axMessagingTimeout)
        // Read the role again, so an element that went away, or that the app reused for another kind of
        // control, is refused.
        var roleValue: CFTypeRef?
        switch AXUIElementCopyAttributeValue(ref.element, kAXRoleAttribute as CFString, &roleValue) {
        case .success where roleValue as? String == ref.role: return ref
        case .apiDisabled: throw ToolFailure("Accessibility permission is missing. \(PermissionHint.accessibility)", .permissionDenied)
        case .cannotComplete: throw ToolFailure("\(name) did not answer; \(outcome). Try again.", .appUnresponsive)
        default:
            refs.forget(refName)
            throw ToolFailure("The element of ref \(refName) no longer exists or has changed; \(outcome). Call mac_ui_tree again.", .staleRef)
        }
    }

    private struct SearchQuery {
        let role: String?
        let text: String?
        let exact: Bool
    }

    private func searchQuery(_ args: [String: Any]) throws -> SearchQuery {
        func optionalText(_ key: String) throws -> String? {
            guard let raw = args[key] else { return nil }
            guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 200 else {
                throw ToolFailure("\(key) must be text of 1 to 200 characters.")
            }
            return text
        }
        let role = try optionalText("role")
        let text = try optionalText("text")
        guard role != nil || text != nil else { throw ToolFailure("Give role, text, or both.") }
        guard args["exact"] == nil || args["exact"] is Bool else { throw ToolFailure("exact must be true or false.") }
        return SearchQuery(role: role, text: text, exact: args["exact"] as? Bool ?? false)
    }

    private func matches(_ element: AXUIElement, role: String, _ query: SearchQuery) -> (matched: Bool, readable: Bool, answered: Bool) {
        // AXButton and button name the same role.
        if let wanted = query.role, role.caseInsensitiveCompare(wanted) != .orderedSame,
           role.caseInsensitiveCompare("AX" + wanted) != .orderedSame {
            return (false, true, true)
        }
        guard let text = query.text else { return (true, true, true) }
        var fields = [kAXTitleAttribute, kAXDescriptionAttribute]
        if !isSecure(element, role: role) { fields.append(kAXValueAttribute) }
        var readable = true
        for name in fields {
            let fieldRead = searchAttribute(element, name as String)
            readable = readable && fieldRead.readable
            guard fieldRead.answered else { return (false, false, false) }
            let raw = fieldRead.value
            guard let field = raw as? String ?? (raw as? NSNumber)?.stringValue else { continue }
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            let match = query.exact ? field.compare(text, options: options) == .orderedSame : field.range(of: text, options: options) != nil
            if match { return (true, readable, true) }
        }
        return (false, readable, true)
    }

    private struct SearchRootReading {
        let elements: [AXUIElement]
        let stoppedBy: String?
    }

    // The roots to search: the ref's element, the app's menu bar, or verified windows plus role-confirmed
    // nonwindow AXWindows roots. A windowless app also gets its app root. Errors keep the result incomplete.
    private func searchRoots(_ pid: pid_t, root: AXRef?, menuBar: Bool) -> SearchRootReading {
        if let root { return SearchRootReading(elements: [root.element], stoppedBy: nil) }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        if menuBar {
            var bar: CFTypeRef?
            let call = timedOut { AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &bar) }
            switch call.error {
            case .success:
                guard let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else {
                    return SearchRootReading(elements: [], stoppedBy: "read_error")
                }
                return SearchRootReading(elements: [bar as! AXUIElement], stoppedBy: nil)
            case .noValue, .attributeUnsupported:
                return SearchRootReading(elements: [], stoppedBy: nil)
            case .cannotComplete:
                return SearchRootReading(elements: [], stoppedBy: call.timedOut ? "app_not_answering" : "read_error")
            default:
                return SearchRootReading(elements: [], stoppedBy: "read_error")
            }
        }
        let discovery = discoverWindows(appElement)
        if discovery.windows.isEmpty, discovery.stoppedBy != "app_not_answering" {
            // Keep a windowless app readable like mac_ui_tree does, while retaining any role-confirmed AXWindows
            // roots such as Finder's desktop surface. Discovery errors stay attached, so wait-absent stays partial.
            return SearchRootReading(elements: discovery.searchRoots + [appElement], stoppedBy: discovery.stoppedBy)
        }
        return SearchRootReading(elements: discovery.searchRoots, stoppedBy: discovery.stoppedBy)
    }

    // Reads an attribute the search depends on. nil with readable true means the element simply has none;
    // readable false means it could not be read, and answered false that the app did not answer in time.
    private func searchAttribute(_ element: AXUIElement, _ name: String) -> (value: CFTypeRef?, readable: Bool, answered: Bool) {
        var value: CFTypeRef?
        let call = timedOut { AXUIElementCopyAttributeValue(element, name as CFString, &value) }
        switch call.error {
        case .success: return (value, true, true)
        case .noValue, .attributeUnsupported: return (nil, true, true)
        default: return (nil, false, !call.timedOut)
        }
    }

    private struct SearchResult {
        var found: [AXUIElement] = []
        var complete = true
        // "element_limit", "time_limit", "match_limit", "read_error", or "app_not_answering" when search stopped early.
        var stoppedBy: String?
    }

    // Depth-first search in document order. complete is false when a limit, the deadline, or an element that
    // could not be read cut it short, so a missing match is only certain when complete is true. It stops at the
    // first question the app does not answer in time, since every further one would wait out the timeout too.
    private func search(_ scope: SearchScope, _ query: SearchQuery, limit: Int, deadline: Date) -> SearchResult {
        var result = SearchResult()
        func stop(_ reason: String) -> SearchResult {
            result.complete = false
            result.stoppedBy = reason
            return result
        }
        let rootRead = searchRoots(scope.pid, root: scope.root, menuBar: scope.menuBar)
        if rootRead.stoppedBy == "app_not_answering" { return stop("app_not_answering") }
        if let issue = rootRead.stoppedBy { result.complete = false; result.stoppedBy = issue }
        var stack = rootRead.elements.reversed().map { ($0, 0) }
        var visited = 0
        // Some apps list an element among its own descendants, such as Calculator giving its application element
        // as a window, so elements already searched are skipped instead of searched again until the limit.
        var seen: [CFHashCode: [AXUIElement]] = [:]
        while let (element, depth) = stack.popLast() {
            let hash = CFHash(element)
            if seen[hash, default: []].contains(where: { CFEqual($0, element) }) { continue }
            seen[hash, default: []].append(element)
            if visited >= searchNodeLimit { return stop("element_limit") }
            if Date() >= deadline || cancellation.isCancelled { return stop("time_limit") }
            visited += 1
            // Elements do not reliably take the timeout of the app element they came from.
            AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
            let role = searchAttribute(element, kAXRoleAttribute)
            guard role.answered else { return stop("app_not_answering") }
            let childList = searchAttribute(element, kAXChildrenAttribute)
            guard childList.answered else { return stop("app_not_answering") }
            if !role.readable || !childList.readable {
                result.complete = false
                result.stoppedBy = result.stoppedBy ?? "read_error"
            }
            let roleName = role.value as? String
            let children = childList.value as? [AXUIElement]
            if (role.value != nil && roleName == nil) || (childList.value != nil && children == nil) {
                result.complete = false
                result.stoppedBy = result.stoppedBy ?? "read_error"
            }
            if let roleName {
                let match = matches(element, role: roleName, query)
                if !match.readable {
                    result.complete = false
                    result.stoppedBy = result.stoppedBy ?? "read_error"
                }
                if !match.answered { return stop("app_not_answering") }
                if match.matched {
                    result.found.append(element)
                    if result.found.count >= limit {
                        let currentHasChildren = children.map { !$0.isEmpty } ?? (childList.value == nil && childList.readable ? false : true)
                        if AXWindowDiscovery.searchLimitHasUnvisitedElements(hasQueuedElements: !stack.isEmpty,
                                                                             currentHasChildren: currentHasChildren) {
                            result.complete = false
                            result.stoppedBy = result.stoppedBy ?? "match_limit"
                        }
                        return result
                    }
                }
            }
            guard let children, !children.isEmpty else { continue }
            if depth >= searchDepthLimit {
                result.complete = false
                continue
            }
            stack.append(contentsOf: children.reversed().map { ($0, depth + 1) })
        }
        return result
    }

    private struct SearchScope {
        let app: NSRunningApplication?
        let pid: pid_t
        let identity: TargetProcessIdentity?
        let root: AXRef?
        let menuBar: Bool
    }

    // What mac_find and mac_wait search: below the root ref if given, the app's menu bar with scope menubar,
    // otherwise the app's windows.
    private func searchScope(_ args: [String: Any],
                             targetOverride: NSRunningApplication? = nil,
                             verifyRefOwnerPID: Bool = false) throws -> SearchScope {
        guard args["scope"] == nil || ["windows", "menubar"].contains(args["scope"] as? String) else {
            throw ToolFailure("scope must be windows or menubar.")
        }
        let menuBar = args["scope"] as? String == "menubar"
        if args["root"] != nil {
            guard !menuBar else { throw ToolFailure("Give root or scope menubar, not both; a root ref already says where to search.") }
            let ref = try resolveRef(args, key: "root", outcome: "nothing was searched",
                                     exactTarget: targetOverride,
                                     verifyOwnerPID: verifyRefOwnerPID)
            return SearchScope(app: NSRunningApplication(processIdentifier: ref.pid), pid: ref.pid,
                               identity: processIdentity(pid: ref.pid, processStart: ref.processStart,
                                                        bundleIdentifier: ref.bundleIdentifier),
                               root: ref, menuBar: false)
        }
        let app: NSRunningApplication
        if let targetOverride {
            try requireAccessibility()
            app = targetOverride
        } else {
            app = try appToRead(args)
        }
        return SearchScope(app: app, pid: app.processIdentifier,
                           identity: processIdentityForScheduling(app), root: nil, menuBar: menuBar)
    }

    // Every match gets a ref, even one with no action of its own, so it can be read below or waited on.
    private func describeMatches(_ found: [AXUIElement], pid: pid_t,
                                 policyTarget: ManagedAXPolicyTarget? = nil) throws -> [[String: Any]] {
        let owner = refs.owner(pid)
        if let policyTarget {
            guard let owner else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            try requireCurrentManagedAXPolicyTarget(policyTarget, owner: owner, requireOwner: true)
        }
        return found.map { element in
            var budget = TreeBudget(remaining: 1, deadline: .distantFuture)
            return describeElement(element, depth: 0, budget: &budget, owner: owner, alwaysRef: true)
        }
    }

    private func find(_ args: [String: Any]) throws -> [String: Any] {
        let query = try searchQuery(args)
        let limit = try args["limit"].map { _ in try number(args, "limit") } ?? Double(findDefaultLimit)
        guard limit.rounded() == limit, limit >= 1, limit <= Double(findMatchLimit) else { throw ToolFailure("limit must be 1 to \(findMatchLimit).") }
        let appAccessPolicy = AppAccessPolicyStore.load()
        guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_find", hasRef: args["root"] != nil) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        let policyTarget = try requireAXObservationTarget(
            args, route: policyRoute, state: appAccessPolicy,
            referenceKey: args["root"] == nil ? nil : "root")
        let scope = try searchScope(args, targetOverride: policyTarget?.application,
                                    verifyRefOwnerPID: policyTarget != nil)
        try requireCurrentManagedAXPolicyTarget(policyTarget)
        try requireManagedAXPolicyOwnerSnapshot(policyTarget, pid: scope.pid)
        let result = search(scope, query, limit: Int(limit), deadline: Date().addingTimeInterval(5))
        let matches = try describeMatches(result.found, pid: scope.pid, policyTarget: policyTarget)
        var output: [String: Any] = ["app": scope.app?.localizedName ?? "Unknown", "snapshot": refs.snapshot(of: scope.pid) ?? NSNull(),
                                     "matches": matches, "complete": result.complete, "stopped_by": result.stoppedBy ?? NSNull()]
        if result.stoppedBy == "app_not_answering" {
            output["message"] = "\(scope.app?.localizedName ?? "The app") stopped answering Accessibility requests, so the search ended early. It may be busy; do not treat a missing match as absent."
            output["visual_recovery"] = visualRecoverySteps(scope.app?.localizedName ?? "Unknown")
        } else if result.stoppedBy == "read_error" {
            output["message"] = "An Accessibility query failed during window discovery or tree search. The results are partial; a missing match is not confirmed absent."
            output["visual_recovery"] = visualRecoverySteps(scope.app?.localizedName ?? "Unknown")
        } else if matches.isEmpty {
            output["message"] = result.complete
                ? "The Accessibility search completed without a matching element. If the intended control is visible, it may be custom-drawn or outside the searched scope; inspect a fresh background screenshot."
                : "The partial Accessibility search returned no match, which does not prove the visible control is absent; inspect a fresh background screenshot."
            output["visual_recovery"] = visualRecoverySteps(scope.app?.localizedName ?? "Unknown")
        }
        return output
    }

    private func cgValue<T>(_ element: AXUIElement, _ name: String, _ type: AXValueType, _ empty: T) -> T? {
        guard let value = attribute(element, name as CFString), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = empty
        return AXValueGetValue(value as! AXValue, type, &result) ? result : nil
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        guard let origin = cgValue(window, kAXPositionAttribute, .cgPoint, CGPoint.zero),
              let size = cgValue(window, kAXSizeAttribute, .cgSize, CGSize.zero) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func frameJSON(_ rect: CGRect?) -> Any {
        guard let rect else { return NSNull() }
        return ["x": rect.origin.x, "y": rect.origin.y, "width": rect.width, "height": rect.height]
    }

    private func describeWindow(_ element: AXUIElement, app: NSRunningApplication, appElement: AXUIElement,
                                focusedWindow: AXUIElement? = nil, focusWasRead: Bool = false) -> [String: Any] {
        let focused = focusWasRead ? focusedWindow : elementAttribute(appElement, kAXFocusedWindowAttribute as CFString)
        var result: [String: Any] = [
            "app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "",
            "title": shortString(attribute(element, kAXTitleAttribute as CFString)) ?? "",
            "frame": frameJSON(frame(of: element)),
            "minimized": boolState(element, kAXMinimizedAttribute) ?? false,
            "main": boolState(element, kAXMainAttribute) ?? false,
            "focused": focused.map { CFEqual($0, element) } ?? false
        ]
        if let owner = refs.owner(app.processIdentifier) {
            result["ref"] = refs.ref(for: element, role: kAXWindowRole, owner: owner)
        }
        return result
    }

    private func readWindowAttribute(_ element: AXUIElement, _ attribute: String) -> (CFTypeRef?, AXWindowReadStatus) {
        var value: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
        let call = timedOut { AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }
        switch call.error {
        case .success: return (value, .success)
        case .noValue: return (nil, .noValue)
        case .attributeUnsupported: return (nil, .unsupported)
        case .cannotComplete: return (nil, call.timedOut ? .appNotAnswering : .readError)
        default: return (nil, .readError)
        }
    }

    private func describeWindowForList(_ element: AXUIElement, app: NSRunningApplication,
                                       focusedWindow: AXUIElement?,
                                       policyTarget: ManagedAXPolicyTarget? = nil) throws
        -> (window: [String: Any], stoppedBy: String?) {
        var statuses: [AXWindowReadStatus] = []
        var answered = true
        func read(_ attribute: String) -> CFTypeRef? {
            guard answered else { return nil }
            let result = readWindowAttribute(element, attribute)
            statuses.append(result.1)
            if result.1 == .readError || result.1 == .appNotAnswering { answered = false }
            return result.0
        }
        let title = shortString(read(kAXTitleAttribute)) ?? ""
        let position = read(kAXPositionAttribute)
        let size = read(kAXSizeAttribute)
        var frameValue: CGRect?
        if let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() {
            var origin = CGPoint.zero
            var extent = CGSize.zero
            if AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) {
                frameValue = CGRect(origin: origin, size: extent)
            } else {
                statuses.append(.readError)
            }
        } else if position != nil || size != nil {
            statuses.append(.readError)
        }
        let minimizedValue = read(kAXMinimizedAttribute)
        let mainValue = read(kAXMainAttribute)
        func boolValue(_ value: CFTypeRef?) -> Bool? {
            if let flag = value as? Bool { return flag }
            guard let number = value as? NSNumber, number.intValue == 0 || number.intValue == 1 else { return nil }
            return number.intValue == 1
        }
        var result: [String: Any] = [
            "app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "",
            "title": title, "frame": frameJSON(frameValue),
            "minimized": boolValue(minimizedValue) ?? false, "main": boolValue(mainValue) ?? false,
            "focused": focusedWindow.map { CFEqual($0, element) } ?? false
        ]
        let owner = refs.owner(app.processIdentifier)
        if let policyTarget {
            guard let owner else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            try requireCurrentManagedAXPolicyTarget(policyTarget, owner: owner, requireOwner: true)
        }
        if let owner {
            result["ref"] = refs.ref(for: element, role: kAXWindowRole, owner: owner)
        }
        return (result, AXWindowDiscovery.stoppedBy(statuses))
    }

    private func window(_ args: [String: Any]) throws -> [String: Any] {
        if args["action"] as? String != "list" { try requireCurtainOff("window changes") }
        let actions = windowActions
        guard let action = args["action"] as? String, actions.contains(action) else {
            throw ToolFailure("Invalid action. Use \(actions.joined(separator: ", ")).")
        }
        // Only the arguments of the chosen action are allowed, so a mistyped call does nothing.
        let needed: [String: [String]] = ["move": ["x", "y"], "resize": ["width", "height"]]
        for key in ["x", "y", "width", "height"] where args[key] != nil && !(needed[action] ?? []).contains(key) {
            throw ToolFailure("\(key) is not used with \(action).")
        }
        var numbers: [String: Double] = [:]
        for key in needed[action] ?? [] {
            let value = try number(args, key)
            guard abs(value) <= 100_000, key == "x" || key == "y" || value >= 1 else {
                throw ToolFailure("\(key) is out of range.")
            }
            numbers[key] = value
        }
        if action == "list" {
            guard args["window"] == nil else { throw ToolFailure("window is not used with list.") }
            let appAccessPolicy = AppAccessPolicyStore.load()
            guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(
                tool: "mac_window", action: "list", appScoped: args["app"] != nil) else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            let policyTarget = try requireAXObservationTarget(args, route: policyRoute,
                                                              state: appAccessPolicy)
            let apps: [NSRunningApplication]
            if let policyTarget {
                apps = [policyTarget.application]
            } else if args["app"] != nil {
                apps = [try targetApp(args)!]
            } else {
                apps = regularApps()
            }
            try requireAccessibility()
            var windows: [[String: Any]] = []
            var failedApps: [[String: Any]] = []
            var truncated = false
            appLoop: for app in apps {
                try requireCurrentManagedAXPolicyTarget(policyTarget)
                try requireManagedAXPolicyOwnerSnapshot(policyTarget, pid: app.processIdentifier)
                let appElement = AXUIElementCreateApplication(app.processIdentifier)
                let reading = discoverWindows(appElement)
                var appStoppedBy = reading.stoppedBy
                guard appStoppedBy != "app_not_answering" else {
                    failedApps.append(["app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "", "stopped_by": appStoppedBy!])
                    continue
                }
                for element in reading.windows {
                    if AXWindowDiscovery.hasExceededLimit(observedCount: windows.count + 1, limit: 100) {
                        truncated = true
                        break
                    }
                    let described = try describeWindowForList(element, app: app,
                                                              focusedWindow: reading.focused,
                                                              policyTarget: policyTarget)
                    windows.append(described.window)
                    if let issue = described.stoppedBy {
                        appStoppedBy = AXWindowDiscovery.stoppedBy([appStoppedBy == "app_not_answering" || issue == "app_not_answering" ? .appNotAnswering : .readError])
                    }
                    if described.stoppedBy == "app_not_answering" { break }
                }
                if let appStoppedBy {
                    failedApps.append(["app": app.localizedName ?? "Unknown", "bundle_id": app.bundleIdentifier ?? "", "stopped_by": appStoppedBy])
                }
                if truncated { break appLoop }
            }
            let stoppedBy = truncated ? "limit" : AXWindowDiscovery.stoppedBy(failedApps.compactMap {
                ($0["stopped_by"] as? String) == "app_not_answering" ? .appNotAnswering : .readError
            })
            let complete = failedApps.isEmpty && !truncated
            let message: String
            if truncated {
                message = "The window list reached its 100-window limit; call mac_window with app to read one app at a time."
            } else if !failedApps.isEmpty {
                message = "Window discovery is partial: " + failedApps.map { "\($0["app"] as? String ?? "Unknown") stopped_by \($0["stopped_by"] as? String ?? "read_error")" }.joined(separator: "; ") + "."
            } else if windows.isEmpty {
                message = "No Accessibility windows were reported. Use mac_list_apps to confirm the process is running; a running GUI app may be windowless."
            } else {
                message = "Listed \(windows.count) Accessibility windows."
            }
            return ["windows": windows, "truncated": truncated, "complete": complete,
                    "stopped_by": stoppedBy ?? NSNull(), "failed_apps": failedApps, "message": message]
        }
        guard args["window"] != nil || args["app"] != nil else {
            throw ToolFailure("Give window, a ref from mac_window list, or app to use its focused window.")
        }
        let element: AXUIElement
        let pid: pid_t
        let refName: String
        if args["window"] != nil {
            let ref = try resolveRef(args, key: "window", outcome: "nothing was sent")
            guard ref.role == kAXWindowRole else {
                throw ToolFailure("Ref \(args["window"] as? String ?? "") has role \(ref.role), not AXWindow. Use a ref from mac_window list.")
            }
            (element, pid, refName) = (ref.element, ref.pid, args["window"] as? String ?? "")
        } else {
            let app = try targetApp(args)!
            try requireAccessibility()
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            let discovery = discoverWindows(appElement)
            if discovery.stoppedBy == "app_not_answering" {
                throw ToolFailure("\(app.localizedName ?? "The app") stopped answering while its window was being found. No window action was sent; try mac_window list again.", .appUnresponsive)
            }
            guard let focused = discovery.windows.first else {
                let issue = discovery.stoppedBy.map { " Window discovery stopped_by \($0), so no absence is claimed." } ?? ""
                throw ToolFailure("\(app.localizedName ?? "The app") has no Accessibility window available. Use mac_list_apps to confirm it is running, then mac_window list and pass a window ref.\(issue)", discovery.stoppedBy == nil ? .appNotFound : .timeout)
            }
            AXUIElementSetMessagingTimeout(focused, axMessagingTimeout)
            (element, pid, refName) = (focused, app.processIdentifier, "")
        }
        try requireUnlocked()
        guard let app = NSRunningApplication(processIdentifier: pid) else {
            throw ToolFailure("The app has quit; nothing was sent.", .staleRef)
        }
        let name = app.localizedName ?? "The app"
        let label = refName.isEmpty ? "the focused window" : "window \(refName)"
        let appElement = AXUIElementCreateApplication(pid)
        func set(_ attribute: String, _ value: CFTypeRef) throws {
            guard isSettable(element, attribute as CFString) else {
                throw ToolFailure("\(name) does not let \(label) be changed this way (\(attribute) is fixed); nothing was sent.", .unsupported)
            }
            let error = AXUIElementSetAttributeValue(element, attribute as CFString, value)
            guard error == .success else { throw axFailure(error, action, refName: refName, appName: name) }
        }
        switch action {
        case "focus":
            if boolState(element, kAXMinimizedAttribute) == true { try set(kAXMinimizedAttribute, kCFBooleanFalse) }
            let raised = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            guard raised == .success else { throw axFailure(raised, "focus", refName: refName, appName: name, actionMayHaveRun: true) }
            try bringToFront(app)
            guard settles({ elementAttribute(appElement, kAXFocusedWindowAttribute as CFString).map { CFEqual($0, element) } ?? false }) else {
                throw ToolFailure("\(name) came to the front, but \(label) did not become its focused window. Call mac_window list to check.", .outcomeUnknown, delivered: true)
            }
        case "move", "resize":
            var point = CGPoint(x: numbers["x"] ?? 0, y: numbers["y"] ?? 0)
            var size = CGSize(width: numbers["width"] ?? 0, height: numbers["height"] ?? 0)
            let value = action == "move" ? AXValueCreate(.cgPoint, &point) : AXValueCreate(.cgSize, &size)
            guard let value else { throw ToolFailure("Could not create the window \(action == "move" ? "position" : "size"); nothing was sent.", .internalError) }
            try set(action == "move" ? kAXPositionAttribute : kAXSizeAttribute, value)
        case "minimize", "restore":
            let wanted = action == "minimize"
            if boolState(element, kAXMinimizedAttribute) == wanted {
                var result = describeWindow(element, app: app, appElement: appElement)
                result["action"] = action
                result["delivered"] = false
                result["message"] = "\(label.prefix(1).uppercased() + label.dropFirst()) of \(name) is already \(wanted ? "minimized" : "not minimized"), so nothing was sent."
                return result
            }
            try set(kAXMinimizedAttribute, wanted ? kCFBooleanTrue : kCFBooleanFalse)
            // The Dock animation takes a moment.
            guard settles({ boolState(element, kAXMinimizedAttribute) == wanted }) || settles({ boolState(element, kAXMinimizedAttribute) == wanted }) else {
                throw ToolFailure("\(name) accepted \(action) for \(label), but it has not changed yet. Call mac_window list to check.", .outcomeUnknown, delivered: true)
            }
        default: break
        }
        var result = describeWindow(element, app: app, appElement: appElement)
        result["action"] = action
        result["delivered"] = true
        if action == "move" || action == "resize", let actual = frame(of: element) {
            let asked = action == "move"
                ? (abs(actual.origin.x - numbers["x"]!) <= 1 && abs(actual.origin.y - numbers["y"]!) <= 1)
                : (abs(actual.width - numbers["width"]!) <= 1 && abs(actual.height - numbers["height"]!) <= 1)
            result["as_requested"] = asked
        }
        return result
    }

    private struct WaitPollObservation {
        let result: SearchResult
        let matches: [[String: Any]]
        let snapshot: String?
    }

    private func waitPollObservation(scope: SearchScope, query: SearchQuery,
                                     policyTarget: ManagedAXPolicyTarget?,
                                     deadline: Date) throws -> WaitPollObservation? {
        guard let expectedIdentity = scope.identity,
              let application = NSRunningApplication(processIdentifier: scope.pid),
              TargetProcessObservationPolicy.matchesPinnedProcess(
                expectedIdentity, current: processIdentityForScheduling(application)) else {
            throw ToolFailure("The app process identity could not be verified while waiting.", .staleRef)
        }
        let identity = expectedIdentity
        let timeout = min(0.25, max(0.01, deadline.timeIntervalSinceNow))
        guard let lease = try targetProcessScheduler.acquire(identity, timeout: timeout,
                                                              cancellation: cancellation) else { return nil }
        let previousIdentity = activeTargetProcessIdentity
        let previousStamp = activeObservationStamp
        defer {
            refs.setGenerationStampProvider(nil)
            activeTargetProcessIdentity = previousIdentity
            activeObservationStamp = previousStamp
            lease.release()
        }
        guard currentScheduledApplication(identity) != nil else {
            throw ToolFailure("The app process changed while waiting.", .staleRef)
        }
        let stamp = try targetProcessScheduler.generations.observationStamp(for: identity)
        if let root = scope.root {
            guard let rootStamp = root.generationStamp,
                  rootStamp.includes(identity), rootStamp.globalEpoch == stamp.globalEpoch,
                  try observationStampIsCurrent(rootStamp) else {
                throw ToolFailure("The root ref is stale; read a fresh mac_ui_tree before waiting.", .staleRef)
            }
        }
        activeTargetProcessIdentity = identity
        activeObservationStamp = stamp
        refs.setGenerationStampProvider { [weak self] pid, start, bundleID in
            self?.generationStampForRef(pid: pid, processStart: start,
                                        bundleIdentifier: bundleID)
        }
        try requireCurrentManagedAXPolicyTarget(policyTarget)
        try requireManagedAXPolicyOwnerSnapshot(policyTarget, pid: scope.pid)
        if let root = scope.root {
            var rootRole: CFTypeRef?
            if case .invalidUIElement = AXUIElementCopyAttributeValue(
                root.element, kAXRoleAttribute as CFString, &rootRole) {
                throw ToolFailure("The root element went away while waiting. Call mac_ui_tree again.", .staleRef)
            }
        }
        let result = search(scope, query, limit: 20, deadline: deadline)
        let matches = result.found.isEmpty ? [] : try describeMatches(
            result.found, pid: scope.pid, policyTarget: policyTarget)
        guard try targetProcessScheduler.generations.isCurrent(stamp),
              currentScheduledApplication(identity) != nil else {
            refs.invalidateProcess(scope.pid)
            return nil
        }
        return WaitPollObservation(result: result, matches: matches,
                                   snapshot: refs.snapshot(of: scope.pid))
    }

    private func wait(_ args: [String: Any]) throws -> [String: Any] {
        let query = try searchQuery(args)
        let state = args["state"] as? String ?? "present"
        guard args["state"] == nil || ["present", "absent"].contains(args["state"] as? String) else {
            throw ToolFailure("state must be present or absent.")
        }
        let seconds = try args["timeout_seconds"].map { _ in try number(args, "timeout_seconds") } ?? waitDefaultSeconds
        guard seconds >= waitMinSeconds, seconds <= waitMaxSeconds else { throw ToolFailure("timeout_seconds must be \(waitMinSeconds) to \(Int(waitMaxSeconds)).") }
        let appAccessPolicy = AppAccessPolicyStore.load()
        guard let policyRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_wait", hasRef: args["root"] != nil) else {
            throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
        }
        let policyTarget = try requireAXObservationTarget(
            args, route: policyRoute, state: appAccessPolicy,
            referenceKey: args["root"] == nil ? nil : "root")
        let scope: SearchScope
        if let rootName = args["root"] as? String {
            guard case .found(let root) = refs.lookup(rootName), refs.confirmCurrentRun(root),
                  let app = NSRunningApplication(processIdentifier: root.pid) else {
                throw ToolFailure("root must be a current ref from mac_ui_tree.", .staleRef)
            }
            scope = SearchScope(app: app, pid: root.pid,
                                identity: processIdentity(pid: root.pid, processStart: root.processStart,
                                                          bundleIdentifier: root.bundleIdentifier),
                                root: root, menuBar: false)
        } else {
            scope = try searchScope(args, targetOverride: policyTarget?.application,
                                    verifyRefOwnerPID: policyTarget != nil)
        }
        let started = Date()
        let deadline = started.addingTimeInterval(seconds)
        var sawIncomplete = false
        var unanswered = false
        var sawReadError = false
        repeat {
            try cancellation.check()
            guard let observation = try waitPollObservation(scope: scope, query: query,
                                                            policyTarget: policyTarget,
                                                            deadline: deadline) else {
                RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
                continue
            }
            let result = observation.result
            if state == "present", !result.found.isEmpty {
                return ["app": scope.app?.localizedName ?? "Unknown", "state": state,
                        "waited_seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10,
                        "snapshot": observation.snapshot ?? NSNull(), "matches": observation.matches]
            }
            // An element is only gone when the whole search finished without finding it.
            if state == "absent", AXWindowDiscovery.confirmsAbsent(matchCount: result.found.count, complete: result.complete) {
                return ["app": scope.app?.localizedName ?? "Unknown", "state": state,
                        "waited_seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10]
            }
            sawIncomplete = sawIncomplete || !result.complete
            unanswered = result.stoppedBy == "app_not_answering"
            sawReadError = sawReadError || result.stoppedBy == "read_error"
            if NSRunningApplication(processIdentifier: scope.pid) == nil {
                throw ToolFailure("The app quit while waiting.", .staleRef)
            }
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.25)))
        } while Date() < deadline
        if unanswered {
            throw visualKeyboardFailure("\(scope.app?.localizedName ?? "The app") did not answer Accessibility requests during the last check, so after \(seconds) seconds it is not known whether \(state == "present" ? "a matching element appeared" : "the matching elements went away"). It may be busy; inspect a fresh background screenshot before any further input.", .appUnresponsive, appName: scope.app?.localizedName ?? "Unknown")
        }
        if sawReadError {
            throw visualKeyboardFailure("An Accessibility window or tree query failed during the last check, so after \(seconds) seconds it is not known whether \(state == "present" ? "a matching element appeared" : "the matching elements went away"). No absence is claimed; inspect a fresh background screenshot before another effect.", .timeout, appName: scope.app?.localizedName ?? "Unknown")
        }
        let note = sawIncomplete ? " The app's tree was too large or slow to search fully; narrow it with root." : ""
        let outcome = state == "present" ? "No matching element appeared" : "A matching element was still there"
        throw visualKeyboardFailure("\(outcome) after \(seconds) seconds.\(note) If the intended control is visible but absent from Accessibility, inspect a fresh background screenshot.", .timeout, appName: scope.app?.localizedName ?? "Unknown")
    }

    // A password field reports AXSecureTextField as its role or, for NSSecureTextField, as its subrole.
    private func isSecure(_ element: AXUIElement, role: String) -> Bool {
        secureState(element, role: role) ?? true
    }

    // Background input reads field contents for verification, so an inaccessible AXSubrole must fail closed.
    // A genuinely absent or unsupported subrole is distinct from a failed Accessibility request.
    private func secureState(_ element: AXUIElement, role: String) -> Bool? {
        if role == "AXSecureTextField" { return true }
        var subrole: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) {
        case .success:
            guard let value = subrole as? String else { return nil }
            return value == "AXSecureTextField"
        case .noValue, .attributeUnsupported:
            return false
        default:
            return nil
        }
    }

    private func isSettable(_ element: AXUIElement, _ name: CFString) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name, &settable) == .success && settable.boolValue
    }

    // The mac_ax_action names this element offers now.
    private func availableActions(_ element: AXUIElement, role: String) -> [String] {
        var names: CFArray?
        let native = AXUIElementCopyActionNames(element, &names) == .success ? (names as? [String] ?? []) : []
        var actions = axActionNames.filter { native.contains($0.value) }.keys.sorted()
        if !isSecure(element, role: role), isSettable(element, kAXValueAttribute as CFString) { actions.append("set_value") }
        if isSettable(element, kAXFocusedAttribute as CFString) { actions.append("focus") }
        for name in ["select", "deselect", "expand", "collapse"]
        where axStateActions[name]!.attributes.contains(where: { isSettable(element, $0 as CFString) }) {
            actions.append(name)
        }
        // A checkbox is checked by pressing it, so check and uncheck press only when the state differs.
        if role == "AXCheckBox", native.contains(kAXPressAction) { actions += ["check", "uncheck"] }
        return actions
    }

    // A true-or-false attribute, or nil when it cannot be read. A checkbox's value is 0, 1, or 2 for mixed.
    private func boolState(_ element: AXUIElement, _ name: String) -> Bool? {
        let value = attribute(element, name as CFString)
        if let flag = value as? Bool { return flag }
        guard let number = value as? NSNumber, number.intValue == 0 || number.intValue == 1 else { return nil }
        return number.intValue == 1
    }

    // Some apps update state after the action returns, as when a row animates open.
    private func settles(_ check: () -> Bool) -> Bool {
        for _ in 0..<10 {
            if check() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return check()
    }

    // The failure for an Accessibility call that did not succeed. what names the action in messages.
    private func axFailure(_ error: AXError, _ what: String, refName: String, appName: String,
                           actionMayHaveRun: Bool = false) -> ToolFailure {
        switch error {
        case .actionUnsupported, .notImplemented:
            return visualKeyboardFailure("\(appName) reported that the element of ref \(refName) does not support \(what), so it was not done.", .unsupported, appName: appName)
        case .attributeUnsupported where actionMayHaveRun:
            return visualKeyboardFailure("\(appName) returned attributeUnsupported while performing \(what) on ref \(refName). That error can arrive after an AX action takes effect, so its outcome is unknown; inspect the app before trying again.", .outcomeUnknown, appName: appName)
        case .attributeUnsupported:
            return visualKeyboardFailure("\(appName) does not support the attribute needed for \(what) on ref \(refName), so the attribute change was not made.", .unsupported, appName: appName)
        case .illegalArgument:
            return ToolFailure("\(appName) rejected \(what) for ref \(refName), so it was not done.", .unsupported)
        case .invalidUIElement:
            refs.forget(refName)
            return ToolFailure("The element of ref \(refName) no longer exists; nothing was sent. Call mac_ui_tree again.", .staleRef)
        case .apiDisabled:
            return ToolFailure("Accessibility permission is missing. \(PermissionHint.accessibility)", .permissionDenied)
        case .cannotComplete:
            return visualKeyboardFailure("\(appName) did not answer in time, so \(what) may or may not have happened. Inspect the app before trying again.", .outcomeUnknown, appName: appName)
        default:
            return visualKeyboardFailure("\(what) returned Accessibility error \(error.rawValue), so it may or may not have happened. Inspect the app before trying again.", .outcomeUnknown, appName: appName)
        }
    }

    // A menu, sheet, dialog, popover, or window of an app, as seen before and after an action.
    private struct Surface {
        let element: AXUIElement
        let kind: String
        let title: String?
    }

    // The app's open surfaces: its windows and their sheets, menus under the app element, menus and popovers
    // under near, the element acted on, which is where pop-up and context menus and popovers appear, and the
    // menu or popover near is in.
    // nil when the app does not answer.
    private func surfaces(_ pid: pid_t, near: AXUIElement) -> [Surface]? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        var windowsValue: CFTypeRef?
        let windowsRead = timedOut { AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue) }
        guard !windowsRead.timedOut else { return nil }
        func role(_ element: AXUIElement) -> String? {
            AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
            return shortString(attribute(element, kAXRoleAttribute as CFString))
        }
        func surface(_ element: AXUIElement, _ kind: String) -> Surface {
            Surface(element: element, kind: kind, title: shortString(attribute(element, kAXTitleAttribute as CFString)).flatMap { $0.isEmpty ? nil : $0 })
        }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            AXUIElementSetMessagingTimeout(element, axMessagingTimeout)
            return attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] ?? []
        }
        var found: [Surface] = []
        for window in windowsValue as? [AXUIElement] ?? [] {
            AXUIElementSetMessagingTimeout(window, axMessagingTimeout)
            let subrole = shortString(attribute(window, kAXSubroleAttribute as CFString))
            let kind = ["AXDialog": "dialog", "AXSystemDialog": "dialog", "AXFloatingWindow": "panel"][subrole ?? ""] ?? "window"
            found.append(surface(window, kind))
            for child in children(window) {
                switch role(child) {
                case "AXSheet": found.append(surface(child, "sheet"))
                case "AXPopover": found.append(surface(child, "popover"))
                default: break
                }
            }
        }
        for child in children(appElement) where role(child) == "AXMenu" { found.append(surface(child, "menu")) }
        // Two levels below the element, as a menu can sit inside a wrapper. A menu item lists its submenu
        // whether or not it is open, so nothing below a menu or menu item is taken for an open menu.
        let nearRole = role(near) ?? ""
        for child in ["AXMenu", "AXMenuItem"].contains(nearRole) ? [] : children(near) where role(child) != "AXMenuItem" {
            for element in [child] + (["AXMenu", "AXPopover"].contains(role(child) ?? "") ? [] : children(child)) {
                switch role(element) {
                case "AXMenu": found.append(surface(element, "menu"))
                case "AXPopover": found.append(surface(element, "popover"))
                default: break
                }
            }
        }
        // The menu or popover the element is in, so choosing a menu item or cancelling a popover reports it closed.
        var ancestor: AXUIElement? = near
        for _ in 0..<8 {
            guard let current = ancestor, let currentRole = role(current), !["AXWindow", "AXApplication"].contains(currentRole) else { break }
            let parent = elementAttribute(current, kAXParentAttribute as CFString)
            // A closed menu can still be read, but its parent no longer lists it, so only a listed one is open.
            if let kind = ["AXMenu": "menu", "AXPopover": "popover"][currentRole],
               let parent, children(parent).contains(where: { CFEqual($0, current) }) {
                found.append(surface(current, kind))
            }
            ancestor = parent
        }
        // A surface found two ways is listed once.
        return found.enumerated().filter { index, item in !found[..<index].contains { CFEqual($0.element, item.element) } }.map(\.element)
    }

    // The surfaces in after that were not in before, and the other way round. Each opened one gets a ref and
    // its direct children, such as a menu's items, so the agent can act on it at once.
    private func surfaceChanges(before: [Surface], after: [Surface], owner: AXOwner?) -> (opened: [[String: Any]], closed: [[String: Any]]) {
        let opened = after.filter { item in !before.contains { CFEqual($0.element, item.element) } }.map { item -> [String: Any] in
            var budget = TreeBudget(remaining: 30, deadline: Date().addingTimeInterval(1))
            var entry = describeElement(item.element, depth: 1, budget: &budget, owner: owner, alwaysRef: true)
            entry["kind"] = item.kind
            return entry
        }
        let closed = before.filter { item in !after.contains { CFEqual($0.element, item.element) } }.map { item -> [String: Any] in
            ["kind": item.kind, "title": item.title ?? NSNull()]
        }
        return (opened, closed)
    }

    // A sentence naming what opened and closed, for the message part of the result.
    private func surfaceSentence(_ opened: [[String: Any]], _ closed: [[String: Any]]) -> String {
        func names(_ items: [[String: Any]]) -> String {
            items.map { item in
                let kind = item["kind"] as? String ?? "surface"
                let title = [item["title"], item["description"]].compactMap { $0 as? String }.first { !$0.isEmpty }
                let name = title.map { "\(kind) \"\($0)\"" } ?? kind
                return (item["ref"] as? String).map { "\(name) (ref \($0))" } ?? name
            }.joined(separator: ", ")
        }
        var parts: [String] = []
        if !opened.isEmpty { parts.append("Opened: \(names(opened)); its items are listed in opened, or read below its ref with mac_ui_tree root.") }
        if !closed.isEmpty { parts.append("Closed: \(names(closed)).") }
        return parts.isEmpty ? "" : " " + parts.joined(separator: " ")
    }

    // What mac_ax_action did: whether anything was sent, whether the result was read back and matched, what
    // was read, and what opened and closed. The value read back is not repeated, since it may be private; the
    // surfaces are described as mac_ui_tree would describe them.
    private struct AXActionOutcome {
        var message: String
        let delivered: Bool
        let checked: String?
        let verified: Bool
        var opened: [[String: Any]] = []
        var closed: [[String: Any]] = []
        var foreground: ForegroundObservation? = nil
        var report: [String: Any] {
            let foregroundFields = foreground?.fields ?? ["foreground_app_before": NSNull(),
                                                          "foreground_app_after": NSNull(),
                                                          "foreground_changed": NSNull()]
            return ["delivered": delivered, "verified": verified, "checked": checked ?? NSNull(), "opened": opened, "closed": closed,
                    "message": message].merging(foregroundFields) { $1 }
        }
    }

    // Checks focus after an Accessibility action requested in background mode. Never tries to restore it:
    // some apps activate themselves while handling AX actions, and that must be reported as it happened.
    private func backgroundAXForegroundNote(original: NSRunningApplication?, target: NSRunningApplication) -> (note: String, evidence: ForegroundObservation) {
        let current = focusedApp()
        let evidence = ForegroundObservation(before: original, after: current)
        guard let original else {
            return (" Could not determine which app was in front before the background Accessibility action.", evidence)
        }
        let originalName = original.localizedName ?? "the original foreground app"
        guard let current else {
            return (" Could not determine which app is in front after the background Accessibility action; focus was not restored.", evidence)
        }
        if current.processIdentifier == original.processIdentifier {
            return (" Verified that the foreground PID still matches the original app \(originalName) after the background Accessibility action.", evidence)
        }
        let currentName = current.localizedName ?? "another app"
        if current.processIdentifier == target.processIdentifier {
            return (" The target app \(currentName) is now in front after the background Accessibility action; the original foreground app \(originalName) was not restored.", evidence)
        }
        return (" Foreground changed from \(originalName) to \(currentName) during the background Accessibility action; focus was not restored.", evidence)
    }

    private func axSelectText(_ args: [String: Any]) throws -> [String: Any] {
        guard args["app"] != nil else {
            throw ToolFailure("app is required and must name the running app that owns ref.")
        }
        guard let expectedFullText = args["expected_full_text"] as? String else {
            throw ToolFailure("expected_full_text must be the exact full AXValue observed for the field.")
        }
        guard let targetText = args["target"] as? String else {
            throw ToolFailure("target must be a non-empty literal text occurrence.")
        }
        guard !targetText.isEmpty else {
            throw ToolFailure("target must contain non-empty text.")
        }
        guard expectedFullText.utf16.count <= TextSelectionResolver.maxSourceUTF16Units else {
            throw ToolFailure("expected_full_text exceeds the UTF-16 limit for bounded AX text selection.")
        }
        guard targetText.utf16.count <= TextSelectionResolver.maxPatternUTF16Units else {
            throw ToolFailure("target exceeds the UTF-16 limit for bounded AX text selection.")
        }

        func optionalContext(_ key: String) throws -> String? {
            guard let raw = args[key] else { return nil }
            guard let context = raw as? String else {
                throw ToolFailure("\(key) must be a string when provided.")
            }
            guard context.utf16.count <= TextSelectionResolver.maxPatternUTF16Units else {
                throw ToolFailure("\(key) exceeds the UTF-16 limit for bounded AX text selection.")
            }
            return context
        }
        let prefix = try optionalContext("prefix")
        let suffix = try optionalContext("suffix")
        let placementValue: String
        if let raw = args["placement"] {
            guard let value = raw as? String, ["select", "before", "after"].contains(value) else {
                throw ToolFailure("placement must be select, before, or after.")
            }
            placementValue = value
        } else {
            placementValue = "select"
        }

        let resolverPlacement: TextSelectionResolver.Placement
        switch placementValue {
        case "before": resolverPlacement = .before
        case "after": resolverPlacement = .after
        default: resolverPlacement = .select
        }
        let requestedRange: NSRange
        do {
            requestedRange = try TextSelectionResolver.resolve(
                in: expectedFullText,
                matching: targetText,
                prefix: prefix,
                suffix: suffix,
                placement: resolverPlacement,
                expectedFullText: expectedFullText
            )
        } catch let error as TextSelectionResolver.ResolutionError {
            throw textSelectionResolutionFailure(error)
        }
        var cfRange = CFRange(location: requestedRange.location, length: requestedRange.length)
        guard let axRange = AXValueCreate(.cfRange, &cfRange) else {
            throw ToolFailure("Could not create the Accessibility text range; selection was not changed.", .internalError)
        }

        guard let appName = args["app"] as? String,
              !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolFailure("app must be a non-empty app name or bundle ID.")
        }
        let appAccessPolicy = AppAccessPolicyStore.load()
        let policyTarget = try managedAXPolicyTarget(args, state: appAccessPolicy)
        let target: NSRunningApplication
        let ref: AXRef
        let foregroundBefore: NSRunningApplication
        if let policyTarget {
            target = policyTarget.application
            try requireUnlocked()
            guard let foreground = focusedApp(), !foreground.isTerminated else {
                throw ToolFailure("The requested operation is blocked by the local app access policy.", .permissionDenied)
            }
            let background = foreground.processIdentifier != target.processIdentifier
            try requireManagedAXPolicy(appAccessPolicy, target: policyTarget,
                                       tool: "mac_ax_select_text", background: background)
            ref = try resolveRef(args, key: "ref", outcome: "text selection was not changed",
                                 exactTarget: target, verifyOwnerPID: true)
            foregroundBefore = foreground
        } else {
            guard let legacyTarget = try targetApp(args) else {
                throw ToolFailure("app is required and must name the running app that owns ref.")
            }
            target = legacyTarget
            ref = try resolveRef(args, key: "ref", outcome: "text selection was not changed")
            guard target.processIdentifier == ref.pid else {
                throw ToolFailure("The selected ref no longer belongs to the named app process; text selection was not changed. Refresh the Accessibility tree.", .staleRef)
            }
            try requireUnlocked()

            guard let foreground = focusedApp(), !foreground.isTerminated else {
                throw ToolFailure("Could not confirm the frontmost process, so the field's focus could not be guarded; text selection was not changed.", .focusLost)
            }
            foregroundBefore = foreground
        }
        let appElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)

        // The AX setter has no compare-and-set operation. Check every observable guard immediately
        // before the setter, then verify independently after it; a user/app change can still race in
        // the small interval between this final read and the remote setter call.
        try requireCurrentTextSelectionField(ref, target: target, appElement: appElement,
                                             expectedFullText: expectedFullText,
                                             foregroundPID: foregroundBefore.processIdentifier,
                                             delivered: false)
        try requireCurrentAXTextSelectionPolicy(args, ref: ref, entryState: appAccessPolicy)
        let setError = AXUIElementSetAttributeValue(ref.element, kAXSelectedTextRangeAttribute as CFString, axRange)
        guard setError == .success else {
            switch setError {
            case .apiDisabled:
                throw ToolFailure("Accessibility permission became unavailable; text selection was not confirmed.", .permissionDenied)
            case .invalidUIElement:
                throw ToolFailure("The field ref expired before Accessibility accepted the selection; refresh the tree.", .staleRef)
            case .attributeUnsupported, .actionUnsupported, .notImplemented, .illegalArgument:
                throw ToolFailure("The field did not accept this text range; no selection change was confirmed.", .unsupported)
            default:
                throw ToolFailure("The app did not confirm the text range request; inspect the field before retrying.", .outcomeUnknown)
            }
        }

        var selectedRangeValue: CFTypeRef?
        let readbackError = AXUIElementCopyAttributeValue(ref.element, kAXSelectedTextRangeAttribute as CFString, &selectedRangeValue)
        guard readbackError == .success,
              let selectedRangeValue,
              CFGetTypeID(selectedRangeValue) == AXValueGetTypeID() else {
            throw textSelectionPostDeliveryFailure("AX accepted the selection request, but its selected range could not be read back.", .appUnresponsive)
        }
        var actualRange = CFRange()
        guard AXValueGetValue(selectedRangeValue as! AXValue, .cfRange, &actualRange) else {
            throw textSelectionPostDeliveryFailure("AX accepted the selection request, but its selected range had an unreadable format.", .appUnresponsive)
        }
        guard actualRange.location == cfRange.location, actualRange.length == cfRange.length else {
            throw textSelectionPostDeliveryFailure("AX accepted the selection request, but the selected range did not match the requested range.", .outcomeUnknown)
        }

        try requireCurrentTextSelectionField(ref, target: target, appElement: appElement,
                                             expectedFullText: expectedFullText,
                                             foregroundPID: foregroundBefore.processIdentifier,
                                             delivered: true)

        let name = target.localizedName ?? "The app"
        return ["app": name, "placement": placementValue,
                "range_utf16": ["location": requestedRange.location, "length": requestedRange.length],
                "delivered": true, "verified": true,
                "checked": "AXSelectedTextRange, unchanged AXValue, ref, process, focus, and password status",
                "message": "Set AXSelectedTextRange on ref \(args["ref"] as? String ?? "") in \(name); independently read back the requested UTF-16 range."]
    }

    private func requireCurrentTextSelectionField(_ ref: AXRef, target: NSRunningApplication,
                                                  appElement: AXUIElement, expectedFullText: String,
                                                  foregroundPID: pid_t, delivered: Bool) throws {
        func reject(_ message: String, _ kind: FailureKind) throws -> Never {
            if delivered {
                throw textSelectionPostDeliveryFailure("AX accepted the selection request, but \(message)", kind)
            }
            throw ToolFailure(message, kind)
        }

        guard !target.isTerminated, refs.confirmCurrentRun(ref) else {
            try reject("the field's process has quit or relaunched; refresh the Accessibility tree before retrying.", .staleRef)
        }
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(ref.element, &ownerPID) == .success,
              ownerPID == target.processIdentifier, ownerPID == ref.pid else {
            try reject("the ref no longer belongs to the same app process.", .staleRef)
        }

        var roleValue: CFTypeRef?
        let roleError = AXUIElementCopyAttributeValue(ref.element, kAXRoleAttribute as CFString, &roleValue)
        guard roleError == .success, let role = roleValue as? String, role == ref.role,
              backgroundTextRoles.contains(role) else {
            try reject("the ref is no longer the same supported text-field element.", roleError == .cannotComplete ? .appUnresponsive : .staleRef)
        }
        guard (attribute(ref.element, kAXEnabledAttribute as CFString) as? NSNumber)?.boolValue != false else {
            try reject("the field is disabled.", .unsupported)
        }
        guard let secure = secureState(ref.element, role: role) else {
            try reject("the field's password status cannot be read.", .appUnresponsive)
        }
        guard !secure else {
            try reject("the ref now identifies a password field.", .unsupported)
        }
        guard isSettable(ref.element, kAXValueAttribute as CFString),
              isSettable(ref.element, kAXSelectedTextRangeAttribute as CFString) else {
            try reject("the field no longer exposes editable text and a settable selected range.", .unsupported)
        }

        var fieldValue: CFTypeRef?
        let valueError = AXUIElementCopyAttributeValue(ref.element, kAXValueAttribute as CFString, &fieldValue)
        guard valueError == .success, let value = fieldValue as? String else {
            try reject("the field's current text cannot be read as a string.", valueError == .cannotComplete ? .appUnresponsive : .unsupported)
        }
        guard value.utf16.count <= TextSelectionResolver.maxSourceUTF16Units else {
            try reject("the field text exceeds the bounded UTF-16 selection limit.", .unsupported)
        }
        guard value.utf16.elementsEqual(expectedFullText.utf16) else {
            try reject("the field text no longer matches expected_full_text; read it again before retrying.", .staleRef)
        }

        var focusedValue: CFTypeRef?
        let focusError = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue)
        guard focusError == .success,
              let focused = focusedValue, CFGetTypeID(focused) == AXUIElementGetTypeID(),
              CFEqual(focused as! AXUIElement, ref.element) else {
            try reject("focus no longer names this exact field.", focusError == .cannotComplete ? .appUnresponsive : .focusLost)
        }
        guard let foreground = focusedApp(), !foreground.isTerminated,
              foreground.processIdentifier == foregroundPID else {
            try reject("the frontmost process changed or could not be confirmed.", .focusLost)
        }
    }

    private func textSelectionPostDeliveryFailure(_ message: String, _ cause: FailureKind) -> ToolFailure {
        var failure = ToolFailure("\(message) The selection may have changed; inspect the field before retrying.", .outcomeUnknown, delivered: true)
        failure.details["cause_code"] = cause.rawValue
        return failure
    }

    private func textSelectionResolutionFailure(_ error: TextSelectionResolver.ResolutionError) -> ToolFailure {
        switch error {
        case .emptyTarget:
            return ToolFailure("target must contain non-empty text.")
        case .notFound:
            return ToolFailure("The target text was not found in expected_full_text.")
        case .contextMismatch:
            return ToolFailure("The target was found, but its exact prefix or suffix did not match.")
        case .ambiguous:
            return ToolFailure("The target has multiple matching occurrences; provide exact prefix or suffix context.")
        case .staleText:
            return ToolFailure("expected_full_text no longer matches the source text; no selection was changed.", .staleRef)
        case .invalidBoundary:
            return ToolFailure("The requested range would split a composed character sequence.")
        case .textTooLong:
            return ToolFailure("Text exceeds the UTF-16 limit for bounded AX text selection.")
        case .workLimitExceeded:
            return ToolFailure("This match would exceed the bounded comparison work; use a shorter field or context.")
        }
    }

    private func axAction(_ args: [String: Any]) throws -> AXActionOutcome {
        guard let action = args["action"] as? String, axAllActions.contains(action) else {
            throw ToolFailure("Invalid action. Use \(axAllActions.joined(separator: ", ")).")
        }
        let explicitBackground = try backgroundFlag(args)
        let hasBackgroundArgument = args["background"] != nil
        let hasNamedApp = args["app"] != nil
        let deliberateForegroundAction = ["focus", "raise"].contains(action)
        let background = hasBackgroundArgument ? explicitBackground : hasNamedApp && !deliberateForegroundAction
        if background, ["focus", "raise"].contains(action) {
            throw ToolFailure("With background, mac_ax_action cannot use focus or raise because they can activate the target app; no action was sent.", .unsupported)
        }
        let requiresNamedApp = background || hasNamedApp
        if requiresNamedApp {
            guard args["app"] != nil else {
                throw ToolFailure("With background, app is required and must name the app that owns ref; no action was sent.")
            }
            guard let appName = (args["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty else {
                throw ToolFailure("app must be a non-empty app name or bundle ID.")
            }
        }
        let value = args["value"] as? String
        if action == "set_value" {
            guard let value, value.count <= textLimit else { throw ToolFailure("set_value needs value, the text to set, of up to \(textLimit) characters.") }
        } else if args["value"] != nil {
            throw ToolFailure("value is only used with set_value.")
        }
        let appAccessPolicy = AppAccessPolicyStore.load()
        let policyTarget = try managedAXPolicyTarget(args, state: appAccessPolicy)
        try requireManagedAXPolicy(appAccessPolicy, target: policyTarget,
                                   tool: "mac_ax_action", background: background, action: action)
        let ref: AXRef
        let requestedApp: NSRunningApplication?
        if let policyTarget {
            ref = try resolveRef(args, key: "ref", outcome: "no action was sent",
                                 exactTarget: policyTarget.application, verifyOwnerPID: true)
            requestedApp = requiresNamedApp ? policyTarget.application : nil
        } else if requiresNamedApp && hasBackgroundArgument && explicitBackground {
            guard let target = try targetApp(args) else {
                throw ToolFailure("With background, app is required and must name a running app; no action was sent.")
            }
            ref = try resolveRef(args, key: "ref", outcome: "no action was sent")
            guard target.processIdentifier == ref.pid else {
                throw ToolFailure("The selected ref no longer belongs to the named app process; no action was sent. Refresh the Accessibility tree.", .staleRef)
            }
            requestedApp = target
        } else {
            ref = try resolveRef(args, key: "ref", outcome: "no action was sent")
            if requiresNamedApp {
                guard let target = NSRunningApplication(processIdentifier: ref.pid), !target.isTerminated else {
                    throw ToolFailure("The named app process for this ref has quit; no action was sent. Refresh the Accessibility tree.", .staleRef)
                }
                requestedApp = target
            } else {
                requestedApp = nil
            }
        }
        let shouldObserveForeground = requestedApp != nil && !deliberateForegroundAction
        try requireUnlocked()
        let originalForeground: NSRunningApplication?
        if background, let target = requestedApp {
            guard let current = focusedApp() else {
                throw ToolFailure("Could not determine which app is in front, so the background Accessibility action was not sent. Check Accessibility permission.", .focusLost)
            }
            guard !hasBackgroundArgument || current.processIdentifier != target.processIdentifier else {
                throw ToolFailure("\(target.localizedName ?? "The target app") is already in front; background Accessibility actions require a different known app in front. No action was sent.", .unsupported)
            }
            originalForeground = current
        } else if hasNamedApp && !deliberateForegroundAction {
            originalForeground = focusedApp()
        } else {
            originalForeground = nil
        }
        let refName = args["ref"] as? String ?? ""
        let name = NSRunningApplication(processIdentifier: ref.pid)?.localizedName ?? "The app"
        if action == "set_value" {
            guard let secure = secureState(ref.element, role: ref.role) else {
                throw ToolFailure("The password status of ref \(refName) could not be determined from AXSubrole, so set_value was not sent.", .appUnresponsive)
            }
            guard !secure else {
                throw ToolFailure("set_value is refused for password fields; no value was changed.", .unsupported)
            }
        }
        guard availableActions(ref.element, role: ref.role).contains(action) else {
            throw ToolFailure("The element of ref \(refName) does not offer \(action) now; no action was sent. Call mac_ui_tree again to see its actions.", .unsupported)
        }
        // For a state action, the attribute to read back and the state wanted.
        var target: (attribute: String, value: Bool)?
        if let state = axStateActions[action] {
            target = state.attributes.first(where: { isSettable(ref.element, $0 as CFString) }).map { ($0, state.value) }
            // The attribute can stop being settable after the check above.
            guard target != nil else {
                throw ToolFailure("The element of ref \(refName) does not offer \(action) now; nothing was sent. Call mac_ui_tree again to see its actions.", .unsupported)
            }
        } else if action == "check" || action == "uncheck" {
            target = (kAXValueAttribute, action == "check")
        }
        if let target, boolState(ref.element, target.attribute) == target.value {
            var result = AXActionOutcome(message: "The \(ref.role) ref \(refName) in \(name) is already in that state, so nothing was sent.",
                                         delivered: false, checked: target.attribute, verified: true)
            if shouldObserveForeground {
                result.foreground = ForegroundObservation(before: originalForeground, after: focusedApp())
            }
            return result
        }
        // A slider or stepper holds a number and rejects text, so a number is sent to an element that has one.
        let asked = action == "set_value" && numberValue(ref.element) != nil ? parseNumber(value!) : nil
        if action == "set_value", numberValue(ref.element) != nil, asked == nil {
            throw ToolFailure("The \(ref.role) of ref \(refName) holds a number, so set_value needs a finite number such as 5 or 0.5; nothing was sent.")
        }
        // Surfaces are compared before and after, so a menu, sheet, or dialog the action opened is reported.
        let surfacesBefore = surfaces(ref.pid, near: ref.element)
        // increment and decrement are checked against the value before them.
        let numberBefore = ["increment", "decrement"].contains(action) ? numberValue(ref.element) : nil
        let error: AXError
        switch action {
        case "set_value":
            guard let secure = secureState(ref.element, role: ref.role) else {
                throw ToolFailure("The password status of ref \(refName) became unavailable from AXSubrole, so set_value was not sent.", .appUnresponsive)
            }
            guard !secure else {
                throw ToolFailure("set_value is refused for password fields; no value was changed.", .unsupported)
            }
            let newValue: CFTypeRef = asked.map { NSNumber(value: $0) } ?? value! as CFString
            try requireCurrentAXActionPolicy(args, ref: ref, entryState: appAccessPolicy,
                                             background: background, action: action)
            error = AXUIElementSetAttributeValue(ref.element, kAXValueAttribute as CFString, newValue)
        case "focus":
            try requireCurrentAXActionPolicy(args, ref: ref, entryState: appAccessPolicy,
                                             background: background, action: action)
            error = AXUIElementSetAttributeValue(ref.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        case "check", "uncheck":
            try requireCurrentAXActionPolicy(args, ref: ref, entryState: appAccessPolicy,
                                             background: background, action: action)
            error = AXUIElementPerformAction(ref.element, kAXPressAction as CFString)
        default:
            if let target {
                try requireCurrentAXActionPolicy(args, ref: ref, entryState: appAccessPolicy,
                                                 background: background, action: action)
                error = AXUIElementSetAttributeValue(ref.element, target.attribute as CFString, target.value ? kCFBooleanTrue : kCFBooleanFalse)
            } else if let native = axActionNames[action] {
                try requireCurrentAXActionPolicy(args, ref: ref, entryState: appAccessPolicy,
                                                 background: background, action: action)
                error = AXUIElementPerformAction(ref.element, native as CFString)
            } else {
                throw ToolFailure("Invalid action \(action).")
            }
        }
        guard error == .success else {
            let actionMayHaveRun = action == "check" || action == "uncheck"
                || (target == nil && axActionNames[action] != nil)
            var failure = axFailure(error, action, refName: refName, appName: name,
                                    actionMayHaveRun: actionMayHaveRun)
            failure.details["ax_error"] = Int(error.rawValue)
            // An app can hold the reply until a modal dialog the action opened is up, so what opened tells
            // whether the action happened.
            if failure.kind == .outcomeUnknown, let before = surfacesBefore, let after = surfaces(ref.pid, near: ref.element) {
                let changes = surfaceChanges(before: before, after: after, owner: refs.owner(ref.pid))
                if !changes.opened.isEmpty || !changes.closed.isEmpty {
                    let sheet = changes.opened.contains { ["sheet", "dialog"].contains($0["kind"] as? String ?? "") }
                    failure.description += surfaceSentence(changes.opened, changes.closed)
                        + (sheet ? " A sheet or dialog that opened this way usually means \(action) happened; check that it is the one expected." : "")
                    failure.details.merge(["opened": changes.opened, "closed": changes.closed]) { $1 }
                }
            }
            if shouldObserveForeground, let target = requestedApp {
                let foreground = backgroundAXForegroundNote(original: originalForeground, target: target)
                failure.description += foreground.note
                failure.details.merge(foreground.evidence.fields) { $1 }
            }
            throw failure
        }
        // The read-back can fail, as when a state did not change; what opened and closed is reported either way.
        let outcome = Result { try checkAXAction(action: action, ref: ref, refName: refName, name: name, target: target, value: value, asked: asked, numberBefore: numberBefore) }
        let changes: (opened: [[String: Any]], closed: [[String: Any]]) =
            surfacesBefore.map { waitForSurfaceChanges(ref: ref, action: action, before: $0) } ?? ([], [])
        let foreground: (note: String, evidence: ForegroundObservation)?
        if shouldObserveForeground, let target = requestedApp {
            foreground = backgroundAXForegroundNote(original: originalForeground, target: target)
        } else {
            foreground = nil
        }
        switch outcome {
        case .success(var result):
            result.opened = changes.opened
            result.closed = changes.closed
            result.foreground = foreground?.evidence
            result.message += surfaceSentence(changes.opened, changes.closed) + (foreground?.note ?? "")
            return result
        case .failure(let error):
            guard var failure = error as? ToolFailure else {
                if let foreground {
                    var wrapped = ToolFailure("\(error)\(foreground.note)", .outcomeUnknown, delivered: true)
                    wrapped.details.merge(foreground.evidence.fields) { $1 }
                    throw wrapped
                }
                throw error
            }
            if !changes.opened.isEmpty || !changes.closed.isEmpty {
                // Appended in place, so the failure keeps whether the action was delivered.
                failure.description += surfaceSentence(changes.opened, changes.closed)
                failure.details.merge(["opened": changes.opened, "closed": changes.closed]) { $1 }
            }
            failure.description += foreground?.note ?? ""
            if let foreground { failure.details.merge(foreground.evidence.fields) { $1 } }
            throw failure
        }
    }

    // What opened and closed after an action. Menus and sheets can take a moment to appear, so actions that
    // open them are watched a little longer, and a chosen menu item flashes before its menu closes.
    private func waitForSurfaceChanges(ref: AXRef, action: String, before: [Surface]) -> (opened: [[String: Any]], closed: [[String: Any]]) {
        let checks = ref.role == "AXMenuItem" ? 11 : ["press", "show_menu", "confirm", "cancel"].contains(action) ? 4 : 1
        for attempt in 0..<checks {
            if attempt > 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            guard let after = surfaces(ref.pid, near: ref.element) else { break }
            // Compared as sets, since windows can change order without anything opening or closing.
            let opened = after.contains { item in !before.contains { CFEqual($0.element, item.element) } }
            let closed = before.contains { item in !after.contains { CFEqual($0.element, item.element) } }
            if opened || closed { return surfaceChanges(before: before, after: after, owner: refs.owner(ref.pid)) }
        }
        return ([], [])
    }

    // Reads the element back after mac_ax_action sent action, and says what it found.
    private func checkAXAction(action: String, ref: AXRef, refName: String, name: String, target: (attribute: String, value: Bool)?,
                               value: String?, asked: Double?, numberBefore: Double?) throws -> AXActionOutcome {
        if let target, !settles({ boolState(ref.element, target.attribute) == target.value }) {
            throw ToolFailure("\(name) accepted \(action) for ref \(refName), but the element did not change state, so it may not have been applied. Call mac_ui_tree to check.", .outcomeUnknown, delivered: true)
        }
        let sent = "Sent \(action) to \(ref.role) ref \(refName) in \(name)"
        if let target {
            return AXActionOutcome(message: "\(sent); it is now in that state.", delivered: true, checked: target.attribute, verified: true)
        }
        switch action {
        case "set_value":
            // Some fields, such as many on web pages, accept a value without taking it.
            let shown = attribute(ref.element, kAXValueAttribute as CFString)
            if let text = shown as? String {
                guard text.replacingOccurrences(of: "\r\n", with: "\n") == value!.replacingOccurrences(of: "\r\n", with: "\n") else {
                    throw ToolFailure("\(name) accepted set_value for ref \(refName), but the field does not show the new text, so it may not have been applied. Call mac_ui_tree to check, or use mac_type_text.", .outcomeUnknown, delivered: true)
                }
                return AXActionOutcome(message: "\(sent); the field shows the new text.", delivered: true, checked: kAXValueAttribute, verified: true)
            }
            // A slider or stepper can round a number to its step, so a different number is not a contradiction.
            if let asked, numberValue(ref.element) == asked {
                return AXActionOutcome(message: "\(sent); it shows the new value.", delivered: true, checked: kAXValueAttribute, verified: true)
            }
            return AXActionOutcome(message: "\(sent), but its value could not be compared with the one asked for, as when a slider rounds it. Call mac_ui_tree to check.",
                                   delivered: true, checked: nil, verified: false)
        case "focus":
            if !settles({ boolState(ref.element, kAXFocusedAttribute) == true }) {
                // Some web and custom elements take focus without reporting it.
                guard boolState(ref.element, kAXFocusedAttribute) == false else {
                    return AXActionOutcome(message: "\(sent), but it does not report whether it has focus. Call mac_ui_tree to check.",
                                           delivered: true, checked: nil, verified: false)
                }
                throw ToolFailure("\(name) accepted focus for ref \(refName), but the element does not report focus, so it may not have been applied. Call mac_ui_tree to check.", .outcomeUnknown, delivered: true)
            }
            return AXActionOutcome(message: "\(sent); it now has focus in \(name).", delivered: true, checked: kAXFocusedAttribute, verified: true)
        case "increment", "decrement":
            // An element at its limit does not change, so an unchanged value is not a contradiction.
            if let before = numberBefore, settles({ numberValue(ref.element).map { action == "increment" ? $0 > before : $0 < before } ?? false }) {
                return AXActionOutcome(message: "\(sent); its value \(action == "increment" ? "went up" : "went down").", delivered: true, checked: kAXValueAttribute, verified: true)
            }
            return AXActionOutcome(message: "\(sent), but its value did not change as expected; it may be at its limit. Call mac_ui_tree to check.",
                                   delivered: true, checked: nil, verified: false)
        default:
            // press, show_menu, confirm, cancel, raise, and scroll_to_visible leave no state on the element to read.
            return AXActionOutcome(message: "\(sent). \(action) leaves no state on the element to check, so call mac_ui_tree to see the result.",
                                   delivered: true, checked: nil, verified: false)
        }
    }

    // The element's value as a number, such as a slider's or stepper's, or nil when it is not one. A checkbox's
    // or switch's true or false also arrives as a number, but is not one here.
    private func numberValue(_ element: AXUIElement) -> Double? {
        guard let value = attribute(element, kAXValueAttribute as CFString), CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return (value as? NSNumber)?.doubleValue
    }

    // A finite decimal number, such as 5 or -0.5; not nan, inf, or a hexadecimal number, which Double accepts.
    private func parseNumber(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }),
              let number = Double(trimmed), number.isFinite else { return nil }
        return number
    }
}

// Where to grant the permissions. macOS gives them to the process that is responsible for this server: the
// terminal app for a command-line client, or this server itself when a desktop app such as Claude starts
// it on its own behalf. macOS 27.3 moved UI-automation apps into System & App Protection Override.
enum PermissionHint {
    static var accessibilityPane: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        if version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3) {
            return "System & App Protection Override"
        }
        return version.majorVersion >= 27 ? "Device Control and Data Access" : "Accessibility"
    }
    static let grantee = "Turn it on for MacControlHelper when Claude Desktop or another desktop app runs this server, or for your terminal app when a command-line client does"
    static var accessibility: String {
        "\(grantee), in System Settings > Privacy & Security > \(accessibilityPane). Then quit and reopen that app."
    }
    static let screenRecording = "\(grantee), in System Settings > Privacy & Security > Screen & System Audio Recording. Then quit and reopen that app."
}

// Enumerating shareable content can succeed without Screen Recording permission. Request access through
// the actual screenshot operation, but keep only a one-pixel image long enough to verify the result.
private func requestScreenRecordingAccessWithScreenCaptureKit() async -> Bool {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { return false }
        let promptWindows = OperationPromptWindowPolicy.excludedWindows(from: content.windows) {
            $0.owningApplication?.bundleIdentifier
        }
        let configuration = SCStreamConfiguration()
        configuration.width = 1
        configuration.height = 1
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: promptWindows), configuration: configuration)
        return image.width > 0 && image.height > 0 && CGPreflightScreenCaptureAccess()
    } catch {
        return false
    }
}

private func startScreenRecordingAccessProbe() -> Task<Bool, Never> {
    return Task.detached {
        await requestScreenRecordingAccessWithScreenCaptureKit()
    }
}

@main
private enum Main {
    private static var shutdownSignalSources: [DispatchSourceSignal] = []

    // Only the packaged helper owns this bundle ID. Source and command-line builds must leave
    // Screen Recording attributed to the app that launched them, usually the user's terminal.
    private static var isMacControlHelperApp: Bool {
        let bundle = Bundle.main
        return bundle.bundleURL.pathExtension == "app"
            && bundle.bundleIdentifier == "tw.com.eaman.MacControl.control"
    }

    private static func requestScreenRecordingAccess() async {
        // This public Core Graphics request identifies the signed app as the requester. The tiny capture
        // verifies that ScreenCaptureKit can read a display after the user responds.
        _ = CGRequestScreenCaptureAccess()
        _ = await startScreenRecordingAccessProbe().value
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        // MacControl.app starts the helper app with these through Launch Services, so macOS treats the
        // helper as responsible for itself, as it is when a desktop client runs it.
        case "--request-permissions":
            // Ask for Accessibility and Screen Recording as the installed Helper; macOS still requires the user
            // to approve the requests and may require manually adding the app in System Settings.
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            await requestScreenRecordingAccess()
        case "--request-screen-recording":
            // Used by MacControl's explicit Screen Recording action; do not request Accessibility here.
            await requestScreenRecordingAccess()
        case "--check-permissions":
            guard arguments.count == 2 else { exit(2) }
            let result = ["accessibility": AXIsProcessTrusted(), "screen_recording": CGPreflightScreenCaptureAccess()]
            guard let data = try? JSONSerialization.data(withJSONObject: result),
                  (try? data.write(to: URL(fileURLWithPath: arguments[1]), options: .atomic)) != nil else { exit(1) }
        case "--restore-agent-displays":
            let restored = MacControlServer().restoreAgentDisplayWindows(localRecoveryConfirmed: true)
            exit(restored ? 0 : 1)
        default:
            OperationPromptPresenter.shared.startRegistrationReaper()
            // Recover an interrupted keep-alive before any screenshot request can fail on an occluded window.
            _ = WindowOcclusionKeepAlive.shared.recoverAbandonedState()
            // Ask on normal MCP startup so a desktop client can use screen tools immediately.
            if isMacControlHelperApp, !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
                _ = startScreenRecordingAccessProbe()
            }
            // A client that quits closes standard input or sends one of these signals. Either way the running
            // recording is stopped rather than left to run on.
            // A write to a client that has gone fails instead of ending the server before it can stop it.
            signal(SIGPIPE, SIG_IGN)
            let server = MacControlServer()
            for number in [SIGTERM, SIGINT, SIGHUP] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
                source.setEventHandler {
                    stopRunningRecording()
                    WindowOcclusionKeepAlive.shared.releaseAll()
                    server.retireOperationPromptForExit()
                    server.restoreParkedAgentWindowsOnSessionEnd()
                    signal(number, SIG_DFL)
                    raise(number)
                }
                shutdownSignalSources.append(source)
                source.resume()
            }
            server.serve()
            server.retireOperationPromptForExit()
            server.restoreParkedAgentWindowsOnSessionEnd()
            let pid = runningRecordingPID
            stopRunningRecording()
            // Gives screencapture a moment to finish the file, which it keeps.
            let deadline = Date().addingTimeInterval(3)
            while pid > 0, kill(pid, 0) == 0, Date() < deadline { usleep(50_000) }
        }
    }
}

private extension AgentDisplayRect {
    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y),
                  width: Double(rect.size.width), height: Double(rect.size.height))
    }
}

private func agentDisplayDisplayUUID(_ displayID: CGDirectDisplayID) -> String? {
    guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
    return CFUUIDCreateString(kCFAllocatorDefault, uuid.takeRetainedValue()) as String
}
