#!/bin/sh
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cache="$project_dir/.build/module-cache"
. "$project_dir/scripts/sources.sh"
# A test must not put a question on the screen of the person whose Mac runs it.
export MACCONTROL_APPROVAL_PROMPTS="${MACCONTROL_APPROVAL_PROMPTS:-off}"
"$project_dir/scripts/build.sh"

# Exercise the production virtual-display guard and create lifecycle only against synthetic runtime classes.
# This never resolves the private CGVirtualDisplay classes or creates a real display.
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang -fobjc-arc -target "$(uname -m)-apple-macos14" -isysroot "$sdk" \
  "$project_dir/tests/AgentDisplayPrivateAPITests.m" -framework Foundation -framework CoreGraphics \
  -o "$project_dir/.build/agent-display-private-api-tests"
"$project_dir/.build/agent-display-private-api-tests"

# Compare the compiled Swift inventory with the Objective-C guard tables for this host architecture.
# The Objective-C dump mode reads only static tables; it never resolves private runtime classes.
parity_build_dir=$(mktemp -d "$project_dir/.build/virtual-display-abi-parity.XXXXXX")
trap 'rm -rf "$parity_build_dir"' EXIT
installer_helper_build_dir=$(mktemp -d "$project_dir/.build/installer-helper-refresh.XXXXXX")
trap 'rm -rf "$parity_build_dir" "$installer_helper_build_dir"' EXIT
host_arch=$(uname -m)
swiftc -module-cache-path "$parity_build_dir/module-cache" -target "$host_arch-apple-macos14" -sdk "$sdk" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" \
  "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/MacControl/CapabilityDiagnostics.swift" \
  "$project_dir/tests/VirtualDisplayMethodSignatureTableDump.swift" \
  -o "$parity_build_dir/swift-signature-table"
# The server for the protocol and approval-question tests, with approvals of its own and no use of this Mac. See TestStateBuild.swift.
# It stays in the temporary folder that is removed at the end.
swiftc -module-cache-path "$cache" -parse-as-library -D MACCONTROL_TEST_STATE \
  "$project_dir"/Sources/MacControl/*.swift "$project_dir"/Sources/Shared/*.swift \
  "$project_dir/.build/generated/Version.swift" \
  -o "$parity_build_dir/mac-control-mcp-test-state"
python3 -B "$project_dir/tests/test_virtual_display_abi_parity.py" \
  "$project_dir/.build/agent-display-private-api-tests" \
  "$parity_build_dir/swift-signature-table"

# Tests are built here, not in build.sh, so a broken test never blocks the server from starting.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/TextSelection.swift" "$project_dir/tests/TextSelectionTests.swift" \
  -o "$project_dir/.build/text-selection-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/TerminalText.swift" "$project_dir/tests/TerminalTextTests.swift" \
  -o "$project_dir/.build/terminal-text-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/SessionLock.swift" "$project_dir/tests/SessionLockTests.swift" \
  -o "$project_dir/.build/session-lock-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/OperationPrompt.swift" "$project_dir/tests/OperationPromptTests.swift" \
  -o "$project_dir/.build/operation-prompt-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/tests/CurtainStateTests.swift" \
  -o "$project_dir/.build/curtain-state-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/AppAccessPolicy.swift" \
  "$project_dir/tests/AppAccessPolicyTests.swift" \
  -o "$project_dir/.build/app-access-policy-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/AppAccessPolicy.swift" \
  "$project_dir/tests/AppAccessPolicyEnforcementTests.swift" \
  -o "$project_dir/.build/app-access-policy-enforcement-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/Sources/Shared/AppAccessPolicy.swift" \
  "$project_dir/tests/AppAccessPolicyQueuedRevocationTests.swift" \
  -o "$project_dir/.build/app-access-policy-queued-revocation-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/tests/UserHandoffStateTests.swift" \
  -o "$project_dir/.build/user-handoff-state-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/Sources/Shared/UserActivity.swift" "$project_dir/Sources/Shared/AgentActivityLog.swift" \
  "$project_dir/Sources/MacControl/UserActivityRouting.swift" \
  "$project_dir/tests/UserActivityTests.swift" \
  -o "$project_dir/.build/user-activity-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/Sources/Shared/UserActivity.swift" "$project_dir/Sources/Shared/AppAccessPolicy.swift" \
  "$project_dir/Sources/Shared/AppApproval.swift" "$project_dir/Sources/Shared/ControlReturn.swift" \
  "$project_dir/Sources/MacControl/AppApprovalRouting.swift" "$project_dir/App/Sources/ControlReturnMatching.swift" \
  "$project_dir/tests/AppApprovalTests.swift" \
  -o "$project_dir/.build/app-approval-tests"
swiftc -module-cache-path "$cache" -parse-as-library -D MACCONTROL_TEST_STATE \
  "$project_dir"/Sources/Shared/*.swift "$project_dir/.build/generated/Version.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/App/Sources/AppApprovalCoordinator.swift" "$project_dir/tests/AppApprovalCoordinatorTests.swift" \
  -o "$project_dir/.build/app-approval-coordinator-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/LocalHIDActivityDetector.swift" \
  "$project_dir/tests/LocalHIDActivityDetectorTests.swift" \
  -o "$project_dir/.build/local-hid-activity-detector-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/FrontmostApplicationChangeDetector.swift" \
  "$project_dir/tests/FrontmostApplicationChangeDetectorTests.swift" \
  -o "$project_dir/.build/frontmost-application-change-detector-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" "$project_dir/tests/AgentDisplayPlacementTests.swift" \
  -o "$project_dir/.build/agent-display-placement-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/DisplayNativeScale.swift" "$project_dir/tests/DisplayNativeScaleTests.swift" \
  -o "$project_dir/.build/display-native-scale-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/tests/AgentDisplayIPCAndArchiveTests.swift" \
  -o "$project_dir/.build/agent-display-ipc-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/VisualStability.swift" \
  "$project_dir/tests/VisualStabilityTests.swift" \
  -o "$project_dir/.build/visual-stability-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/tests/FailureTests.swift" \
  -o "$project_dir/.build/failure-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/ScreenshotMarkup.swift" "$project_dir/tests/ScreenshotMarkupTests.swift" \
  -o "$project_dir/.build/screenshot-markup-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/SharedLock.swift" "$project_dir/Sources/MacControl/Failure.swift" \
  "$project_dir/Sources/Shared/JSON.swift" "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/tests/SharedLockTests.swift" \
  -o "$project_dir/.build/shared-lock-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/SharedLock.swift" "$project_dir/Sources/MacControl/TargetProcessScheduler.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/MacControl/ComputerUseSessionRegistry.swift" \
  "$project_dir/tests/TargetProcessSchedulerTests.swift" \
  -o "$project_dir/.build/target-process-scheduler-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/RecordingScript.swift" "$project_dir/tests/RecordingScriptTests.swift" \
  -o "$project_dir/.build/recording-script-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/SharedLock.swift" "$project_dir/Sources/MacControl/TargetProcessScheduler.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/MacControl/RefRegistry.swift" \
  "$project_dir/tests/RefRegistryTests.swift" \
  -o "$project_dir/.build/ref-registry-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/MenuBarExtraDiscovery.swift" \
  "$project_dir/tests/MenuBarExtraDiscoveryTests.swift" \
  -o "$project_dir/.build/menu-bar-extra-discovery-tests"
(
  set -f; IFS=$line_break
  swiftc -module-cache-path "$cache" -parse-as-library $(project_files "$runtime_app_version_test_sources") \
    -o "$project_dir/.build/runtime-app-version-tests"
)
(
  set -f; IFS=$line_break
  swiftc -module-cache-path "$cache" -parse-as-library $(project_files "$dock_application_item_test_sources") \
    -o "$project_dir/.build/dock-application-item-discovery-tests"
)
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/Shared/OperationPrompt.swift" "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/Shared/JSON.swift" "$project_dir/Sources/MacControl/Failure.swift" \
  "$project_dir/Sources/MacControl/SharedLock.swift" "$project_dir/Sources/MacControl/TargetProcessScheduler.swift" \
  "$project_dir/Sources/MacControl/ComputerUseSessionRegistry.swift" "$project_dir/Sources/MacControl/RefRegistry.swift" \
  "$project_dir/tests/Session01SyntheticMCPServer.swift" \
  -o "$project_dir/.build/session01-synthetic-mcp-server"
(
  set -f; IFS=$line_break
  swiftc -module-cache-path "$cache" -parse-as-library $(project_files "$menu_path_test_sources") \
    -o "$project_dir/.build/menu-path-tests"
)
# Exercise the resolver with a local in-memory AppKit menu tree; no AX/TCC or desktop preflight is used.
(
  set -f; IFS=$line_break
  swiftc -module-cache-path "$cache" -parse-as-library $(project_files "$menu_path_appkit_integration_sources") \
    -o "$project_dir/.build/menu-path-appkit-integration"
)
"$project_dir/.build/menu-path-appkit-integration"
(
  set -f; IFS=$line_break
  swiftc -module-cache-path "$cache" -parse-as-library $(project_files "$menu_path_ax_integration_sources") \
    -o "$project_dir/.build/menu-path-ax-integration"
)
# Compile the narrow same-process dialog-inspect fixture. Its runner is gated by both
# explicit live-GUI opt-in and a separate user-idle attestation; default CI launches nothing.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/tests/DialogInspectIntegration.swift" \
  -o "$project_dir/.build/dialog-inspect-integration"
"$project_dir/.build/dialog-inspect-integration" --self-test
# The synthetic chat app checks only its own search and receipt rules here; no window opens.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/tests/SyntheticChatAppFixture.swift" \
  -o "$project_dir/.build/synthetic-chat-app-fixture"
"$project_dir/.build/synthetic-chat-app-fixture" --self-test
# Exercise the file receiver contract only with a fresh private temporary fixture root; this does not open a GUI panel.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/tests/DialogFileReceiverIntegration.swift" \
  -o "$project_dir/.build/dialog-file-receiver-integration"
"$project_dir/.build/dialog-file-receiver-integration"
# The read-only AX fixture is opt-in; default CI never launches a desktop child.
python3 -B "$project_dir/tests/test_menu_path_ax_integration.py" \
  "$project_dir/.build/menu-path-ax-integration"
python3 -B "$project_dir/tests/test_menu_path_ax_integration_runner.py"
# Exercise only the local runner contracts by default; its GUI/MCP path requires two explicit env attestations.
MACCONTROL_RUN_DIALOG_INSPECT_GUI= MACCONTROL_DIALOG_INSPECT_USER_IDLE= \
  python3 -B "$project_dir/tests/test_dialog_inspect_gui.py" --self-test
MACCONTROL_RUN_DIALOG_INSPECT_GUI= MACCONTROL_DIALOG_INSPECT_USER_IDLE= \
  python3 -B "$project_dir/tests/test_dialog_inspect_gui.py" \
  "$project_dir/.build/dialog-inspect-integration" --server "$project_dir/.build/mac-control-mcp"
# Compile only. Running the real AX fixture is separately gated by local UI preflight.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/WindowDiscovery.swift" "$project_dir/tests/WindowDiscoveryTests.swift" \
  -o "$project_dir/.build/window-discovery-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/SkyLightWindowCapture.swift" "$project_dir/tests/SkyLightWindowCaptureTests.swift" \
  -o "$project_dir/.build/skylight-window-capture-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/ScreenshotWindowIdentity.swift" \
  "$project_dir/tests/ScreenshotWindowIdentityTests.swift" \
  -o "$project_dir/.build/screenshot-window-identity-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/VisibleWindowCover.swift" \
  "$project_dir/Sources/MacControl/WindowServerHitTest.swift" "$project_dir/tests/VisibleWindowCoverTests.swift" \
  -o "$project_dir/.build/visible-window-cover-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/CurtainState.swift" "$project_dir/Sources/Shared/AgentDisplayPlacement.swift" \
  "$project_dir/Sources/MacControl/CapabilityDiagnostics.swift" \
  "$project_dir/tests/CapabilityDiagnosticsTests.swift" \
  -o "$project_dir/.build/capability-diagnostics-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/ComputerUseSkyClickPolicy.swift" \
  "$project_dir/tests/ComputerUseSkyClickPolicyTests.swift" \
  -o "$project_dir/.build/computer-use-sky-click-policy-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/SkyLightPointSearch.swift" \
  "$project_dir/tests/SkyLightPointSearchTests.swift" \
  -o "$project_dir/.build/skylight-point-search-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/ComputerUseMouseModifiers.swift" \
  "$project_dir/tests/ComputerUseMouseModifiersTests.swift" \
  -o "$project_dir/.build/computer-use-mouse-modifier-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/RunningAppSelection.swift" "$project_dir/tests/RunningAppSelectionTests.swift" \
  -o "$project_dir/.build/running-app-selection-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/ClipboardFileTransfer.swift" \
  "$project_dir/tests/ClipboardFileTransferTests.swift" \
  -o "$project_dir/.build/clipboard-file-transfer-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/ComputerUseMouseModifiers.swift" \
  "$project_dir/Sources/MacControl/ComputerUseDragPath.swift" \
  "$project_dir/tests/ComputerUseDragPathTests.swift" \
  -o "$project_dir/.build/computer-use-drag-path-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/MacControl/ComputerUsePostActionWait.swift" \
  "$project_dir/tests/ComputerUsePostActionWaitTests.swift" \
  -o "$project_dir/.build/computer-use-post-action-wait-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/MacControl/ComputerUseInputHold.swift" \
  "$project_dir/tests/ComputerUseInputHoldTests.swift" \
  -o "$project_dir/.build/computer-use-input-hold-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/PointerReceiver.swift" "$project_dir/tests/PointerReceiverTests.swift" \
  -o "$project_dir/.build/pointer-receiver-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/ComputerUseZoom.swift" \
  "$project_dir/tests/ComputerUseZoomTests.swift" \
  -o "$project_dir/.build/computer-use-zoom-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/MacControl/VisualStability.swift" \
  "$project_dir/Sources/MacControl/ComputerUseWaitDeadline.swift" \
  "$project_dir/Sources/MacControl/VisualRegionPixelAdapter.swift" \
  "$project_dir/tests/VisualRegionPixelAdapterTests.swift" \
  -o "$project_dir/.build/visual-region-pixel-adapter-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/MacControl/VisualStability.swift" \
  "$project_dir/Sources/MacControl/ComputerUseWaitDeadline.swift" \
  "$project_dir/Sources/MacControl/VisualRegionPixelAdapter.swift" \
  "$project_dir/Sources/MacControl/ExpectedTextRegion.swift" \
  "$project_dir/tests/ExpectedTextRegionTests.swift" \
  -o "$project_dir/.build/expected-text-region-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/Sources/MacControl/ComputerUseWaitDeadline.swift" \
  "$project_dir/tests/ComputerUseWaitTokenCommitTests.swift" \
  -o "$project_dir/.build/computer-use-wait-token-commit-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/MacControl/SharedLock.swift" \
  "$project_dir/Sources/MacControl/WindowOcclusionKeepAlive.swift" "$project_dir/tests/WindowOcclusionKeepAliveTests.swift" \
  -o "$project_dir/.build/window-occlusion-keep-alive-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/ComputerUseObservation.swift" "$project_dir/tests/ComputerUseObservationTests.swift" \
  -o "$project_dir/.build/computer-use-observation-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/MacControl/ComputerUseObservation.swift" "$project_dir/tests/ComputerUseObservationAcceptanceTests.swift" \
  -o "$project_dir/.build/computer-use-observation-acceptance-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacControl/SharedLock.swift" "$project_dir/Sources/MacControl/TargetProcessScheduler.swift" \
  "$project_dir/Sources/MacControl/Failure.swift" "$project_dir/Sources/Shared/JSON.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/Sources/MacControl/ComputerUseSessionRegistry.swift" \
  "$project_dir/tests/ComputerUseSessionRegistryTests.swift" \
  -o "$project_dir/.build/computer-use-session-registry-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/BrowserNativeWire.swift" "$project_dir/Sources/Shared/Cancellation.swift" \
  "$project_dir/tests/BrowserNativeWireTests.swift" \
  -o "$project_dir/.build/browser-native-wire-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/Shared/BrowserRequestAccess.swift" "$project_dir/Sources/Shared/BrowserNativeWire.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/tests/BrowserRequestAccessTests.swift" \
  -o "$project_dir/.build/browser-request-access-tests"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/BrowserHost/main.swift" "$project_dir/Sources/Shared/BrowserNativeWire.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" \
  -o "$project_dir/.build/mac-control-browser-host"
node "$project_dir/tests/browser_extension_native_host_e2e.mjs" \
  "$project_dir/.build/mac-control-browser-host"
node "$project_dir/tests/browser_extension_mcp_handshake_e2e.mjs" \
  "$project_dir/.build/mac-control-mcp" "$project_dir/.build/mac-control-browser-host"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir"/Sources/Shared/*.swift "$project_dir/.build/generated/Version.swift" "$project_dir/tests/FakeMCPServer.swift" \
  -o "$project_dir/.build/fake-mcp-server"
swiftc -module-cache-path "$cache" -parse-as-library -D UPDATED \
  "$project_dir"/Sources/Shared/*.swift "$project_dir/.build/generated/Version.swift" "$project_dir/tests/FakeMCPServer.swift" \
  -o "$project_dir/.build/fake-mcp-server-updated"
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/Sources/MacExec/ContainerRuntime.swift" "$project_dir/Sources/MacExec/ProcessRunner.swift" \
  "$project_dir/Sources/Shared/Cancellation.swift" "$project_dir/tests/ContainerRuntimeTests.swift" \
  -o "$project_dir/.build/container-runtime-tests"
(
  set -f; IFS=$line_break
  swiftc -module-cache-path "$cache" -parse-as-library $(project_files "$app_logic_sources") \
    "$project_dir/tests/AppLogicTests.swift" \
    -o "$project_dir/.build/app-logic-tests"
)
swiftc -module-cache-path "$installer_helper_build_dir/module-cache" -parse-as-library \
  "$project_dir/App/Sources/Installer.swift" "$project_dir/tests/InstallerHelperRefreshTests.swift" \
  -o "$installer_helper_build_dir/installer-helper-refresh-tests"

"$project_dir/.build/text-selection-tests"
"$project_dir/.build/terminal-text-tests"
"$project_dir/.build/session-lock-tests"
"$project_dir/.build/operation-prompt-tests"
"$project_dir/.build/curtain-state-tests"
"$project_dir/.build/app-access-policy-tests"
"$project_dir/.build/app-access-policy-enforcement-tests"
"$project_dir/.build/app-access-policy-queued-revocation-tests"
"$project_dir/.build/user-handoff-state-tests"
"$project_dir/.build/user-activity-tests"
"$project_dir/.build/app-approval-tests"
"$project_dir/.build/app-approval-coordinator-tests"
"$project_dir/.build/local-hid-activity-detector-tests"
"$project_dir/.build/frontmost-application-change-detector-tests"
"$project_dir/.build/agent-display-placement-tests"
"$project_dir/.build/display-native-scale-tests"
"$project_dir/.build/agent-display-ipc-tests"
"$project_dir/.build/failure-tests"
# The text recognition here reads only pictures that the test draws.
MACCONTROL_TEST_VISION=1 "$project_dir/.build/screenshot-markup-tests"
"$project_dir/.build/ref-registry-tests"
"$project_dir/.build/menu-bar-extra-discovery-tests"
"$project_dir/.build/runtime-app-version-tests"
"$project_dir/.build/dock-application-item-discovery-tests"
"$project_dir/.build/menu-path-tests"
"$project_dir/.build/window-discovery-tests"
"$project_dir/.build/skylight-window-capture-tests"
"$project_dir/.build/screenshot-window-identity-tests"
"$project_dir/.build/visible-window-cover-tests"
"$project_dir/.build/capability-diagnostics-tests"
"$project_dir/.build/computer-use-sky-click-policy-tests"
"$project_dir/.build/skylight-point-search-tests"
"$project_dir/.build/computer-use-mouse-modifier-tests"
"$project_dir/.build/running-app-selection-tests"
# These clipboards have names of their own, so the person's clipboard is never read or changed.
MACCONTROL_RUN_PRIVATE_PASTEBOARD_RECEIVER_TESTS=1 MACCONTROL_RUN_NAMED_PASTEBOARD_SOURCE_TESTS=1 \
  "$project_dir/.build/clipboard-file-transfer-tests"
"$project_dir/.build/computer-use-drag-path-tests"
"$project_dir/.build/computer-use-post-action-wait-tests"
"$project_dir/.build/computer-use-input-hold-tests"
"$project_dir/.build/pointer-receiver-tests"
"$project_dir/.build/computer-use-zoom-tests"
"$project_dir/.build/visual-stability-tests"
"$project_dir/.build/visual-region-pixel-adapter-tests"
"$project_dir/.build/expected-text-region-tests"
"$project_dir/.build/computer-use-wait-token-commit-tests"
"$project_dir/.build/window-occlusion-keep-alive-tests"
"$project_dir/.build/computer-use-observation-tests"
"$project_dir/.build/computer-use-observation-acceptance-tests"
# Only exercise the OBS-01 runner gate in CI; its AppKit bundle is built after local live opt-in.
MACCONTROL_RUN_OBSERVATION_GUI= MACCONTROL_OBSERVATION_USER_IDLE= \
  python3 -B "$project_dir/tests/test_computer_use_observation_integration.py" --self-test
MACCONTROL_RUN_OBSERVATION_GUI= MACCONTROL_OBSERVATION_USER_IDLE= \
  python3 -B "$project_dir/tests/test_computer_use_observation_integration.py" \
    --server "$project_dir/.build/mac-control-mcp"
"$project_dir/.build/computer-use-session-registry-tests"
"$project_dir/.build/browser-native-wire-tests"
"$project_dir/.build/browser-request-access-tests"
python3 -B "$project_dir/tests/test_browser_native_host_bridge_e2e.py" \
  "$project_dir/.build/mac-control-browser-host"
"$project_dir/.build/shared-lock-tests"
"$project_dir/.build/target-process-scheduler-tests"
"$project_dir/.build/recording-script-tests"
sh "$project_dir/scripts/check-localization.sh"
"$project_dir/.build/container-runtime-tests"
"$project_dir/.build/app-logic-tests"
"$installer_helper_build_dir/installer-helper-refresh-tests"
# Exercise the timeline viewer's strict JSON/frame parser and in-memory model without opening a window or file panel.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/App/Sources/OperationTimelineViewer.swift" \
  "$project_dir/tests/OperationTimelineViewerModelTests.swift" \
  -o "$project_dir/.build/operation-timeline-viewer-model-tests"
"$project_dir/.build/operation-timeline-viewer-model-tests"
# Shows a test icon in the menu bar for about two seconds and checks what macOS keeps of it.
swiftc -module-cache-path "$cache" -parse-as-library \
  "$project_dir/App/Sources/MenuBarStatusIcon.swift" "$project_dir/tests/MenuBarStatusIconTests.swift" \
  -o "$project_dir/.build/menu-bar-status-icon-tests"
"$project_dir/.build/menu-bar-status-icon-tests"
python3 -B "$project_dir/tests/test_operation_timeline_viewer_integration.py" \
  "$project_dir/.build/operation-timeline-viewer-model-tests"
python3 "$project_dir/tests/test_mcp_server.py" "$project_dir/.build/fake-mcp-server"
python3 -B "$project_dir/tests/test_protocol_environment.py"
python3 -B "$project_dir/tests/test_dialog_inspect_stdio_smoke.py" "$project_dir/.build/mac-control-mcp"
python3 -B "$project_dir/tests/test_menu_bar_extras_stdio_smoke.py" "$project_dir/.build/mac-control-mcp"
python3 -B "$project_dir/tests/test_dock_app_item_stdio_smoke.py" "$project_dir/.build/mac-control-mcp"
# Exercise only the Dock acceptance runner gates by default; this starts no MCP server or GUI fixture.
MACCONTROL_RUN_DOCK_APP_ITEM_ACCEPTANCE= MACCONTROL_DOCK_APP_ITEM_USER_IDLE= \
  python3 -B "$project_dir/tests/test_dock_app_item_acceptance.py" --self-test
MACCONTROL_RUN_DOCK_APP_ITEM_ACCEPTANCE= MACCONTROL_DOCK_APP_ITEM_USER_IDLE= \
  python3 -B "$project_dir/tests/test_dock_app_item_acceptance.py"
python3 -B "$project_dir/tests/test_app_approval_elicitation.py" "$parity_build_dir/mac-control-mcp-test-state"
python3 "$project_dir/tests/test_protocol.py" "$project_dir/.build/mac-control-mcp" \
  "$parity_build_dir/mac-control-mcp-test-state"
python3 -B "$project_dir/tests/test_browser_diagnostics_bridge_integration.py" \
  "$project_dir/.build/mac-control-mcp"
python3 "$project_dir/tests/test_browser_extension.py"
python3 "$project_dir/tests/test_init_agents.py"
python3 -B "$project_dir/tests/test_export_diagnostics.py"
# Sandbox tests are skipped when Docker or the sandbox image is not available.
# The host_exec tests run real, harmless commands such as echo and sleep on this Mac.
python3 "$project_dir/tests/test_mac_exec.py" "$project_dir/.build/mac-exec-mcp"
# Harness contract and synthetic receiver tests are offline; the real-app gate stays opt-in.
python3 -B "$project_dir/tests/test_app_compatibility_contract.py"
python3 -B "$project_dir/tests/test_synthetic_chat_fixture.py"
python3 -B "$project_dir/tests/test_synthetic_chat_workflow_integration.py"
python3 -B "$project_dir/tests/test_synthetic_upload_receiver.py"
python3 -B "$project_dir/tests/test_browser_upload_contract_integration.py"
python3 -B "$project_dir/tests/test_app_compatibility.py" --help >/dev/null
MACCONTROL_RUN_APP_COMPATIBILITY= python3 -B "$project_dir/tests/test_app_compatibility.py" line --window-state visible
# Same-Space Chrome acceptance contracts are offline; explicitly clear the live GUI opt-in.
MACCONTROL_RUN_CHROMIUM_OCCLUSION_GUI= python3 -B "$project_dir/tests/test_chromium_window_occlusion_keep_alive.py"
# Delayed-Enter retry policy is offline; explicitly clear its live GUI opt-in.
MACCONTROL_RUN_DELAYED_ENTER_GUI= python3 -B "$project_dir/tests/test_delayed_enter_observation.py"
# The crash-recovery contract tests are offline; the GUI crash scenario remains opt-in.
MACCONTROL_RUN_OCCLUSION_CRASH_RECOVERY= python3 -B "$project_dir/tests/test_occlusion_crash_recovery.py"
# Window occlusion contracts are offline; explicitly clear both live GUI inputs.
MACCONTROL_RUN_OCCLUSION_GUI= MAC_CONTROL_SERVER= python3 -B "$project_dir/tests/test_window_occlusion_keep_alive.py"
# Region-wait contract tests are offline; explicitly clear both opt-in GUI flags.
MACCONTROL_RUN_REGION_WAIT_GUI= MACCONTROL_REGION_WAIT_USER_IDLE= python3 -B "$project_dir/tests/test_region_wait_gui.py"
python3 -B "$project_dir/tests/test_background_input_fixture_runner.py"
python3 -B "$project_dir/tests/test_background_input_fixture.py" --focus-visual-contract
# Numbered OCR screenshot metadata and receiver runner contracts are offline; the synthetic GUI remains opt-in.
MACCONTROL_RUN_VISUAL_CANDIDATE_GUI= MACCONTROL_VISUAL_CANDIDATE_USER_IDLE= python3 -B "$project_dir/tests/test_visual_candidate_gui.py"
python3 -B "$project_dir/tests/test_visual_candidate_gui.py" --contracts
python3 -B "$project_dir/tests/test_clipboard_source_fixture_runner.py"
python3 -B "$project_dir/tests/test_computer_client.py"
python3 -B "$project_dir/tests/test_maccontrol_openai_loop.py"
python3 -B "$project_dir/tests/test_maccontrol_anthropic_loop.py"
python3 -B "$project_dir/tests/test_maccontrol_provider_sdk.py"
python3 -B "$project_dir/tests/test_maccontrol_mcp_session.py"
python3 -B "$project_dir/tests/test_maccontrol_client_questions.py" "$parity_build_dir/mac-control-mcp-test-state"
# Two production MacControlMCPSession clients exercise only the local synthetic Swift fixture and production coordination stores.
python3 -B "$project_dir/tests/test_session01_mcp_clients.py" \
  "$project_dir/.build/session01-synthetic-mcp-server"
# SDK-free provider loops use real local stdio sessions backed only by the synthetic MCP fixture.
python3 -B "$project_dir/tests/test_maccontrol_mcp_transport_e2e.py"
# Native timeline wrappers use caller-owned production sync/async stdio sessions with a synthetic PNG-only fixture.
python3 -B "$project_dir/tests/test_maccontrol_timeline_stdio_e2e.py"
# Read-only local-process discovery uses only initialize/initialized and tools/list; it never calls a tool.
python3 -B "$project_dir/tests/test_maccontrol_mcp_server_discovery.py" \
  "$project_dir/.build/mac-control-mcp"
# Adapter live GUI acceptance is opt-in; this deterministic default path checks syntax and skips before launch.
MACCONTROL_RUN_ADAPTER_GUI= MACCONTROL_ADAPTER_GUI_USER_IDLE= \
  python3 -B "$project_dir/tests/test_computer_client_gui.py"
# AX text-selection contracts are hermetic; explicitly keep the live GUI fixture disabled in CI.
MACCONTROL_RUN_AX_TEXT_SELECTION_GUI= MACCONTROL_AX_TEXT_SELECTION_USER_IDLE= \
  python3 -B "$project_dir/tests/test_ax_text_selection_gui.py"
# Browser workflow and local operation timeline tests are offline.
python3 -B "$project_dir/tests/test_maccontrol_browser_workflow.py"
python3 -B "$project_dir/tests/test_maccontrol_browser_workflow_stdio_e2e.py"
python3 -B "$project_dir/tests/test_maccontrol_browser_workflow_io.py"
python3 -B "$project_dir/tests/test_maccontrol_browser_snapshot_diff.py"
python3 -B "$project_dir/tests/test_maccontrol_operation_timeline.py"
# Run the production browser packager into a unique owner-only .build fixture and inspect its Chrome host manifest.
# A private xcrun shim skips Safari packaging; this never installs or launches a browser.
python3 -B "$project_dir/tests/test_browser_package_native_manifest.py"
# Native AX search-field workflow uses only the caller-injected fake transport.
python3 -B "$project_dir/tests/test_maccontrol_native_app_workflow.py"
python3 -B "$project_dir/tests/test_maccontrol_native_search_recipes.py"
python3 -B "$project_dir/tests/test_maccontrol_native_search_recipes_integration.py"
# Production sync/async stdio clients use only the dedicated synthetic child fixture.
python3 -B "$project_dir/tests/test_maccontrol_native_app_workflow_integration.py"
# Native AX visual handoff is offline; stdio integration uses only a dedicated synthetic screenshot fixture.
python3 -B "$project_dir/tests/test_maccontrol_native_app_visual_handoff.py"
python3 -B "$project_dir/tests/test_maccontrol_native_app_visual_handoff_integration.py"
python3 -B "$project_dir/tests/test_maccontrol_native_app_adapter_adoption.py"
# Finding a chat conversation is offline here: a fake chat window answers, and nothing is ever sent.
python3 -B "$project_dir/tests/test_maccontrol_chat_conversation.py"
python3 -B "$project_dir/tests/test_maccontrol_chat_foreground.py"
