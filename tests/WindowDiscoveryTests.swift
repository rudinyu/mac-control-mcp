import Foundation

private struct DialogFilenameEvidenceNode {
    var children: [Int] = []
    var selectedChildren: [Int] = []
    var filename: String?
    var processID: Int32 = 42
    var childrenRead: AXDialogFilenameRead<[Int]>?
    var selectedChildrenRead: AXDialogFilenameRead<[Int]>?
    var filenameRead: AXDialogFilenameRead<String>?
    var role = "AXGroup"
    var selectedRowsRead: AXDialogFilenameRead<[Int]> = .unsupported
    var shown: String?
}

private final class DialogFilenameEvidenceFixture {
    var nodes: [Int: DialogFilenameEvidenceNode]
    let expectedProcessID: Int32
    private(set) var childrenReads = 0
    private(set) var selectedChildrenReads = 0
    private(set) var filenameReads = 0
    private(set) var processChecks = 0
    private(set) var shownReads: [Int] = []
    let fileOperations = 0
    let actionDispatches = 0
    var afterFirstFilenameRead: (() -> Void)?

    init(nodes: [Int: DialogFilenameEvidenceNode], expectedProcessID: Int32 = 42) {
        self.nodes = nodes
        self.expectedProcessID = expectedProcessID
    }

    var reader: AXDialogFilenameReader<Int> {
        AXDialogFilenameReader(
            children: { [unowned self] id in
                childrenReads += 1
                guard let node = nodes[id] else { return .unavailable }
                return node.childrenRead ?? .value(node.children)
            },
            selectedChildren: { [unowned self] id in
                selectedChildrenReads += 1
                guard let node = nodes[id] else { return .unavailable }
                return node.selectedChildrenRead ?? (node.selectedChildren.isEmpty ? .absent : .value(node.selectedChildren))
            },
            filename: { [unowned self] id in
                filenameReads += 1
                let read: AXDialogFilenameRead<String>
                guard let node = nodes[id] else { return .unavailable }
                if let filenameRead = node.filenameRead {
                    read = filenameRead
                } else if let filename = node.filename {
                    read = .value(filename)
                } else {
                    read = .absent
                }
                if filenameReads == 1 {
                    let callback = afterFirstFilenameRead
                    afterFirstFilenameRead = nil
                    callback?()
                }
                return read
            },
            role: { [unowned self] id in nodes[id].map { .value($0.role) } ?? .unavailable },
            selectedRows: { [unowned self] id in nodes[id]?.selectedRowsRead ?? .unavailable },
            displayedName: { [unowned self] id in
                shownReads.append(id)
                return nodes[id]?.shown.map { .value($0) } ?? .absent
            },
            imageTitle: { [unowned self] id in
                shownReads.append(id)
                return nodes[id]?.shown.map { .value($0) } ?? .absent
            },
            belongsToSurfaceProcess: { [unowned self] id in
                processChecks += 1
                guard let node = nodes[id] else { return nil }
                return node.processID == expectedProcessID
            },
            equals: ==
        )
    }
}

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

        let ownedSheet = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        precondition(ownedSheet == AXDialogInspectSummary(status: "found", surfaceKind: "sheet", ownerMatch: true),
                     "only a stable direct sheet with a verified same-process owner is reported")
        precondition(ownedSheet.fallback == "computer_use_visual"
                     && ownedSheet.guidance == AXDialogInspectSummary.visualFallbackGuidance,
                     "a verified owner-bound sheet offers only the fixed background screenshot-bound visual fallback")

        let openPanel = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierBefore: "open-panel", panelIdentifierAfter: "open-panel",
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        precondition(openPanel.panelKind == "open_panel" && openPanel.surfaceKind == "sheet"
                     && openPanel.fallback == ownedSheet.fallback && openPanel.guidance == ownedSheet.guidance,
                     "an exact stable open-panel identifier classifies the panel without changing fallback eligibility")

        let unstableOpenPanelMembership = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierBefore: "open-panel", panelIdentifierAfter: "open-panel",
                                         panelIdentifierReadAvailable: true)
        ], stable: false)
        precondition(unstableOpenPanelMembership.status == "unavailable"
                     && unstableOpenPanelMembership.panelKind == "unknown",
                     "an exact identifier cannot classify a surface whose owner membership snapshot changed")

        let savePanel = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXDialog",
                                         panelIdentifierBefore: "save-panel", panelIdentifierAfter: "save-panel",
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        precondition(savePanel.panelKind == "save_panel" && savePanel.surfaceKind == "dialog",
                     "an exact stable save-panel identifier classifies a generic AXDialog surface")

        let missingPanelIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        let unsupportedPanelIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierBefore: nil, panelIdentifierAfter: nil,
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        let unrecognizedPanelIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierBefore: "localized-open-dialog",
                                         panelIdentifierAfter: "localized-open-dialog",
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        precondition(missingPanelIdentifier.panelKind == "generic"
                     && unsupportedPanelIdentifier.panelKind == "generic"
                     && unrecognizedPanelIdentifier.panelKind == "generic",
                     "missing, unsupported, and unrecognized identifiers leave a verified panel generic")

        let unstablePanelIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierBefore: "open-panel", panelIdentifierAfter: "save-panel",
                                         panelIdentifierReadAvailable: false)
        ], stable: true)
        let unreadablePanelIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierReadAvailable: false)
        ], stable: true)
        let unstablePanelSurfaceIdentity = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet",
                                         panelIdentifierReadAvailable: true, surfaceIdentityStable: false)
        ], stable: true)
        precondition(unstablePanelIdentifier.status == "unavailable" && unstablePanelIdentifier.panelKind == "unknown"
                     && unreadablePanelIdentifier.status == "unavailable" && unreadablePanelIdentifier.panelKind == "unknown"
                     && unstablePanelSurfaceIdentity.status == "unavailable" && unstablePanelSurfaceIdentity.panelKind == "unknown",
                     "conflicting identifier, unreadable metadata, or unstable candidate identity cannot classify a panel")

        let genericDialog = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXDialog",
                                         panelIdentifierReadAvailable: true)
        ], stable: true)
        precondition(genericDialog == AXDialogInspectSummary(status: "found", surfaceKind: "dialog", ownerMatch: true),
                     "a direct same-process AXWindow with AXDialog subrole is reported generically")
        precondition(genericDialog.fallback == "computer_use_visual"
                     && genericDialog.guidance == AXDialogInspectSummary.visualFallbackGuidance,
                     "a generic panel kind keeps the same fixed background visual handoff")
        precondition(genericDialog.guidance?.contains("background:true") == true
                     && genericDialog.guidance?.contains("panel_kind comes from AXIdentifier") == true
                     && genericDialog.guidance?.contains("does not establish native panel behavior") == true,
                     "dialog guidance uses background screenshots and limits panel-kind claims to AXIdentifier")

        let unstableGenericDialog = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXDialog")
        ], stable: false)
        precondition(unstableGenericDialog == AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil),
                     "an unstable direct AXDialog observation is unavailable")
        precondition(unstableGenericDialog.fallback == nil && unstableGenericDialog.guidance == nil,
                     "an unstable dialog observation must not offer a visual fallback")

        let noSheet = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXButton"),
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXGroup")
        ], stable: true)
        precondition(noSheet == AXDialogInspectSummary(status: "none", surfaceKind: "none", ownerMatch: false),
                     "a complete stable scan may report that no directly attached sheet was found")
        precondition(noSheet.fallback == nil && noSheet.guidance == nil,
                     "a no-sheet result must not offer a visual fallback")

        let ordinaryWindow = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXStandardWindow")
        ], stable: true)
        precondition(ordinaryWindow == AXDialogInspectSummary(status: "none", surfaceKind: "none", ownerMatch: false),
                     "an ordinary direct AXWindow is not classified as a dialog")

        let crossProcessNonSheet = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXButton")
        ], stable: true)
        precondition(crossProcessNonSheet == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "a child from another process that is not a sheet must not be ignored as an empty result")
        precondition(crossProcessNonSheet.fallback == nil && crossProcessNonSheet.guidance == nil,
                     "an unknown owner relationship must not offer a visual fallback")

        let crossProcessDialog = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXWindow", subrole: "AXDialog")
        ], stable: true)
        precondition(crossProcessDialog == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "a cross-process AXDialog is not accepted without sheet-specific parent proof")
        precondition(crossProcessDialog.fallback == nil && crossProcessDialog.guidance == nil,
                     "an unknown cross-process dialog must not offer a visual fallback")

        let ownedSheetWithCrossProcessNonSheet = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet"),
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXButton")
        ], stable: true)
        precondition(ownedSheetWithCrossProcessNonSheet == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "a foreign non-sheet child must not be hidden by a same-process sheet")
        precondition(ownedSheetWithCrossProcessNonSheet.fallback == nil
                     && ownedSheetWithCrossProcessNonSheet.guidance == nil,
                     "an ambiguous mixed-process surface must not offer a visual fallback")

        let sheetAndDialog = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet"),
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXDialog")
        ], stable: true)
        precondition(sheetAndDialog == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "a sheet and generic dialog together are ambiguous")
        precondition(sheetAndDialog.fallback == nil && sheetAndDialog.guidance == nil,
                     "ambiguous sheet/dialog surfaces must not offer a visual fallback")

        let crossProcess = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: false, processStartStable: true)
        ], stable: true)
        precondition(crossProcess == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "a cross-process sheet with a different AXParent must not be classified")
        precondition(crossProcess.fallback == nil && crossProcess.guidance == nil,
                     "a foreign sheet with an unproven owner must not offer a visual fallback")

        let crossProcessOwnedSheet = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: true,
                                         panelIdentifierReadAvailable: true,
                                         parentMatchesOwnerAfterIdentifier: true,
                                         processStartStableAfterIdentifier: true)
        ], stable: true)
        precondition(crossProcessOwnedSheet == AXDialogInspectSummary(status: "found", surfaceKind: "sheet", ownerMatch: true),
                     "a cross-process sheet is accepted only with exact parent and stable process-start evidence")
        precondition(crossProcessOwnedSheet.fallback == "computer_use_visual"
                     && crossProcessOwnedSheet.guidance == AXDialogInspectSummary.visualFallbackGuidance,
                     "a verified cross-process owner-bound sheet receives the fixed background handoff")

        let changedParentAfterIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: true,
                                         panelIdentifierReadAvailable: true,
                                         parentMatchesOwnerAfterIdentifier: false,
                                         processStartStableAfterIdentifier: true)
        ], stable: true)
        let unreadableParentAfterIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: true,
                                         panelIdentifierReadAvailable: true,
                                         parentMatchesOwnerAfterIdentifier: nil,
                                         processStartStableAfterIdentifier: true)
        ], stable: true)
        let unstableProcessStartAfterIdentifier = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: true,
                                         panelIdentifierReadAvailable: true,
                                         parentMatchesOwnerAfterIdentifier: true,
                                         processStartStableAfterIdentifier: false)
        ], stable: true)
        precondition(changedParentAfterIdentifier.status == "unknown"
                     && changedParentAfterIdentifier.panelKind == "unknown"
                     && changedParentAfterIdentifier.fallback == nil
                     && unreadableParentAfterIdentifier.status == "unavailable"
                     && unreadableParentAfterIdentifier.panelKind == "unknown"
                     && unreadableParentAfterIdentifier.fallback == nil
                     && unstableProcessStartAfterIdentifier.status == "unknown"
                     && unstableProcessStartAfterIdentifier.panelKind == "unknown",
                     "a second parent mismatch or unstable identity is unknown; an unreadable second parent fails closed")

        let missingParent = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: nil, processStartStable: true)
        ], stable: true)
        precondition(missingParent == AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil),
                     "a cross-process sheet with no readable parent is unavailable")
        precondition(missingParent.fallback == nil && missingParent.guidance == nil,
                     "an unavailable ownership read must not offer a visual fallback")

        let unstableProcess = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: false)
        ], stable: true)
        precondition(unstableProcess == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "a process identity that changes around AXParent reading is not trusted")
        precondition(unstableProcess.fallback == nil && unstableProcess.guidance == nil,
                     "an unstable foreign sheet must not offer a visual fallback")

        let missingProcessStart = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: nil)
        ], stable: true)
        precondition(missingProcessStart == AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil),
                     "an unreadable process start identity is unavailable")
        precondition(missingProcessStart.fallback == nil && missingProcessStart.guidance == nil,
                     "an unavailable process identity must not offer a visual fallback")

        let unreadable = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: nil)
        ], stable: true)
        precondition(unreadable == AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil),
                     "an unreadable direct child role must not become a negative result")

        let changed = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet")
        ], stable: false)
        precondition(changed == AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil),
                     "an owner child list that changes during inspection is not a verified relationship")

        let multiple = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXSheet"),
            AXDialogInspectChildEvidence(processMatchesOwner: false, role: "AXSheet",
                                         parentMatchesOwner: true, processStartStable: true)
        ], stable: true)
        precondition(multiple == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "multiple direct sheets are ambiguous")
        precondition(multiple.fallback == nil && multiple.guidance == nil,
                     "ambiguous sheets must not offer a visual fallback")

        let multipleDialogs = AXDialogInspectSummary.summarize(ownerVerified: true, children: [
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXDialog"),
            AXDialogInspectChildEvidence(processMatchesOwner: true, role: "AXWindow", subrole: "AXDialog")
        ], stable: true)
        precondition(multipleDialogs == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "multiple direct dialogs are ambiguous")
        precondition(multipleDialogs.fallback == nil && multipleDialogs.guidance == nil,
                     "ambiguous dialogs must not offer a visual fallback")

        let wrongOwner = AXDialogInspectSummary.summarize(ownerVerified: false, children: [], stable: true)
        precondition(wrongOwner == AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil),
                     "an unverified owner cannot establish a result")
        precondition(wrongOwner.fallback == nil && wrongOwner.guidance == nil,
                     "an unverified owner must not offer a visual fallback")

        precondition(AXDialogFilenameInspection.exactBoolean(nil) == false
                     && AXDialogFilenameInspection.exactBoolean(NSNumber(value: true)) == true
                     && AXDialogFilenameInspection.exactBoolean(NSNumber(value: false)) == false
                     && AXDialogFilenameInspection.exactBoolean(NSNumber(value: 1)) == nil
                     && AXDialogFilenameInspection.exactBoolean("true") == nil,
                     "only an exact JSON boolean may opt in to filename inspection")

        let privatePath = "/private/tmp/MACCONTROL_FULL_PATH_SENTINEL/selected-document.txt"
        let defaultFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: privatePath)
        ])
        let defaultFilenameResult = AXDialogFilenameInspection.inspectStable(
            requested: false, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: defaultFilenameFixture.reader)
        precondition(defaultFilenameResult == .notRequested
                     && defaultFilenameFixture.childrenReads == 0
                     && defaultFilenameFixture.selectedChildrenReads == 0
                     && defaultFilenameFixture.filenameReads == 0,
                     "default filename inspection performs no filename-related AX reads")

        let openFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1, 2], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: privatePath),
            2: DialogFilenameEvidenceNode(filename: "/private/tmp/NOT_SELECTED_SENTINEL.txt")
        ])
        let openFilenameResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: openFilenameFixture.reader)
        precondition(openFilenameResult == AXDialogFilenameInspectionResult(status: "found",
                                                                             filenames: ["selected-document.txt"]),
                     "only exact AXSelectedChildren nodes contribute sanitized AXFilename basenames")
        let serializedFilenameResult = String(data: try! JSONSerialization.data(
            withJSONObject: ["filenames": openFilenameResult.filenames], options: [.sortedKeys]), encoding: .utf8)!
        precondition(!serializedFilenameResult.contains("MACCONTROL_FULL_PATH_SENTINEL")
                     && !serializedFilenameResult.contains(privatePath)
                     && !serializedFilenameResult.contains("NOT_SELECTED_SENTINEL")
                     && openFilenameFixture.filenameReads == 2,
                     "stable inspection reads selected AXFilename twice but returns only basename without sentinels")
        precondition(openFilenameFixture.fileOperations == 0 && openFilenameFixture.actionDispatches == 0,
                     "filename inspection performs no file operation or action dispatch")

        let noneFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1]),
            1: DialogFilenameEvidenceNode()
        ])
        let noneFilenameResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: noneFilenameFixture.reader)
        precondition(noneFilenameResult.status == "none"
                     && noneFilenameFixture.childrenReads == 4
                     && noneFilenameFixture.selectedChildrenReads == 4
                     && noneFilenameFixture.filenameReads == 0,
                     "a stable empty selection is confirmed with a second bounded tree pass and no filename reads")

        let unsupportedSelectionPath = "/private/tmp/UNSUPPORTED_PARENT_SENTINEL/selected.txt"
        let unsupportedParentsFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildrenRead: .unsupported),
            1: DialogFilenameEvidenceNode(children: [2], selectedChildrenRead: .unsupported),
            2: DialogFilenameEvidenceNode(children: [3], selectedChildren: [3]),
            3: DialogFilenameEvidenceNode(filename: unsupportedSelectionPath,
                                          selectedChildrenRead: .unsupported)
        ])
        let unsupportedParentsResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: unsupportedParentsFixture.reader)
        precondition(unsupportedParentsResult == AXDialogFilenameInspectionResult(status: "found",
                                                                                  filenames: ["selected.txt"])
                     && unsupportedParentsFixture.filenameReads == 2,
                     "unsupported selection attributes on parent nodes do not block a selected descendant")

        let unsupportedChildLeafFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1, 2], selectedChildrenRead: .absent),
            1: DialogFilenameEvidenceNode(childrenRead: .unsupported,
                                          selectedChildrenRead: .unsupported),
            2: DialogFilenameEvidenceNode(children: [3], selectedChildren: [3]),
            3: DialogFilenameEvidenceNode(filename: "/private/tmp/UNSUPPORTED_CHILD_SENTINEL/row.txt",
                                          childrenRead: .unsupported,
                                          selectedChildrenRead: .unsupported)
        ])
        let unsupportedChildLeafResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: unsupportedChildLeafFixture.reader)
        precondition(unsupportedChildLeafResult == AXDialogFilenameInspectionResult(status: "found",
                                                                                     filenames: ["row.txt"])
                     && unsupportedChildLeafFixture.filenameReads == 2,
                     "an unsupported leaf AXChildren attribute does not block a selected sibling container")

        let allUnsupportedSelectionFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildrenRead: .unsupported),
            1: DialogFilenameEvidenceNode(selectedChildrenRead: .unsupported)
        ])
        let allUnsupportedSelectionResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: allUnsupportedSelectionFixture.reader)
        precondition(allUnsupportedSelectionResult.status == "unavailable"
                     && allUnsupportedSelectionResult.filenames.isEmpty
                     && allUnsupportedSelectionFixture.filenameReads == 0,
                     "a traversal with no readable selection evidence is unavailable rather than none")

        let changingUnsupportedSelectionFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildrenRead: .unsupported),
            1: DialogFilenameEvidenceNode(children: [2], selectedChildren: [2]),
            2: DialogFilenameEvidenceNode(filename: "/private/tmp/selected.txt",
                                          selectedChildrenRead: .unsupported)
        ])
        changingUnsupportedSelectionFixture.afterFirstFilenameRead = {
            changingUnsupportedSelectionFixture.nodes[0]?.selectedChildrenRead = .absent
        }
        let changingUnsupportedSelectionResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: changingUnsupportedSelectionFixture.reader)
        precondition(changingUnsupportedSelectionResult.status == "unknown"
                     && changingUnsupportedSelectionResult.filenames.isEmpty
                     && changingUnsupportedSelectionFixture.filenameReads == 2,
                     "a change from unsupported to absent selection evidence fails the two-pass comparison")

        let changingChildrenOutcomeFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: "/private/tmp/children-change.txt",
                                          childrenRead: .unsupported,
                                          selectedChildrenRead: .unsupported)
        ])
        changingChildrenOutcomeFixture.afterFirstFilenameRead = {
            changingChildrenOutcomeFixture.nodes[1]?.childrenRead = .absent
        }
        let changingChildrenOutcomeResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: changingChildrenOutcomeFixture.reader)
        precondition(changingChildrenOutcomeResult.status == "unknown"
                     && changingChildrenOutcomeResult.filenames.isEmpty
                     && changingChildrenOutcomeFixture.filenameReads == 2,
                     "a leaf AXChildren outcome change fails the two-pass comparison")

        let sameBasename = "selected.pdf"
        let changingSelectionFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1, 2], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: "/private/tmp/first/\(sameBasename)"),
            2: DialogFilenameEvidenceNode(filename: "/private/tmp/second/\(sameBasename)")
        ])
        changingSelectionFixture.afterFirstFilenameRead = { [unowned changingSelectionFixture] in
            changingSelectionFixture.nodes[0]?.selectedChildren = [2]
        }
        let changingSelectionResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: changingSelectionFixture.reader)
        precondition(changingSelectionResult.status == "unknown"
                     && changingSelectionResult.filenames.isEmpty
                     && changingSelectionFixture.filenameReads == 2,
                     "a selection change is unknown even when both selected nodes expose the same basename")

        let changingFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: "/private/tmp/first/selected.pdf")
        ])
        changingFilenameFixture.afterFirstFilenameRead = { [unowned changingFilenameFixture] in
            changingFilenameFixture.nodes[1]?.filename = "/private/tmp/second/selected.pdf"
        }
        let changingFilenameResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: changingFilenameFixture.reader)
        precondition(changingFilenameResult.status == "unknown"
                     && changingFilenameResult.filenames.isEmpty
                     && changingFilenameFixture.filenameReads == 2,
                     "an AXFilename path change is unknown even when its basename is unchanged")

        let secondPassReadFailureFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: "/private/tmp/selected.pdf")
        ])
        secondPassReadFailureFixture.afterFirstFilenameRead = { [unowned secondPassReadFailureFixture] in
            secondPassReadFailureFixture.nodes[0]?.selectedChildrenRead = .unavailable
        }
        let secondPassReadFailureResult = AXDialogFilenameInspection.inspectStable(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: secondPassReadFailureFixture.reader)
        precondition(secondPassReadFailureResult.status == "unavailable"
                     && secondPassReadFailureResult.filenames.isEmpty,
                     "a failed read in the stability pass remains unavailable instead of becoming unknown")

        let fileURLFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: "file:///private/tmp/URL_PATH_SENTINEL/url-selected.pdf")
        ])
        let fileURLResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: fileURLFixture.reader)
        precondition(fileURLResult == AXDialogFilenameInspectionResult(status: "found",
                                                                        filenames: ["url-selected.pdf"]),
                     "a file URL AXFilename is reduced to its last path component without filesystem access")

        let legalPunctuationFilename = "report:final\\draft.txt"
        let punctuationFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: legalPunctuationFilename)
        ])
        let punctuationFilenameResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: punctuationFilenameFixture.reader)
        precondition(punctuationFilenameResult == AXDialogFilenameInspectionResult(
            status: "found", filenames: [legalPunctuationFilename]),
                     "legal colon and backslash characters in raw AXFilename values are preserved")

        let noReadFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [1]),
            1: DialogFilenameEvidenceNode(filename: privatePath)
        ])
        for (ownerVerified, surfaceStable, panelKind) in [
            (false, true, "open_panel"), (true, false, "open_panel"),
            (true, true, "generic"), (true, true, "save_panel")
        ] {
            let result = AXDialogFilenameInspection.inspect(
                requested: true, ownerVerified: ownerVerified, surfaceStable: surfaceStable,
                panelKind: panelKind, surface: 0, reader: noReadFilenameFixture.reader)
            precondition(result.status == "unavailable" && result.filenames.isEmpty,
                         "unverified, unstable, or generically classified surfaces fail closed")
        }
        precondition(noReadFilenameFixture.childrenReads == 0
                     && noReadFilenameFixture.selectedChildrenReads == 0
                     && noReadFilenameFixture.filenameReads == 0,
                     "unsupported surfaces cause zero filename-related AX reads")

        let ambiguousFilenameFixture = DialogFilenameEvidenceFixture(nodes: [
            0: DialogFilenameEvidenceNode(children: [1], selectedChildren: [2]),
            1: DialogFilenameEvidenceNode(filename: "/private/tmp/AMBIGUOUS_SENTINEL.txt"),
            2: DialogFilenameEvidenceNode(filename: "/private/tmp/AMBIGUOUS_SENTINEL.txt")
        ])
        let ambiguousFilenameResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: ambiguousFilenameFixture.reader)
        precondition(ambiguousFilenameResult.status == "unknown" && ambiguousFilenameResult.filenames.isEmpty
                     && ambiguousFilenameFixture.filenameReads == 0,
                     "selected AX nodes outside the exact direct-child list are ambiguous and never read")

        for unreadableSelection in [AXDialogFilenameRead<[Int]>.unavailable, .unsupported] {
            let unreadableNodes: [Int: DialogFilenameEvidenceNode] = [
                0: DialogFilenameEvidenceNode(selectedChildrenRead: unreadableSelection)
            ]
            let unreadableFilenameFixture = DialogFilenameEvidenceFixture(nodes: unreadableNodes)
            let unreadableFilenameResult = AXDialogFilenameInspection.inspect(
                requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
                surface: 0, reader: unreadableFilenameFixture.reader)
            precondition(unreadableFilenameResult.status == "unavailable"
                         && unreadableFilenameResult.filenames.isEmpty
                         && unreadableFilenameFixture.filenameReads == 0,
                         "unreadable or unsupported selection evidence is unavailable without partial names")
        }

        var tooManyChildren = [Int: DialogFilenameEvidenceNode]()
        tooManyChildren[0] = DialogFilenameEvidenceNode(children: Array(1...65))
        for id in 1...65 { tooManyChildren[id] = DialogFilenameEvidenceNode() }
        let tooManyChildrenFixture = DialogFilenameEvidenceFixture(nodes: tooManyChildren)
        let tooManyChildrenResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: tooManyChildrenFixture.reader)
        precondition(tooManyChildrenResult.status == "unknown" && tooManyChildrenResult.filenames.isEmpty
                     && tooManyChildrenFixture.filenameReads == 0,
                     "a direct-child traversal beyond its fixed limit fails closed")

        var tooManyNodes = [Int: DialogFilenameEvidenceNode]()
        tooManyNodes[0] = DialogFilenameEvidenceNode(children: Array(1...64))
        for id in 1...64 {
            let firstGrandchild = 65 + ((id - 1) * 2)
            let grandchildren = id <= 32 ? [firstGrandchild, firstGrandchild + 1] : []
            tooManyNodes[id] = DialogFilenameEvidenceNode(children: grandchildren)
            for child in grandchildren { tooManyNodes[child] = DialogFilenameEvidenceNode() }
        }
        let tooManyNodesFixture = DialogFilenameEvidenceFixture(nodes: tooManyNodes)
        let tooManyNodesResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: tooManyNodesFixture.reader)
        precondition(tooManyNodesResult.status == "unknown" && tooManyNodesResult.filenames.isEmpty
                     && tooManyNodesFixture.filenameReads == 0,
                     "a complete traversal beyond the node budget fails closed")

        var tooDeep = [Int: DialogFilenameEvidenceNode]()
        for id in 0..<8 {
            tooDeep[id] = DialogFilenameEvidenceNode(children: id < 7 ? [id + 1] : [],
                                                     selectedChildren: id == 7 ? [7] : [],
                                                     filename: id == 7 ? "/private/tmp/DEPTH_SENTINEL.txt" : nil)
        }
        let tooDeepFixture = DialogFilenameEvidenceFixture(nodes: tooDeep)
        let tooDeepResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: tooDeepFixture.reader)
        precondition(tooDeepResult.status == "unknown" && tooDeepResult.filenames.isEmpty
                     && tooDeepFixture.filenameReads == 0,
                     "a selection beyond the traversal depth limit fails closed")

        var wrongProcessNodes = [Int: DialogFilenameEvidenceNode]()
        wrongProcessNodes[0] = DialogFilenameEvidenceNode(children: [1], selectedChildren: [1])
        wrongProcessNodes[1] = DialogFilenameEvidenceNode(filename: "/private/tmp/FOREIGN_SENTINEL.txt", processID: 99)
        let wrongProcessFixture = DialogFilenameEvidenceFixture(nodes: wrongProcessNodes)
        let wrongProcessResult = AXDialogFilenameInspection.inspect(
            requested: true, ownerVerified: true, surfaceStable: true, panelKind: "open_panel",
            surface: 0, reader: wrongProcessFixture.reader)
        precondition(wrongProcessResult.status == "unknown" && wrongProcessResult.filenames.isEmpty
                     && wrongProcessFixture.filenameReads == 0,
                     "a selected node outside the verified surface process is rejected before filename reads")

        testRealOpenPanelLayout()
        testRealIconViewLayout()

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

    /// The macOS 27.3 list view: a long sidebar outline, and file rows whose name is a text field in the first cell.
    private static func testRealOpenPanelLayout() {
        typealias Node = DialogFilenameEvidenceNode
        func panel(selectedFiles: [Int], sidebarSelection: [Int] = [101]) -> DialogFilenameEvidenceFixture {
            var nodes: [Int: Node] = [
                0: Node(children: [1], role: "AXSheet"),
                1: Node(children: [2, 3], role: "AXSplitGroup"),
                2: Node(children: [10], role: "AXScrollArea"),
                3: Node(children: [4], role: "AXSplitGroup"),
                4: Node(children: [20], role: "AXScrollArea"),
                10: Node(children: Array(101...180), childrenRead: .limitExceeded, role: "AXOutline",
                         selectedRowsRead: .value(sidebarSelection)),
                20: Node(children: [201, 202], childrenRead: .limitExceeded, role: "AXOutline",
                         selectedRowsRead: .value(selectedFiles)),
                101: Node(children: [102], role: "AXRow"),
                102: Node(children: [103], role: "AXCell"),
                103: Node(role: "AXStaticText", shown: "SIDEBAR_SENTINEL"),
            ]
            for row in [201, 202] {
                nodes[row] = Node(children: [row * 10, row * 10 + 1], role: "AXRow")
                nodes[row * 10] = Node(children: [row * 100, row * 100 + 1], role: "AXCell")
                nodes[row * 10 + 1] = Node(children: [row * 100 + 2], role: "AXCell")
                nodes[row * 100] = Node(role: "AXImage")
                nodes[row * 100 + 1] = Node(role: "AXTextField", shown: "file-\(row).txt")
                nodes[row * 100 + 2] = Node(role: "AXStaticText", shown: "SIZE_SENTINEL")
            }
            return DialogFilenameEvidenceFixture(nodes: nodes)
        }
        func inspect(_ fixture: DialogFilenameEvidenceFixture) -> AXDialogFilenameInspectionResult {
            AXDialogFilenameInspection.inspectStable(requested: true, ownerVerified: true, surfaceStable: true,
                                                     panelKind: "open_panel", surface: 0, reader: fixture.reader)
        }

        let one = panel(selectedFiles: [201])
        precondition(inspect(one) == AXDialogFilenameInspectionResult(status: "found", filenames: ["file-201.txt"]),
                     "a selected file row is named by its only text field; the sidebar's selected folder is no file")
        precondition(one.shownReads == [20101, 20101], "only the selected row's name field may have its text read")
        precondition(inspect(panel(selectedFiles: [201, 202])).filenames == ["file-201.txt", "file-202.txt"],
                     "every selected file is reported")
        precondition(inspect(panel(selectedFiles: [])).status == "none", "a selected folder in the sidebar is not a file")

        let attribute = panel(selectedFiles: [201])
        attribute.nodes[20101]?.filename = "/private/tmp/PATH_SENTINEL/real.txt"
        precondition(inspect(attribute).filenames == ["real.txt"] && attribute.shownReads.isEmpty,
                     "AXFilename inside the row wins over the shown name")

        let changing = panel(selectedFiles: [201])
        changing.afterFirstFilenameRead = { [unowned changing] in changing.nodes[20]?.selectedRowsRead = .value([202]) }
        precondition(inspect(changing).status == "unknown", "a row selection that changes between passes is unknown")

        let twoFields = panel(selectedFiles: [201])
        twoFields.nodes[20102]?.role = "AXTextField"
        precondition(inspect(twoFields).status == "unknown", "two name fields in one row are ambiguous")

        let slash = panel(selectedFiles: [201])
        slash.nodes[20101]?.shown = "a/b.txt"
        precondition(inspect(slash).status == "unavailable", "a shown name with a slash must not be cut to its last part")

        let foreign = panel(selectedFiles: [201])
        foreign.nodes[20101]?.processID = 43
        precondition(inspect(foreign).status == "unknown" && foreign.shownReads.isEmpty,
                     "text of another process is never read")

        for (read, status) in [(AXDialogFilenameRead<[Int]>.unsupported, "unavailable"), (.unavailable, "unavailable"),
                               (.limitExceeded, "unknown")] {
            let failed = panel(selectedFiles: [])
            failed.nodes[20]?.selectedRowsRead = read
            precondition(inspect(failed).status == status, "a row list without a readable selection fails closed")
        }

        let service = "/System/Library/Frameworks/AppKit.framework/Versions/C/XPCServices/"
            + "com.apple.appkit.xpc.openAndSavePanelService.xpc/Contents/MacOS/com.apple.appkit.xpc.openAndSavePanelService"
        precondition(AXDialogFilenameInspection.isPanelServicePath(service))
        for path in ["/private/tmp" + service, service + "2", service.replacingOccurrences(of: "openAndSave", with: "font"),
                     "/System/Library/Frameworks/AppKit.framework/../../../.." + service] {
            precondition(!AXDialogFilenameInspection.isPanelServicePath(path), "only the system's own panel service is accepted")
        }
    }

    /// The macOS 27.3 icon view: the outer list reports selected icons that are children of its section list.
    private static func testRealIconViewLayout() {
        typealias Node = DialogFilenameEvidenceNode
        func panel(selected: [Int]) -> DialogFilenameEvidenceFixture {
            var nodes: [Int: Node] = [
                0: Node(children: [1], role: "AXSheet"),
                1: Node(children: [2, 3], role: "AXSplitGroup"),
                2: Node(role: "AXOutline", selectedRowsRead: .value([50])),
                50: Node(children: [51], role: "AXRow"),
                51: Node(role: "AXImage", shown: "SIDEBAR_SENTINEL"),
                3: Node(children: [4], role: "AXScrollArea"),
                4: Node(children: [5], selectedChildren: selected, role: "AXList"),
                5: Node(children: [10, 20], role: "AXList"),
            ]
            for icon in [10, 20] {
                nodes[icon] = Node(children: [icon + 1], role: "AXGroup")
                nodes[icon + 1] = Node(role: "AXImage", shown: "icon-\(icon).txt")
            }
            return DialogFilenameEvidenceFixture(nodes: nodes)
        }
        func inspect(_ fixture: DialogFilenameEvidenceFixture) -> AXDialogFilenameInspectionResult {
            AXDialogFilenameInspection.inspectStable(requested: true, ownerVerified: true, surfaceStable: true,
                                                     panelKind: "open_panel", surface: 0, reader: fixture.reader)
        }

        let one = panel(selected: [10])
        precondition(inspect(one) == AXDialogFilenameInspectionResult(status: "found", filenames: ["icon-10.txt"]),
                     "a selected icon is named by the title of its image")
        precondition(one.shownReads == [11, 11], "no title of another icon or of a sidebar folder may be read")
        precondition(inspect(panel(selected: [10, 20])).filenames == ["icon-10.txt", "icon-20.txt"])
        precondition(inspect(panel(selected: [])).status == "none", "no selected icon is no file")

        let direct = panel(selected: [11])
        precondition(inspect(direct).filenames == ["icon-10.txt"], "the image itself may be the selected element")

        let twoTitles = panel(selected: [10])
        twoTitles.nodes[10]?.children = [11, 21]
        precondition(inspect(twoTitles).status == "unknown", "two titled images in one icon are ambiguous")

        let tab = panel(selected: [])
        tab.nodes[1]?.selectedChildren = [3]
        tab.nodes[3] = Node(children: [4], role: "AXGroup")
        tab.nodes[4] = Node(role: "AXImage", shown: "TAB_SENTINEL")
        precondition(inspect(tab).status == "unavailable" && tab.shownReads.isEmpty,
                     "an image title outside an icon list is not a file name")

        let untitled = panel(selected: [10])
        untitled.nodes[11]?.shown = nil
        precondition(inspect(untitled).status == "unavailable", "a selected icon without a name is not 'none'")

        let foreign = panel(selected: [10])
        foreign.nodes[10]?.processID = 43
        precondition(inspect(foreign).status == "unknown" && foreign.shownReads.isEmpty)

        let columns = panel(selected: [10])
        columns.nodes[3]?.role = "AXBrowser"
        precondition(inspect(columns).status == "unknown" && columns.shownReads.isEmpty,
                     "column view, which selects a folder in every column, is not guessed")
    }
}
