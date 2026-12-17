import Foundation

// Results of reading an app's Accessibility window attributes. Missing or unsupported optional attributes are
// normal; other errors make a negative window/search result incomplete.
enum AXWindowReadStatus: Equatable {
    case success
    case noValue
    case unsupported
    case readError
    case appNotAnswering
}

struct AXWindowPageRange {
    let offset: Int
    let count: Int
    let nextOffset: Int?
    let remaining: Int
}

struct AXWindowRoleCandidate<Element> {
    let element: Element
    let role: String?
    let status: AXWindowReadStatus
}

enum AXWindowDiscovery {
    // Keep focus and main windows first, then AXWindows order. The caller separately checks AXChildren when the
    // standard sources yield no confirmed windows.
    static func ordered<Element>(focused: Element?, main: Element?, windows: [Element], fallbackChildren: [Element],
                                 equals: (Element, Element) -> Bool) -> [Element] {
        var result: [Element] = []
        let candidates = [focused, main].compactMap { $0 } + windows
        for element in candidates.isEmpty ? fallbackChildren : candidates {
            if !result.contains(where: { equals($0, element) }) { result.append(element) }
        }
        return result
    }

    // Only confirmed AXWindow roles may enter the window list or window refs. Other successfully read roles are
    // ordinary elements; callers can retain them as separate search roots. An unreadable role makes discovery partial.
    static func verifiedWindows<Element>(candidates: [AXWindowRoleCandidate<Element>], windowRole: String,
                                         includeOtherRoles: (Element) -> Bool = { _ in false },
                                         equals: (Element, Element) -> Bool)
        -> (elements: [Element], otherSearchRoots: [Element], statuses: [AXWindowReadStatus]) {
        var elements: [Element] = []
        var otherSearchRoots: [Element] = []
        var statuses: [AXWindowReadStatus] = []
        for candidate in candidates {
            switch candidate.status {
            case .success:
                if candidate.role == windowRole {
                    if !elements.contains(where: { equals($0, candidate.element) }) { elements.append(candidate.element) }
                } else if includeOtherRoles(candidate.element),
                          !otherSearchRoots.contains(where: { equals($0, candidate.element) }) {
                    otherSearchRoots.append(candidate.element)
                }
            case .readError, .appNotAnswering:
                statuses.append(candidate.status)
            case .noValue, .unsupported:
                // These are only normal for optional window attributes, not for an element role read.
                statuses.append(.readError)
            }
        }
        return (elements, otherSearchRoots, statuses)
    }

    // Errors from any required window query are retained even when another attribute yielded usable windows.
    // A timeout is the most useful explanation when both kinds of error occurred.
    static func stoppedBy(_ statuses: [AXWindowReadStatus]) -> String? {
        if statuses.contains(.appNotAnswering) { return "app_not_answering" }
        if statuses.contains(.readError) { return "read_error" }
        return nil
    }

    // Compute a bounded direct-child range before asking AX to copy any values.
    static func pageRange(totalCount: Int, offset: Int, limit: Int) -> AXWindowPageRange {
        let start = min(max(offset, 0), max(totalCount, 0))
        let count = min(max(totalCount - start, 0), max(limit, 0))
        let end = start + count
        return AXWindowPageRange(offset: start, count: count, nextOffset: count > 0 && end < totalCount ? end : nil,
                                 remaining: max(totalCount - end, 0))
    }

    // Callers increment observedCount for each candidate and stop only when a candidate beyond the cap exists.
    static func hasExceededLimit(observedCount: Int, limit: Int) -> Bool {
        observedCount > max(limit, 0)
    }

    // mac_wait may only report absent after every required window and tree read succeeded.
    static func confirmsAbsent(matchCount: Int, complete: Bool) -> Bool {
        matchCount == 0 && complete
    }

    // Reaching the requested match count is complete only if no queued root/sibling or current child remains.
    static func searchLimitHasUnvisitedElements(hasQueuedElements: Bool, currentHasChildren: Bool) -> Bool {
        hasQueuedElements || currentHasChildren
    }
}

struct AXDialogInspectChildEvidence: Equatable {
    // nil means AX did not let the caller establish the child's process.
    let processMatchesOwner: Bool?
    let processID: Int32?
    // nil means the role could not be read. Callers must not infer absence from it.
    let role: String?
    // Only read for a direct same-process AXWindow; AXDialog is a surface shape, with panel kind classified separately.
    let subrole: String?
    // Required only for an AXSheet hosted by a different process.
    let parentMatchesOwner: Bool?
    // Whether that other process had the same start identity before and after reading AXParent.
    let processStartStable: Bool?
    // Rechecked after the second candidate AXIdentifier read for a cross-process AXSheet.
    var parentMatchesOwnerAfterIdentifier: Bool?
    var processStartStableAfterIdentifier: Bool?
    // Read only on the single verified candidate surface. Nil means AXIdentifier had no string value.
    var panelIdentifierBefore: String?
    var panelIdentifierAfter: String?
    // Both bounded reads succeeded with the same value; nil means absent/unsupported on both reads.
    var panelIdentifierReadAvailable: Bool
    var surfaceIdentityStable: Bool

    init(processMatchesOwner: Bool?, role: String?, subrole: String? = nil,
         parentMatchesOwner: Bool? = nil,
         processStartStable: Bool? = nil,
         panelIdentifierBefore: String? = nil,
         panelIdentifierAfter: String? = nil,
         panelIdentifierReadAvailable: Bool = false,
         processID: Int32? = nil,
         surfaceIdentityStable: Bool = true,
         parentMatchesOwnerAfterIdentifier: Bool? = nil,
         processStartStableAfterIdentifier: Bool? = nil) {
        self.processMatchesOwner = processMatchesOwner
        self.processID = processID
        self.role = role
        self.subrole = subrole
        self.parentMatchesOwner = parentMatchesOwner
        self.processStartStable = processStartStable
        self.parentMatchesOwnerAfterIdentifier = parentMatchesOwnerAfterIdentifier
        self.processStartStableAfterIdentifier = processStartStableAfterIdentifier
        self.panelIdentifierBefore = panelIdentifierBefore
        self.panelIdentifierAfter = panelIdentifierAfter
        self.panelIdentifierReadAvailable = panelIdentifierReadAvailable
        self.surfaceIdentityStable = surfaceIdentityStable
    }
}

struct AXDialogInspectSummary: Equatable {
    let status: String
    let surfaceKind: String
    let ownerMatch: Bool?
    let panelKind: String

    init(status: String, surfaceKind: String, ownerMatch: Bool?, panelKind: String? = nil) {
        self.status = status
        self.surfaceKind = surfaceKind
        self.ownerMatch = ownerMatch
        if let panelKind {
            self.panelKind = panelKind
        } else if status == "found" && ownerMatch == true
                    && (surfaceKind == "sheet" || surfaceKind == "dialog") {
            self.panelKind = "generic"
        } else if status == "none" {
            self.panelKind = "none"
        } else {
            self.panelKind = "unknown"
        }
    }

    static let visualFallbackKind = "computer_use_visual"
    static let visualFallbackGuidance = "For a found owner-bound direct sheet or same-process AXDialog only, call mac_computer_use with the same app, action=screenshot, background:true. Inspect the returned image only for visual positioning; if the panel or target control is not visible, stop without sending input. Then use its fresh screenshot_id for one background visual action with the same app and background:true, using coordinates from that image when needed. Inspect every returned image before the next action and use only its fresh screenshot_id; never reuse an AX ref or screenshot ID. Do not read panel contents or perform file operations. panel_kind comes from AXIdentifier and does not establish native panel behavior, selected item, or action effect."

    // Only a found, owner-verified direct sheet or same-process AXDialog gets the fixed visual handoff.
    // AXDialog fallback eligibility is independent of its AXIdentifier-derived panel kind.
    var fallback: String? {
        status == "found" && ownerMatch == true && (surfaceKind == "sheet" || surfaceKind == "dialog")
            ? Self.visualFallbackKind : nil
    }
    var guidance: String? {
        status == "found" && ownerMatch == true && (surfaceKind == "sheet" || surfaceKind == "dialog")
            ? Self.visualFallbackGuidance : nil
    }

    static func summarize(ownerVerified: Bool, children: [AXDialogInspectChildEvidence]?, stable: Bool)
        -> AXDialogInspectSummary {
        guard ownerVerified else {
            return AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard stable, let children else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard children.allSatisfy({ $0.processMatchesOwner != nil }) else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard children.allSatisfy({ $0.role != nil }) else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard !children.contains(where: { $0.processMatchesOwner == false && $0.role != "AXSheet" }) else {
            return AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil)
        }
        let sheets = children.filter { $0.role == "AXSheet" }
        let dialogs = children.filter {
            $0.processMatchesOwner == true && $0.role == "AXWindow" && $0.subrole == "AXDialog"
        }
        guard sheets.count + dialogs.count <= 1 else {
            return AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard !sheets.isEmpty || !dialogs.isEmpty else {
            return AXDialogInspectSummary(status: "none", surfaceKind: "none", ownerMatch: false)
        }
        if let dialog = dialogs.first {
            guard dialog.processMatchesOwner == true else {
                return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
            }
            return verifiedSurfaceSummary(dialog, surfaceKind: "dialog")
        }
        guard let sheet = sheets.first, let processMatchesOwner = sheet.processMatchesOwner else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        if processMatchesOwner {
            return verifiedSurfaceSummary(sheet, surfaceKind: "sheet")
        }
        if sheet.parentMatchesOwner == false || sheet.processStartStable == false {
            return AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard sheet.parentMatchesOwner == true, sheet.processStartStable == true else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        if sheet.parentMatchesOwnerAfterIdentifier == false || sheet.processStartStableAfterIdentifier == false {
            return AXDialogInspectSummary(status: "unknown", surfaceKind: "unknown", ownerMatch: nil)
        }
        guard sheet.parentMatchesOwnerAfterIdentifier == true,
              sheet.processStartStableAfterIdentifier == true else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        return verifiedSurfaceSummary(sheet, surfaceKind: "sheet")
    }

    private static func verifiedSurfaceSummary(_ evidence: AXDialogInspectChildEvidence,
                                               surfaceKind: String) -> AXDialogInspectSummary {
        guard evidence.surfaceIdentityStable,
              evidence.panelIdentifierReadAvailable,
              evidence.panelIdentifierBefore == evidence.panelIdentifierAfter else {
            return AXDialogInspectSummary(status: "unavailable", surfaceKind: "unknown", ownerMatch: nil)
        }
        let panelKind: String
        if evidence.panelIdentifierBefore == "open-panel" {
            panelKind = "open_panel"
        } else if evidence.panelIdentifierBefore == "save-panel" {
            panelKind = "save_panel"
        } else {
            panelKind = "generic"
        }
        return AXDialogInspectSummary(status: "found", surfaceKind: surfaceKind, ownerMatch: true,
                                      panelKind: panelKind)
    }
}
