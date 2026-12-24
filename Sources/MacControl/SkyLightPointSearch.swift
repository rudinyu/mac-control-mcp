import Foundation

/// Finds the control under a screenshot point inside one window's Accessibility tree.
///
/// Apps such as LINE keep rows in long lists that can no longer be read. One such row must not block a click on an
/// unrelated control, but an unreadable overlay may hide a password field. So an unreadable element is left out only
/// inside a list, and only when a readable control is found at the point that does not contain it. That control is
/// outside a list away from the point, or is another part of the list under the point. Anything else is refused.
enum SkyLightPointSearch {
    enum Placement { case covers, away, unknown }

    enum Children<Element> {
        case read([Element])
        case unreadable
    }

    static func isList(role: String?) -> Bool {
        role.map(["AXList", "AXTable", "AXOutline"].contains) ?? false
    }

    /// True when the app let the call run into its messaging timeout, not when it refused at once.
    static func gaveNoAnswer(elapsed: TimeInterval, timeout: TimeInterval) -> Bool { elapsed >= timeout * 0.8 }

    static func element<Element>(
        at root: Element, nodeLimit: Int, depthLimit: Int, expired: () -> Bool,
        same: (Element, Element) -> Bool,
        placement: (Element) throws -> Placement,
        isList: (Element) -> Bool,
        children: (Element) throws -> Children<Element>
    ) throws -> Element? {
        typealias Node = (element: Element, depth: Int, ancestors: [Element])
        var stack: [Node] = [(root, 0, [])]
        var candidates: [Node] = []
        var ancestorsOfUnreadable: [Element] = []
        var checkedLists: [Element] = []
        var visited = 0

        while let node = stack.popLast() {
            guard visited < nodeLimit, !expired() else {
                throw ToolFailure("The selected window's AX point search exceeded its bounded limit; no SkyLight click was sent.", .appUnresponsive)
            }
            visited += 1
            let place = node.depth > 0 ? try placement(node.element) : .unknown
            if place == .covers {
                if let index = candidates.firstIndex(where: { same($0.element, node.element) }) {
                    if node.depth > candidates[index].depth { candidates[index] = node }
                } else {
                    candidates.append(node)
                }
            }
            guard node.depth < depthLimit else { continue }
            switch try children(node.element) {
            case .read(let children):
                let childAncestors = node.ancestors + [node.element]
                for child in children.reversed() { stack.append((child, node.depth + 1, childAncestors)) }
            case .unreadable:
                guard node.depth > 0, place != .covers, let list = node.ancestors.last(where: { ancestor in
                    checkedLists.contains { same($0, ancestor) } || isList(ancestor)
                }) else { throw unconfirmed() }
                // A list at the point is itself a candidate, so the overlap check below refuses a control outside it.
                if !checkedLists.contains(where: { same($0, list) }) {
                    guard try placement(list) != .unknown else { throw unconfirmed() }
                    checkedLists.append(list)
                }
                for ancestor in node.ancestors where !ancestorsOfUnreadable.contains(where: { same($0, ancestor) }) {
                    ancestorsOfUnreadable.append(ancestor)
                }
            }
        }

        guard let deepest = candidates.map(\.depth).max() else {
            guard ancestorsOfUnreadable.isEmpty else { throw unreadableAtPoint() }
            return nil
        }
        let matches = candidates.filter { $0.depth == deepest }
        guard matches.count == 1, let match = matches.first,
              candidates.allSatisfy({ candidate in
                  same(match.element, candidate.element)
                      || match.ancestors.contains(where: { same($0, candidate.element) })
              }) else {
            throw ToolFailure("The selected-window AX hit is on multiple overlapping branches at the screenshot point; no SkyLight click was sent.", .staleScreenshot)
        }
        // The point may really be on an unreadable element inside this one.
        guard !ancestorsOfUnreadable.contains(where: { same($0, match.element) }) else { throw unreadableAtPoint() }
        return match.element
    }

    private static func unconfirmed() -> ToolFailure {
        ToolFailure("The selected window's AX point tree could not be confirmed; no SkyLight click was sent.", .appUnresponsive)
    }

    private static func unreadableAtPoint() -> ToolFailure {
        ToolFailure("An element that Accessibility cannot read may be at the screenshot point; no SkyLight click was sent.", .appUnresponsive)
    }
}
