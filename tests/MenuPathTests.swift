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
