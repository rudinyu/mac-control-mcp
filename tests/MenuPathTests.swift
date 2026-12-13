import Foundation

private enum FakeReadError: Error {
    case failed
}

private enum FakeRoleState {
    case value(String?)
    case unavailable
    case fail
}

private enum FakeLabelState {
    case value(String?)
    case unavailable
    case fail
}

private enum FakeChildrenState {
    case complete
    case incomplete
    case exceededLimit(Int)
    case fail
}

private final class FakeNode {
    let id: String
    var role: FakeRoleState
    var label: FakeLabelState
    var childState: FakeChildrenState = .complete
    var children: [FakeNode] = []
    var identityFails = false

    init(_ id: String, role: FakeRoleState = .value(nil), label: FakeLabelState = .value(nil)) {
        self.id = id
        self.role = role
        self.label = label
    }
}

private struct FakeReader: MenuPathNodeReader {
    var identityOverride: ((FakeNode, MenuPathReadContext) throws -> String)?
    var childrenOverride: ((FakeNode, Int, MenuPathReadContext) throws -> MenuPathChildrenRead<FakeNode>)?

    func identity(of node: FakeNode, context: MenuPathReadContext) throws -> String {
        try context.checkActive()
        if let identityOverride { return try identityOverride(node, context) }
        guard !node.identityFails else { throw FakeReadError.failed }
        return node.id
    }

    func role(of node: FakeNode, context: MenuPathReadContext) throws -> MenuPathRoleRead {
        try context.checkActive()
        switch node.role {
        case .value(let value): return .value(value)
        case .unavailable: return .unavailable
        case .fail: throw FakeReadError.failed
        }
    }

    func label(of node: FakeNode, context: MenuPathReadContext) throws -> MenuPathLabelRead {
        try context.checkActive()
        switch node.label {
        case .value(let value): return .value(value)
        case .unavailable: return .unavailable
        case .fail: throw FakeReadError.failed
        }
    }

    func children(of node: FakeNode,
                  maximumCount: Int,
                  context: MenuPathReadContext) throws -> MenuPathChildrenRead<FakeNode> {
        try context.checkActive()
        if let childrenOverride {
            return try childrenOverride(node, maximumCount, context)
        }
        switch node.childState {
        case .complete: return .complete(node.children)
        case .incomplete: return .incomplete
        case .exceededLimit(let observedAtLeast): return .exceededLimit(observedAtLeast: observedAtLeast)
        case .fail: throw FakeReadError.failed
        }
    }
}

@main
private struct MenuPathTests {
    static func main() throws {
        testResolvesRealAXMenuRoleShape()
        testHandlesDirectItemsWhenNoMenuContainerIsExposed()
        testDoesNotSearchArbitraryDescendants()
        testRejectsDuplicateLabelsAndRoleMismatch()
        testRejectsIncompleteChildrenAndUnreadableMetadata()
        testRejectsAmbiguousAndMixedMenuContainers()
        testEnforcesChildAndTotalNodeLimits()
        testDetectsCyclesAndRepeatedIdentities()
        testEnforcesPathDepth()
        testCancellationAndTimeoutFailClosed()
        testReaderFailuresRetainLocation()
        testInputValidationAndExactLabels()
        try testOpensIntermediateSubmenusAndStopsBeforeLeaf()
        try testDoesNotToggleAlreadyExposedMenus()
        try testRevalidatesParentAndNextPrefixImmediatelyBeforePress()
        testStopsAfterOneUnverifiedPress()
        testRefusesAnUnprovenSubmenuParent()
        testOnlyExplicitBooleanEnablesMutation()
        testMutationFlagRequiresAnActualBoolean()
        testTargetPressRequiresAnExactAXMenuItemLeaf()
        testTargetPressRequiresTheSameFreshPathSnapshotAndRef()
        testTargetPressEvidenceSeparatesAttemptAndAcknowledgement()
        testMenuMutationUnknownOutcomeIsNotWrappedTwice()
        testEitherExplicitMenuOptionEnablesMutationGate()
        print("Menu path tests passed")
    }

    /// Models AXMenuBar -> AXMenuBarItem -> AXMenu -> AXMenuItem, plus a nested submenu.
    private static func testResolvesRealAXMenuRoleShape() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        let fileMenu = FakeNode("file-menu", role: .value("AXMenu"), label: .value("ignored wrapper title"))
        let export = FakeNode("export", role: .value("AXMenuItem"), label: .value("Export"))
        let more = FakeNode("more", role: .value("AXMenuItem"), label: .value("More"))
        let moreMenu = FakeNode("more-menu", role: .value("AXMenu"))
        let recent = FakeNode("recent", role: .value("AXMenuItem"), label: .value("Recent"))
        root.children = [file]
        file.children = [fileMenu]
        fileMenu.children = [export, more]
        more.children = [moreMenu]
        moreMenu.children = [recent]

        let result = MenuPathResolver().resolve(["File", "Export"], from: root, using: FakeReader())
        guard case .success(let resolved) = result else {
            preconditionFailure("a unique path through the single AXMenu wrapper should resolve")
        }
        precondition(resolved.target === export)
        precondition(resolved.identities == ["file", "export"])
        precondition(resolved.steps.map(\.component) == ["File", "Export"])
        precondition(resolved.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem"])
        precondition(resolved.inspectedNodeCount == 4, "the transparent AXMenu node is inspected and counted")

        let nested = MenuPathResolver().resolve(["File", "More", "Recent"], from: root, using: FakeReader())
        guard case .success(let nestedPath) = nested else {
            preconditionFailure("each nested AXMenu wrapper should be traversed exactly once")
        }
        precondition(nestedPath.target === recent)
        precondition(nestedPath.identities == ["file", "more", "recent"])
    }

    private static func testHandlesDirectItemsWhenNoMenuContainerIsExposed() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        let open = FakeNode("open", role: .value("AXMenuItem"), label: .value("Open"))
        root.children = [file]
        file.children = [open]

        let result = MenuPathResolver().resolve(["File", "Open"], from: root, using: FakeReader())
        guard case .success(let resolved) = result else {
            preconditionFailure("an exposed direct AXMenuItem should resolve when no AXMenu wrapper exists")
        }
        precondition(resolved.target === open)

        let hiddenRoot = FakeNode("hidden-menubar", role: .value("AXMenuBar"))
        let hiddenFile = FakeNode("hidden-file", role: .value("AXMenuBarItem"), label: .value("File"))
        hiddenRoot.children = [hiddenFile]
        let failure = requireFailure(
            MenuPathResolver().resolve(["File", "Open"], from: hiddenRoot, using: FakeReader()),
            issue: .noMatch
        )
        precondition(failure.stepIndex == 1)
        precondition(failure.resolvedPrefix.map(\.component) == ["File"],
                     "an AX-unexposed submenu must not be treated as resolved")
    }

    private static func testDoesNotSearchArbitraryDescendants() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let group = FakeNode("group", role: .value("AXGroup"), label: .value("Save"))
        let deepItem = FakeNode("deep-item", role: .value("AXMenuBarItem"), label: .value("Save"))
        root.children = [group]
        group.children = [deepItem]

        let failure = requireFailure(MenuPathResolver().resolve(["Save"], from: root, using: FakeReader()),
                                     issue: .noMatch)
        precondition(failure.stepIndex == 0)
        precondition(failure.parentIdentity == "menubar")
        precondition(failure.inspectedNodeCount == 1)
    }

    private static func testRejectsDuplicateLabelsAndRoleMismatch() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        root.children = [FakeNode("open-1", role: .value("AXMenuBarItem"), label: .value("Open")),
                         FakeNode("open-2", role: .value("AXMenuBarItem"), label: .value("Open"))]
        let duplicate = requireFailure(MenuPathResolver().resolve(["Open"], from: root, using: FakeReader()),
                                       issue: .ambiguousMatch(count: 2))
        precondition(duplicate.implicatedIdentities == ["open-1", "open-2"])
        precondition(duplicate.resolvedPrefix.isEmpty)

        let wrongRoleRoot = FakeNode("wrong-role-menubar", role: .value("AXMenuBar"))
        wrongRoleRoot.children = [FakeNode("not-a-menu-item", role: .value("AXGroup"), label: .value("Open"))]
        _ = requireFailure(MenuPathResolver().resolve(["Open"], from: wrongRoleRoot, using: FakeReader()),
                           issue: .noMatch)

        _ = requireFailure(
            MenuPathResolver().resolve(["Open"], from: FakeNode("not-menubar", role: .value("AXApplication")),
                                       using: FakeReader()),
            issue: .invalidRootRole(actual: "AXApplication")
        )
    }

    private static func testRejectsIncompleteChildrenAndUnreadableMetadata() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        let menu = FakeNode("file-menu", role: .value("AXMenu"))
        file.children = [menu]
        menu.childState = .incomplete
        root.children = [file]
        let incomplete = requireFailure(MenuPathResolver().resolve(["File", "Save"], from: root, using: FakeReader()),
                                        issue: .childrenIncomplete)
        precondition(incomplete.stepIndex == 1)
        precondition(incomplete.inspectedNodeCount == 2,
                     "the selected AXMenu wrapper is counted before its incomplete child read")

        menu.childState = .complete
        menu.children = [FakeNode("save", role: .value("AXMenuItem"), label: .value("Save")),
                         FakeNode("unknown", role: .value("AXMenuItem"), label: .unavailable)]
        let unreadableLabel = requireFailure(
            MenuPathResolver().resolve(["File", "Save"], from: root, using: FakeReader()),
            issue: .labelUnavailable
        )
        precondition(unreadableLabel.implicatedIdentities == ["unknown"])

        menu.children[1].role = .unavailable
        let unreadableRole = requireFailure(
            MenuPathResolver().resolve(["File", "Save"], from: root, using: FakeReader()),
            issue: .roleUnavailable
        )
        precondition(unreadableRole.implicatedIdentities == ["unknown"])
    }

    private static func testRejectsAmbiguousAndMixedMenuContainers() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        root.children = [file]
        file.children = [FakeNode("menu-1", role: .value("AXMenu")),
                         FakeNode("menu-2", role: .value("AXMenu"))]
        let multiple = requireFailure(
            MenuPathResolver().resolve(["File", "Save"], from: root, using: FakeReader()),
            issue: .ambiguousMenuContainer(count: 2)
        )
        precondition(multiple.implicatedIdentities == ["menu-1", "menu-2"])

        let singleMenu = FakeNode("single-menu", role: .value("AXMenu"))
        singleMenu.children = [FakeNode("wrapped-save", role: .value("AXMenuItem"), label: .value("Save"))]
        file.children = [singleMenu,
                         FakeNode("direct-save", role: .value("AXMenuItem"), label: .value("Save"))]
        let mixed = requireFailure(
            MenuPathResolver().resolve(["File", "Save"], from: root, using: FakeReader()),
            issue: .mixedMenuStructure(menuContainers: 1, directMenuItems: 1)
        )
        precondition(mixed.implicatedIdentities == ["single-menu", "direct-save"])
    }

    private static func testEnforcesChildAndTotalNodeLimits() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        root.children = [FakeNode("a", role: .value("AXMenuBarItem"), label: .value("A")),
                         FakeNode("b", role: .value("AXMenuBarItem"), label: .value("B"))]

        let reader = FakeReader(childrenOverride: { node, maximumCount, _ in
            precondition(maximumCount == 1)
            return .exceededLimit(observedAtLeast: node.children.count)
        })
        let childLimit = requireFailure(
            MenuPathResolver(limits: MenuPathLimits(maximumChildrenPerNode: 1))
                .resolve(["A"], from: root, using: reader),
            issue: .childrenLimitExceeded(limit: 1, observedAtLeast: 2)
        )
        precondition(childLimit.inspectedNodeCount == 0)

        let completeReader = FakeReader()
        let totalLimit = requireFailure(
            MenuPathResolver(limits: MenuPathLimits(maximumTotalNodes: 1))
                .resolve(["A"], from: root, using: completeReader),
            issue: .totalNodeLimitExceeded(limit: 1, observedAtLeast: 2)
        )
        precondition(totalLimit.inspectedNodeCount == 0)

        let overfull = FakeNode("overfull", role: .value("AXMenuBar"))
        overfull.children = root.children
        let completeOvershoot = requireFailure(
            MenuPathResolver(limits: MenuPathLimits(maximumChildrenPerNode: 1))
                .resolve(["A"], from: overfull, using: completeReader),
            issue: .childrenLimitExceeded(limit: 1, observedAtLeast: 2)
        )
        precondition(completeOvershoot.inspectedNodeCount == 0)
    }

    private static func testDetectsCyclesAndRepeatedIdentities() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let match = FakeNode("match", role: .value("AXMenuBarItem"), label: .value("Match"))
        root.children = [match, root]
        let cycle = requireFailure(MenuPathResolver().resolve(["Match"], from: root, using: FakeReader()),
                                   issue: .cycleDetected)
        precondition(cycle.implicatedIdentities == ["menubar"])
        precondition(cycle.childIndex == 1)

        let duplicateRoot = FakeNode("duplicate-root", role: .value("AXMenuBar"))
        duplicateRoot.children = [FakeNode("same", role: .value("AXMenuBarItem"), label: .value("A")),
                                  FakeNode("same", role: .value("AXMenuBarItem"), label: .value("B"))]
        let duplicate = requireFailure(MenuPathResolver().resolve(["A"], from: duplicateRoot, using: FakeReader()),
                                       issue: .duplicateIdentity)
        precondition(duplicate.implicatedIdentities == ["same"])
        precondition(duplicate.childIndex == 1)
    }

    private static func testEnforcesPathDepth() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        var rootIdentityReads = 0
        var reader = FakeReader()
        reader.identityOverride = { node, _ in
            rootIdentityReads += 1
            return node.id
        }
        let result = MenuPathResolver(limits: MenuPathLimits(maximumDepth: 1))
            .resolve(["A", "B"], from: root, using: reader)
        let failure = requireFailure(result,
                                     issue: .depthLimitExceeded(requested: 2, maximum: 1))
        precondition(failure.stepIndex == 1)
        precondition(rootIdentityReads == 0)
    }

    private static func testCancellationAndTimeoutFailClosed() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        root.children = [FakeNode("target", role: .value("AXMenuBarItem"), label: .value("Target"))]

        let cancelledBeforeRead = requireFailure(
            MenuPathResolver().resolve(["Target"], from: root, using: FakeReader(), isCancelled: { true }),
            issue: .cancelled
        )
        precondition(cancelledBeforeRead.inspectedNodeCount == 0)

        var cancelled = false
        let cancellationReader = FakeReader(childrenOverride: { node, _, _ in
            cancelled = true
            return .complete(node.children)
        })
        let cancelledDuringRead = requireFailure(
            MenuPathResolver().resolve(["Target"], from: root, using: cancellationReader,
                                       isCancelled: { cancelled }),
            issue: .cancelled
        )
        precondition(cancelledDuringRead.inspectedNodeCount == 0)

        var now: UInt64 = 100
        let timeoutReader = FakeReader(childrenOverride: { node, _, _ in
            now = 200
            return .complete(node.children)
        })
        let timedOutDuringRead = requireFailure(
            MenuPathResolver(limits: MenuPathLimits(timeoutNanoseconds: 100),
                             nowNanoseconds: { now })
                .resolve(["Target"], from: root, using: timeoutReader),
            issue: .timedOut
        )
        precondition(timedOutDuringRead.inspectedNodeCount == 0)

        now = 100
        let cooperativeReader = FakeReader(childrenOverride: { node, _, context in
            now = 200
            try context.checkActive()
            return .complete(node.children)
        })
        let cooperativelyTimedOut = requireFailure(
            MenuPathResolver(limits: MenuPathLimits(timeoutNanoseconds: 100),
                             nowNanoseconds: { now })
                .resolve(["Target"], from: root, using: cooperativeReader),
            issue: .timedOut
        )
        precondition(cooperativelyTimedOut.inspectedNodeCount == 0)
    }

    private static func testReaderFailuresRetainLocation() {
        let unreadableRoot = FakeNode("unreadable-root", role: .value("AXMenuBar"))
        unreadableRoot.identityFails = true
        let rootFailure = requireFailure(
            MenuPathResolver().resolve(["Parent"], from: unreadableRoot, using: FakeReader()),
            issue: .readerFailed(stage: .rootIdentity, kind: .readError)
        )
        precondition(rootFailure.parentIdentity == nil)
        precondition(rootFailure.stepIndex == 0)

        let unreadableIdentityRoot = FakeNode("menubar", role: .value("AXMenuBar"))
        let unreadableIdentity = FakeNode("unreadable-identity", role: .value("AXMenuBarItem"),
                                          label: .value("Child"))
        unreadableIdentity.identityFails = true
        unreadableIdentityRoot.children = [unreadableIdentity]
        let identityFailure = requireFailure(
            MenuPathResolver().resolve(["Child"], from: unreadableIdentityRoot, using: FakeReader()),
            issue: .readerFailed(stage: .childIdentity, kind: .readError)
        )
        precondition(identityFailure.childIndex == 0)
        precondition(identityFailure.inspectedNodeCount == 1)

        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let parent = FakeNode("parent", role: .value("AXMenuBarItem"), label: .value("Parent"))
        let parentMenu = FakeNode("parent-menu", role: .value("AXMenu"))
        let unreadable = FakeNode("unreadable", role: .value("AXMenuItem"), label: .fail)
        root.children = [parent]
        parent.children = [parentMenu]
        parentMenu.children = [unreadable]

        let failure = requireFailure(
            MenuPathResolver().resolve(["Parent", "Child"], from: root, using: FakeReader()),
            issue: .readerFailed(stage: .label, kind: .readError)
        )
        precondition(failure.stepIndex == 1)
        precondition(failure.component == "Child")
        precondition(failure.childIndex == 0)
        precondition(failure.parentIdentity == "parent-menu")
        precondition(failure.resolvedPrefix == [MenuPathPathEntry(component: "Parent", identity: "parent")])
        precondition(failure.implicatedIdentities == ["unreadable"])
    }

    private static func testInputValidationAndExactLabels() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        root.children = [FakeNode("save", role: .value("AXMenuBarItem"), label: .value("Save"))]
        _ = requireFailure(MenuPathResolver().resolve([], from: root, using: FakeReader()), issue: .emptyPath)
        _ = requireFailure(MenuPathResolver().resolve([""], from: root, using: FakeReader()), issue: .emptyComponent)
        _ = requireFailure(
            MenuPathResolver(limits: MenuPathLimits(maximumTotalNodes: 0))
                .resolve(["Save"], from: root, using: FakeReader()),
            issue: .invalidLimits
        )
        _ = requireFailure(MenuPathResolver().resolve([" Save "], from: root, using: FakeReader()), issue: .noMatch)
    }

    private static func testOpensIntermediateSubmenusAndStopsBeforeLeaf() throws {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        let fileMenu = FakeNode("file-menu", role: .value("AXMenu"))
        root.children = [file]
        file.children = [fileMenu]
        var nodes = ["file": file, "file-menu": fileMenu]
        var presses: [String] = []

        let result = try MenuPathSubmenuOpener().open(
            ["File", "More", "Recent"],
            resolvePrefix: { try prefixState(for: $0, from: root) },
            canOpen: { identity in
                guard let node = nodes[identity], node.children.count == 1,
                      let menu = node.children.first, menu.children.isEmpty else { return false }
                switch node.role {
                case .value(let role): return role == "AXMenuBarItem" || role == "AXMenuItem"
                case .unavailable, .fail: return false
                }
            },
            press: { identity in
                guard let node = nodes[identity] else { throw FakeReadError.failed }
                presses.append(identity)
                guard let container = node.children.first else { throw FakeReadError.failed }
                if identity == "file" {
                    let more = FakeNode("more", role: .value("AXMenuItem"), label: .value("More"))
                    let moreMenu = FakeNode("more-menu", role: .value("AXMenu"))
                    more.children = [moreMenu]
                    nodes["more"] = more
                    nodes["more-menu"] = moreMenu
                    container.children = [more]
                } else if identity == "more" {
                    let recent = FakeNode("recent", role: .value("AXMenuItem"), label: .value("Recent"))
                    nodes["recent"] = recent
                    container.children = [recent]
                } else {
                    throw FakeReadError.failed
                }
            }
        )

        precondition(presses == ["file", "more"], "only submenu parents should receive AXPress")
        precondition(result.pressAttempts == ["file", "more"])
        precondition(result.finalIdentities == ["file", "more", "recent"])
        precondition(!presses.contains("recent"), "the final leaf must never be pressed")
    }

    private static func testDoesNotToggleAlreadyExposedMenus() throws {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        let fileMenu = FakeNode("file-menu", role: .value("AXMenu"))
        let recent = FakeNode("recent", role: .value("AXMenuItem"), label: .value("Recent"))
        root.children = [file]
        file.children = [fileMenu]
        fileMenu.children = [recent]
        let result = try MenuPathSubmenuOpener().open(
            ["File", "Recent"],
            resolvePrefix: { try prefixState(for: $0, from: root) },
            canOpen: { _ in preconditionFailure("an exposed menu must not be toggled") },
            press: { _ in preconditionFailure("an exposed menu must not be toggled") }
        )
        precondition(result.pressAttempts.isEmpty)
        precondition(result.finalIdentities == ["file", "recent"])
    }

    private static func testRevalidatesParentAndNextPrefixImmediatelyBeforePress() throws {
        let originalParent = MenuPathResolvedPrefixComponent(component: "File", identity: "file",
                                                             role: "AXMenuBarItem")

        // A stable process/root can still expose a different parent node, path component,
        // or role between the first resolution and the AXPress boundary.
        let changedParents = [
            MenuPathResolvedPrefixComponent(component: "File", identity: "replacement",
                                            role: "AXMenuBarItem"),
            MenuPathResolvedPrefixComponent(component: "File", identity: "file", role: "AXMenuItem"),
            MenuPathResolvedPrefixComponent(component: "Other", identity: "file",
                                            role: "AXMenuBarItem")
        ]
        for changedParent in changedParents {
            var parentReads = 0
            var presses = 0
            do {
                _ = try MenuPathSubmenuOpener().open(
                    ["File", "Export"],
                    resolvePrefix: { prefix in
                        if prefix == ["File"] {
                            parentReads += 1
                            return .resolved([parentReads == 1 ? originalParent : changedParent])
                        }
                        return .missing(stepIndex: 1, resolvedPrefix: [originalParent])
                    },
                    canOpen: { $0 == "file" },
                    press: { _ in presses += 1 }
                )
                preconditionFailure("a changed parent path must fail before AXPress")
            } catch let failure as MenuPathSubmenuOpeningFailure {
                precondition(failure.issue == .prefixIdentityChanged(stepIndex: 0))
                precondition(failure.pressAttemptStepIndices.isEmpty)
            }
            precondition(presses == 0, "a stale parent element must never be pressed")
        }

        // If the requested next component appears during the pre-press re-read, do not
        // press the parent: that could toggle the already-open submenu closed.
        var nextPrefixReads = 0
        var presses = 0
        do {
            _ = try MenuPathSubmenuOpener().open(
                ["File", "Export"],
                resolvePrefix: { prefix in
                    if prefix == ["File"] { return .resolved([originalParent]) }
                    nextPrefixReads += 1
                    if nextPrefixReads == 1 {
                        return .missing(stepIndex: 1, resolvedPrefix: [originalParent])
                    }
                    let export = MenuPathResolvedPrefixComponent(component: "Export", identity: "export",
                                                                  role: "AXMenuItem")
                    return .resolved([originalParent, export])
                },
                canOpen: { $0 == "file" },
                press: { _ in presses += 1 }
            )
            preconditionFailure("a newly exposed next component must fail before AXPress")
        } catch let failure as MenuPathSubmenuOpeningFailure {
            precondition(failure.issue == .submenuBecameExposed(stepIndex: 1))
            precondition(failure.pressAttemptStepIndices.isEmpty)
        }
        precondition(presses == 0, "the newly exposed submenu must not be toggled")
    }

    private static func testStopsAfterOneUnverifiedPress() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        let fileMenu = FakeNode("file-menu", role: .value("AXMenu"))
        root.children = [file]
        file.children = [fileMenu]
        var pressCount = 0
        do {
            _ = try MenuPathSubmenuOpener().open(
                ["File", "Missing"],
                resolvePrefix: { try prefixState(for: $0, from: root) },
                canOpen: { $0 == "file" && file.children.first?.children.isEmpty == true },
                press: { _ in pressCount += 1 }
            )
            preconditionFailure("an unexposed submenu should stop the traversal")
        } catch let failure as MenuPathSubmenuOpeningFailure {
            precondition(failure.issue == .submenuNotExposed(stepIndex: 1))
            precondition(failure.pressAttemptStepIndices == [0])
        } catch {
            preconditionFailure("unexpected error: \(error)")
        }
        precondition(pressCount == 1, "unknown press outcomes are never retried")
    }

    private static func testMutationFlagRequiresAnActualBoolean() {
        precondition(MenuPathMutationPolicy.booleanValue(nil) == nil)
        precondition(MenuPathMutationPolicy.booleanValue(NSNumber(value: false)) == false)
        precondition(MenuPathMutationPolicy.booleanValue(NSNumber(value: true)) == true)
        precondition(MenuPathMutationPolicy.booleanValue(NSNumber(value: 1)) == nil)
        precondition(MenuPathMutationPolicy.booleanValue("true") == nil)
    }

    private static func testOnlyExplicitBooleanEnablesMutation() {
        precondition(!MenuPathMutationPolicy.opensSubmenus(nil))
        precondition(!MenuPathMutationPolicy.opensSubmenus(NSNumber(value: false)))
        precondition(MenuPathMutationPolicy.opensSubmenus(NSNumber(value: true)))
        precondition(!MenuPathMutationPolicy.opensSubmenus(NSNumber(value: 1)),
                     "integer truthy values must not opt into a visible mutation")
        precondition(!MenuPathMutationPolicy.opensSubmenus("true"))
    }

    private static func testTargetPressRequiresAnExactAXMenuItemLeaf() {
        precondition(MenuPathTargetPressPolicy.isEligible(role: "AXMenuItem", childrenComplete: true,
                                                          childRoles: [], pressActionAvailable: true))
        precondition(!MenuPathTargetPressPolicy.isEligible(role: "AXMenuBarItem", childrenComplete: true,
                                                           childRoles: [], pressActionAvailable: true))
        precondition(!MenuPathTargetPressPolicy.isEligible(role: "AXMenuItem", childrenComplete: false,
                                                           childRoles: nil, pressActionAvailable: true))
        precondition(!MenuPathTargetPressPolicy.isEligible(role: "AXMenuItem", childrenComplete: true,
                                                           childRoles: ["AXMenu"], pressActionAvailable: true),
                     "a final submenu item must not be pressed as a leaf")
        precondition(!MenuPathTargetPressPolicy.isEligible(role: "AXMenuItem", childrenComplete: true,
                                                           childRoles: nil, pressActionAvailable: true),
                     "unreadable child roles cannot prove a leaf")
        precondition(!MenuPathTargetPressPolicy.isEligible(role: "AXMenuItem", childrenComplete: true,
                                                           childRoles: [], pressActionAvailable: false))
    }

    private static func testTargetPressRequiresTheSameFreshPathSnapshotAndRef() {
        let expected = [
            MenuPathResolvedPrefixComponent(component: "File", identity: "file", role: "AXMenuBarItem"),
            MenuPathResolvedPrefixComponent(component: "Save", identity: "save", role: "AXMenuItem"),
        ]
        precondition(MenuPathTargetPressPolicy.matchesFreshResolution(
            expected: expected, current: expected, expectedSnapshot: "snapshot-a", currentSnapshot: "snapshot-a",
            expectedTargetRef: "snapshot-a.2", currentTargetRef: "snapshot-a.2"
        ))

        let changedIdentity = [expected[0],
            MenuPathResolvedPrefixComponent(component: "Save", identity: "replacement", role: "AXMenuItem")]
        let changedComponent = [expected[0],
            MenuPathResolvedPrefixComponent(component: "Export", identity: "save", role: "AXMenuItem")]
        let changedRole = [expected[0],
            MenuPathResolvedPrefixComponent(component: "Save", identity: "save", role: "AXMenu")]
        for changed in [changedIdentity, changedComponent, changedRole] {
            precondition(!MenuPathTargetPressPolicy.matchesFreshResolution(
                expected: expected, current: changed, expectedSnapshot: "snapshot-a", currentSnapshot: "snapshot-a",
                expectedTargetRef: "snapshot-a.2", currentTargetRef: "snapshot-a.2"
            ), "a changed component, role, or identity must fail before AXPress")
        }
        precondition(!MenuPathTargetPressPolicy.matchesFreshResolution(
            expected: expected, current: expected, expectedSnapshot: "snapshot-a", currentSnapshot: "snapshot-b",
            expectedTargetRef: "snapshot-a.2", currentTargetRef: "snapshot-a.2"
        ))
        precondition(!MenuPathTargetPressPolicy.matchesFreshResolution(
            expected: expected, current: expected, expectedSnapshot: "snapshot-a", currentSnapshot: "snapshot-a",
            expectedTargetRef: "snapshot-a.2", currentTargetRef: "snapshot-a.3"
        ))
    }

    private static func testTargetPressEvidenceSeparatesAttemptAndAcknowledgement() {
        var notSent = MenuPathTargetPressEvidence()
        precondition(!notSent.attempted && !notSent.acknowledged)
        notSent.actionReturned(success: true)
        precondition(!notSent.attempted && !notSent.acknowledged,
                     "a success callback cannot invent an attempt")

        var rejectedByAX = MenuPathTargetPressEvidence()
        rejectedByAX.willSend()
        rejectedByAX.actionReturned(success: false)
        precondition(rejectedByAX.attempted && !rejectedByAX.acknowledged)

        var acknowledged = MenuPathTargetPressEvidence()
        acknowledged.willSend()
        acknowledged.actionReturned(success: true)
        precondition(acknowledged.attempted && acknowledged.acknowledged,
                     "AXPress acknowledgment is recorded separately from application effect verification")
    }

    private static func testMenuMutationUnknownOutcomeIsNotWrappedTwice() {
        let details: [String: Any] = [
            "submenu_press_attempts": ["File"],
            "target_press_attempted": true,
            "target_press_acknowledged": true,
            "cause": "post-action foreground check failed",
        ]
        precondition(MenuPathMutationOutcomePolicy.isAlreadyWrappedUnknownOutcome(
            code: "OUTCOME_UNKNOWN", details: details))
        precondition(!MenuPathMutationOutcomePolicy.isAlreadyWrappedUnknownOutcome(
            code: "OUTCOME_UNKNOWN", details: ["cause": "unwrapped"]))
        precondition(!MenuPathMutationOutcomePolicy.isAlreadyWrappedUnknownOutcome(
            code: "FOCUS_LOST", details: details))
    }

    private static func testEitherExplicitMenuOptionEnablesMutationGate() {
        precondition(!MenuPathMutationPolicy.mutatesMenu(openSubmenus: nil, pressTarget: nil))
        precondition(!MenuPathMutationPolicy.mutatesMenu(openSubmenus: NSNumber(value: false),
                                                         pressTarget: NSNumber(value: false)))
        precondition(MenuPathMutationPolicy.mutatesMenu(openSubmenus: NSNumber(value: true), pressTarget: nil))
        precondition(MenuPathMutationPolicy.mutatesMenu(openSubmenus: nil, pressTarget: NSNumber(value: true)))
        precondition(!MenuPathMutationPolicy.mutatesMenu(openSubmenus: NSNumber(value: 1),
                                                         pressTarget: "true"))
    }

    private static func testRefusesAnUnprovenSubmenuParent() {
        let root = FakeNode("menubar", role: .value("AXMenuBar"))
        let file = FakeNode("file", role: .value("AXMenuBarItem"), label: .value("File"))
        root.children = [file]
        do {
            _ = try MenuPathSubmenuOpener().open(
                ["File", "Export"],
                resolvePrefix: { try prefixState(for: $0, from: root) },
                canOpen: { _ in false },
                press: { _ in preconditionFailure("an unproven submenu must not be pressed") }
            )
            preconditionFailure("an unproven submenu must be refused")
        } catch let failure as MenuPathSubmenuOpeningFailure {
            precondition(failure.issue == .parentNotOpenable(stepIndex: 0))
            precondition(failure.pressAttemptStepIndices.isEmpty)
        } catch {
            preconditionFailure("unexpected error: \(error)")
        }
    }

    private static func prefixState(for path: [String], from root: FakeNode) throws -> MenuPathPrefixState<String> {
        let resolver = MenuPathResolver()
        switch resolver.resolve(path, from: root, using: FakeReader()) {
        case .success(let resolved):
            return .resolved(resolved.steps.map {
                MenuPathResolvedPrefixComponent(component: $0.component, identity: $0.identity, role: $0.role)
            })
        case .failure(let failure)
            where failure.issue == .noMatch && failure.stepIndex == path.count - 1 && path.count > 1:
            switch resolver.resolve(Array(path.dropLast()), from: root, using: FakeReader()) {
            case .success(let parent):
                return .missing(
                    stepIndex: failure.stepIndex,
                    resolvedPrefix: parent.steps.map {
                        MenuPathResolvedPrefixComponent(component: $0.component,
                                                        identity: $0.identity,
                                                        role: $0.role)
                    }
                )
            case .failure:
                throw FakeReadError.failed
            }
        case .failure:
            throw FakeReadError.failed
        }
    }

    private static func requireFailure(
        _ result: Result<MenuPathResolvedPath<FakeNode, String>, MenuPathResolutionFailure<String>>,
        issue: MenuPathResolutionIssue
    ) -> MenuPathResolutionFailure<String> {
        guard case .failure(let failure) = result else {
            preconditionFailure("expected failure with issue \(issue)")
        }
        precondition(failure.issue == issue,
                     "expected \(issue), received \(failure.issue)")
        return failure
    }
}
