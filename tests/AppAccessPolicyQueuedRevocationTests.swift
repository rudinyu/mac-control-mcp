import Darwin
import Foundation

@main
private enum AppAccessPolicyQueuedRevocationTests {
    private static var failures = 0

    private struct QueuedRequestResult {
        let queuedBehindCurrentOwner: Bool
        let acquiredAfterRelease: Bool
        let policyReadWhileHoldingLock: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
    }

    private final class QueuedStopMutationOutcome: @unchecked Sendable {
        // The worker writes before signaling completion; the caller reads only after that signal.
        var cancellationObserved = false
        var acquiredAfterStop = false
        var policyReadCount = 0
        var policyCheckCount = 0
        var dispatchCount = 0
        var unexpectedError = false
    }

    private struct EventGroupRevocationResult {
        let completedGroups: Int
        let refusedBeforeGroup: Int?
        let dispatchCount: Int
    }

    private enum ComputerUseInputRoute {
        case backgroundEventGroups
        case foregroundEventGroups
        case skyLightClick

        var action: String {
            switch self {
            case .backgroundEventGroups, .foregroundEventGroups: "type"
            case .skyLightClick: "click"
            }
        }

        var background: Bool {
            switch self {
            case .backgroundEventGroups, .skyLightClick: true
            case .foregroundEventGroups: false
            }
        }

        var label: String {
            "\(background ? "background" : "foreground") \(action)"
        }
    }

    private struct ComputerUseInputMutationResult {
        let policyReadCount: Int
        let initialGateAllowed: Bool
        let screenTargetIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let completedGroups: Int
        let refusedBeforeGroup: Int?
        let tokenInvalidationCount: Int
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var outcomeUnknownAfterPartialInput: Bool { refusedBeforeGroup != nil && completedGroups > 0 }
    }

    private struct AXActionMutationResult {
        let policyReadWhileHoldingLock: Bool
        let refOwnerMatches: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
    }

    private struct WindowActionMutationResult {
        let policyReadWhileHoldingLock: Bool
        let refOwnerMatches: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
        let delivered: Bool
    }

    private struct AXSelectionMutationResult {
        let policyReadWhileHoldingLock: Bool
        let refOwnerMatches: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
    }

    private struct WebAccessibilityMutationResult {
        let policyReadWhileHoldingLock: Bool
        let entryRouteAllowed: Bool
        let targetIdentityMatches: Bool
        let routeMatches: Bool
        let settersDispatched: Int
        let flagStatuses: [String]
        let refusedBeforeSetter: Int?
        let treeReadCount: Int
        let failureDetailsPreservePartialAcknowledgement: Bool
    }

    private struct MenuMutationResult {
        let policyReadWhileHoldingLock: Bool
        let processIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
        let refusedBeforePress: Int?
    }

    private struct BackgroundKeyMutationResult {
        let policyReadWhileHoldingLock: Bool
        let processIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
    }

    private enum BackgroundKeyDispatchBranch: String, CaseIterable {
        case focusedField = "focused-field key"
        case commandShortcut = "cmd-ctrl shortcut"
    }

    private struct BackgroundKeyAfterEntryMutationResult {
        let branch: BackgroundKeyDispatchBranch
        let policyReadWhileHoldingLock: Bool
        let routeMatches: Bool
        let processIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var completedPairs: Int { keyDownEvents == 1 && keyUpEvents == 1 ? 1 : 0 }
    }

    private struct BackgroundAXTypeTextMutationResult {
        let policyReadCount: Int
        let policyReadWhileHoldingLock: Bool
        let routeMatches: Bool
        let processIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let completedPairs: Int
        let refusedBeforePair: Int?
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var outcomeUnknownAfterPartialInput: Bool { refusedBeforePair != nil && completedPairs > 0 }
    }

    private struct ForegroundKeyMutationResult {
        let policyReadWhileHoldingLock: Bool
        let targetIdentityMatches: Bool
        let foregroundIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let dispatchCount: Int
    }

    private struct ForegroundScrollMutationResult {
        let policyReadWhileHoldingLock: Bool
        let entryPolicyAllowsMutation: Bool
        let targetIdentityMatches: Bool
        let foregroundIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let scrollEventCount: Int
    }

    private struct ForegroundMouseMutationResult {
        let policyReadWhileHoldingLock: Bool
        let entryPolicyAllowsMutation: Bool
        let targetIdentityMatches: Bool
        let foregroundIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let eventCount: Int
    }

    private struct ForegroundTypeTextMutationResult {
        let policyReadWhileHoldingLock: Bool
        let entryPolicyAllowsMutation: Bool
        let preStagePolicyAllowsMutation: Bool
        let targetIdentityMatches: Bool
        let foregroundIdentityMatches: Bool
        let dispatchPolicyAllowsMutation: Bool
        let dispatchPolicyUnavailable: Bool
        let clipboardStaged: Bool
        let pasteEventCount: Int
        let priorClipboardRestored: Bool
        let newerClipboardPreserved: Bool
    }

    private struct PastePayloadMutationResult {
        let policyReadWhileHoldingLock: Bool
        let entryPolicyAllowsMutation: Bool
        let routeMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let foregroundIdentityMatches: Bool
        let screenshotTokenMatches: Bool
        let windowIdentityMatches: Bool
        let preStagePolicyAllowsMutation: Bool
        let policyUnavailable: Bool
        let clipboardStageCount: Int
        let dispatchPolicyAllowsMutation: Bool
        let dispatchPolicyUnavailable: Bool
        let dispatchTargetIdentityMatches: Bool
        let dispatchScreenshotWindowIdentityMatches: Bool
        let dispatchForegroundIdentityMatches: Bool
        let dispatchScreenshotTokenMatches: Bool
        let dispatchWindowIdentityMatches: Bool
        let commandVDispatchCount: Int
        let pasteEventCount: Int
        let clipboardRestored: Bool
        let clipboardChangePreserved: Bool
    }

    private struct VisualKeyMutationResult {
        let policyReadWhileHoldingLock: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let dispatchCount: Int
    }

    private struct VisualKeyAfterEntryMutationResult {
        let policyReadWhileHoldingLock: Bool
        let routeMatches: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var completedPairs: Int { keyDownEvents == 1 && keyUpEvents == 1 ? 1 : 0 }
    }

    private struct VisualMouseClickMutationResult {
        let policyReadWhileHoldingLock: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let mouseMoveEvents: Int
        let leftMouseDownEvents: Int
        let leftMouseUpEvents: Int

        var dispatchCount: Int {
            mouseMoveEvents + leftMouseDownEvents + leftMouseUpEvents
        }
    }

    private struct VisualMouseRightClickMutationResult {
        let policyReadWhileHoldingLock: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let foregroundIsKnownOtherApp: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let mouseMoveEvents: Int
        let rightMouseDownEvents: Int
        let rightMouseUpEvents: Int

        var dispatchCount: Int {
            mouseMoveEvents + rightMouseDownEvents + rightMouseUpEvents
        }
    }

    private struct VisualMouseDoubleClickMutationResult {
        let policyReadWhileHoldingLock: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let foregroundIsKnownOtherApp: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let mouseMoveEvents: Int
        let leftMouseDownEvents: Int
        let leftMouseUpEvents: Int

        var dispatchCount: Int {
            mouseMoveEvents + leftMouseDownEvents + leftMouseUpEvents
        }
    }

    private struct VisualMouseDragMutationResult {
        let policyReadWhileHoldingLock: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let foregroundIsKnownOtherApp: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let mouseMoveEvents: Int
        let leftMouseDownEvents: Int
        let leftMouseDraggedEvents: Int
        let leftMouseUpEvents: Int

        var dispatchCount: Int {
            mouseMoveEvents + leftMouseDownEvents + leftMouseDraggedEvents + leftMouseUpEvents
        }
    }

    private struct VisualMouseMoveMutationResult {
        let policyReadWhileHoldingLock: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let foregroundIsKnownOtherApp: Bool
        let policyAllowsMutation: Bool
        let tokenConsumed: Bool
        let mouseMoveEvents: Int

        var dispatchCount: Int { mouseMoveEvents }
    }

    private struct VisualTypeTextMutationResult {
        let policyReadCount: Int
        let policyReadWhileHoldingLock: Bool
        let routeMatches: Bool
        let screenshotTokenMatchedBeforeFirstPair: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let policyAllowsMutation: Bool
        let completedPairs: Int
        let refusedBeforePair: Int?
        let tokenConsumptionCount: Int
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var outcomeUnknownAfterPartialInput: Bool { refusedBeforePair != nil && completedPairs > 0 }
    }

    private struct SkyLightKeyboardMutationResult {
        let policyReadCount: Int
        let screenshotRouteMatches: Bool
        let targetIdentityMatches: Bool
        let windowIdentityMatches: Bool
        let windowIDMatches: Bool
        let foregroundIdentityMatches: Bool
        let windowRouteMatches: Bool
        let responderRouteMatches: Bool
        let policyAllowsMutation: Bool
        let completedPairs: Int
        let refusedBeforePair: Int?
        let tokenConsumptionCount: Int
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var outcomeUnknownAfterPartialInput: Bool { refusedBeforePair != nil && completedPairs > 0 }
    }

    private struct WindowedSkyLightKeyboardMutationResult {
        let policyReadCount: Int
        let screenshotTokenMatchedBeforeFirstPair: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let windowIDMatches: Bool
        let foregroundPIDMatches: Bool
        let responderRouteMatches: Bool
        let policyAllowsMutation: Bool
        let completedPairs: Int
        let refusedBeforePair: Int?
        let tokenConsumptionCount: Int
        let tokenConsumptionFailed: Bool
        let keyDownEvents: Int
        let keyUpEvents: Int

        var dispatchCount: Int { keyDownEvents + keyUpEvents }
        var outcomeUnknownAfterPartialInput: Bool { refusedBeforePair != nil && completedPairs > 0 }
        var outcomeUnknownAfterInput: Bool { tokenConsumptionFailed || outcomeUnknownAfterPartialInput }
    }

    private struct SkyLightMouseMutationResult {
        let policyReadWhileHoldingLock: Bool
        let exactRouteMatches: Bool
        let screenshotTokenMatches: Bool
        let screenshotWindowIDMatches: Bool
        let targetIdentityMatches: Bool
        let screenshotWindowIdentityMatches: Bool
        let foregroundIdentityMatches: Bool
        let foregroundIsKnownOtherApp: Bool
        let policyAllowsMutation: Bool
        let authorizationAllowed: Bool
        let tokenConsumptionCount: Int
        let leftMouseDownEvents: Int
        let leftMouseUpEvents: Int
        let clickStates: [Int]

        var tokenPreserved: Bool { tokenConsumptionCount == 0 }
        var dispatchCount: Int { leftMouseDownEvents + leftMouseUpEvents }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-control-policy-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let targetBundleID = "com.example.queued-target"
        let controlBundleID = "com.example.allowed-control"
        let initialPolicy = try AppAccessPolicy(grantsByBundleIdentifier: [
            targetBundleID: allowedGrants,
            controlBundleID: allowedGrants
        ])
        try AppAccessPolicyStore.save(initialPolicy, at: root)

        let initialState = AppAccessPolicyStore.load(at: root)
        let mutationOperations = AppAccessPolicyEnforcement.requiredComputerUseOperations(
            action: "click", background: true) ?? []
        check("background computer-use click maps to observation plus background input",
              mutationOperations == [.observation, .backgroundInput])
        check("both synthetic apps begin with allowed mutation grants",
              allowsMutation(initialState, bundleIdentifier: targetBundleID, operations: mutationOperations) &&
                allowsMutation(initialState, bundleIdentifier: controlBundleID, operations: mutationOperations))

        let revokedPolicy = try AppAccessPolicyEditor.updating(
            policy: initialPolicy, bundleIdentifier: targetBundleID,
            operation: .backgroundInput, allowed: false)
        let revokedObservationPolicy = try AppAccessPolicyEditor.updating(
            policy: initialPolicy, bundleIdentifier: targetBundleID,
            operation: .observation, allowed: false)
        let allowedMenuPolicy = try AppAccessPolicyEditor.updating(
            policy: initialPolicy, bundleIdentifier: targetBundleID,
            operation: .foregroundInput, allowed: true)
        let revokedMenuPolicy = try AppAccessPolicyEditor.updating(
            policy: allowedMenuPolicy, bundleIdentifier: targetBundleID,
            operation: .foregroundInput, allowed: false)
        let foregroundKeyAllowedPolicy = try AppAccessPolicyEditor.updating(
            policy: initialPolicy, bundleIdentifier: targetBundleID,
            operation: .foregroundInput, allowed: true)
        let revokedForegroundKeyPolicy = try AppAccessPolicyEditor.updating(
            policy: foregroundKeyAllowedPolicy, bundleIdentifier: targetBundleID,
            operation: .foregroundInput, allowed: false)

        guard let toolARoute = AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_ui_tree"),
              let toolBRoute = AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_resolve") else {
            throw TestFailure.missingAXObservationRoute
        }
        let toolATarget = AppAccessPolicyAXTargetResolution.identified(AppAccessPolicyAXProcessIdentity(
            pid: 420, processStartSeconds: 1_700_000_000, processStartMicroseconds: 123,
            bundleIdentifier: targetBundleID))
        let controlTarget = AppAccessPolicyAXTargetResolution.identified(AppAccessPolicyAXProcessIdentity(
            pid: 421, processStartSeconds: 1_700_000_001, processStartMicroseconds: 456,
            bundleIdentifier: controlBundleID))
        var toolADispatchCount = 0
        let toolAAllowed = AppAccessPolicyEnforcement.allowsAXObservationRequest(
            state: AppAccessPolicyStore.load(at: root), route: toolARoute, target: toolATarget)
        if toolAAllowed { toolADispatchCount += 1 }
        check("mac_ui_tree synthetic tool dispatches with the shared observation grant",
              toolARoute != toolBRoute && toolAAllowed && toolADispatchCount == 1)

        try AppAccessPolicyStore.save(revokedObservationPolicy, at: root)
        let policyReloadedByToolB = AppAccessPolicyStore.load(at: root)
        var toolBDispatchCount = 0
        let toolBAllowed = AppAccessPolicyEnforcement.allowsAXObservationRequest(
            state: policyReloadedByToolB, route: toolBRoute, target: toolATarget)
        if toolBAllowed { toolBDispatchCount += 1 }
        var controlDispatchCount = 0
        let controlAllowed = AppAccessPolicyEnforcement.allowsAXObservationRequest(
            state: policyReloadedByToolB, route: toolBRoute, target: controlTarget)
        if controlAllowed { controlDispatchCount += 1 }
        check("mac_menu_resolve reloads the shared store and blocks the revoked target before dispatch",
              toolBRoute.requiredOperations == [.observation] && !toolBAllowed && toolBDispatchCount == 0)
        check("revocation remains scoped to the target bundle ID",
              controlAllowed && controlDispatchCount == 1)
        try AppAccessPolicyStore.save(initialPolicy, at: root)

        let revokedResult = try runQueuedMutation(
            bundleIdentifier: targetBundleID, operations: mutationOperations, at: root,
            whileRequestQueued: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
        check("mutation is queued behind the actual shared input lock", revokedResult.queuedBehindCurrentOwner)
        check("queued mutation acquires the lock after the current lock owner releases it",
              revokedResult.acquiredAfterRelease)
        check("updated policy is loaded while the queued request holds the lock",
              revokedResult.policyReadWhileHoldingLock)
        check("queued mutation reads the revoked grant and does not dispatch",
              !revokedResult.policyAllowsMutation && revokedResult.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let groupRevocationResult = try runGroupedMutation(
            bundleIdentifier: targetBundleID, operations: mutationOperations,
            groupCount: 3, at: root,
            afterDispatchingGroup: { groupIndex in
                if groupIndex == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            })
        check("current grant is re-read at each event-group boundary under the input lock",
              groupRevocationResult.refusedBeforeGroup == 2)
        check("revocation between event groups prevents every later dispatch",
              groupRevocationResult.completedGroups == 1 && groupRevocationResult.dispatchCount == 1)

        let refusedBeforeFirstGroup = try runGroupedMutation(
            bundleIdentifier: targetBundleID, operations: mutationOperations,
            groupCount: 3, at: root, afterDispatchingGroup: { _ in })
        check("grant refusal before the first group has known zero delivery",
              refusedBeforeFirstGroup.refusedBeforeGroup == 1 &&
                refusedBeforeFirstGroup.completedGroups == 0 &&
                refusedBeforeFirstGroup.dispatchCount == 0)

        let groupedAllowedControl = try runGroupedMutation(
            bundleIdentifier: controlBundleID, operations: mutationOperations,
            groupCount: 3, at: root, afterDispatchingGroup: { _ in })
        check("unchanged grant permits all bounded event groups",
              groupedAllowedControl.refusedBeforeGroup == nil &&
                groupedAllowedControl.completedGroups == 3 &&
                groupedAllowedControl.dispatchCount == 3)

        guard let backgroundTextOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_type_text", background: true, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background AX text uses the exact backgroundInput-only grant",
              backgroundTextOperations == [.backgroundInput])

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        var deniedTextDownEvents = 0
        var deniedTextUpEvents = 0
        let textRefusedBeforeFirstPair = try runGroupedMutation(
            bundleIdentifier: targetBundleID, operations: backgroundTextOperations,
            groupCount: 3, at: root, afterDispatchingGroup: { _ in
                deniedTextDownEvents += 1
                deniedTextUpEvents += 1
            })
        check("revoked text grant before the first key pair has known zero delivery",
              textRefusedBeforeFirstPair.refusedBeforeGroup == 1 &&
                textRefusedBeforeFirstPair.completedGroups == 0 &&
                textRefusedBeforeFirstPair.dispatchCount == 0 &&
                deniedTextDownEvents == 0 && deniedTextUpEvents == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        var textDownEvents = 0
        var textUpEvents = 0
        let textRevokedAfterFirstPair = try runGroupedMutation(
            bundleIdentifier: targetBundleID, operations: backgroundTextOperations,
            groupCount: 3, at: root,
            afterDispatchingGroup: { pairIndex in
                // Each accepted synthetic pair is indivisible: count its matching key-up
                // before making a revocation visible to the next boundary.
                textDownEvents += 1
                textUpEvents += 1
                if pairIndex == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            })
        check("revocation after a complete key pair stops before the next pair",
              textRevokedAfterFirstPair.refusedBeforeGroup == 2 &&
                textRevokedAfterFirstPair.completedGroups == 1 &&
                textRevokedAfterFirstPair.dispatchCount == 1 &&
                textDownEvents == 1 && textUpEvents == 1)

        guard let backgroundAXPressOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_ax_action", background: true, consumesScreenshotBaseline: false,
            action: "press"),
              let foregroundAXFocusOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_ax_action", background: false, consumesScreenshotBaseline: false,
                action: "focus") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("AX action route maps background press and foreground focus to their exact grants",
              backgroundAXPressOperations == [.backgroundInput] &&
                foregroundAXFocusOperations == [.foregroundInput])
        let axRefIdentity = AppAccessPolicyAXProcessIdentity(
            pid: 410, processStartSeconds: 900, processStartMicroseconds: 21,
            bundleIdentifier: targetBundleID)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let windowActionEntryState = AppAccessPolicyStore.load(at: root)
        let revokedWindowAction = try runWindowActionMutation(
            entryState: windowActionEntryState, action: "move", background: true,
            targetIdentity: axRefIdentity, refOwnerIdentity: axRefIdentity, at: root,
            beforePolicyRead: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
        check("mac_window reloads its backgroundInput grant under the input lock before dispatch",
              revokedWindowAction.policyReadWhileHoldingLock && revokedWindowAction.refOwnerMatches &&
                !revokedWindowAction.policyAllowsMutation && revokedWindowAction.dispatchCount == 0 &&
                !revokedWindowAction.delivered)
        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let focusActionEntryState = AppAccessPolicyStore.load(at: root)
        let revokedAfterWindowMutation = try runWindowActionMutation(
            entryState: focusActionEntryState, action: "focus", background: false,
            targetIdentity: axRefIdentity, refOwnerIdentity: axRefIdentity, at: root,
            mutationAlreadyDispatched: true,
            beforePolicyRead: { try AppAccessPolicyStore.save(revokedMenuPolicy, at: root) })
        check("mac_window policy refusal at a later dispatch retains prior delivery evidence",
              revokedAfterWindowMutation.policyReadWhileHoldingLock &&
                revokedAfterWindowMutation.refOwnerMatches &&
                !revokedAfterWindowMutation.policyAllowsMutation &&
                revokedAfterWindowMutation.dispatchCount == 0 &&
                revokedAfterWindowMutation.delivered)

        for route in [ComputerUseInputRoute.backgroundEventGroups,
                      .foregroundEventGroups, .skyLightClick] {
            let routeAllowedPolicy = route.background ? initialPolicy : foregroundKeyAllowedPolicy
            let operations = AppAccessPolicyEnforcement.requiredComputerUseOperations(
                action: route.action, background: route.background) ?? []
            check("computer-use \(route.label) maps its exact observation/input route",
                  operations == [.observation, route.background ? .backgroundInput : .foregroundInput])

            try AppAccessPolicyStore.save(routeAllowedPolicy, at: root)
            let managedComputerUseEntry = AppAccessPolicyStore.load(at: root)
            let downgradedAtInitialGate = try runComputerUseInputMutation(
                route: route, entryPolicyState: managedComputerUseEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 3, at: root,
                beforeInitialGate: { try removeManagedPolicy(at: root) })
            check("managed computer-use \(route.label) entry rejects legacy at the initial input gate and preserves token",
                  !downgradedAtInitialGate.initialGateAllowed &&
                    downgradedAtInitialGate.completedGroups == 0 &&
                    downgradedAtInitialGate.dispatchCount == 0 &&
                    downgradedAtInitialGate.tokenInvalidationCount == 0)

            try AppAccessPolicyStore.save(routeAllowedPolicy, at: root)
            let managedBeforeFirstGroupEntry = AppAccessPolicyStore.load(at: root)
            let downgradedBeforeFirstGroup = try runComputerUseInputMutation(
                route: route, entryPolicyState: managedBeforeFirstGroupEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 3, at: root,
                beforeGroup: { group in if group == 1 { try removeManagedPolicy(at: root) } })
            check("managed computer-use \(route.label) downgrade before its first safety group posts zero events",
                  downgradedBeforeFirstGroup.initialGateAllowed &&
                    downgradedBeforeFirstGroup.refusedBeforeGroup == 1 &&
                    downgradedBeforeFirstGroup.completedGroups == 0 &&
                    downgradedBeforeFirstGroup.dispatchCount == 0 &&
                    downgradedBeforeFirstGroup.tokenInvalidationCount == 1)

            try AppAccessPolicyStore.save(routeAllowedPolicy, at: root)
            let managedAfterOneGroupEntry = AppAccessPolicyStore.load(at: root)
            let downgradedAfterOneGroup = try runComputerUseInputMutation(
                route: route, entryPolicyState: managedAfterOneGroupEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 3, at: root,
                afterGroup: { group in if group == 1 { try removeManagedPolicy(at: root) } })
            check("managed computer-use \(route.label) downgrade after one group completes its pair and reports unknown",
                  downgradedAfterOneGroup.initialGateAllowed &&
                    downgradedAfterOneGroup.refusedBeforeGroup == 2 &&
                    downgradedAfterOneGroup.completedGroups == 1 &&
                    downgradedAfterOneGroup.keyDownEvents == 1 &&
                    downgradedAfterOneGroup.keyUpEvents == 1 &&
                    downgradedAfterOneGroup.dispatchCount == 2 &&
                    downgradedAfterOneGroup.tokenInvalidationCount == 1 &&
                    downgradedAfterOneGroup.outcomeUnknownAfterPartialInput)

            try AppAccessPolicyStore.save(routeAllowedPolicy, at: root)
            let managedUnavailableEntry = AppAccessPolicyStore.load(at: root)
            let unavailableAtGroup = try runComputerUseInputMutation(
                route: route, entryPolicyState: managedUnavailableEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try markPolicyUnavailable(at: root) } })
            check("managed computer-use \(route.label) refuses unavailable policy before the next pair",
                  unavailableAtGroup.refusedBeforeGroup == 1 &&
                    unavailableAtGroup.completedGroups == 0 &&
                    unavailableAtGroup.dispatchCount == 0)

            try AppAccessPolicyStore.save(routeAllowedPolicy, at: root)
            let managedRevocationEntry = AppAccessPolicyStore.load(at: root)
            let routeRevokedPolicy = route.background ? revokedPolicy : revokedForegroundKeyPolicy
            let revokedAfterOneGroup = try runComputerUseInputMutation(
                route: route, entryPolicyState: managedRevocationEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 3, at: root,
                afterGroup: { group in if group == 1 { try AppAccessPolicyStore.save(routeRevokedPolicy, at: root) } })
            check("managed computer-use \(route.label) grant revocation blocks later groups with a complete prior pair",
                  revokedAfterOneGroup.refusedBeforeGroup == 2 &&
                    revokedAfterOneGroup.completedGroups == 1 &&
                    revokedAfterOneGroup.keyDownEvents == 1 &&
                    revokedAfterOneGroup.keyUpEvents == 1 &&
                    revokedAfterOneGroup.dispatchCount == 2 &&
                    revokedAfterOneGroup.outcomeUnknownAfterPartialInput)

            try AppAccessPolicyStore.save(routeAllowedPolicy, at: root)
            let managedObservationEntry = AppAccessPolicyStore.load(at: root)
            let observationRevoked = try runComputerUseInputMutation(
                route: route, entryPolicyState: managedObservationEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try AppAccessPolicyStore.save(revokedObservationPolicy, at: root) } })
            check("managed computer-use \(route.label) exact route refuses a revoked observation grant",
                  observationRevoked.refusedBeforeGroup == 1 &&
                    observationRevoked.completedGroups == 0 &&
                    observationRevoked.dispatchCount == 0)

            try removeManagedPolicy(at: root)
            let legacyComputerUseEntry = AppAccessPolicyStore.load(at: root)
            let legacyCompatibility = try runComputerUseInputMutation(
                route: route, entryPolicyState: legacyComputerUseEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 2, at: root)
            check("legacy computer-use \(route.label) policy behavior completes pairs and invalidates token once",
                  legacyCompatibility.initialGateAllowed && legacyCompatibility.policyAllowsMutation &&
                    legacyCompatibility.completedGroups == 2 &&
                    legacyCompatibility.keyDownEvents == 2 && legacyCompatibility.keyUpEvents == 2 &&
                    legacyCompatibility.dispatchCount == 4 &&
                    legacyCompatibility.tokenInvalidationCount == 1)

            try removeManagedPolicy(at: root)
            let legacyToManagedEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedAllowed = try runComputerUseInputMutation(
                route: route, entryPolicyState: legacyToManagedEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try AppAccessPolicyStore.save(routeAllowedPolicy, at: root) } })
            check("legacy computer-use \(route.label) entry continues only with the exact managed route grant and validated identity",
                  legacyToManagedAllowed.policyAllowsMutation &&
                    legacyToManagedAllowed.screenTargetIdentityMatches &&
                    legacyToManagedAllowed.completedGroups == 2 &&
                    legacyToManagedAllowed.dispatchCount == 4)

            try removeManagedPolicy(at: root)
            let legacyToManagedRevokedEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedRevoked = try runComputerUseInputMutation(
                route: route, entryPolicyState: legacyToManagedRevokedEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try AppAccessPolicyStore.save(routeRevokedPolicy, at: root) } })
            check("legacy computer-use \(route.label) entry cannot inherit a revoked managed grant",
                  legacyToManagedRevoked.refusedBeforeGroup == 1 &&
                    legacyToManagedRevoked.completedGroups == 0 &&
                    legacyToManagedRevoked.dispatchCount == 0)

            let reusedProcessIdentity = AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid,
                processStartSeconds: axRefIdentity.processStartSeconds + 1,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: axRefIdentity.bundleIdentifier)
            try removeManagedPolicy(at: root)
            let legacyToManagedMismatchEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedMismatch = try runComputerUseInputMutation(
                route: route, entryPolicyState: legacyToManagedMismatchEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: reusedProcessIdentity,
                pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try AppAccessPolicyStore.save(routeAllowedPolicy, at: root) } })
            check("legacy computer-use \(route.label) entry rejects a reused PID/process-start identity",
                  !legacyToManagedMismatch.screenTargetIdentityMatches &&
                    legacyToManagedMismatch.refusedBeforeGroup == 1 &&
                    legacyToManagedMismatch.completedGroups == 0 &&
                    legacyToManagedMismatch.dispatchCount == 0)

            try removeManagedPolicy(at: root)
            let legacyToManagedMissingIdentityEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedMissingIdentity = try runComputerUseInputMutation(
                route: route, entryPolicyState: legacyToManagedMissingIdentityEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: nil,
                pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try AppAccessPolicyStore.save(routeAllowedPolicy, at: root) } })
            check("legacy computer-use \(route.label) entry rejects a missing live target identity",
                  legacyToManagedMissingIdentity.refusedBeforeGroup == 1 &&
                    legacyToManagedMissingIdentity.completedGroups == 0 &&
                    legacyToManagedMissingIdentity.dispatchCount == 0)

            try removeManagedPolicy(at: root)
            let unvalidatedSurfaceEntry = AppAccessPolicyStore.load(at: root)
            let unvalidatedSurface = try runComputerUseInputMutation(
                route: route, entryPolicyState: unvalidatedSurfaceEntry, operations: operations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenTargetValidated: false, pairCount: 2, at: root,
                beforeGroup: { group in if group == 1 { try AppAccessPolicyStore.save(routeAllowedPolicy, at: root) } })
            check("computer-use \(route.label) refuses a target whose screenshot PID/process/window validation did not succeed",
                  !unvalidatedSurface.initialGateAllowed &&
                    unvalidatedSurface.completedGroups == 0 &&
                    unvalidatedSurface.dispatchCount == 0 &&
                    unvalidatedSurface.tokenInvalidationCount == 0)
        }

        guard let webAccessibilityRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_prepare_web_accessibility"),
              let webAccessibilityTreeRoute = AppAccessPolicyEnforcement.axObservationRoute(
                tool: "mac_ui_tree") else {
            throw TestFailure.missingAXObservationRoute
        }
        check("web Accessibility setter route requires observation plus background input, while its tree requires observation",
              webAccessibilityRoute.requiredOperations == [.observation, .backgroundInput] &&
                webAccessibilityTreeRoute.requiredOperations == [.observation])
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let webAccessibilityEntryState = AppAccessPolicyStore.load(at: root)
        check("web Accessibility entry policy authorizes the exact synthetic target",
              AppAccessPolicyEnforcement.allowsAXObservationRequest(
                state: webAccessibilityEntryState, route: webAccessibilityRoute,
                target: .identified(axRefIdentity)))

        let revokedBeforeWebAccessibilitySetter = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: { try AppAccessPolicyStore.save(revokedPolicy, at: root) },
            afterDispatchingSetter: { _ in })
        check("web Accessibility rechecks a revoked grant before the first flag setter",
              revokedBeforeWebAccessibilitySetter.policyReadWhileHoldingLock &&
                revokedBeforeWebAccessibilitySetter.entryRouteAllowed &&
                revokedBeforeWebAccessibilitySetter.targetIdentityMatches &&
                revokedBeforeWebAccessibilitySetter.routeMatches &&
                revokedBeforeWebAccessibilitySetter.settersDispatched == 0 &&
                revokedBeforeWebAccessibilitySetter.refusedBeforeSetter == 1)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let downgradedBeforeWebAccessibilitySetter = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: { try removeManagedPolicy(at: root) },
            afterDispatchingSetter: { _ in })
        check("managed web Accessibility entry fails closed after downgrade before the first setter",
              downgradedBeforeWebAccessibilitySetter.entryRouteAllowed &&
                downgradedBeforeWebAccessibilitySetter.settersDispatched == 0 &&
                downgradedBeforeWebAccessibilitySetter.flagStatuses[0] == "permission_denied" &&
                downgradedBeforeWebAccessibilitySetter.refusedBeforeSetter == 1 &&
                downgradedBeforeWebAccessibilitySetter.treeReadCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let downgradedBetweenWebAccessibilitySetters = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: {},
            afterDispatchingSetter: { setterIndex in
                if setterIndex == 1 { try removeManagedPolicy(at: root) }
            })
        check("managed web Accessibility downgrade after one setter blocks later setters and tree reads",
              downgradedBetweenWebAccessibilitySetters.entryRouteAllowed &&
                downgradedBetweenWebAccessibilitySetters.settersDispatched == 1 &&
                downgradedBetweenWebAccessibilitySetters.flagStatuses == ["accepted", "permission_denied"] &&
                downgradedBetweenWebAccessibilitySetters.refusedBeforeSetter == 2 &&
                downgradedBetweenWebAccessibilitySetters.treeReadCount == 0 &&
                downgradedBetweenWebAccessibilitySetters.failureDetailsPreservePartialAcknowledgement)

        try removeManagedPolicy(at: root)
        let legacyWebAccessibility = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            targetCapturedAtEntry: false,
            afterEntryCheck: {}, afterDispatchingSetter: { _ in })
        check("legacy web Accessibility entry retains its behavior while policy stays legacy",
              legacyWebAccessibility.entryRouteAllowed &&
                legacyWebAccessibility.settersDispatched == 2 &&
                legacyWebAccessibility.flagStatuses == ["accepted", "accepted"] &&
                legacyWebAccessibility.refusedBeforeSetter == nil &&
                legacyWebAccessibility.treeReadCount == 1)

        let legacyToManagedWebAccessibility = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            targetCapturedAtEntry: false,
            afterEntryCheck: { try AppAccessPolicyStore.save(initialPolicy, at: root) },
            afterDispatchingSetter: { _ in })
        check("legacy web Accessibility entry without captured identity fails closed if policy becomes managed",
              legacyToManagedWebAccessibility.entryRouteAllowed &&
                legacyToManagedWebAccessibility.settersDispatched == 0 &&
                legacyToManagedWebAccessibility.refusedBeforeSetter == 1 &&
                legacyToManagedWebAccessibility.treeReadCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let revokedBetweenWebAccessibilitySetters = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: {},
            afterDispatchingSetter: { setterIndex in
                if setterIndex == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            })
        check("web Accessibility preserves the first setter acknowledgement and blocks the second after revocation",
              revokedBetweenWebAccessibilitySetters.policyReadWhileHoldingLock &&
                revokedBetweenWebAccessibilitySetters.entryRouteAllowed &&
                revokedBetweenWebAccessibilitySetters.settersDispatched == 1 &&
                revokedBetweenWebAccessibilitySetters.flagStatuses == ["accepted", "permission_denied"] &&
                revokedBetweenWebAccessibilitySetters.refusedBeforeSetter == 2 &&
                revokedBetweenWebAccessibilitySetters.treeReadCount == 1)

        let observationRevokedPolicy = try AppAccessPolicyEditor.updating(
            policy: initialPolicy, bundleIdentifier: targetBundleID,
            operation: .observation, allowed: false)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let observationRevokedBetweenWebAccessibilitySetters = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: {},
            afterDispatchingSetter: { setterIndex in
                if setterIndex == 1 { try AppAccessPolicyStore.save(observationRevokedPolicy, at: root) }
            })
        check("web Accessibility returns no tree after observation is revoked and retains its accepted first flag",
              observationRevokedBetweenWebAccessibilitySetters.settersDispatched == 1 &&
                observationRevokedBetweenWebAccessibilitySetters.flagStatuses == ["accepted", "permission_denied"] &&
                observationRevokedBetweenWebAccessibilitySetters.treeReadCount == 0 &&
                observationRevokedBetweenWebAccessibilitySetters.failureDetailsPreservePartialAcknowledgement)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let unavailableWebAccessibility = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: { try markPolicyUnavailable(at: root) },
            afterDispatchingSetter: { _ in })
        check("web Accessibility policy becoming unavailable after entry blocks setters and tree reads",
              unavailableWebAccessibility.entryRouteAllowed &&
                unavailableWebAccessibility.settersDispatched == 0 &&
                unavailableWebAccessibility.treeReadCount == 0)

        let mismatchedWebAccessibilityIdentities = [
            AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid + 1,
                processStartSeconds: axRefIdentity.processStartSeconds,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: targetBundleID),
            AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid,
                processStartSeconds: axRefIdentity.processStartSeconds + 1,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: targetBundleID),
            AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid,
                processStartSeconds: axRefIdentity.processStartSeconds,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: controlBundleID)
        ]
        for (index, mismatchedIdentity) in mismatchedWebAccessibilityIdentities.enumerated() {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let mismatch = try runWebAccessibilityMutation(
                bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
                treeRoute: webAccessibilityTreeRoute,
                expectedIdentity: axRefIdentity, currentTargetIdentity: mismatchedIdentity, at: root,
                afterEntryCheck: {}, afterDispatchingSetter: { _ in })
            let dimension = ["PID", "process-start", "bundle"][index]
            check("web Accessibility refuses a changed target \(dimension) before either setter",
                  mismatch.entryRouteAllowed && !mismatch.targetIdentityMatches &&
                    mismatch.settersDispatched == 0 && mismatch.treeReadCount == 0)
        }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedWebAccessibility = try runWebAccessibilityMutation(
            bundleIdentifier: targetBundleID, route: webAccessibilityRoute,
            treeRoute: webAccessibilityTreeRoute,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity, at: root,
            afterEntryCheck: {}, afterDispatchingSetter: { _ in })
        check("authorized web Accessibility setup retains both setter acknowledgements and reads one tree",
              allowedWebAccessibility.policyReadWhileHoldingLock &&
                allowedWebAccessibility.entryRouteAllowed && allowedWebAccessibility.targetIdentityMatches &&
                allowedWebAccessibility.routeMatches && allowedWebAccessibility.settersDispatched == 2 &&
                allowedWebAccessibility.flagStatuses == ["accepted", "accepted"] &&
                allowedWebAccessibility.refusedBeforeSetter == nil &&
                allowedWebAccessibility.treeReadCount == 1)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let axEntryState = AppAccessPolicyStore.load(at: root)
        check("AX action is initially authorized for the exact synthetic ref owner",
              AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
                entryState: axEntryState, currentState: axEntryState,
                tool: "mac_ax_action", background: true, action: "press",
                targetIdentity: axRefIdentity, refOwnerIdentity: axRefIdentity) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedAXAction = try runAXActionMutation(
            entryState: axEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("current AX grant revoked before mutation blocks dispatch after an allowed entry check",
              revokedAXAction.policyReadWhileHoldingLock && revokedAXAction.refOwnerMatches &&
                !revokedAXAction.policyAllowsMutation && revokedAXAction.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedPIDOwner = AppAccessPolicyAXProcessIdentity(
            pid: 410, processStartSeconds: 901, processStartMicroseconds: 21,
            bundleIdentifier: targetBundleID)
        let mismatchedAXOwner = try runAXActionMutation(
            entryState: axEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: reusedPIDOwner, at: root)
        check("AX mutation with a reused-PID ref-owner identity is denied before dispatch",
              mismatchedAXOwner.policyReadWhileHoldingLock && !mismatchedAXOwner.refOwnerMatches &&
                mismatchedAXOwner.dispatchCount == 0)

        let downgradedAXAction = try runAXActionMutation(
            entryState: axEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root,
            beforePolicyRead: { try clearStoredAppAccessPolicy(at: root) })
        check("managed AX action entry is denied if the current policy downgrades to legacy",
              downgradedAXAction.policyReadWhileHoldingLock && downgradedAXAction.refOwnerMatches &&
                !downgradedAXAction.policyAllowsMutation && downgradedAXAction.dispatchCount == 0)

        let legacyAXEntryState = AppAccessPolicyStore.load(at: root)
        let legacyAXAction = try runAXActionMutation(
            entryState: legacyAXEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("legacy AX action entry retains compatibility while the current policy stays legacy",
              legacyAXAction.policyReadWhileHoldingLock && legacyAXAction.refOwnerMatches &&
                legacyAXAction.policyAllowsMutation && legacyAXAction.dispatchCount == 1)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        try clearStoredAppAccessPolicy(at: root)
        let legacyToManagedAXEntryState = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let legacyToManagedAXAction = try runAXActionMutation(
            entryState: legacyToManagedAXEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("legacy AX action entry can proceed under current managed grant for the exact ref owner",
              legacyToManagedAXAction.policyReadWhileHoldingLock &&
                legacyToManagedAXAction.refOwnerMatches &&
                legacyToManagedAXAction.policyAllowsMutation && legacyToManagedAXAction.dispatchCount == 1)
        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let legacyToManagedAXRevoked = try runAXActionMutation(
            entryState: legacyToManagedAXEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("legacy AX action entry is denied when the current managed route grant is revoked",
              legacyToManagedAXRevoked.policyReadWhileHoldingLock &&
                legacyToManagedAXRevoked.refOwnerMatches &&
                !legacyToManagedAXRevoked.policyAllowsMutation && legacyToManagedAXRevoked.dispatchCount == 0)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let legacyToManagedAXReusedPID = try runAXActionMutation(
            entryState: legacyToManagedAXEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: reusedPIDOwner, at: root)
        check("legacy AX action entry fails closed under managed policy when exact owner identity is unavailable",
              legacyToManagedAXReusedPID.policyReadWhileHoldingLock &&
                !legacyToManagedAXReusedPID.refOwnerMatches &&
                !legacyToManagedAXReusedPID.policyAllowsMutation &&
                legacyToManagedAXReusedPID.dispatchCount == 0)
        let legacyToManagedAXUnavailableOwner = try runAXActionMutation(
            entryState: legacyToManagedAXEntryState, background: true, action: "press",
            refIdentity: axRefIdentity, ownerIdentity: nil, at: root)
        check("legacy AX action entry fails closed under managed policy when ref-owner identity is unavailable",
              legacyToManagedAXUnavailableOwner.policyReadWhileHoldingLock &&
                !legacyToManagedAXUnavailableOwner.refOwnerMatches &&
                !legacyToManagedAXUnavailableOwner.policyAllowsMutation &&
                legacyToManagedAXUnavailableOwner.dispatchCount == 0)

        guard let backgroundAXSelectionOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_ax_select_text", background: true, consumesScreenshotBaseline: false),
              let foregroundAXSelectionOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_ax_select_text", background: false, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("AX text selection maps current frontmost state to its exact grant",
              backgroundAXSelectionOperations == [.backgroundInput] &&
                foregroundAXSelectionOperations == [.foregroundInput])
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let selectionEntryState = AppAccessPolicyStore.load(at: root)
        check("AX text selection entry grant allows the exact synthetic ref owner",
              AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
                entryState: selectionEntryState, currentState: selectionEntryState,
                tool: "mac_ax_select_text", background: true,
                targetIdentity: axRefIdentity, refOwnerIdentity: axRefIdentity) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedAXSelection = try runAXSelectionMutation(
            entryState: selectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("current AX text selection grant revoked before setter blocks dispatch",
              revokedAXSelection.policyReadWhileHoldingLock && revokedAXSelection.refOwnerMatches &&
                !revokedAXSelection.policyAllowsMutation && revokedAXSelection.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let mismatchedSelectionOwner = try runAXSelectionMutation(
            entryState: selectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: reusedPIDOwner, at: root)
        check("AX text selection with reused PID and new process-start is denied before dispatch",
              mismatchedSelectionOwner.policyReadWhileHoldingLock &&
                !mismatchedSelectionOwner.refOwnerMatches && mismatchedSelectionOwner.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedSelectionEntryState = AppAccessPolicyStore.load(at: root)
        let downgradedAXSelection = try runAXSelectionMutation(
            entryState: managedSelectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root,
            beforePolicyRead: { try clearStoredAppAccessPolicy(at: root) })
        check("managed AX text selection entry is denied if the current policy downgrades to legacy",
              downgradedAXSelection.policyReadWhileHoldingLock &&
                downgradedAXSelection.refOwnerMatches &&
                !downgradedAXSelection.policyAllowsMutation &&
                downgradedAXSelection.dispatchCount == 0)

        let legacySelectionEntryState = AppAccessPolicyStore.load(at: root)
        let legacyAXSelection = try runAXSelectionMutation(
            entryState: legacySelectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("legacy AX text selection entry retains compatibility while the current policy stays legacy",
              legacyAXSelection.policyReadWhileHoldingLock && legacyAXSelection.refOwnerMatches &&
                legacyAXSelection.policyAllowsMutation && legacyAXSelection.dispatchCount == 1)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        try clearStoredAppAccessPolicy(at: root)
        let legacyToManagedSelectionEntryState = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let legacyToManagedAXSelection = try runAXSelectionMutation(
            entryState: legacyToManagedSelectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("legacy AX text selection entry can proceed under current managed grant for the exact ref owner",
              legacyToManagedAXSelection.policyReadWhileHoldingLock &&
                legacyToManagedAXSelection.refOwnerMatches &&
                legacyToManagedAXSelection.policyAllowsMutation &&
                legacyToManagedAXSelection.dispatchCount == 1)
        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let legacyToManagedSelectionRevoked = try runAXSelectionMutation(
            entryState: legacyToManagedSelectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: axRefIdentity, at: root)
        check("legacy AX text selection entry is denied when the current managed route grant is revoked",
              legacyToManagedSelectionRevoked.policyReadWhileHoldingLock &&
                legacyToManagedSelectionRevoked.refOwnerMatches &&
                !legacyToManagedSelectionRevoked.policyAllowsMutation &&
                legacyToManagedSelectionRevoked.dispatchCount == 0)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let legacyToManagedSelectionReusedPID = try runAXSelectionMutation(
            entryState: legacyToManagedSelectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: reusedPIDOwner, at: root)
        check("legacy AX text selection entry fails closed under managed policy when exact owner identity is unavailable",
              legacyToManagedSelectionReusedPID.policyReadWhileHoldingLock &&
                !legacyToManagedSelectionReusedPID.refOwnerMatches &&
                !legacyToManagedSelectionReusedPID.policyAllowsMutation &&
                legacyToManagedSelectionReusedPID.dispatchCount == 0)
        let legacyToManagedSelectionUnavailableOwner = try runAXSelectionMutation(
            entryState: legacyToManagedSelectionEntryState, background: true,
            refIdentity: axRefIdentity, ownerIdentity: nil, at: root)
        check("legacy AX text selection entry fails closed under managed policy when ref-owner identity is unavailable",
              legacyToManagedSelectionUnavailableOwner.policyReadWhileHoldingLock &&
                !legacyToManagedSelectionUnavailableOwner.refOwnerMatches &&
                !legacyToManagedSelectionUnavailableOwner.policyAllowsMutation &&
                legacyToManagedSelectionUnavailableOwner.dispatchCount == 0)

        guard let readOnlyMenuRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_menu_resolve"),
              let openSubmenusRoute = AppAccessPolicyEnforcement.axObservationRoute(
                tool: "mac_menu_resolve", openSubmenus: true),
              let pressTargetRoute = AppAccessPolicyEnforcement.axObservationRoute(
                tool: "mac_menu_resolve", pressTarget: true) else {
            throw TestFailure.missingAXObservationRoute
        }
        check("menu mutation routes require observation and foregroundInput while read-only requires observation",
              readOnlyMenuRoute.requiredOperations == [.observation] &&
                openSubmenusRoute.requiredOperations == [.observation, .foregroundInput] &&
                pressTargetRoute.requiredOperations == [.observation, .foregroundInput])
        try AppAccessPolicyStore.save(allowedMenuPolicy, at: root)
        let menuEntryState = AppAccessPolicyStore.load(at: root)
        check("menu mutation entry grant allows the exact synthetic app process",
              AppAccessPolicyEnforcement.allowsAXObservationRequest(
                state: menuEntryState, route: openSubmenusRoute,
                target: .identified(axRefIdentity)) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(allowedMenuPolicy, at: root)
        let revokedBetweenMenuPresses = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: openSubmenusRoute,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pressCount: 3, at: root, afterDispatchingPress: { pressIndex in
                if pressIndex == 1 { try AppAccessPolicyStore.save(revokedMenuPolicy, at: root) }
            })
        check("revoked foreground grant blocks the next submenu AXPress after one prior press",
              revokedBetweenMenuPresses.policyReadWhileHoldingLock &&
                revokedBetweenMenuPresses.processIdentityMatches &&
                !revokedBetweenMenuPresses.policyAllowsMutation &&
                revokedBetweenMenuPresses.dispatchCount == 1 &&
                revokedBetweenMenuPresses.refusedBeforePress == 2)

        try AppAccessPolicyStore.save(allowedMenuPolicy, at: root)
        let managedMenuDowngradeBeforeFirstPress = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: pressTargetRoute,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pressCount: 1, at: root,
            beforePolicyCheck: { pressIndex in
                if pressIndex == 1 { try removeManagedPolicy(at: root) }
            },
            afterDispatchingPress: { _ in })
        check("managed menu entry fails closed if policy returns to legacy before the first AXPress",
              managedMenuDowngradeBeforeFirstPress.policyReadWhileHoldingLock &&
                !managedMenuDowngradeBeforeFirstPress.policyAllowsMutation &&
                managedMenuDowngradeBeforeFirstPress.dispatchCount == 0 &&
                managedMenuDowngradeBeforeFirstPress.refusedBeforePress == 1)

        try AppAccessPolicyStore.save(allowedMenuPolicy, at: root)
        let managedMenuDowngradeAfterPriorPress = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: openSubmenusRoute,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pressCount: 3, at: root,
            afterDispatchingPress: { pressIndex in
                if pressIndex == 1 { try removeManagedPolicy(at: root) }
            })
        check("managed menu entry stops after one submenu AXPress if policy returns to legacy",
              managedMenuDowngradeAfterPriorPress.policyReadWhileHoldingLock &&
                !managedMenuDowngradeAfterPriorPress.policyAllowsMutation &&
                managedMenuDowngradeAfterPriorPress.dispatchCount == 1 &&
                managedMenuDowngradeAfterPriorPress.refusedBeforePress == 2)

        let legacyMenuEntry = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: openSubmenusRoute,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pressCount: 1, at: root,
            afterDispatchingPress: { _ in })
        check("legacy menu entry preserves its existing AXPress dispatch behavior",
              legacyMenuEntry.policyReadWhileHoldingLock && legacyMenuEntry.processIdentityMatches &&
                legacyMenuEntry.policyAllowsMutation && legacyMenuEntry.dispatchCount == 1 &&
                legacyMenuEntry.refusedBeforePress == nil)

        try AppAccessPolicyStore.save(revokedMenuPolicy, at: root)
        let revokedTargetPress = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: pressTargetRoute,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pressCount: 1, at: root, afterDispatchingPress: { _ in })
        check("revoked foreground grant blocks press_target before its first simulated dispatch",
              revokedTargetPress.policyReadWhileHoldingLock &&
                !revokedTargetPress.policyAllowsMutation &&
                revokedTargetPress.dispatchCount == 0 && revokedTargetPress.refusedBeforePress == 1)

        try AppAccessPolicyStore.save(allowedMenuPolicy, at: root)
        let reusedMenuPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedMenuProcess = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: pressTargetRoute,
            expectedIdentity: axRefIdentity, currentIdentity: reusedMenuPID,
            pressCount: 1, at: root, afterDispatchingPress: { _ in })
        check("menu AXPress with reused PID and changed process-start is denied before dispatch",
              mismatchedMenuProcess.policyReadWhileHoldingLock &&
                !mismatchedMenuProcess.processIdentityMatches &&
                mismatchedMenuProcess.dispatchCount == 0 &&
                mismatchedMenuProcess.refusedBeforePress == 1)

        let mismatchedMenuBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let wrongBundleMenuProcess = try runMenuMutationGroups(
            bundleIdentifier: targetBundleID, route: openSubmenusRoute,
            expectedIdentity: axRefIdentity, currentIdentity: mismatchedMenuBundle,
            pressCount: 1, at: root, afterDispatchingPress: { _ in })
        check("menu AXPress is denied when PID and start match but bundle identity differs",
              wrongBundleMenuProcess.policyReadWhileHoldingLock &&
                !wrongBundleMenuProcess.processIdentityMatches &&
                wrongBundleMenuProcess.dispatchCount == 0 &&
                wrongBundleMenuProcess.refusedBeforePress == 1)

        guard let backgroundProcessKeyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background process-targeted key route maps to backgroundInput only",
              backgroundProcessKeyOperations == [.backgroundInput])
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let processKeyEntryState = AppAccessPolicyStore.load(at: root)
        check("background key entry grant allows the exact synthetic target identity",
              AppAccessPolicyEnforcement.allows(
                processKeyEntryState, bundleIdentifier: targetBundleID,
                operations: backgroundProcessKeyOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedBackgroundKey = try runBackgroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: backgroundProcessKeyOperations,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root)
        check("revoked background key grant after entry prevents every event before key-down",
              revokedBackgroundKey.policyReadWhileHoldingLock &&
                revokedBackgroundKey.processIdentityMatches &&
                !revokedBackgroundKey.policyAllowsMutation &&
                revokedBackgroundKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedKeyPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedBackgroundKey = try runBackgroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: backgroundProcessKeyOperations,
            expectedIdentity: axRefIdentity, currentIdentity: reusedKeyPID, at: root)
        check("background key route with reused PID and changed process-start sends zero events",
              mismatchedBackgroundKey.policyReadWhileHoldingLock &&
                !mismatchedBackgroundKey.processIdentityMatches &&
                mismatchedBackgroundKey.dispatchCount == 0)

        let changedKeyBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let wrongBundleBackgroundKey = try runBackgroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: backgroundProcessKeyOperations,
            expectedIdentity: axRefIdentity, currentIdentity: changedKeyBundle, at: root)
        check("background key route denies a process with a different bundle identity",
              wrongBundleBackgroundKey.policyReadWhileHoldingLock &&
                !wrongBundleBackgroundKey.processIdentityMatches &&
                wrongBundleBackgroundKey.dispatchCount == 0)

        let allowedBackgroundKey = try runBackgroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: backgroundProcessKeyOperations,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root)
        check("authorized background key contract emits one complete down/up pair",
              allowedBackgroundKey.policyReadWhileHoldingLock &&
                allowedBackgroundKey.processIdentityMatches &&
                allowedBackgroundKey.policyAllowsMutation && allowedBackgroundKey.dispatchCount == 2)

        guard let backgroundKeyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        for branch in BackgroundKeyDispatchBranch.allCases {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let managedEntryState = AppAccessPolicyStore.load(at: root)
            let downgradedKey = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: managedEntryState,
                expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root,
                beforePolicyRead: { try removeManagedPolicy(at: root) })
            check("\(branch.rawValue) managed entry denies downgrade to legacy before the key pair",
                  downgradedKey.policyReadWhileHoldingLock && downgradedKey.routeMatches &&
                    !downgradedKey.policyAllowsMutation && downgradedKey.completedPairs == 0 &&
                    downgradedKey.keyDownEvents == 0 && downgradedKey.keyUpEvents == 0)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let managedUnavailableEntry = AppAccessPolicyStore.load(at: root)
            let unavailableKey = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: managedUnavailableEntry,
                expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root,
                beforePolicyRead: { try markPolicyUnavailable(at: root) })
            check("\(branch.rawValue) managed entry denies unavailable policy before the key pair",
                  unavailableKey.policyReadWhileHoldingLock && !unavailableKey.policyAllowsMutation &&
                    unavailableKey.completedPairs == 0 && unavailableKey.dispatchCount == 0)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let managedRevokeEntry = AppAccessPolicyStore.load(at: root)
            let revokedKey = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: managedRevokeEntry,
                expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root,
                beforePolicyRead: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
            check("\(branch.rawValue) managed entry denies a revoked backgroundInput grant before the key pair",
                  revokedKey.policyReadWhileHoldingLock && !revokedKey.policyAllowsMutation &&
                    revokedKey.completedPairs == 0 && revokedKey.keyDownEvents == 0 &&
                    revokedKey.keyUpEvents == 0)

            try removeManagedPolicy(at: root)
            let legacyEntryState = AppAccessPolicyStore.load(at: root)
            let legacyKey = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: legacyEntryState,
                expectedIdentity: nil, currentIdentity: nil, at: root)
            check("\(branch.rawValue) legacy entry preserves legacy complete-pair behavior",
                  legacyKey.policyReadWhileHoldingLock && legacyKey.routeMatches &&
                    legacyKey.policyAllowsMutation && legacyKey.completedPairs == 1 &&
                    legacyKey.keyDownEvents == 1 && legacyKey.keyUpEvents == 1)

            try removeManagedPolicy(at: root)
            let legacyToManagedEntryState = AppAccessPolicyStore.load(at: root)
            let legacyToManagedKey = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: legacyToManagedEntryState,
                expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root,
                beforePolicyRead: { try AppAccessPolicyStore.save(initialPolicy, at: root) })
            check("\(branch.rawValue) legacy entry permits current managed grant for the exact target identity",
                  legacyToManagedKey.policyReadWhileHoldingLock && legacyToManagedKey.routeMatches &&
                    legacyToManagedKey.processIdentityMatches && legacyToManagedKey.policyAllowsMutation &&
                    legacyToManagedKey.completedPairs == 1 && legacyToManagedKey.dispatchCount == 2)

            try removeManagedPolicy(at: root)
            let legacyToManagedRevokedEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedRevoked = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: legacyToManagedRevokedEntry,
                expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity, at: root,
                beforePolicyRead: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
            check("\(branch.rawValue) legacy entry denies a revoked current managed grant",
                  !legacyToManagedRevoked.policyAllowsMutation &&
                    legacyToManagedRevoked.completedPairs == 0 &&
                    legacyToManagedRevoked.dispatchCount == 0)

            try removeManagedPolicy(at: root)
            let legacyToManagedMismatchEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedMismatch = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: legacyToManagedMismatchEntry,
                expectedIdentity: axRefIdentity, currentIdentity: reusedKeyPID, at: root,
                beforePolicyRead: { try AppAccessPolicyStore.save(initialPolicy, at: root) })
            check("\(branch.rawValue) legacy entry denies reused PID with changed process-start identity",
                  !legacyToManagedMismatch.processIdentityMatches &&
                    !legacyToManagedMismatch.policyAllowsMutation &&
                    legacyToManagedMismatch.completedPairs == 0 &&
                    legacyToManagedMismatch.dispatchCount == 0)

            try removeManagedPolicy(at: root)
            let legacyToManagedMissingEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedMissingIdentity = try runBackgroundKeyAfterEntryMutation(
                branch: branch, bundleIdentifier: targetBundleID, operations: backgroundKeyOperations,
                entryState: legacyToManagedMissingEntry,
                expectedIdentity: nil, currentIdentity: nil, at: root,
                beforePolicyRead: { try AppAccessPolicyStore.save(initialPolicy, at: root) })
            check("\(branch.rawValue) legacy entry denies managed policy when target identity is unavailable",
                  !legacyToManagedMissingIdentity.processIdentityMatches &&
                    !legacyToManagedMissingIdentity.policyAllowsMutation &&
                    legacyToManagedMissingIdentity.completedPairs == 0 &&
                    legacyToManagedMissingIdentity.dispatchCount == 0)
        }

        guard let backgroundAXTextOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_type_text", background: true, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background AX type text maps to backgroundInput only",
              backgroundAXTextOperations == [.backgroundInput])

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedAXTextEntryState = AppAccessPolicyStore.load(at: root)
        let downgradedAXText = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: managedAXTextEntryState,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try removeManagedPolicy(at: root) }
            })
        check("managed background AX type text stops before the next pair after downgrade to legacy",
              downgradedAXText.policyReadCount == 2 &&
                downgradedAXText.policyReadWhileHoldingLock &&
                downgradedAXText.routeMatches && downgradedAXText.processIdentityMatches &&
                !downgradedAXText.policyAllowsMutation && downgradedAXText.completedPairs == 1 &&
                downgradedAXText.refusedBeforePair == 2 &&
                downgradedAXText.keyDownEvents == 1 && downgradedAXText.keyUpEvents == 1 &&
                downgradedAXText.dispatchCount == 2 && downgradedAXText.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedAXTextUnavailableEntry = AppAccessPolicyStore.load(at: root)
        let unavailableAXText = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: managedAXTextUnavailableEntry,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try markPolicyUnavailable(at: root) }
            })
        check("managed background AX type text stops before the next pair when policy becomes unavailable",
              unavailableAXText.policyReadCount == 2 &&
                unavailableAXText.policyReadWhileHoldingLock &&
                unavailableAXText.processIdentityMatches && !unavailableAXText.policyAllowsMutation &&
                unavailableAXText.completedPairs == 1 && unavailableAXText.refusedBeforePair == 2 &&
                unavailableAXText.keyDownEvents == 1 && unavailableAXText.keyUpEvents == 1 &&
                unavailableAXText.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedAXTextRevokeEntry = AppAccessPolicyStore.load(at: root)
        let revokedAXTextAfterPair = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: managedAXTextRevokeEntry,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            })
        check("background AX type text grant revocation prevents every later pair and keeps the prior pair whole",
              revokedAXTextAfterPair.policyReadCount == 2 &&
                revokedAXTextAfterPair.policyReadWhileHoldingLock &&
                !revokedAXTextAfterPair.policyAllowsMutation &&
                revokedAXTextAfterPair.completedPairs == 1 &&
                revokedAXTextAfterPair.refusedBeforePair == 2 &&
                revokedAXTextAfterPair.keyDownEvents == 1 && revokedAXTextAfterPair.keyUpEvents == 1 &&
                revokedAXTextAfterPair.dispatchCount == 2 &&
                revokedAXTextAfterPair.outcomeUnknownAfterPartialInput)

        try removeManagedPolicy(at: root)
        let legacyAXTextEntryState = AppAccessPolicyStore.load(at: root)
        let legacyAXText = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: legacyAXTextEntryState,
            expectedIdentity: nil, currentIdentity: nil,
            pairCount: 2, at: root, afterCompletingPair: { _ in })
        check("legacy background AX type text retains complete-pair compatibility",
              legacyAXText.policyReadCount == 2 &&
                legacyAXText.policyReadWhileHoldingLock && legacyAXText.routeMatches &&
                legacyAXText.policyAllowsMutation && legacyAXText.completedPairs == 2 &&
                legacyAXText.refusedBeforePair == nil && legacyAXText.keyDownEvents == 2 &&
                legacyAXText.keyUpEvents == 2 && legacyAXText.dispatchCount == 4)

        try removeManagedPolicy(at: root)
        let legacyToManagedTextEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedAXText = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: legacyToManagedTextEntryState,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pairCount: 2, at: root,
            beforePolicyRead: { pairIndex in
                if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) }
            }, afterCompletingPair: { _ in })
        check("legacy background AX type text can continue after policy becomes managed with exact identity and grant",
              legacyToManagedAXText.policyReadCount == 2 &&
                legacyToManagedAXText.policyReadWhileHoldingLock &&
                legacyToManagedAXText.routeMatches && legacyToManagedAXText.processIdentityMatches &&
                legacyToManagedAXText.policyAllowsMutation &&
                legacyToManagedAXText.completedPairs == 2 && legacyToManagedAXText.refusedBeforePair == nil &&
                legacyToManagedAXText.keyDownEvents == 2 && legacyToManagedAXText.keyUpEvents == 2)

        try removeManagedPolicy(at: root)
        let legacyToManagedRevokedEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedAXTextRevoked = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: legacyToManagedRevokedEntryState,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pairCount: 2, at: root,
            beforePolicyRead: { pairIndex in
                if pairIndex == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            }, afterCompletingPair: { _ in })
        check("legacy background AX type text refuses before the first pair when the new managed grant is revoked",
              !legacyToManagedAXTextRevoked.policyAllowsMutation &&
                legacyToManagedAXTextRevoked.completedPairs == 0 &&
                legacyToManagedAXTextRevoked.refusedBeforePair == 1 &&
                legacyToManagedAXTextRevoked.keyDownEvents == 0 &&
                legacyToManagedAXTextRevoked.keyUpEvents == 0)

        try removeManagedPolicy(at: root)
        let legacyToManagedMismatchEntryState = AppAccessPolicyStore.load(at: root)
        let mismatchedAXTextPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let legacyToManagedAXTextMismatch = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: legacyToManagedMismatchEntryState,
            expectedIdentity: axRefIdentity, currentIdentity: mismatchedAXTextPID,
            pairCount: 2, at: root,
            beforePolicyRead: { pairIndex in
                if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) }
            }, afterCompletingPair: { _ in })
        check("legacy background AX type text refuses a reused PID with changed process-start identity",
              !legacyToManagedAXTextMismatch.processIdentityMatches &&
                !legacyToManagedAXTextMismatch.policyAllowsMutation &&
                legacyToManagedAXTextMismatch.completedPairs == 0 &&
                legacyToManagedAXTextMismatch.refusedBeforePair == 1 &&
                legacyToManagedAXTextMismatch.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToManagedMissingIdentityEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedAXTextMissingIdentity = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: legacyToManagedMissingIdentityEntryState,
            expectedIdentity: nil, currentIdentity: nil,
            pairCount: 2, at: root,
            beforePolicyRead: { pairIndex in
                if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) }
            }, afterCompletingPair: { _ in })
        check("legacy background AX type text refuses when the new managed mode cannot resolve target identity",
              !legacyToManagedAXTextMissingIdentity.processIdentityMatches &&
                !legacyToManagedAXTextMissingIdentity.policyAllowsMutation &&
                legacyToManagedAXTextMissingIdentity.completedPairs == 0 &&
                legacyToManagedAXTextMissingIdentity.refusedBeforePair == 1 &&
                legacyToManagedAXTextMissingIdentity.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToUnavailableTextEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToUnavailableAXText = try runBackgroundAXTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: backgroundAXTextOperations,
            entryState: legacyToUnavailableTextEntryState,
            expectedIdentity: axRefIdentity, currentIdentity: axRefIdentity,
            pairCount: 2, at: root,
            beforePolicyRead: { pairIndex in
                if pairIndex == 1 { try markPolicyUnavailable(at: root) }
            }, afterCompletingPair: { _ in })
        check("legacy background AX type text fails closed when policy becomes unavailable",
              !legacyToUnavailableAXText.policyAllowsMutation &&
                legacyToUnavailableAXText.completedPairs == 0 &&
                legacyToUnavailableAXText.refusedBeforePair == 1 &&
                legacyToUnavailableAXText.dispatchCount == 0)

        guard let foregroundKeyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: false, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("foreground native key route maps to foregroundInput only",
              foregroundKeyOperations == [.foregroundInput])
        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let foregroundKeyEntryState = AppAccessPolicyStore.load(at: root)
        check("foreground key entry grant allows the exact synthetic target identity",
              AppAccessPolicyEnforcement.allows(
                foregroundKeyEntryState, bundleIdentifier: targetBundleID,
                operations: foregroundKeyOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedForegroundKeyPolicy, at: root)
        let revokedForegroundKey = try runForegroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: foregroundKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("revoked foreground key grant after entry prevents both key events",
              revokedForegroundKey.policyReadWhileHoldingLock &&
                revokedForegroundKey.targetIdentityMatches &&
                revokedForegroundKey.foregroundIdentityMatches &&
                !revokedForegroundKey.policyAllowsMutation && revokedForegroundKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let reusedForegroundKeyPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedForegroundKey = try runForegroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: foregroundKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedForegroundKeyPID,
            currentForegroundIdentity: reusedForegroundKeyPID, at: root)
        check("foreground key route with reused PID and changed process-start sends zero events",
              mismatchedForegroundKey.policyReadWhileHoldingLock &&
                !mismatchedForegroundKey.targetIdentityMatches &&
                !mismatchedForegroundKey.foregroundIdentityMatches &&
                mismatchedForegroundKey.dispatchCount == 0)

        let otherForegroundIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let changedForegroundKey = try runForegroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: foregroundKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: otherForegroundIdentity, at: root)
        check("foreground key route refuses dispatch when another process has focus",
              changedForegroundKey.targetIdentityMatches &&
                !changedForegroundKey.foregroundIdentityMatches && changedForegroundKey.dispatchCount == 0)

        let wrongBundleForegroundIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let wrongBundleForegroundKey = try runForegroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: foregroundKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: wrongBundleForegroundIdentity,
            currentForegroundIdentity: wrongBundleForegroundIdentity, at: root)
        check("foreground key route with matching PID/start but a different bundle sends zero events",
              !wrongBundleForegroundKey.targetIdentityMatches &&
                !wrongBundleForegroundKey.foregroundIdentityMatches &&
                wrongBundleForegroundKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        try markPolicyUnavailable(at: root)
        let policyBecameUnavailable: Bool
        if case .unavailable = AppAccessPolicyStore.load(at: root) {
            policyBecameUnavailable = true
        } else {
            policyBecameUnavailable = false
        }
        let unavailableForegroundKey = try runForegroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: foregroundKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("unavailable foreground key policy refuses both key events",
              policyBecameUnavailable && !unavailableForegroundKey.policyAllowsMutation &&
                unavailableForegroundKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let allowedForegroundKey = try runForegroundKeyMutation(
            bundleIdentifier: targetBundleID, operations: foregroundKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("authorized foreground key contract emits one complete down/up pair",
              allowedForegroundKey.policyReadWhileHoldingLock &&
                allowedForegroundKey.targetIdentityMatches &&
                allowedForegroundKey.foregroundIdentityMatches &&
                allowedForegroundKey.policyAllowsMutation && allowedForegroundKey.dispatchCount == 2)

        guard let foregroundScrollOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_scroll", background: false, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("foreground mac_scroll route maps to foregroundInput only",
              foregroundScrollOperations == [.foregroundInput])
        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let foregroundScrollEntryState = AppAccessPolicyStore.load(at: root)
        check("foreground scroll entry grant allows the exact synthetic target identity",
              AppAccessPolicyEnforcement.allows(
                foregroundScrollEntryState, bundleIdentifier: targetBundleID,
                operations: foregroundScrollOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedForegroundKeyPolicy, at: root)
        let revokedForegroundScroll = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("revoked foreground scroll grant after entry emits zero scroll events",
              revokedForegroundScroll.policyReadWhileHoldingLock &&
                !revokedForegroundScroll.entryPolicyAllowsMutation &&
                revokedForegroundScroll.targetIdentityMatches &&
                revokedForegroundScroll.foregroundIdentityMatches &&
                !revokedForegroundScroll.policyAllowsMutation &&
                revokedForegroundScroll.scrollEventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let revokedDuringForegroundScrollIdentityCheck = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root,
            afterIdentityCheck: {
                try AppAccessPolicyStore.save(revokedForegroundKeyPolicy, at: root)
            })
        check("foreground scroll reloads and observes a revoke during identity validation",
              revokedDuringForegroundScrollIdentityCheck.policyReadWhileHoldingLock &&
                revokedDuringForegroundScrollIdentityCheck.entryPolicyAllowsMutation &&
                revokedDuringForegroundScrollIdentityCheck.targetIdentityMatches &&
                revokedDuringForegroundScrollIdentityCheck.foregroundIdentityMatches &&
                !revokedDuringForegroundScrollIdentityCheck.policyAllowsMutation &&
                revokedDuringForegroundScrollIdentityCheck.scrollEventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let reusedForegroundScrollPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedForegroundScrollTarget = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedForegroundScrollPID,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("foreground scroll refuses a target PID reused by a different process start",
              !mismatchedForegroundScrollTarget.targetIdentityMatches &&
                mismatchedForegroundScrollTarget.scrollEventCount == 0)

        let changedForegroundScrollPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedForegroundScrollPID = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: changedForegroundScrollPID,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("foreground scroll refuses a different target PID",
              !mismatchedForegroundScrollPID.targetIdentityMatches &&
                mismatchedForegroundScrollPID.scrollEventCount == 0)

        let changedForegroundScrollBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedForegroundScrollBundle = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: changedForegroundScrollBundle,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("foreground scroll refuses a target with a different bundle identity",
              !mismatchedForegroundScrollBundle.targetIdentityMatches &&
                mismatchedForegroundScrollBundle.scrollEventCount == 0)

        let otherScrollForeground = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedForegroundScroll = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: otherScrollForeground, at: root)
        check("foreground scroll refuses when a different process remains in front",
              mismatchedForegroundScroll.targetIdentityMatches &&
                !mismatchedForegroundScroll.foregroundIdentityMatches &&
                mismatchedForegroundScroll.scrollEventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        try markPolicyUnavailable(at: root)
        let foregroundScrollPolicyUnavailable: Bool
        if case .unavailable = AppAccessPolicyStore.load(at: root) {
            foregroundScrollPolicyUnavailable = true
        } else {
            foregroundScrollPolicyUnavailable = false
        }
        let unavailableForegroundScroll = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("unavailable foreground scroll policy emits zero scroll events",
              foregroundScrollPolicyUnavailable && !unavailableForegroundScroll.policyAllowsMutation &&
                unavailableForegroundScroll.scrollEventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let allowedForegroundScroll = try runForegroundScrollMutation(
            bundleIdentifier: targetBundleID, operations: foregroundScrollOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("authorized foreground scroll contract emits exactly one scroll event",
              allowedForegroundScroll.policyReadWhileHoldingLock &&
                allowedForegroundScroll.entryPolicyAllowsMutation &&
                allowedForegroundScroll.targetIdentityMatches &&
                allowedForegroundScroll.foregroundIdentityMatches &&
                allowedForegroundScroll.policyAllowsMutation &&
                allowedForegroundScroll.scrollEventCount == 1)

        let foregroundMouseActions: [(action: String, eventCount: Int)] = [
            ("move", 1), ("click", 2), ("double_click", 4), ("right_click", 2), ("drag", 14)
        ]
        for (action, _) in foregroundMouseActions {
            guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_mouse", background: false, consumesScreenshotBaseline: true, action: action) else {
                throw TestFailure.missingNativeInputPolicyMapping
            }
            check("foreground mac_mouse \(action) route maps to observation plus foregroundInput",
                  operations == [.observation, .foregroundInput])
        }
        guard let foregroundMouseOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: false, consumesScreenshotBaseline: true, action: "click") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let revokedDuringForegroundMouseIdentityCheck = try runForegroundMouseMutation(
            action: "click", bundleIdentifier: targetBundleID, operations: foregroundMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root,
            afterIdentityCheck: { try AppAccessPolicyStore.save(revokedForegroundKeyPolicy, at: root) })
        check("foreground mouse reloads and observes a revoke after entry identity validation",
              revokedDuringForegroundMouseIdentityCheck.policyReadWhileHoldingLock &&
                revokedDuringForegroundMouseIdentityCheck.entryPolicyAllowsMutation &&
                revokedDuringForegroundMouseIdentityCheck.targetIdentityMatches &&
                revokedDuringForegroundMouseIdentityCheck.foregroundIdentityMatches &&
                !revokedDuringForegroundMouseIdentityCheck.policyAllowsMutation &&
                revokedDuringForegroundMouseIdentityCheck.eventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let unavailableDuringForegroundMouseIdentityCheck = try runForegroundMouseMutation(
            action: "click", bundleIdentifier: targetBundleID, operations: foregroundMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root,
            afterIdentityCheck: { try markPolicyUnavailable(at: root) })
        check("foreground mouse refuses when policy becomes unavailable before dispatch",
              unavailableDuringForegroundMouseIdentityCheck.policyReadWhileHoldingLock &&
                unavailableDuringForegroundMouseIdentityCheck.entryPolicyAllowsMutation &&
                !unavailableDuringForegroundMouseIdentityCheck.policyAllowsMutation &&
                unavailableDuringForegroundMouseIdentityCheck.eventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let reusedForegroundMousePID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedForegroundMouseTarget = try runForegroundMouseMutation(
            action: "click", bundleIdentifier: targetBundleID, operations: foregroundMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedForegroundMousePID,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("foreground mouse refuses a target whose PID was reused by another process start",
              !mismatchedForegroundMouseTarget.targetIdentityMatches &&
                mismatchedForegroundMouseTarget.eventCount == 0)

        let mismatchedForegroundMouseBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let changedForegroundMouseTargetBundle = try runForegroundMouseMutation(
            action: "click", bundleIdentifier: targetBundleID, operations: foregroundMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: mismatchedForegroundMouseBundle,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("foreground mouse refuses a target whose bundle identity changed",
              !changedForegroundMouseTargetBundle.targetIdentityMatches &&
                changedForegroundMouseTargetBundle.eventCount == 0)

        let otherForegroundMouseIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedForegroundMouseReceiver = try runForegroundMouseMutation(
            action: "click", bundleIdentifier: targetBundleID, operations: foregroundMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: otherForegroundMouseIdentity, at: root)
        check("foreground mouse refuses when another receiver is frontmost",
              mismatchedForegroundMouseReceiver.targetIdentityMatches &&
                !mismatchedForegroundMouseReceiver.foregroundIdentityMatches &&
                mismatchedForegroundMouseReceiver.eventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        for (action, expectedEventCount) in foregroundMouseActions {
            let allowedForegroundMouse = try runForegroundMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: foregroundMouseOperations,
                expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                currentForegroundIdentity: axRefIdentity, at: root)
            check("authorized foreground mouse \(action) dispatches its original event group exactly once",
                  allowedForegroundMouse.policyReadWhileHoldingLock &&
                    allowedForegroundMouse.entryPolicyAllowsMutation &&
                    allowedForegroundMouse.targetIdentityMatches &&
                    allowedForegroundMouse.foregroundIdentityMatches &&
                    allowedForegroundMouse.policyAllowsMutation &&
                    allowedForegroundMouse.eventCount == expectedEventCount)
        }

        guard let foregroundTypeTextOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_type_text", background: false, consumesScreenshotBaseline: false) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("foreground mac_type_text route maps to foregroundInput only",
              foregroundTypeTextOperations == [.foregroundInput])

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let revokedDuringForegroundTypeTextClipboardStage = try runForegroundTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: foregroundTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root,
            afterClipboardStaging: {
                try AppAccessPolicyStore.save(revokedForegroundKeyPolicy, at: root)
                return false
            })
        check("foreground type-text revoke during clipboard staging blocks paste and restores the temporary clipboard",
              revokedDuringForegroundTypeTextClipboardStage.policyReadWhileHoldingLock &&
                revokedDuringForegroundTypeTextClipboardStage.entryPolicyAllowsMutation &&
                revokedDuringForegroundTypeTextClipboardStage.preStagePolicyAllowsMutation &&
                revokedDuringForegroundTypeTextClipboardStage.targetIdentityMatches &&
                revokedDuringForegroundTypeTextClipboardStage.foregroundIdentityMatches &&
                !revokedDuringForegroundTypeTextClipboardStage.dispatchPolicyAllowsMutation &&
                revokedDuringForegroundTypeTextClipboardStage.clipboardStaged &&
                revokedDuringForegroundTypeTextClipboardStage.pasteEventCount == 0 &&
                revokedDuringForegroundTypeTextClipboardStage.priorClipboardRestored &&
                !revokedDuringForegroundTypeTextClipboardStage.newerClipboardPreserved)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let unavailableDuringForegroundTypeTextClipboardStage = try runForegroundTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: foregroundTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root,
            afterClipboardStaging: {
                try markPolicyUnavailable(at: root)
                return false
            })
        check("foreground type-text policy unavailable during staging blocks paste and restores the temporary clipboard",
              unavailableDuringForegroundTypeTextClipboardStage.entryPolicyAllowsMutation &&
                unavailableDuringForegroundTypeTextClipboardStage.preStagePolicyAllowsMutation &&
                !unavailableDuringForegroundTypeTextClipboardStage.dispatchPolicyAllowsMutation &&
                unavailableDuringForegroundTypeTextClipboardStage.dispatchPolicyUnavailable &&
                unavailableDuringForegroundTypeTextClipboardStage.pasteEventCount == 0 &&
                unavailableDuringForegroundTypeTextClipboardStage.priorClipboardRestored)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let changedDuringForegroundTypeTextClipboardStage = try runForegroundTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: foregroundTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root,
            afterClipboardStaging: {
                try AppAccessPolicyStore.save(revokedForegroundKeyPolicy, at: root)
                return true
            })
        check("foreground type-text preserves a newer clipboard change when staging-time revoke blocks paste",
              changedDuringForegroundTypeTextClipboardStage.clipboardStaged &&
                changedDuringForegroundTypeTextClipboardStage.pasteEventCount == 0 &&
                !changedDuringForegroundTypeTextClipboardStage.priorClipboardRestored &&
                changedDuringForegroundTypeTextClipboardStage.newerClipboardPreserved)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let reusedForegroundTypeTextPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedForegroundTypeTextTarget = try runForegroundTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: foregroundTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedForegroundTypeTextPID,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("foreground type-text target process-start mismatch refuses before clipboard staging and paste",
              !mismatchedForegroundTypeTextTarget.targetIdentityMatches &&
                !mismatchedForegroundTypeTextTarget.clipboardStaged &&
                mismatchedForegroundTypeTextTarget.pasteEventCount == 0)

        let otherForegroundTypeTextIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedForegroundTypeTextReceiver = try runForegroundTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: foregroundTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: otherForegroundTypeTextIdentity, at: root)
        check("foreground type-text frontmost receiver mismatch refuses before clipboard staging and paste",
              !mismatchedForegroundTypeTextReceiver.foregroundIdentityMatches &&
                !mismatchedForegroundTypeTextReceiver.clipboardStaged &&
                mismatchedForegroundTypeTextReceiver.pasteEventCount == 0)

        try AppAccessPolicyStore.save(foregroundKeyAllowedPolicy, at: root)
        let allowedForegroundTypeText = try runForegroundTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: foregroundTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentForegroundIdentity: axRefIdentity, at: root)
        check("authorized foreground type-text stages once and dispatches one complete Command-V pair",
              allowedForegroundTypeText.policyReadWhileHoldingLock &&
                allowedForegroundTypeText.entryPolicyAllowsMutation &&
                allowedForegroundTypeText.preStagePolicyAllowsMutation &&
                allowedForegroundTypeText.targetIdentityMatches &&
                allowedForegroundTypeText.foregroundIdentityMatches &&
                allowedForegroundTypeText.dispatchPolicyAllowsMutation &&
                allowedForegroundTypeText.clipboardStaged &&
                allowedForegroundTypeText.pasteEventCount == 2 &&
                allowedForegroundTypeText.priorClipboardRestored &&
                !allowedForegroundTypeText.newerClipboardPreserved)

        let pasteTools = ["mac_paste_file", "mac_paste_clipboard"]
        let pasteScreenshotID = "synthetic-paste-payload-shot"
        let pasteWindowID = 73
        let pasteTargetIdentity = axRefIdentity
        let pasteForegroundIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds + 2,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds + 1,
            bundleIdentifier: controlBundleID)
        let pasteScreenshotWindowIdentity = pasteTargetIdentity
        for tool in pasteTools {
            guard let pasteOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: tool, background: true, consumesScreenshotBaseline: true) else {
                throw TestFailure.missingNativeInputPolicyMapping
            }
            check("\(tool) screenshot-bound background route requires observation plus backgroundInput",
                  pasteOperations == [.observation, .backgroundInput])

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let revokedBeforePasteStaging = try runPastePayloadMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: pasteOperations,
                expectedTargetIdentity: pasteTargetIdentity,
                currentTargetIdentity: pasteTargetIdentity,
                screenshotWindowIdentity: pasteScreenshotWindowIdentity,
                expectedForegroundIdentity: pasteForegroundIdentity,
                currentForegroundIdentity: pasteForegroundIdentity,
                expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
                expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
                beforeStaging: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
            check("\(tool) revoke at the final pre-stage boundary prevents clipboard staging and Command-V",
                  revokedBeforePasteStaging.policyReadWhileHoldingLock &&
                    revokedBeforePasteStaging.entryPolicyAllowsMutation &&
                    revokedBeforePasteStaging.routeMatches &&
                    revokedBeforePasteStaging.targetIdentityMatches &&
                    revokedBeforePasteStaging.screenshotWindowIdentityMatches &&
                    revokedBeforePasteStaging.foregroundIdentityMatches &&
                    !revokedBeforePasteStaging.preStagePolicyAllowsMutation &&
                    revokedBeforePasteStaging.clipboardStageCount == 0 &&
                    revokedBeforePasteStaging.pasteEventCount == 0)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let unavailableBeforePasteStaging = try runPastePayloadMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: pasteOperations,
                expectedTargetIdentity: pasteTargetIdentity,
                currentTargetIdentity: pasteTargetIdentity,
                screenshotWindowIdentity: pasteScreenshotWindowIdentity,
                expectedForegroundIdentity: pasteForegroundIdentity,
                currentForegroundIdentity: pasteForegroundIdentity,
                expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
                expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
                beforeStaging: { try markPolicyUnavailable(at: root) })
            check("\(tool) unavailable final policy prevents clipboard staging and Command-V",
                  unavailableBeforePasteStaging.entryPolicyAllowsMutation &&
                    unavailableBeforePasteStaging.policyUnavailable &&
                    unavailableBeforePasteStaging.clipboardStageCount == 0 &&
                    unavailableBeforePasteStaging.pasteEventCount == 0)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let revokedAfterPasteStaging = try runPastePayloadMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: pasteOperations,
                expectedTargetIdentity: pasteTargetIdentity,
                currentTargetIdentity: pasteTargetIdentity,
                screenshotWindowIdentity: pasteScreenshotWindowIdentity,
                expectedForegroundIdentity: pasteForegroundIdentity,
                currentForegroundIdentity: pasteForegroundIdentity,
                expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
                expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
                afterStaging: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
            check("\(tool) revoke after clipboard staging blocks Command-V without retry and restores the clipboard",
                  revokedAfterPasteStaging.preStagePolicyAllowsMutation &&
                    revokedAfterPasteStaging.clipboardStageCount == 1 &&
                    !revokedAfterPasteStaging.dispatchPolicyAllowsMutation &&
                    revokedAfterPasteStaging.commandVDispatchCount == 0 &&
                    revokedAfterPasteStaging.pasteEventCount == 0 &&
                    revokedAfterPasteStaging.clipboardRestored &&
                    !revokedAfterPasteStaging.clipboardChangePreserved)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let unavailableAfterPasteStaging = try runPastePayloadMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: pasteOperations,
                expectedTargetIdentity: pasteTargetIdentity,
                currentTargetIdentity: pasteTargetIdentity,
                screenshotWindowIdentity: pasteScreenshotWindowIdentity,
                expectedForegroundIdentity: pasteForegroundIdentity,
                currentForegroundIdentity: pasteForegroundIdentity,
                expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
                expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
                afterStaging: { try markPolicyUnavailable(at: root) },
                clipboardChangeAfterStaging: true)
            check("\(tool) unavailable policy after staging blocks Command-V and preserves a newer clipboard change",
                  unavailableAfterPasteStaging.clipboardStageCount == 1 &&
                    unavailableAfterPasteStaging.dispatchPolicyUnavailable &&
                    !unavailableAfterPasteStaging.dispatchPolicyAllowsMutation &&
                    unavailableAfterPasteStaging.commandVDispatchCount == 0 &&
                    unavailableAfterPasteStaging.pasteEventCount == 0 &&
                    !unavailableAfterPasteStaging.clipboardRestored &&
                    unavailableAfterPasteStaging.clipboardChangePreserved)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let downgradedAfterPasteStaging = try runPastePayloadMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: pasteOperations,
                expectedTargetIdentity: pasteTargetIdentity,
                currentTargetIdentity: pasteTargetIdentity,
                screenshotWindowIdentity: pasteScreenshotWindowIdentity,
                expectedForegroundIdentity: pasteForegroundIdentity,
                currentForegroundIdentity: pasteForegroundIdentity,
                expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
                expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
                afterStaging: { try clearStoredAppAccessPolicy(at: root) })
            check("\(tool) managed-to-legacy policy downgrade after staging blocks Command-V and restores the clipboard",
                  downgradedAfterPasteStaging.clipboardStageCount == 1 &&
                    !downgradedAfterPasteStaging.dispatchPolicyAllowsMutation &&
                    !downgradedAfterPasteStaging.dispatchPolicyUnavailable &&
                    downgradedAfterPasteStaging.commandVDispatchCount == 0 &&
                    downgradedAfterPasteStaging.pasteEventCount == 0 &&
                    downgradedAfterPasteStaging.clipboardRestored &&
                    !downgradedAfterPasteStaging.clipboardChangePreserved)
        }

        guard let pasteOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_paste_file", background: true, consumesScreenshotBaseline: true) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let mismatchedPasteTarget = AppAccessPolicyAXProcessIdentity(
            pid: pasteTargetIdentity.pid, processStartSeconds: pasteTargetIdentity.processStartSeconds + 1,
            processStartMicroseconds: pasteTargetIdentity.processStartMicroseconds,
            bundleIdentifier: pasteTargetIdentity.bundleIdentifier)
        let pasteTargetProcessStartMismatch = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: mismatchedPasteTarget,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root)
        check("paste payload target process-start mismatch refuses before clipboard staging",
              !pasteTargetProcessStartMismatch.targetIdentityMatches &&
                pasteTargetProcessStartMismatch.clipboardStageCount == 0 &&
                pasteTargetProcessStartMismatch.pasteEventCount == 0)

        let mismatchedPasteTargetBundle = AppAccessPolicyAXProcessIdentity(
            pid: pasteTargetIdentity.pid,
            processStartSeconds: pasteTargetIdentity.processStartSeconds,
            processStartMicroseconds: pasteTargetIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let pasteTargetBundleMismatch = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: mismatchedPasteTargetBundle,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root)
        check("paste payload target bundle identity mismatch refuses before clipboard staging",
              !pasteTargetBundleMismatch.targetIdentityMatches &&
                pasteTargetBundleMismatch.clipboardStageCount == 0 &&
                pasteTargetBundleMismatch.pasteEventCount == 0)

        let mismatchedPasteWindow = AppAccessPolicyAXProcessIdentity(
            pid: pasteTargetIdentity.pid + 3, processStartSeconds: pasteTargetIdentity.processStartSeconds,
            processStartMicroseconds: pasteTargetIdentity.processStartMicroseconds,
            bundleIdentifier: pasteTargetIdentity.bundleIdentifier)
        let pasteScreenshotWindowMismatch = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: mismatchedPasteWindow,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root)
        check("paste payload screenshot-window process identity mismatch refuses before staging",
              !pasteScreenshotWindowMismatch.screenshotWindowIdentityMatches &&
                pasteScreenshotWindowMismatch.clipboardStageCount == 0 &&
                pasteScreenshotWindowMismatch.pasteEventCount == 0)

        let pasteTokenMismatch = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: "stale-paste-shot",
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root)
        check("paste payload screenshot token mismatch refuses before staging",
              !pasteTokenMismatch.screenshotTokenMatches && pasteTokenMismatch.clipboardStageCount == 0 &&
                pasteTokenMismatch.pasteEventCount == 0)

        let pasteWindowIDMismatch = try runPastePayloadMutation(
            tool: "mac_paste_clipboard", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID + 1, at: root)
        check("paste payload screenshot window ID mismatch refuses before staging",
              !pasteWindowIDMismatch.windowIdentityMatches && pasteWindowIDMismatch.clipboardStageCount == 0 &&
                pasteWindowIDMismatch.pasteEventCount == 0)

        let otherPasteForeground = AppAccessPolicyAXProcessIdentity(
            pid: pasteForegroundIdentity.pid + 1,
            processStartSeconds: pasteForegroundIdentity.processStartSeconds,
            processStartMicroseconds: pasteForegroundIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let pasteForegroundMismatch = try runPastePayloadMutation(
            tool: "mac_paste_clipboard", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: otherPasteForeground,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root)
        check("paste payload captured frontmost identity mismatch refuses before staging",
              !pasteForegroundMismatch.foregroundIdentityMatches &&
                pasteForegroundMismatch.clipboardStageCount == 0 && pasteForegroundMismatch.pasteEventCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let changedAfterStagingIdentity = AppAccessPolicyAXProcessIdentity(
            pid: pasteTargetIdentity.pid,
            processStartSeconds: pasteTargetIdentity.processStartSeconds + 1,
            processStartMicroseconds: pasteTargetIdentity.processStartMicroseconds,
            bundleIdentifier: pasteTargetIdentity.bundleIdentifier)
        let replacedTargetAfterStaging = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
            postStageTargetIdentity: changedAfterStagingIdentity)
        check("paste payload target process-start change after staging blocks Command-V without retry",
              replacedTargetAfterStaging.clipboardStageCount == 1 &&
                !replacedTargetAfterStaging.dispatchTargetIdentityMatches &&
                replacedTargetAfterStaging.dispatchPolicyAllowsMutation &&
                replacedTargetAfterStaging.commandVDispatchCount == 0 &&
                replacedTargetAfterStaging.pasteEventCount == 0 &&
                replacedTargetAfterStaging.clipboardRestored &&
                !replacedTargetAfterStaging.clipboardChangePreserved)

        let foregroundChangedAfterStaging = try runPastePayloadMutation(
            tool: "mac_paste_clipboard", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
            postStageForegroundIdentity: otherPasteForeground)
        check("paste payload foreground identity change after staging blocks Command-V without retry",
              foregroundChangedAfterStaging.clipboardStageCount == 1 &&
                !foregroundChangedAfterStaging.dispatchForegroundIdentityMatches &&
                foregroundChangedAfterStaging.dispatchPolicyAllowsMutation &&
                foregroundChangedAfterStaging.commandVDispatchCount == 0 &&
                foregroundChangedAfterStaging.pasteEventCount == 0 &&
                foregroundChangedAfterStaging.clipboardRestored &&
                !foregroundChangedAfterStaging.clipboardChangePreserved)

        let screenshotWindowChangedAfterStaging = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
            postStageScreenshotWindowIdentity: mismatchedPasteWindow)
        check("paste payload screenshot-window identity change after staging blocks Command-V without retry",
              screenshotWindowChangedAfterStaging.clipboardStageCount == 1 &&
                !screenshotWindowChangedAfterStaging.dispatchScreenshotWindowIdentityMatches &&
                screenshotWindowChangedAfterStaging.commandVDispatchCount == 0 &&
                screenshotWindowChangedAfterStaging.pasteEventCount == 0 &&
                screenshotWindowChangedAfterStaging.clipboardRestored &&
                !screenshotWindowChangedAfterStaging.clipboardChangePreserved)

        let screenshotTokenChangedAfterStaging = try runPastePayloadMutation(
            tool: "mac_paste_clipboard", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
            postStageScreenshotID: "stale-paste-shot-after-staging")
        check("paste payload screenshot token change after staging blocks Command-V without retry",
              screenshotTokenChangedAfterStaging.clipboardStageCount == 1 &&
                !screenshotTokenChangedAfterStaging.dispatchScreenshotTokenMatches &&
                screenshotTokenChangedAfterStaging.commandVDispatchCount == 0 &&
                screenshotTokenChangedAfterStaging.pasteEventCount == 0 &&
                screenshotTokenChangedAfterStaging.clipboardRestored &&
                !screenshotTokenChangedAfterStaging.clipboardChangePreserved)

        let windowIDChangedAfterStaging = try runPastePayloadMutation(
            tool: "mac_paste_file", bundleIdentifier: targetBundleID, operations: pasteOperations,
            expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
            screenshotWindowIdentity: pasteScreenshotWindowIdentity,
            expectedForegroundIdentity: pasteForegroundIdentity,
            currentForegroundIdentity: pasteForegroundIdentity,
            expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
            expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root,
            postStageWindowID: pasteWindowID + 1)
        check("paste payload window ID change after staging blocks Command-V without retry",
              windowIDChangedAfterStaging.clipboardStageCount == 1 &&
                !windowIDChangedAfterStaging.dispatchWindowIdentityMatches &&
                windowIDChangedAfterStaging.commandVDispatchCount == 0 &&
                windowIDChangedAfterStaging.pasteEventCount == 0 &&
                windowIDChangedAfterStaging.clipboardRestored &&
                !windowIDChangedAfterStaging.clipboardChangePreserved)

        for tool in pasteTools {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: tool, background: true, consumesScreenshotBaseline: true) else {
                throw TestFailure.missingNativeInputPolicyMapping
            }
            let allowedPaste = try runPastePayloadMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: operations,
                expectedTargetIdentity: pasteTargetIdentity, currentTargetIdentity: pasteTargetIdentity,
                screenshotWindowIdentity: pasteScreenshotWindowIdentity,
                expectedForegroundIdentity: pasteForegroundIdentity,
                currentForegroundIdentity: pasteForegroundIdentity,
                expectedScreenshotID: pasteScreenshotID, currentScreenshotID: pasteScreenshotID,
                expectedWindowID: pasteWindowID, currentWindowID: pasteWindowID, at: root)
            check("\(tool) authorized pre-stage contract writes once and dispatches one complete Command-V pair",
                  allowedPaste.policyReadWhileHoldingLock && allowedPaste.entryPolicyAllowsMutation &&
                    allowedPaste.routeMatches && allowedPaste.targetIdentityMatches &&
                    allowedPaste.screenshotWindowIdentityMatches && allowedPaste.foregroundIdentityMatches &&
                    allowedPaste.screenshotTokenMatches && allowedPaste.windowIdentityMatches &&
                    allowedPaste.preStagePolicyAllowsMutation && allowedPaste.clipboardStageCount == 1 &&
                    allowedPaste.dispatchPolicyAllowsMutation &&
                    allowedPaste.dispatchTargetIdentityMatches &&
                    allowedPaste.dispatchScreenshotWindowIdentityMatches &&
                    allowedPaste.dispatchForegroundIdentityMatches &&
                    allowedPaste.dispatchScreenshotTokenMatches && allowedPaste.dispatchWindowIdentityMatches &&
                    allowedPaste.commandVDispatchCount == 1 && allowedPaste.pasteEventCount == 2 &&
                    allowedPaste.clipboardRestored && !allowedPaste.clipboardChangePreserved)
        }

        guard let visualKeyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: true) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background visual key route maps to observation plus backgroundInput",
              visualKeyOperations == [.observation, .backgroundInput])
        let visualScreenshotID = "synthetic-visual-key-shot"
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let visualKeyEntryState = AppAccessPolicyStore.load(at: root)
        check("visual key entry grants allow the exact synthetic target and screenshot window",
              AppAccessPolicyEnforcement.allows(
                visualKeyEntryState, bundleIdentifier: targetBundleID,
                operations: visualKeyOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedVisualKey = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("revoked visual key grant after entry prevents both events and preserves the unconsumed token",
              revokedVisualKey.policyReadWhileHoldingLock &&
                revokedVisualKey.screenshotTokenMatches && revokedVisualKey.targetIdentityMatches &&
                revokedVisualKey.screenshotWindowIdentityMatches &&
                !revokedVisualKey.policyAllowsMutation && !revokedVisualKey.tokenConsumed &&
                revokedVisualKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedVisualKeyPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let staleVisualKeyWindow = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: reusedVisualKeyPID,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("visual key screenshot window with reused PID and changed process-start sends zero events",
              staleVisualKeyWindow.screenshotTokenMatches && staleVisualKeyWindow.targetIdentityMatches &&
                !staleVisualKeyWindow.screenshotWindowIdentityMatches &&
                !staleVisualKeyWindow.tokenConsumed && staleVisualKeyWindow.dispatchCount == 0)

        let changedVisualKeyPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedVisualKeyPID = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: changedVisualKeyPID,
            screenshotWindowIdentity: changedVisualKeyPID,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("visual key target and screenshot window with a different PID send zero events",
              !mismatchedVisualKeyPID.targetIdentityMatches &&
                !mismatchedVisualKeyPID.screenshotWindowIdentityMatches &&
                mismatchedVisualKeyPID.dispatchCount == 0)

        let mismatchedVisualWindowID = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID,
            expectedWindowID: 101, currentWindowID: 102, at: root)
        check("visual key screenshot token with a changed window ID sends zero events",
              mismatchedVisualWindowID.screenshotTokenMatches &&
                !mismatchedVisualWindowID.screenshotWindowIDMatches &&
                mismatchedVisualWindowID.dispatchCount == 0)

        let wrongVisualKeyBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedVisualKeyTarget = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: wrongVisualKeyBundle,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("visual key target with matching PID/start but a different bundle sends zero events",
              !mismatchedVisualKeyTarget.targetIdentityMatches &&
                mismatchedVisualKeyTarget.screenshotWindowIdentityMatches &&
                mismatchedVisualKeyTarget.dispatchCount == 0)

        let mismatchedVisualToken = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: "newer-synthetic-shot", at: root)
        check("visual key with a replaced screenshot token sends zero events",
              !mismatchedVisualToken.screenshotTokenMatches &&
                !mismatchedVisualToken.tokenConsumed && mismatchedVisualToken.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        try markPolicyUnavailable(at: root)
        let visualPolicyUnavailable: Bool
        if case .unavailable = AppAccessPolicyStore.load(at: root) {
            visualPolicyUnavailable = true
        } else {
            visualPolicyUnavailable = false
        }
        let unavailableVisualKey = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("unavailable visual key policy sends zero events and preserves the token",
              visualPolicyUnavailable && !unavailableVisualKey.policyAllowsMutation &&
                !unavailableVisualKey.tokenConsumed && unavailableVisualKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualKey = try runVisualKeyMutation(
            bundleIdentifier: targetBundleID, operations: visualKeyOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("authorized visual key contract consumes one token and emits a complete down/up pair",
              allowedVisualKey.policyReadWhileHoldingLock &&
                allowedVisualKey.screenshotTokenMatches && allowedVisualKey.targetIdentityMatches &&
                allowedVisualKey.screenshotWindowIdentityMatches &&
                allowedVisualKey.policyAllowsMutation && allowedVisualKey.tokenConsumed &&
                allowedVisualKey.dispatchCount == 2)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedVisualKeyEntryState = AppAccessPolicyStore.load(at: root)
        let downgradedVisualKey = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: managedVisualKeyEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try removeManagedPolicy(at: root) })
        check("managed visual key entry refuses a queued downgrade before down and preserves its screenshot token",
              downgradedVisualKey.policyReadWhileHoldingLock && downgradedVisualKey.routeMatches &&
                !downgradedVisualKey.policyAllowsMutation && !downgradedVisualKey.tokenConsumed &&
                downgradedVisualKey.keyDownEvents == 0 && downgradedVisualKey.keyUpEvents == 0 &&
                downgradedVisualKey.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedVisualUnavailableEntryState = AppAccessPolicyStore.load(at: root)
        let unavailableVisualKeyAfterEntry = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: managedVisualUnavailableEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try markPolicyUnavailable(at: root) })
        check("managed visual key entry refuses an unavailable current policy with zero events and an unconsumed token",
              !unavailableVisualKeyAfterEntry.policyAllowsMutation &&
                !unavailableVisualKeyAfterEntry.tokenConsumed &&
                unavailableVisualKeyAfterEntry.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedVisualRevokeEntryState = AppAccessPolicyStore.load(at: root)
        let revokedVisualKeyAfterEntry = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: managedVisualRevokeEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
        check("revoked screenshot-bound visual key grant dispatches no key pair and preserves the token",
              !revokedVisualKeyAfterEntry.policyAllowsMutation && !revokedVisualKeyAfterEntry.tokenConsumed &&
                revokedVisualKeyAfterEntry.keyDownEvents == 0 && revokedVisualKeyAfterEntry.keyUpEvents == 0 &&
                revokedVisualKeyAfterEntry.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyVisualKeyEntryState = AppAccessPolicyStore.load(at: root)
        let legacyVisualKey = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: legacyVisualKeyEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root)
        check("legacy visual key entry retains legacy/legacy compatibility with one complete pair",
              legacyVisualKey.policyReadWhileHoldingLock && legacyVisualKey.routeMatches &&
                legacyVisualKey.targetIdentityMatches && legacyVisualKey.screenshotWindowIdentityMatches &&
                legacyVisualKey.policyAllowsMutation && legacyVisualKey.tokenConsumed &&
                legacyVisualKey.completedPairs == 1 && legacyVisualKey.dispatchCount == 2)

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualKeyEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedVisualKey = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: legacyToManagedVisualKeyEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try AppAccessPolicyStore.save(initialPolicy, at: root) })
        check("legacy visual key entry revalidates the exact target and current managed route grant",
              legacyToManagedVisualKey.policyReadWhileHoldingLock && legacyToManagedVisualKey.routeMatches &&
                legacyToManagedVisualKey.targetIdentityMatches &&
                legacyToManagedVisualKey.screenshotWindowIdentityMatches &&
                legacyToManagedVisualKey.policyAllowsMutation && legacyToManagedVisualKey.tokenConsumed &&
                legacyToManagedVisualKey.completedPairs == 1 && legacyToManagedVisualKey.dispatchCount == 2)

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualRevokeEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedVisualRevoked = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: legacyToManagedVisualRevokeEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
        check("legacy visual key entry refuses a newly managed route with a revoked grant before consuming the token",
              !legacyToManagedVisualRevoked.policyAllowsMutation &&
                !legacyToManagedVisualRevoked.tokenConsumed &&
                legacyToManagedVisualRevoked.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualMismatchEntryState = AppAccessPolicyStore.load(at: root)
        let mismatchedVisualKeyStart = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let legacyToManagedVisualMismatch = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: legacyToManagedVisualMismatchEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: mismatchedVisualKeyStart,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try AppAccessPolicyStore.save(initialPolicy, at: root) })
        check("legacy visual key entry refuses a reused PID with changed process-start before down",
              !legacyToManagedVisualMismatch.targetIdentityMatches &&
                !legacyToManagedVisualMismatch.policyAllowsMutation &&
                !legacyToManagedVisualMismatch.tokenConsumed && legacyToManagedVisualMismatch.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualMissingEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedVisualMissingIdentity = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: legacyToManagedVisualMissingEntryState,
            expectedIdentity: nil, currentTargetIdentity: nil, screenshotWindowIdentity: nil,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try AppAccessPolicyStore.save(initialPolicy, at: root) })
        check("legacy visual key entry refuses managed authorization when the exact target identity is unavailable",
              !legacyToManagedVisualMissingIdentity.targetIdentityMatches &&
                !legacyToManagedVisualMissingIdentity.policyAllowsMutation &&
                !legacyToManagedVisualMissingIdentity.tokenConsumed &&
                legacyToManagedVisualMissingIdentity.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToUnavailableVisualEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToUnavailableVisual = try runVisualKeyAfterEntryMutation(
            bundleIdentifier: targetBundleID, entryState: legacyToUnavailableVisualEntryState,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualScreenshotID, currentScreenshotID: visualScreenshotID, at: root,
            beforePolicyRead: { try markPolicyUnavailable(at: root) })
        check("legacy visual key entry fails closed when current policy is unavailable",
              !legacyToUnavailableVisual.policyAllowsMutation && !legacyToUnavailableVisual.tokenConsumed &&
                legacyToUnavailableVisual.dispatchCount == 0)
        try AppAccessPolicyStore.save(initialPolicy, at: root)

        guard let visualMouseOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: "click") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background screenshot-bound visual mouse click maps exactly to observation plus backgroundInput",
              visualMouseOperations == [.observation, .backgroundInput])
        let visualMouseScreenshotID = "synthetic-visual-mouse-shot"
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let visualMouseEntryState = AppAccessPolicyStore.load(at: root)
        check("visual mouse click entry grants allow the exact synthetic target and screenshot window",
              AppAccessPolicyEnforcement.allows(
                visualMouseEntryState, bundleIdentifier: targetBundleID,
                operations: visualMouseOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedVisualMouse = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("revoked visual mouse grant sends zero move/down/up events and preserves the token",
              revokedVisualMouse.policyReadWhileHoldingLock &&
                revokedVisualMouse.screenshotTokenMatches && revokedVisualMouse.targetIdentityMatches &&
                revokedVisualMouse.screenshotWindowIdentityMatches &&
                !revokedVisualMouse.policyAllowsMutation && !revokedVisualMouse.tokenConsumed &&
                revokedVisualMouse.dispatchCount == 0 && revokedVisualMouse.mouseMoveEvents == 0 &&
                revokedVisualMouse.leftMouseDownEvents == 0 && revokedVisualMouse.leftMouseUpEvents == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedVisualMousePID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let staleVisualMouseWindow = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: reusedVisualMousePID,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("visual mouse click with a reused-PID screenshot window sends zero events and preserves the token",
              !staleVisualMouseWindow.screenshotWindowIdentityMatches &&
                !staleVisualMouseWindow.tokenConsumed && staleVisualMouseWindow.dispatchCount == 0)

        let changedVisualMousePID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedVisualMousePID = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: changedVisualMousePID,
            screenshotWindowIdentity: changedVisualMousePID,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("visual mouse click with a different target/window PID sends zero events and preserves the token",
              !mismatchedVisualMousePID.targetIdentityMatches &&
                !mismatchedVisualMousePID.screenshotWindowIdentityMatches &&
                !mismatchedVisualMousePID.tokenConsumed && mismatchedVisualMousePID.dispatchCount == 0)

        let wrongVisualMouseBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedVisualMouseTarget = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: wrongVisualMouseBundle,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("visual mouse click with a different target bundle sends zero events and preserves the token",
              !mismatchedVisualMouseTarget.targetIdentityMatches &&
                !mismatchedVisualMouseTarget.tokenConsumed && mismatchedVisualMouseTarget.dispatchCount == 0)

        let mismatchedVisualMouseWindowBundle = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: wrongVisualMouseBundle,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("visual mouse click with a different screenshot-window bundle sends zero events and preserves the token",
              !mismatchedVisualMouseWindowBundle.screenshotWindowIdentityMatches &&
                !mismatchedVisualMouseWindowBundle.tokenConsumed &&
                mismatchedVisualMouseWindowBundle.dispatchCount == 0)

        let mismatchedVisualMouseToken = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: "replacement-visual-mouse-shot", at: root)
        check("visual mouse click with a replaced screenshot token sends zero events and preserves the token",
              !mismatchedVisualMouseToken.screenshotTokenMatches &&
                !mismatchedVisualMouseToken.tokenConsumed && mismatchedVisualMouseToken.dispatchCount == 0)

        let mismatchedVisualMouseWindow = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID,
            expectedWindowID: 101, currentWindowID: 102, at: root)
        check("visual mouse click with a changed window ID sends zero events and preserves the token",
              !mismatchedVisualMouseWindow.screenshotWindowIDMatches &&
                !mismatchedVisualMouseWindow.tokenConsumed && mismatchedVisualMouseWindow.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let visualMousePolicyUnavailable: Bool
        if case .unavailable = AppAccessPolicyStore.load(at: root) {
            visualMousePolicyUnavailable = true
        } else {
            visualMousePolicyUnavailable = false
        }
        let unavailableVisualMouse = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("unavailable visual mouse policy sends zero events and preserves the token",
              visualMousePolicyUnavailable && !unavailableVisualMouse.policyAllowsMutation &&
                !unavailableVisualMouse.tokenConsumed &&
                unavailableVisualMouse.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualMouse = try runVisualMouseClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID,
            currentScreenshotID: visualMouseScreenshotID, at: root)
        check("authorized visual mouse click consumes one token and dispatches move/down/up exactly once",
              allowedVisualMouse.policyReadWhileHoldingLock &&
                allowedVisualMouse.screenshotTokenMatches && allowedVisualMouse.screenshotWindowIDMatches &&
                allowedVisualMouse.targetIdentityMatches && allowedVisualMouse.screenshotWindowIdentityMatches &&
                allowedVisualMouse.policyAllowsMutation && allowedVisualMouse.tokenConsumed &&
                allowedVisualMouse.mouseMoveEvents == 1 && allowedVisualMouse.leftMouseDownEvents == 1 &&
                allowedVisualMouse.leftMouseUpEvents == 1 && allowedVisualMouse.dispatchCount == 3)

        // This component contract exercises only policy/store mapping and synthetic dispatch
        // counters; it never calls the MCP handler, CGEvent, or a real app.
        guard let visualMouseRightClickOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true,
            action: "right_click") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background screenshot-bound visual mouse right-click maps exactly to observation plus backgroundInput",
              visualMouseRightClickOperations == [.observation, .backgroundInput])

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let rightClickEntryState = AppAccessPolicyStore.load(at: root)
        check("visual mouse right-click entry grant allows the exact synthetic target route",
              AppAccessPolicyEnforcement.allows(
                rightClickEntryState, bundleIdentifier: targetBundleID,
                operations: visualMouseRightClickOperations))
        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedVisualMouseRightClick = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("revoked visual mouse right-click grant sends zero move/down/up events and preserves the token",
              revokedVisualMouseRightClick.policyReadWhileHoldingLock &&
                revokedVisualMouseRightClick.screenshotTokenMatches &&
                revokedVisualMouseRightClick.screenshotWindowIDMatches &&
                revokedVisualMouseRightClick.targetIdentityMatches &&
                revokedVisualMouseRightClick.screenshotWindowIdentityMatches &&
                !revokedVisualMouseRightClick.policyAllowsMutation &&
                !revokedVisualMouseRightClick.tokenConsumed &&
                revokedVisualMouseRightClick.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let replacedVisualMouseRightClickToken = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: "replacement-right-click-shot",
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse right-click token mismatch sends zero events and preserves token",
              !replacedVisualMouseRightClickToken.screenshotTokenMatches &&
                !replacedVisualMouseRightClickToken.tokenConsumed &&
                replacedVisualMouseRightClickToken.dispatchCount == 0)

        let changedVisualMouseRightClickWindow = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            expectedWindowID: 101, currentWindowID: 102,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse right-click window ID mismatch sends zero events and preserves token",
              !changedVisualMouseRightClickWindow.screenshotWindowIDMatches &&
                !changedVisualMouseRightClickWindow.tokenConsumed &&
                changedVisualMouseRightClickWindow.dispatchCount == 0)

        let replacedVisualMouseRightClickTarget = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: wrongVisualMouseBundle,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse right-click target bundle mismatch sends zero events and preserves token",
              !replacedVisualMouseRightClickTarget.targetIdentityMatches &&
                !replacedVisualMouseRightClickTarget.tokenConsumed &&
                replacedVisualMouseRightClickTarget.dispatchCount == 0)

        let replacedVisualMouseRightClickWindowIdentity = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: reusedVisualMousePID,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse right-click screenshot process identity mismatch sends zero events and preserves token",
              !replacedVisualMouseRightClickWindowIdentity.screenshotWindowIdentityMatches &&
                !replacedVisualMouseRightClickWindowIdentity.tokenConsumed &&
                replacedVisualMouseRightClickWindowIdentity.dispatchCount == 0)

        let unknownVisualMouseRightClickForeground = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: false, at: root)
        check("visual mouse right-click refuses when the foreground is not a known other app",
              !unknownVisualMouseRightClickForeground.foregroundIsKnownOtherApp &&
                !unknownVisualMouseRightClickForeground.tokenConsumed &&
                unknownVisualMouseRightClickForeground.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let unavailableVisualMouseRightClick = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("unavailable visual mouse right-click policy sends zero events and preserves token",
              !unavailableVisualMouseRightClick.policyAllowsMutation &&
                !unavailableVisualMouseRightClick.tokenConsumed &&
                unavailableVisualMouseRightClick.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualMouseRightClick = try runVisualMouseRightClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseRightClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("authorized visual mouse right-click consumes one token and dispatches move/right-down/right-up once",
              allowedVisualMouseRightClick.policyReadWhileHoldingLock &&
                allowedVisualMouseRightClick.screenshotTokenMatches &&
                allowedVisualMouseRightClick.screenshotWindowIDMatches &&
                allowedVisualMouseRightClick.targetIdentityMatches &&
                allowedVisualMouseRightClick.screenshotWindowIdentityMatches &&
                allowedVisualMouseRightClick.foregroundIsKnownOtherApp &&
                allowedVisualMouseRightClick.policyAllowsMutation &&
                allowedVisualMouseRightClick.tokenConsumed &&
                allowedVisualMouseRightClick.mouseMoveEvents == 1 &&
                allowedVisualMouseRightClick.rightMouseDownEvents == 1 &&
                allowedVisualMouseRightClick.rightMouseUpEvents == 1 &&
                allowedVisualMouseRightClick.dispatchCount == 3)

        guard let visualMouseDoubleClickOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true,
            action: "double_click") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background screenshot-bound visual mouse double-click maps exactly to observation plus backgroundInput",
              visualMouseDoubleClickOperations == [.observation, .backgroundInput])

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let doubleClickEntryState = AppAccessPolicyStore.load(at: root)
        check("visual mouse double-click entry grant allows the exact synthetic target route",
              AppAccessPolicyEnforcement.allows(
                doubleClickEntryState, bundleIdentifier: targetBundleID,
                operations: visualMouseDoubleClickOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedVisualMouseDoubleClick = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("revoked visual mouse double-click grant sends zero events and preserves the token",
              revokedVisualMouseDoubleClick.policyReadWhileHoldingLock &&
                revokedVisualMouseDoubleClick.screenshotTokenMatches &&
                revokedVisualMouseDoubleClick.screenshotWindowIDMatches &&
                revokedVisualMouseDoubleClick.targetIdentityMatches &&
                revokedVisualMouseDoubleClick.screenshotWindowIdentityMatches &&
                revokedVisualMouseDoubleClick.foregroundIsKnownOtherApp &&
                !revokedVisualMouseDoubleClick.policyAllowsMutation &&
                !revokedVisualMouseDoubleClick.tokenConsumed &&
                revokedVisualMouseDoubleClick.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let replacedVisualMouseDoubleClickToken = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: "replacement-double-click-shot",
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse double-click token mismatch sends zero events and preserves the token",
              !replacedVisualMouseDoubleClickToken.screenshotTokenMatches &&
                !replacedVisualMouseDoubleClickToken.tokenConsumed &&
                replacedVisualMouseDoubleClickToken.dispatchCount == 0)

        let changedVisualMouseDoubleClickWindow = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            expectedWindowID: 101, currentWindowID: 102,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse double-click window ID mismatch sends zero events and preserves the token",
              !changedVisualMouseDoubleClickWindow.screenshotWindowIDMatches &&
                !changedVisualMouseDoubleClickWindow.tokenConsumed &&
                changedVisualMouseDoubleClickWindow.dispatchCount == 0)

        let mismatchedVisualMouseDoubleClickTarget = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedVisualMousePID,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse double-click target process identity mismatch sends zero events and preserves the token",
              !mismatchedVisualMouseDoubleClickTarget.targetIdentityMatches &&
                !mismatchedVisualMouseDoubleClickTarget.tokenConsumed &&
                mismatchedVisualMouseDoubleClickTarget.dispatchCount == 0)

        let mismatchedVisualMouseDoubleClickWindowIdentity = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: reusedVisualMousePID,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse double-click screenshot process identity mismatch sends zero events and preserves the token",
              !mismatchedVisualMouseDoubleClickWindowIdentity.screenshotWindowIdentityMatches &&
                !mismatchedVisualMouseDoubleClickWindowIdentity.tokenConsumed &&
                mismatchedVisualMouseDoubleClickWindowIdentity.dispatchCount == 0)

        let unknownVisualMouseDoubleClickForeground = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: false, at: root)
        check("visual mouse double-click refuses an unknown or target foreground and preserves the token",
              !unknownVisualMouseDoubleClickForeground.foregroundIsKnownOtherApp &&
                !unknownVisualMouseDoubleClickForeground.tokenConsumed &&
                unknownVisualMouseDoubleClickForeground.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let unavailableVisualMouseDoubleClick = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("unavailable visual mouse double-click policy sends zero events and preserves the token",
              !unavailableVisualMouseDoubleClick.policyAllowsMutation &&
                !unavailableVisualMouseDoubleClick.tokenConsumed &&
                unavailableVisualMouseDoubleClick.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualMouseDoubleClick = try runVisualMouseDoubleClickMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDoubleClickOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("authorized visual mouse double-click consumes one token and dispatches one move plus exactly two left down/up pairs",
              allowedVisualMouseDoubleClick.policyReadWhileHoldingLock &&
                allowedVisualMouseDoubleClick.screenshotTokenMatches &&
                allowedVisualMouseDoubleClick.screenshotWindowIDMatches &&
                allowedVisualMouseDoubleClick.targetIdentityMatches &&
                allowedVisualMouseDoubleClick.screenshotWindowIdentityMatches &&
                allowedVisualMouseDoubleClick.foregroundIsKnownOtherApp &&
                allowedVisualMouseDoubleClick.policyAllowsMutation &&
                allowedVisualMouseDoubleClick.tokenConsumed &&
                allowedVisualMouseDoubleClick.mouseMoveEvents == 1 &&
                allowedVisualMouseDoubleClick.leftMouseDownEvents == 2 &&
                allowedVisualMouseDoubleClick.leftMouseUpEvents == 2 &&
                allowedVisualMouseDoubleClick.dispatchCount == 5)

        let skyLightMouseScreenshotID = "synthetic-skylight-mouse-capture"
        let skyLightMouseWindowID = 202
        let skyLightMouseForegroundIdentity = AppAccessPolicyAXProcessIdentity(
            pid: 813, processStartSeconds: 410, processStartMicroseconds: 19,
            bundleIdentifier: controlBundleID)
        let changedSkyLightMouseForegroundIdentity = AppAccessPolicyAXProcessIdentity(
            pid: 813, processStartSeconds: 411, processStartMicroseconds: 19,
            bundleIdentifier: controlBundleID)

        func checkSkyLightMouseRefusal(_ name: String, _ result: SkyLightMouseMutationResult,
                                       reasonFailed: Bool) {
            check(name, reasonFailed && !result.authorizationAllowed && result.tokenPreserved &&
                    result.dispatchCount == 0 && result.leftMouseDownEvents == 0 &&
                    result.leftMouseUpEvents == 0 && result.clickStates.isEmpty)
        }

        for action in ["click", "double_click"] {
            guard let skyLightMouseOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: action) else {
                throw TestFailure.missingNativeInputPolicyMapping
            }
            check("background screenshot-bound SkyLight mouse \(action) maps exactly to observation plus backgroundInput",
                  skyLightMouseOperations == [.observation, .backgroundInput])

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let revokedSkyLightMouse = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            check("entry SkyLight mouse \(action) grant permits the exact synthetic target route",
                  revokedSkyLightMouse.exactRouteMatches && revokedSkyLightMouse.targetIdentityMatches &&
                    revokedSkyLightMouse.screenshotWindowIdentityMatches &&
                    revokedSkyLightMouse.foregroundIdentityMatches &&
                    revokedSkyLightMouse.policyAllowsMutation)

            try AppAccessPolicyStore.save(revokedPolicy, at: root)
            let revoked = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("revoked SkyLight mouse \(action) grant preserves its token and sends zero events",
                                      revoked, reasonFailed: !revoked.policyAllowsMutation)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let replacedToken = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: "replacement-skylight-mouse-capture",
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) token mismatch preserves its token and sends zero events",
                                      replacedToken, reasonFailed: !replacedToken.screenshotTokenMatches)

            let changedWindow = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID + 1,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) window mismatch preserves its token and sends zero events",
                                      changedWindow, reasonFailed: !changedWindow.screenshotWindowIDMatches)

            let changedTarget = AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: targetBundleID)
            let mismatchedTarget = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: changedTarget,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) target process mismatch preserves its token and sends zero events",
                                      mismatchedTarget, reasonFailed: !mismatchedTarget.targetIdentityMatches)

            let reusedWindowPID = AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid,
                processStartSeconds: axRefIdentity.processStartSeconds + 1,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: targetBundleID)
            let mismatchedScreenshotWindow = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: reusedWindowPID,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) screenshot-window identity mismatch preserves its token and sends zero events",
                                      mismatchedScreenshotWindow,
                                      reasonFailed: !mismatchedScreenshotWindow.screenshotWindowIdentityMatches)

            let unknownForeground = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: nil, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) with unknown foreground preserves its token and sends zero events",
                                      unknownForeground,
                                      reasonFailed: !unknownForeground.foregroundIsKnownOtherApp)

            let targetForeground = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: axRefIdentity, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) with target foreground preserves its token and sends zero events",
                                      targetForeground,
                                      reasonFailed: !targetForeground.foregroundIsKnownOtherApp)

            let changedForeground = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: changedSkyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("SkyLight mouse \(action) with changed foreground identity preserves its token and sends zero events",
                                      changedForeground,
                                      reasonFailed: !changedForeground.foregroundIdentityMatches)

            try markPolicyUnavailable(at: root)
            let unavailable = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            checkSkyLightMouseRefusal("unavailable SkyLight mouse \(action) policy preserves its token and sends zero events",
                                      unavailable, reasonFailed: !unavailable.policyAllowsMutation)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let authorized = try runSkyLightMouseMutation(
                action: action, bundleIdentifier: targetBundleID, operations: skyLightMouseOperations,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                screenshotWindowIdentity: axRefIdentity,
                expectedScreenshotID: skyLightMouseScreenshotID,
                currentScreenshotID: skyLightMouseScreenshotID,
                expectedWindowID: skyLightMouseWindowID, currentWindowID: skyLightMouseWindowID,
                expectedForegroundIdentity: skyLightMouseForegroundIdentity,
                currentForegroundIdentity: skyLightMouseForegroundIdentity, at: root)
            let expectedPairCount = action == "click" ? 1 : 2
            let expectedClickStates = action == "click" ? [1] : [1, 2]
            check("authorized SkyLight mouse \(action) uses the exact route, consumes one token, and sends \(expectedPairCount) complete pair(s)",
                  authorized.policyReadWhileHoldingLock && authorized.exactRouteMatches &&
                    authorized.screenshotTokenMatches && authorized.screenshotWindowIDMatches &&
                    authorized.targetIdentityMatches && authorized.screenshotWindowIdentityMatches &&
                    authorized.foregroundIdentityMatches && authorized.foregroundIsKnownOtherApp &&
                    authorized.policyAllowsMutation && authorized.authorizationAllowed &&
                    authorized.tokenConsumptionCount == 1 &&
                    authorized.leftMouseDownEvents == expectedPairCount &&
                    authorized.leftMouseUpEvents == expectedPairCount &&
                    authorized.clickStates == expectedClickStates &&
                    authorized.dispatchCount == expectedPairCount * 2)
        }

        guard let visualMouseDragOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: "drag") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background screenshot-bound visual mouse drag maps exactly to observation plus backgroundInput",
              visualMouseDragOperations == [.observation, .backgroundInput])

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedVisualMouseDrag = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("revoked visual mouse drag grant sends zero events and preserves the screenshot token",
              revokedVisualMouseDrag.policyReadWhileHoldingLock &&
                revokedVisualMouseDrag.screenshotTokenMatches &&
                revokedVisualMouseDrag.screenshotWindowIDMatches &&
                revokedVisualMouseDrag.targetIdentityMatches &&
                revokedVisualMouseDrag.screenshotWindowIdentityMatches &&
                revokedVisualMouseDrag.foregroundIsKnownOtherApp &&
                !revokedVisualMouseDrag.policyAllowsMutation &&
                !revokedVisualMouseDrag.tokenConsumed && revokedVisualMouseDrag.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let replacedVisualMouseDragToken = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: "replacement-drag-shot",
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse drag token mismatch sends zero events and preserves the token",
              !replacedVisualMouseDragToken.screenshotTokenMatches &&
                !replacedVisualMouseDragToken.tokenConsumed && replacedVisualMouseDragToken.dispatchCount == 0)

        let changedVisualMouseDragWindow = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            expectedWindowID: 101, currentWindowID: 102,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse drag screenshot window mismatch sends zero events and preserves the token",
              !changedVisualMouseDragWindow.screenshotWindowIDMatches &&
                !changedVisualMouseDragWindow.tokenConsumed && changedVisualMouseDragWindow.dispatchCount == 0)

        let mismatchedVisualMouseDragTarget = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedVisualMousePID,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse drag target process identity mismatch sends zero events and preserves the token",
              !mismatchedVisualMouseDragTarget.targetIdentityMatches &&
                !mismatchedVisualMouseDragTarget.tokenConsumed && mismatchedVisualMouseDragTarget.dispatchCount == 0)

        let mismatchedVisualMouseDragWindowIdentity = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: reusedVisualMousePID,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse drag screenshot-window process identity mismatch sends zero events and preserves the token",
              !mismatchedVisualMouseDragWindowIdentity.screenshotWindowIdentityMatches &&
                !mismatchedVisualMouseDragWindowIdentity.tokenConsumed &&
                mismatchedVisualMouseDragWindowIdentity.dispatchCount == 0)

        let unknownVisualMouseDragForeground = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: false, at: root)
        check("visual mouse drag refuses an unknown or target foreground and preserves the token",
              !unknownVisualMouseDragForeground.foregroundIsKnownOtherApp &&
                !unknownVisualMouseDragForeground.tokenConsumed &&
                unknownVisualMouseDragForeground.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let unavailableVisualMouseDrag = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("unavailable visual mouse drag policy sends zero events and preserves the token",
              !unavailableVisualMouseDrag.policyAllowsMutation &&
                !unavailableVisualMouseDrag.tokenConsumed && unavailableVisualMouseDrag.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualMouseDrag = try runVisualMouseDragMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseDragOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("authorized visual mouse drag consumes one token and dispatches the exact 15-event drag group",
              allowedVisualMouseDrag.policyReadWhileHoldingLock &&
                allowedVisualMouseDrag.screenshotTokenMatches &&
                allowedVisualMouseDrag.screenshotWindowIDMatches &&
                allowedVisualMouseDrag.targetIdentityMatches &&
                allowedVisualMouseDrag.screenshotWindowIdentityMatches &&
                allowedVisualMouseDrag.foregroundIsKnownOtherApp &&
                allowedVisualMouseDrag.policyAllowsMutation && allowedVisualMouseDrag.tokenConsumed &&
                allowedVisualMouseDrag.mouseMoveEvents == 1 &&
                allowedVisualMouseDrag.leftMouseDownEvents == 1 &&
                allowedVisualMouseDrag.leftMouseDraggedEvents == 12 &&
                allowedVisualMouseDrag.leftMouseUpEvents == 1 &&
                allowedVisualMouseDrag.dispatchCount == 15)

        guard let visualMouseMoveOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: "move") else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background screenshot-bound visual mouse move maps exactly to observation plus backgroundInput",
              visualMouseMoveOperations == [.observation, .backgroundInput])
        // Explicit method=mouse and auto after AXMouseUnavailable share this managed pre-dispatch contract.
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let visualMouseMoveEntryState = AppAccessPolicyStore.load(at: root)
        check("visual mouse move entry grant allows the exact synthetic target route",
              AppAccessPolicyEnforcement.allows(
                visualMouseMoveEntryState, bundleIdentifier: targetBundleID,
                operations: visualMouseMoveOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedVisualMouseMove = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("revoked visual mouse move grant sends zero events and preserves the screenshot token",
              revokedVisualMouseMove.policyReadWhileHoldingLock &&
                revokedVisualMouseMove.screenshotTokenMatches &&
                revokedVisualMouseMove.screenshotWindowIDMatches &&
                revokedVisualMouseMove.targetIdentityMatches &&
                revokedVisualMouseMove.screenshotWindowIdentityMatches &&
                revokedVisualMouseMove.foregroundIsKnownOtherApp &&
                !revokedVisualMouseMove.policyAllowsMutation &&
                !revokedVisualMouseMove.tokenConsumed && revokedVisualMouseMove.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let replacedVisualMouseMoveToken = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: "replacement-visual-mouse-move-shot",
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse move token mismatch sends zero events and preserves the token",
              !replacedVisualMouseMoveToken.screenshotTokenMatches &&
                !replacedVisualMouseMoveToken.tokenConsumed &&
                replacedVisualMouseMoveToken.dispatchCount == 0)

        let changedVisualMouseMoveWindow = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            expectedWindowID: 101, currentWindowID: 102,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse move window ID mismatch sends zero events and preserves the token",
              !changedVisualMouseMoveWindow.screenshotWindowIDMatches &&
                !changedVisualMouseMoveWindow.tokenConsumed &&
                changedVisualMouseMoveWindow.dispatchCount == 0)

        let reusedVisualMouseMovePID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedVisualMouseMoveTarget = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedVisualMouseMovePID,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse move target process identity mismatch sends zero events and preserves the token",
              !mismatchedVisualMouseMoveTarget.targetIdentityMatches &&
                !mismatchedVisualMouseMoveTarget.tokenConsumed &&
                mismatchedVisualMouseMoveTarget.dispatchCount == 0)

        let mismatchedVisualMouseMoveWindowIdentity = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: reusedVisualMouseMovePID,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("visual mouse move screenshot-window process identity mismatch sends zero events and preserves the token",
              !mismatchedVisualMouseMoveWindowIdentity.screenshotWindowIdentityMatches &&
                !mismatchedVisualMouseMoveWindowIdentity.tokenConsumed &&
                mismatchedVisualMouseMoveWindowIdentity.dispatchCount == 0)

        let unknownVisualMouseMoveForeground = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: false, at: root)
        check("visual mouse move refuses an unknown or target foreground and preserves the token",
              !unknownVisualMouseMoveForeground.foregroundIsKnownOtherApp &&
                !unknownVisualMouseMoveForeground.tokenConsumed &&
                unknownVisualMouseMoveForeground.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let unavailableVisualMouseMove = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("unavailable visual mouse move policy sends zero events and preserves the token",
              !unavailableVisualMouseMove.policyAllowsMutation &&
                !unavailableVisualMouseMove.tokenConsumed &&
                unavailableVisualMouseMove.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualMouseMove = try runVisualMouseMoveMutation(
            bundleIdentifier: targetBundleID, operations: visualMouseMoveOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualMouseScreenshotID, currentScreenshotID: visualMouseScreenshotID,
            foregroundIsKnownOtherApp: true, at: root)
        check("authorized visual mouse move consumes one token and dispatches exactly one mouseMoved event",
              allowedVisualMouseMove.policyReadWhileHoldingLock &&
                allowedVisualMouseMove.screenshotTokenMatches &&
                allowedVisualMouseMove.screenshotWindowIDMatches &&
                allowedVisualMouseMove.targetIdentityMatches &&
                allowedVisualMouseMove.screenshotWindowIdentityMatches &&
                allowedVisualMouseMove.foregroundIsKnownOtherApp &&
                allowedVisualMouseMove.policyAllowsMutation && allowedVisualMouseMove.tokenConsumed &&
                allowedVisualMouseMove.mouseMoveEvents == 1 && allowedVisualMouseMove.dispatchCount == 1)

        guard let visualTypeTextOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_type_text", background: true, consumesScreenshotBaseline: true) else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("background screenshot-bound visual type text maps exactly to observation plus backgroundInput",
              visualTypeTextOperations == [.observation, .backgroundInput])
        let visualTypeTextScreenshotID = "synthetic-visual-type-text-shot"
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let visualTypeTextEntryState = AppAccessPolicyStore.load(at: root)
        check("visual type text entry grants allow the exact synthetic target and screenshot window",
              AppAccessPolicyEnforcement.allows(
                visualTypeTextEntryState, bundleIdentifier: targetBundleID,
                operations: visualTypeTextOperations) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(axRefIdentity, axRefIdentity))

        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let revokedBeforeVisualTextPair = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID, pairCount: 3, at: root,
            afterCompletingPair: { _ in })
        check("revoked visual type text grant before the first pair sends zero events and preserves its token",
              revokedBeforeVisualTextPair.policyReadCount == 1 &&
                revokedBeforeVisualTextPair.screenshotTokenMatchedBeforeFirstPair &&
                !revokedBeforeVisualTextPair.policyAllowsMutation &&
                revokedBeforeVisualTextPair.completedPairs == 0 &&
                revokedBeforeVisualTextPair.tokenConsumptionCount == 0 &&
                revokedBeforeVisualTextPair.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let replacedVisualTextToken = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: "replacement-visual-type-text-shot", pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("visual type text with a replaced token refuses before consuming or dispatching",
              !replacedVisualTextToken.screenshotTokenMatchedBeforeFirstPair &&
                replacedVisualTextToken.completedPairs == 0 &&
                replacedVisualTextToken.tokenConsumptionCount == 0 &&
                replacedVisualTextToken.dispatchCount == 0)

        let changedVisualTextWindowID = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID,
            expectedWindowID: 101, currentWindowID: 102, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("visual type text with a changed screenshot window ID refuses before consumption",
              !changedVisualTextWindowID.screenshotTokenMatchedBeforeFirstPair &&
                changedVisualTextWindowID.completedPairs == 0 &&
                changedVisualTextWindowID.tokenConsumptionCount == 0 &&
                changedVisualTextWindowID.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let revokedBetweenVisualTextPairs = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID, pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            })
        check("visual type text rechecks between pairs, preserves key-up, and stops before the next down",
              revokedBetweenVisualTextPairs.policyReadCount == 2 &&
                !revokedBetweenVisualTextPairs.policyAllowsMutation &&
                revokedBetweenVisualTextPairs.refusedBeforePair == 2 &&
                revokedBetweenVisualTextPairs.completedPairs == 1 &&
                revokedBetweenVisualTextPairs.keyDownEvents == 1 &&
                revokedBetweenVisualTextPairs.keyUpEvents == 1 &&
                revokedBetweenVisualTextPairs.tokenConsumptionCount == 1 &&
                revokedBetweenVisualTextPairs.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedVisualTextPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedVisualTextIdentity = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: reusedVisualTextPID,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("visual type text with a reused-PID process-start mismatch sends zero events and preserves its token",
              !mismatchedVisualTextIdentity.targetIdentityMatches &&
                mismatchedVisualTextIdentity.completedPairs == 0 &&
                mismatchedVisualTextIdentity.tokenConsumptionCount == 0 &&
                mismatchedVisualTextIdentity.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let visualTypeTextPolicyUnavailable: Bool
        if case .unavailable = AppAccessPolicyStore.load(at: root) {
            visualTypeTextPolicyUnavailable = true
        } else {
            visualTypeTextPolicyUnavailable = false
        }
        let unavailableVisualText = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("unavailable visual type text policy sends zero events and preserves its token",
              visualTypeTextPolicyUnavailable && !unavailableVisualText.policyAllowsMutation &&
                unavailableVisualText.completedPairs == 0 &&
                unavailableVisualText.tokenConsumptionCount == 0 &&
                unavailableVisualText.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedVisualTextPairs = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID, pairCount: 3, at: root,
            afterCompletingPair: { _ in })
        check("authorized visual type text rechecks each pair and consumes its token exactly once",
              allowedVisualTextPairs.policyReadCount == 3 &&
                allowedVisualTextPairs.screenshotTokenMatchedBeforeFirstPair &&
                allowedVisualTextPairs.targetIdentityMatches &&
                allowedVisualTextPairs.screenshotWindowIdentityMatches &&
                allowedVisualTextPairs.policyAllowsMutation &&
                allowedVisualTextPairs.completedPairs == 3 &&
                allowedVisualTextPairs.keyDownEvents == 3 &&
                allowedVisualTextPairs.keyUpEvents == 3 &&
                allowedVisualTextPairs.tokenConsumptionCount == 1 &&
                allowedVisualTextPairs.dispatchCount == 6)

        let runVisualTextAfterEntry: (
            AppAccessPolicyStoreState,
            AppAccessPolicyAXProcessIdentity?,
            AppAccessPolicyAXProcessIdentity?,
            String?,
            Int,
            (Int) throws -> Void,
            (Int) throws -> Void
        ) throws -> VisualTypeTextMutationResult = { entryState, currentIdentity, screenshotIdentity,
                                                     currentToken, currentWindowID, beforeRead, afterPair in
            try runVisualTypeTextMutation(
                bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
                expectedIdentity: axRefIdentity, currentTargetIdentity: currentIdentity,
                screenshotWindowIdentity: screenshotIdentity,
                expectedScreenshotID: visualTypeTextScreenshotID,
                currentScreenshotID: currentToken,
                expectedWindowID: 101, currentWindowID: currentWindowID, pairCount: 3, at: root,
                entryState: entryState, beforePolicyRead: beforeRead,
                afterCompletingPair: afterPair)
        }
        let noVisualTextMutation: (Int) throws -> Void = { _ in }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedVisualTextEntryState = AppAccessPolicyStore.load(at: root)
        let managedVisualTextRefusals: [(String, () throws -> Void)] = [
            ("legacy downgrade", { try removeManagedPolicy(at: root) }),
            ("unavailable policy", { try markPolicyUnavailable(at: root) }),
            ("revoked grant", { try AppAccessPolicyStore.save(revokedPolicy, at: root) })
        ]
        for (caseName, mutatePolicy) in managedVisualTextRefusals {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let refused = try runVisualTextAfterEntry(
                managedVisualTextEntryState, axRefIdentity, axRefIdentity,
                visualTypeTextScreenshotID, 101,
                { pairIndex in if pairIndex == 1 { try mutatePolicy() } }, noVisualTextMutation)
            check("managed visual type text entry refuses \(caseName) before down and preserves its token",
                  refused.policyReadCount == 1 && refused.policyReadWhileHoldingLock && refused.routeMatches &&
                    !refused.policyAllowsMutation && refused.completedPairs == 0 &&
                    refused.tokenConsumptionCount == 0 && refused.dispatchCount == 0)
        }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let downgradedBetweenVisualTextPairs = try runVisualTextAfterEntry(
            managedVisualTextEntryState, axRefIdentity, axRefIdentity,
            visualTypeTextScreenshotID, 101, noVisualTextMutation,
            { completedPair in if completedPair == 1 { try removeManagedPolicy(at: root) } })
        check("managed visual type text downgrade after one pair blocks later pairs with partial outcome evidence",
              downgradedBetweenVisualTextPairs.policyReadCount == 2 &&
                downgradedBetweenVisualTextPairs.policyReadWhileHoldingLock &&
                !downgradedBetweenVisualTextPairs.policyAllowsMutation &&
                downgradedBetweenVisualTextPairs.refusedBeforePair == 2 &&
                downgradedBetweenVisualTextPairs.completedPairs == 1 &&
                downgradedBetweenVisualTextPairs.keyDownEvents == 1 &&
                downgradedBetweenVisualTextPairs.keyUpEvents == 1 &&
                downgradedBetweenVisualTextPairs.tokenConsumptionCount == 1 &&
                downgradedBetweenVisualTextPairs.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedManagedVisualTextIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedManagedVisualText = try runVisualTextAfterEntry(
            managedVisualTextEntryState, reusedManagedVisualTextIdentity, axRefIdentity,
            visualTypeTextScreenshotID, 101, noVisualTextMutation, noVisualTextMutation)
        check("managed visual type text refuses changed target identity before down and preserves its token",
              !mismatchedManagedVisualText.targetIdentityMatches &&
                !mismatchedManagedVisualText.policyAllowsMutation &&
                mismatchedManagedVisualText.completedPairs == 0 &&
                mismatchedManagedVisualText.tokenConsumptionCount == 0 &&
                mismatchedManagedVisualText.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyVisualTextEntryState = AppAccessPolicyStore.load(at: root)
        let legacyVisualTextPairs = try runVisualTextAfterEntry(
            legacyVisualTextEntryState, axRefIdentity, axRefIdentity,
            visualTypeTextScreenshotID, 101, noVisualTextMutation, noVisualTextMutation)
        check("legacy visual type text entry retains legacy/legacy complete-pair compatibility",
              legacyVisualTextPairs.policyReadCount == 3 &&
                legacyVisualTextPairs.policyReadWhileHoldingLock && legacyVisualTextPairs.routeMatches &&
                legacyVisualTextPairs.policyAllowsMutation && legacyVisualTextPairs.completedPairs == 3 &&
                legacyVisualTextPairs.keyDownEvents == 3 && legacyVisualTextPairs.keyUpEvents == 3 &&
                legacyVisualTextPairs.tokenConsumptionCount == 1 && legacyVisualTextPairs.dispatchCount == 6)

        let failedLegacyVisualTextTokenConsumption = try runVisualTypeTextMutation(
            bundleIdentifier: targetBundleID, operations: visualTypeTextOperations,
            expectedIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            screenshotWindowIdentity: axRefIdentity,
            expectedScreenshotID: visualTypeTextScreenshotID,
            currentScreenshotID: visualTypeTextScreenshotID, pairCount: 3, at: root,
            entryState: legacyVisualTextEntryState, screenshotTokenConsumptionSucceeds: false,
            afterCompletingPair: { _ in })
        check("legacy visual type text refuses a failed pre-down token consumption with zero events",
              failedLegacyVisualTextTokenConsumption.policyReadCount == 1 &&
                failedLegacyVisualTextTokenConsumption.policyReadWhileHoldingLock &&
                failedLegacyVisualTextTokenConsumption.routeMatches &&
                failedLegacyVisualTextTokenConsumption.screenshotTokenMatchedBeforeFirstPair &&
                failedLegacyVisualTextTokenConsumption.policyAllowsMutation &&
                failedLegacyVisualTextTokenConsumption.refusedBeforePair == 1 &&
                failedLegacyVisualTextTokenConsumption.completedPairs == 0 &&
                failedLegacyVisualTextTokenConsumption.tokenConsumptionCount == 0 &&
                failedLegacyVisualTextTokenConsumption.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualTextEntryState = AppAccessPolicyStore.load(at: root)
        let legacyToManagedVisualText = try runVisualTextAfterEntry(
            legacyToManagedVisualTextEntryState, axRefIdentity, axRefIdentity,
            visualTypeTextScreenshotID, 101,
            { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) } },
            noVisualTextMutation)
        check("legacy visual type text entry continues with exact screenshot identity and current managed grant",
              legacyToManagedVisualText.policyReadCount == 3 &&
                legacyToManagedVisualText.policyReadWhileHoldingLock && legacyToManagedVisualText.routeMatches &&
                legacyToManagedVisualText.targetIdentityMatches &&
                legacyToManagedVisualText.screenshotWindowIdentityMatches &&
                legacyToManagedVisualText.policyAllowsMutation && legacyToManagedVisualText.completedPairs == 3 &&
                legacyToManagedVisualText.tokenConsumptionCount == 1 &&
                legacyToManagedVisualText.dispatchCount == 6)

        try removeManagedPolicy(at: root)
        let legacyToManagedRevokedVisualTextEntry = AppAccessPolicyStore.load(at: root)
        let revokedLegacyVisualTextGrant = try runVisualTextAfterEntry(
            legacyToManagedRevokedVisualTextEntry, axRefIdentity, axRefIdentity,
            visualTypeTextScreenshotID, 101,
            { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) } },
            noVisualTextMutation)
        check("legacy-to-managed visual type text refuses a revoked grant before down and preserves its token",
              !revokedLegacyVisualTextGrant.policyAllowsMutation &&
                revokedLegacyVisualTextGrant.completedPairs == 0 &&
                revokedLegacyVisualTextGrant.tokenConsumptionCount == 0 &&
                revokedLegacyVisualTextGrant.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualTextWindowIdentityEntry = AppAccessPolicyStore.load(at: root)
        let mismatchedVisualTextScreenshotIdentity = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let changedLegacyVisualTextWindowIdentity = try runVisualTextAfterEntry(
            legacyToManagedVisualTextWindowIdentityEntry, axRefIdentity,
            mismatchedVisualTextScreenshotIdentity, visualTypeTextScreenshotID, 101,
            { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) } },
            noVisualTextMutation)
        check("legacy-to-managed visual type text refuses changed screenshot process identity before token consumption",
              !changedLegacyVisualTextWindowIdentity.screenshotWindowIdentityMatches &&
                changedLegacyVisualTextWindowIdentity.completedPairs == 0 &&
                changedLegacyVisualTextWindowIdentity.tokenConsumptionCount == 0 &&
                changedLegacyVisualTextWindowIdentity.dispatchCount == 0)

        let legacyVisualTextIdentityMismatches: [(String, AppAccessPolicyAXProcessIdentity)] = [
            ("PID", AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid + 1, processStartSeconds: axRefIdentity.processStartSeconds,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: axRefIdentity.bundleIdentifier)),
            ("process-start", AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: axRefIdentity.bundleIdentifier)),
            ("bundle", AppAccessPolicyAXProcessIdentity(
                pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
                processStartMicroseconds: axRefIdentity.processStartMicroseconds,
                bundleIdentifier: controlBundleID))
        ]
        for (dimension, mismatchedIdentity) in legacyVisualTextIdentityMismatches {
            try removeManagedPolicy(at: root)
            let legacyEntryState = AppAccessPolicyStore.load(at: root)
            let refused = try runVisualTextAfterEntry(
                legacyEntryState, mismatchedIdentity, axRefIdentity,
                visualTypeTextScreenshotID, 101,
                { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) } },
                noVisualTextMutation)
            check("legacy-to-managed visual type text refuses changed target \(dimension)",
                  !refused.targetIdentityMatches && !refused.policyAllowsMutation &&
                    refused.completedPairs == 0 && refused.tokenConsumptionCount == 0 && refused.dispatchCount == 0)
        }

        try removeManagedPolicy(at: root)
        let legacyToManagedMissingIdentityEntry = AppAccessPolicyStore.load(at: root)
        let missingLegacyVisualTextIdentity = try runVisualTextAfterEntry(
            legacyToManagedMissingIdentityEntry, nil, nil, visualTypeTextScreenshotID, 101,
            { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) } },
            noVisualTextMutation)
        check("legacy visual type text entry refuses managed mode when target identity is missing",
              !missingLegacyVisualTextIdentity.targetIdentityMatches &&
                !missingLegacyVisualTextIdentity.policyAllowsMutation &&
                missingLegacyVisualTextIdentity.completedPairs == 0 &&
                missingLegacyVisualTextIdentity.tokenConsumptionCount == 0 &&
                missingLegacyVisualTextIdentity.dispatchCount == 0)

        let legacyToManagedVisualTextBaselines: [(String, String?, Int)] = [
            ("token", "replacement-visual-type-text-shot", 101),
            ("window", visualTypeTextScreenshotID, 102)
        ]
        for (dimension, currentToken, currentWindowID) in legacyToManagedVisualTextBaselines {
            try removeManagedPolicy(at: root)
            let legacyEntryState = AppAccessPolicyStore.load(at: root)
            let refused = try runVisualTextAfterEntry(
                legacyEntryState, axRefIdentity, axRefIdentity, currentToken, currentWindowID,
                { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) } },
                noVisualTextMutation)
            check("legacy-to-managed visual type text refuses changed screenshot \(dimension)",
                  refused.policyAllowsMutation && !refused.screenshotTokenMatchedBeforeFirstPair &&
                    refused.completedPairs == 0 && refused.tokenConsumptionCount == 0 && refused.dispatchCount == 0)
        }

        try removeManagedPolicy(at: root)
        let legacyToManagedVisualTextPartialEntry = AppAccessPolicyStore.load(at: root)
        let revokedLegacyToManagedVisualText = try runVisualTextAfterEntry(
            legacyToManagedVisualTextPartialEntry, axRefIdentity, axRefIdentity,
            visualTypeTextScreenshotID, 101,
            { pairIndex in if pairIndex == 1 { try AppAccessPolicyStore.save(initialPolicy, at: root) } },
            { completedPair in if completedPair == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) } })
        check("legacy-to-managed visual type text completes the accepted pair and stops after grant revocation",
              revokedLegacyToManagedVisualText.policyReadCount == 2 &&
                !revokedLegacyToManagedVisualText.policyAllowsMutation &&
                revokedLegacyToManagedVisualText.refusedBeforePair == 2 &&
                revokedLegacyToManagedVisualText.completedPairs == 1 &&
                revokedLegacyToManagedVisualText.keyDownEvents == 1 &&
                revokedLegacyToManagedVisualText.keyUpEvents == 1 &&
                revokedLegacyToManagedVisualText.tokenConsumptionCount == 1 &&
                revokedLegacyToManagedVisualText.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)

        let skyKeyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: true)
        let skyTypeTextOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_type_text", background: true, consumesScreenshotBaseline: true)
        guard let skyKeyOperations, let skyTypeTextOperations else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("non-windowed sky_key maps exactly to observation plus backgroundInput",
              skyKeyOperations == [.observation, .backgroundInput])
        check("non-windowed skyLightTypeText maps exactly to observation plus backgroundInput",
              skyTypeTextOperations == [.observation, .backgroundInput])
        let skyLightForegroundIdentity = AppAccessPolicyAXProcessIdentity(
            pid: 812, processStartSeconds: 330, processStartMicroseconds: 7,
            bundleIdentifier: "com.example.sky-foreground")
        let skyLightScreenshotID = "synthetic-skylight-keyboard-capture"
        let skyLightWindowID = 77

        for (tool, operations) in [("mac_key", skyKeyOperations),
                                   ("mac_type_text", skyTypeTextOperations)] {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let entryPolicy = AppAccessPolicyStore.load(at: root)
            check("\(tool) SkyLight entry grant covers the exact synthetic target route",
                  AppAccessPolicyEnforcement.allows(
                    entryPolicy, bundleIdentifier: targetBundleID, operations: operations))
            try AppAccessPolicyStore.save(revokedPolicy, at: root)
            let revokedBeforeFirstPair = try runSkyLightKeyboardMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: operations,
                entryPolicyState: entryPolicy,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                currentWindowIdentity: axRefIdentity,
                expectedForegroundIdentity: skyLightForegroundIdentity,
                currentForegroundIdentity: skyLightForegroundIdentity,
                expectedScreenshotID: skyLightScreenshotID,
                currentScreenshotID: skyLightScreenshotID,
                expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
                windowRouteMatches: true, responderRouteMatches: true, pairCount: 3, at: root,
                afterCompletingPair: { _ in })
        check("revoked \(tool) SkyLight grant before the first pair sends zero events",
              revokedBeforeFirstPair.policyReadCount == 1 &&
                    revokedBeforeFirstPair.screenshotRouteMatches &&
                    !revokedBeforeFirstPair.policyAllowsMutation &&
                    revokedBeforeFirstPair.completedPairs == 0 &&
                    revokedBeforeFirstPair.tokenConsumptionCount == 1 &&
                    revokedBeforeFirstPair.dispatchCount == 0)
        }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedSkyLightEntryState = AppAccessPolicyStore.load(at: root)
        let revokedBetweenSkyLightPairs = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: managedSkyLightEntryState,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try AppAccessPolicyStore.save(revokedPolicy, at: root) }
            })
        check("SkyLight rechecks grant between pairs, completes key-up, and reports partial outcome unknown",
              revokedBetweenSkyLightPairs.policyReadCount == 3 &&
                revokedBetweenSkyLightPairs.refusedBeforePair == 2 &&
                revokedBetweenSkyLightPairs.completedPairs == 1 &&
                revokedBetweenSkyLightPairs.keyDownEvents == 1 &&
                revokedBetweenSkyLightPairs.keyUpEvents == 1 &&
                revokedBetweenSkyLightPairs.tokenConsumptionCount == 1 &&
                revokedBetweenSkyLightPairs.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let reusedSkyLightPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let mismatchedSkyLightTarget = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: reusedSkyLightPID,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("SkyLight PID reuse/process-start mismatch refuses before dispatch",
              !mismatchedSkyLightTarget.targetIdentityMatches &&
                mismatchedSkyLightTarget.completedPairs == 0 &&
                mismatchedSkyLightTarget.dispatchCount == 0)

        let mismatchedSkyLightWindow = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID + 1,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("SkyLight captured window ID mismatch refuses before dispatch",
              !mismatchedSkyLightWindow.windowIDMatches &&
                mismatchedSkyLightWindow.completedPairs == 0 &&
                mismatchedSkyLightWindow.dispatchCount == 0)

        let mismatchedSkyLightRoute = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: AppAccessPolicyAXProcessIdentity(
                pid: skyLightForegroundIdentity.pid, processStartSeconds: skyLightForegroundIdentity.processStartSeconds + 1,
                processStartMicroseconds: skyLightForegroundIdentity.processStartMicroseconds,
                bundleIdentifier: skyLightForegroundIdentity.bundleIdentifier),
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: false, responderRouteMatches: false, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("SkyLight foreground/responder route mismatch refuses before dispatch",
              !mismatchedSkyLightRoute.foregroundIdentityMatches &&
                !mismatchedSkyLightRoute.windowRouteMatches &&
                !mismatchedSkyLightRoute.responderRouteMatches &&
                mismatchedSkyLightRoute.completedPairs == 0 &&
                mismatchedSkyLightRoute.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let skyLightPolicyUnavailable: Bool
        if case .unavailable = AppAccessPolicyStore.load(at: root) {
            skyLightPolicyUnavailable = true
        } else {
            skyLightPolicyUnavailable = false
        }
        let unavailableSkyLightKeyboard = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("unavailable SkyLight route policy sends zero key events",
              skyLightPolicyUnavailable && !unavailableSkyLightKeyboard.policyAllowsMutation &&
                unavailableSkyLightKeyboard.completedPairs == 0 &&
                unavailableSkyLightKeyboard.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedSkyLightPairs = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 3, at: root,
            afterCompletingPair: { _ in })
        check("authorized SkyLight keyboard route rechecks and completes all pairs",
              allowedSkyLightPairs.policyReadCount == 6 &&
                allowedSkyLightPairs.screenshotRouteMatches &&
                allowedSkyLightPairs.targetIdentityMatches &&
                allowedSkyLightPairs.windowIdentityMatches &&
                allowedSkyLightPairs.windowIDMatches &&
                allowedSkyLightPairs.foregroundIdentityMatches &&
                allowedSkyLightPairs.windowRouteMatches &&
                allowedSkyLightPairs.responderRouteMatches &&
                allowedSkyLightPairs.policyAllowsMutation &&
                allowedSkyLightPairs.completedPairs == 3 &&
                allowedSkyLightPairs.keyDownEvents == 3 &&
                allowedSkyLightPairs.keyUpEvents == 3 &&
                allowedSkyLightPairs.dispatchCount == 6)

        try removeManagedPolicy(at: root)
        let legacySkyLightEntryState = AppAccessPolicyStore.load(at: root)
        let legacySkyLightPairs = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: legacySkyLightEntryState,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy SkyLight entry retains legacy pairs and focus-setup token timing",
              legacySkyLightPairs.policyReadCount == 2 &&
                legacySkyLightPairs.policyAllowsMutation &&
                legacySkyLightPairs.completedPairs == 2 &&
                legacySkyLightPairs.tokenConsumptionCount == 1 &&
                legacySkyLightPairs.keyDownEvents == 2 &&
                legacySkyLightPairs.keyUpEvents == 2)

        try removeManagedPolicy(at: root)
        let legacyToManagedSkyLightEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let legacyToManagedSkyLight = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            entryPolicyState: legacyToManagedSkyLightEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy SkyLight entry can enter managed mode with the exact current route grant",
              legacyToManagedSkyLight.policyAllowsMutation &&
                legacyToManagedSkyLight.targetIdentityMatches &&
                legacyToManagedSkyLight.windowIdentityMatches &&
                legacyToManagedSkyLight.windowIDMatches &&
                legacyToManagedSkyLight.foregroundIdentityMatches &&
                legacyToManagedSkyLight.windowRouteMatches &&
                legacyToManagedSkyLight.responderRouteMatches &&
                legacyToManagedSkyLight.completedPairs == 2 &&
                legacyToManagedSkyLight.tokenConsumptionCount == 1)

        try removeManagedPolicy(at: root)
        let legacyToRevokedSkyLightEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        let legacyToRevokedSkyLight = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: legacyToRevokedSkyLightEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy SkyLight entry entering managed mode with revoked route grant sends zero pairs",
              !legacyToRevokedSkyLight.policyAllowsMutation &&
                legacyToRevokedSkyLight.completedPairs == 0 &&
                legacyToRevokedSkyLight.tokenConsumptionCount == 1 &&
                legacyToRevokedSkyLight.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToNoObservationSkyLightEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(revokedObservationPolicy, at: root)
        let legacyToNoObservationSkyLight = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            entryPolicyState: legacyToNoObservationSkyLightEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy SkyLight entry requires the managed observation grant as well as backgroundInput",
              !legacyToNoObservationSkyLight.policyAllowsMutation &&
                legacyToNoObservationSkyLight.completedPairs == 0 &&
                legacyToNoObservationSkyLight.tokenConsumptionCount == 1 &&
                legacyToNoObservationSkyLight.dispatchCount == 0)

        try removeManagedPolicy(at: root)
        let legacyToMismatchedIdentityEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let missingSkyLightTargetIdentity = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            entryPolicyState: legacyToMismatchedIdentityEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: nil,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy-to-managed SkyLight route refuses an unavailable target identity before key-down",
              !missingSkyLightTargetIdentity.targetIdentityMatches &&
                missingSkyLightTargetIdentity.completedPairs == 0 &&
                missingSkyLightTargetIdentity.tokenConsumptionCount == 1 &&
                missingSkyLightTargetIdentity.dispatchCount == 0)

        let changedSkyLightTargetBundle = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: controlBundleID)
        let mismatchedSkyLightBundle = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            entryPolicyState: legacyToMismatchedIdentityEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: changedSkyLightTargetBundle,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy-to-managed SkyLight route refuses a different target bundle identity",
              !mismatchedSkyLightBundle.targetIdentityMatches &&
                mismatchedSkyLightBundle.completedPairs == 0 &&
                mismatchedSkyLightBundle.tokenConsumptionCount == 1 &&
                mismatchedSkyLightBundle.dispatchCount == 0)

        let mismatchedSkyLightScreenshot = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: legacyToMismatchedIdentityEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: "replaced-skylight-capture",
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("legacy-to-managed SkyLight route refuses a replaced screenshot authorization before key-down",
              !mismatchedSkyLightScreenshot.screenshotRouteMatches &&
                mismatchedSkyLightScreenshot.completedPairs == 0 &&
                mismatchedSkyLightScreenshot.tokenConsumptionCount == 1 &&
                mismatchedSkyLightScreenshot.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedSkyLightLatestDowngradeEntry = AppAccessPolicyStore.load(at: root)
        let downgradedBeforeSkyLightLatestPolicyRead = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: managedSkyLightLatestDowngradeEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            beforeLatestPolicyRead: { _ in try removeManagedPolicy(at: root) },
            afterCompletingPair: { _ in })
        check("managed SkyLight entry fails closed when latest policy downgrades after current grant validation",
              downgradedBeforeSkyLightLatestPolicyRead.policyReadCount == 2 &&
                !downgradedBeforeSkyLightLatestPolicyRead.policyAllowsMutation &&
                downgradedBeforeSkyLightLatestPolicyRead.completedPairs == 0 &&
                downgradedBeforeSkyLightLatestPolicyRead.tokenConsumptionCount == 1 &&
                downgradedBeforeSkyLightLatestPolicyRead.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedSkyLightDowngradeEntry = AppAccessPolicyStore.load(at: root)
        let downgradedBetweenSkyLightPairs = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: managedSkyLightDowngradeEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try removeManagedPolicy(at: root) }
            })
        check("managed SkyLight downgrade after one full pair refuses the next down and preserves outcome evidence",
              downgradedBetweenSkyLightPairs.policyReadCount == 3 &&
                downgradedBetweenSkyLightPairs.refusedBeforePair == 2 &&
                downgradedBetweenSkyLightPairs.completedPairs == 1 &&
                downgradedBetweenSkyLightPairs.keyDownEvents == 1 &&
                downgradedBetweenSkyLightPairs.keyUpEvents == 1 &&
                downgradedBetweenSkyLightPairs.tokenConsumptionCount == 1 &&
                downgradedBetweenSkyLightPairs.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedSkyLightDowngradeBeforeFirstPairEntry = AppAccessPolicyStore.load(at: root)
        try removeManagedPolicy(at: root)
        let downgradedBeforeFirstSkyLightPair = try runSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: skyKeyOperations,
            entryPolicyState: managedSkyLightDowngradeBeforeFirstPairEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("managed SkyLight downgrade before the first pair sends zero events after focus consumed the token",
              !downgradedBeforeFirstSkyLightPair.policyAllowsMutation &&
                downgradedBeforeFirstSkyLightPair.completedPairs == 0 &&
                downgradedBeforeFirstSkyLightPair.tokenConsumptionCount == 1 &&
                downgradedBeforeFirstSkyLightPair.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedSkyLightUnavailableEntry = AppAccessPolicyStore.load(at: root)
        try markPolicyUnavailable(at: root)
        let unavailableManagedSkyLight = try runSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: skyTypeTextOperations,
            entryPolicyState: managedSkyLightUnavailableEntry,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedForegroundIdentity: skyLightForegroundIdentity,
            currentForegroundIdentity: skyLightForegroundIdentity,
            expectedScreenshotID: skyLightScreenshotID, currentScreenshotID: skyLightScreenshotID,
            expectedWindowID: skyLightWindowID, currentWindowID: skyLightWindowID,
            windowRouteMatches: true, responderRouteMatches: true, pairCount: 2, at: root,
            afterCompletingPair: { _ in })
        check("managed SkyLight entry refuses unavailable policy before the first pair",
              !unavailableManagedSkyLight.policyAllowsMutation &&
                unavailableManagedSkyLight.completedPairs == 0 &&
                unavailableManagedSkyLight.tokenConsumptionCount == 1 &&
                unavailableManagedSkyLight.dispatchCount == 0)

        // Windowed SkyLight contracts exercise the local route policy/store component only;
        // they do not call an MCP handler, CGEvent, SkyLight SPI, or a real app.
        let windowedSkyKeyOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: true)
        let windowedSkyTypeTextOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_type_text", background: true, consumesScreenshotBaseline: true)
        guard let windowedSkyKeyOperations, let windowedSkyTypeTextOperations else {
            throw TestFailure.missingNativeInputPolicyMapping
        }
        check("windowed sky_key maps exactly to observation plus backgroundInput",
              windowedSkyKeyOperations == [.observation, .backgroundInput])
        check("windowed SkyLight type text maps exactly to observation plus backgroundInput",
              windowedSkyTypeTextOperations == [.observation, .backgroundInput])

        let windowedScreenshotID = "synthetic-windowed-skylight-capture"
        let windowedWindowID = 88
        let windowedForegroundPID = skyLightForegroundIdentity.pid
        let windowedKeyboardTools = [("mac_key", windowedSkyKeyOperations),
                                     ("mac_type_text", windowedSkyTypeTextOperations)]

        func runWindowedSkyLightCase(
            tool: String, operations: [AppAccessPolicyOperation],
            entryPolicyState: AppAccessPolicyStoreState,
            pairCount: Int = 1,
            currentScreenshotID: String? = nil,
            currentWindowID: Int? = nil,
            screenshotTokenConsumptionSucceeds: Bool = true,
            beforeLatestPolicyRead: (Int) throws -> Void = { _ in },
            afterCompletingPair: (Int) throws -> Void = { _ in }
        ) throws -> WindowedSkyLightKeyboardMutationResult {
            try runWindowedSkyLightKeyboardMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: operations,
                entryPolicyState: entryPolicyState,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                currentWindowIdentity: axRefIdentity,
                expectedScreenshotID: windowedScreenshotID,
                currentScreenshotID: currentScreenshotID ?? windowedScreenshotID,
                expectedWindowID: windowedWindowID,
                currentWindowID: currentWindowID ?? windowedWindowID,
                expectedForegroundPID: windowedForegroundPID,
                currentForegroundPID: windowedForegroundPID,
                responderRouteMatches: true, pairCount: pairCount, at: root,
                screenshotTokenConsumptionSucceeds: screenshotTokenConsumptionSucceeds,
                beforeLatestPolicyRead: beforeLatestPolicyRead,
                afterCompletingPair: afterCompletingPair)
        }

        for (tool, operations) in windowedKeyboardTools {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let managedWindowedEntryState = AppAccessPolicyStore.load(at: root)
            check("windowed \(tool) synthetic entry grant is allowed",
                  AppAccessPolicyEnforcement.allows(
                    managedWindowedEntryState, bundleIdentifier: targetBundleID,
                    operations: operations))
            try AppAccessPolicyStore.save(revokedPolicy, at: root)
            let revokedBeforeFirstWindowedPair = try runWindowedSkyLightKeyboardMutation(
                tool: tool, bundleIdentifier: targetBundleID, operations: operations,
                entryPolicyState: managedWindowedEntryState,
                expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
                currentWindowIdentity: axRefIdentity,
                expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
                expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
                expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
                responderRouteMatches: true, pairCount: 3, at: root,
                afterCompletingPair: { _ in })
            check("revoked windowed \(tool) grant before the first pair sends zero events and preserves token",
                  revokedBeforeFirstWindowedPair.policyReadCount == 1 &&
                    revokedBeforeFirstWindowedPair.screenshotTokenMatchedBeforeFirstPair &&
                    !revokedBeforeFirstWindowedPair.policyAllowsMutation &&
                    revokedBeforeFirstWindowedPair.completedPairs == 0 &&
                    revokedBeforeFirstWindowedPair.tokenConsumptionCount == 0 &&
                    revokedBeforeFirstWindowedPair.dispatchCount == 0)
        }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedWindowedTextEntryState = AppAccessPolicyStore.load(at: root)
        let revokedBetweenWindowedPairs = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: windowedSkyTypeTextOperations,
            entryPolicyState: managedWindowedTextEntryState,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 3, at: root,
            afterCompletingPair: { completedPair in
                if completedPair == 1 { try removeManagedPolicy(at: root) }
            })
        check("managed windowed SkyLight downgrade between text pairs blocks next down and finishes previous key-up",
              revokedBetweenWindowedPairs.policyReadCount == 3 &&
                revokedBetweenWindowedPairs.refusedBeforePair == 2 &&
                revokedBetweenWindowedPairs.completedPairs == 1 &&
                revokedBetweenWindowedPairs.keyDownEvents == 1 &&
                revokedBetweenWindowedPairs.keyUpEvents == 1 &&
                revokedBetweenWindowedPairs.tokenConsumptionCount == 1 &&
                revokedBetweenWindowedPairs.outcomeUnknownAfterPartialInput)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let replacedWindowedToken = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: windowedSkyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: "replacement-windowed-shot",
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("windowed screenshot token mismatch refuses before consumption and dispatch",
              !replacedWindowedToken.screenshotTokenMatchedBeforeFirstPair &&
                replacedWindowedToken.completedPairs == 0 &&
                replacedWindowedToken.tokenConsumptionCount == 0 &&
                replacedWindowedToken.dispatchCount == 0)

        let changedWindowedWindowID = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: windowedSkyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID + 1,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("windowed screenshot window ID mismatch sends zero events and preserves token",
              !changedWindowedWindowID.windowIDMatches && changedWindowedWindowID.completedPairs == 0 &&
                changedWindowedWindowID.tokenConsumptionCount == 0 && changedWindowedWindowID.dispatchCount == 0)

        let reusedWindowedPID = AppAccessPolicyAXProcessIdentity(
            pid: axRefIdentity.pid, processStartSeconds: axRefIdentity.processStartSeconds + 1,
            processStartMicroseconds: axRefIdentity.processStartMicroseconds,
            bundleIdentifier: axRefIdentity.bundleIdentifier)
        let changedWindowedTarget = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: windowedSkyTypeTextOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: reusedWindowedPID,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("windowed target PID reuse/process-start mismatch sends zero events and preserves token",
              !changedWindowedTarget.targetIdentityMatches && changedWindowedTarget.completedPairs == 0 &&
                changedWindowedTarget.tokenConsumptionCount == 0 && changedWindowedTarget.dispatchCount == 0)

        let changedWindowedCaptureIdentity = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: windowedSkyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: reusedWindowedPID,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("windowed capture process identity mismatch sends zero events and preserves token",
              !changedWindowedCaptureIdentity.screenshotWindowIdentityMatches &&
                changedWindowedCaptureIdentity.completedPairs == 0 &&
                changedWindowedCaptureIdentity.tokenConsumptionCount == 0 &&
                changedWindowedCaptureIdentity.dispatchCount == 0)

        let changedWindowedForeground = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: windowedSkyKeyOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID + 1,
            responderRouteMatches: true, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("windowed expected foreground mismatch sends zero events",
              !changedWindowedForeground.foregroundPIDMatches && changedWindowedForeground.dispatchCount == 0)

        let changedWindowedResponder = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: windowedSkyTypeTextOperations,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: false, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("windowed expected responder mismatch sends zero events",
              !changedWindowedResponder.responderRouteMatches && changedWindowedResponder.dispatchCount == 0)

        try markPolicyUnavailable(at: root)
        let unavailableWindowedKeyboard = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_key", bundleIdentifier: targetBundleID, operations: windowedSkyKeyOperations,
            entryPolicyState: .managed(initialPolicy),
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 1, at: root,
            afterCompletingPair: { _ in })
        check("unavailable windowed SkyLight policy sends zero events and preserves token",
              !unavailableWindowedKeyboard.policyAllowsMutation &&
                unavailableWindowedKeyboard.completedPairs == 0 &&
                unavailableWindowedKeyboard.tokenConsumptionCount == 0 &&
                unavailableWindowedKeyboard.dispatchCount == 0)

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedWindowedEntryState = AppAccessPolicyStore.load(at: root)
        let allowedWindowedPairs = try runWindowedSkyLightKeyboardMutation(
            tool: "mac_type_text", bundleIdentifier: targetBundleID, operations: windowedSkyTypeTextOperations,
            entryPolicyState: allowedWindowedEntryState,
            expectedTargetIdentity: axRefIdentity, currentTargetIdentity: axRefIdentity,
            currentWindowIdentity: axRefIdentity,
            expectedScreenshotID: windowedScreenshotID, currentScreenshotID: windowedScreenshotID,
            expectedWindowID: windowedWindowID, currentWindowID: windowedWindowID,
            expectedForegroundPID: windowedForegroundPID, currentForegroundPID: windowedForegroundPID,
            responderRouteMatches: true, pairCount: 3, at: root,
            afterCompletingPair: { _ in })
        check("authorized windowed SkyLight route completes multiple pairs and consumes token once",
              allowedWindowedPairs.policyReadCount == 6 &&
                allowedWindowedPairs.screenshotTokenMatchedBeforeFirstPair &&
                allowedWindowedPairs.targetIdentityMatches &&
                allowedWindowedPairs.screenshotWindowIdentityMatches &&
                allowedWindowedPairs.windowIDMatches && allowedWindowedPairs.foregroundPIDMatches &&
                allowedWindowedPairs.responderRouteMatches && allowedWindowedPairs.policyAllowsMutation &&
                allowedWindowedPairs.completedPairs == 3 && allowedWindowedPairs.tokenConsumptionCount == 1 &&
                allowedWindowedPairs.keyDownEvents == 3 && allowedWindowedPairs.keyUpEvents == 3 &&
                allowedWindowedPairs.dispatchCount == 6)

        let allowedWindowedKeyPair = try runWindowedSkyLightCase(
            tool: "mac_key", operations: windowedSkyKeyOperations,
            entryPolicyState: allowedWindowedEntryState)
        check("authorized windowed mac_key posts one complete pair then consumes its token",
              allowedWindowedKeyPair.completedPairs == 1 &&
                allowedWindowedKeyPair.tokenConsumptionCount == 1 &&
                allowedWindowedKeyPair.keyDownEvents == 1 &&
                allowedWindowedKeyPair.keyUpEvents == 1 &&
                allowedWindowedKeyPair.dispatchCount == 2)

        let failedWindowedKeyTokenConsumption = try runWindowedSkyLightCase(
            tool: "mac_key", operations: windowedSkyKeyOperations,
            entryPolicyState: allowedWindowedEntryState,
            screenshotTokenConsumptionSucceeds: false)
        check("windowed mac_key token-consume failure keeps key-up and reports posted outcome unknown",
              failedWindowedKeyTokenConsumption.tokenConsumptionFailed &&
                failedWindowedKeyTokenConsumption.outcomeUnknownAfterInput &&
                failedWindowedKeyTokenConsumption.completedPairs == 1 &&
                failedWindowedKeyTokenConsumption.tokenConsumptionCount == 0 &&
                failedWindowedKeyTokenConsumption.keyDownEvents == 1 &&
                failedWindowedKeyTokenConsumption.keyUpEvents == 1 &&
                failedWindowedKeyTokenConsumption.dispatchCount == 2)

        for (tool, operations) in windowedKeyboardTools {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let managedEntryState = AppAccessPolicyStore.load(at: root)
            try removeManagedPolicy(at: root)
            let downgradedInCurrentRead = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: managedEntryState)
            check("managed windowed \(tool) entry denies legacy in the current read before down and preserves token",
                  downgradedInCurrentRead.policyReadCount == 1 &&
                    downgradedInCurrentRead.screenshotTokenMatchedBeforeFirstPair &&
                    !downgradedInCurrentRead.policyAllowsMutation &&
                    downgradedInCurrentRead.completedPairs == 0 &&
                    downgradedInCurrentRead.tokenConsumptionCount == 0 &&
                    downgradedInCurrentRead.keyDownEvents == 0 &&
                    downgradedInCurrentRead.keyUpEvents == 0)

            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let managedLatestEntryState = AppAccessPolicyStore.load(at: root)
            let downgradedInLatestRead = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: managedLatestEntryState,
                beforeLatestPolicyRead: { _ in try removeManagedPolicy(at: root) })
            check("managed windowed \(tool) entry denies legacy in the latest read before down and preserves token",
                  downgradedInLatestRead.policyReadCount == 2 &&
                    downgradedInLatestRead.screenshotTokenMatchedBeforeFirstPair &&
                    !downgradedInLatestRead.policyAllowsMutation &&
                    downgradedInLatestRead.completedPairs == 0 &&
                    downgradedInLatestRead.tokenConsumptionCount == 0 &&
                    downgradedInLatestRead.dispatchCount == 0)
        }

        try removeManagedPolicy(at: root)
        let legacyWindowedEntryState = AppAccessPolicyStore.load(at: root)
        for (tool, operations) in windowedKeyboardTools {
            let legacyPairs = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: legacyWindowedEntryState,
                pairCount: 2)
            check("legacy windowed \(tool) entry retains legacy pairs and consumes its token once",
                  legacyPairs.policyAllowsMutation && legacyPairs.completedPairs == 2 &&
                    legacyPairs.tokenConsumptionCount == 1 && legacyPairs.keyDownEvents == 2 &&
                    legacyPairs.keyUpEvents == 2 && legacyPairs.dispatchCount == 4)
        }

        for (tool, operations) in windowedKeyboardTools {
            try removeManagedPolicy(at: root)
            let legacyLatestManagedEntry = AppAccessPolicyStore.load(at: root)
            let legacyToManagedInLatestRead = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: legacyLatestManagedEntry,
                pairCount: 2,
                beforeLatestPolicyRead: { _ in try AppAccessPolicyStore.save(initialPolicy, at: root) })
            check("legacy windowed \(tool) entry validates exact identity and route grant when latest policy becomes managed",
                  legacyToManagedInLatestRead.policyReadCount == 4 &&
                    legacyToManagedInLatestRead.policyAllowsMutation &&
                    legacyToManagedInLatestRead.targetIdentityMatches &&
                    legacyToManagedInLatestRead.screenshotWindowIdentityMatches &&
                    legacyToManagedInLatestRead.windowIDMatches &&
                    legacyToManagedInLatestRead.foregroundPIDMatches &&
                    legacyToManagedInLatestRead.responderRouteMatches &&
                    legacyToManagedInLatestRead.completedPairs == 2 &&
                    legacyToManagedInLatestRead.tokenConsumptionCount == 1 &&
                    legacyToManagedInLatestRead.dispatchCount == 4)
        }

        try removeManagedPolicy(at: root)
        let legacyToManagedWindowedEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(initialPolicy, at: root)
        for (tool, operations) in windowedKeyboardTools {
            let legacyToManagedAllowed = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: legacyToManagedWindowedEntry,
                pairCount: 2)
            check("legacy windowed \(tool) entry continues under exact managed route grant",
                  legacyToManagedAllowed.policyAllowsMutation &&
                    legacyToManagedAllowed.targetIdentityMatches &&
                    legacyToManagedAllowed.screenshotWindowIdentityMatches &&
                    legacyToManagedAllowed.windowIDMatches &&
                    legacyToManagedAllowed.foregroundPIDMatches &&
                    legacyToManagedAllowed.responderRouteMatches &&
                    legacyToManagedAllowed.completedPairs == 2 &&
                    legacyToManagedAllowed.tokenConsumptionCount == 1 &&
                    legacyToManagedAllowed.dispatchCount == 4)
        }

        try removeManagedPolicy(at: root)
        let legacyToRevokedWindowedEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(revokedPolicy, at: root)
        for (tool, operations) in windowedKeyboardTools {
            let legacyToManagedRevoked = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: legacyToRevokedWindowedEntry,
                pairCount: 2)
            check("legacy windowed \(tool) entry refuses a revoked managed route grant before down",
                  !legacyToManagedRevoked.policyAllowsMutation &&
                    legacyToManagedRevoked.completedPairs == 0 &&
                    legacyToManagedRevoked.tokenConsumptionCount == 0 &&
                    legacyToManagedRevoked.dispatchCount == 0)
        }

        try removeManagedPolicy(at: root)
        let legacyToNoObservationWindowedEntry = AppAccessPolicyStore.load(at: root)
        try AppAccessPolicyStore.save(revokedObservationPolicy, at: root)
        for (tool, operations) in windowedKeyboardTools {
            let legacyToNoObservation = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: legacyToNoObservationWindowedEntry,
                pairCount: 2)
            check("legacy windowed \(tool) entry requires managed observation as well as backgroundInput",
                  !legacyToNoObservation.policyAllowsMutation &&
                    legacyToNoObservation.completedPairs == 0 &&
                    legacyToNoObservation.tokenConsumptionCount == 0 &&
                    legacyToNoObservation.dispatchCount == 0)
        }

        try removeManagedPolicy(at: root)
        let legacyLatestGrantEntry = AppAccessPolicyStore.load(at: root)
        for (tool, operations) in windowedKeyboardTools {
            try AppAccessPolicyStore.save(initialPolicy, at: root)
            let revokedInLatestRead = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: legacyLatestGrantEntry,
                beforeLatestPolicyRead: { _ in try AppAccessPolicyStore.save(revokedPolicy, at: root) })
            check("legacy windowed \(tool) entry denies grant revoked before the latest read completes",
                  revokedInLatestRead.policyReadCount == 2 &&
                    !revokedInLatestRead.policyAllowsMutation &&
                    revokedInLatestRead.completedPairs == 0 &&
                    revokedInLatestRead.tokenConsumptionCount == 0 &&
                    revokedInLatestRead.dispatchCount == 0)
        }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let managedWindowedUnavailableEntry = AppAccessPolicyStore.load(at: root)
        try markPolicyUnavailable(at: root)
        for (tool, operations) in windowedKeyboardTools {
            let unavailableWindowedRoute = try runWindowedSkyLightCase(
                tool: tool, operations: operations, entryPolicyState: managedWindowedUnavailableEntry)
            check("managed windowed \(tool) entry refuses unavailable policy before down",
                  !unavailableWindowedRoute.policyAllowsMutation &&
                    unavailableWindowedRoute.completedPairs == 0 &&
                    unavailableWindowedRoute.tokenConsumptionCount == 0 &&
                    unavailableWindowedRoute.dispatchCount == 0)
        }

        try AppAccessPolicyStore.save(initialPolicy, at: root)
        let allowedControlResult = try runQueuedMutation(
            bundleIdentifier: controlBundleID, operations: mutationOperations, at: root,
            whileRequestQueued: {})
        check("allowed-grant control also queues and acquires the shared lock",
              allowedControlResult.queuedBehindCurrentOwner && allowedControlResult.acquiredAfterRelease &&
                allowedControlResult.policyReadWhileHoldingLock)
        check("unchanged allowed grant dispatches exactly once",
              allowedControlResult.policyAllowsMutation && allowedControlResult.dispatchCount == 1)

        let stopCancelledResult = try runQueuedMutationCancelledByStop(
            bundleIdentifier: targetBundleID, operations: mutationOperations, at: root)
        check("Stop follows confirmed shared-lock contention while the request remains incomplete",
              stopCancelledResult.queuedBehindCurrentOwner && !stopCancelledResult.completedBeforeStop)
        check("Stop cancellation is observed before the contended request acquires the input lock",
              stopCancelledResult.cancellationObserved && !stopCancelledResult.acquiredAfterStop &&
                stopCancelledResult.ownerStillHeldAfterStop && !stopCancelledResult.waiterHeldAfterStop)
        check("Stop-cancelled queued input performs no policy read or policy check",
              stopCancelledResult.policyReadCount == 0 && stopCancelledResult.policyCheckCount == 0)
        check("Stop-cancelled queued input dispatches no simulated event",
              stopCancelledResult.dispatchCount == 0 && !stopCancelledResult.unexpectedError)

        guard failures == 0 else {
            fputs("\(failures) queued app access policy checks failed\n", stderr)
            exit(1)
        }
        print("AppAccessPolicyQueuedRevocationTests: all checks passed")
    }

    private static var allowedGrants: AppAccessPolicyGrants {
        AppAccessPolicyGrants(observation: true, backgroundInput: true, foregroundInput: false)
    }

    private static func clearStoredAppAccessPolicy(at root: URL) throws {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else { return }
        for name in ["app-access-policy.json", "app-access-policy-managed"] {
            let file = directory.appendingPathComponent(name, isDirectory: false)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func allowsMutation(_ state: AppAccessPolicyStoreState,
                                       bundleIdentifier: String,
                                       operations: [AppAccessPolicyOperation]) -> Bool {
        AppAccessPolicyEnforcement.allows(
            state, bundleIdentifier: bundleIdentifier,
            operations: operations)
    }

    private static func runQueuedMutation(bundleIdentifier: String,
                                          operations: [AppAccessPolicyOperation],
                                          at root: URL,
                                          whileRequestQueued: () throws -> Void) throws -> QueuedRequestResult {
        let lockName = "app-access-queued-\(UUID().uuidString)"
        let currentOwnerLock = SharedLock(lockName)
        let queuedRequestLock = SharedLock(lockName)
        let cancellation = Cancellation()
        defer {
            currentOwnerLock.unlock()
            queuedRequestLock.unlock()
        }

        guard try currentOwnerLock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }
        let queuedBehindCurrentOwner = try !queuedRequestLock.tryLock()
        guard queuedBehindCurrentOwner else {
            queuedRequestLock.unlock()
            throw TestFailure.requestWasNotQueued
        }

        // The caller may atomically revoke a grant while this request is waiting for the lock.
        try whileRequestQueued()
        currentOwnerLock.unlock()

        let acquiredAfterRelease = try queuedRequestLock.lock(timeout: 1, cancellation: cancellation)
        guard acquiredAfterRelease else { throw TestFailure.queuedRequestDidNotAcquireLock }

        let policyReadWhileHoldingLock = queuedRequestLock.isHeld
        let state = AppAccessPolicyStore.load(at: root)
        let policyAllowsMutation = allowsMutation(state, bundleIdentifier: bundleIdentifier,
                                                   operations: operations)
        var dispatchCount = 0
        if policyReadWhileHoldingLock && policyAllowsMutation { dispatchCount += 1 }
        queuedRequestLock.unlock()

        return QueuedRequestResult(queuedBehindCurrentOwner: queuedBehindCurrentOwner,
                                   acquiredAfterRelease: acquiredAfterRelease,
                                   policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                   policyAllowsMutation: policyAllowsMutation,
                                   dispatchCount: dispatchCount)
    }

    private static func runQueuedMutationCancelledByStop(
        bundleIdentifier: String,
        operations: [AppAccessPolicyOperation],
        at root: URL
    ) throws -> (
        queuedBehindCurrentOwner: Bool,
        completedBeforeStop: Bool,
        cancellationObserved: Bool,
        acquiredAfterStop: Bool,
        ownerStillHeldAfterStop: Bool,
        waiterHeldAfterStop: Bool,
        policyReadCount: Int,
        policyCheckCount: Int,
        dispatchCount: Int,
        unexpectedError: Bool
    ) {
        let lockName = "app-access-stop-cancel-\(UUID().uuidString)"
        let currentOwnerLock = SharedLock(lockName)
        let queuedRequestLock = SharedLock(lockName)
        let cancellation = Cancellation()
        defer {
            currentOwnerLock.unlock()
            queuedRequestLock.unlock()
        }

        guard try currentOwnerLock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }
        let queuedBehindCurrentOwner = try !queuedRequestLock.tryLock()
        guard queuedBehindCurrentOwner else {
            queuedRequestLock.unlock()
            throw TestFailure.requestWasNotQueued
        }

        let workerStarted = DispatchSemaphore(value: 0)
        let workerObservedLockHeld = DispatchSemaphore(value: 0)
        let workerCompleted = DispatchSemaphore(value: 0)
        let outcome = QueuedStopMutationOutcome()
        DispatchQueue.global(qos: .userInitiated).async {
            workerStarted.signal()
            do {
                if try queuedRequestLock.tryLock() {
                    queuedRequestLock.unlock()
                    outcome.unexpectedError = true
                } else {
                    workerObservedLockHeld.signal()
                    outcome.acquiredAfterStop = try queuedRequestLock.lock(
                        timeout: 1, cancellation: cancellation)
                    if outcome.acquiredAfterStop {
                        if queuedRequestLock.isHeld {
                            outcome.policyReadCount += 1
                            let state = AppAccessPolicyStore.load(at: root)
                            outcome.policyCheckCount += 1
                            if allowsMutation(state, bundleIdentifier: bundleIdentifier, operations: operations) {
                                outcome.dispatchCount += 1
                            }
                        }
                        queuedRequestLock.unlock()
                    }
                }
            } catch is CancelledError {
                outcome.cancellationObserved = true
            } catch {
                outcome.unexpectedError = true
            }
            workerCompleted.signal()
        }

        guard workerStarted.wait(timeout: .now() + .seconds(1)) == .success else {
            cancellation.cancel()
            _ = workerCompleted.wait(timeout: .now() + .seconds(2))
            throw TestFailure.queuedRequestDidNotStart
        }
        guard workerObservedLockHeld.wait(timeout: .now() + .seconds(1)) == .success else {
            cancellation.cancel()
            _ = workerCompleted.wait(timeout: .now() + .seconds(2))
            throw TestFailure.queuedRequestDidNotObserveLockContention
        }
        let completedBeforeStop = workerCompleted.wait(timeout: .now() + .milliseconds(200)) == .success
        cancellation.cancel()
        guard workerCompleted.wait(timeout: .now() + .seconds(2)) == .success else {
            throw TestFailure.queuedRequestDidNotStopAfterCancellation
        }

        return (queuedBehindCurrentOwner, completedBeforeStop, outcome.cancellationObserved,
                outcome.acquiredAfterStop, currentOwnerLock.isHeld, queuedRequestLock.isHeld,
                outcome.policyReadCount, outcome.policyCheckCount, outcome.dispatchCount,
                outcome.unexpectedError)
    }

    private static func runWebAccessibilityMutation(
        bundleIdentifier: String,
        route: AppAccessPolicyAXObservationRoute,
        treeRoute: AppAccessPolicyAXObservationRoute,
        expectedIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        at root: URL,
        targetCapturedAtEntry: Bool = true,
        afterEntryCheck: () throws -> Void,
        afterDispatchingSetter: (Int) throws -> Void
    ) throws -> WebAccessibilityMutationResult {
        let lock = SharedLock("app-access-web-accessibility-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let routeMatches = route.requiredOperations == [.observation, .backgroundInput] &&
            treeRoute.requiredOperations == [.observation]
        let entryState = AppAccessPolicyStore.load(at: root)
        let entryTarget: AppAccessPolicyAXTargetResolution = targetCapturedAtEntry
            ? .identified(expectedIdentity) : .unavailable
        let entryRouteAllowed = routeMatches &&
            (!targetCapturedAtEntry || expectedIdentity.bundleIdentifier == bundleIdentifier) &&
            AppAccessPolicyEnforcement.allowsAXObservationRequest(
                state: entryState, route: route, target: entryTarget)
        try afterEntryCheck()

        var policyReadWhileHoldingLock = lock.isHeld
        var targetIdentityMatches = !targetCapturedAtEntry ||
            (AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedIdentity, currentTargetIdentity) &&
                currentTargetIdentity.bundleIdentifier == bundleIdentifier)
        var settersDispatched = 0
        var flagStatuses = ["not_attempted", "not_attempted"]
        var refusedBeforeSetter: Int?

        for setterIndex in 0..<flagStatuses.count {
            policyReadWhileHoldingLock = policyReadWhileHoldingLock && lock.isHeld
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            targetIdentityMatches = !targetCapturedAtEntry ||
                (AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                    expectedIdentity, currentTargetIdentity) &&
                    currentTargetIdentity.bundleIdentifier == bundleIdentifier)
            let currentTarget: AppAccessPolicyAXTargetResolution = targetCapturedAtEntry
                ? .identified(currentTargetIdentity) : .unavailable
            let policyAllowsSetter = AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: entryState, currentState: currentPolicy, route: route,
                target: currentTarget)
            guard policyReadWhileHoldingLock, routeMatches, targetIdentityMatches,
                  policyAllowsSetter else {
                flagStatuses[setterIndex] = "permission_denied"
                refusedBeforeSetter = setterIndex + 1
                break
            }

            // This stands for one accepted AX flag setter; no AX API is called by the test.
            settersDispatched += 1
            flagStatuses[setterIndex] = "accepted"
            try afterDispatchingSetter(setterIndex + 1)
        }

        policyReadWhileHoldingLock = policyReadWhileHoldingLock && lock.isHeld
        let treePolicy = AppAccessPolicyStore.load(at: root)
        let treeTarget: AppAccessPolicyAXTargetResolution = targetCapturedAtEntry
            ? .identified(currentTargetIdentity) : .unavailable
        let treeAllowed = policyReadWhileHoldingLock && routeMatches && targetIdentityMatches &&
            AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: entryState, currentState: treePolicy,
                route: treeRoute, target: treeTarget)
        let treeReadCount = treeAllowed ? 1 : 0
        let failureDetailsPreservePartialAcknowledgement = treeReadCount == 0 &&
            flagStatuses.contains("accepted")

        return WebAccessibilityMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            entryRouteAllowed: entryRouteAllowed,
            targetIdentityMatches: targetIdentityMatches,
            routeMatches: routeMatches,
            settersDispatched: settersDispatched,
            flagStatuses: flagStatuses,
            refusedBeforeSetter: refusedBeforeSetter,
            treeReadCount: treeReadCount,
            failureDetailsPreservePartialAcknowledgement: failureDetailsPreservePartialAcknowledgement)
    }

    private static func runGroupedMutation(bundleIdentifier: String,
                                           operations: [AppAccessPolicyOperation],
                                           groupCount: Int,
                                           at root: URL,
                                           afterDispatchingGroup: (Int) throws -> Void) throws -> EventGroupRevocationResult {
        guard groupCount > 0 else { throw TestFailure.noEventGroups }
        let lock = SharedLock("app-access-event-groups-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        var completedGroups = 0
        var dispatchCount = 0
        for groupIndex in 1...groupCount {
            let policyReadWhileHoldingLock = lock.isHeld
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            guard policyReadWhileHoldingLock,
                  allowsMutation(currentPolicy, bundleIdentifier: bundleIdentifier,
                                 operations: operations) else {
                return EventGroupRevocationResult(completedGroups: completedGroups,
                                                 refusedBeforeGroup: groupIndex,
                                                 dispatchCount: dispatchCount)
            }
            // This synthetic dispatch stands for one indivisible, already-validated event group.
            dispatchCount += 1
            completedGroups += 1
            try afterDispatchingGroup(groupIndex)
        }
        return EventGroupRevocationResult(completedGroups: completedGroups,
                                         refusedBeforeGroup: nil,
                                         dispatchCount: dispatchCount)
    }

    private static func runComputerUseInputMutation(
        route: ComputerUseInputRoute,
        entryPolicyState: AppAccessPolicyStoreState,
        operations: [AppAccessPolicyOperation],
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        screenTargetValidated: Bool = true,
        pairCount: Int,
        at root: URL,
        beforeInitialGate: () throws -> Void = {},
        afterInitialGate: () throws -> Void = {},
        beforeGroup: (Int) throws -> Void = { _ in },
        afterGroup: (Int) throws -> Void = { _ in }
    ) throws -> ComputerUseInputMutationResult {
        guard pairCount > 0 else { throw TestFailure.noEventGroups }
        let lock = SharedLock("app-access-computer-use-input-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        var policyReadCount = 0
        var screenTargetIdentityMatches = false
        var policyAllowsMutation = false
        var completedGroups = 0
        var tokenInvalidationCount = 0
        var keyDownEvents = 0
        var keyUpEvents = 0
        var initialGateAllowed = false

        func authorize() -> Bool {
            let policyReadWhileHoldingLock = lock.isHeld
            let currentState = AppAccessPolicyStore.load(at: root)
            policyReadCount += 1
            if let expectedTargetIdentity, let currentTargetIdentity {
                screenTargetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                    expectedTargetIdentity, currentTargetIdentity)
            } else {
                screenTargetIdentityMatches = false
            }
            policyAllowsMutation = policyReadWhileHoldingLock &&
                AppAccessPolicyEnforcement.allowsComputerUseInputAfterEntry(
                    entryState: entryPolicyState,
                    currentState: currentState,
                    action: route.action,
                    background: route.background,
                    requiredOperations: operations,
                    expectedTargetIdentity: expectedTargetIdentity,
                    currentTargetIdentity: currentTargetIdentity,
                    screenTargetValidated: screenTargetValidated)
            return policyAllowsMutation
        }

        func result(refusedBeforeGroup: Int?) -> ComputerUseInputMutationResult {
            ComputerUseInputMutationResult(
                policyReadCount: policyReadCount,
                initialGateAllowed: initialGateAllowed,
                screenTargetIdentityMatches: screenTargetIdentityMatches,
                policyAllowsMutation: policyAllowsMutation,
                completedGroups: completedGroups,
                refusedBeforeGroup: refusedBeforeGroup,
                tokenInvalidationCount: tokenInvalidationCount,
                keyDownEvents: keyDownEvents,
                keyUpEvents: keyUpEvents)
        }

        try beforeInitialGate()
        initialGateAllowed = authorize()
        guard initialGateAllowed else { return result(refusedBeforeGroup: 0) }
        try afterInitialGate()

        if case .skyLightClick = route {
            // Mirrors the pre-focus safety check, followed by one-use token invalidation before
            // temporary focus setup. Pair checks below occur after that existing boundary.
            guard authorize() else { return result(refusedBeforeGroup: 0) }
            tokenInvalidationCount = 1
        }

        for groupIndex in 1...pairCount {
            try beforeGroup(groupIndex)
            guard authorize() else {
                // The general route clears sessions in its validation catch. The SkyLight route
                // already consumed this screenshot before focus setup.
                switch route {
                case .backgroundEventGroups, .foregroundEventGroups:
                    tokenInvalidationCount = 1
                case .skyLightClick:
                    break
                }
                return result(refusedBeforeGroup: groupIndex)
            }
            if tokenInvalidationCount == 0 { tokenInvalidationCount = 1 }
            // Each synthetic group is one indivisible down/up pair. No gate runs between them.
            keyDownEvents += 1
            keyUpEvents += 1
            completedGroups += 1
            try afterGroup(completedGroups)
        }
        return result(refusedBeforeGroup: nil)
    }

    private static func runAXActionMutation(entryState: AppAccessPolicyStoreState,
                                            background: Bool,
                                            action: String,
                                            refIdentity: AppAccessPolicyAXProcessIdentity?,
                                            ownerIdentity: AppAccessPolicyAXProcessIdentity?,
                                            at root: URL,
                                            beforePolicyRead: () throws -> Void = {}) throws -> AXActionMutationResult {
        let lock = SharedLock("app-access-ax-action-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        try beforePolicyRead()
        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let refOwnerMatches: Bool
        if let refIdentity, let ownerIdentity {
            refOwnerMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(refIdentity, ownerIdentity)
        } else {
            refOwnerMatches = false
        }
        let policyAllowsMutation = AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
            entryState: entryState, currentState: currentPolicy, tool: "mac_ax_action",
            background: background, action: action,
            targetIdentity: refIdentity, refOwnerIdentity: ownerIdentity)
        let allowed = policyReadWhileHoldingLock && refOwnerMatches && policyAllowsMutation
        return AXActionMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                      refOwnerMatches: refOwnerMatches,
                                      policyAllowsMutation: policyAllowsMutation,
                                      dispatchCount: allowed ? 1 : 0)
    }

    private static func runWindowActionMutation(entryState: AppAccessPolicyStoreState,
                                                action: String,
                                                background: Bool,
                                                targetIdentity: AppAccessPolicyAXProcessIdentity?,
                                                refOwnerIdentity: AppAccessPolicyAXProcessIdentity?,
                                                at root: URL,
                                                mutationAlreadyDispatched: Bool = false,
                                                beforePolicyRead: () throws -> Void = {}) throws
        -> WindowActionMutationResult {
        let lock = SharedLock("app-access-window-action-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        try beforePolicyRead()
        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let refOwnerMatches: Bool
        if let targetIdentity, let refOwnerIdentity {
            refOwnerMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                targetIdentity, refOwnerIdentity)
        } else {
            refOwnerMatches = false
        }
        let route = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_window", action: action, hasRef: true, background: background)
        let policyAllowsMutation: Bool
        if let route {
            policyAllowsMutation = AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: entryState, currentState: currentPolicy, route: route,
                target: targetIdentity.map(AppAccessPolicyAXTargetResolution.identified) ?? .unavailable,
                refOwner: refOwnerIdentity)
        } else {
            policyAllowsMutation = false
        }
        let allowed = policyReadWhileHoldingLock && refOwnerMatches && policyAllowsMutation
        return WindowActionMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                          refOwnerMatches: refOwnerMatches,
                                          policyAllowsMutation: policyAllowsMutation,
                                          dispatchCount: allowed ? 1 : 0,
                                          delivered: mutationAlreadyDispatched || allowed)
    }

    private static func runAXSelectionMutation(entryState: AppAccessPolicyStoreState,
                                               background: Bool,
                                               refIdentity: AppAccessPolicyAXProcessIdentity?,
                                               ownerIdentity: AppAccessPolicyAXProcessIdentity?,
                                               at root: URL,
                                               beforePolicyRead: () throws -> Void = {}) throws -> AXSelectionMutationResult {
        let lock = SharedLock("app-access-ax-selection-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        try beforePolicyRead()
        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let refOwnerMatches: Bool
        if let refIdentity, let ownerIdentity {
            refOwnerMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(refIdentity, ownerIdentity)
        } else {
            refOwnerMatches = false
        }
        let policyAllowsMutation = AppAccessPolicyEnforcement.allowsAXNativeInputAfterEntry(
            entryState: entryState, currentState: currentPolicy, tool: "mac_ax_select_text",
            background: background, targetIdentity: refIdentity, refOwnerIdentity: ownerIdentity)
        let allowed = policyReadWhileHoldingLock && refOwnerMatches && policyAllowsMutation
        return AXSelectionMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                         refOwnerMatches: refOwnerMatches,
                                         policyAllowsMutation: policyAllowsMutation,
                                         dispatchCount: allowed ? 1 : 0)
    }

    private static func runMenuMutationGroups(bundleIdentifier: String,
                                              route: AppAccessPolicyAXObservationRoute,
                                              expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                              currentIdentity: AppAccessPolicyAXProcessIdentity,
                                              pressCount: Int,
                                              at root: URL,
                                              beforePolicyCheck: (Int) throws -> Void = { _ in },
                                              afterDispatchingPress: (Int) throws -> Void) throws -> MenuMutationResult {
        let lock = SharedLock("app-access-menu-mutation-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard pressCount > 0,
              try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let entryState = AppAccessPolicyStore.load(at: root)
        var dispatchCount = 0
        var policyReadWhileHoldingLock = true
        var processIdentityMatches = true
        var policyAllowsMutation = true
        for pressIndex in 1...pressCount {
            try beforePolicyCheck(pressIndex)
            policyReadWhileHoldingLock = policyReadWhileHoldingLock && lock.isHeld
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            processIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedIdentity, currentIdentity) && currentIdentity.bundleIdentifier == bundleIdentifier
            policyAllowsMutation = AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: entryState, currentState: currentPolicy,
                route: route, target: .identified(currentIdentity))
            guard policyReadWhileHoldingLock, processIdentityMatches, policyAllowsMutation else {
                return MenuMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                          processIdentityMatches: processIdentityMatches,
                                          policyAllowsMutation: policyAllowsMutation,
                                          dispatchCount: dispatchCount,
                                          refusedBeforePress: pressIndex)
            }
            dispatchCount += 1
            try afterDispatchingPress(pressIndex)
        }
        return MenuMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                  processIdentityMatches: processIdentityMatches,
                                  policyAllowsMutation: policyAllowsMutation,
                                  dispatchCount: dispatchCount,
                                  refusedBeforePress: nil)
    }

    private static func runBackgroundKeyMutation(bundleIdentifier: String,
                                                 operations: [AppAccessPolicyOperation],
                                                 expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                                 currentIdentity: AppAccessPolicyAXProcessIdentity,
                                                 at root: URL) throws -> BackgroundKeyMutationResult {
        let lock = SharedLock("app-access-background-key-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let processIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && processIdentityMatches && policyAllowsMutation
        return BackgroundKeyMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                           processIdentityMatches: processIdentityMatches,
                                           policyAllowsMutation: policyAllowsMutation,
                                           dispatchCount: allowed ? 2 : 0)
    }

    private static func runBackgroundKeyAfterEntryMutation(
        branch: BackgroundKeyDispatchBranch,
        bundleIdentifier: String,
        operations: [AppAccessPolicyOperation],
        entryState: AppAccessPolicyStoreState,
        expectedIdentity: AppAccessPolicyAXProcessIdentity?,
        currentIdentity: AppAccessPolicyAXProcessIdentity?,
        at root: URL,
        beforePolicyRead: () throws -> Void = {}) throws -> BackgroundKeyAfterEntryMutationResult {
        let lock = SharedLock("app-access-background-key-after-entry-\(branch.rawValue)-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        try beforePolicyRead()
        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let mappedOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: false)
        let routeMatches = mappedOperations == [.backgroundInput] && operations == [.backgroundInput]
        let processIdentityMatches: Bool
        if let expectedIdentity, let currentIdentity {
            processIdentityMatches = expectedIdentity.bundleIdentifier == bundleIdentifier &&
                currentIdentity.bundleIdentifier == bundleIdentifier &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedIdentity, currentIdentity)
        } else {
            processIdentityMatches = false
        }
        let policyAllowsMutation = AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
            entryState: entryState, currentState: currentPolicy,
            tool: "mac_key", background: true,
            targetIdentity: expectedIdentity, currentTargetIdentity: currentIdentity)
        let authorized = policyReadWhileHoldingLock && routeMatches && policyAllowsMutation
        return BackgroundKeyAfterEntryMutationResult(
            branch: branch,
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            routeMatches: routeMatches,
            processIdentityMatches: processIdentityMatches,
            policyAllowsMutation: policyAllowsMutation,
            keyDownEvents: authorized ? 1 : 0,
            keyUpEvents: authorized ? 1 : 0)
    }

    private static func runBackgroundAXTypeTextMutation(
        bundleIdentifier: String,
        operations: [AppAccessPolicyOperation],
        entryState: AppAccessPolicyStoreState,
        expectedIdentity: AppAccessPolicyAXProcessIdentity?,
        currentIdentity: AppAccessPolicyAXProcessIdentity?,
        pairCount: Int,
        at root: URL,
        beforePolicyRead: (Int) throws -> Void = { _ in },
        afterCompletingPair: (Int) throws -> Void) throws -> BackgroundAXTypeTextMutationResult {
        guard pairCount > 0 else { throw TestFailure.noEventGroups }
        let lock = SharedLock("app-access-background-ax-type-text-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        var policyReadCount = 0
        var policyReadWhileHoldingLock = true
        var routeMatches = true
        var processIdentityMatches = false
        var policyAllowsMutation = false
        var completedPairs = 0
        var keyDownEvents = 0
        var keyUpEvents = 0

        func result(refusedBeforePair: Int?) -> BackgroundAXTypeTextMutationResult {
            BackgroundAXTypeTextMutationResult(
                policyReadCount: policyReadCount,
                policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                routeMatches: routeMatches,
                processIdentityMatches: processIdentityMatches,
                policyAllowsMutation: policyAllowsMutation,
                completedPairs: completedPairs,
                refusedBeforePair: refusedBeforePair,
                keyDownEvents: keyDownEvents,
                keyUpEvents: keyUpEvents)
        }

        for pairIndex in 1...pairCount {
            try beforePolicyRead(pairIndex)
            policyReadWhileHoldingLock = policyReadWhileHoldingLock && lock.isHeld
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            policyReadCount += 1
            let mappedOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_type_text", background: true, consumesScreenshotBaseline: false)
            routeMatches = mappedOperations == [.backgroundInput] && operations == [.backgroundInput]
            if let expectedIdentity, let currentIdentity {
                processIdentityMatches = expectedIdentity.bundleIdentifier == bundleIdentifier &&
                    currentIdentity.bundleIdentifier == bundleIdentifier &&
                    AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedIdentity, currentIdentity)
            } else {
                processIdentityMatches = false
            }

            let currentStateRequiresIdentity: Bool
            switch currentPolicy {
            case .legacy:
                currentStateRequiresIdentity = false
            case .managed:
                currentStateRequiresIdentity = true
            case .unavailable:
                currentStateRequiresIdentity = true
            }
            policyAllowsMutation = AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryState, currentState: currentPolicy,
                tool: "mac_type_text", background: true,
                targetIdentity: expectedIdentity, currentTargetIdentity: currentIdentity)
            let authorized = policyReadWhileHoldingLock && routeMatches &&
                (!currentStateRequiresIdentity || processIdentityMatches) && policyAllowsMutation
            guard authorized else { return result(refusedBeforePair: pairIndex) }

            // The fixture records a complete Unicode down/up pair as one indivisible dispatch.
            keyDownEvents += 1
            keyUpEvents += 1
            completedPairs += 1
            try afterCompletingPair(completedPairs)
        }
        return result(refusedBeforePair: nil)
    }

    private static func runForegroundKeyMutation(bundleIdentifier: String,
                                                 operations: [AppAccessPolicyOperation],
                                                 expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                                 currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
                                                 currentForegroundIdentity: AppAccessPolicyAXProcessIdentity,
                                                 at root: URL) throws -> ForegroundKeyMutationResult {
        let lock = SharedLock("app-access-foreground-key-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let foregroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentForegroundIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && targetIdentityMatches &&
            foregroundIdentityMatches && policyAllowsMutation
        return ForegroundKeyMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                           targetIdentityMatches: targetIdentityMatches,
                                           foregroundIdentityMatches: foregroundIdentityMatches,
                                           policyAllowsMutation: policyAllowsMutation,
                                           dispatchCount: allowed ? 2 : 0)
    }

    private static func runForegroundScrollMutation(bundleIdentifier: String,
                                                    operations: [AppAccessPolicyOperation],
                                                    expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                                    currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
                                                    currentForegroundIdentity: AppAccessPolicyAXProcessIdentity,
                                                    at root: URL,
                                                    afterIdentityCheck: () throws -> Void = {}) throws -> ForegroundScrollMutationResult {
        let lock = SharedLock("app-access-foreground-scroll-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let entryPolicy = AppAccessPolicyStore.load(at: root)
        let entryPolicyAllowsMutation = AppAccessPolicyEnforcement.allows(
            entryPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity) && currentTargetIdentity.bundleIdentifier == bundleIdentifier
        let foregroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentForegroundIdentity)
        try afterIdentityCheck()
        let latestPolicy = AppAccessPolicyStore.load(at: root)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && targetIdentityMatches &&
            foregroundIdentityMatches && entryPolicyAllowsMutation && policyAllowsMutation
        return ForegroundScrollMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            entryPolicyAllowsMutation: entryPolicyAllowsMutation,
            targetIdentityMatches: targetIdentityMatches,
            foregroundIdentityMatches: foregroundIdentityMatches,
            policyAllowsMutation: policyAllowsMutation,
            scrollEventCount: allowed ? 1 : 0)
    }

    private static func runForegroundMouseMutation(action: String,
                                                   bundleIdentifier: String,
                                                   operations: [AppAccessPolicyOperation],
                                                   expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                                   currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
                                                   currentForegroundIdentity: AppAccessPolicyAXProcessIdentity,
                                                   at root: URL,
                                                   afterIdentityCheck: () throws -> Void = {}) throws -> ForegroundMouseMutationResult {
        let lock = SharedLock("app-access-foreground-mouse-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let entryPolicy = AppAccessPolicyStore.load(at: root)
        let entryPolicyAllowsMutation = AppAccessPolicyEnforcement.allows(
            entryPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity) && currentTargetIdentity.bundleIdentifier == bundleIdentifier
        let foregroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentForegroundIdentity)
        try afterIdentityCheck()
        let latestPolicy = AppAccessPolicyStore.load(at: root)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            latestPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let eventGroupCount: Int?
        switch action {
        case "move": eventGroupCount = 1
        case "click", "right_click": eventGroupCount = 2
        case "double_click": eventGroupCount = 4
        case "drag": eventGroupCount = 14
        default: eventGroupCount = nil
        }
        let allowed = policyReadWhileHoldingLock && entryPolicyAllowsMutation &&
            targetIdentityMatches && foregroundIdentityMatches && policyAllowsMutation
        return ForegroundMouseMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            entryPolicyAllowsMutation: entryPolicyAllowsMutation,
            targetIdentityMatches: targetIdentityMatches,
            foregroundIdentityMatches: foregroundIdentityMatches,
            policyAllowsMutation: policyAllowsMutation,
            eventCount: allowed ? (eventGroupCount ?? 0) : 0)
    }

    private static func runForegroundTypeTextMutation(
        bundleIdentifier: String,
        operations: [AppAccessPolicyOperation],
        expectedIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        currentForegroundIdentity: AppAccessPolicyAXProcessIdentity,
        at root: URL,
        afterClipboardStaging: () throws -> Bool = { false }
    ) throws -> ForegroundTypeTextMutationResult {
        let lock = SharedLock("app-access-foreground-type-text-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let entryPolicy = AppAccessPolicyStore.load(at: root)
        let entryPolicyAllowsMutation = AppAccessPolicyEnforcement.allows(
            entryPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity) && currentTargetIdentity.bundleIdentifier == bundleIdentifier
        let foregroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentForegroundIdentity)
        let preStagePolicy = AppAccessPolicyStore.load(at: root)
        let preStagePolicyAllowsMutation = AppAccessPolicyEnforcement.allows(
            preStagePolicy, bundleIdentifier: bundleIdentifier, operations: operations)

        let clipboardStaged = policyReadWhileHoldingLock && entryPolicyAllowsMutation &&
            preStagePolicyAllowsMutation && targetIdentityMatches && foregroundIdentityMatches
        var dispatchPolicyAllowsMutation = false
        var dispatchPolicyUnavailable = false
        var pasteEventCount = 0
        var priorClipboardRestored = false
        var newerClipboardPreserved = false

        if clipboardStaged {
            let temporaryChangeCount = 8
            let externalClipboardChange = try afterClipboardStaging()
            let currentChangeCount = temporaryChangeCount + (externalClipboardChange ? 1 : 0)
            let dispatchPolicy = AppAccessPolicyStore.load(at: root)
            if case .unavailable = dispatchPolicy { dispatchPolicyUnavailable = true }
            dispatchPolicyAllowsMutation = AppAccessPolicyEnforcement.allows(
                dispatchPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
            let authorized = targetIdentityMatches && foregroundIdentityMatches &&
                dispatchPolicyAllowsMutation
            pasteEventCount = authorized ? 2 : 0

            // Mirrors typeText's change-count guard: restore the saved clipboard only while the
            // temporary clipboard is still current; preserve any newer external clipboard write.
            if currentChangeCount == temporaryChangeCount {
                priorClipboardRestored = true
            } else {
                newerClipboardPreserved = true
            }
        }

        return ForegroundTypeTextMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            entryPolicyAllowsMutation: entryPolicyAllowsMutation,
            preStagePolicyAllowsMutation: preStagePolicyAllowsMutation,
            targetIdentityMatches: targetIdentityMatches,
            foregroundIdentityMatches: foregroundIdentityMatches,
            dispatchPolicyAllowsMutation: dispatchPolicyAllowsMutation,
            dispatchPolicyUnavailable: dispatchPolicyUnavailable,
            clipboardStaged: clipboardStaged,
            pasteEventCount: pasteEventCount,
            priorClipboardRestored: priorClipboardRestored,
            newerClipboardPreserved: newerClipboardPreserved)
    }

    private static func runPastePayloadMutation(
        tool: String,
        bundleIdentifier: String,
        operations: [AppAccessPolicyOperation],
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity,
        currentForegroundIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String,
        currentScreenshotID: String,
        expectedWindowID: Int,
        currentWindowID: Int,
        at root: URL,
        beforeStaging: () throws -> Void = {},
        afterStaging: () throws -> Void = {},
        postStageTargetIdentity: AppAccessPolicyAXProcessIdentity? = nil,
        postStageScreenshotWindowIdentity: AppAccessPolicyAXProcessIdentity? = nil,
        postStageForegroundIdentity: AppAccessPolicyAXProcessIdentity? = nil,
        postStageScreenshotID: String? = nil,
        postStageWindowID: Int? = nil,
        clipboardChangeAfterStaging: Bool = false
    ) throws -> PastePayloadMutationResult {
        let lock = SharedLock("app-access-paste-payload-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let route = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: tool, background: true, consumesScreenshotBaseline: true)
        let routeMatches = route == [.observation, .backgroundInput] && route == operations
        let entryPolicy = AppAccessPolicyStore.load(at: root)
        let entryPolicyAllowsMutation = routeMatches && AppAccessPolicyEnforcement.allows(
            entryPolicy, bundleIdentifier: bundleIdentifier, operations: operations)

        func policyAllowsMutationAfterEntry(_ state: AppAccessPolicyStoreState) -> Bool {
            switch entryPolicy {
            case .legacy:
                if case .legacy = state { return true }
                return false
            case .managed:
                guard case .managed = state else { return false }
                return AppAccessPolicyEnforcement.allows(
                    state, bundleIdentifier: bundleIdentifier, operations: operations)
            case .unavailable:
                return false
            }
        }

        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedTargetIdentity, currentTargetIdentity) &&
            currentTargetIdentity.bundleIdentifier == bundleIdentifier
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedTargetIdentity, screenshotWindowIdentity)
        let foregroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedForegroundIdentity, currentForegroundIdentity)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let windowIdentityMatches = expectedWindowID == currentWindowID

        try beforeStaging()

        let preStagePolicy = AppAccessPolicyStore.load(at: root)
        let policyUnavailable: Bool
        if case .unavailable = preStagePolicy {
            policyUnavailable = true
        } else {
            policyUnavailable = false
        }
        let preStagePolicyAllowsMutation = routeMatches && policyAllowsMutationAfterEntry(preStagePolicy)
        let mayStage = policyReadWhileHoldingLock && entryPolicyAllowsMutation && routeMatches &&
            targetIdentityMatches && screenshotWindowIdentityMatches && foregroundIdentityMatches &&
            screenshotTokenMatches && windowIdentityMatches && preStagePolicyAllowsMutation
        let clipboardStageCount = mayStage ? 1 : 0

        var dispatchPolicyAllowsMutation = false
        var dispatchPolicyUnavailable = false
        var dispatchTargetIdentityMatches = false
        var dispatchScreenshotWindowIdentityMatches = false
        var dispatchForegroundIdentityMatches = false
        var dispatchScreenshotTokenMatches = false
        var dispatchWindowIdentityMatches = false
        var commandVDispatchCount = 0
        var pasteEventCount = 0
        var clipboardRestored = false
        var clipboardChangePreserved = false
        if mayStage {
            try afterStaging()
            let dispatchPolicy = AppAccessPolicyStore.load(at: root)
            if case .unavailable = dispatchPolicy { dispatchPolicyUnavailable = true }
            dispatchPolicyAllowsMutation = routeMatches && policyAllowsMutationAfterEntry(dispatchPolicy)

            let dispatchTargetIdentity = postStageTargetIdentity ?? currentTargetIdentity
            let dispatchScreenshotWindow = postStageScreenshotWindowIdentity ?? screenshotWindowIdentity
            let dispatchForegroundIdentity = postStageForegroundIdentity ?? currentForegroundIdentity
            let dispatchScreenshot = postStageScreenshotID ?? currentScreenshotID
            let dispatchWindow = postStageWindowID ?? currentWindowID
            dispatchTargetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, dispatchTargetIdentity) &&
                dispatchTargetIdentity.bundleIdentifier == bundleIdentifier
            dispatchScreenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, dispatchScreenshotWindow)
            dispatchForegroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedForegroundIdentity, dispatchForegroundIdentity)
            dispatchScreenshotTokenMatches = expectedScreenshotID == dispatchScreenshot
            dispatchWindowIdentityMatches = expectedWindowID == dispatchWindow

            let mayDispatch = policyReadWhileHoldingLock && entryPolicyAllowsMutation && routeMatches &&
                dispatchPolicyAllowsMutation && dispatchTargetIdentityMatches &&
                dispatchScreenshotWindowIdentityMatches && dispatchForegroundIdentityMatches &&
                dispatchScreenshotTokenMatches && dispatchWindowIdentityMatches
            commandVDispatchCount = mayDispatch ? 1 : 0
            pasteEventCount = mayDispatch ? 2 : 0

            if clipboardChangeAfterStaging {
                clipboardChangePreserved = true
            } else {
                clipboardRestored = true
            }
        }

        return PastePayloadMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            entryPolicyAllowsMutation: entryPolicyAllowsMutation,
            routeMatches: routeMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            foregroundIdentityMatches: foregroundIdentityMatches,
            screenshotTokenMatches: screenshotTokenMatches,
            windowIdentityMatches: windowIdentityMatches,
            preStagePolicyAllowsMutation: preStagePolicyAllowsMutation,
            policyUnavailable: policyUnavailable,
            clipboardStageCount: clipboardStageCount,
            dispatchPolicyAllowsMutation: dispatchPolicyAllowsMutation,
            dispatchPolicyUnavailable: dispatchPolicyUnavailable,
            dispatchTargetIdentityMatches: dispatchTargetIdentityMatches,
            dispatchScreenshotWindowIdentityMatches: dispatchScreenshotWindowIdentityMatches,
            dispatchForegroundIdentityMatches: dispatchForegroundIdentityMatches,
            dispatchScreenshotTokenMatches: dispatchScreenshotTokenMatches,
            dispatchWindowIdentityMatches: dispatchWindowIdentityMatches,
            commandVDispatchCount: commandVDispatchCount,
            pasteEventCount: pasteEventCount,
            clipboardRestored: clipboardRestored,
            clipboardChangePreserved: clipboardChangePreserved)
    }

    private static func runVisualKeyMutation(bundleIdentifier: String,
                                             operations: [AppAccessPolicyOperation],
                                             expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                             currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
                                             screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
                                             expectedScreenshotID: String,
                                             currentScreenshotID: String,
                                             expectedWindowID: Int = 101,
                                             currentWindowID: Int = 101,
                                             at root: URL) throws -> VisualKeyMutationResult {
        let lock = SharedLock("app-access-visual-key-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, screenshotWindowIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && screenshotTokenMatches && screenshotWindowIDMatches && targetIdentityMatches &&
            screenshotWindowIdentityMatches && policyAllowsMutation
        return VisualKeyMutationResult(policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                                       screenshotTokenMatches: screenshotTokenMatches,
                                       screenshotWindowIDMatches: screenshotWindowIDMatches,
                                       targetIdentityMatches: targetIdentityMatches,
                                       screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
                                       policyAllowsMutation: policyAllowsMutation,
                                       tokenConsumed: allowed,
                                       dispatchCount: allowed ? 2 : 0)
    }

    private static func runVisualKeyAfterEntryMutation(
        bundleIdentifier: String,
        entryState: AppAccessPolicyStoreState,
        expectedIdentity: AppAccessPolicyAXProcessIdentity?,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity?,
        expectedScreenshotID: String,
        currentScreenshotID: String,
        expectedWindowID: Int = 101,
        currentWindowID: Int = 101,
        at root: URL,
        beforePolicyRead: () throws -> Void = {}) throws -> VisualKeyAfterEntryMutationResult {
        let lock = SharedLock("app-access-visual-key-after-entry-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        try beforePolicyRead()
        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_key", background: true, consumesScreenshotBaseline: true)
        let routeMatches = operations == [.observation, .backgroundInput]
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches: Bool
        if let expectedIdentity, let currentTargetIdentity {
            targetIdentityMatches = expectedIdentity.bundleIdentifier == bundleIdentifier &&
                currentTargetIdentity.bundleIdentifier == bundleIdentifier &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedIdentity, currentTargetIdentity)
        } else {
            targetIdentityMatches = false
        }
        let screenshotWindowIdentityMatches: Bool
        if let expectedIdentity, let screenshotWindowIdentity {
            screenshotWindowIdentityMatches = expectedIdentity.bundleIdentifier == bundleIdentifier &&
                screenshotWindowIdentity.bundleIdentifier == bundleIdentifier &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedIdentity, screenshotWindowIdentity)
        } else {
            screenshotWindowIdentityMatches = false
        }

        let policyAllowsMutation: Bool
        switch currentPolicy {
        case .legacy:
            if case .legacy = entryState {
                policyAllowsMutation = true
            } else {
                policyAllowsMutation = false
            }
        case .unavailable:
            policyAllowsMutation = false
        case .managed:
            let entryWasUnavailable: Bool
            if case .unavailable = entryState {
                entryWasUnavailable = true
            } else {
                entryWasUnavailable = false
            }
            if let operations, !entryWasUnavailable, targetIdentityMatches {
                policyAllowsMutation = AppAccessPolicyEnforcement.allows(
                    currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
            } else {
                policyAllowsMutation = false
            }
        }

        let authorized = policyReadWhileHoldingLock && routeMatches && screenshotTokenMatches &&
            screenshotWindowIDMatches && targetIdentityMatches && screenshotWindowIdentityMatches &&
            policyAllowsMutation
        return VisualKeyAfterEntryMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            routeMatches: routeMatches,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            policyAllowsMutation: policyAllowsMutation,
            tokenConsumed: authorized,
            keyDownEvents: authorized ? 1 : 0,
            keyUpEvents: authorized ? 1 : 0)
    }

    private static func runVisualMouseClickMutation(bundleIdentifier: String,
                                                    operations: [AppAccessPolicyOperation],
                                                    expectedIdentity: AppAccessPolicyAXProcessIdentity,
                                                    currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
                                                    screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
                                                    expectedScreenshotID: String,
                                                    currentScreenshotID: String,
                                                    expectedWindowID: Int = 101,
                                                    currentWindowID: Int = 101,
                                                    at root: URL) throws -> VisualMouseClickMutationResult {
        let lock = SharedLock("app-access-visual-mouse-click-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, screenshotWindowIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && screenshotTokenMatches && screenshotWindowIDMatches &&
            targetIdentityMatches && screenshotWindowIdentityMatches && policyAllowsMutation
        return VisualMouseClickMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            policyAllowsMutation: policyAllowsMutation,
            tokenConsumed: allowed,
            mouseMoveEvents: allowed ? 1 : 0,
            leftMouseDownEvents: allowed ? 1 : 0,
            leftMouseUpEvents: allowed ? 1 : 0)
    }

    private static func runVisualMouseRightClickMutation(
        bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        expectedIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int = 101, currentWindowID: Int = 101,
        foregroundIsKnownOtherApp: Bool, at root: URL
    ) throws -> VisualMouseRightClickMutationResult {
        let lock = SharedLock("app-access-visual-mouse-right-click-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, screenshotWindowIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && screenshotTokenMatches && screenshotWindowIDMatches &&
            targetIdentityMatches && screenshotWindowIdentityMatches && foregroundIsKnownOtherApp &&
            policyAllowsMutation
        return VisualMouseRightClickMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            foregroundIsKnownOtherApp: foregroundIsKnownOtherApp,
            policyAllowsMutation: policyAllowsMutation,
            tokenConsumed: allowed,
            mouseMoveEvents: allowed ? 1 : 0,
            rightMouseDownEvents: allowed ? 1 : 0,
            rightMouseUpEvents: allowed ? 1 : 0)
    }

    private static func runVisualMouseDoubleClickMutation(
        bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        expectedIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int = 101, currentWindowID: Int = 101,
        foregroundIsKnownOtherApp: Bool, at root: URL
    ) throws -> VisualMouseDoubleClickMutationResult {
        let lock = SharedLock("app-access-visual-mouse-double-click-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, screenshotWindowIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && screenshotTokenMatches && screenshotWindowIDMatches &&
            targetIdentityMatches && screenshotWindowIdentityMatches && foregroundIsKnownOtherApp &&
            policyAllowsMutation
        return VisualMouseDoubleClickMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            foregroundIsKnownOtherApp: foregroundIsKnownOtherApp,
            policyAllowsMutation: policyAllowsMutation,
            tokenConsumed: allowed,
            mouseMoveEvents: allowed ? 1 : 0,
            leftMouseDownEvents: allowed ? 2 : 0,
            leftMouseUpEvents: allowed ? 2 : 0)
    }

    private static func runVisualMouseDragMutation(
        bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        expectedIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int = 101, currentWindowID: Int = 101,
        foregroundIsKnownOtherApp: Bool, at root: URL
    ) throws -> VisualMouseDragMutationResult {
        let lock = SharedLock("app-access-visual-mouse-drag-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, screenshotWindowIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && screenshotTokenMatches && screenshotWindowIDMatches &&
            targetIdentityMatches && screenshotWindowIdentityMatches && foregroundIsKnownOtherApp &&
            policyAllowsMutation
        return VisualMouseDragMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            foregroundIsKnownOtherApp: foregroundIsKnownOtherApp,
            policyAllowsMutation: policyAllowsMutation,
            tokenConsumed: allowed,
            mouseMoveEvents: allowed ? 1 : 0,
            leftMouseDownEvents: allowed ? 1 : 0,
            leftMouseDraggedEvents: allowed ? 12 : 0,
            leftMouseUpEvents: allowed ? 1 : 0)
    }

    private static func runVisualMouseMoveMutation(
        bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        expectedIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int = 101, currentWindowID: Int = 101,
        foregroundIsKnownOtherApp: Bool, at root: URL
    ) throws -> VisualMouseMoveMutationResult {
        let lock = SharedLock("app-access-visual-mouse-move-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedIdentity, screenshotWindowIdentity)
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let allowed = policyReadWhileHoldingLock && screenshotTokenMatches && screenshotWindowIDMatches &&
            targetIdentityMatches && screenshotWindowIdentityMatches && foregroundIsKnownOtherApp &&
            policyAllowsMutation
        return VisualMouseMoveMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            foregroundIsKnownOtherApp: foregroundIsKnownOtherApp,
            policyAllowsMutation: policyAllowsMutation,
            tokenConsumed: allowed,
            mouseMoveEvents: allowed ? 1 : 0)
    }

    private static func runVisualTypeTextMutation(bundleIdentifier: String,
                                                  operations: [AppAccessPolicyOperation],
                                                  expectedIdentity: AppAccessPolicyAXProcessIdentity?,
                                                  currentTargetIdentity: AppAccessPolicyAXProcessIdentity?,
                                                  screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity?,
                                                  expectedScreenshotID: String,
                                                  currentScreenshotID: String?,
                                                  expectedWindowID: Int = 101,
                                                  currentWindowID: Int = 101,
                                                  pairCount: Int,
                                                  at root: URL,
                                                  entryState: AppAccessPolicyStoreState? = nil,
                                                  beforePolicyRead: (Int) throws -> Void = { _ in },
                                                  screenshotTokenConsumptionSucceeds: Bool = true,
                                                  afterCompletingPair: (Int) throws -> Void) throws -> VisualTypeTextMutationResult {
        guard pairCount > 0 else { throw TestFailure.noEventGroups }
        let lock = SharedLock("app-access-visual-type-text-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        var policyReadCount = 0
        var policyReadWhileHoldingLock = true
        var routeMatches = false
        var screenshotTokenMatchedBeforeFirstPair = false
        var targetIdentityMatches = false
        var screenshotWindowIdentityMatches = false
        var policyAllowsMutation = false
        var completedPairs = 0
        var tokenConsumptionCount = 0
        var keyDownEvents = 0
        var keyUpEvents = 0

        func result(refusedBeforePair: Int?) -> VisualTypeTextMutationResult {
            VisualTypeTextMutationResult(
                policyReadCount: policyReadCount,
                policyReadWhileHoldingLock: policyReadWhileHoldingLock,
                routeMatches: routeMatches,
                screenshotTokenMatchedBeforeFirstPair: screenshotTokenMatchedBeforeFirstPair,
                targetIdentityMatches: targetIdentityMatches,
                screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
                policyAllowsMutation: policyAllowsMutation,
                completedPairs: completedPairs,
                refusedBeforePair: refusedBeforePair,
                tokenConsumptionCount: tokenConsumptionCount,
                keyDownEvents: keyDownEvents,
                keyUpEvents: keyUpEvents)
        }

        for pairIndex in 1...pairCount {
            try beforePolicyRead(pairIndex)
            let readWhileHoldingLock = lock.isHeld
            policyReadWhileHoldingLock = policyReadWhileHoldingLock && readWhileHoldingLock
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            policyReadCount += 1
            let mappedOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_type_text", background: true, consumesScreenshotBaseline: true)
            routeMatches = mappedOperations == [.observation, .backgroundInput] &&
                mappedOperations == operations
            if let expectedIdentity, let currentTargetIdentity {
                targetIdentityMatches = expectedIdentity.bundleIdentifier == bundleIdentifier &&
                    currentTargetIdentity.bundleIdentifier == bundleIdentifier &&
                    AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedIdentity, currentTargetIdentity)
            } else {
                targetIdentityMatches = false
            }
            if let expectedIdentity, let screenshotWindowIdentity {
                screenshotWindowIdentityMatches = expectedIdentity.bundleIdentifier == bundleIdentifier &&
                    screenshotWindowIdentity.bundleIdentifier == bundleIdentifier &&
                    AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedIdentity, screenshotWindowIdentity)
            } else {
                screenshotWindowIdentityMatches = false
            }
            if completedPairs == 0 {
                screenshotTokenMatchedBeforeFirstPair = expectedScreenshotID == currentScreenshotID &&
                    expectedWindowID == currentWindowID
            }
            if let entryState {
                switch currentPolicy {
                case .legacy:
                    if case .legacy = entryState {
                        policyAllowsMutation = true
                    } else {
                        policyAllowsMutation = false
                    }
                case .unavailable:
                    policyAllowsMutation = false
                case .managed:
                    let entryWasUnavailable: Bool
                    if case .unavailable = entryState {
                        entryWasUnavailable = true
                    } else {
                        entryWasUnavailable = false
                    }
                    if let mappedOperations, !entryWasUnavailable, targetIdentityMatches {
                        policyAllowsMutation = AppAccessPolicyEnforcement.allows(
                            currentPolicy, bundleIdentifier: bundleIdentifier, operations: mappedOperations)
                    } else {
                        policyAllowsMutation = false
                    }
                }
            } else {
                policyAllowsMutation = AppAccessPolicyEnforcement.allows(
                    currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
            }
            let baselineMatches = completedPairs > 0 || screenshotTokenMatchedBeforeFirstPair
            let authorized = readWhileHoldingLock && routeMatches && baselineMatches &&
                targetIdentityMatches && screenshotWindowIdentityMatches && policyAllowsMutation
            guard authorized else { return result(refusedBeforePair: pairIndex) }

            if completedPairs == 0 {
                guard screenshotTokenConsumptionSucceeds else {
                    return result(refusedBeforePair: pairIndex)
                }
                tokenConsumptionCount += 1
            }
            keyDownEvents += 1
            keyUpEvents += 1
            completedPairs += 1
            try afterCompletingPair(completedPairs)
        }
        return result(refusedBeforePair: nil)
    }

    private static func runSkyLightKeyboardMutation(
        tool: String, bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        entryPolicyState: AppAccessPolicyStoreState = .legacy,
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        currentWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity,
        currentForegroundIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int, currentWindowID: Int,
        windowRouteMatches: Bool, responderRouteMatches: Bool, pairCount: Int, at root: URL,
        beforeLatestPolicyRead: (Int) throws -> Void = { _ in },
        afterCompletingPair: (Int) throws -> Void
    ) throws -> SkyLightKeyboardMutationResult {
        guard pairCount > 0 else { throw TestFailure.noEventGroups }
        let lock = SharedLock("app-access-skylight-keyboard-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        var policyReadCount = 0
        var screenshotRouteMatches = false
        var targetIdentityMatches = false
        var windowIdentityMatches = false
        var windowIDMatches = false
        var foregroundIdentityMatches = false
        var currentWindowRouteMatches = false
        var currentResponderRouteMatches = false
        var policyAllowsMutation = false
        var completedPairs = 0
        // The non-windowed SkyLight path consumes the screenshot token during focus setup,
        // before this final per-pair policy gate runs.
        let tokenConsumptionCount = 1
        var keyDownEvents = 0
        var keyUpEvents = 0

        func result(refusedBeforePair: Int?) -> SkyLightKeyboardMutationResult {
            SkyLightKeyboardMutationResult(
                policyReadCount: policyReadCount,
                screenshotRouteMatches: screenshotRouteMatches,
                targetIdentityMatches: targetIdentityMatches,
                windowIdentityMatches: windowIdentityMatches,
                windowIDMatches: windowIDMatches,
                foregroundIdentityMatches: foregroundIdentityMatches,
                windowRouteMatches: currentWindowRouteMatches,
                responderRouteMatches: currentResponderRouteMatches,
                policyAllowsMutation: policyAllowsMutation,
                completedPairs: completedPairs,
                refusedBeforePair: refusedBeforePair,
                tokenConsumptionCount: tokenConsumptionCount,
                keyDownEvents: keyDownEvents,
                keyUpEvents: keyUpEvents)
        }

        for pairIndex in 1...pairCount {
            let policyReadWhileHoldingLock = lock.isHeld
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            policyReadCount += 1
            screenshotRouteMatches = expectedScreenshotID == currentScreenshotID
            targetIdentityMatches = currentTargetIdentity.map {
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(expectedTargetIdentity, $0)
            } ?? false
            windowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, currentWindowIdentity)
            windowIDMatches = expectedWindowID == currentWindowID
            foregroundIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedForegroundIdentity, currentForegroundIdentity)
            currentWindowRouteMatches = windowRouteMatches
            currentResponderRouteMatches = responderRouteMatches
            let expectedOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: tool, background: true, consumesScreenshotBaseline: true)
            let currentEntryAuthorization = AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryPolicyState, currentState: currentPolicy,
                tool: tool, background: true,
                targetIdentity: expectedTargetIdentity,
                currentTargetIdentity: currentTargetIdentity)
            let currentRouteAuthorization = expectedOperations == operations && currentEntryAuthorization &&
                AppAccessPolicyEnforcement.allows(
                    currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
            let currentIdentityAndRouteMatch = screenshotRouteMatches && targetIdentityMatches &&
                windowIdentityMatches && windowIDMatches && foregroundIdentityMatches &&
                currentWindowRouteMatches && currentResponderRouteMatches
            var latestPolicy = currentPolicy
            if case .managed = currentPolicy,
               currentRouteAuthorization, currentIdentityAndRouteMatch {
                try beforeLatestPolicyRead(pairIndex)
                latestPolicy = AppAccessPolicyStore.load(at: root)
                policyReadCount += 1
            }
            let latestEntryAuthorization = AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryPolicyState, currentState: latestPolicy,
                tool: tool, background: true,
                targetIdentity: expectedTargetIdentity,
                currentTargetIdentity: currentTargetIdentity)
            policyAllowsMutation = currentRouteAuthorization && latestEntryAuthorization &&
                AppAccessPolicyEnforcement.allows(
                    latestPolicy, bundleIdentifier: bundleIdentifier, operations: operations)

            let authorized = policyReadWhileHoldingLock && screenshotRouteMatches &&
                targetIdentityMatches && windowIdentityMatches && windowIDMatches &&
                foregroundIdentityMatches && currentWindowRouteMatches &&
                currentResponderRouteMatches && policyAllowsMutation
            guard authorized else { return result(refusedBeforePair: pairIndex) }

            keyDownEvents += 1
            keyUpEvents += 1
            completedPairs += 1
            try afterCompletingPair(completedPairs)
        }
        return result(refusedBeforePair: nil)
    }

    private static func runWindowedSkyLightKeyboardMutation(
        tool: String, bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        entryPolicyState: AppAccessPolicyStoreState = .legacy,
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        currentWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int, currentWindowID: Int,
        expectedForegroundPID: Int32, currentForegroundPID: Int32,
        responderRouteMatches: Bool, pairCount: Int, at root: URL,
        screenshotTokenConsumptionSucceeds: Bool = true,
        beforeLatestPolicyRead: (Int) throws -> Void = { _ in },
        afterCompletingPair: (Int) throws -> Void
    ) throws -> WindowedSkyLightKeyboardMutationResult {
        guard pairCount > 0 else { throw TestFailure.noEventGroups }
        let lock = SharedLock("app-access-windowed-skylight-keyboard-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        var policyReadCount = 0
        var screenshotTokenMatchedBeforeFirstPair = false
        var targetIdentityMatches = false
        var screenshotWindowIdentityMatches = false
        var windowIDMatches = false
        var foregroundPIDMatches = false
        var currentResponderRouteMatches = false
        var policyAllowsMutation = false
        var completedPairs = 0
        var tokenConsumptionCount = 0
        var keyDownEvents = 0
        var keyUpEvents = 0

        func result(refusedBeforePair: Int?, tokenConsumptionFailed: Bool = false) -> WindowedSkyLightKeyboardMutationResult {
            WindowedSkyLightKeyboardMutationResult(
                policyReadCount: policyReadCount,
                screenshotTokenMatchedBeforeFirstPair: screenshotTokenMatchedBeforeFirstPair,
                targetIdentityMatches: targetIdentityMatches,
                screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
                windowIDMatches: windowIDMatches,
                foregroundPIDMatches: foregroundPIDMatches,
                responderRouteMatches: currentResponderRouteMatches,
                policyAllowsMutation: policyAllowsMutation,
                completedPairs: completedPairs,
                refusedBeforePair: refusedBeforePair,
                tokenConsumptionCount: tokenConsumptionCount,
                tokenConsumptionFailed: tokenConsumptionFailed,
                keyDownEvents: keyDownEvents,
                keyUpEvents: keyUpEvents)
        }

        for pairIndex in 1...pairCount {
            let policyReadWhileHoldingLock = lock.isHeld
            let currentPolicy = AppAccessPolicyStore.load(at: root)
            policyReadCount += 1
            let screenshotIDMatches = expectedScreenshotID == currentScreenshotID
            targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, currentTargetIdentity)
            screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                expectedTargetIdentity, currentWindowIdentity)
            windowIDMatches = expectedWindowID == currentWindowID
            foregroundPIDMatches = expectedForegroundPID == currentForegroundPID
            currentResponderRouteMatches = responderRouteMatches
            if completedPairs == 0 {
                screenshotTokenMatchedBeforeFirstPair = screenshotIDMatches && windowIDMatches
            }
            let originalCaptureMatches = completedPairs > 0 || screenshotTokenMatchedBeforeFirstPair
            let routeMatches = screenshotIDMatches && originalCaptureMatches &&
                targetIdentityMatches && screenshotWindowIdentityMatches && windowIDMatches &&
                foregroundPIDMatches && currentResponderRouteMatches
            let expectedOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: tool, background: true, consumesScreenshotBaseline: true)
            let currentEntryAuthorization = AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryPolicyState, currentState: currentPolicy,
                tool: tool, background: true,
                targetIdentity: expectedTargetIdentity,
                currentTargetIdentity: currentTargetIdentity)
            let currentPolicyAllowsMutation = expectedOperations == operations && currentEntryAuthorization &&
                AppAccessPolicyEnforcement.allows(
                    currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)

            var latestPolicy = currentPolicy
            if policyReadWhileHoldingLock, routeMatches, currentPolicyAllowsMutation {
                try beforeLatestPolicyRead(pairIndex)
                latestPolicy = AppAccessPolicyStore.load(at: root)
                policyReadCount += 1
            }
            let latestEntryAuthorization = AppAccessPolicyEnforcement.allowsNativeInputAfterEntry(
                entryState: entryPolicyState, currentState: latestPolicy,
                tool: tool, background: true,
                targetIdentity: expectedTargetIdentity,
                currentTargetIdentity: currentTargetIdentity)
            policyAllowsMutation = currentPolicyAllowsMutation && latestEntryAuthorization &&
                AppAccessPolicyEnforcement.allows(
                    latestPolicy, bundleIdentifier: bundleIdentifier, operations: operations)

            let authorized = policyReadWhileHoldingLock && routeMatches && policyAllowsMutation
            guard authorized else { return result(refusedBeforePair: pairIndex) }

            let firstPair = completedPairs == 0
            keyDownEvents += 1
            if firstPair && screenshotTokenConsumptionSucceeds { tokenConsumptionCount += 1 }
            keyUpEvents += 1
            completedPairs += 1
            if firstPair && !screenshotTokenConsumptionSucceeds {
                return result(refusedBeforePair: nil, tokenConsumptionFailed: true)
            }
            try afterCompletingPair(completedPairs)
        }
        return result(refusedBeforePair: nil)
    }

    private static func runSkyLightMouseMutation(
        action: String, bundleIdentifier: String, operations: [AppAccessPolicyOperation],
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity,
        screenshotWindowIdentity: AppAccessPolicyAXProcessIdentity,
        expectedScreenshotID: String, currentScreenshotID: String,
        expectedWindowID: Int, currentWindowID: Int,
        expectedForegroundIdentity: AppAccessPolicyAXProcessIdentity,
        currentForegroundIdentity: AppAccessPolicyAXProcessIdentity?, at root: URL
    ) throws -> SkyLightMouseMutationResult {
        guard action == "click" || action == "double_click" else {
            throw TestFailure.noEventGroups
        }
        let lock = SharedLock("app-access-skylight-mouse-\(UUID().uuidString)")
        let cancellation = Cancellation()
        defer { lock.unlock() }
        guard try lock.lock(timeout: 1, cancellation: cancellation) else {
            throw TestFailure.couldNotAcquireCurrentOwnerLock
        }

        let policyReadWhileHoldingLock = lock.isHeld
        let currentPolicy = AppAccessPolicyStore.load(at: root)
        let mappedOperations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: "mac_mouse", background: true, consumesScreenshotBaseline: true, action: action)
        let exactRouteMatches = mappedOperations == [.observation, .backgroundInput] &&
            operations == [.observation, .backgroundInput] && mappedOperations == operations
        let screenshotTokenMatches = expectedScreenshotID == currentScreenshotID
        let screenshotWindowIDMatches = expectedWindowID == currentWindowID
        let targetIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedTargetIdentity, currentTargetIdentity)
        let screenshotWindowIdentityMatches = AppAccessPolicyEnforcement.matchesAXProcessIdentity(
            expectedTargetIdentity, screenshotWindowIdentity)
        let foregroundIsKnownOtherApp = currentForegroundIdentity.map { identity in
            identity.pid > 0 && identity.pid != expectedTargetIdentity.pid &&
                identity.bundleIdentifier.map(AppAccessPolicy.isValidBundleIdentifier) == true
        } ?? false
        let foregroundIdentityMatches: Bool
        if let currentForegroundIdentity {
            foregroundIdentityMatches = expectedForegroundIdentity.pid != expectedTargetIdentity.pid &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(
                    expectedForegroundIdentity, currentForegroundIdentity)
        } else {
            foregroundIdentityMatches = false
        }
        let policyAllowsMutation = AppAccessPolicyEnforcement.allows(
            currentPolicy, bundleIdentifier: bundleIdentifier, operations: operations)
        let authorizationAllowed = policyReadWhileHoldingLock && exactRouteMatches &&
            screenshotTokenMatches && screenshotWindowIDMatches && targetIdentityMatches &&
            screenshotWindowIdentityMatches && foregroundIdentityMatches && foregroundIsKnownOtherApp &&
            policyAllowsMutation
        let pairCount = action == "click" ? 1 : 2
        let clickStates = authorizationAllowed ? Array(1...pairCount) : []
        return SkyLightMouseMutationResult(
            policyReadWhileHoldingLock: policyReadWhileHoldingLock,
            exactRouteMatches: exactRouteMatches,
            screenshotTokenMatches: screenshotTokenMatches,
            screenshotWindowIDMatches: screenshotWindowIDMatches,
            targetIdentityMatches: targetIdentityMatches,
            screenshotWindowIdentityMatches: screenshotWindowIdentityMatches,
            foregroundIdentityMatches: foregroundIdentityMatches,
            foregroundIsKnownOtherApp: foregroundIsKnownOtherApp,
            policyAllowsMutation: policyAllowsMutation,
            authorizationAllowed: authorizationAllowed,
            tokenConsumptionCount: authorizationAllowed ? 1 : 0,
            leftMouseDownEvents: authorizationAllowed ? pairCount : 0,
            leftMouseUpEvents: authorizationAllowed ? pairCount : 0,
            clickStates: clickStates)
    }

    private static func markPolicyUnavailable(at root: URL) throws {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
            throw CurtainPrivateFile.error(ENOENT, path: root.path)
        }
        let policyFile = directory.appendingPathComponent("app-access-policy.json", isDirectory: false)
        try Data("malformed managed policy".utf8).write(to: policyFile, options: .atomic)
        guard chmod(policyFile.path, mode_t(0o600)) == 0 else {
            throw CurtainPrivateFile.error(errno, path: policyFile.path)
        }
    }

    private static func removeManagedPolicy(at root: URL) throws {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
            throw TestFailure.missingPolicyDirectory
        }
        for fileName in ["app-access-policy.json", "app-access-policy-managed"] {
            let file = directory.appendingPathComponent(fileName, isDirectory: false)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private enum TestFailure: Error {
        case couldNotAcquireCurrentOwnerLock
        case missingPolicyDirectory
        case requestWasNotQueued
        case queuedRequestDidNotAcquireLock
        case queuedRequestDidNotStart
        case queuedRequestDidNotObserveLockContention
        case queuedRequestDidNotStopAfterCancellation
        case noEventGroups
        case missingNativeInputPolicyMapping
        case missingAXObservationRoute
    }

    private static func check(_ name: String, _ condition: Bool) {
        guard condition else {
            failures += 1
            fputs("FAIL: \(name)\n", stderr)
            return
        }
        print("ok: \(name)")
    }
}
