import Foundation

private enum FakeVisualAppAccessGate {
    static func dispatchNamedScreenshot(tool: String,
                                        state: AppAccessPolicyStoreState,
                                        bundleIdentifier: String?,
                                        isWindowCapture: Bool,
                                        dispatchCount: inout Int) -> Bool {
        guard tool == "mac_screenshot" || tool == "mac_screenshot_markup" else { return false }
        guard AppAccessPolicyEnforcement.allowsNamedCapture(
            state, bundleIdentifier: bundleIdentifier, isDisplayWide: !isWindowCapture) else { return false }
        dispatchCount += 1
        return true
    }

    static func dispatchComputerUse(state: AppAccessPolicyStoreState,
                                    bundleIdentifier: String?,
                                    action: String,
                                    background: Bool,
                                    dispatchCount: inout Int) -> Bool {
        guard let operations = AppAccessPolicyEnforcement.requiredComputerUseOperations(
            action: action, background: background),
              AppAccessPolicyEnforcement.allows(state, bundleIdentifier: bundleIdentifier,
                                                operations: operations) else { return false }
        dispatchCount += 1
        return true
    }
}

@main
private enum AppAccessPolicyEnforcementTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool) {
        if passed {
            print("ok   \(name)")
        } else {
            failures += 1
            print("FAIL \(name)")
        }
    }

    static func main() throws {
        let schemaActions = ["screenshot", "zoom", "wait_region", "click", "double_click",
                             "triple_click", "right_click", "middle_click", "move", "drag",
                             "scroll", "type", "key"]
        check("policy mapping covers every computer-use action schema value",
              schemaActions.allSatisfy {
                  AppAccessPolicyEnforcement.requiredComputerUseOperations(action: $0,
                                                                            background: true) != nil
              })
        check("unknown computer-use action has no policy mapping",
              AppAccessPolicyEnforcement.requiredComputerUseOperations(action: "not_an_action",
                                                                        background: true) == nil)

        let legacy = AppAccessPolicyStoreState.legacy
        var legacyDispatches = 0
        check("legacy allows named screenshot, computer-use observation, and input",
              FakeVisualAppAccessGate.dispatchNamedScreenshot(
                tool: "mac_screenshot", state: legacy, bundleIdentifier: nil, isWindowCapture: true,
                dispatchCount: &legacyDispatches) &&
                FakeVisualAppAccessGate.dispatchComputerUse(
                    state: legacy, bundleIdentifier: nil, action: "screenshot", background: true,
                    dispatchCount: &legacyDispatches) &&
                FakeVisualAppAccessGate.dispatchComputerUse(
                    state: legacy, bundleIdentifier: nil, action: "click", background: true,
                    dispatchCount: &legacyDispatches) && legacyDispatches == 3)
        check("legacy preserves display-wide screenshot behavior",
              FakeVisualAppAccessGate.dispatchNamedScreenshot(
                tool: "mac_screenshot_markup", state: legacy, bundleIdentifier: nil, isWindowCapture: false,
                dispatchCount: &legacyDispatches) && legacyDispatches == 4)

        let sameNameApps = [
            (displayName: "Notes", bundleIdentifier: "com.example.notes.personal"),
            (displayName: "Notes", bundleIdentifier: "org.example.notes.work"),
            (displayName: "Notes", bundleIdentifier: "net.example.notes.input-only")
        ]
        let policy = try AppAccessPolicy(grantsByBundleIdentifier: [
            sameNameApps[0].bundleIdentifier: AppAccessPolicyGrants(
                observation: true, backgroundInput: false, foregroundInput: true),
            sameNameApps[1].bundleIdentifier: AppAccessPolicyGrants(
                observation: true, backgroundInput: true, foregroundInput: false),
            sameNameApps[2].bundleIdentifier: AppAccessPolicyGrants(
                observation: false, backgroundInput: true, foregroundInput: true)
        ])
        let managed = AppAccessPolicyStoreState.managed(policy)

        var screenshotDispatches = 0
        for tool in ["mac_screenshot", "mac_screenshot_markup"] {
            check("managed \(tool) requires observation grant",
                  FakeVisualAppAccessGate.dispatchNamedScreenshot(
                    tool: tool, state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                    isWindowCapture: true, dispatchCount: &screenshotDispatches))
            let countAfterAllowedCapture = screenshotDispatches
            check("managed \(tool) denies unauthorized app before capture",
                  !FakeVisualAppAccessGate.dispatchNamedScreenshot(
                    tool: tool, state: managed, bundleIdentifier: sameNameApps[2].bundleIdentifier,
                    isWindowCapture: true, dispatchCount: &screenshotDispatches) &&
                    screenshotDispatches == countAfterAllowedCapture)
            check("managed \(tool) rejects unknown target before capture",
                  !FakeVisualAppAccessGate.dispatchNamedScreenshot(
                    tool: tool, state: managed, bundleIdentifier: nil, isWindowCapture: true,
                    dispatchCount: &screenshotDispatches) &&
                    !FakeVisualAppAccessGate.dispatchNamedScreenshot(
                        tool: tool, state: managed, bundleIdentifier: "net.unknown.app",
                        isWindowCapture: true, dispatchCount: &screenshotDispatches) &&
                    screenshotDispatches == countAfterAllowedCapture)
            check("managed \(tool) rejects display-wide capture before capture",
                  !FakeVisualAppAccessGate.dispatchNamedScreenshot(
                    tool: tool, state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                    isWindowCapture: false, dispatchCount: &screenshotDispatches) &&
                    screenshotDispatches == countAfterAllowedCapture)
        }
        check("computer-use screenshot requires observation but no input grant",
              FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                action: "screenshot", background: true, dispatchCount: &screenshotDispatches) &&
                screenshotDispatches == 3)
        check("computer-use zoom requires observation grant",
              FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                action: "zoom", background: true, dispatchCount: &screenshotDispatches) && screenshotDispatches == 4)
        check("managed computer-use screenshot rejects missing and unknown targets",
              !FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: nil, action: "screenshot", background: true,
                dispatchCount: &screenshotDispatches) &&
                !FakeVisualAppAccessGate.dispatchComputerUse(
                    state: managed, bundleIdentifier: "net.unknown.app", action: "screenshot",
                    background: true, dispatchCount: &screenshotDispatches) &&
                screenshotDispatches == 4)

        var inputDispatches = 0
        check("background input requires observation plus background grant",
              FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[1].bundleIdentifier,
                action: "type", background: true, dispatchCount: &inputDispatches) && inputDispatches == 1)
        check("foreground input requires observation plus foreground grant",
              FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                action: "click", background: false, dispatchCount: &inputDispatches) && inputDispatches == 2)
        check("denied managed input is rejected before event dispatch",
              !FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                action: "type", background: true, dispatchCount: &inputDispatches) && inputDispatches == 2)
        var deniedInputDispatches = 0
        check("denied input starts and remains at dispatch count zero",
              !FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                action: "type", background: true, dispatchCount: &deniedInputDispatches) &&
                deniedInputDispatches == 0)
        check("input grant without observation grant is denied before dispatch",
              !FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: sameNameApps[2].bundleIdentifier,
                action: "type", background: true, dispatchCount: &deniedInputDispatches) &&
                deniedInputDispatches == 0)
        check("managed input denies missing and unknown target before dispatch",
              !FakeVisualAppAccessGate.dispatchComputerUse(
                state: managed, bundleIdentifier: nil, action: "click", background: false,
                dispatchCount: &inputDispatches) &&
                !FakeVisualAppAccessGate.dispatchComputerUse(
                    state: managed, bundleIdentifier: "net.unknown.app", action: "click", background: true,
                    dispatchCount: &inputDispatches) && inputDispatches == 2)
        check("same display name keeps different bundle-ID grants separate",
              sameNameApps[0].displayName == sameNameApps[1].displayName &&
                managed.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                               operation: .foregroundInput) &&
                !managed.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                                operation: .backgroundInput) &&
                managed.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier,
                               operation: .backgroundInput) &&
                !managed.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier,
                                operation: .foregroundInput) &&
                !managed.allows(bundleIdentifier: sameNameApps[2].bundleIdentifier,
                                operation: .observation))

        let unavailable = AppAccessPolicyStoreState.unavailable
        var unavailableDispatches = 0
        check("unavailable policy blocks capture and event dispatch",
              !FakeVisualAppAccessGate.dispatchNamedScreenshot(
                tool: "mac_screenshot", state: unavailable, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                isWindowCapture: true, dispatchCount: &unavailableDispatches) &&
                !FakeVisualAppAccessGate.dispatchComputerUse(
                    state: unavailable, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                    action: "click", background: true, dispatchCount: &unavailableDispatches) &&
                unavailableDispatches == 0)

        if failures > 0 {
            fputs("\(failures) app access policy enforcement checks failed\n", stderr)
            exit(1)
        }
        print("All app access policy enforcement checks passed")
    }
}
