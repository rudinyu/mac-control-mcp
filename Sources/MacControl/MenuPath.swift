import Dispatch

/// A pure, AX-independent reader for walking a menu path. An identity must remain
/// stable for the same node during one resolution so the resolver can detect repeated
/// nodes and cycles. Return `.complete` only after every direct child has been
/// enumerated. The resolver separately reads every child's identity, role, and any
/// candidate label, and rejects the level if required data cannot be established. Readers should call
/// `context.checkActive()` while doing bounded or repeated work. A synchronous read
/// that cannot be interrupted may still finish after its deadline; the resolver checks
/// the deadline again before accepting that read or returning a target.
protocol MenuPathNodeReader {
    associatedtype Node
    associatedtype Identity: Hashable

    func identity(of node: Node, context: MenuPathReadContext) throws -> Identity
    func role(of node: Node, context: MenuPathReadContext) throws -> MenuPathRoleRead
    func label(of node: Node, context: MenuPathReadContext) throws -> MenuPathLabelRead
    func children(of node: Node,
                  maximumCount: Int,
                  context: MenuPathReadContext) throws -> MenuPathChildrenRead<Node>
}

enum MenuPathRoleRead {
    /// `nil` means the role was read successfully and is absent.
    case value(String?)
    /// The role could not be read, so the node cannot be classified safely.
    case unavailable
}

enum MenuPathLabelRead {
    /// `nil` means the node was read successfully and has no label.
    case value(String?)
    /// The label could not be read, so uniqueness cannot be established.
    case unavailable
}

enum MenuPathChildrenRead<Node> {
    /// The complete direct-child list, in accessibility order.
    case complete([Node])
    /// Enumeration stopped before the complete list was known.
    case incomplete
    /// Enumeration found more than `maximumCount` children and stopped.
    case exceededLimit(observedAtLeast: Int)
}

enum MenuPathReadInterruption: Error {
    case cancelled
    case timedOut
}

enum MenuPathReadFailureKind: Equatable {
    case permissionDenied
    case appNotAnswering
    case staleElement
    case readError
}

struct MenuPathReadFailure: Error {
    let kind: MenuPathReadFailureKind
}

/// Cooperative stop checks and the remaining execution budget exposed to a reader.
struct MenuPathReadContext {
    private let check: () throws -> Void
    private let remaining: () throws -> UInt64

    fileprivate init(check: @escaping () throws -> Void,
                     remaining: @escaping () throws -> UInt64) {
        self.check = check
        self.remaining = remaining
    }

    func checkActive() throws {
        try check()
    }

    /// Returns the remaining nanoseconds, checking cancellation and timeout first.
    func remainingNanoseconds() throws -> UInt64 {
        try remaining()
    }
}

struct MenuPathLimits {
    /// Maximum number of requested labels; the starting root is not a path component.
    var maximumDepth: Int
    /// Maximum number of direct children returned for any one parent.
    var maximumChildrenPerNode: Int
    /// Maximum number of direct children examined across all path levels; root excluded.
    var maximumTotalNodes: Int
    /// One deadline for all identity, child, and label reads in this resolution.
    var timeoutNanoseconds: UInt64

    init(maximumDepth: Int = 16,
         maximumChildrenPerNode: Int = 256,
         maximumTotalNodes: Int = 1_024,
         timeoutNanoseconds: UInt64 = 2_000_000_000) {
        self.maximumDepth = maximumDepth
        self.maximumChildrenPerNode = maximumChildrenPerNode
        self.maximumTotalNodes = maximumTotalNodes
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    fileprivate var isValid: Bool {
        maximumDepth > 0
            && maximumChildrenPerNode > 0
            && maximumTotalNodes > 0
            && timeoutNanoseconds > 0
    }
}

struct MenuPathMatchedStep<Node, Identity: Hashable> {
    let component: String
    let identity: Identity
    let role: String
    let node: Node
}

private struct MenuPathObservedNode<Node, Identity: Hashable> {
    let node: Node
    let identity: Identity
    let role: String?
}

struct MenuPathPathEntry<Identity: Hashable>: Equatable {
    let component: String
    let identity: Identity
}

enum MenuPathReadStage: Equatable {
    case rootIdentity
    case rootRole
    case children
    case childIdentity
    case childRole
    case label
}

enum MenuPathResolutionIssue: Equatable {
    case emptyPath
    case emptyComponent
    case invalidLimits
    case depthLimitExceeded(requested: Int, maximum: Int)
    case invalidRootRole(actual: String?)
    case childrenIncomplete
    case childrenLimitExceeded(limit: Int, observedAtLeast: Int)
    case totalNodeLimitExceeded(limit: Int, observedAtLeast: Int)
    case labelUnavailable
    case roleUnavailable
    case noMatch
    case ambiguousMatch(count: Int)
    case ambiguousMenuContainer(count: Int)
    case mixedMenuStructure(menuContainers: Int, directMenuItems: Int)
    case duplicateIdentity
    case cycleDetected
    case readerFailed(stage: MenuPathReadStage, kind: MenuPathReadFailureKind)
    case cancelled
    case timedOut
}

/// Failure state is deliberately retained: an integrator can report the failed
/// component, the successfully resolved prefix, the parent, and any implicated nodes.
struct MenuPathResolutionFailure<Identity: Hashable>: Error, Equatable {
    let stepIndex: Int
    let component: String?
    let childIndex: Int?
    let parentIdentity: Identity?
    let resolvedPrefix: [MenuPathPathEntry<Identity>]
    let implicatedIdentities: [Identity]
    let inspectedNodeCount: Int
    let issue: MenuPathResolutionIssue
}

struct MenuPathResolvedPath<Node, Identity: Hashable> {
    let steps: [MenuPathMatchedStep<Node, Identity>]
    let inspectedNodeCount: Int

    var target: Node? { steps.last?.node }

    var identities: [Identity] { steps.map(\.identity) }
}

/// Resolves a sequence of exact labels, one direct-child level at a time.
/// No action is performed on the returned node.
struct MenuPathResolver {
    let limits: MenuPathLimits
    private let nowNanoseconds: () -> UInt64

    init(limits: MenuPathLimits = MenuPathLimits(),
         nowNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.limits = limits
        self.nowNanoseconds = nowNanoseconds
    }

    func resolve<Reader: MenuPathNodeReader>(
        _ path: [String],
        from root: Reader.Node,
        using reader: Reader,
        isCancelled: @escaping () -> Bool = { false }
    ) -> Result<MenuPathResolvedPath<Reader.Node, Reader.Identity>, MenuPathResolutionFailure<Reader.Identity>> {
        typealias Identity = Reader.Identity
        typealias Failure = MenuPathResolutionFailure<Identity>
        typealias Success = MenuPathResolvedPath<Reader.Node, Identity>

        var resolvedSteps: [MenuPathMatchedStep<Reader.Node, Identity>] = []
        var inspectedNodeCount = 0
        var parentIdentity: Identity?

        func failure<T>(_ issue: MenuPathResolutionIssue,
                        stepIndex: Int,
                        component: String?,
                        childIndex: Int? = nil,
                        implicatedIdentities: [Identity] = []) -> Result<T, Failure> {
            .failure(Failure(
                stepIndex: stepIndex,
                component: component,
                childIndex: childIndex,
                parentIdentity: parentIdentity,
                resolvedPrefix: resolvedSteps.map {
                    MenuPathPathEntry(component: $0.component, identity: $0.identity)
                },
                implicatedIdentities: implicatedIdentities,
                inspectedNodeCount: inspectedNodeCount,
                issue: issue
            ))
        }

        guard limits.isValid else {
            return failure(.invalidLimits, stepIndex: 0, component: path.first)
        }
        guard !path.isEmpty else {
            return failure(.emptyPath, stepIndex: 0, component: nil)
        }
        if let emptyIndex = path.firstIndex(where: \.isEmpty) {
            return failure(.emptyComponent, stepIndex: emptyIndex, component: path[emptyIndex])
        }
        guard path.count <= limits.maximumDepth else {
            return failure(
                .depthLimitExceeded(requested: path.count, maximum: limits.maximumDepth),
                stepIndex: limits.maximumDepth,
                component: path[limits.maximumDepth]
            )
        }

        let start = nowNanoseconds()
        let (sum, overflow) = start.addingReportingOverflow(limits.timeoutNanoseconds)
        let deadline = overflow ? UInt64.max : sum

        func stopIssue() -> MenuPathResolutionIssue? {
            if isCancelled() { return .cancelled }
            if nowNanoseconds() >= deadline { return .timedOut }
            return nil
        }

        func interruption(for issue: MenuPathResolutionIssue) -> MenuPathReadInterruption? {
            switch issue {
            case .cancelled: return .cancelled
            case .timedOut: return .timedOut
            default: return nil
            }
        }

        let context = MenuPathReadContext(
            check: {
                if let issue = stopIssue(), let stop = interruption(for: issue) { throw stop }
            },
            remaining: {
                if isCancelled() { throw MenuPathReadInterruption.cancelled }
                let now = nowNanoseconds()
                guard now < deadline else { throw MenuPathReadInterruption.timedOut }
                return deadline - now
            }
        )

        func failureForRead<T>(_ error: Error,
                               stage: MenuPathReadStage,
                               stepIndex: Int,
                               component: String?,
                               childIndex: Int? = nil,
                               implicatedIdentities: [Identity] = []) -> Result<T, Failure> {
            let issue: MenuPathResolutionIssue
            if let interruption = error as? MenuPathReadInterruption {
                switch interruption {
                case .cancelled: issue = .cancelled
                case .timedOut: issue = .timedOut
                }
            } else if let readFailure = error as? MenuPathReadFailure {
                issue = .readerFailed(stage: stage, kind: readFailure.kind)
            } else {
                issue = stopIssue() ?? .readerFailed(stage: stage, kind: .readError)
            }
            return failure(issue, stepIndex: stepIndex, component: component,
                           childIndex: childIndex,
                           implicatedIdentities: implicatedIdentities)
        }

        func readDirectChildren(
            of node: Reader.Node,
            identity nodeIdentity: Identity,
            stepIndex: Int,
            component: String,
            ancestors: Set<Identity>
        ) -> Result<[MenuPathObservedNode<Reader.Node, Identity>], Failure> {
            parentIdentity = nodeIdentity
            if let issue = stopIssue() {
                return failure(issue, stepIndex: stepIndex, component: component)
            }

            let childRead: MenuPathChildrenRead<Reader.Node>
            do {
                try context.checkActive()
                childRead = try reader.children(of: node,
                                                maximumCount: limits.maximumChildrenPerNode,
                                                context: context)
                try context.checkActive()
            } catch {
                return failureForRead(error, stage: .children,
                                      stepIndex: stepIndex, component: component)
            }

            let children: [Reader.Node]
            switch childRead {
            case .complete(let values):
                guard values.count <= limits.maximumChildrenPerNode else {
                    return failure(
                        .childrenLimitExceeded(limit: limits.maximumChildrenPerNode,
                                               observedAtLeast: values.count),
                        stepIndex: stepIndex,
                        component: component
                    )
                }
                children = values
            case .incomplete:
                return failure(.childrenIncomplete, stepIndex: stepIndex, component: component)
            case .exceededLimit(let observedAtLeast):
                return failure(
                    .childrenLimitExceeded(limit: limits.maximumChildrenPerNode,
                                           observedAtLeast: observedAtLeast),
                    stepIndex: stepIndex,
                    component: component
                )
            }

            if children.count > limits.maximumTotalNodes - inspectedNodeCount {
                let (observed, overflow) = inspectedNodeCount.addingReportingOverflow(children.count)
                return failure(
                    .totalNodeLimitExceeded(limit: limits.maximumTotalNodes,
                                            observedAtLeast: overflow ? Int.max : observed),
                    stepIndex: stepIndex,
                    component: component
                )
            }

            var siblingIdentities: Set<Identity> = []
            var observed: [MenuPathObservedNode<Reader.Node, Identity>] = []
            observed.reserveCapacity(children.count)
            for (childIndex, child) in children.enumerated() {
                if let issue = stopIssue() {
                    return failure(issue, stepIndex: stepIndex, component: component,
                                   childIndex: childIndex)
                }
                inspectedNodeCount += 1

                let childIdentity: Identity
                do {
                    try context.checkActive()
                    childIdentity = try reader.identity(of: child, context: context)
                    try context.checkActive()
                } catch {
                    return failureForRead(error, stage: .childIdentity,
                                          stepIndex: stepIndex, component: component,
                                          childIndex: childIndex)
                }

                if ancestors.contains(childIdentity) {
                    return failure(.cycleDetected, stepIndex: stepIndex, component: component,
                                   childIndex: childIndex,
                                   implicatedIdentities: [childIdentity])
                }
                guard siblingIdentities.insert(childIdentity).inserted else {
                    return failure(.duplicateIdentity, stepIndex: stepIndex, component: component,
                                   childIndex: childIndex,
                                   implicatedIdentities: [childIdentity])
                }

                let roleRead: MenuPathRoleRead
                do {
                    try context.checkActive()
                    roleRead = try reader.role(of: child, context: context)
                    try context.checkActive()
                } catch {
                    return failureForRead(error, stage: .childRole,
                                          stepIndex: stepIndex, component: component,
                                          childIndex: childIndex,
                                          implicatedIdentities: [childIdentity])
                }
                switch roleRead {
                case .unavailable:
                    return failure(.roleUnavailable, stepIndex: stepIndex, component: component,
                                   childIndex: childIndex,
                                   implicatedIdentities: [childIdentity])
                case .value(let role):
                    observed.append(MenuPathObservedNode(node: child,
                                                         identity: childIdentity,
                                                         role: role))
                }
            }

            if let issue = stopIssue() {
                return failure(issue, stepIndex: stepIndex, component: component)
            }
            return .success(observed)
        }

        func uniqueMatch(
            from candidates: [MenuPathObservedNode<Reader.Node, Identity>],
            expectedRole: String,
            component: String,
            stepIndex: Int
        ) -> Result<MenuPathMatchedStep<Reader.Node, Identity>, Failure> {
            var matches: [MenuPathMatchedStep<Reader.Node, Identity>] = []
            for (childIndex, candidate) in candidates.enumerated() where candidate.role == expectedRole {
                if let issue = stopIssue() {
                    return failure(issue, stepIndex: stepIndex, component: component,
                                   childIndex: childIndex,
                                   implicatedIdentities: matches.map(\.identity))
                }
                let labelRead: MenuPathLabelRead
                do {
                    try context.checkActive()
                    labelRead = try reader.label(of: candidate.node, context: context)
                    try context.checkActive()
                } catch {
                    return failureForRead(error, stage: .label,
                                          stepIndex: stepIndex, component: component,
                                          childIndex: childIndex,
                                          implicatedIdentities: [candidate.identity])
                }
                switch labelRead {
                case .unavailable:
                    return failure(.labelUnavailable, stepIndex: stepIndex, component: component,
                                   childIndex: childIndex,
                                   implicatedIdentities: [candidate.identity])
                case .value(let label):
                    if label == component {
                        matches.append(MenuPathMatchedStep(component: component,
                                                           identity: candidate.identity,
                                                           role: expectedRole,
                                                           node: candidate.node))
                    }
                }
            }

            if let issue = stopIssue() {
                return failure(issue, stepIndex: stepIndex, component: component,
                               implicatedIdentities: matches.map(\.identity))
            }
            guard !matches.isEmpty else {
                return failure(.noMatch, stepIndex: stepIndex, component: component)
            }
            guard matches.count == 1 else {
                return failure(.ambiguousMatch(count: matches.count),
                               stepIndex: stepIndex,
                               component: component,
                               implicatedIdentities: matches.map(\.identity))
            }
            return .success(matches[0])
        }

        if let issue = stopIssue() {
            return failure(issue, stepIndex: 0, component: path[0])
        }

        let rootIdentity: Identity
        do {
            try context.checkActive()
            rootIdentity = try reader.identity(of: root, context: context)
            try context.checkActive()
        } catch {
            return failureForRead(error, stage: .rootIdentity,
                                  stepIndex: 0, component: path[0])
        }

        let rootRole: String?
        do {
            try context.checkActive()
            let roleRead = try reader.role(of: root, context: context)
            try context.checkActive()
            switch roleRead {
            case .value(let role): rootRole = role
            case .unavailable:
                return failure(.roleUnavailable, stepIndex: 0, component: path[0],
                               implicatedIdentities: [rootIdentity])
            }
        } catch {
            return failureForRead(error, stage: .rootRole,
                                  stepIndex: 0, component: path[0],
                                  implicatedIdentities: [rootIdentity])
        }
        guard rootRole == "AXMenuBar" else {
            return failure(.invalidRootRole(actual: rootRole), stepIndex: 0, component: path[0],
                           implicatedIdentities: [rootIdentity])
        }

        var ancestorIdentities: Set<Identity> = [rootIdentity]
        var currentNode = root
        var currentIdentity = rootIdentity
        parentIdentity = rootIdentity

        for (stepIndex, component) in path.enumerated() {
            let directChildren: [MenuPathObservedNode<Reader.Node, Identity>]
            switch readDirectChildren(of: currentNode,
                                      identity: currentIdentity,
                                      stepIndex: stepIndex,
                                      component: component,
                                      ancestors: ancestorIdentities) {
            case .success(let children): directChildren = children
            case .failure(let error): return .failure(error)
            }

            let candidates: [MenuPathObservedNode<Reader.Node, Identity>]
            if stepIndex == 0 {
                candidates = directChildren
            } else {
                let containers = directChildren.filter { $0.role == "AXMenu" }
                guard containers.count <= 1 else {
                    return failure(.ambiguousMenuContainer(count: containers.count),
                                   stepIndex: stepIndex,
                                   component: component,
                                   implicatedIdentities: containers.map(\.identity))
                }
                if let menuContainer = containers.first {
                    let directMenuItems = directChildren.filter { $0.role == "AXMenuItem" }
                    guard directMenuItems.isEmpty else {
                        return failure(.mixedMenuStructure(menuContainers: 1,
                                                           directMenuItems: directMenuItems.count),
                                       stepIndex: stepIndex,
                                       component: component,
                                       implicatedIdentities: [menuContainer.identity] + directMenuItems.map(\.identity))
                    }
                    ancestorIdentities.insert(menuContainer.identity)
                    switch readDirectChildren(of: menuContainer.node,
                                              identity: menuContainer.identity,
                                              stepIndex: stepIndex,
                                              component: component,
                                              ancestors: ancestorIdentities) {
                    case .success(let children): candidates = children
                    case .failure(let error): return .failure(error)
                    }
                } else {
                    candidates = directChildren
                }
            }

            let expectedRole = stepIndex == 0 ? "AXMenuBarItem" : "AXMenuItem"
            let matched: MenuPathMatchedStep<Reader.Node, Identity>
            switch uniqueMatch(from: candidates, expectedRole: expectedRole,
                              component: component, stepIndex: stepIndex) {
            case .success(let value): matched = value
            case .failure(let error): return .failure(error)
            }

            resolvedSteps.append(matched)
            ancestorIdentities.insert(matched.identity)
            currentNode = matched.node
            currentIdentity = matched.identity
            parentIdentity = matched.identity
        }

        if let issue = stopIssue() {
            return failure(issue, stepIndex: path.count, component: nil)
        }

        return .success(Success(steps: resolvedSteps, inspectedNodeCount: inspectedNodeCount))
    }
}
