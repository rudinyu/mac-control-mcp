import Foundation
import CoreFoundation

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

enum AXDialogFilenameRead<Value> {
    case value(Value)
    case absent
    case unsupported
    case unavailable
    case limitExceeded
}

struct AXDialogFilenameReader<Element> {
    let children: (Element) -> AXDialogFilenameRead<[Element]>
    let selectedChildren: (Element) -> AXDialogFilenameRead<[Element]>
    let filename: (Element) -> AXDialogFilenameRead<String>
    let role: (Element) -> AXDialogFilenameRead<String>
    let selectedRows: (Element) -> AXDialogFilenameRead<[Element]>
    // The name a file row shows. Only read from an AXTextField inside a selected element.
    let displayedName: (Element) -> AXDialogFilenameRead<String>
    // The name below an icon. Only read from an AXImage inside a selected icon.
    let imageTitle: (Element) -> AXDialogFilenameRead<String>
    // nil means the process could not be checked; false means the element belongs to another process.
    let belongsToSurfaceProcess: (Element) -> Bool?
    let equals: (Element, Element) -> Bool
}

struct AXDialogFilenameInspectionResult: Equatable {
    let status: String
    let filenames: [String]

    static let notRequested = AXDialogFilenameInspectionResult(status: "not_requested", filenames: [])
    static let unavailable = AXDialogFilenameInspectionResult(status: "unavailable", filenames: [])
}

enum AXDialogFilenameInspection {
    static let directChildLimit = 64
    static let nodeLimit = 128
    static let depthLimit = 6
    static let selectedFilenameLimit = 16
    static let basenameUTF8Limit = 255
    static let selectedElementDepthLimit = 2
    // These list a selection as rows. A real panel's sidebar and file list alone hold more elements than a
    // bounded walk may visit, so only their selected rows are read.
    static let rowListRoles: Set<String> = ["AXOutline", "AXTable"]

    /// macOS draws an app's Open panel in this service, so the panel's contents can belong to it and not the app.
    static func isPanelServicePath(_ path: String) -> Bool {
        let service = "com.apple.appkit.xpc.openAndSavePanelService"
        return path.hasPrefix("/System/Library/Frameworks/AppKit.framework/")
            && path.hasSuffix("/XPCServices/\(service).xpc/Contents/MacOS/\(service)")
            && !path.contains("/../")
    }

    private struct NodeEvidence<Element> {
        let element: Element
        let children: [Element]
        let childrenRead: AXDialogFilenameRead<[Element]>
        let selectedChildren: [Element]
        let selectedChildrenRead: AXDialogFilenameRead<[Element]>
    }

    private struct SelectedFilenameEvidence<Element> {
        let element: Element
        let rawFilename: String
    }

    private struct PassSnapshot<Element> {
        let nodes: [NodeEvidence<Element>]
        let selectedFilenames: [SelectedFilenameEvidence<Element>]
    }

    // NSNumber bridges ordinary integers to Bool on macOS. Check the Core Foundation type so only JSON true/false
    // values opt in; a numeric 0/1 or a string must not be treated as consent.
    static func exactBoolean(_ value: Any?) -> Bool? {
        guard let value else { return false }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func inspect<Element>(requested: Bool, ownerVerified: Bool, surfaceStable: Bool,
                                panelKind: String, surface: Element?,
                                reader: AXDialogFilenameReader<Element>) -> AXDialogFilenameInspectionResult {
        var snapshot: PassSnapshot<Element>?
        return inspectPass(requested: requested, ownerVerified: ownerVerified, surfaceStable: surfaceStable,
                           panelKind: panelKind, surface: surface, reader: reader, snapshot: &snapshot)
    }

    static func inspectStable<Element>(requested: Bool, ownerVerified: Bool, surfaceStable: Bool,
                                       panelKind: String, surface: Element?,
                                       reader: AXDialogFilenameReader<Element>) -> AXDialogFilenameInspectionResult {
        var firstSnapshot: PassSnapshot<Element>?
        let first = inspectPass(requested: requested, ownerVerified: ownerVerified, surfaceStable: surfaceStable,
                                panelKind: panelKind, surface: surface, reader: reader, snapshot: &firstSnapshot)
        guard first.status == "found" || first.status == "none" else { return first }

        var secondSnapshot: PassSnapshot<Element>?
        let second = inspectPass(requested: requested, ownerVerified: ownerVerified, surfaceStable: surfaceStable,
                                 panelKind: panelKind, surface: surface, reader: reader, snapshot: &secondSnapshot)
        if second.status == "unavailable" { return second }
        guard second.status == "found" || second.status == "none",
              first == second,
              let firstSnapshot, let secondSnapshot,
              snapshotsMatch(firstSnapshot, secondSnapshot, equals: reader.equals) else {
            return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
        }
        return first
    }

    private static func inspectPass<Element>(requested: Bool, ownerVerified: Bool, surfaceStable: Bool,
                                             panelKind: String, surface: Element?,
                                             reader: AXDialogFilenameReader<Element>,
                                             snapshot: inout PassSnapshot<Element>?) -> AXDialogFilenameInspectionResult {
        snapshot = nil
        guard requested else { return .notRequested }
        guard ownerVerified, surfaceStable, panelKind == "open_panel", let surface else {
            return .unavailable
        }

        var pending: [(element: Element, depth: Int)] = [(surface, 0)]
        var visited: [Element] = []
        var selected: [(element: Element, source: SelectionSource)] = []
        var nodeEvidence: [NodeEvidence<Element>] = []
        var hasSelectionEvidence = false

        while !pending.isEmpty {
            let next = pending.removeFirst()
            guard let belongsToSurface = reader.belongsToSurfaceProcess(next.element) else {
                return .unavailable
            }
            guard belongsToSurface else {
                return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
            guard !visited.contains(where: { reader.equals($0, next.element) }) else {
                return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
            visited.append(next.element)
            guard visited.count <= nodeLimit else {
                return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }

            guard case let .value(role) = reader.role(next.element) else { return .unavailable }
            if rowListRoles.contains(role) {
                let rows: [Element]
                let rowsRead = reader.selectedRows(next.element)
                switch rowsRead {
                case let .value(value): rows = value
                case .absent: rows = []
                case .unsupported, .unavailable: return .unavailable
                case .limitExceeded: return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
                hasSelectionEvidence = true
                for row in rows {
                    guard let belongsToSurface = reader.belongsToSurfaceProcess(row) else { return .unavailable }
                    guard belongsToSurface, selected.count < selectedFilenameLimit,
                          !selected.contains(where: { reader.equals($0.element, row) }) else {
                        return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                    }
                    selected.append((row, .row))
                }
                nodeEvidence.append(NodeEvidence(element: next.element, children: [], childrenRead: .absent,
                                                 selectedChildren: rows, selectedChildrenRead: rowsRead))
                continue
            }

            // Column view selects a folder in every column before the file, which a flat list cannot tell apart.
            if role == "AXBrowser" { return AXDialogFilenameInspectionResult(status: "unknown", filenames: []) }
            // Icon view: the outer list reports the selected icons, which are children of a list for each section.
            if role == "AXList" {
                switch reader.selectedChildren(next.element) {
                case let .value(icons) where !icons.isEmpty:
                    for icon in icons {
                        guard let belongsToSurface = reader.belongsToSurfaceProcess(icon) else { return .unavailable }
                        guard belongsToSurface, selected.count < selectedFilenameLimit,
                              !selected.contains(where: { reader.equals($0.element, icon) }) else {
                            return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                        }
                        selected.append((icon, .icon))
                    }
                    hasSelectionEvidence = true
                    nodeEvidence.append(NodeEvidence(element: next.element, children: [], childrenRead: .absent,
                                                     selectedChildren: icons, selectedChildrenRead: .value(icons)))
                    continue
                case .value, .absent, .unsupported: break
                case .unavailable: return .unavailable
                case .limitExceeded: return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
            }

            let children: [Element]
            let childrenRead: AXDialogFilenameRead<[Element]>
            switch reader.children(next.element) {
            case let .value(value):
                children = value
                childrenRead = .value(value)
            case .absent:
                children = []
                childrenRead = .absent
            case .unsupported:
                children = []
                childrenRead = .unsupported
            case .unavailable: return .unavailable
            case .limitExceeded: return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
            guard children.count <= directChildLimit else {
                return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }

            let selectedChildren: [Element]
            let selectedChildrenRead: AXDialogFilenameRead<[Element]>
            switch reader.selectedChildren(next.element) {
            case let .value(value):
                selectedChildren = value
                selectedChildrenRead = .value(value)
                hasSelectionEvidence = true
            case .absent:
                selectedChildren = []
                selectedChildrenRead = .absent
                hasSelectionEvidence = true
            case .unsupported:
                selectedChildren = []
                selectedChildrenRead = .unsupported
            case .unavailable: return .unavailable
            case .limitExceeded: return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
            guard selectedChildren.count <= selectedFilenameLimit,
                  selectedChildren.allSatisfy({ selectedChild in
                      children.contains(where: { reader.equals($0, selectedChild) })
                  }) else {
                return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
            for selectedChild in selectedChildren {
                guard let belongsToSurface = reader.belongsToSurfaceProcess(selectedChild) else {
                    return .unavailable
                }
                guard belongsToSurface else {
                    return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
                if selected.contains(where: { reader.equals($0.element, selectedChild) }) {
                    return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
                selected.append((selectedChild, .child))
                guard selected.count <= selectedFilenameLimit else {
                    return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
            }
            nodeEvidence.append(NodeEvidence(element: next.element, children: children,
                                             childrenRead: childrenRead,
                                             selectedChildren: selectedChildren,
                                             selectedChildrenRead: selectedChildrenRead))

            if !children.isEmpty && next.depth >= depthLimit {
                return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
            for child in children {
                let alreadyQueued = pending.contains(where: { reader.equals($0.element, child) })
                let alreadyVisited = visited.contains(where: { reader.equals($0, child) })
                guard !alreadyQueued && !alreadyVisited else {
                    return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
                guard visited.count + pending.count < nodeLimit else {
                    return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
                }
                pending.append((child, next.depth + 1))
            }
        }

        guard hasSelectionEvidence else { return .unavailable }
        guard !selected.isEmpty else {
            snapshot = PassSnapshot(nodes: nodeEvidence, selectedFilenames: [])
            return AXDialogFilenameInspectionResult(status: "none", filenames: [])
        }
        var filenames: [String] = []
        filenames.reserveCapacity(selected.count)
        var selectedFilenameEvidence: [SelectedFilenameEvidence<Element>] = []
        selectedFilenameEvidence.reserveCapacity(selected.count)
        for (element, source) in selected {
            switch selectedName(element, source: source, reader: reader) {
            case let .found(rawFilename, basename):
                filenames.append(basename)
                selectedFilenameEvidence.append(SelectedFilenameEvidence(element: element, rawFilename: rawFilename))
            // The sidebar's selected folder is a row with no filename and no name field.
            case .none where source == .row: continue
            case .none, .unavailable: return .unavailable
            case .ambiguous: return AXDialogFilenameInspectionResult(status: "unknown", filenames: [])
            }
        }
        snapshot = PassSnapshot(nodes: nodeEvidence, selectedFilenames: selectedFilenameEvidence)
        return AXDialogFilenameInspectionResult(status: filenames.isEmpty ? "none" : "found", filenames: filenames)
    }

    private enum SelectionSource { case row, icon, child }

    private enum SelectedName {
        case found(raw: String, basename: String)
        case none
        case ambiguous
        case unavailable
    }

    /// AXFilename on the selected element, else on one element inside it, else the text of its only name field,
    /// else for an icon the title of its only titled image. Elsewhere, such as in the sidebar, a title is no file name.
    private static func selectedName<Element>(_ selected: Element, source: SelectionSource,
                                              reader: AXDialogFilenameReader<Element>) -> SelectedName {
        func attribute(_ element: Element) -> SelectedName {
            switch reader.filename(element) {
            case let .value(raw): return validatedBasename(raw).map { .found(raw: raw, basename: $0) } ?? .unavailable
            case .absent, .unsupported: return .none
            case .unavailable, .limitExceeded: return .unavailable
            }
        }
        let own = attribute(selected)
        guard case .none = own else { return own }

        var pending: [(element: Element, depth: Int)] = [(selected, 0)]
        var read = 0
        var attributes: [SelectedName] = []
        var nameFields: [Element] = []
        var images: [Element] = []
        while !pending.isEmpty {
            let next = pending.removeFirst()
            guard case let .value(role) = reader.role(next.element) else { return .unavailable }
            if role == "AXImage", source == .icon { images.append(next.element) }
            if next.depth > 0 {
                read += 1
                guard read <= directChildLimit else { return .ambiguous }
                guard let belongsToSurface = reader.belongsToSurfaceProcess(next.element) else { return .unavailable }
                guard belongsToSurface else { return .ambiguous }
                let name = attribute(next.element)
                switch name {
                case .found: attributes.append(name)
                case .none: break
                case .ambiguous, .unavailable: return name
                }
                if role == "AXTextField" { nameFields.append(next.element) }
            }
            guard next.depth < selectedElementDepthLimit else { continue }
            switch reader.children(next.element) {
            case let .value(children): pending += children.map { ($0, next.depth + 1) }
            case .absent, .unsupported: break
            case .unavailable: return .unavailable
            case .limitExceeded: return .ambiguous
            }
        }
        if let name = attributes.first { return attributes.count == 1 ? name : .ambiguous }
        let shownName: AXDialogFilenameRead<String>
        if let field = nameFields.first {
            guard nameFields.count == 1 else { return .ambiguous }
            shownName = reader.displayedName(field)
        } else {
            var titles: [String] = []
            for image in images {
                switch reader.imageTitle(image) {
                case let .value(title): if !title.isEmpty { titles.append(title) }
                case .absent, .unsupported: break
                case .unavailable, .limitExceeded: return .unavailable
                }
            }
            guard let title = titles.first else { return .none }
            guard titles.count == 1 else { return .ambiguous }
            shownName = .value(title)
        }
        // Shown text is a name, never a path: a slash in it cannot be told apart from a separator.
        guard case let .value(shown) = shownName, !shown.contains("/"),
              let basename = validatedBasename(shown) else { return .unavailable }
        return .found(raw: shown, basename: basename)
    }

    private static func snapshotsMatch<Element>(_ first: PassSnapshot<Element>, _ second: PassSnapshot<Element>,
                                                equals: (Element, Element) -> Bool) -> Bool {
        guard first.nodes.count == second.nodes.count,
              first.selectedFilenames.count == second.selectedFilenames.count else { return false }
        for (pair) in zip(first.nodes, second.nodes) {
            guard equals(pair.0.element, pair.1.element),
                  sameElements(pair.0.children, pair.1.children, equals: equals),
                  sameReadOutcome(pair.0.childrenRead, pair.1.childrenRead, equals: equals),
                  sameElements(pair.0.selectedChildren, pair.1.selectedChildren, equals: equals),
                  sameReadOutcome(pair.0.selectedChildrenRead, pair.1.selectedChildrenRead, equals: equals) else {
                return false
            }
        }
        for (pair) in zip(first.selectedFilenames, second.selectedFilenames) {
            guard equals(pair.0.element, pair.1.element), pair.0.rawFilename == pair.1.rawFilename else {
                return false
            }
        }
        return true
    }

    private static func sameReadOutcome<Element>(_ first: AXDialogFilenameRead<[Element]>,
                                                 _ second: AXDialogFilenameRead<[Element]>,
                                                 equals: (Element, Element) -> Bool) -> Bool {
        switch (first, second) {
        case let (.value(first), .value(second)):
            return sameElements(first, second, equals: equals)
        case (.absent, .absent), (.unsupported, .unsupported):
            return true
        default:
            return false
        }
    }

    private static func sameElements<Element>(_ first: [Element], _ second: [Element],
                                              equals: (Element, Element) -> Bool) -> Bool {
        guard first.count == second.count else { return false }
        return zip(first, second).allSatisfy { pair in equals(pair.0, pair.1) }
    }

    private static func validatedBasename(_ value: String) -> String? {
        // Treat AXFilename as a filename. If it is a file URL or possible POSIX path, keep only
        // its final slash-delimited component; preserve other raw filename characters. Never
        // inspect titles, descriptions, values, or the filesystem to infer a filename.
        let path: String
        if let url = URL(string: value), url.isFileURL, url.path.hasPrefix("/") {
            path = url.path
        } else { path = value }
        let basename = path
            .split(separator: "/")
            .last.map(String.init) ?? ""
        guard !basename.isEmpty, basename != ".", basename != "..",
              basename.utf8.count <= basenameUTF8Limit,
              !basename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !basename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return basename
    }
}
