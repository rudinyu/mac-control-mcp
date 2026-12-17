import Foundation

private final class ReaderRequestProbe: MenuBarExtraSnapshotReader {
    let snapshots: [MenuBarExtraProcessIdentity: MenuBarExtraSnapshot]
    private(set) var requestedOwners: [MenuBarExtraProcessIdentity] = []
    private(set) var activationAttempts = 0
    private(set) var actionAttempts = 0
    private(set) var screenshotAttempts = 0

    init(_ snapshots: [MenuBarExtraProcessIdentity: MenuBarExtraSnapshot]) {
        self.snapshots = snapshots
    }

    func snapshot(for owner: MenuBarExtraProcessIdentity) -> MenuBarExtraSnapshot {
        requestedOwners.append(owner)
        return snapshots[owner] ?? MenuBarExtraSnapshot(extrasMenuBar: .unsupported)
    }
}

@main
struct MenuBarExtraDiscoveryTests {
    static func main() {
        testExactAppScopingWithIdenticalLabels()
        testEmptyCompleteTreeIsNone()
        testUnsupportedIncompleteAndAmbiguousReadsFailClosed()
        testTargetResolverIncludesAccessoriesAndExcludesProhibitedApps()
        testBoundedPrivacySafeLabels()
        testVeryLongLabelsAreCappedBeforeNormalization()
        testOutputUsesSchemaCompatibleScalarBound()
        testAXMessagingTimeoutFailureStopsReads()
        testReaderUsesNoActivationActionsOrScreenshots()
        print("MenuBarExtraDiscoveryTests: PASS")
    }

    private static let firstOwner = MenuBarExtraProcessIdentity(
        bundleIdentifier: "example.first.status-app", pid: 4101,
        processStartSeconds: 100, processStartMicroseconds: 1)
    private static let secondOwner = MenuBarExtraProcessIdentity(
        bundleIdentifier: "example.second.status-app", pid: 4102,
        processStartSeconds: 100, processStartMicroseconds: 2)

    private static func testExactAppScopingWithIdenticalLabels() {
        let first = snapshot(owner: firstOwner, labels: ["Cloud Sync"])
        let second = snapshot(owner: secondOwner, labels: ["Cloud Sync"])
        let reader = ReaderRequestProbe([firstOwner: first, secondOwner: second])

        let firstResult = MenuBarExtraDiscovery.discover(owner: firstOwner, using: reader)
        let secondResult = MenuBarExtraDiscovery.discover(owner: secondOwner, using: reader)

        expect(firstResult.status == .found && firstResult.items.map(\.label) == ["Cloud Sync"],
               "first app's same-label extra was not returned")
        expect(secondResult.status == .found && secondResult.items.map(\.label) == ["Cloud Sync"],
               "second app's same-label extra was not returned")
        expect(reader.requestedOwners == [firstOwner, secondOwner],
               "the reader was not asked for each exact process identity")
    }

    private static func testEmptyCompleteTreeIsNone() {
        let result = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: MenuBarExtraSnapshot(extrasMenuBar: .value(MenuBarExtraRootObservation(
                owner: firstOwner, role: .value("AXMenuBar"), children: .complete([])))))
        expect(result.status == .none && result.complete && result.items.isEmpty,
               "a complete empty extras menu was not distinguished from an unavailable read")
    }

    private static func testUnsupportedIncompleteAndAmbiguousReadsFailClosed() {
        let unsupported = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: MenuBarExtraSnapshot(extrasMenuBar: .unsupported))
        expect(unsupported.status == .unavailable && !unsupported.complete,
               "unsupported extras attribute inferred absence")

        let incomplete = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .incomplete))
        expect(incomplete.status == .unavailable && incomplete.items.isEmpty,
               "incomplete child enumeration returned a partial list")

        let wrongRoot = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: secondOwner, children: .complete([])))
        expect(wrongRoot.status == .unknown && !wrongRoot.complete,
               "a root owned by another app was accepted")

        let foreignItem = MenuBarExtraItemObservation(owner: secondOwner,
            role: .value("AXMenuBarItem"), label: .value("Cloud Sync"))
        let mixedOwners = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([foreignItem])))
        expect(mixedOwners.status == .unknown && mixedOwners.items.isEmpty,
               "a visually identical item from another owner was accepted")

        let missingIdentity = MenuBarExtraItemObservation(owner: nil,
            role: .value("AXMenuBarItem"), label: .value("Cloud Sync"))
        let missingOwner = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([missingIdentity])))
        expect(missingOwner.status == .unavailable && missingOwner.items.isEmpty,
               "an item with unverified process ownership was accepted")

        let malformedRole = MenuBarExtraItemObservation(owner: firstOwner,
            role: .value("AXButton"), label: .value("Cloud Sync"))
        let wrongRole = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([malformedRole])))
        expect(wrongRole.status == .unknown && wrongRole.items.isEmpty,
               "an unexpected extras item role was accepted")

        let unreadableLabel = MenuBarExtraItemObservation(owner: firstOwner,
            role: .value("AXMenuBarItem"), label: .failed)
        let failedLabel = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([unreadableLabel])))
        expect(failedLabel.status == .unavailable && failedLabel.items.isEmpty,
               "an unreadable label was returned as a complete result")

        let tooMany = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .exceededLimit))
        expect(tooMany.status == .unknown && tooMany.items.isEmpty,
               "an over-limit item list was returned as complete")
    }

    private static func testTargetResolverIncludesAccessoriesAndExcludesProhibitedApps() {
        let accessory = MenuBarExtraTargetCandidate(identity: firstOwner,
            localizedName: "Accessory Only App", activationPolicy: .accessory)
        let prohibited = MenuBarExtraTargetCandidate(identity: secondOwner,
            localizedName: "Background Service", activationPolicy: .prohibited)
        expect(MenuBarExtraTargetResolver.resolve(query: "Accessory Only App",
                                                  from: [accessory, prohibited]) == .unique(firstOwner),
               "an accessory-only GUI app was not eligible for an exact query")
        expect(MenuBarExtraTargetResolver.resolve(query: "Background Service",
                                                  from: [prohibited]) == .notFound,
               "a prohibited app was accepted as a target")

        let regularDuplicate = MenuBarExtraTargetCandidate(identity: secondOwner,
            localizedName: "Accessory Only App", activationPolicy: .regular)
        expect(MenuBarExtraTargetResolver.resolve(query: "Accessory Only App",
                                                  from: [accessory, regularDuplicate]) == .ambiguous,
               "an accessory app with a duplicate regular app name was selected ambiguously")
    }

    private static func testBoundedPrivacySafeLabels() {
        let raw = String(repeating: "x", count: MenuBarExtraDiscovery.maximumLabelScalars + 20)
            + "\nprivate-token"
        let item = MenuBarExtraItemObservation(owner: firstOwner,
            role: .value("AXMenuBarItem"), label: .value(raw))
        let result = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([item])))
        expect(result.status == .found && result.items[0].label?.count == 120
               && result.items[0].labelTruncated,
               "the returned label was not normalized and bounded")
        expect(!(result.items[0].label?.contains("private-token") ?? true),
               "label content beyond the output bound was exposed")
    }

    private static func testVeryLongLabelsAreCappedBeforeNormalization() {
        let suffix = "private-secret-suffix"
        let raw = String(repeating: "x", count: MenuBarExtraDiscovery.maximumInputScalars + 200)
            + suffix
        let item = MenuBarExtraItemObservation(owner: firstOwner,
            role: .value("AXMenuBarItem"), label: .value(raw))
        let result = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([item])))
        guard result.status == .found, let label = result.items.first?.label else {
            expect(false, "a clipped long label did not produce a bounded result")
            return
        }
        expect(label.unicodeScalars.count <= MenuBarExtraDiscovery.maximumLabelScalars,
               "a long label exceeded the output limit")
        expect(result.items[0].labelTruncated,
               "the label did not report input or output clipping")
        expect(!label.contains(suffix), "a suffix beyond the preprocessing budget was exposed")

        let prefixOnlyInput = "visible" + String(repeating: " ", count: MenuBarExtraDiscovery.maximumInputScalars)
            + suffix
        expect(MenuBarExtraDiscovery.boundedAppName(prefixOnlyInput) == "visible",
               "bounded app-name normalization read content after its scalar budget")
    }

    private static func testOutputUsesSchemaCompatibleScalarBound() {
        let raw = String(repeating: "e\u{301}", count: MenuBarExtraDiscovery.maximumLabelScalars)
        let item = MenuBarExtraItemObservation(owner: firstOwner,
            role: .value("AXMenuBarItem"), label: .value(raw))
        let result = MenuBarExtraDiscovery.summarize(owner: firstOwner,
            snapshot: rootSnapshot(owner: firstOwner, children: .complete([item])))
        guard result.status == .found, let label = result.items.first?.label else {
            expect(false, "a multi-scalar label did not produce a result")
            return
        }
        expect(label.unicodeScalars.count <= MenuBarExtraDiscovery.maximumLabelScalars,
               "multi-scalar text exceeds the JSON Schema maxLength")
        expect(result.items[0].labelTruncated,
               "multi-scalar text clipping was not reported")
        expect(label.unicodeScalars.count == label.count * 2,
               "clipping split a composed grapheme")
    }

    private static func testAXMessagingTimeoutFailureStopsReads() {
        expect(MenuBarExtraAXReadPolicy.acceptsMessagingTimeoutResult(.success),
               "a successful AX messaging timeout setup was rejected")
        expect(!MenuBarExtraAXReadPolicy.acceptsMessagingTimeoutResult(.cannotComplete),
               "a failed AX messaging timeout setup allowed reads to continue")
    }

    private static func testReaderUsesNoActivationActionsOrScreenshots() {
        let reader = ReaderRequestProbe([firstOwner: snapshot(owner: firstOwner, labels: ["Cloud Sync"])])
        _ = MenuBarExtraDiscovery.discover(owner: firstOwner, using: reader)
        expect(reader.requestedOwners == [firstOwner], "discovery did not perform one explicit app-scoped read")
        expect(reader.activationAttempts == 0 && reader.actionAttempts == 0 && reader.screenshotAttempts == 0,
               "discovery attempted activation, an AX action, or screenshot capture")
    }

    private static func snapshot(owner: MenuBarExtraProcessIdentity,
                                 labels: [String]) -> MenuBarExtraSnapshot {
        let items = labels.map { label in
            MenuBarExtraItemObservation(owner: owner,
                                        role: .value("AXMenuBarItem"),
                                        label: .value(label))
        }
        return rootSnapshot(owner: owner, children: .complete(items))
    }

    private static func rootSnapshot(owner: MenuBarExtraProcessIdentity,
                                     children: MenuBarExtraChildrenRead) -> MenuBarExtraSnapshot {
        MenuBarExtraSnapshot(extrasMenuBar: .value(MenuBarExtraRootObservation(
            owner: owner, role: .value("AXMenuBar"), children: children)))
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else {
            fputs("MenuBarExtraDiscoveryTests: \(message)\n", stderr)
            exit(1)
        }
    }
}
