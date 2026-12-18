import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ObjectiveC.runtime

enum BrowserBridgeRegistrationEvidence: String {
    case unknown
    case noPeerRegistered = "no_peer_registered"
    case peerRegisteredUnverified = "peer_registered_unverified"

    static func fromOwnerSnapshot(ownerAvailable: Bool,
                                  setupSucceeded: Bool,
                                  snapshotLockAcquired: Bool,
                                  chromePeerRegistered: Bool,
                                  firefoxPeerRegistered: Bool,
                                  safariSnapshotLockAcquired: Bool = false,
                                  safariSetupAvailable: Bool = false,
                                  safariPollerCount: Int? = nil) -> [String: BrowserBridgeRegistrationEvidence] {
        guard ownerAvailable, setupSucceeded, snapshotLockAcquired else {
            return ["chrome": .unknown, "firefox": .unknown, "safari": .unknown]
        }
        let safariEvidence: BrowserBridgeRegistrationEvidence
        if safariSnapshotLockAcquired, safariSetupAvailable,
           let safariPollerCount, safariPollerCount >= 0 {
            safariEvidence = safariPollerCount > 0 ? .peerRegisteredUnverified : .noPeerRegistered
        } else {
            safariEvidence = .unknown
        }
        return [
            "chrome": chromePeerRegistered ? .peerRegisteredUnverified : .noPeerRegistered,
            "firefox": firefoxPeerRegistered ? .peerRegisteredUnverified : .noPeerRegistered,
            "safari": safariEvidence
        ]
    }
}

enum BrowserBridgeLivenessEvidence: String, Equatable {
    case notProbed = "extension_connection_not_probed"
    case responding = "none"
    case noConnectedPeer = "no_connected_peer"
    case probeTimedOut = "probe_timed_out"
    case probePending = "probe_pending"
    case bridgeBusy = "bridge_busy"
    case invalidResponse = "invalid_probe_response"
    case unavailable = "probe_unavailable"

    var connectionStatus: String {
        self == .responding ? "responding" : "unknown"
    }

    var errorCode: String { rawValue }
}

enum BrowserDiagnosticsProbeGate {
    static func collect(probeOptInValue: Any?,
                        probe: () throws -> [String: BrowserBridgeLivenessEvidence]) rethrows
        -> [String: BrowserBridgeLivenessEvidence] {
        guard let value = probeOptInValue as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID(), value.boolValue else { return [:] }
        let evidence = try probe()
        return ["chrome": evidence["chrome"] ?? .unavailable,
                "firefox": evidence["firefox"] ?? .unavailable]
    }
}

struct InstalledHelperVersionReport {
    let status: String
    let version: String?
    let matchesRuntime: Bool?
    let errorCode: String

    var dictionary: [String: Any] {
        [
            "status": status,
            "version": version.map { $0 as Any } ?? NSNull(),
            "matches_runtime": matchesRuntime.map { $0 as Any } ?? NSNull(),
            "error_code": errorCode
        ]
    }

    static let unknownIdentity = InstalledHelperVersionReport(
        status: "unknown", version: nil, matchesRuntime: nil,
        errorCode: "installed_helper_identity_not_verified")
}

/// Identifies the installed Helper using only the current process's bundle metadata and a lexical path.
enum InstalledHelperVersionResolver {
    static let expectedBundleIdentifier = "tw.com.eaman.MacControl.control"
    private static let installedBundleRelativePath =
        "Library/Application Support/MacControl/MacControlHelper.app"

    static func resolve(bundleIdentifier: String?,
                        bundlePath: String?,
                        bundleVersion: @autoclosure () -> String?,
                        homeDirectoryPath: String,
                        runtimeVersion: String?) -> InstalledHelperVersionReport {
        guard let expectedBundlePath = installedBundlePath(homeDirectoryPath: homeDirectoryPath),
              bundleIdentifier == expectedBundleIdentifier,
              bundlePath == expectedBundlePath else {
            return .unknownIdentity
        }

        guard let bundleVersion = bundleVersion(),
              let safeBundleVersion = diagnosticSafeVersion(bundleVersion) else {
            return InstalledHelperVersionReport(
                status: "unknown", version: nil, matchesRuntime: nil,
                errorCode: "installed_helper_version_invalid")
        }

        let matchesRuntime = diagnosticSafeVersion(runtimeVersion).map { safeBundleVersion == $0 }
        return InstalledHelperVersionReport(
            status: "verified", version: safeBundleVersion,
            matchesRuntime: matchesRuntime, errorCode: "none")
    }

    static func installedBundlePath(homeDirectoryPath: String) -> String? {
        guard homeDirectoryPath.hasPrefix("/"), !homeDirectoryPath.contains("\0") else { return nil }
        let normalizedHomePath = URL(fileURLWithPath: homeDirectoryPath, isDirectory: true)
            .standardizedFileURL.path
        guard normalizedHomePath.hasPrefix("/") else { return nil }
        let prefix = normalizedHomePath == "/" ? "" : normalizedHomePath
        return "\(prefix)/\(installedBundleRelativePath)"
    }
}

private func diagnosticSafeVersion(_ value: String?) -> String? {
    guard let value, value.count <= 40,
          value.range(of: #"^[0-9]+(?:\.[0-9]+){0,3}(?:[-+][A-Za-z0-9.]+)?$"#,
                      options: .regularExpression) != nil else { return nil }
    return value
}

struct VirtualDisplayRuntimeMethodSignature: Equatable {
    let returnTypeEncoding: String
    let argumentTypeEncodings: [String]
}

// The universal macOS target encodes Objective-C BOOL differently by architecture.
#if arch(arm64)
private let virtualDisplayBOOLReturnEncoding = "B"
#else
private let virtualDisplayBOOLReturnEncoding = "c"
#endif

enum VirtualDisplayMethodSignatureCompatibility: String {
    case notChecked = "not_checked"
    case allMatch = "all_match"
    case mismatch

    static let requiredClassNames = [
        "CGVirtualDisplayDescriptor",
        "CGVirtualDisplay",
        "CGVirtualDisplaySettings",
        "CGVirtualDisplayMode"
    ]

    // These are the macOS 64-bit Objective-C encodings of the exact cast types used by
    // AgentDisplayPrivateAPI.m. The leading `@` and `:` entries are self and _cmd.
    static let requiredMethodSignatures: [(className: String, selectorName: String,
                                           signature: VirtualDisplayRuntimeMethodSignature)] = [
        ("CGVirtualDisplayDescriptor", "init", .init(returnTypeEncoding: "@", argumentTypeEncodings: ["@", ":"])),
        ("CGVirtualDisplayDescriptor", "setQueue:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "@"])),
        ("CGVirtualDisplayDescriptor", "setName:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "@"])),
        ("CGVirtualDisplayDescriptor", "setMaxPixelsWide:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "I"])),
        ("CGVirtualDisplayDescriptor", "setMaxPixelsHigh:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "I"])),
        ("CGVirtualDisplayDescriptor", "setSizeInMillimeters:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "{CGSize=dd}"])),
        ("CGVirtualDisplayDescriptor", "setVendorID:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "I"])),
        ("CGVirtualDisplayDescriptor", "setProductID:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "I"])),
        ("CGVirtualDisplayDescriptor", "setSerialNum:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "I"])),
        ("CGVirtualDisplay", "initWithDescriptor:", .init(returnTypeEncoding: "@", argumentTypeEncodings: ["@", ":", "@"])),
        ("CGVirtualDisplay", "applySettings:", .init(returnTypeEncoding: virtualDisplayBOOLReturnEncoding, argumentTypeEncodings: ["@", ":", "@"])),
        ("CGVirtualDisplay", "displayID", .init(returnTypeEncoding: "I", argumentTypeEncodings: ["@", ":"])),
        ("CGVirtualDisplaySettings", "init", .init(returnTypeEncoding: "@", argumentTypeEncodings: ["@", ":"])),
        ("CGVirtualDisplaySettings", "setModes:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "@"])),
        ("CGVirtualDisplaySettings", "setHiDPI:", .init(returnTypeEncoding: "v", argumentTypeEncodings: ["@", ":", "I"])),
        ("CGVirtualDisplayMode", "initWithWidth:height:refreshRate:",
         .init(returnTypeEncoding: "@", argumentTypeEncodings: ["@", ":", "I", "I", "d"]))
    ]

    static func evaluate(classPresence: [String: Bool],
                         signatureLookup: ((String, String) -> VirtualDisplayRuntimeMethodSignature?)?)
        -> VirtualDisplayMethodSignatureCompatibility {
        guard let signatureLookup,
              requiredClassNames.allSatisfy({ classPresence[$0] == true }) else { return .notChecked }

        for required in requiredMethodSignatures {
            guard signatureLookup(required.className, required.selectorName) == required.signature else {
                return .mismatch
            }
        }
        return .allMatch
    }
}

/// A read-only, privacy-bounded report of capabilities that can be checked without prompting or acting on an app.
enum CapabilityDiagnostics {
    private static let screenCaptureKitFramework =
        "/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit"

    static func currentReport(runtimeVersion: String,
                              skyLightCaptureLoadable: Bool,
                              browserBridgeEvidence: [String: BrowserBridgeRegistrationEvidence] = [:],
                              browserLivenessEvidence: [String: BrowserBridgeLivenessEvidence] = [:]) -> [String: Any] {
        let mainBundle = Bundle.main
        let installedHelper = InstalledHelperVersionResolver.resolve(
            bundleIdentifier: mainBundle.bundleIdentifier,
            bundlePath: mainBundle.bundlePath,
            bundleVersion: mainBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path,
            runtimeVersion: runtimeVersion)
        return makeReport(
            runtimeVersion: runtimeVersion,
            accessibilityGranted: AXIsProcessTrusted(),
            screenRecordingGranted: CGPreflightScreenCaptureAccess(),
            screenCaptureKitLoadable: screenCaptureKitRuntimeLoadable(),
            skyLightCaptureLoadable: skyLightCaptureLoadable,
            browserBridgeEvidence: browserBridgeEvidence,
            browserLivenessEvidence: browserLivenessEvidence,
            installedHelper: installedHelper,
            virtualDisplayMethodSignature: runtimeVirtualDisplayMethodSignature
        )
    }

    /// The pure report builder keeps the exported field set testable and prevents probes from leaking details.
    static func makeReport(runtimeVersion: String,
                           accessibilityGranted: Bool,
                           screenRecordingGranted: Bool,
                           screenCaptureKitLoadable: Bool,
                           skyLightCaptureLoadable: Bool,
                           browserBridgeEvidence: [String: BrowserBridgeRegistrationEvidence] = [:],
                           browserLivenessEvidence: [String: BrowserBridgeLivenessEvidence] = [:],
                           installedHelper: InstalledHelperVersionReport = .unknownIdentity,
                           virtualDisplayClassExists: (String) -> Bool = { NSClassFromString($0) != nil },
                           virtualDisplayMethodSignature: ((String, String) -> VirtualDisplayRuntimeMethodSignature?)? = nil)
        -> [String: Any] {
        let safeRuntimeVersion = diagnosticSafeVersion(runtimeVersion)
        let virtualDisplayClassPresence = Dictionary(uniqueKeysWithValues:
            VirtualDisplayMethodSignatureCompatibility.requiredClassNames.map {
                ($0, virtualDisplayClassExists($0))
            })
        let virtualDisplayClassesAvailable = VirtualDisplayMethodSignatureCompatibility.requiredClassNames
            .allSatisfy { virtualDisplayClassPresence[$0] == true }
        let virtualDisplaySignatures = VirtualDisplayMethodSignatureCompatibility.evaluate(
            classPresence: virtualDisplayClassPresence,
            signatureLookup: virtualDisplayMethodSignature)

        func bridgeReport(_ browser: String) -> [String: Any] {
            let registrationEvidence = browserBridgeEvidence[browser, default: .unknown]
            let livenessEvidence = browser == "safari"
                ? BrowserBridgeLivenessEvidence.notProbed
                : browserLivenessEvidence[browser, default: .notProbed]
            return ["server_component_status": "included",
                    "extension_connection_status": livenessEvidence.connectionStatus,
                    "in_memory_registration_evidence": registrationEvidence.rawValue,
                    "error_code": livenessEvidence.errorCode]
        }

        func captureReport(loadable: Bool, unavailableCode: String) -> [String: Any] {
            ["component_status": "included",
             "runtime_loadability": loadable ? "available" : "unavailable",
             "test_status": "not_tested",
             "error_code": loadable ? NSNull() : unavailableCode]
        }

        return [
            "schema_version": 1,
            "runtime": ["version": safeRuntimeVersion ?? "unknown"],
            "installed_helper": installedHelper.dictionary,
            "permissions": [
                "accessibility": accessibilityGranted ? "granted" : "not_granted",
                "screen_recording": screenRecordingGranted ? "granted" : "not_granted"
            ],
            "browser_bridges": [
                "chrome": bridgeReport("chrome"),
                "firefox": bridgeReport("firefox"),
                "safari": bridgeReport("safari")
            ],
            "capture_methods": [
                "screen_capture_kit": captureReport(
                    loadable: screenCaptureKitLoadable,
                    unavailableCode: "framework_not_loadable"),
                "skylight_window": captureReport(
                    loadable: skyLightCaptureLoadable,
                    unavailableCode: "private_symbols_unavailable")
            ],
            "virtual_display": virtualDisplayReport(
                classesAvailable: virtualDisplayClassesAvailable,
                methodSignatures: virtualDisplaySignatures),
            "client_approval": [
                "status": "unknown",
                "error_code": "client_approval_state_not_exposed"
            ],
            "app_verifications": [
                "status": "unknown",
                "verified_count": NSNull(),
                "error_code": "no_persisted_app_results"
            ]
        ]
    }

    private static func virtualDisplayReport(classesAvailable: Bool,
                                             methodSignatures: VirtualDisplayMethodSignatureCompatibility) -> [String: Any] {
        let errorCode: String
        if !classesAvailable {
            errorCode = "required_runtime_class_unavailable"
        } else if methodSignatures == .mismatch {
            errorCode = "required_runtime_method_signature_mismatch"
        } else {
            errorCode = "none"
        }
        return [
            "runtime_class_presence": classesAvailable ? "all_present" : "one_or_more_missing",
            "method_signature_compatibility": methodSignatures.rawValue,
            "evidence_scope": "class_and_method_metadata",
            "implementation_status": "path_present_unverified",
            "test_status": "not_tested",
            "error_code": errorCode
        ]
    }

    private static func runtimeVirtualDisplayMethodSignature(
        className: String,
        selectorName: String
    ) -> VirtualDisplayRuntimeMethodSignature? {
        guard let cls = NSClassFromString(className),
              let method = class_getInstanceMethod(cls, NSSelectorFromString(selectorName)) else { return nil }

        let argumentCount = Int(method_getNumberOfArguments(method))
        guard (2...5).contains(argumentCount) else { return nil }
        let returnType = method_copyReturnType(method)
        defer { free(returnType) }
        let returnEncoding = String(cString: returnType)

        var argumentEncodings: [String] = []
        argumentEncodings.reserveCapacity(argumentCount)
        for argumentIndex in 0..<argumentCount {
            guard let argumentType = method_copyArgumentType(method, UInt32(argumentIndex)) else { return nil }
            argumentEncodings.append(String(cString: argumentType))
            free(argumentType)
        }
        return VirtualDisplayRuntimeMethodSignature(
            returnTypeEncoding: returnEncoding,
            argumentTypeEncodings: argumentEncodings)
    }

    private static func screenCaptureKitRuntimeLoadable() -> Bool {
        guard let handle = dlopen(screenCaptureKitFramework, RTLD_LAZY | RTLD_LOCAL) else { return false }
        dlclose(handle)
        return true
    }
}

enum CurtainTransitionToolPolicy {
    static func allows(_ toolName: String, during phase: CurtainPhase) -> Bool {
        guard [.preparing, .releasing, .fault].contains(phase) else { return true }
        return ["mac_status", "mac_curtain_status", "mac_diagnostics"].contains(toolName)
    }
}
