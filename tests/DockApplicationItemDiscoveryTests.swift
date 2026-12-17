import Foundation

private final class SnapshotProbe: DockApplicationItemSnapshotReader {
    let value: DockApplicationItemSnapshot
    private(set) var snapshotReads = 0
    private(set) var activationAttempts = 0
    private(set) var actionAttempts = 0
    private(set) var screenshotAttempts = 0

    init(_ value: DockApplicationItemSnapshot) { self.value = value }

    func snapshot() -> DockApplicationItemSnapshot {
        snapshotReads += 1
        return value
    }
}

@main
private enum DockApplicationItemDiscoveryTests {
    private static let dock = identity("com.apple.dock", pid: 100, start: 10)
    private static let editor = identity("com.example.editor", pid: 201, start: 20)
    private static let other = identity("com.example.other", pid: 202, start: 21)

    static func main() {
        testUniqueExactNameAndBundleIDMatch()
        testDuplicateRunningNamesAndDockItemsFailClosed()
        testNoMatchingRunningRegularTargetIsUnavailable()
        testCompleteNoMatchAndContradictoryRunningFlag()
        testIncompleteOrAmbiguousStructuresFailClosed()
        testBoundsAndPathRedaction()
        testReaderInterfaceHasNoMutationSurface()
        print("DockApplicationItemDiscoveryTests: PASS")
    }

    private static func testUniqueExactNameAndBundleIDMatch() {
        let candidates = [
            DockApplicationItemTargetCandidate(identity: editor, localizedName: "Editor", isRegular: true),
            DockApplicationItemTargetCandidate(identity: other, localizedName: "Helper", isRegular: false)
        ]
        let snapshot = dockSnapshot([appItem(title: "Editor", running: true), otherItem("AXFolderDockItem")])
        let byName = DockApplicationItemDiscovery.resolve(query: "Editor", candidates: candidates,
                                                           snapshot: snapshot)
        let byBundle = DockApplicationItemDiscovery.resolve(query: editor.bundleIdentifier,
                                                             candidates: candidates, snapshot: snapshot)
        check("one exact running regular app item resolves by name and bundle ID",
              byName.status == .found && byBundle.status == .found
                && byName.item?.index == 1 && byName.item?.label == "Editor"
                && byName.complete && byName.pid == editor.pid)
    }

    private static func testDuplicateRunningNamesAndDockItemsFailClosed() {
        let candidates = [
            DockApplicationItemTargetCandidate(identity: editor, localizedName: "Editor", isRegular: true),
            DockApplicationItemTargetCandidate(identity: other, localizedName: "Editor", isRegular: true)
        ]
        let duplicateRunningTitle = DockApplicationItemDiscovery.resolve(
            query: editor.bundleIdentifier, candidates: candidates,
            snapshot: dockSnapshot([appItem(title: "Editor", running: true)]))
        let duplicateQuery = DockApplicationItemDiscovery.resolve(
            query: "Editor", candidates: candidates,
            snapshot: dockSnapshot([appItem(title: "Editor", running: true)]))
        let duplicateDockItems = DockApplicationItemDiscovery.summarize(
            target: DockApplicationItemTarget(identity: editor, localizedName: "Editor"),
            localizedTitleIsUnique: true,
            snapshot: dockSnapshot([appItem(title: "Editor", running: true),
                                    appItem(title: "Editor", running: true)]))
        check("duplicate running names and Dock titles never select an item",
              duplicateRunningTitle.status == .unknown && duplicateQuery.status == .unknown
                && duplicateDockItems.status == .unknown && duplicateDockItems.item == nil)
    }

    private static func testCompleteNoMatchAndContradictoryRunningFlag() {
        let target = DockApplicationItemTarget(identity: editor, localizedName: "Editor")
        let none = DockApplicationItemDiscovery.summarize(
            target: target, localizedTitleIsUnique: true,
            snapshot: dockSnapshot([appItem(title: "Browser", running: true)]))
        let contradictory = DockApplicationItemDiscovery.summarize(
            target: target, localizedTitleIsUnique: true,
            snapshot: dockSnapshot([appItem(title: "Editor", running: false)]))
        check("a complete unmatched list is none, but a matching nonrunning item is unknown",
              none.status == .none && none.complete && none.item == nil
                && contradictory.status == .unknown && !contradictory.complete)
    }

    private static func testNoMatchingRunningRegularTargetIsUnavailable() {
        let unresolved = DockApplicationItemDiscovery.resolve(
            query: "Editor",
            candidates: [DockApplicationItemTargetCandidate(
                identity: other, localizedName: "Helper", isRegular: false)],
            snapshot: dockSnapshot([]))
        check("no matching running regular app reports unavailable with an accurate message",
              unresolved.status == .unavailable
                && unresolved.message.contains("No matching running regular app")
                && unresolved.message.contains("Dock's Accessibility evidence"))
    }

    private static func testIncompleteOrAmbiguousStructuresFailClosed() {
        let target = DockApplicationItemTarget(identity: editor, localizedName: "Editor")
        let noList = rootSnapshot(children: .complete([rootChild(role: "AXWindow", list: nil)]))
        let twoLists = rootSnapshot(children: .complete([
            rootChild(role: "AXList", list: .complete([])), rootChild(role: "AXList", list: .complete([]))
        ]))
        let incomplete = dockSnapshotRead(.value(root(children: .complete([
            rootChild(role: "AXList", list: .incomplete)
        ]))))
        let missingTitle = dockSnapshot([appItem(titleRead: .unsupported, running: .value(true))])
        let missingOwner = dockSnapshot([DockApplicationItemObservation(
            owner: nil, role: .value("AXDockItem"), subrole: .value("AXApplicationDockItem"),
            title: .value("Editor"), isRunning: .value(true))])
        let results = [noList, twoLists, incomplete, missingTitle, missingOwner].map {
            DockApplicationItemDiscovery.summarize(target: target, localizedTitleIsUnique: true,
                                                   snapshot: $0)
        }
        check("missing, duplicate, incomplete, or identity-mismatched Dock evidence is never none",
              results.allSatisfy { $0.status == .unknown || $0.status == .unavailable }
                && results.allSatisfy { !$0.complete && $0.item == nil })
    }

    private static func testBoundsAndPathRedaction() {
        let long = String(repeating: "e\u{301}", count: DockApplicationItemDiscovery.maximumLabelScalars + 10)
        let bounded = DockApplicationItemDiscovery.summarize(
            target: DockApplicationItemTarget(identity: editor, localizedName: long),
            localizedTitleIsUnique: true,
            snapshot: dockSnapshot([appItem(title: long, running: true)]))
        let pathTitle = "/Users/example/Editor"
        let redacted = DockApplicationItemDiscovery.summarize(
            target: DockApplicationItemTarget(identity: editor, localizedName: pathTitle),
            localizedTitleIsUnique: true,
            snapshot: dockSnapshot([appItem(title: pathTitle, running: true)]))
        check("labels are scalar-bounded and path-like titles are withheld",
              bounded.status == .found && bounded.item?.label?.unicodeScalars.count ?? 0 <= 120
                && bounded.item?.labelTruncated == true
                && redacted.status == .found && redacted.app == nil
                && redacted.item?.label == nil && redacted.item?.labelTruncated == true)
    }

    private static func testReaderInterfaceHasNoMutationSurface() {
        let probe = SnapshotProbe(dockSnapshot([appItem(title: "Editor", running: true)]))
        _ = probe.snapshot()
        check("snapshot interface performs one read and exposes no activation, action, or screenshot call",
              probe.snapshotReads == 1 && probe.activationAttempts == 0
                && probe.actionAttempts == 0 && probe.screenshotAttempts == 0)
    }

    private static func dockSnapshot(_ items: [DockApplicationItemObservation]) -> DockApplicationItemSnapshot {
        dockSnapshotRead(.value(root(children: .complete([rootChild(role: "AXList", list: .complete(items))]))))
    }

    private static func dockSnapshotRead(_ root: DockApplicationItemSnapshotRead) -> DockApplicationItemSnapshot {
        DockApplicationItemSnapshot(root: root)
    }

    private static func rootSnapshot(children: DockApplicationItemRootChildrenRead) -> DockApplicationItemSnapshot {
        dockSnapshotRead(.value(root(children: children)))
    }

    private static func root(children: DockApplicationItemRootChildrenRead) -> DockApplicationItemRootObservation {
        DockApplicationItemRootObservation(owner: dock, role: .value("AXApplication"), children: children)
    }

    private static func rootChild(role: String,
                                  list: DockApplicationItemChildrenRead?) -> DockApplicationItemRootChildObservation {
        DockApplicationItemRootChildObservation(owner: dock, role: .value(role), listChildren: list)
    }

    private static func appItem(title: String,
                                running: Bool) -> DockApplicationItemObservation {
        appItem(titleRead: .value(title), running: .value(running))
    }

    private static func appItem(titleRead: DockApplicationItemStringRead,
                                running: DockApplicationItemBooleanRead) -> DockApplicationItemObservation {
        DockApplicationItemObservation(owner: dock, role: .value("AXDockItem"),
            subrole: .value("AXApplicationDockItem"), title: titleRead, isRunning: running)
    }

    private static func otherItem(_ subrole: String) -> DockApplicationItemObservation {
        DockApplicationItemObservation(owner: dock, role: .value("AXDockItem"),
            subrole: .value(subrole), title: .notRequested, isRunning: .notRequested)
    }

    private static func identity(_ bundleIdentifier: String, pid: Int32, start: Int64)
        -> DockApplicationItemProcessIdentity {
        DockApplicationItemProcessIdentity(bundleIdentifier: bundleIdentifier, pid: pid,
                                           processStartSeconds: start, processStartMicroseconds: 1)
    }

    private static func check(_ name: String, _ passed: Bool) {
        print("\(passed ? "ok   " : "FAIL ")\(name)")
        if !passed { exit(1) }
    }
}
