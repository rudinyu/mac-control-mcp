# Source files that more than one script compiles, one per line, relative to the project folder.
# Sourced by build-app.sh and ci.sh, which expect $project_dir to be set.

# The sandbox code the app shares with mac-exec, without mac-exec's server entry point.
app_sandbox_sources="Sources/MacExec/ProcessRunner.swift
Sources/MacControl/ScreenshotMarkup.swift
Sources/Shared/CurtainState.swift
Sources/Shared/UserActivity.swift
Sources/Shared/AgentActivityLog.swift
Sources/Shared/OperationPrompt.swift
Sources/Shared/LocalHIDActivityDetector.swift
Sources/Shared/FrontmostApplicationChangeDetector.swift
Sources/Shared/AppAccessPolicy.swift
Sources/Shared/AppApproval.swift
Sources/Shared/ControlReturn.swift
Sources/Shared/AgentDisplayPlacement.swift
Sources/Shared/Cancellation.swift
Sources/Shared/JSON.swift
Sources/MacControl/Failure.swift
Sources/MacControl/SharedLock.swift
Sources/MacExec/ContainerRuntime.swift
Sources/MacExec/PathGuard.swift"

# The app's code that needs no window or Mac state, which tests/AppLogicTests.swift checks.
app_logic_sources="App/Sources/ClientConfig.swift
App/Sources/JSONEdit.swift
App/Sources/RuntimePlan.swift
App/Sources/SetupLogic.swift
App/Sources/UserHandoffCoordinator.swift
Sources/Shared/LocalHIDActivityDetector.swift
Sources/Shared/FrontmostApplicationChangeDetector.swift
Sources/Shared/CurtainState.swift
Sources/Shared/UserActivity.swift
Sources/Shared/AgentActivityLog.swift
Sources/Shared/AgentDisplayPlacement.swift
Sources/Shared/Cancellation.swift
Sources/Shared/JSON.swift
Sources/MacControl/Failure.swift
Sources/MacControl/SharedLock.swift"

# The resolver stays AX-independent; the local model fixture uses AppKit, and only the opt-in fixture uses AX.
menu_path_test_sources="Sources/MacControl/MenuPath.swift
tests/MenuPathTests.swift"
menu_path_appkit_integration_sources="Sources/MacControl/MenuPath.swift
tests/MenuPathAppKitIntegration.swift"
menu_path_ax_integration_sources="Sources/MacControl/MenuPath.swift
tests/MenuPathAXIntegration.swift"
dock_application_item_test_sources="Sources/MacControl/DockApplicationItemDiscovery.swift
tests/DockApplicationItemDiscoveryTests.swift"
runtime_app_version_test_sources="Sources/MacControl/RuntimeAppVersion.swift
tests/RuntimeAppVersionTests.swift"

# Prints each file of a list with the project folder in front, one per line. Use the output in a subshell that
# splits only at line breaks and expands no patterns, so a project folder with spaces or * stays one argument:
#   ( set -f; IFS=$line_break; cmd $(project_files "$list") )
line_break='
'
project_files() {
  printf '%s\n' "$1" | while IFS= read -r file; do printf '%s\n' "$project_dir/$file"; done
}
