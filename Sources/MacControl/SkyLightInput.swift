import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Pure policy gates for the deliberately small SkyLight input surface.
enum SkyLightInputPolicy {
    static func clickCount(for action: String) -> Int? {
        switch action {
        case "click": return 1
        case "double_click": return 2
        default: return nil
        }
    }

    /// Sky keyboard input is limited to ordinary editing keys. Menu shortcuts and other chords
    /// stay on the existing explicit AX/process-key paths.
    static func supportsEditingKey(_ key: String, modifiers: [String]) -> Bool {
        guard modifiers.allSatisfy({ $0 == "shift" }) else { return false }
        if key.count == 1 { return true }
        return ["backspace", "delete", "left", "right", "up", "down", "home", "end",
                "enter", "return", "tab", "space"].contains(key)
    }

    /// Reject known system authentication processes. App-owned secure controls are detected from AX role/subrole.
    static func isProtectedAuthenticationTarget(bundleIdentifier: String?) -> Bool {
        let protectedBundleIDs: Set<String> = [
            "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.AuthorizationUI",
            "com.apple.AuthenticationServicesUI", "com.apple.AppleCredentialManagerUI",
            "com.apple.CoreServicesUIAgent", "com.apple.authorizationhost"
        ]
        return bundleIdentifier.map(protectedBundleIDs.contains) ?? false
    }

    static func isProtectedAXRole(role: String, subrole: String?) -> Bool {
        let protectedRoles: Set<String> = ["AXSecureTextField", "AXSystemDialog", "AXAuthenticationDialog", "AXAuthorizationDialog"]
        let protectedSubroles: Set<String> = ["AXSecureTextField", "AXSystemDialog", "AXAuthenticationDialog", "AXAuthorizationDialog"]
        return protectedRoles.contains(role) || subrole.map(protectedSubroles.contains) == true
    }
}

struct SkyLightInputCapability: Equatable {
    let missingSymbols: [String]

    var isAvailable: Bool { missingSymbols.isEmpty }

    var unavailableReason: String {
        missingSymbols.isEmpty ? "available" : "missing private SkyLight symbols: \(missingSymbols.joined(separator: ", "))"
    }
}

struct SkyLightTargetFocus {
    fileprivate let processSerialNumber: [UInt8]
    let pid: pid_t
    let windowID: CGWindowID
}

/// The event fields and PSN records follow the permitted Open Computer Use 717c75f and yabai
/// implementations. Preserve applicable MIT notices when redistributing derived implementation details.
/// The undocumented ABI is isolated here and resolved at runtime. The private post path is per-PID;
/// it never posts to a system event tap or changes the physical pointer.
final class SkyLightInputSPI {
    static let shared = SkyLightInputSPI()

    private static let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let applicationServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"

    private typealias PostToPID = @convention(c) (pid_t, UnsafeMutableRawPointer?) -> Void
    private typealias SetIntegerField = @convention(c) (UnsafeMutableRawPointer?, UInt32, Int64) -> Void
    private typealias SetWindowLocation = @convention(c) (UnsafeMutableRawPointer?, Double, Double) -> Void
    private typealias PostEventRecord = @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt8>?) -> Int32
    private typealias GetProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer?) -> Int32
    private typealias PreflightPostEventAccess = @convention(c) () -> Bool

    private let skyLightHandle: UnsafeMutableRawPointer?
    private let applicationServicesHandle: UnsafeMutableRawPointer?
    private let coreGraphicsHandle: UnsafeMutableRawPointer?
    private let postToPIDFunction: PostToPID?
    private let setIntegerFieldFunction: SetIntegerField?
    private let setWindowLocationFunction: SetWindowLocation?
    private let postEventRecordFunction: PostEventRecord?
    private let getProcessForPIDFunction: GetProcessForPID?
    private let preflightPostEventAccessFunction: PreflightPostEventAccess?

    let mouseCapability: SkyLightInputCapability
    let keyboardCapability: SkyLightInputCapability

    private init() {
        let skyLight = dlopen(Self.skyLightPath, RTLD_LAZY | RTLD_LOCAL)
        let applicationServices = dlopen(Self.applicationServicesPath, RTLD_LAZY | RTLD_LOCAL)
        let coreGraphics = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL)
        skyLightHandle = skyLight
        applicationServicesHandle = applicationServices
        coreGraphicsHandle = coreGraphics

        postToPIDFunction = Self.resolve(handle: skyLight, symbol: "SLEventPostToPid")
        setIntegerFieldFunction = Self.resolve(handle: skyLight, symbol: "SLEventSetIntegerValueField")
        setWindowLocationFunction = Self.resolve(handle: skyLight, symbol: "CGEventSetWindowLocation")
        postEventRecordFunction = Self.resolve(handle: skyLight, symbol: "SLPSPostEventRecordTo")
        getProcessForPIDFunction = Self.resolve(handle: applicationServices, symbol: "GetProcessForPID")
        preflightPostEventAccessFunction = Self.resolve(handle: coreGraphics, symbol: "CGPreflightPostEventAccess")

        var mouseMissing: [String] = []
        if postToPIDFunction == nil { mouseMissing.append("SLEventPostToPid") }
        if setIntegerFieldFunction == nil { mouseMissing.append("SLEventSetIntegerValueField") }
        if setWindowLocationFunction == nil { mouseMissing.append("CGEventSetWindowLocation") }
        if postEventRecordFunction == nil { mouseMissing.append("SLPSPostEventRecordTo") }
        if getProcessForPIDFunction == nil { mouseMissing.append("GetProcessForPID") }
        if preflightPostEventAccessFunction == nil { mouseMissing.append("CGPreflightPostEventAccess") }
        mouseCapability = SkyLightInputCapability(missingSymbols: mouseMissing)

        var keyboardMissing: [String] = []
        if postEventRecordFunction == nil { keyboardMissing.append("SLPSPostEventRecordTo") }
        if getProcessForPIDFunction == nil { keyboardMissing.append("GetProcessForPID") }
        if preflightPostEventAccessFunction == nil { keyboardMissing.append("CGPreflightPostEventAccess") }
        keyboardCapability = SkyLightInputCapability(missingSymbols: keyboardMissing)
    }

    func makeTargetFocus(pid: pid_t, windowID: CGWindowID) throws -> SkyLightTargetFocus {
        try requireKeyboardCapability()
        try requirePostEventAccess()
        guard let getProcessForPIDFunction else { throw unavailableKeyboard() }
        var psn = [UInt8](repeating: 0, count: 8)
        let status = psn.withUnsafeMutableBytes { bytes in
            getProcessForPIDFunction(pid, bytes.baseAddress)
        }
        guard status == 0 else {
            throw ToolFailure("SkyLight could not resolve the named app process for temporary window focus; no input was sent.", .unsupported)
        }
        return SkyLightTargetFocus(processSerialNumber: psn, pid: pid, windowID: windowID)
    }

    func beginTargetFocus(_ focus: SkyLightTargetFocus) throws {
        try requireKeyboardCapability()
        try requirePostEventAccess()
        try postActivation(focus, focused: true)
        usleep(10_000)
    }

    func makeTargetWindowKey(_ focus: SkyLightTargetFocus) throws {
        try requireKeyboardCapability()
        try requirePostEventAccess()
        guard let postEventRecordFunction else { throw unavailableKeyboard() }
        for eventKind: UInt8 in [0x01, 0x02] {
            var record = [UInt8](repeating: 0, count: 0xF8)
            record[0x04] = 0xF8
            record[0x08] = eventKind
            record[0x3A] = 0x10
            writeWindowID(focus.windowID, into: &record)
            for index in 0x20..<0x30 { record[index] = 0xFF }
            let status = postRecord(record, to: focus.processSerialNumber, using: postEventRecordFunction)
            guard status == 0 else {
                throw ToolFailure("SkyLight could not set the named window as the target app's temporary key window; no input was sent.", .unsupported)
            }
        }
    }

    func restoreTargetFocus(_ focus: SkyLightTargetFocus) throws {
        try requireKeyboardCapability()
        try requirePostEventAccess()
        try postActivation(focus, focused: false)
        usleep(10_000)
    }

    func makeMouseEvent(type: CGEventType, pid: pid_t, windowID: CGWindowID,
                        screenPoint: CGPoint, windowPoint: CGPoint, clickState: Int64,
                        clickGroupID: Int64) throws -> CGEvent {
        guard mouseCapability.isAvailable,
              let setIntegerFieldFunction, let setWindowLocationFunction else {
            throw unavailableMouse()
        }
        try requirePostEventAccess()
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: screenPoint, mouseButton: .left) else {
            throw ToolFailure("Could not construct the SkyLight window-targeted mouse event; no input was sent.", .internalError)
        }
        // Private WindowServer fields are required to route this event to the selected window.
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 0, 3) // gesture phase
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 1, clickState)
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 3, 0) // left button
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 7, 3) // mouse event subtype
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 40, Int64(pid))
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 51, Int64(windowID))
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 58, clickGroupID)
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 91, Int64(windowID))
        setIntegerFieldFunction(Unmanaged.passUnretained(event).toOpaque(), 92, Int64(windowID))
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        setWindowLocationFunction(Unmanaged.passUnretained(event).toOpaque(), Double(windowPoint.x), Double(windowPoint.y))
        return event
    }

    func postMouseEvent(_ event: CGEvent, to pid: pid_t) throws {
        guard mouseCapability.isAvailable, let postToPIDFunction else { throw unavailableMouse() }
        postToPIDFunction(pid, Unmanaged.passUnretained(event).toOpaque())
    }

    func requirePostEventAccess() throws {
        guard let preflightPostEventAccessFunction else {
            throw ToolFailure("macOS event-post authorization could not be checked; SkyLight input is disabled.", .permissionDenied)
        }
        guard preflightPostEventAccessFunction() else {
            throw ToolFailure("macOS has not granted permission to post input events; SkyLight input sent nothing.", .permissionDenied)
        }
    }

    private func postActivation(_ focus: SkyLightTargetFocus, focused: Bool) throws {
        try requireKeyboardCapability()
        guard let postEventRecordFunction else { throw unavailableKeyboard() }
        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = 0x0D
        writeWindowID(focus.windowID, into: &record)
        record[0x8A] = focused ? 0x01 : 0x02
        let status = postRecord(record, to: focus.processSerialNumber, using: postEventRecordFunction)
        guard status == 0 else {
            throw ToolFailure("SkyLight could not change only the target app's temporary active-window state; no user input was sent.", .unsupported)
        }
    }

    private func postRecord(_ record: [UInt8], to psn: [UInt8],
                            using function: PostEventRecord) -> Int32 {
        psn.withUnsafeBytes { psnBytes in
            record.withUnsafeBufferPointer { recordBytes in
                function(psnBytes.baseAddress, recordBytes.baseAddress)
            }
        }
    }

    private func writeWindowID(_ windowID: CGWindowID, into record: inout [UInt8]) {
        record[0x3C] = UInt8(truncatingIfNeeded: windowID)
        record[0x3D] = UInt8(truncatingIfNeeded: windowID >> 8)
        record[0x3E] = UInt8(truncatingIfNeeded: windowID >> 16)
        record[0x3F] = UInt8(truncatingIfNeeded: windowID >> 24)
    }

    private func requireKeyboardCapability() throws {
        guard keyboardCapability.isAvailable else { throw unavailableKeyboard() }
    }

    private func unavailableKeyboard() -> ToolFailure {
        ToolFailure("key_method=sky_key is unavailable: \(keyboardCapability.unavailableReason); no key was sent.", .unsupported)
    }

    private func unavailableMouse() -> ToolFailure {
        ToolFailure("method=sky_click is unavailable: \(mouseCapability.unavailableReason); no mouse event was sent.", .unsupported)
    }

    private static func resolve<T>(handle: UnsafeMutableRawPointer?, symbol: String) -> T? {
        guard let handle, let pointer = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}
