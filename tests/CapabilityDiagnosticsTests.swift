import Foundation

@main
struct CapabilityDiagnosticsTests {
    private static var failures: [String] = []

    static func main() {
        let matching = report()
        check("running MCP version is separate from unverified installed Helper version",
              (matching["runtime"] as? [String: Any])?["version"] as? String == "0.19.0"
                && (matching["installed_helper"] as? [String: Any])?["status"] as? String == "unknown"
                && (matching["installed_helper"] as? [String: Any])?["version"] is NSNull
                && (matching["installed_helper"] as? [String: Any])?["matches_runtime"] is NSNull
                && (matching["installed_helper"] as? [String: Any])?["error_code"] as? String
                    == "installed_helper_identity_not_verified")

        let helperHome = "/Users/fixture-user"
        let installedHelperPath = "/Users/fixture-user/Library/Application Support/MacControl/MacControlHelper.app"
        check("installed Helper path construction normalizes only the injected home string",
              InstalledHelperVersionResolver.installedBundlePath(homeDirectoryPath: "/Users/fixture-user/")
                    == installedHelperPath
                && InstalledHelperVersionResolver.installedBundlePath(homeDirectoryPath: "/Users/fixture-user/./")
                    == installedHelperPath
                && InstalledHelperVersionResolver.installedBundlePath(homeDirectoryPath: "relative/home") == nil)
        let verifiedHelper = InstalledHelperVersionResolver.resolve(
            bundleIdentifier: InstalledHelperVersionResolver.expectedBundleIdentifier,
            bundlePath: installedHelperPath,
            bundleVersion: "0.115.1",
            homeDirectoryPath: helperHome,
            runtimeVersion: "0.115.1")
        check("exact installed Helper bundle identity and path expose only its safe version",
              verifiedHelper.status == "verified"
                && verifiedHelper.version == "0.115.1"
                && verifiedHelper.matchesRuntime == true
                && verifiedHelper.errorCode == "none"
                && !String(describing: verifiedHelper.dictionary).contains(helperHome)
                && JSONSerialization.isValidJSONObject(verifiedHelper.dictionary))

        var wrongBundleVersionWasRead = false
        let wrongBundle = InstalledHelperVersionResolver.resolve(
            bundleIdentifier: "com.example.OtherApp",
            bundlePath: installedHelperPath,
            bundleVersion: { wrongBundleVersionWasRead = true; return "/Users/private/OtherApp.app" }(),
            homeDirectoryPath: helperHome,
            runtimeVersion: "0.115.1")
        let wrongPath = InstalledHelperVersionResolver.resolve(
            bundleIdentifier: InstalledHelperVersionResolver.expectedBundleIdentifier,
            bundlePath: "/Applications/MacControl.app/Contents/Helpers/MacControlHelper.app",
            bundleVersion: "0.115.1",
            homeDirectoryPath: helperHome,
            runtimeVersion: "0.115.1")
        let embeddedHelper = InstalledHelperVersionResolver.resolve(
            bundleIdentifier: InstalledHelperVersionResolver.expectedBundleIdentifier,
            bundlePath: "/Applications/MacControl.app/Contents/Helpers/MacControlHelper.app",
            bundleVersion: "0.115.1",
            homeDirectoryPath: "/Users/fixture-user/.",
            runtimeVersion: "0.115.1")
        check("wrong bundle identity or a noninstalled nested Helper path remain unknown",
              [wrongBundle, wrongPath, embeddedHelper].allSatisfy {
                  $0.status == "unknown" && $0.version == nil && $0.matchesRuntime == nil
                    && $0.errorCode == "installed_helper_identity_not_verified"
              }
                && !wrongBundleVersionWasRead
                && !String(describing: wrongBundle.dictionary).contains("/Users/private")
                && !String(describing: wrongPath.dictionary).contains("/Applications"))

        let invalidHelperVersions = ["/Users/private/MacControlHelper.app", "SECRET-VERSION", ""]
            .map { version in
                InstalledHelperVersionResolver.resolve(
                    bundleIdentifier: InstalledHelperVersionResolver.expectedBundleIdentifier,
                    bundlePath: installedHelperPath,
                    bundleVersion: version,
                    homeDirectoryPath: helperHome,
                    runtimeVersion: "0.115.1")
            }
        check("invalid installed Helper versions fail closed without echoing bundle metadata",
              invalidHelperVersions.allSatisfy {
                  $0.status == "unknown" && $0.version == nil && $0.matchesRuntime == nil
                    && $0.errorCode == "installed_helper_version_invalid"
              }
                && !String(describing: invalidHelperVersions).contains("/Users/private")
                && !String(describing: invalidHelperVersions).contains("SECRET-VERSION"))

        let permissions = matching["permissions"] as? [String: Any]
        check("TCC preflight outcomes are represented as statuses",
              permissions?["accessibility"] as? String == "granted"
                && permissions?["screen_recording"] as? String == "not_granted")

        let captures = matching["capture_methods"] as? [String: [String: Any]]
        check("runtime loadability is separated from capture testing",
              captures?["screen_capture_kit"]?["runtime_loadability"] as? String == "available"
                && captures?["screen_capture_kit"]?["test_status"] as? String == "not_tested"
                && captures?["skylight_window"]?["runtime_loadability"] as? String == "unavailable"
                && captures?["skylight_window"]?["test_status"] as? String == "not_tested")

        let virtualDisplay = matching["virtual_display"] as? [String: Any]
        check("virtual display report distinguishes included paths from runtime verification",
              ["all_present", "one_or_more_missing"].contains(virtualDisplay?["runtime_class_presence"] as? String ?? "")
                && virtualDisplay?["method_signature_compatibility"] as? String == "not_checked"
                && virtualDisplay?["evidence_scope"] as? String == "class_and_method_metadata"
                && virtualDisplay?["implementation_status"] as? String == "path_present_unverified"
                && virtualDisplay?["test_status"] as? String == "not_tested"
                && ["none", "required_runtime_class_unavailable",
                    "required_runtime_method_signature_mismatch"].contains(virtualDisplay?["error_code"] as? String ?? ""))

        var checkedVirtualDisplayClasses: [String] = []
        var missingClassMethodLookups = 0
        let missingClassReport = report(virtualDisplayClassExists: { name in
            checkedVirtualDisplayClasses.append(name)
            return name != "CGVirtualDisplayMode"
        }, virtualDisplayMethodSignature: { _, _ in
            missingClassMethodLookups += 1
            return nil
        })
        let missingVirtualDisplay = missingClassReport["virtual_display"] as? [String: Any]
        check("injected class lookup checks the four fixed runtime names and reports only an aggregate failure",
              Set(checkedVirtualDisplayClasses) == Set([
                  "CGVirtualDisplayDescriptor", "CGVirtualDisplay", "CGVirtualDisplaySettings", "CGVirtualDisplayMode"
              ])
                && checkedVirtualDisplayClasses.count == 4
                && missingVirtualDisplay?["runtime_class_presence"] as? String == "one_or_more_missing"
                && missingVirtualDisplay?["method_signature_compatibility"] as? String == "not_checked"
                && missingVirtualDisplay?["implementation_status"] as? String == "path_present_unverified"
                && missingVirtualDisplay?["test_status"] as? String == "not_tested"
                && missingVirtualDisplay?["error_code"] as? String == "required_runtime_class_unavailable"
                && missingClassMethodLookups == 0
                && !String(describing: missingClassReport).contains("CGVirtualDisplayMode")
                && !String(describing: missingClassReport).contains("/System/Library"))
        let allPresentVirtualDisplay = report(virtualDisplayClassExists: { _ in true })["virtual_display"] as? [String: Any]
        check("class presence alone does not claim operational availability or test results",
              allPresentVirtualDisplay?["runtime_class_presence"] as? String == "all_present"
                && allPresentVirtualDisplay?["method_signature_compatibility"] as? String == "not_checked"
                && allPresentVirtualDisplay?["implementation_status"] as? String == "path_present_unverified"
                && allPresentVirtualDisplay?["test_status"] as? String == "not_tested"
                && allPresentVirtualDisplay?["error_code"] as? String == "none")

        let syntheticSignatures = Dictionary(uniqueKeysWithValues:
            VirtualDisplayMethodSignatureCompatibility.requiredMethodSignatures.map { requirement in
                (methodKey(requirement.className, requirement.selectorName), requirement.signature)
            })
        var matchedMethodCount = 0
        let allMatchReport = report(virtualDisplayClassExists: { _ in true },
                                    virtualDisplayMethodSignature: { className, selectorName in
            matchedMethodCount += 1
            return syntheticSignatures[methodKey(className, selectorName)]
        })
        let allMatchVirtualDisplay = allMatchReport["virtual_display"] as? [String: Any]
        check("synthetic method metadata fixture reports all_match after checking every required shape",
              matchedMethodCount == VirtualDisplayMethodSignatureCompatibility.requiredMethodSignatures.count
                && matchedMethodCount == 16
                && allMatchVirtualDisplay?["runtime_class_presence"] as? String == "all_present"
                && allMatchVirtualDisplay?["method_signature_compatibility"] as? String == "all_match"
                && allMatchVirtualDisplay?["implementation_status"] as? String == "path_present_unverified"
                && allMatchVirtualDisplay?["test_status"] as? String == "not_tested"
                && allMatchVirtualDisplay?["error_code"] as? String == "none")

        let mismatchRequirement = VirtualDisplayMethodSignatureCompatibility.requiredMethodSignatures[1]
        let mismatchReport = report(virtualDisplayClassExists: { _ in true },
                                    virtualDisplayMethodSignature: { className, selectorName in
            let expected = syntheticSignatures[methodKey(className, selectorName)]
            guard className == mismatchRequirement.className,
                  selectorName == mismatchRequirement.selectorName,
                  let expected else { return expected }
            return VirtualDisplayRuntimeMethodSignature(
                returnTypeEncoding: expected.returnTypeEncoding,
                argumentTypeEncodings: ["@", ":", "q"])
        })
        let mismatchVirtualDisplay = mismatchReport["virtual_display"] as? [String: Any]
        let virtualDisplayOutput = String(describing: [matching, missingClassReport, allMatchReport, mismatchReport])
        check("a synthetic encoding mismatch is aggregated without returning runtime details",
              mismatchVirtualDisplay?["runtime_class_presence"] as? String == "all_present"
                && mismatchVirtualDisplay?["method_signature_compatibility"] as? String == "mismatch"
                && mismatchVirtualDisplay?["implementation_status"] as? String == "path_present_unverified"
                && mismatchVirtualDisplay?["test_status"] as? String == "not_tested"
                && mismatchVirtualDisplay?["error_code"] as? String == "required_runtime_method_signature_mismatch"
                && !virtualDisplayOutput.contains("CGVirtualDisplay")
                && !virtualDisplayOutput.contains("setName:")
                && !virtualDisplayOutput.contains("{CGSize=dd}")
                && !virtualDisplayOutput.contains("/System/Library"))

        let bridges = matching["browser_bridges"] as? [String: [String: Any]]
        check("server bridge code is distinct from unknown extension connectivity",
              ["chrome", "firefox", "safari"].allSatisfy {
                  bridges?[$0]?["server_component_status"] as? String == "included"
                    && bridges?[$0]?["extension_connection_status"] as? String == "unknown"
                    && bridges?[$0]?["in_memory_registration_evidence"] as? String == "unknown"
                    && bridges?[$0]?["error_code"] as? String == "extension_connection_not_probed"
              })

        var probeCalls = 0
        let noOptInEvidence = BrowserDiagnosticsProbeGate.collect(probeOptInValue: nil) {
            probeCalls += 1
            return ["chrome": .responding, "firefox": .responding, "safari": .responding]
        }
        let nonBooleanOptIns: [Any] = [false, NSNumber(value: 1), "true", 1, NSNull()]
        let rejectedOptInsAreNoContact = nonBooleanOptIns.allSatisfy { rawValue in
            BrowserDiagnosticsProbeGate.collect(probeOptInValue: rawValue) {
                probeCalls += 1
                return ["chrome": .responding, "firefox": .responding]
            }.isEmpty
        }
        check("diagnostics default and non-boolean opt-ins make no browser probe calls",
              noOptInEvidence.isEmpty && rejectedOptInsAreNoContact && probeCalls == 0)
        let optedInEvidence = BrowserDiagnosticsProbeGate.collect(probeOptInValue: true) {
            probeCalls += 1
            return ["chrome": .responding, "firefox": .probeTimedOut, "safari": .responding]
        }
        check("exact boolean opt-in probes only Chrome and Firefox evidence",
              probeCalls == 1 && optedInEvidence == ["chrome": .responding, "firefox": .probeTimedOut]
                && !optedInEvidence.keys.contains("safari"))

        let evidenceReport = CapabilityDiagnostics.makeReport(
            runtimeVersion: "0.19.0",
            accessibilityGranted: true,
            screenRecordingGranted: false,
            screenCaptureKitLoadable: true,
            skyLightCaptureLoadable: false,
            browserBridgeEvidence: [
                "chrome": .peerRegisteredUnverified,
                "firefox": .noPeerRegistered,
                "safari": .peerRegisteredUnverified
            ],
            virtualDisplayClassExists: { _ in true })
        let evidenceBridges = evidenceReport["browser_bridges"] as? [String: [String: Any]]
        check("registration evidence is additive and never upgrades live connection status",
              evidenceBridges?["chrome"]?["in_memory_registration_evidence"] as? String == "peer_registered_unverified"
                && evidenceBridges?["firefox"]?["in_memory_registration_evidence"] as? String == "no_peer_registered"
                && evidenceBridges?["safari"]?["in_memory_registration_evidence"] as? String == "peer_registered_unverified"
                && ["chrome", "firefox"].allSatisfy {
                    evidenceBridges?[$0]?["extension_connection_status"] as? String == "unknown"
                }
                && evidenceBridges?["safari"]?["extension_connection_status"] as? String == "unknown"
                && evidenceBridges?["safari"]?["error_code"] as? String == "extension_connection_not_probed")

        let liveProbeReport = CapabilityDiagnostics.makeReport(
            runtimeVersion: "0.19.0", accessibilityGranted: true, screenRecordingGranted: false,
            screenCaptureKitLoadable: true, skyLightCaptureLoadable: false,
            browserLivenessEvidence: ["chrome": .responding, "firefox": .probeTimedOut, "safari": .responding],
            virtualDisplayClassExists: { _ in true })
        let liveProbeBridges = liveProbeReport["browser_bridges"] as? [String: [String: Any]]
        check("liveness report exposes only fixed Chrome and Firefox evidence",
              liveProbeBridges?["chrome"]?["extension_connection_status"] as? String == "responding"
                && liveProbeBridges?["chrome"]?["error_code"] as? String == "none"
                && liveProbeBridges?["firefox"]?["extension_connection_status"] as? String == "unknown"
                && liveProbeBridges?["firefox"]?["error_code"] as? String == "probe_timed_out"
                && liveProbeBridges?["safari"]?["extension_connection_status"] as? String == "unknown"
                && liveProbeBridges?["safari"]?["error_code"] as? String == "extension_connection_not_probed")

        check("client approval and app-specific verification stay unknown",
              (matching["client_approval"] as? [String: Any])?["status"] as? String == "unknown"
                && (matching["app_verifications"] as? [String: Any])?["status"] as? String == "unknown"
                && (matching["app_verifications"] as? [String: Any])?["verified_count"] is NSNull)

        let transitioningPhases: [CurtainPhase] = [.preparing, .releasing, .fault]
        check("read-only status and diagnostics stay available during curtain transitions and faults",
              transitioningPhases.allSatisfy { phase in
                  ["mac_status", "mac_curtain_status", "mac_diagnostics"].allSatisfy {
                      CurtainTransitionToolPolicy.allows($0, during: phase)
                  } && !CurtainTransitionToolPolicy.allows("mac_screenshot", during: phase)
              })

        let invalidVersion = CapabilityDiagnostics.makeReport(
            runtimeVersion: "/Users/private/MacControl.app",
            accessibilityGranted: false,
            screenRecordingGranted: false,
            screenCaptureKitLoadable: false,
            skyLightCaptureLoadable: false,
            virtualDisplayClassExists: { _ in true })
        check("unrecognized runtime version text is omitted instead of echoed",
              (invalidVersion["runtime"] as? [String: Any])?["version"] as? String == "unknown"
                && !String(describing: invalidVersion).contains("/Users/private"))

        let allowedKeys: Set<String> = ["schema_version", "runtime", "installed_helper", "permissions",
                                        "browser_bridges", "capture_methods", "virtual_display",
                                        "client_approval", "app_verifications"]
        check("report top level has only the documented allowlisted fields",
              Set(matching.keys) == allowedKeys)
        check("report is JSON serializable", JSONSerialization.isValidJSONObject(matching))
        check("browser evidence uses only fixed anonymous states",
              JSONSerialization.isValidJSONObject(evidenceReport)
                && !String(describing: evidenceReport).contains("/Users/")
                && !String(describing: evidenceReport).contains("http"))

        let ownerEvidence = BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
            ownerAvailable: true, setupSucceeded: true, snapshotLockAcquired: true,
            chromePeerRegistered: true, firefoxPeerRegistered: false,
            safariSnapshotLockAcquired: true, safariSetupAvailable: true, safariPollerCount: 2)
        check("owner snapshot reports Safari pollers without claiming liveness",
              ownerEvidence["chrome"]?.rawValue == "peer_registered_unverified"
                && ownerEvidence["firefox"]?.rawValue == "no_peer_registered"
                && ownerEvidence["safari"]?.rawValue == "peer_registered_unverified")
        let noSafariPollerEvidence = BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
            ownerAvailable: true, setupSucceeded: true, snapshotLockAcquired: true,
            chromePeerRegistered: true, firefoxPeerRegistered: false,
            safariSnapshotLockAcquired: true, safariSetupAvailable: true, safariPollerCount: 0)
        check("zero Safari poller count is reported only from an available snapshot",
              noSafariPollerEvidence["chrome"]?.rawValue == "peer_registered_unverified"
                && noSafariPollerEvidence["firefox"]?.rawValue == "no_peer_registered"
                && noSafariPollerEvidence["safari"]?.rawValue == "no_peer_registered")
        let unavailableSafariSnapshots = [
            BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: true, setupSucceeded: true, snapshotLockAcquired: true,
                chromePeerRegistered: true, firefoxPeerRegistered: false,
                safariSnapshotLockAcquired: false, safariSetupAvailable: true, safariPollerCount: 0),
            BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: true, setupSucceeded: true, snapshotLockAcquired: true,
                chromePeerRegistered: true, firefoxPeerRegistered: false,
                safariSnapshotLockAcquired: true, safariSetupAvailable: false, safariPollerCount: 1),
            BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: true, setupSucceeded: true, snapshotLockAcquired: true,
                chromePeerRegistered: true, firefoxPeerRegistered: false,
                safariSnapshotLockAcquired: true, safariSetupAvailable: true, safariPollerCount: -1)
        ]
        check("Safari snapshot contention or setup inconsistency leaves other bridge evidence intact",
              unavailableSafariSnapshots.allSatisfy { snapshot in
                  snapshot["chrome"]?.rawValue == "peer_registered_unverified"
                    && snapshot["firefox"]?.rawValue == "no_peer_registered"
                    && snapshot["safari"]?.rawValue == "unknown"
              })
        let unavailableSnapshots = [
            BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: false, setupSucceeded: true, snapshotLockAcquired: true,
                chromePeerRegistered: true, firefoxPeerRegistered: true),
            BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: true, setupSucceeded: false, snapshotLockAcquired: true,
                chromePeerRegistered: true, firefoxPeerRegistered: true),
            BrowserBridgeRegistrationEvidence.fromOwnerSnapshot(
                ownerAvailable: true, setupSucceeded: true, snapshotLockAcquired: false,
                chromePeerRegistered: true, firefoxPeerRegistered: true)
        ]
        check("proxy, setup failure, and lock contention all remain unknown",
              unavailableSnapshots.allSatisfy { snapshot in
                  ["chrome", "firefox", "safari"].allSatisfy { snapshot[$0]?.rawValue == "unknown" }
              })

        if failures.isEmpty {
            print("CapabilityDiagnosticsTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func report(
        virtualDisplayClassExists: (String) -> Bool = { _ in true },
        virtualDisplayMethodSignature: ((String, String) -> VirtualDisplayRuntimeMethodSignature?)? = nil
    ) -> [String: Any] {
        CapabilityDiagnostics.makeReport(
            runtimeVersion: "0.19.0",
            accessibilityGranted: true,
            screenRecordingGranted: false,
            screenCaptureKitLoadable: true,
            skyLightCaptureLoadable: false,
            virtualDisplayClassExists: virtualDisplayClassExists,
            virtualDisplayMethodSignature: virtualDisplayMethodSignature)
    }

    private static func methodKey(_ className: String, _ selectorName: String) -> String {
        "\(className)\u{1f}\(selectorName)"
    }

    private static func check(_ name: String, _ passed: Bool) {
        if passed { print("ok   \(name)") }
        else { failures.append(name) }
    }
}
