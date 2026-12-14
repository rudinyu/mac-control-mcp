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

private enum FakeNativeInputGate {
    enum IdentityResolution: Equatable {
        case resolved
        case missing
        case ambiguous
    }

    static func dispatch(tool: String,
                         state: AppAccessPolicyStoreState,
                         bundleIdentifier: String?,
                         background: Bool,
                         consumesScreenshotBaseline: Bool,
                         identity: IdentityResolution = .resolved,
                         capturedProcessMatches: Bool = true,
                         activationCount: inout Int,
                         clipboardMutationCount: inout Int,
                         dispatchCount: inout Int) -> Bool {
        guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: tool, background: background,
            consumesScreenshotBaseline: consumesScreenshotBaseline) else { return false }

        if case .legacy = state {
            // Legacy deliberately retains the existing caller's target resolution and routing behavior.
        } else {
            guard identity == .resolved, let bundleIdentifier,
                  (!consumesScreenshotBaseline || capturedProcessMatches),
                  AppAccessPolicyEnforcement.allows(state, bundleIdentifier: bundleIdentifier,
                                                    operations: operations) else { return false }
        }

        if !background { activationCount += 1 }
        if tool == "mac_type_text" && !background ||
            tool == "mac_paste_file" || tool == "mac_paste_clipboard" {
            clipboardMutationCount += 1
        }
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
        check("native input mapping separates foreground, background AX, and screenshot-bound grants",
              AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_mouse", background: false, consumesScreenshotBaseline: true) == [.observation, .foregroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_scroll", background: false, consumesScreenshotBaseline: false) == [.foregroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_type_text", background: true, consumesScreenshotBaseline: false) == [.backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_mouse", background: true, consumesScreenshotBaseline: true) == [.observation, .backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_type_text", background: true, consumesScreenshotBaseline: true) == [.observation, .backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_key", background: true, consumesScreenshotBaseline: true) == [.observation, .backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_paste_file", background: true, consumesScreenshotBaseline: true) == [.observation, .backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_paste_clipboard", background: true, consumesScreenshotBaseline: true) == [.observation, .backgroundInput])
        check("native input mapping rejects unsupported tools and paste routes without a screenshot baseline",
              AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_not_input", background: false, consumesScreenshotBaseline: false) == nil &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_scroll", background: true, consumesScreenshotBaseline: false) == nil &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_paste_clipboard", background: true, consumesScreenshotBaseline: false) == nil)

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

        var nativeActivations = 0
        var nativeClipboardMutations = 0
        var nativeDispatches = 0
        check("foreground mouse passes with observation and foreground grants",
              FakeNativeInputGate.dispatch(
                tool: "mac_mouse", state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: false, consumesScreenshotBaseline: true,
                activationCount: &nativeActivations, clipboardMutationCount: &nativeClipboardMutations,
                dispatchCount: &nativeDispatches) && nativeActivations == 1 && nativeDispatches == 1)
        var foregroundMouseWithoutObservationActivations = 0
        var foregroundMouseWithoutObservationClipboardMutations = 0
        var foregroundMouseWithoutObservationDispatches = 0
        check("foreground mouse with only foreground grant is denied before activation",
              !FakeNativeInputGate.dispatch(
                tool: "mac_mouse", state: managed, bundleIdentifier: sameNameApps[2].bundleIdentifier,
                background: false, consumesScreenshotBaseline: true,
                activationCount: &foregroundMouseWithoutObservationActivations,
                clipboardMutationCount: &foregroundMouseWithoutObservationClipboardMutations,
                dispatchCount: &foregroundMouseWithoutObservationDispatches) &&
                foregroundMouseWithoutObservationActivations == 0 &&
                foregroundMouseWithoutObservationDispatches == 0)
        check("foreground screenshot-bound mouse rejects a mismatched capture process before activation",
              !FakeNativeInputGate.dispatch(
                tool: "mac_mouse", state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: false, consumesScreenshotBaseline: true, capturedProcessMatches: false,
                activationCount: &foregroundMouseWithoutObservationActivations,
                clipboardMutationCount: &foregroundMouseWithoutObservationClipboardMutations,
                dispatchCount: &foregroundMouseWithoutObservationDispatches) &&
                foregroundMouseWithoutObservationActivations == 0 &&
                foregroundMouseWithoutObservationDispatches == 0)
        var foregroundWithoutObservationActivations = 0
        var foregroundWithoutObservationClipboardMutations = 0
        var foregroundWithoutObservationDispatches = 0
        check("foreground scroll does not require observation grant",
              FakeNativeInputGate.dispatch(
                tool: "mac_scroll", state: managed, bundleIdentifier: sameNameApps[2].bundleIdentifier,
                background: false, consumesScreenshotBaseline: false,
                activationCount: &foregroundWithoutObservationActivations,
                clipboardMutationCount: &foregroundWithoutObservationClipboardMutations,
                dispatchCount: &foregroundWithoutObservationDispatches) &&
                foregroundWithoutObservationActivations == 1 && foregroundWithoutObservationDispatches == 1)
        check("background AX input needs background grant without observation grant",
              FakeNativeInputGate.dispatch(
                tool: "mac_type_text", state: managed, bundleIdentifier: sameNameApps[2].bundleIdentifier,
                background: true, consumesScreenshotBaseline: false,
                activationCount: &nativeActivations, clipboardMutationCount: &nativeClipboardMutations,
                dispatchCount: &nativeDispatches) && nativeDispatches == 2)
        let beforeDeniedScreenshotPaste = nativeDispatches
        check("screenshot-bound paste denied before clipboard mutation without observation grant",
              !FakeNativeInputGate.dispatch(
                tool: "mac_paste_file", state: managed, bundleIdentifier: sameNameApps[2].bundleIdentifier,
                background: true, consumesScreenshotBaseline: true,
                activationCount: &nativeActivations, clipboardMutationCount: &nativeClipboardMutations,
                dispatchCount: &nativeDispatches) &&
                nativeClipboardMutations == 0 && nativeDispatches == beforeDeniedScreenshotPaste)
        var allowedPasteClipboardMutations = 0
        var allowedPasteDispatches = 0
        var allowedPasteActivations = 0
        check("screenshot-bound clipboard paste requires and accepts both grants",
              FakeNativeInputGate.dispatch(
                tool: "mac_paste_clipboard", state: managed,
                bundleIdentifier: sameNameApps[1].bundleIdentifier,
                background: true, consumesScreenshotBaseline: true,
                activationCount: &allowedPasteActivations,
                clipboardMutationCount: &allowedPasteClipboardMutations,
                dispatchCount: &allowedPasteDispatches) &&
                allowedPasteActivations == 0 && allowedPasteClipboardMutations == 1 &&
                allowedPasteDispatches == 1)
        check("screenshot-bound mouse denies a capture from another process before dispatch",
              !FakeNativeInputGate.dispatch(
                tool: "mac_mouse", state: managed, bundleIdentifier: sameNameApps[1].bundleIdentifier,
                background: true, consumesScreenshotBaseline: true, capturedProcessMatches: false,
                activationCount: &nativeActivations, clipboardMutationCount: &nativeClipboardMutations,
                dispatchCount: &nativeDispatches) && nativeDispatches == beforeDeniedScreenshotPaste)
        check("missing or ambiguous app identity blocks activation, clipboard mutation, and dispatch",
              !FakeNativeInputGate.dispatch(
                tool: "mac_type_text", state: managed, bundleIdentifier: nil,
                background: false, consumesScreenshotBaseline: false, identity: .missing,
                activationCount: &nativeActivations, clipboardMutationCount: &nativeClipboardMutations,
                dispatchCount: &nativeDispatches) &&
                !FakeNativeInputGate.dispatch(
                    tool: "mac_type_text", state: managed, bundleIdentifier: sameNameApps[0].bundleIdentifier,
                    background: false, consumesScreenshotBaseline: false, identity: .ambiguous,
                    activationCount: &nativeActivations, clipboardMutationCount: &nativeClipboardMutations,
                    dispatchCount: &nativeDispatches) &&
                nativeActivations == 1 && nativeClipboardMutations == 0 &&
                nativeDispatches == beforeDeniedScreenshotPaste)
        var unavailableNativeActivations = 0
        var unavailableNativeClipboardMutations = 0
        var unavailableNativeDispatches = 0
        check("unavailable native-input policy blocks valid targets before any side effect",
              !FakeNativeInputGate.dispatch(
                tool: "mac_paste_clipboard", state: .unavailable,
                bundleIdentifier: sameNameApps[1].bundleIdentifier,
                background: true, consumesScreenshotBaseline: true,
                activationCount: &unavailableNativeActivations,
                clipboardMutationCount: &unavailableNativeClipboardMutations,
                dispatchCount: &unavailableNativeDispatches) &&
                unavailableNativeActivations == 0 && unavailableNativeClipboardMutations == 0 &&
                unavailableNativeDispatches == 0)
        check("unavailable native-input policy also rejects missing identity",
              !FakeNativeInputGate.dispatch(
                tool: "mac_mouse", state: .unavailable, bundleIdentifier: nil,
                background: false, consumesScreenshotBaseline: false, identity: .missing,
                activationCount: &unavailableNativeActivations,
                clipboardMutationCount: &unavailableNativeClipboardMutations,
                dispatchCount: &unavailableNativeDispatches) &&
                unavailableNativeActivations == 0 && unavailableNativeDispatches == 0)
        check("unavailable native-input policy rejects ambiguous identity before clipboard mutation",
              !FakeNativeInputGate.dispatch(
                tool: "mac_paste_file", state: .unavailable,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: true, consumesScreenshotBaseline: true, identity: .ambiguous,
                activationCount: &unavailableNativeActivations,
                clipboardMutationCount: &unavailableNativeClipboardMutations,
                dispatchCount: &unavailableNativeDispatches) &&
                unavailableNativeActivations == 0 && unavailableNativeClipboardMutations == 0 &&
                unavailableNativeDispatches == 0)
        check("legacy native-input route accepts unresolved app identity",
              FakeNativeInputGate.dispatch(
                tool: "mac_type_text", state: .legacy, bundleIdentifier: nil,
                background: false, consumesScreenshotBaseline: false, identity: .missing,
                activationCount: &unavailableNativeActivations,
                clipboardMutationCount: &unavailableNativeClipboardMutations,
                dispatchCount: &unavailableNativeDispatches) &&
                unavailableNativeActivations == 1 && unavailableNativeClipboardMutations == 1 &&
                unavailableNativeDispatches == 1)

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
