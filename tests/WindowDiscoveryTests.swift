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
