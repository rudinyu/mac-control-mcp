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
                         action: String? = nil,
                         identity: IdentityResolution = .resolved,
                         capturedProcessMatches: Bool = true,
                         activationCount: inout Int,
                         clipboardMutationCount: inout Int,
                         dispatchCount: inout Int) -> Bool {
        guard let operations = AppAccessPolicyEnforcement.requiredNativeInputOperations(
            tool: tool, background: background,
            consumesScreenshotBaseline: consumesScreenshotBaseline,
            action: action) else { return false }

        if case .legacy = state {
            // Legacy deliberately retains the existing caller's target resolution and routing behavior.
        } else {
            guard identity == .resolved, let bundleIdentifier,
                  (!consumesScreenshotBaseline || capturedProcessMatches),
                  AppAccessPolicyEnforcement.allows(state, bundleIdentifier: bundleIdentifier,
                                                    operations: operations) else { return false }
        }

        if !background && tool != "mac_ax_select_text" { activationCount += 1 }
        if tool == "mac_type_text" && !background ||
            tool == "mac_paste_file" || tool == "mac_paste_clipboard" {
            clipboardMutationCount += 1
        }
        dispatchCount += 1
        return true
    }
}

private enum FakeAXObservationGate {
    static func dispatch(state: AppAccessPolicyStoreState,
                         route: AppAccessPolicyAXObservationRoute,
                         target: AppAccessPolicyAXTargetResolution,
                         refOwner: AppAccessPolicyAXProcessIdentity? = nil,
                         snapshotOwner: AppAccessPolicyAXProcessIdentity? = nil,
                         requireSnapshotOwner: Bool = false,
                         axReadCount: inout Int,
                         axActionCount: inout Int) -> Bool {
        guard AppAccessPolicyEnforcement.allowsAXObservationRequest(
            state: state, route: route, target: target, refOwner: refOwner) else { return false }
        if requireSnapshotOwner {
            guard case .identified(let identity) = target, let snapshotOwner,
                  AppAccessPolicyEnforcement.matchesAXProcessIdentity(identity, snapshotOwner) else { return false }
        }
        axReadCount += 1
        if case .menuResolve(let openSubmenus, let pressTarget) = route,
           openSubmenus || pressTarget {
            axActionCount += 1
        }
        return true
    }

    static func resolveManagedRef(state: AppAccessPolicyStoreState,
                                  route: AppAccessPolicyAXObservationRoute,
                                  target: AppAccessPolicyAXTargetResolution,
                                  refOwner: AppAccessPolicyAXProcessIdentity,
                                  elementOwnerPIDMatches: Bool,
                                  ownerPIDProbeCount: inout Int,
                                  roleReadCount: inout Int,
                                  axActionCount: inout Int) -> Bool {
        guard route.requiresRefOwner,
              AppAccessPolicyEnforcement.allowsAXObservationRequest(
                state: state, route: route, target: target, refOwner: refOwner) else { return false }
        // Mirrors resolveRef's post-grant AXUIElementGetPid probe before the role/tree read.
        ownerPIDProbeCount += 1
        guard elementOwnerPIDMatches else { return false }
        roleReadCount += 1
        return true
    }
}

private enum FakeWindowActionGate {
    static func dispatch(state: AppAccessPolicyStoreState,
                         route: AppAccessPolicyAXObservationRoute,
                         target: AppAccessPolicyAXTargetResolution,
                         refOwner: AppAccessPolicyAXProcessIdentity? = nil,
                         axReadCount: inout Int,
                         dispatchCount: inout Int) -> Bool {
        guard AppAccessPolicyEnforcement.allowsAXObservationRequest(
            state: state, route: route, target: target, refOwner: refOwner) else { return false }
        axReadCount += 1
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
        let observationRoutes = [
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_ui_tree", hasRef: false),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_ui_tree", hasRef: true),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_find", hasRef: true),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_wait", hasRef: false),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_dialog_inspect"),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_bar_extras"),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_dock_app_item"),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_window", action: "list", appScoped: true),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_resolve"),
            AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_prepare_web_accessibility")
        ]
        check("AX route mapping covers tree, search, dialog, app-owned menus, Dock item, scoped window, and web setup",
              observationRoutes.allSatisfy { $0 != nil } &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_window", action: "list", appScoped: false)?.requiredOperations == nil &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_window", action: "focus", appScoped: true) != nil &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_window", action: "not-an-action")?.requiredOperations == nil &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "unknown") == nil)
        check("AX route mapping assigns menu and web setup mutation grants",
              AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_resolve", openSubmenus: true)?.requiredOperations == [.observation, .foregroundInput] &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_resolve", pressTarget: true)?.requiredOperations == [.observation, .foregroundInput] &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_resolve")?.requiredOperations == [.observation] &&
                AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_prepare_web_accessibility")?.requiredOperations == [.observation, .backgroundInput])
        let exactAXIdentity = AppAccessPolicyAXProcessIdentity(
            pid: 410, processStartSeconds: 900, processStartMicroseconds: 21,
            bundleIdentifier: "com.example.reader")
        let exactAXGrants = try AppAccessPolicy(grantsByBundleIdentifier: [
            "com.example.reader": AppAccessPolicyGrants(observation: true,
                                                         backgroundInput: true,
                                                         foregroundInput: true)
        ])
        let exactAXState = AppAccessPolicyStoreState.managed(exactAXGrants)
        let windowActionGrantCases: [(String, Bool, [AppAccessPolicyOperation])] = [
            ("focus", true, [.foregroundInput]),
            ("move", false, [.foregroundInput]), ("move", true, [.backgroundInput]),
            ("resize", false, [.foregroundInput]), ("resize", true, [.backgroundInput]),
            ("minimize", false, [.foregroundInput]), ("minimize", true, [.backgroundInput]),
            ("restore", false, [.foregroundInput]), ("restore", true, [.backgroundInput])
        ]
        check("mac_window maps focus to foregroundInput and other mutations to current foreground/background input",
              windowActionGrantCases.allSatisfy { routeCase in
                  AppAccessPolicyEnforcement.axObservationRoute(
                    tool: "mac_window", action: routeCase.0, hasRef: true,
                    background: routeCase.1)?.requiredOperations == routeCase.2
              })
        check("mac_window list remains observation-only",
              AppAccessPolicyEnforcement.axObservationRoute(
                tool: "mac_window", action: "list", appScoped: true)?.requiredOperations == [.observation])
        let treeRoute = AppAccessPolicyAXObservationRoute.uiTree(hasRootRef: false)
        var axReads = 0
        var axActions = 0
        let observationDeniedState = AppAccessPolicyStoreState.managed(try AppAccessPolicy(
            grantsByBundleIdentifier: ["com.example.reader": AppAccessPolicyGrants(
                observation: false, backgroundInput: true, foregroundInput: true)]))
        let observed = "com.example.observed"
        let observing = AppAccessPolicyStoreState.managed(try AppAccessPolicy(
            grantsByBundleIdentifier: [observed: AppAccessPolicyGrants(observation: true, backgroundInput: false, foregroundInput: false)]))
        let revoked = AppAccessPolicyStoreState.managed(try AppAccessPolicy(
            grantsByBundleIdentifier: [observed: AppAccessPolicyGrants(observation: false, backgroundInput: true, foregroundInput: true)]))
        func continues(_ entry: AppAccessPolicyStoreState, _ current: AppAccessPolicyStoreState, _ app: String? = observed) -> Bool {
            AppAccessPolicyEnforcement.allowsContinuedObservation(entryState: entry, currentState: current, bundleIdentifier: app)
        }
        check("a wait goes on only while its app may still be observed",
              continues(observing, observing) && !continues(observing, revoked)
              && !continues(observing, observing, "com.example.other") && !continues(observing, observing, nil))
        check("a wait stops when its rules cannot be read or disappear",
              !continues(observing, .unavailable) && !continues(observing, .legacy))
        check("a wait that began without rules follows new ones",
              continues(.legacy, .legacy) && continues(.legacy, observing) && !continues(.legacy, revoked))

        let chromeBoth = AppAccessPolicyStoreState.managed(try AppAccessPolicy(grantsByBundleIdentifier: [
            "com.google.Chrome": AppAccessPolicyGrants(observation: true, backgroundInput: true, foregroundInput: false)]))
        let chromeLooks = AppAccessPolicyStoreState.managed(try AppAccessPolicy(grantsByBundleIdentifier: [
            "com.google.Chrome": AppAccessPolicyGrants(observation: true, backgroundInput: false, foregroundInput: false)]))
        let chromeActs = AppAccessPolicyStoreState.managed(try AppAccessPolicy(grantsByBundleIdentifier: [
            "com.google.Chrome": AppAccessPolicyGrants(observation: false, backgroundInput: true, foregroundInput: false)]))
        func browserContinues(_ entry: AppAccessPolicyStoreState, _ current: AppAccessPolicyStoreState, _ tool: String,
                              _ browser: String = "chrome") -> Bool {
            AppAccessPolicyEnforcement.allowsContinuedBrowserRequest(
                entryState: entry, currentState: current, browserKind: browser, tool: tool)
        }
        for tool in ["mac_browser_tabs", "mac_browser_snapshot", "mac_browser_download_status"] {
            check("a waiting \(tool) follows Observe", browserContinues(chromeBoth, chromeLooks, tool)
                  && !browserContinues(chromeBoth, chromeActs, tool))
        }
        for tool in ["mac_browser_navigate", "mac_browser_download"] {
            check("a waiting \(tool) follows Background", browserContinues(chromeBoth, chromeActs, tool)
                  && !browserContinues(chromeBoth, chromeLooks, tool))
        }
        check("a waiting browser action needs both grants", browserContinues(chromeBoth, chromeBoth, "mac_browser_action")
              && !browserContinues(chromeBoth, chromeLooks, "mac_browser_action")
              && !browserContinues(chromeBoth, chromeActs, "mac_browser_action"))
        check("a waiting browser request stops when its rules cannot be read or disappear",
              !browserContinues(chromeBoth, .unavailable, "mac_browser_snapshot")
              && !browserContinues(chromeBoth, .legacy, "mac_browser_snapshot")
              && browserContinues(.legacy, .legacy, "mac_browser_snapshot")
              && !browserContinues(.legacy, chromeActs, "mac_browser_snapshot")
              && !browserContinues(chromeBoth, chromeBoth, "mac_browser_snapshot", "firefox"))

        check("denied or unidentifiable pre-AX gates leave read and action counts at zero",
              !FakeAXObservationGate.dispatch(
                state: observationDeniedState, route: treeRoute, target: .identified(exactAXIdentity),
                axReadCount: &axReads, axActionCount: &axActions) &&
                !FakeAXObservationGate.dispatch(
                    state: .unavailable, route: treeRoute, target: .identified(exactAXIdentity),
                    axReadCount: &axReads, axActionCount: &axActions) &&
                !FakeAXObservationGate.dispatch(
                    state: exactAXState, route: treeRoute, target: .unavailable,
                    axReadCount: &axReads, axActionCount: &axActions) &&
                axReads == 0 && axActions == 0)
        check("an exact bundle-ID grant passes the fake pre-AX gate",
              FakeAXObservationGate.dispatch(
                state: exactAXState, route: treeRoute, target: .identified(exactAXIdentity),
                axReadCount: &axReads, axActionCount: &axActions) && axReads == 1 && axActions == 0)
        let foregroundWindowRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_window", action: "move", hasRef: true, background: false)!
        let backgroundWindowRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_window", action: "move", hasRef: true, background: true)!
        var windowAXReads = 0
        var windowDispatches = 0
        let foregroundOnlyWindowState = AppAccessPolicyStoreState.managed(try AppAccessPolicy(
            grantsByBundleIdentifier: ["com.example.reader": AppAccessPolicyGrants(
                observation: false, backgroundInput: false, foregroundInput: true)]))
        let backgroundOnlyWindowState = AppAccessPolicyStoreState.managed(try AppAccessPolicy(
            grantsByBundleIdentifier: ["com.example.reader": AppAccessPolicyGrants(
                observation: false, backgroundInput: true, foregroundInput: false)]))
        check("managed foreground mac_window route dispatches with only foregroundInput",
              FakeWindowActionGate.dispatch(
                state: foregroundOnlyWindowState, route: foregroundWindowRoute,
                target: .identified(exactAXIdentity), refOwner: exactAXIdentity,
                axReadCount: &windowAXReads, dispatchCount: &windowDispatches) &&
                windowAXReads == 1 && windowDispatches == 1)
        check("managed background mac_window route dispatches with only backgroundInput",
              FakeWindowActionGate.dispatch(
                state: backgroundOnlyWindowState, route: backgroundWindowRoute,
                target: .identified(exactAXIdentity), refOwner: exactAXIdentity,
                axReadCount: &windowAXReads, dispatchCount: &windowDispatches) &&
                windowAXReads == 2 && windowDispatches == 2)
        let focusWindowRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_window", action: "focus", hasRef: true, background: true)!
        windowAXReads = 0
        windowDispatches = 0
        check("managed mac_window focus uses foregroundInput even when its target starts in the background",
              FakeWindowActionGate.dispatch(
                state: foregroundOnlyWindowState, route: focusWindowRoute,
                target: .identified(exactAXIdentity), refOwner: exactAXIdentity,
                axReadCount: &windowAXReads, dispatchCount: &windowDispatches) &&
                !FakeWindowActionGate.dispatch(
                    state: backgroundOnlyWindowState, route: focusWindowRoute,
                    target: .identified(exactAXIdentity), refOwner: exactAXIdentity,
                    axReadCount: &windowAXReads, dispatchCount: &windowDispatches) &&
                windowAXReads == 1 && windowDispatches == 1)
        let foregroundMinimizeRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_window", action: "minimize", hasRef: true, background: false)!
        let backgroundMinimizeRoute = AppAccessPolicyEnforcement.axObservationRoute(
            tool: "mac_window", action: "minimize", hasRef: true, background: true)!
        check("frontmost mac_window minimize keeps its entry grant after the minimized target leaves foreground",
              AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                entryState: foregroundOnlyWindowState, currentState: foregroundOnlyWindowState,
                route: foregroundMinimizeRoute, target: .identified(exactAXIdentity),
                refOwner: exactAXIdentity) &&
                !AppAccessPolicyEnforcement.allowsAXObservationRequestAfterEntry(
                    entryState: foregroundOnlyWindowState, currentState: foregroundOnlyWindowState,
                    route: backgroundMinimizeRoute, target: .identified(exactAXIdentity),
                    refOwner: exactAXIdentity))
        let wrongWindowRefIdentity = AppAccessPolicyAXProcessIdentity(
            pid: exactAXIdentity.pid, processStartSeconds: exactAXIdentity.processStartSeconds + 1,
            processStartMicroseconds: exactAXIdentity.processStartMicroseconds,
            bundleIdentifier: exactAXIdentity.bundleIdentifier)
        windowAXReads = 0
        windowDispatches = 0
        check("mac_window ref identity mismatch is rejected before its first AX read or action",
              !FakeWindowActionGate.dispatch(
                state: exactAXState, route: foregroundWindowRoute,
                target: .identified(exactAXIdentity), refOwner: wrongWindowRefIdentity,
                axReadCount: &windowAXReads, dispatchCount: &windowDispatches) &&
                windowAXReads == 0 && windowDispatches == 0)
        windowAXReads = 0
        windowDispatches = 0
        check("denied and unavailable mac_window grants leave reads and dispatches at zero",
              !FakeWindowActionGate.dispatch(
                state: .managed(try AppAccessPolicy(grantsByBundleIdentifier: [
                    "com.example.reader": AppAccessPolicyGrants(
                        observation: true, backgroundInput: false, foregroundInput: false)])),
                route: foregroundWindowRoute, target: .identified(exactAXIdentity),
                refOwner: exactAXIdentity, axReadCount: &windowAXReads,
                dispatchCount: &windowDispatches) &&
                !FakeWindowActionGate.dispatch(
                    state: .unavailable, route: foregroundWindowRoute,
                    target: .identified(exactAXIdentity), refOwner: exactAXIdentity,
                    axReadCount: &windowAXReads, dispatchCount: &windowDispatches) &&
                windowAXReads == 0 && windowDispatches == 0)
        let reusedPIDOwner = AppAccessPolicyAXProcessIdentity(
            pid: 410, processStartSeconds: 901, processStartMicroseconds: 21,
            bundleIdentifier: "com.example.reader")
        check("a no-ref route rejects a mismatched refs.owner snapshot before its first AX read",
              !FakeAXObservationGate.dispatch(
                state: exactAXState, route: treeRoute, target: .identified(exactAXIdentity),
                snapshotOwner: reusedPIDOwner, requireSnapshotOwner: true,
                axReadCount: &axReads, axActionCount: &axActions) &&
                AppAccessPolicyEnforcement.matchesAXProcessIdentity(exactAXIdentity, exactAXIdentity) &&
                !AppAccessPolicyEnforcement.matchesAXProcessIdentity(exactAXIdentity, reusedPIDOwner) &&
                axReads == 1 && axActions == 0)
        let refTreeRoute = AppAccessPolicyAXObservationRoute.uiTree(hasRootRef: true)
        let mismatchedRefOwners = [
            AppAccessPolicyAXProcessIdentity(pid: 411, processStartSeconds: 900,
                                             processStartMicroseconds: 21, bundleIdentifier: "com.example.reader"),
            AppAccessPolicyAXProcessIdentity(pid: 410, processStartSeconds: 901,
                                             processStartMicroseconds: 21, bundleIdentifier: "com.example.reader"),
            AppAccessPolicyAXProcessIdentity(pid: 410, processStartSeconds: 900,
                                             processStartMicroseconds: 21, bundleIdentifier: "com.example.other")
        ]
        check("ref routes reject PID, process-start, and bundle mismatches before AX calls",
              mismatchedRefOwners.allSatisfy { owner in
                  !FakeAXObservationGate.dispatch(
                    state: exactAXState, route: refTreeRoute, target: .identified(exactAXIdentity),
                    refOwner: owner, axReadCount: &axReads, axActionCount: &axActions)
              } && axReads == 1 && axActions == 0)
        var ownerPIDProbeCount = 0
        var roleReadCount = 0
        var refAXActions = 0
        check("managed ref element PID mismatch stops after the owner probe and before role read or action",
              !FakeAXObservationGate.resolveManagedRef(
                state: exactAXState, route: refTreeRoute, target: .identified(exactAXIdentity),
                refOwner: exactAXIdentity, elementOwnerPIDMatches: false,
                ownerPIDProbeCount: &ownerPIDProbeCount, roleReadCount: &roleReadCount,
                axActionCount: &refAXActions) &&
                ownerPIDProbeCount == 1 && roleReadCount == 0 && refAXActions == 0 &&
                FakeAXObservationGate.resolveManagedRef(
                    state: exactAXState, route: refTreeRoute, target: .identified(exactAXIdentity),
                    refOwner: exactAXIdentity, elementOwnerPIDMatches: true,
                    ownerPIDProbeCount: &ownerPIDProbeCount, roleReadCount: &roleReadCount,
                    axActionCount: &refAXActions) &&
                ownerPIDProbeCount == 2 && roleReadCount == 1 && refAXActions == 0)
        let scopedWindowList = AppAccessPolicyAXObservationRoute.windowList(appScoped: true)
        let unscopedWindowList = AppAccessPolicyAXObservationRoute.windowList(appScoped: false)
        check("scoped window list passes while managed list-all fails before enumeration",
              FakeAXObservationGate.dispatch(
                state: exactAXState, route: scopedWindowList, target: .identified(exactAXIdentity),
                axReadCount: &axReads, axActionCount: &axActions) &&
                !FakeAXObservationGate.dispatch(
                    state: exactAXState, route: unscopedWindowList, target: .identified(exactAXIdentity),
                    axReadCount: &axReads, axActionCount: &axActions) && axReads == 2 && axActions == 0)
        let menuMutationRoute = AppAccessPolicyAXObservationRoute.menuResolve(openSubmenus: true,
                                                                              pressTarget: false)
        let observationOnlyState = AppAccessPolicyStoreState.managed(try AppAccessPolicy(
            grantsByBundleIdentifier: ["com.example.reader": AppAccessPolicyGrants(
                observation: true, backgroundInput: false, foregroundInput: false)]))
        let menuBarExtrasRoute = AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_menu_bar_extras")!
        check("app-owned menu extra discovery requires only the exact app observation grant",
              !menuBarExtrasRoute.requiresRefOwner && menuBarExtrasRoute.requiredOperations == [.observation] &&
                AppAccessPolicyEnforcement.allowsAXObservationRequest(
                    state: observationOnlyState, route: menuBarExtrasRoute,
                    target: .identified(exactAXIdentity)))
        let dockAppItemRoute = AppAccessPolicyEnforcement.axObservationRoute(tool: "mac_dock_app_item")!
        var dockAXReads = 0
        var dockAXActions = 0
        check("Dock app-item discovery requires only the exact app observation grant and dispatches no action",
              !dockAppItemRoute.requiresRefOwner && dockAppItemRoute.requiredOperations == [.observation]
                && !FakeAXObservationGate.dispatch(
                    state: observationDeniedState, route: dockAppItemRoute,
                    target: .identified(exactAXIdentity), axReadCount: &dockAXReads,
                    axActionCount: &dockAXActions)
                && dockAXReads == 0 && dockAXActions == 0
                && FakeAXObservationGate.dispatch(
                    state: observationOnlyState, route: dockAppItemRoute,
                    target: .identified(exactAXIdentity), axReadCount: &dockAXReads,
                    axActionCount: &dockAXActions)
                && dockAXReads == 1 && dockAXActions == 0)
        check("menu mutation needs foreground grant before any AX read or AXPress",
              !FakeAXObservationGate.dispatch(
                state: observationOnlyState, route: menuMutationRoute,
                target: .identified(exactAXIdentity), axReadCount: &axReads,
                axActionCount: &axActions) && axReads == 2 && axActions == 0 &&
                FakeAXObservationGate.dispatch(
                    state: exactAXState, route: menuMutationRoute,
                    target: .identified(exactAXIdentity), axReadCount: &axReads,
                    axActionCount: &axActions) && axReads == 3 && axActions == 1)
        check("legacy retains unscoped window enumeration with unresolved process identity",
              FakeAXObservationGate.dispatch(
                state: .legacy, route: unscopedWindowList, target: .unavailable,
                axReadCount: &axReads, axActionCount: &axActions) && axReads == 4 && axActions == 1)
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
        check("AX action mapping uses foreground grants for focus and raise, and follows the requested route otherwise",
              AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_ax_action", background: true, consumesScreenshotBaseline: false,
                action: "focus") == [.foregroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_ax_action", background: false, consumesScreenshotBaseline: false,
                    action: "raise") == [.foregroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_ax_action", background: true, consumesScreenshotBaseline: false,
                    action: "press") == [.backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_ax_action", background: false, consumesScreenshotBaseline: false,
                    action: "press") == [.foregroundInput])
        check("AX selection mapping follows the ref-owning process foreground route",
              AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_ax_select_text", background: true, consumesScreenshotBaseline: false) == [.backgroundInput] &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_ax_select_text", background: false, consumesScreenshotBaseline: false) == [.foregroundInput])
        check("AX route mapping rejects missing actions and screenshot-bound requests",
              AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_ax_action", background: false, consumesScreenshotBaseline: false) == nil &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_ax_action", background: false, consumesScreenshotBaseline: true,
                    action: "press") == nil &&
                AppAccessPolicyEnforcement.requiredNativeInputOperations(
                    tool: "mac_ax_select_text", background: false, consumesScreenshotBaseline: true) == nil)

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

        var deniedAXActivations = 0
        var deniedAXClipboardMutations = 0
        var deniedAXActionDispatches = 0
        check("managed AX denial is generic-gate safe before activation or action dispatch",
              !FakeNativeInputGate.dispatch(
                tool: "mac_ax_action", state: managed,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: true, consumesScreenshotBaseline: false, action: "press",
                activationCount: &deniedAXActivations,
                clipboardMutationCount: &deniedAXClipboardMutations,
                dispatchCount: &deniedAXActionDispatches) &&
                deniedAXActivations == 0 && deniedAXActionDispatches == 0)
        var unidentifiableAXActivations = 0
        var unidentifiableAXClipboardMutations = 0
        var unidentifiableAXActionDispatches = 0
        check("managed AX action with an unidentifiable ref owner has no side effects",
              !FakeNativeInputGate.dispatch(
                tool: "mac_ax_action", state: managed, bundleIdentifier: nil,
                background: false, consumesScreenshotBaseline: false, action: "press",
                identity: .missing,
                activationCount: &unidentifiableAXActivations,
                clipboardMutationCount: &unidentifiableAXClipboardMutations,
                dispatchCount: &unidentifiableAXActionDispatches) &&
                unidentifiableAXActivations == 0 && unidentifiableAXActionDispatches == 0)
        var unavailableAXActivations = 0
        var unavailableAXClipboardMutations = 0
        var unavailableAXActionDispatches = 0
        check("unavailable policy denies AX action before activation or action dispatch",
              !FakeNativeInputGate.dispatch(
                tool: "mac_ax_action", state: .unavailable,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: false, consumesScreenshotBaseline: false, action: "focus",
                activationCount: &unavailableAXActivations,
                clipboardMutationCount: &unavailableAXClipboardMutations,
                dispatchCount: &unavailableAXActionDispatches) &&
                unavailableAXActivations == 0 && unavailableAXActionDispatches == 0)

        var deniedSelectionActivations = 0
        var deniedSelectionClipboardMutations = 0
        var deniedSelectionDispatches = 0
        check("managed text selection denial has zero activation and selection dispatch",
              !FakeNativeInputGate.dispatch(
                tool: "mac_ax_select_text", state: managed,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: true, consumesScreenshotBaseline: false,
                activationCount: &deniedSelectionActivations,
                clipboardMutationCount: &deniedSelectionClipboardMutations,
                dispatchCount: &deniedSelectionDispatches) &&
                deniedSelectionActivations == 0 && deniedSelectionDispatches == 0)
        var unidentifiableSelectionActivations = 0
        var unidentifiableSelectionClipboardMutations = 0
        var unidentifiableSelectionDispatches = 0
        check("managed text selection with an unidentifiable ref owner is not dispatched",
              !FakeNativeInputGate.dispatch(
                tool: "mac_ax_select_text", state: managed, bundleIdentifier: nil,
                background: false, consumesScreenshotBaseline: false, identity: .ambiguous,
                activationCount: &unidentifiableSelectionActivations,
                clipboardMutationCount: &unidentifiableSelectionClipboardMutations,
                dispatchCount: &unidentifiableSelectionDispatches) &&
                unidentifiableSelectionActivations == 0 && unidentifiableSelectionDispatches == 0)
        var unavailableSelectionActivations = 0
        var unavailableSelectionClipboardMutations = 0
        var unavailableSelectionDispatches = 0
        check("unavailable policy denies text selection before selection dispatch",
              !FakeNativeInputGate.dispatch(
                tool: "mac_ax_select_text", state: .unavailable,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: false, consumesScreenshotBaseline: false,
                activationCount: &unavailableSelectionActivations,
                clipboardMutationCount: &unavailableSelectionClipboardMutations,
                dispatchCount: &unavailableSelectionDispatches) &&
                unavailableSelectionActivations == 0 && unavailableSelectionDispatches == 0)
        var backgroundAXActivations = 0
        var backgroundAXClipboardMutations = 0
        var backgroundAXDispatches = 0
        check("managed background AX action passes only with the exact bundle background grant",
              FakeNativeInputGate.dispatch(
                tool: "mac_ax_action", state: managed,
                bundleIdentifier: sameNameApps[1].bundleIdentifier,
                background: true, consumesScreenshotBaseline: false, action: "press",
                activationCount: &backgroundAXActivations,
                clipboardMutationCount: &backgroundAXClipboardMutations,
                dispatchCount: &backgroundAXDispatches) &&
                backgroundAXActivations == 0 && backgroundAXDispatches == 1)
        var foregroundAXActivations = 0
        var foregroundAXClipboardMutations = 0
        var foregroundAXDispatches = 0
        check("managed focus action uses the ref owner's foreground grant",
              FakeNativeInputGate.dispatch(
                tool: "mac_ax_action", state: managed,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: false, consumesScreenshotBaseline: false, action: "focus",
                activationCount: &foregroundAXActivations,
                clipboardMutationCount: &foregroundAXClipboardMutations,
                dispatchCount: &foregroundAXDispatches) &&
                foregroundAXActivations == 1 && foregroundAXDispatches == 1)
        var backgroundSelectionActivations = 0
        var backgroundSelectionClipboardMutations = 0
        var backgroundSelectionDispatches = 0
        check("managed text selection follows a background target without activating it",
              FakeNativeInputGate.dispatch(
                tool: "mac_ax_select_text", state: managed,
                bundleIdentifier: sameNameApps[1].bundleIdentifier,
                background: true, consumesScreenshotBaseline: false,
                activationCount: &backgroundSelectionActivations,
                clipboardMutationCount: &backgroundSelectionClipboardMutations,
                dispatchCount: &backgroundSelectionDispatches) &&
                backgroundSelectionActivations == 0 && backgroundSelectionDispatches == 1)
        var foregroundSelectionActivations = 0
        var foregroundSelectionClipboardMutations = 0
        var foregroundSelectionDispatches = 0
        check("managed text selection follows a foreground ref owner without activation",
              FakeNativeInputGate.dispatch(
                tool: "mac_ax_select_text", state: managed,
                bundleIdentifier: sameNameApps[0].bundleIdentifier,
                background: false, consumesScreenshotBaseline: false,
                activationCount: &foregroundSelectionActivations,
                clipboardMutationCount: &foregroundSelectionClipboardMutations,
                dispatchCount: &foregroundSelectionDispatches) &&
                foregroundSelectionActivations == 0 && foregroundSelectionDispatches == 1)
        var legacyAXActivations = 0
        var legacyAXClipboardMutations = 0
        var legacyAXDispatches = 0
        check("legacy AX action keeps the existing unresolved-target route",
              FakeNativeInputGate.dispatch(
                tool: "mac_ax_action", state: legacy, bundleIdentifier: nil,
                background: true, consumesScreenshotBaseline: false, action: "press",
                identity: .missing,
                activationCount: &legacyAXActivations,
                clipboardMutationCount: &legacyAXClipboardMutations,
                dispatchCount: &legacyAXDispatches) &&
                legacyAXActivations == 0 && legacyAXDispatches == 1)
        var legacySelectionActivations = 0
        var legacySelectionClipboardMutations = 0
        var legacySelectionDispatches = 0
        check("legacy text selection keeps the existing unresolved-target route",
              FakeNativeInputGate.dispatch(
                tool: "mac_ax_select_text", state: legacy, bundleIdentifier: nil,
                background: true, consumesScreenshotBaseline: false, identity: .missing,
                activationCount: &legacySelectionActivations,
                clipboardMutationCount: &legacySelectionClipboardMutations,
                dispatchCount: &legacySelectionDispatches) &&
                legacySelectionActivations == 0 && legacySelectionDispatches == 1)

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

        let browserBundles = [
            ("chrome", "com.google.Chrome"),
            ("firefox", "org.mozilla.firefox"),
            ("safari", "com.apple.Safari")
        ]
        check("browser kind maps only to its exact known bundle identifier",
              browserBundles.allSatisfy {
                  AppAccessPolicyEnforcement.browserBundleIdentifier(for: $0.0) == $0.1
              } &&
                AppAccessPolicyEnforcement.browserBundleIdentifier(for: "Google Chrome") == nil &&
                AppAccessPolicyEnforcement.browserBundleIdentifier(for: "Chrome") == nil &&
                AppAccessPolicyEnforcement.browserBundleIdentifier(for: "com.google.Chrome") == nil)
        check("browser route mapping separates observation and background input grants",
              AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_tabs") == [.observation] &&
                AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_snapshot") == [.observation] &&
                AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_download_status") == [.observation] &&
                AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_action") == [.observation, .backgroundInput] &&
                AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_navigate") == [.backgroundInput] &&
                AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_download") == [.backgroundInput] &&
                AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_unknown") == nil)

        let browserPolicy = try AppAccessPolicy(grantsByBundleIdentifier: [
            "com.google.Chrome": AppAccessPolicyGrants(
                observation: true, backgroundInput: true, foregroundInput: false),
            "org.mozilla.firefox": AppAccessPolicyGrants(
                observation: true, backgroundInput: true, foregroundInput: false),
            "com.apple.Safari": AppAccessPolicyGrants(
                observation: true, backgroundInput: true, foregroundInput: false)
        ])
        let browserManaged = AppAccessPolicyStoreState.managed(browserPolicy)
        let browserRoutes = ["mac_browser_tabs", "mac_browser_snapshot", "mac_browser_action",
                             "mac_browser_navigate", "mac_browser_download", "mac_browser_download_status"]
        let chromePID: pid_t = 501
        let firefoxPID: pid_t = 502
        let processStartSeconds = 1_700_000_000
        let processStartMicroseconds = 123_456
        let liveChromeProcess = BrowserProcessIdentityResolution.identifiedProcess(
            bundleIdentifier: "com.google.Chrome", pid: chromePID,
            processStartSeconds: processStartSeconds,
            processStartMicroseconds: processStartMicroseconds, isRunning: true)
        let liveFirefoxProcess = BrowserProcessIdentityResolution.identifiedProcess(
            bundleIdentifier: "org.mozilla.firefox", pid: firefoxPID,
            processStartSeconds: processStartSeconds,
            processStartMicroseconds: processStartMicroseconds, isRunning: true)
        var browserDispatches = 0
        var allBrowserRoutesDispatched = true
        for route in browserRoutes {
            let result = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: browserManaged, browserKind: "chrome", tool: route,
                processIdentity: liveChromeProcess, dispatch: {
                    browserDispatches += 1
                    return "dispatched"
                })
            allBrowserRoutesDispatched = allBrowserRoutesDispatched && result == "dispatched"
        }
        check("managed policy dispatches every allowed browser route after its pre-bridge gate",
              allBrowserRoutesDispatched && browserDispatches == browserRoutes.count)

        func refusal(_ state: AppAccessPolicyStoreState, _ browser: String,
                     _ identity: BrowserProcessIdentityResolution) -> String? {
            AppAccessPolicyEnforcement.browserProcessRefusal(state: state, browserKind: browser,
                                                             tool: "mac_browser_tabs", processIdentity: identity)
        }
        check("two copies of an allowed browser are named as the reason",
              refusal(browserManaged, "chrome", .ambiguous)?.hasPrefix("More than one copy of Chrome is running") == true)
        check("an allowed browser that is not running is named as the reason",
              refusal(browserManaged, "chrome", .missing)?.hasPrefix("Chrome is not running") == true)
        check("a refusal by the access policy says nothing about the browser's processes",
              refusal(.unavailable, "chrome", .ambiguous) == nil && refusal(browserManaged, "other", .ambiguous) == nil
                && refusal(browserManaged, "chrome", liveChromeProcess) == nil)

        let observationBrowserRoutes = ["mac_browser_tabs", "mac_browser_snapshot", "mac_browser_download_status"]
        func dispatchFreshObservation(browserKind: String,
                                      tool: String,
                                      initiallyResolvedIdentity: BrowserProcessIdentityResolution,
                                      resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
                                      loadCurrentPolicy: () -> AppAccessPolicyStoreState,
                                      dispatch: () -> String) -> String? {
            AppAccessPolicyEnforcement.dispatchBrowserObservationWithFreshPolicy(
                browserKind: browserKind, tool: tool,
                initiallyResolvedIdentity: initiallyResolvedIdentity,
                resolveCurrentIdentity: resolveCurrentIdentity,
                loadCurrentPolicy: loadCurrentPolicy,
                dispatch: dispatch)
        }
        let observationBrowserCases: [(String, String, pid_t, BrowserProcessIdentityResolution)] = [
            ("chrome", "com.google.Chrome", chromePID, liveChromeProcess),
            ("firefox", "org.mozilla.firefox", firefoxPID, liveFirefoxProcess)
        ]
        var unsupportedObservationRefreshes = 0
        var unsupportedObservationPolicyLoads = 0
        var unsupportedObservationDispatches = 0
        let unsupportedObservation = AppAccessPolicyEnforcement.dispatchBrowserObservationWithFreshPolicy(
            browserKind: "chrome", tool: "mac_browser_action",
            initiallyResolvedIdentity: liveChromeProcess,
            resolveCurrentIdentity: {
                unsupportedObservationRefreshes += 1
                return liveChromeProcess
            },
            loadCurrentPolicy: {
                unsupportedObservationPolicyLoads += 1
                return browserManaged
            },
            dispatch: {
                unsupportedObservationDispatches += 1
                return "dispatched"
            })
        check("fresh observation helper rejects mutation routes before refresh or dispatch",
              unsupportedObservation == nil && unsupportedObservationRefreshes == 0 &&
                unsupportedObservationPolicyLoads == 0 && unsupportedObservationDispatches == 0)

        for (browserKind, bundleIdentifier, processPID, initialIdentity) in observationBrowserCases {
            let revokedObservationPolicy = AppAccessPolicyStoreState.managed(
                try AppAccessPolicyEditor.updating(policy: browserPolicy,
                                                   bundleIdentifier: bundleIdentifier,
                                                   operation: .observation, allowed: false))
            let otherBundleIdentifier = bundleIdentifier == "com.google.Chrome"
                ? "org.mozilla.firefox" : "com.google.Chrome"
            let changedIdentities: [(String, BrowserProcessIdentityResolution?)] = [
                ("missing", .missing),
                ("ambiguous", .ambiguous),
                ("unavailable", .unavailable),
                ("nil", nil),
                ("weak bundle-only", .identified(bundleIdentifier: bundleIdentifier, isRunning: true)),
                ("terminated", .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                                  processStartSeconds: processStartSeconds,
                                                  processStartMicroseconds: processStartMicroseconds,
                                                  isRunning: false)),
                ("bundle", .identifiedProcess(bundleIdentifier: otherBundleIdentifier, pid: processPID,
                                               processStartSeconds: processStartSeconds,
                                               processStartMicroseconds: processStartMicroseconds,
                                               isRunning: true)),
                ("PID", .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID + 1,
                                            processStartSeconds: processStartSeconds,
                                            processStartMicroseconds: processStartMicroseconds,
                                            isRunning: true)),
                ("process-start seconds", .identifiedProcess(bundleIdentifier: bundleIdentifier,
                                                              pid: processPID,
                                                              processStartSeconds: processStartSeconds + 1,
                                                              processStartMicroseconds: processStartMicroseconds,
                                                              isRunning: true)),
                ("process-start microseconds", .identifiedProcess(bundleIdentifier: bundleIdentifier,
                                                                   pid: processPID,
                                                                   processStartSeconds: processStartSeconds,
                                                                   processStartMicroseconds: processStartMicroseconds + 1,
                                                                   isRunning: true))
            ]
            for route in observationBrowserRoutes {
                check("managed \(browserKind) \(route) entry observation grant accepts exact process identity",
                      AppAccessPolicyEnforcement.allowsBrowserRequest(
                        state: browserManaged, browserKind: browserKind, tool: route,
                        processIdentity: initialIdentity))

                var order: [String] = []
                var allowedDispatches = 0
                let allowed = dispatchFreshObservation(
                    browserKind: browserKind, tool: route,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: {
                        order.append("identity")
                        return initialIdentity
                    },
                    loadCurrentPolicy: {
                        order.append("policy")
                        return browserManaged
                    },
                    dispatch: {
                        allowedDispatches += 1
                        return "dispatched"
                    })
                check("managed \(browserKind) \(route) with fresh grant and identity dispatches exactly once",
                      allowed == "dispatched" && allowedDispatches == 1 && order == ["identity", "policy"])

                var revokedPolicy = browserManaged
                order.removeAll()
                var revokedDispatches = 0
                let revoked = dispatchFreshObservation(
                    browserKind: browserKind, tool: route,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: {
                        order.append("identity")
                        revokedPolicy = revokedObservationPolicy
                        return initialIdentity
                    },
                    loadCurrentPolicy: {
                        order.append("policy")
                        return revokedPolicy
                    },
                    dispatch: {
                        revokedDispatches += 1
                        return "dispatched"
                    })
                check("managed \(browserKind) \(route) blocks observation revoke after identity refresh",
                      revoked == nil && revokedDispatches == 0 && order == ["identity", "policy"])

                order.removeAll()
                var unavailableDispatches = 0
                let unavailable = dispatchFreshObservation(
                    browserKind: browserKind, tool: route,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: {
                        order.append("identity")
                        return initialIdentity
                    },
                    loadCurrentPolicy: {
                        order.append("policy")
                        return .unavailable
                    },
                    dispatch: {
                        unavailableDispatches += 1
                        return "dispatched"
                    })
                check("managed \(browserKind) \(route) fails closed when policy is unavailable",
                      unavailable == nil && unavailableDispatches == 0 && order == ["identity", "policy"])

                order.removeAll()
                var legacyDispatches = 0
                let legacyPolicy = dispatchFreshObservation(
                    browserKind: browserKind, tool: route,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: {
                        order.append("identity")
                        return initialIdentity
                    },
                    loadCurrentPolicy: {
                        order.append("policy")
                        return .legacy
                    },
                    dispatch: {
                        legacyDispatches += 1
                        return "dispatched"
                    })
                check("managed \(browserKind) \(route) fails closed if latest policy returns to legacy",
                      legacyPolicy == nil && legacyDispatches == 0 && order == ["identity", "policy"])

                var changedIdentityDispatches = 0
                var failedIdentityNames: [String] = []
                for (identityName, changedIdentity) in changedIdentities {
                    order.removeAll()
                    let result = dispatchFreshObservation(
                        browserKind: browserKind, tool: route,
                        initiallyResolvedIdentity: initialIdentity,
                        resolveCurrentIdentity: { order.append("identity"); return changedIdentity },
                        loadCurrentPolicy: { order.append("policy"); return browserManaged },
                        dispatch: {
                            changedIdentityDispatches += 1
                            return "dispatched"
                        })
                    if result != nil || order != ["identity", "policy"] {
                        failedIdentityNames.append(identityName)
                    }
                }
                check("managed \(browserKind) \(route) denies missing, weak, dead, or mismatched identity",
                      failedIdentityNames.isEmpty && changedIdentityDispatches == 0)

                let weakEntryIdentity = BrowserProcessIdentityResolution.identified(
                    bundleIdentifier: bundleIdentifier, isRunning: true)
                var weakEntryDispatches = 0
                let weakEntry = dispatchFreshObservation(
                    browserKind: browserKind, tool: route,
                    initiallyResolvedIdentity: weakEntryIdentity,
                    resolveCurrentIdentity: { initialIdentity },
                    loadCurrentPolicy: { browserManaged },
                    dispatch: {
                        weakEntryDispatches += 1
                        return "dispatched"
                    })
                check("managed \(browserKind) \(route) rejects weak entry identity before dispatch",
                      weakEntry == nil && weakEntryDispatches == 0 &&
                        !AppAccessPolicyEnforcement.allowsBrowserRequest(
                            state: browserManaged, browserKind: browserKind, tool: route,
                            processIdentity: weakEntryIdentity))
            }
        }

        let refreshedBrowserCases: [(String, String, pid_t, BrowserProcessIdentityResolution)] = [
            ("chrome", "com.google.Chrome", chromePID, liveChromeProcess),
            ("firefox", "org.mozilla.firefox", firefoxPID, liveFirefoxProcess)
        ]
        for (browserKind, bundleIdentifier, processPID, initialIdentity) in refreshedBrowserCases {
            let weakIdentity = BrowserProcessIdentityResolution.identified(
                bundleIdentifier: bundleIdentifier, isRunning: true)
            var weakIdentityDispatches = 0
            let weakIdentityAction = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: browserManaged, browserKind: browserKind, tool: "mac_browser_action",
                processIdentity: weakIdentity, dispatch: {
                    weakIdentityDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) action denies weak bundle-only identity before dispatch",
                  weakIdentityAction == nil && weakIdentityDispatches == 0)

            var weakNavigationDispatches = 0
            let weakNavigation = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: browserManaged, browserKind: browserKind, tool: "mac_browser_navigate",
                processIdentity: weakIdentity, dispatch: {
                    weakNavigationDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) navigation denies weak bundle-only identity before dispatch",
                  weakNavigation == nil && weakNavigationDispatches == 0)

            var weakDownloadDispatches = 0
            let weakDownload = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: browserManaged, browserKind: browserKind, tool: "mac_browser_download",
                processIdentity: weakIdentity, dispatch: {
                    weakDownloadDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) download denies weak bundle-only identity before dispatch",
                  weakDownload == nil && weakDownloadDispatches == 0)

            let revokedPolicy = AppAccessPolicyStoreState.managed(try AppAccessPolicyEditor.updating(
                policy: browserPolicy, bundleIdentifier: bundleIdentifier,
                operation: .backgroundInput, allowed: false))
            check("managed \(browserKind) action entry grant allows its exact process identity",
                  AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: browserManaged, browserKind: browserKind, tool: "mac_browser_action",
                    processIdentity: initialIdentity))

            var finalPolicy: AppAccessPolicyStoreState = browserManaged
            var refreshOrder: [String] = []
            var revokeDispatches = 0
            let revokedAction = AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    refreshOrder.append("identity")
                    finalPolicy = revokedPolicy
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    refreshOrder.append("policy")
                    return finalPolicy
                },
                dispatch: {
                    revokeDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) action reloads policy after identity refresh and blocks revoke",
                  revokedAction == nil && revokeDispatches == 0 && refreshOrder == ["identity", "policy"])

            finalPolicy = browserManaged
            refreshOrder.removeAll()
            var unavailableDispatches = 0
            let unavailableAction = AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    refreshOrder.append("identity")
                    finalPolicy = .unavailable
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    refreshOrder.append("policy")
                    return finalPolicy
                },
                dispatch: {
                    unavailableDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) action fails closed when refreshed policy is unavailable",
                  unavailableAction == nil && unavailableDispatches == 0 &&
                    refreshOrder == ["identity", "policy"])

            refreshOrder.removeAll()
            var legacyActionDispatches = 0
            let legacyAction = AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    refreshOrder.append("identity")
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    refreshOrder.append("policy")
                    return .legacy
                },
                dispatch: {
                    legacyActionDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) action fails closed if refreshed policy returns to legacy",
                  legacyAction == nil && legacyActionDispatches == 0 &&
                    refreshOrder == ["identity", "policy"])

            let otherBundleIdentifier = bundleIdentifier == "com.google.Chrome"
                ? "org.mozilla.firefox" : "com.google.Chrome"
            let changedIdentities: [BrowserProcessIdentityResolution?] = [
                .missing, .ambiguous, .unavailable,
                nil,
                .identifiedProcess(bundleIdentifier: otherBundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID + 1,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds + 1,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds + 1, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: false)
            ]
            var allChangedIdentitiesDenied = true
            var changedIdentityDispatches = 0
            for changedIdentity in changedIdentities {
                let result = AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
                    browserKind: browserKind,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: { changedIdentity },
                    loadCurrentPolicy: { browserManaged },
                    dispatch: {
                        changedIdentityDispatches += 1
                        return "dispatched"
                    })
                allChangedIdentitiesDenied = allChangedIdentitiesDenied && result == nil
            }
            check("managed \(browserKind) action denies unknown, unavailable, or replaced browser identity",
                  allChangedIdentitiesDenied && changedIdentityDispatches == 0)

            var allowedActionDispatches = 0
            let allowedAction = AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: { initialIdentity },
                loadCurrentPolicy: { browserManaged },
                dispatch: {
                    allowedActionDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) action with fresh grant and identity dispatches exactly once",
                  allowedAction == "dispatched" && allowedActionDispatches == 1)

            let navigationPolicy = try AppAccessPolicy(grantsByBundleIdentifier: [
                bundleIdentifier: AppAccessPolicyGrants(
                    observation: false, backgroundInput: true, foregroundInput: false)
            ])
            let navigationManaged = AppAccessPolicyStoreState.managed(navigationPolicy)
            check("managed \(browserKind) navigation requires background input without observation",
                  AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_navigate") == [.backgroundInput] &&
                    AppAccessPolicyEnforcement.allowsBrowserRequest(
                        state: navigationManaged, browserKind: browserKind,
                        tool: "mac_browser_navigate", processIdentity: initialIdentity))
            check("managed \(browserKind) navigation entry grant accepts its exact process identity",
                  AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: browserManaged, browserKind: browserKind,
                    tool: "mac_browser_navigate", processIdentity: initialIdentity))

            finalPolicy = browserManaged
            refreshOrder.removeAll()
            var navigationRevokeDispatches = 0
            let revokedNavigation = AppAccessPolicyEnforcement.dispatchBrowserNavigationWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    refreshOrder.append("identity")
                    finalPolicy = revokedPolicy
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    refreshOrder.append("policy")
                    return finalPolicy
                },
                dispatch: {
                    navigationRevokeDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) navigation reloads policy after identity refresh and blocks revoke",
                  revokedNavigation == nil && navigationRevokeDispatches == 0 &&
                    refreshOrder == ["identity", "policy"])

            finalPolicy = browserManaged
            refreshOrder.removeAll()
            var navigationUnavailableDispatches = 0
            let unavailableNavigation = AppAccessPolicyEnforcement.dispatchBrowserNavigationWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    refreshOrder.append("identity")
                    finalPolicy = .unavailable
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    refreshOrder.append("policy")
                    return finalPolicy
                },
                dispatch: {
                    navigationUnavailableDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) navigation fails closed when refreshed policy is unavailable",
                  unavailableNavigation == nil && navigationUnavailableDispatches == 0 &&
                    refreshOrder == ["identity", "policy"])

            refreshOrder.removeAll()
            var legacyNavigationDispatches = 0
            let legacyNavigation = AppAccessPolicyEnforcement.dispatchBrowserNavigationWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    refreshOrder.append("identity")
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    refreshOrder.append("policy")
                    return .legacy
                },
                dispatch: {
                    legacyNavigationDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) navigation fails closed if refreshed policy returns to legacy",
                  legacyNavigation == nil && legacyNavigationDispatches == 0 &&
                    refreshOrder == ["identity", "policy"])

            let changedNavigationIdentities: [BrowserProcessIdentityResolution?] = [
                .missing, .ambiguous, .unavailable, nil,
                .identified(bundleIdentifier: bundleIdentifier, isRunning: true),
                .identifiedProcess(bundleIdentifier: otherBundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID + 1,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds + 1,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds + 1, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: false)
            ]
            var allChangedNavigationIdentitiesDenied = true
            var changedNavigationDispatches = 0
            for changedIdentity in changedNavigationIdentities {
                let result = AppAccessPolicyEnforcement.dispatchBrowserNavigationWithFreshPolicy(
                    browserKind: browserKind,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: { changedIdentity },
                    loadCurrentPolicy: { browserManaged },
                    dispatch: {
                        changedNavigationDispatches += 1
                        return "dispatched"
                    })
                allChangedNavigationIdentitiesDenied = allChangedNavigationIdentitiesDenied && result == nil
            }
            check("managed \(browserKind) navigation denies missing, ambiguous, weak, or replaced identity",
                  allChangedNavigationIdentitiesDenied && changedNavigationDispatches == 0)

            var navigationDispatches = 0
            var navigationRefreshOrder: [String] = []
            let allowedNavigation = AppAccessPolicyEnforcement.dispatchBrowserNavigationWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    navigationRefreshOrder.append("identity")
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    navigationRefreshOrder.append("policy")
                    return navigationManaged
                },
                dispatch: {
                    navigationDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) navigation with stable identity and background-only grant dispatches once",
                  allowedNavigation == "dispatched" && navigationDispatches == 1 &&
                    navigationRefreshOrder == ["identity", "policy"])

            let downloadPolicy = try AppAccessPolicy(grantsByBundleIdentifier: [
                bundleIdentifier: AppAccessPolicyGrants(
                    observation: false, backgroundInput: true, foregroundInput: false)
            ])
            let downloadManaged = AppAccessPolicyStoreState.managed(downloadPolicy)
            let revokedDownloadPolicy = AppAccessPolicyStoreState.managed(
                try AppAccessPolicyEditor.updating(
                    policy: downloadPolicy, bundleIdentifier: bundleIdentifier,
                    operation: .backgroundInput, allowed: false))
            check("managed \(browserKind) download entry grant needs only background input",
                  AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_download") == [.backgroundInput] &&
                    AppAccessPolicyEnforcement.allowsBrowserRequest(
                        state: downloadManaged, browserKind: browserKind,
                        tool: "mac_browser_download", processIdentity: initialIdentity))

            var downloadFinalPolicy: AppAccessPolicyStoreState = downloadManaged
            var downloadRefreshOrder: [String] = []
            var revokedDownloadDispatches = 0
            let revokedDownload = AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    downloadRefreshOrder.append("identity")
                    downloadFinalPolicy = revokedDownloadPolicy
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    downloadRefreshOrder.append("policy")
                    return downloadFinalPolicy
                },
                dispatch: {
                    revokedDownloadDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) download blocks background-input revoke after entry grant",
                  revokedDownload == nil && revokedDownloadDispatches == 0 &&
                    downloadRefreshOrder == ["identity", "policy"])

            downloadFinalPolicy = .unavailable
            downloadRefreshOrder.removeAll()
            var unavailableDownloadDispatches = 0
            let unavailableDownload = AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    downloadRefreshOrder.append("identity")
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    downloadRefreshOrder.append("policy")
                    return downloadFinalPolicy
                },
                dispatch: {
                    unavailableDownloadDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) download fails closed when refreshed policy is unavailable",
                  unavailableDownload == nil && unavailableDownloadDispatches == 0 &&
                    downloadRefreshOrder == ["identity", "policy"])

            downloadRefreshOrder.removeAll()
            var legacyDownloadDispatches = 0
            let legacyDownload = AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    downloadRefreshOrder.append("identity")
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    downloadRefreshOrder.append("policy")
                    return .legacy
                },
                dispatch: {
                    legacyDownloadDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) download fails closed if refreshed policy returns to legacy",
                  legacyDownload == nil && legacyDownloadDispatches == 0 &&
                    downloadRefreshOrder == ["identity", "policy"])

            let changedDownloadIdentities: [BrowserProcessIdentityResolution?] = [
                .missing, .ambiguous, .unavailable, nil,
                .identified(bundleIdentifier: bundleIdentifier, isRunning: true),
                .identifiedProcess(bundleIdentifier: otherBundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID + 1,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds + 1,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds + 1, isRunning: true),
                .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                   processStartSeconds: processStartSeconds,
                                   processStartMicroseconds: processStartMicroseconds, isRunning: false)
            ]
            var allChangedDownloadIdentitiesDenied = true
            var changedDownloadDispatches = 0
            for changedIdentity in changedDownloadIdentities {
                let result = AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(
                    browserKind: browserKind,
                    initiallyResolvedIdentity: initialIdentity,
                    resolveCurrentIdentity: { changedIdentity },
                    loadCurrentPolicy: { downloadManaged },
                    dispatch: {
                        changedDownloadDispatches += 1
                        return "dispatched"
                    })
                allChangedDownloadIdentitiesDenied = allChangedDownloadIdentitiesDenied && result == nil
            }
            check("managed \(browserKind) download denies missing, ambiguous, weak, or replaced identity",
                  allChangedDownloadIdentitiesDenied && changedDownloadDispatches == 0)

            var allowedDownloadDispatches = 0
            var allowedDownloadRefreshOrder: [String] = []
            let allowedDownload = AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(
                browserKind: browserKind,
                initiallyResolvedIdentity: initialIdentity,
                resolveCurrentIdentity: {
                    allowedDownloadRefreshOrder.append("identity")
                    return initialIdentity
                },
                loadCurrentPolicy: {
                    allowedDownloadRefreshOrder.append("policy")
                    return downloadManaged
                },
                dispatch: {
                    allowedDownloadDispatches += 1
                    return "dispatched"
                })
            check("managed \(browserKind) download with stable identity and background-only grant dispatches once",
                  allowedDownload == "dispatched" && allowedDownloadDispatches == 1 &&
                    allowedDownloadRefreshOrder == ["identity", "policy"])
        }

        var excludedSafariIdentityResolutions = 0
        var excludedSafariPolicyLoads = 0
        var excludedSafariDispatches = 0
        let excludedSafariAction = AppAccessPolicyEnforcement.dispatchBrowserActionWithFreshPolicy(
            browserKind: "safari", initiallyResolvedIdentity: .ambiguous,
            resolveCurrentIdentity: {
                excludedSafariIdentityResolutions += 1
                return .ambiguous
            },
            loadCurrentPolicy: {
                excludedSafariPolicyLoads += 1
                return browserManaged
            },
            dispatch: {
                excludedSafariDispatches += 1
                return "dispatched"
            })
        check("the fresh managed action helper excludes Safari without refreshing or dispatching",
              excludedSafariAction == nil && excludedSafariIdentityResolutions == 0 &&
                excludedSafariPolicyLoads == 0 && excludedSafariDispatches == 0)
        var safariActionDispatches = 0
        let safariAction = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: browserManaged, browserKind: "safari", tool: "mac_browser_action",
            processIdentity: .identified(bundleIdentifier: "com.apple.Safari", isRunning: true),
            dispatch: {
                safariActionDispatches += 1
                return "dispatched"
            })
        check("managed Safari action keeps its existing bundle-only gate",
              safariAction == "dispatched" && safariActionDispatches == 1)
        var safariNavigationDispatches = 0
        let safariNavigation = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: browserManaged, browserKind: "safari", tool: "mac_browser_navigate",
            processIdentity: .identified(bundleIdentifier: "com.apple.Safari", isRunning: true),
            dispatch: {
                safariNavigationDispatches += 1
                return "dispatched"
            })
        check("managed Safari navigation keeps its existing bundle-only gate",
              safariNavigation == "dispatched" && safariNavigationDispatches == 1)
        check("managed Safari download remains eligible for its existing unsupported response policy check",
              AppAccessPolicyEnforcement.allowsBrowserRequest(
                state: browserManaged, browserKind: "safari", tool: "mac_browser_download",
                processIdentity: .identified(bundleIdentifier: "com.apple.Safari", isRunning: true)))
        check("managed download status remains observation-only; Chrome needs exact identity and Safari keeps its gate",
              AppAccessPolicyEnforcement.requiredBrowserOperations(tool: "mac_browser_download_status") == [.observation] &&
                AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: browserManaged, browserKind: "chrome", tool: "mac_browser_download_status",
                    processIdentity: liveChromeProcess) &&
                AppAccessPolicyEnforcement.allowsBrowserRequest(
                    state: browserManaged, browserKind: "safari", tool: "mac_browser_download_status",
                    processIdentity: .identified(bundleIdentifier: "com.apple.Safari", isRunning: true)))

        let deniedBrowserIdentities: [BrowserProcessIdentityResolution?] = [
            .missing, .unavailable, .ambiguous,
            .identified(bundleIdentifier: "com.google.Chrome", isRunning: false),
            .identified(bundleIdentifier: "org.mozilla.firefox", isRunning: true)
        ]
        var identityDenialDispatches = 0
        var allIdentityDenialsPrecededDispatch = true
        for identity in deniedBrowserIdentities {
            let result = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: browserManaged, browserKind: "chrome", tool: "mac_browser_tabs",
                processIdentity: identity, dispatch: {
                    identityDenialDispatches += 1
                    return "dispatched"
                })
            allIdentityDenialsPrecededDispatch = allIdentityDenialsPrecededDispatch && result == nil
        }
        check("missing, unavailable, ambiguous, inactive, and mismatched browser identities deny before bridge dispatch",
              allIdentityDenialsPrecededDispatch && identityDenialDispatches == 0)

        let missingBrowserGrant = AppAccessPolicyStoreState.managed(
            try AppAccessPolicy(grantsByBundleIdentifier: [:]))
        var missingGrantDispatches = 0
        let missingGrantResult = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: missingBrowserGrant, browserKind: "chrome", tool: "mac_browser_tabs",
            processIdentity: liveChromeProcess, dispatch: {
                missingGrantDispatches += 1
                return "dispatched"
            })
        var unavailableGrantDispatches = 0
        let unavailableGrantResult = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: .unavailable, browserKind: "chrome", tool: "mac_browser_tabs",
            processIdentity: liveChromeProcess, dispatch: {
                unavailableGrantDispatches += 1
                return "dispatched"
            })
        check("missing and unavailable browser grants deny before bridge dispatch",
              missingGrantResult == nil && missingGrantDispatches == 0 &&
                unavailableGrantResult == nil && unavailableGrantDispatches == 0)

        let observationOnlyBrowserPolicy = AppAccessPolicyStoreState.managed(
            try AppAccessPolicy(grantsByBundleIdentifier: [
                "com.google.Chrome": AppAccessPolicyGrants(
                    observation: true, backgroundInput: false, foregroundInput: false)
            ]))
        var routeDenialDispatches = 0
        let observationAllowed = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: observationOnlyBrowserPolicy, browserKind: "chrome", tool: "mac_browser_tabs",
            processIdentity: liveChromeProcess, dispatch: {
                routeDenialDispatches += 1
                return true
            })
        let inputDenied = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: observationOnlyBrowserPolicy, browserKind: "chrome", tool: "mac_browser_action",
            processIdentity: liveChromeProcess, dispatch: {
                routeDenialDispatches += 1
                return true
            })
        check("observation-only browser grant allows reads and denies action before dispatch",
              observationAllowed == true && inputDenied == nil && routeDenialDispatches == 1)

        let inputOnlyBrowserPolicy = AppAccessPolicyStoreState.managed(
            try AppAccessPolicy(grantsByBundleIdentifier: [
                "com.google.Chrome": AppAccessPolicyGrants(
                    observation: false, backgroundInput: true, foregroundInput: false)
            ]))
        let navigationAllowed = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: inputOnlyBrowserPolicy, browserKind: "chrome", tool: "mac_browser_navigate",
            processIdentity: liveChromeProcess, dispatch: { true })
        let snapshotDenied = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: inputOnlyBrowserPolicy, browserKind: "chrome", tool: "mac_browser_snapshot",
            processIdentity: liveChromeProcess, dispatch: { true })
        let actionDenied = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
            state: inputOnlyBrowserPolicy, browserKind: "chrome", tool: "mac_browser_action",
            processIdentity: liveChromeProcess, dispatch: { true })
        check("background-only browser grant permits navigation but denies observation and snapshot-based action",
              navigationAllowed == true && snapshotDenied == nil && actionDenied == nil)

        func dispatchLegacyBrowserUpgrade(
            browserKind: String,
            tool: String,
            resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
            loadCurrentPolicy: () -> AppAccessPolicyStoreState,
            dispatch: () -> String
        ) -> String? {
            AppAccessPolicyEnforcement.dispatchBrowserRequestAfterLegacyEntryWithFreshPolicy(
                entryState: .legacy, browserKind: browserKind, tool: tool,
                resolveCurrentIdentity: resolveCurrentIdentity,
                loadCurrentPolicy: loadCurrentPolicy,
                dispatch: dispatch)
        }

        var legacyUpgradeCompatibility = true
        var legacyUpgradeManagedAllow = true
        var legacyUpgradeIdentityDenial = true
        var legacyUpgradeUnavailableDenial = true
        var legacyUpgradeGrantDenial = true
        for (browserKind, bundleIdentifier, processPID, exactIdentity) in observationBrowserCases {
            for route in browserRoutes {
                var policyReads = 0
                var identityLookups = 0
                var dispatches = 0
                let legacyResult = dispatchLegacyBrowserUpgrade(
                    browserKind: browserKind, tool: route,
                    resolveCurrentIdentity: { identityLookups += 1; return exactIdentity },
                    loadCurrentPolicy: { policyReads += 1; return .legacy },
                    dispatch: { dispatches += 1; return "dispatched" })
                legacyUpgradeCompatibility = legacyUpgradeCompatibility &&
                    legacyResult == "dispatched" && policyReads == 1 && identityLookups == 0 && dispatches == 1

                policyReads = 0
                identityLookups = 0
                dispatches = 0
                var managedReads = 0
                let managedAllowResult = dispatchLegacyBrowserUpgrade(
                    browserKind: browserKind, tool: route,
                    resolveCurrentIdentity: { identityLookups += 1; return exactIdentity },
                    loadCurrentPolicy: {
                        policyReads += 1
                        managedReads += 1
                        return browserManaged
                    },
                    dispatch: { dispatches += 1; return "dispatched" })
                legacyUpgradeManagedAllow = legacyUpgradeManagedAllow &&
                    managedAllowResult == "dispatched" && policyReads == 2 && identityLookups == 2 &&
                    managedReads == 2 && dispatches == 1

                let wrongBundle = browserKind == "chrome" ? "org.mozilla.firefox" : "com.google.Chrome"
                let wrongIdentities: [(String, BrowserProcessIdentityResolution?, BrowserProcessIdentityResolution?)] = [
                    ("resolver unavailable", .unavailable, .unavailable),
                    ("missing", .missing, .missing),
                    ("ambiguous", .ambiguous, .ambiguous),
                    ("weak", .identified(bundleIdentifier: bundleIdentifier, isRunning: true),
                     .identified(bundleIdentifier: bundleIdentifier, isRunning: true)),
                    ("bundle", .identifiedProcess(bundleIdentifier: wrongBundle, pid: processPID,
                                                   processStartSeconds: processStartSeconds,
                                                   processStartMicroseconds: processStartMicroseconds,
                                                   isRunning: true),
                     .identifiedProcess(bundleIdentifier: wrongBundle, pid: processPID,
                                        processStartSeconds: processStartSeconds,
                                        processStartMicroseconds: processStartMicroseconds,
                                        isRunning: true)),
                    ("reused process", exactIdentity,
                     .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID,
                                        processStartSeconds: processStartSeconds + 1,
                                        processStartMicroseconds: processStartMicroseconds,
                                        isRunning: true)),
                    ("changed PID", exactIdentity,
                     .identifiedProcess(bundleIdentifier: bundleIdentifier, pid: processPID + 1,
                                        processStartSeconds: processStartSeconds,
                                        processStartMicroseconds: processStartMicroseconds,
                                        isRunning: true))
                ]
                for (_, firstIdentity, secondIdentity) in wrongIdentities {
                    policyReads = 0
                    identityLookups = 0
                    dispatches = 0
                    var identityIndex = 0
                    let denied = dispatchLegacyBrowserUpgrade(
                        browserKind: browserKind, tool: route,
                        resolveCurrentIdentity: {
                            defer { identityIndex += 1; identityLookups += 1 }
                            return identityIndex == 0 ? firstIdentity : secondIdentity
                        },
                        loadCurrentPolicy: { policyReads += 1; return browserManaged },
                        dispatch: { dispatches += 1; return "dispatched" })
                    legacyUpgradeIdentityDenial = legacyUpgradeIdentityDenial && denied == nil &&
                        policyReads == 2 && identityLookups == 2 && dispatches == 0
                }

                policyReads = 0
                identityLookups = 0
                dispatches = 0
                let unavailableInitial = dispatchLegacyBrowserUpgrade(
                    browserKind: browserKind, tool: route,
                    resolveCurrentIdentity: { identityLookups += 1; return exactIdentity },
                    loadCurrentPolicy: { policyReads += 1; return .unavailable },
                    dispatch: { dispatches += 1; return "dispatched" })
                legacyUpgradeUnavailableDenial = legacyUpgradeUnavailableDenial &&
                    unavailableInitial == nil && policyReads == 1 && identityLookups == 0 && dispatches == 0

                policyReads = 0
                identityLookups = 0
                dispatches = 0
                let unavailableLatest = dispatchLegacyBrowserUpgrade(
                    browserKind: browserKind, tool: route,
                    resolveCurrentIdentity: { identityLookups += 1; return exactIdentity },
                    loadCurrentPolicy: {
                        policyReads += 1
                        return policyReads == 1 ? browserManaged : .unavailable
                    },
                    dispatch: { dispatches += 1; return "dispatched" })
                legacyUpgradeUnavailableDenial = legacyUpgradeUnavailableDenial &&
                    unavailableLatest == nil && policyReads == 2 && identityLookups == 2 && dispatches == 0

                let operations = AppAccessPolicyEnforcement.requiredBrowserOperations(tool: route) ?? []
                guard let deniedOperation = operations.last else {
                    legacyUpgradeGrantDenial = false
                    continue
                }
                let routeRevokedPolicy = AppAccessPolicyStoreState.managed(
                    try AppAccessPolicyEditor.updating(policy: browserPolicy,
                                                       bundleIdentifier: bundleIdentifier,
                                                       operation: deniedOperation, allowed: false))
                policyReads = 0
                identityLookups = 0
                dispatches = 0
                let routeRevoked = dispatchLegacyBrowserUpgrade(
                    browserKind: browserKind, tool: route,
                    resolveCurrentIdentity: { identityLookups += 1; return exactIdentity },
                    loadCurrentPolicy: { policyReads += 1; return routeRevokedPolicy },
                    dispatch: { dispatches += 1; return "dispatched" })
                legacyUpgradeGrantDenial = legacyUpgradeGrantDenial && routeRevoked == nil &&
                    policyReads == 2 && identityLookups == 2 && dispatches == 0
            }
        }
        check("legacy Chrome/Firefox requests keep legacy compatibility without process lookup across all six tools",
              legacyUpgradeCompatibility)
        check("legacy Chrome/Firefox requests upgrade to managed only with a stable exact identity and route grant",
              legacyUpgradeManagedAllow)
        check("legacy Chrome/Firefox managed upgrades deny unavailable, missing, ambiguous, weak, wrong-bundle, reused, or changed-PID identities",
              legacyUpgradeIdentityDenial)
        check("legacy Chrome/Firefox requests deny unavailable entry or refreshed policies before bridge dispatch",
              legacyUpgradeUnavailableDenial)
        check("legacy Chrome/Firefox managed upgrades deny each tool's revoked route grant before dispatch",
              legacyUpgradeGrantDenial)

        var safariUpgradePolicyLoads = 0
        var safariUpgradeIdentityLookups = 0
        var safariUpgradeDispatches = 0
        let safariLegacyUpgrade = AppAccessPolicyEnforcement.dispatchBrowserRequestAfterLegacyEntryWithFreshPolicy(
            entryState: .legacy, browserKind: "safari", tool: "mac_browser_action",
            resolveCurrentIdentity: { safariUpgradeIdentityLookups += 1; return nil },
            loadCurrentPolicy: { safariUpgradePolicyLoads += 1; return browserManaged },
            dispatch: { safariUpgradeDispatches += 1; return "dispatched" })
        check("legacy-entry upgrade helper excludes Safari without reading policy or resolving identity",
              safariLegacyUpgrade == nil && safariUpgradePolicyLoads == 0 &&
                safariUpgradeIdentityLookups == 0 && safariUpgradeDispatches == 0)

        var legacyBrowserDispatches = 0
        var legacyBrowserRoutesDispatched = true
        for route in browserRoutes {
            let result = AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed(
                state: .legacy, browserKind: "chrome", tool: route,
                processIdentity: .ambiguous, dispatch: {
                    legacyBrowserDispatches += 1
                    return "dispatched"
                })
            legacyBrowserRoutesDispatched = legacyBrowserRoutesDispatched && result == "dispatched"
        }
        check("legacy mode preserves browser dispatch without requiring process identity lookup",
              legacyBrowserRoutesDispatched && legacyBrowserDispatches == browserRoutes.count)

        if failures > 0 {
            fputs("\(failures) app access policy enforcement checks failed\n", stderr)
            exit(1)
        }
        print("All app access policy enforcement checks passed")
    }
}
