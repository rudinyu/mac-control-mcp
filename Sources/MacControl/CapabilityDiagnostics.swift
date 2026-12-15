import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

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

/// A read-only, privacy-bounded report of capabilities that can be checked without prompting or acting on an app.
enum CapabilityDiagnostics {
    private static let screenCaptureKitFramework =
        "/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit"
    private static let virtualDisplayRuntimeClassNames = [
        "CGVirtualDisplayDescriptor",
        "CGVirtualDisplay",
        "CGVirtualDisplaySettings",
        "CGVirtualDisplayMode"
    ]

    static func currentReport(runtimeVersion: String,
                              skyLightCaptureLoadable: Bool,
                              browserBridgeEvidence: [String: BrowserBridgeRegistrationEvidence] = [:]) -> [String: Any] {
        makeReport(
            runtimeVersion: runtimeVersion,
            accessibilityGranted: AXIsProcessTrusted(),
            screenRecordingGranted: CGPreflightScreenCaptureAccess(),
            screenCaptureKitLoadable: screenCaptureKitRuntimeLoadable(),
            skyLightCaptureLoadable: skyLightCaptureLoadable,
            browserBridgeEvidence: browserBridgeEvidence
        )
    }

    /// The pure report builder keeps the exported field set testable and prevents probes from leaking details.
    static func makeReport(runtimeVersion: String,
                           accessibilityGranted: Bool,
                           screenRecordingGranted: Bool,
                           screenCaptureKitLoadable: Bool,
                           skyLightCaptureLoadable: Bool,
                           browserBridgeEvidence: [String: BrowserBridgeRegistrationEvidence] = [:],
                           virtualDisplayClassExists: (String) -> Bool = { NSClassFromString($0) != nil }) -> [String: Any] {
        let safeRuntimeVersion = safeVersion(runtimeVersion)
        let virtualDisplayClassesAvailable = virtualDisplayRuntimeClassNames
            .map(virtualDisplayClassExists)
            .allSatisfy { $0 }

        func bridgeReport(_ browser: String) -> [String: Any] {
            let registrationEvidence = browserBridgeEvidence[browser, default: .unknown]
            return ["server_component_status": "included",
                    "extension_connection_status": "unknown",
                    "in_memory_registration_evidence": registrationEvidence.rawValue,
                    "error_code": "extension_connection_not_probed"]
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
            "installed_helper": [
                "status": "unknown",
                "version": NSNull(),
                "matches_runtime": NSNull(),
                "error_code": "installed_helper_version_not_checked_without_prompt"
            ],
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
            "virtual_display": virtualDisplayReport(classesAvailable: virtualDisplayClassesAvailable),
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

    private static func virtualDisplayReport(classesAvailable: Bool) -> [String: Any] {
        [
            "runtime_class_presence": classesAvailable ? "all_present" : "one_or_more_missing",
            "evidence_scope": "class_presence_only",
            "implementation_status": "path_present_unverified",
            "test_status": "not_tested",
            "error_code": classesAvailable ? "none" : "required_runtime_class_unavailable"
        ]
    }

    private static func screenCaptureKitRuntimeLoadable() -> Bool {
        guard let handle = dlopen(screenCaptureKitFramework, RTLD_LAZY | RTLD_LOCAL) else { return false }
        dlclose(handle)
        return true
    }

    private static func safeVersion(_ value: String) -> String? {
        guard value.count <= 40,
              value.range(of: #"^[0-9]+(?:\.[0-9]+){0,3}(?:[-+][A-Za-z0-9.]+)?$"#,
                          options: .regularExpression) != nil else { return nil }
        return value
    }
}

enum CurtainTransitionToolPolicy {
    static func allows(_ toolName: String, during phase: CurtainPhase) -> Bool {
        guard [.preparing, .releasing, .fault].contains(phase) else { return true }
        return ["mac_status", "mac_curtain_status", "mac_diagnostics"].contains(toolName)
    }
}
