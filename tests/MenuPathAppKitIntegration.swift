import AppKit
import Foundation

/// A local AppKit-shaped reader for the AX roles that MenuPathResolver expects.
/// It reads only an in-memory NSMenu tree and never creates or shows a window.
private enum AppKitMenuNode {
    case menu(NSMenu)
    case item(NSMenuItem)

    var object: AnyObject {
        switch self {
        case .menu(let menu): return menu
        case .item(let item): return item
        }
    }
}

private struct AppKitMenuPathReader: MenuPathNodeReader {
    typealias Node = AppKitMenuNode
    typealias Identity = ObjectIdentifier

    private let fixture: AppKitMenuFixture
    private let menuBarItemIdentities: Set<ObjectIdentifier>
    private let hideCollapsedSubmenus: Bool
    private let flattenSubmenuItems: Bool

    init(fixture: AppKitMenuFixture,
         hideCollapsedSubmenus: Bool = false,
         flattenSubmenuItems: Bool = false) {
        self.fixture = fixture
        self.menuBarItemIdentities = Set(fixture.menuBar.items.map(ObjectIdentifier.init))
        self.hideCollapsedSubmenus = hideCollapsedSubmenus
        self.flattenSubmenuItems = flattenSubmenuItems
    }

    func role(for identity: ObjectIdentifier) -> String? {
        guard fixture.item(for: identity) != nil else { return nil }
        return menuBarItemIdentities.contains(identity) ? "AXMenuBarItem" : "AXMenuItem"
    }

    func identity(of node: AppKitMenuNode, context: MenuPathReadContext) throws -> ObjectIdentifier {
        try context.checkActive()
        return ObjectIdentifier(node.object)
    }

    func role(of node: AppKitMenuNode, context: MenuPathReadContext) throws -> MenuPathRoleRead {
        try context.checkActive()
        switch node {
        case .menu(let menu):
            return .value(menu === fixture.menuBar ? "AXMenuBar" : "AXMenu")
        case .item(let item):
            let role = menuBarItemIdentities.contains(ObjectIdentifier(item)) ? "AXMenuBarItem" : "AXMenuItem"
            return .value(role)
        }
    }

    func label(of node: AppKitMenuNode, context: MenuPathReadContext) throws -> MenuPathLabelRead {
        try context.checkActive()
        switch node {
        case .menu(let menu): return .value(menu.title)
        case .item(let item): return .value(item.title)
        }
    }

    func children(of node: AppKitMenuNode,
                  maximumCount: Int,
                  context: MenuPathReadContext) throws -> MenuPathChildrenRead<AppKitMenuNode> {
        try context.checkActive()
        switch node {
        case .menu(let menu):
            let items = menu.items
            guard items.count <= maximumCount else {
                return .exceededLimit(observedAtLeast: items.count)
            }
            if hideCollapsedSubmenus,
               menu !== fixture.menuBar,
               !fixture.actions.expandedSubmenuIdentities.contains(ObjectIdentifier(menu)) {
                return .complete([])
            }
            return .complete(items.map { .item($0) })
        case .item(let item):
            guard let submenu = item.submenu else { return .complete([]) }
            if flattenSubmenuItems {
                if hideCollapsedSubmenus,
                   !fixture.actions.expandedSubmenuIdentities.contains(ObjectIdentifier(submenu)) {
                    return .complete([])
                }
                let items = submenu.items
                guard items.count <= maximumCount else {
                    return .exceededLimit(observedAtLeast: items.count)
                }
                return .complete(items.map { .item($0) })
            }
            return .complete([.menu(submenu)])
        }
    }
}

private final class AppKitMenuActionRecorder: NSObject {
    private(set) var attempts: [ObjectIdentifier] = []
    private(set) var acknowledgements: [ObjectIdentifier] = []
    private(set) var effects: [ObjectIdentifier: Int] = [:]
    private(set) var expandedSubmenuIdentities: Set<ObjectIdentifier> = []

    func install(on item: NSMenuItem) {
        item.target = self
        item.action = #selector(recordAction(_:))
    }

    @discardableResult
    func dispatch(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return false }
        let identity = ObjectIdentifier(item)
        attempts.append(identity)
        let accepted = NSApplication.shared.sendAction(action, to: item.target, from: item)
        if accepted { acknowledgements.append(identity) }
        return accepted
    }

    @objc private func recordAction(_ item: NSMenuItem) {
        effects[ObjectIdentifier(item), default: 0] += 1
        if let submenu = item.submenu {
            expandedSubmenuIdentities.insert(ObjectIdentifier(submenu))
        }
    }
}

private final class AppKitMenuFixture {
    let menuBar: NSMenu
    let fileItem: NSMenuItem
    let exportItem: NSMenuItem
    let moreItem: NSMenuItem
    let recentItem: NSMenuItem
    let actions: AppKitMenuActionRecorder
    let duplicateExportItem: NSMenuItem?
    private let itemsByIdentity: [ObjectIdentifier: NSMenuItem]

    init(includeDuplicateExport: Bool = false) {
        let menuBar = NSMenu(title: "Synthetic Main Menu")
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: "File")
        let exportItem = NSMenuItem(title: "Export", action: nil, keyEquivalent: "")
        let duplicateExportItem = includeDuplicateExport
            ? NSMenuItem(title: "Export", action: nil, keyEquivalent: "")
            : nil
        let moreItem = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
        let moreMenu = NSMenu(title: "More")
        let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        let actions = AppKitMenuActionRecorder()

        fileItem.submenu = fileMenu
        moreItem.submenu = moreMenu
        menuBar.addItem(fileItem)
        fileMenu.addItem(exportItem)
        if let duplicateExportItem { fileMenu.addItem(duplicateExportItem) }
        fileMenu.addItem(moreItem)
        moreMenu.addItem(recentItem)
        var allItems = [fileItem, exportItem, moreItem, recentItem]
        if let duplicateExportItem { allItems.append(duplicateExportItem) }
        for item in allItems {
            actions.install(on: item)
        }

        self.menuBar = menuBar
        self.fileItem = fileItem
        self.exportItem = exportItem
        self.moreItem = moreItem
        self.recentItem = recentItem
        self.actions = actions
        self.duplicateExportItem = duplicateExportItem
        self.itemsByIdentity = Dictionary(uniqueKeysWithValues: allItems
            .map { (ObjectIdentifier($0), $0) })
    }

    func item(for identity: ObjectIdentifier) -> NSMenuItem? {
        itemsByIdentity[identity]
    }
}

@main
private struct MenuPathAppKitIntegration {
    static func main() throws {
        try testMenuPathResolverAgainstInMemoryAppKitMenus()
        try testAmbiguousAppKitPathFailsWithoutAction()
        try testMenuPathResolverAgainstFlattenedAppKitSubmenuItems()
        try testSubmenuOpeningDispatchesOnlySelectedIntermediateItems()
        try testSubmenuOpeningWithDirectAppKitMenuItems()
        try testLeafAttemptAcknowledgementAndUnknownOutcomeHaveOneEffect()
        try testMenuVisualFallbackPolicyIsBounded()
        print("MenuPathAppKitIntegration passed: exact in-memory NSMenu paths and production result mapping, ambiguous-path refusal, wrapped and direct submenu items, collapsed-to-expanded direct children, read-only default, selected intermediate dispatch, selected leaf dispatch, one-effect unknown outcome, and bounded zero-attempt visual fallback were verified. No AX/MCP handler, Accessibility API, GUI, or real app was used.")
    }

    private static func testMenuPathResolverAgainstInMemoryAppKitMenus() throws {
        let fixture = AppKitMenuFixture()
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(fixture: fixture)
        let resolver = MenuPathResolver()

        let exportResult = resolver.resolve(["File", "Export"], from: root, using: reader)
        guard case .success(let exportPath) = exportResult,
              exportPath.steps.map(\.component) == ["File", "Export"],
              exportPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem"],
              exportPath.identities == [ObjectIdentifier(fixture.fileItem), ObjectIdentifier(fixture.exportItem)],
              let exportTarget = exportPath.target,
              case .item(let matchedExport) = exportTarget,
              matchedExport === fixture.exportItem else {
            throw FixtureFailure("The AppKit File → Export menu path did not resolve to the exact NSMenuItem leaf.")
        }

        let mappedExportPath = try MenuPathToolResultMapping.path(from: exportPath) { step in
            "fixture-ref-\(step.component)"
        }
        let readOnlySummary = MenuPathToolResultMapping.summary(
            for: mappedExportPath,
            snapshot: "synthetic-appkit-snapshot")
        guard let summaryPath = readOnlySummary["path"] as? [[String: String]],
              summaryPath == [
                ["component": "File", "role": "AXMenuBarItem", "ref": "fixture-ref-File"],
                ["component": "Export", "role": "AXMenuItem", "ref": "fixture-ref-Export"]
              ],
              readOnlySummary["complete"] as? Bool == true,
              readOnlySummary["target_ref"] as? String == "fixture-ref-Export",
              readOnlySummary["target_role"] as? String == "AXMenuItem",
              readOnlySummary["open_submenus"] as? Bool == false,
              readOnlySummary["press_target"] as? Bool == false,
              readOnlySummary["submenu_press_attempts"] as? [String] == [],
              readOnlySummary["submenu_press_acknowledged"] as? [String] == [],
              readOnlySummary["target_press_attempted"] as? Bool == false,
              readOnlySummary["target_press_acknowledged"] as? Bool == false,
              readOnlySummary["final_leaf_activated"] as? Bool == false,
              (readOnlySummary["message"] as? String)?.contains("No menu was opened or clicked.") == true else {
            throw FixtureFailure("The production resolver-to-result mapping changed the exact path or read-only summary contract.")
        }

        let nestedResult = resolver.resolve(["File", "More", "Recent"], from: root, using: reader)
        guard case .success(let nestedPath) = nestedResult,
              nestedPath.steps.map(\.component) == ["File", "More", "Recent"],
              nestedPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem", "AXMenuItem"],
              nestedPath.identities == [ObjectIdentifier(fixture.fileItem),
                                        ObjectIdentifier(fixture.moreItem),
                                        ObjectIdentifier(fixture.recentItem)],
              let nestedTarget = nestedPath.target,
              case .item(let matchedRecent) = nestedTarget,
              matchedRecent === fixture.recentItem else {
            throw FixtureFailure("The AppKit nested File → More → Recent path did not resolve to the exact NSMenuItem leaf.")
        }

        let missingResult = resolver.resolve(["File", "Missing"], from: root, using: reader)
        guard case .failure(let missingFailure) = missingResult,
              missingFailure.issue == .noMatch,
              missingFailure.resolvedPrefix.map(\.component) == ["File"] else {
            throw FixtureFailure("An absent AppKit menu item did not fail closed at the resolved File prefix.")
        }
        guard fixture.actions.attempts.isEmpty,
              fixture.actions.acknowledgements.isEmpty,
              fixture.actions.effects.isEmpty else {
            throw FixtureFailure("Read-only menu resolution unexpectedly dispatched an AppKit target/action.")
        }
    }

    private static func testAmbiguousAppKitPathFailsWithoutAction() throws {
        let fixture = AppKitMenuFixture(includeDuplicateExport: true)
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(fixture: fixture)
        let result = MenuPathResolver().resolve(["File", "Export"], from: root, using: reader)
        guard case .failure(let failure) = result,
              failure.issue == .ambiguousMatch(count: 2),
              failure.resolvedPrefix.map(\.component) == ["File"],
              fixture.actions.attempts.isEmpty,
              fixture.actions.acknowledgements.isEmpty,
              fixture.actions.effects.isEmpty else {
            throw FixtureFailure("Duplicate AppKit Export labels did not fail as ambiguous without any target/action effect.")
        }
    }

    private static func testMenuPathResolverAgainstFlattenedAppKitSubmenuItems() throws {
        let fixture = AppKitMenuFixture()
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(fixture: fixture, flattenSubmenuItems: true)
        let resolver = MenuPathResolver()

        let result = resolver.resolve(["File", "Export"], from: root, using: reader)
        guard case .success(let path) = result,
              path.steps.map(\.component) == ["File", "Export"],
              path.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem"],
              path.identities == [ObjectIdentifier(fixture.fileItem), ObjectIdentifier(fixture.exportItem)],
              let target = path.target,
              case .item(let exportItem) = target,
              ObjectIdentifier(exportItem) == ObjectIdentifier(fixture.exportItem) else {
            throw FixtureFailure("The flattened AppKit File → Export path did not resolve to the exact NSMenuItem leaf.")
        }
        guard fixture.actions.attempts.isEmpty,
              fixture.actions.acknowledgements.isEmpty,
              fixture.actions.effects.isEmpty else {
            throw FixtureFailure("Flattened AppKit menu resolution unexpectedly dispatched an NSMenuItem target/action.")
        }
    }

    private static func testSubmenuOpeningDispatchesOnlySelectedIntermediateItems() throws {
        let fixture = AppKitMenuFixture()
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(fixture: fixture, hideCollapsedSubmenus: true)
        let resolver = MenuPathResolver()
        let result = try MenuPathSubmenuOpener().open(
            ["File", "More", "Recent"],
            resolvePrefix: { prefix in
                let resolved = resolver.resolve(prefix, from: root, using: reader)
                switch resolved {
                case .success(let path):
                    return .resolved(zip(path.steps, path.identities).map { step, identity in
                        MenuPathResolvedPrefixComponent(component: step.component,
                                                        identity: identity,
                                                        role: step.role)
                    })
                case .failure(let failure) where failure.issue == .noMatch:
                    let prefix = failure.resolvedPrefix.compactMap { entry -> MenuPathResolvedPrefixComponent<ObjectIdentifier>? in
                        guard let role = reader.role(for: entry.identity) else { return nil }
                        return MenuPathResolvedPrefixComponent(component: entry.component,
                                                               identity: entry.identity,
                                                               role: role)
                    }
                    guard prefix.count == failure.resolvedPrefix.count else {
                        throw FixtureFailure("The AppKit submenu fixture lost an identity from a resolved prefix.")
                    }
                    return .missing(stepIndex: failure.stepIndex, resolvedPrefix: prefix)
                case .failure(let failure):
                    throw FixtureFailure("The AppKit submenu fixture failed to resolve a prefix: \(failure.issue).")
                }
            },
            canOpen: { identity in
                guard let item = fixture.item(for: identity), let submenu = item.submenu else { return false }
                return item.action != nil
                    && !fixture.actions.expandedSubmenuIdentities.contains(ObjectIdentifier(submenu))
            },
            press: { identity in
                guard let item = fixture.item(for: identity), fixture.actions.dispatch(item) else {
                    throw FixtureFailure("The selected AppKit submenu parent did not accept its synthetic action.")
                }
            }
        )

        let expected = [ObjectIdentifier(fixture.fileItem), ObjectIdentifier(fixture.moreItem)]
        guard case .success(let resolvedPath) = resolver.resolve(
            ["File", "More", "Recent"], from: root, using: reader) else {
            throw FixtureFailure("The expanded AppKit menu path did not resolve for production summary mapping.")
        }
        let mappedPath = try MenuPathToolResultMapping.path(from: resolvedPath) { step in
            "fixture-ref-\(step.component)"
        }
        let attemptedComponents = result.pressAttempts.compactMap { fixture.item(for: $0)?.title }
        let acknowledgedComponents = fixture.actions.acknowledgements.compactMap { fixture.item(for: $0)?.title }
        let submenuSummary = MenuPathToolResultMapping.summary(
            for: mappedPath,
            snapshot: "synthetic-appkit-snapshot",
            openSubmenus: true,
            submenuPressAttempts: attemptedComponents,
            submenuPressAcknowledged: acknowledgedComponents)
        guard result.pressAttempts == expected,
              result.finalIdentities == [ObjectIdentifier(fixture.fileItem),
                                         ObjectIdentifier(fixture.moreItem),
                                         ObjectIdentifier(fixture.recentItem)],
              fixture.actions.attempts == expected,
              fixture.actions.acknowledgements == expected,
              fixture.actions.effects == [ObjectIdentifier(fixture.fileItem): 1,
                                          ObjectIdentifier(fixture.moreItem): 1],
              submenuSummary["open_submenus"] as? Bool == true,
              submenuSummary["press_target"] as? Bool == false,
              submenuSummary["submenu_press_attempts"] as? [String] == ["File", "More"],
              submenuSummary["submenu_press_acknowledged"] as? [String] == ["File", "More"],
              submenuSummary["target_press_attempted"] as? Bool == false,
              submenuSummary["target_press_acknowledged"] as? Bool == false,
              submenuSummary["final_leaf_activated"] as? Bool == false else {
            throw FixtureFailure("Opening File → More → Recent did not dispatch exactly the selected intermediate items.")
        }
    }

    private static func testSubmenuOpeningWithDirectAppKitMenuItems() throws {
        let fixture = AppKitMenuFixture()
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(fixture: fixture,
                                          hideCollapsedSubmenus: true,
                                          flattenSubmenuItems: true)
        let resolver = MenuPathResolver()
        let path = ["File", "More", "Recent"]

        let initiallyHidden = resolver.resolve(path, from: root, using: reader)
        guard case .failure(let initialFailure) = initiallyHidden,
              initialFailure.issue == .noMatch,
              initialFailure.resolvedPrefix.map(\.component) == ["File"],
              initialFailure.resolvedPrefix.map(\.identity) == [ObjectIdentifier(fixture.fileItem)],
              fixture.actions.attempts.isEmpty,
              fixture.actions.acknowledgements.isEmpty,
              fixture.actions.effects.isEmpty else {
            throw FixtureFailure("The direct AppKit submenu path was visible before its parent menu item opened.")
        }

        func resolvePrefix(_ prefix: [String]) throws -> MenuPathPrefixState<ObjectIdentifier> {
            let resolved = resolver.resolve(prefix, from: root, using: reader)
            switch resolved {
            case .success(let resolvedPath):
                return .resolved(zip(resolvedPath.steps, resolvedPath.identities).map { step, identity in
                    MenuPathResolvedPrefixComponent(component: step.component,
                                                    identity: identity,
                                                    role: step.role)
                })
            case .failure(let failure) where failure.issue == .noMatch:
                let resolvedPrefix = failure.resolvedPrefix.compactMap { entry -> MenuPathResolvedPrefixComponent<ObjectIdentifier>? in
                    guard let role = reader.role(for: entry.identity) else { return nil }
                    return MenuPathResolvedPrefixComponent(component: entry.component,
                                                           identity: entry.identity,
                                                           role: role)
                }
                guard resolvedPrefix.count == failure.resolvedPrefix.count else {
                    throw FixtureFailure("The direct AppKit submenu fixture lost an identity from a resolved prefix.")
                }
                return .missing(stepIndex: failure.stepIndex, resolvedPrefix: resolvedPrefix)
            case .failure(let failure):
                throw FixtureFailure("The direct AppKit submenu fixture failed to resolve a prefix: \(failure.issue).")
            }
        }

        var observedAfterExpansion: [[String]] = []
        let result = try MenuPathSubmenuOpener().open(
            path,
            resolvePrefix: resolvePrefix,
            canOpen: { identity in
                guard let item = fixture.item(for: identity), let submenu = item.submenu else { return false }
                return item.action != nil
                    && !fixture.actions.expandedSubmenuIdentities.contains(ObjectIdentifier(submenu))
            },
            press: { identity in
                guard let item = fixture.item(for: identity), fixture.actions.dispatch(item) else {
                    throw FixtureFailure("The selected direct AppKit submenu parent did not accept its synthetic action.")
                }

                let expandedPath = resolver.resolve(path, from: root, using: reader)
                switch (item, expandedPath) {
                case (fixture.fileItem, .failure(let failure))
                    where failure.issue == .noMatch
                        && failure.resolvedPrefix.map(\.component) == ["File", "More"]
                        && failure.resolvedPrefix.map(\.identity) == [ObjectIdentifier(fixture.fileItem),
                                                                        ObjectIdentifier(fixture.moreItem)]:
                    observedAfterExpansion.append(failure.resolvedPrefix.map(\.component))
                case (fixture.moreItem, .success(let expanded))
                    where expanded.steps.map(\.component) == path
                        && expanded.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem", "AXMenuItem"]
                        && expanded.identities == [ObjectIdentifier(fixture.fileItem),
                                                    ObjectIdentifier(fixture.moreItem),
                                                    ObjectIdentifier(fixture.recentItem)]
                        && expanded.target.map({
                            if case .item(let target) = $0 { return target === fixture.recentItem }
                            return false
                        }) == true:
                    observedAfterExpansion.append(expanded.steps.map(\.component))
                default:
                    throw FixtureFailure("Opening a direct AppKit submenu did not expose exactly the next expected path prefix.")
                }
            }
        )

        let expectedAttempts = [ObjectIdentifier(fixture.fileItem), ObjectIdentifier(fixture.moreItem)]
        guard observedAfterExpansion == [["File", "More"], path],
              result.pressAttempts == expectedAttempts,
              result.finalIdentities == [ObjectIdentifier(fixture.fileItem),
                                         ObjectIdentifier(fixture.moreItem),
                                         ObjectIdentifier(fixture.recentItem)],
              fixture.actions.attempts == expectedAttempts,
              fixture.actions.acknowledgements == expectedAttempts,
              fixture.actions.effects == [ObjectIdentifier(fixture.fileItem): 1,
                                           ObjectIdentifier(fixture.moreItem): 1] else {
            throw FixtureFailure("The direct AppKit path did not open only File and More before resolving the exact Recent leaf.")
        }
    }

    private static func testLeafAttemptAcknowledgementAndUnknownOutcomeHaveOneEffect() throws {
        let fixture = AppKitMenuFixture()
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(fixture: fixture)
        let resolver = MenuPathResolver()
        let result = resolver.resolve(["File", "Export"], from: root, using: reader)
        let moreResult = resolver.resolve(["File", "More"], from: root, using: reader)
        guard case .success(let path) = result,
              path.steps.map(\.component) == ["File", "Export"],
              path.steps.last?.role == "AXMenuItem",
              let target = path.target,
              case .item(let leaf) = target,
              leaf === fixture.exportItem else {
            throw FixtureFailure("The exact File → Export AppKit leaf did not resolve for the synthetic selected-leaf case.")
        }
        guard case .success(let morePath) = moreResult,
              morePath.steps.map(\.component) == ["File", "More"],
              morePath.steps.last?.role == "AXMenuItem",
              let moreTarget = morePath.target,
              case .item(let moreItem) = moreTarget,
              moreItem === fixture.moreItem else {
            throw FixtureFailure("The exact File → More AppKit submenu item did not resolve.")
        }

        let exportChildren = try observedChildRoles(of: leaf, using: reader)
        let moreChildren = try observedChildRoles(of: moreItem, using: reader)
        let exportEligible = MenuPathTargetPressPolicy.isEligible(
            role: path.steps.last?.role ?? "",
            childrenComplete: exportChildren.complete,
            childRoles: exportChildren.roles,
            pressActionAvailable: leaf.action != nil)
        let moreEligible = MenuPathTargetPressPolicy.isEligible(
            role: morePath.steps.last?.role ?? "",
            childrenComplete: moreChildren.complete,
            childRoles: moreChildren.roles,
            pressActionAvailable: moreItem.action != nil)
        guard exportChildren.complete,
              exportChildren.roles == [],
              moreChildren.complete,
              moreChildren.roles == ["AXMenu"],
              exportEligible,
              !moreEligible else {
            throw FixtureFailure("Target press eligibility did not use the AppKit fixture's observed Export and More child roles.")
        }

        var evidence = MenuPathTargetPressEvidence()
        evidence.willSend()
        let acknowledged = fixture.actions.dispatch(leaf)
        evidence.actionReturned(success: acknowledged)

        // The harness records one synthetic receiver effect, but the product-side
        // receiver confirmation is intentionally absent and must remain unknown.
        let receiverEffectCount = fixture.actions.effects[ObjectIdentifier(fixture.exportItem)] ?? 0
        let productReceiverConfirmation: Bool? = nil
        let outcomeUnknown = productReceiverConfirmation == nil
        let mappedPath = try MenuPathToolResultMapping.path(from: path) { step in
            "fixture-ref-\(step.component)"
        }
        let leafSummary = MenuPathToolResultMapping.summary(
            for: mappedPath,
            snapshot: "synthetic-appkit-snapshot",
            pressTarget: true,
            targetPressEvidence: evidence)
        guard evidence.attempted,
              evidence.acknowledged,
              outcomeUnknown,
              receiverEffectCount == 1,
              fixture.actions.attempts == [ObjectIdentifier(fixture.exportItem)],
              fixture.actions.acknowledgements == [ObjectIdentifier(fixture.exportItem)],
              fixture.actions.effects == [ObjectIdentifier(fixture.exportItem): 1],
              leafSummary["press_target"] as? Bool == true,
              leafSummary["open_submenus"] as? Bool == false,
              leafSummary["target_press_attempted"] as? Bool == true,
              leafSummary["target_press_acknowledged"] as? Bool == true,
              leafSummary["final_leaf_activated"] as? Bool == false,
              (leafSummary["message"] as? String)?.contains("application effect is unverified") == true else {
            throw FixtureFailure("The selected Export leaf did not preserve one attempt, one acknowledgement, and one unknown-outcome effect.")
        }
    }

    private static func testMenuVisualFallbackPolicyIsBounded() throws {
        let noMatchReason = MenuPathVisualFallbackPolicy.reason(for: .noMatch)
        func rejects(_ code: String,
                     _ reason: MenuPathVisualFallbackReason?,
                     submenuPressAttemptCount: Int,
                     targetPressAttempted: Bool) -> Bool {
            if case .none = MenuPathVisualFallbackPolicy.errorDetails(
                code: code, reason: reason,
                submenuPressAttemptCount: submenuPressAttemptCount,
                targetPressAttempted: targetPressAttempted) {
                return true
            }
            return false
        }
        guard let eligible = MenuPathVisualFallbackPolicy.errorDetails(
            code: "ACTION_UNSUPPORTED",
            reason: noMatchReason,
            submenuPressAttemptCount: 0,
            targetPressAttempted: false),
              eligible["fallback"] as? String == "computer_use_visual",
              let guidance = eligible["fallback_guidance"] as? String,
              guidance.contains("same app with background:true"),
              guidance.contains("not unambiguously visible, stop without input"),
              guidance.contains("explicit caller authorization"),
              guidance.contains("open_submenus:true alone never authorizes the final target"),
              guidance.contains("one action per fresh screenshot_id"),
              guidance.contains("inspect only; never retry it") else {
            throw FixtureFailure("An unsupported exact-path resolution did not produce the fixed safe visual handoff guidance.")
        }

        guard MenuPathVisualFallbackPolicy.reason(for: .childrenIncomplete) != nil,
              MenuPathVisualFallbackPolicy.reason(for: .ambiguousMatch(count: 2)) != nil,
              MenuPathVisualFallbackPolicy.reason(for: .parentNotOpenable(stepIndex: 0)) == .unsupportedSubmenuStructure,
              MenuPathAXMenuBarFallbackPolicy.reason(for: .noValue, stage: "menu_bar") == .unsupportedMenuStructure,
              MenuPathAXMenuBarFallbackPolicy.reason(for: .attributeUnsupported, stage: "menu_bar") == .unsupportedMenuStructure,
              MenuPathAXMenuBarFallbackPolicy.reason(for: .noValue, stage: "snapshot_check") == nil,
              MenuPathVisualFallbackPolicy.reason(for: .cancelled) == nil,
              MenuPathVisualFallbackPolicy.reason(for: .timedOut) == nil,
              MenuPathVisualFallbackPolicy.reason(for: .duplicateIdentity) == nil,
              rejects("STALE_REF", noMatchReason,
                      submenuPressAttemptCount: 0, targetPressAttempted: false),
              rejects("ACTION_UNSUPPORTED", noMatchReason,
                      submenuPressAttemptCount: 1, targetPressAttempted: false),
              rejects("ACTION_UNSUPPORTED", noMatchReason,
                      submenuPressAttemptCount: 0, targetPressAttempted: true),
              rejects("ACTION_UNSUPPORTED", nil,
                      submenuPressAttemptCount: 0, targetPressAttempted: false) else {
            throw FixtureFailure("The visual fallback policy accepted a non-structural, stale, timed-out, cancelled, or attempted-press failure.")
        }
    }

    private static func observedChildRoles(of item: NSMenuItem,
                                           using reader: AppKitMenuPathReader) throws -> (complete: Bool, roles: [String]?) {
        let context = MenuPathReadContext(check: {}, remaining: { UInt64.max })
        switch try reader.children(of: .item(item),
                                   maximumCount: MenuPathLimits().maximumChildrenPerNode,
                                   context: context) {
        case .complete(let children):
            var roles: [String] = []
            for child in children {
                switch try reader.role(of: child, context: context) {
                case .value(let role?):
                    roles.append(role)
                case .value(nil), .unavailable:
                    return (true, nil)
                }
            }
            return (true, roles)
        case .incomplete, .exceededLimit:
            return (false, nil)
        }
    }
}

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
