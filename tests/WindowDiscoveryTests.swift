import Foundation

@main
struct WindowDiscoveryTests {
    static func main() {
        let ordered = AXWindowDiscovery.ordered(focused: 1, main: 2, windows: [3, 1, 2], fallbackChildren: [4], equals: ==)
        precondition(ordered == [1, 2, 3], "focused, main, and AXWindows must be ordered and deduplicated")

        let fallback = AXWindowDiscovery.ordered(focused: nil, main: nil, windows: [], fallbackChildren: [5, 5], equals: ==)
        precondition(fallback == [5], "AXChildren fallback must be used only when standard window attributes are empty")

        let checked = AXWindowDiscovery.verifiedWindows(candidates: [
            AXWindowRoleCandidate(element: 1, role: "AXWindow", status: .success),
            AXWindowRoleCandidate(element: 2, role: "AXWindow", status: .success),
            AXWindowRoleCandidate(element: 3, role: "AXWindow", status: .success),
            AXWindowRoleCandidate(element: 4, role: "AXScrollArea", status: .success),
            AXWindowRoleCandidate(element: 1, role: "AXWindow", status: .success),
            AXWindowRoleCandidate(element: 5, role: nil, status: .readError)
        ], windowRole: "AXWindow", includeOtherRoles: { [1, 2, 3, 4].contains($0) }, equals: ==)
        precondition(checked.elements == [1, 2, 3], "only deduplicated AXWindow-role candidates may be listed as windows")
        precondition(checked.otherSearchRoots == [4], "a real AXScrollArea may stay a separate read-only search root")
        precondition(checked.statuses == [.readError], "an unreadable candidate role must make discovery partial")

        precondition(AXWindowDiscovery.stoppedBy([.success, .noValue, .unsupported]) == nil)
        precondition(AXWindowDiscovery.stoppedBy([.readError]) == "read_error")
        precondition(AXWindowDiscovery.stoppedBy([.readError, .appNotAnswering]) == "app_not_answering")
        precondition(!AXWindowDiscovery.confirmsAbsent(matchCount: 0, complete: false), "a partial read must never claim absence")
        precondition(!AXWindowDiscovery.confirmsAbsent(matchCount: 1, complete: true), "a match prevents an absent result")
        precondition(AXWindowDiscovery.confirmsAbsent(matchCount: 0, complete: true), "absence is conclusive only after a complete empty read")
        precondition(AXWindowDiscovery.searchLimitHasUnvisitedElements(hasQueuedElements: false, currentHasChildren: true))
        precondition(AXWindowDiscovery.searchLimitHasUnvisitedElements(hasQueuedElements: true, currentHasChildren: false))
        precondition(!AXWindowDiscovery.searchLimitHasUnvisitedElements(hasQueuedElements: false, currentHasChildren: false))

        precondition(!AXWindowDiscovery.hasExceededLimit(observedCount: 100, limit: 100), "exactly 100 windows is not truncated")
        precondition(AXWindowDiscovery.hasExceededLimit(observedCount: 101, limit: 100), "a 101st window makes the result truncated")

        let siblings = Array(0..<450)
        var offset = 0
        var visited: [Int] = []
        while true {
            let page = AXWindowDiscovery.pageRange(totalCount: siblings.count, offset: offset, limit: 199)
            visited.append(contentsOf: siblings[page.offset..<(page.offset + page.count)])
            guard let next = page.nextOffset else { break }
            precondition(next > offset, "the cursor must advance")
            offset = next
        }
        precondition(visited == siblings, "direct-child pages must reach siblings past the 200-element tree budget")
        print("Window discovery tests passed")
    }
}
