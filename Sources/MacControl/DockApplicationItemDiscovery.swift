import Foundation

/// The process identity is pinned before Dock is queried. A reused PID cannot inherit a result.
struct DockApplicationItemProcessIdentity: Equatable, Hashable {
    let bundleIdentifier: String
    let pid: Int32
    let processStartSeconds: Int64
    let processStartMicroseconds: Int32

    var isValid: Bool {
        DockApplicationItemDiscovery.isValidBundleIdentifier(bundleIdentifier)
            && pid > 0 && processStartSeconds > 0
            && (0..<1_000_000).contains(processStartMicroseconds)
    }
}

struct DockApplicationItemTargetCandidate {
    let identity: DockApplicationItemProcessIdentity
    let localizedName: String?
    let isRegular: Bool
}

struct DockApplicationItemTarget: Equatable {
    let identity: DockApplicationItemProcessIdentity
    let localizedName: String
}

enum DockApplicationItemTargetResolution: Equatable {
    case unique(DockApplicationItemTarget, localizedTitleIsUnique: Bool)
    case notFound
    case ambiguous
}

enum DockApplicationItemTargetResolver {
    static func resolve(query rawQuery: String,
                        from candidates: [DockApplicationItemTargetCandidate])
        -> DockApplicationItemTargetResolution {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty,
              query.unicodeScalars.count <= DockApplicationItemDiscovery.maximumQueryScalars else {
            return .notFound
        }

        let eligible = candidates.filter {
            $0.isRegular && $0.identity.isValid
                && !($0.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        let bundleMatches = eligible.filter {
            $0.identity.bundleIdentifier.caseInsensitiveCompare(query) == .orderedSame
        }
        let matches = bundleMatches.isEmpty
            ? eligible.filter { $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame }
            : bundleMatches
        let identities = unique(matches.map(\.identity))
        guard !identities.isEmpty else { return .notFound }
        guard identities.count == 1, let identity = identities.first,
              let candidate = matches.first(where: { $0.identity == identity }),
              let localizedName = candidate.localizedName else { return .ambiguous }

        // AXTitle is a display label, not a bundle identifier. It is safe for correlation only when
        // exactly one running regular process has that exact localized title.
        let titleIdentities = unique(eligible.compactMap {
            $0.localizedName == localizedName ? $0.identity : nil
        })
        return .unique(DockApplicationItemTarget(identity: identity, localizedName: localizedName),
                       localizedTitleIsUnique: titleIdentities.count == 1 && titleIdentities[0] == identity)
    }

    private static func unique(_ identities: [DockApplicationItemProcessIdentity])
        -> [DockApplicationItemProcessIdentity] {
        Array(Set(identities))
    }
}

enum DockApplicationItemStringRead: Equatable {
    case value(String)
    case missing
    case unsupported
    case failed
    case malformed
    case notRequested
}

enum DockApplicationItemBooleanRead: Equatable {
    case value(Bool)
    case missing
    case unsupported
    case failed
    case malformed
    case notRequested
}

enum DockApplicationItemChildrenRead {
    case complete([DockApplicationItemObservation])
    case unsupported
    case failed
    case incomplete
    case exceededLimit
}

struct DockApplicationItemObservation {
    let owner: DockApplicationItemProcessIdentity?
    let role: DockApplicationItemStringRead
    let subrole: DockApplicationItemStringRead
    let title: DockApplicationItemStringRead
    let isRunning: DockApplicationItemBooleanRead
}

struct DockApplicationItemRootChildObservation {
    let owner: DockApplicationItemProcessIdentity?
    let role: DockApplicationItemStringRead
    /// Only an AXList's direct children are read. Other Dock root children are never traversed.
    let listChildren: DockApplicationItemChildrenRead?
}

enum DockApplicationItemRootChildrenRead {
    case complete([DockApplicationItemRootChildObservation])
    case unsupported
    case failed
    case incomplete
    case exceededLimit
}

struct DockApplicationItemRootObservation {
    let owner: DockApplicationItemProcessIdentity?
    let role: DockApplicationItemStringRead
    let children: DockApplicationItemRootChildrenRead
}

enum DockApplicationItemSnapshotRead {
    case value(DockApplicationItemRootObservation)
    case missing
    case unsupported
    case failed
    case malformed
}

struct DockApplicationItemSnapshot {
    let root: DockApplicationItemSnapshotRead
}

/// The production reader exposes only a Dock snapshot operation; it has no action, activation,
/// screenshot, or target-app UI method.
protocol DockApplicationItemSnapshotReader {
    func snapshot() -> DockApplicationItemSnapshot
}

enum DockApplicationItemDiscoveryStatus: String, Equatable {
    case found
    case none
    case unknown
    case unavailable
}

struct DockDiscoveredApplicationItem: Equatable {
    let index: Int
    let label: String?
    let labelTruncated: Bool
}

struct DockApplicationItemDiscoverySummary: Equatable {
    let status: DockApplicationItemDiscoveryStatus
    let app: String?
    let bundleIdentifier: String?
    let pid: Int32?
    let complete: Bool
    let item: DockDiscoveredApplicationItem?

    var message: String {
        switch status {
        case .found:
            "Found one running app Dock item by unique localized-title correlation."
        case .none:
            "The complete Dock list has no unique running app item matching this app's localized title."
        case .unknown:
            "The Dock item could not be associated with this app without guessing."
        case .unavailable:
            "No matching running regular app could be resolved, or the Dock's Accessibility evidence was unavailable or incomplete."
        }
    }
}

enum DockApplicationItemDiscovery {
    static let dockBundleIdentifier = "com.apple.dock"
    static let maximumQueryScalars = 200
    static let maximumRootChildren = 32
    static let maximumItems = 256
    static let maximumInputLabelScalars = 4_096
    static let maximumLabelScalars = 120

    static func resolve(query: String,
                        candidates: [DockApplicationItemTargetCandidate],
                        snapshot: DockApplicationItemSnapshot) -> DockApplicationItemDiscoverySummary {
        switch DockApplicationItemTargetResolver.resolve(query: query, from: candidates) {
        case .notFound:
            return result(.unavailable)
        case .ambiguous:
            return result(.unknown)
        case .unique(let target, let localizedTitleIsUnique):
            return summarize(target: target, localizedTitleIsUnique: localizedTitleIsUnique,
                             snapshot: snapshot)
        }
    }

    static func summarize(target: DockApplicationItemTarget,
                          localizedTitleIsUnique: Bool,
                          snapshot: DockApplicationItemSnapshot) -> DockApplicationItemDiscoverySummary {
        guard target.identity.isValid,
              !target.localizedName.isEmpty,
              !scalarPrefix(target.localizedName, maximum: maximumInputLabelScalars).truncated else {
            return result(.unknown, target: target)
        }
        guard localizedTitleIsUnique else { return result(.unknown, target: target) }

        let root: DockApplicationItemRootObservation
        switch snapshot.root {
        case .value(let value): root = value
        case .missing, .unsupported, .failed: return result(.unavailable, target: target)
        case .malformed: return result(.unknown, target: target)
        }
        guard let owner = root.owner, owner.isValid,
              owner.bundleIdentifier.caseInsensitiveCompare(dockBundleIdentifier) == .orderedSame else {
            return result(.unavailable, target: target)
        }
        switch root.role {
        case .value("AXApplication"): break
        case .value: return result(.unknown, target: target)
        case .missing, .unsupported, .failed, .malformed, .notRequested:
            return result(.unavailable, target: target)
        }

        let rootChildren: [DockApplicationItemRootChildObservation]
        switch root.children {
        case .complete(let values): rootChildren = values
        case .exceededLimit: return result(.unknown, target: target)
        case .unsupported, .failed, .incomplete: return result(.unavailable, target: target)
        }
        guard rootChildren.count <= maximumRootChildren else { return result(.unknown, target: target) }

        var lists: [DockApplicationItemRootChildObservation] = []
        for child in rootChildren {
            guard let childOwner = child.owner else { return result(.unavailable, target: target) }
            guard childOwner == owner else { return result(.unknown, target: target) }
            switch child.role {
            case .value("AXList"):
                lists.append(child)
            case .value(let role):
                guard !role.isEmpty else { return result(.unknown, target: target) }
                guard child.listChildren == nil else { return result(.unknown, target: target) }
            case .missing, .unsupported, .failed, .malformed, .notRequested:
                return result(.unavailable, target: target)
            }
        }
        guard lists.count == 1, let list = lists.first else {
            return result(lists.isEmpty ? .unavailable : .unknown, target: target)
        }
        guard let itemReads = list.listChildren else { return result(.unavailable, target: target) }

        let observations: [DockApplicationItemObservation]
        switch itemReads {
        case .complete(let values): observations = values
        case .exceededLimit: return result(.unknown, target: target)
        case .unsupported, .failed, .incomplete: return result(.unavailable, target: target)
        }
        guard observations.count <= maximumItems else { return result(.unknown, target: target) }

        var matchingItems: [DockDiscoveredApplicationItem] = []
        var contradictoryMatch = false
        for (offset, observation) in observations.enumerated() {
            guard let itemOwner = observation.owner else { return result(.unavailable, target: target) }
            guard itemOwner == owner else { return result(.unknown, target: target) }
            switch observation.role {
            case .value("AXDockItem"): break
            case .value: return result(.unknown, target: target)
            case .missing, .unsupported, .failed, .malformed, .notRequested:
                return result(.unavailable, target: target)
            }

            let subrole: String
            switch observation.subrole {
            case .value(let value):
                guard !value.isEmpty else { return result(.unknown, target: target) }
                subrole = value
            case .missing, .unsupported, .failed, .malformed, .notRequested:
                return result(.unavailable, target: target)
            }
            guard subrole == "AXApplicationDockItem" else { continue }

            let title: String
            switch observation.title {
            case .value(let value):
                guard !value.isEmpty,
                      !scalarPrefix(value, maximum: maximumInputLabelScalars).truncated else {
                    return result(.unavailable, target: target)
                }
                title = value
            case .missing, .unsupported, .failed, .malformed, .notRequested:
                return result(.unavailable, target: target)
            }
            let isRunning: Bool
            switch observation.isRunning {
            case .value(let value): isRunning = value
            case .missing, .unsupported, .failed, .malformed, .notRequested:
                return result(.unavailable, target: target)
            }

            guard title == target.localizedName else { continue }
            guard isRunning else { contradictoryMatch = true; continue }
            let label = boundedLabel(title)
            matchingItems.append(DockDiscoveredApplicationItem(index: offset + 1,
                                                               label: label.value,
                                                               labelTruncated: label.truncated))
        }
        guard !contradictoryMatch else { return result(.unknown, target: target) }
        guard matchingItems.count <= 1 else { return result(.unknown, target: target) }
        guard let item = matchingItems.first else { return result(.none, complete: true, target: target) }
        return result(.found, complete: true, target: target, item: item)
    }

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        guard value.unicodeScalars.count <= 255 else { return false }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2 else { return false }
        return components.allSatisfy { component in
            !component.isEmpty && component.contains(where: isASCIIAlphaNumeric)
                && component.allSatisfy { isASCIIAlphaNumeric($0) || $0 == "-" }
        }
    }

    private static func isASCIIAlphaNumeric(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return (65...90).contains(value) || (97...122).contains(value) || (48...57).contains(value)
    }

    private static func result(_ status: DockApplicationItemDiscoveryStatus,
                               complete: Bool = false,
                               target: DockApplicationItemTarget? = nil,
                               item: DockDiscoveredApplicationItem? = nil)
        -> DockApplicationItemDiscoverySummary {
        DockApplicationItemDiscoverySummary(
            status: status,
            app: target.flatMap { safeDisplayLabel($0.localizedName).value },
            bundleIdentifier: target?.identity.bundleIdentifier,
            pid: target.map { $0.identity.pid },
            complete: complete,
            item: item)
    }

    private static func boundedLabel(_ raw: String) -> (value: String?, truncated: Bool) {
        let input = scalarPrefix(raw, maximum: maximumInputLabelScalars)
        guard !looksLikePathOrURL(input.value) else { return (nil, true) }
        let normalized = input.value.components(
            separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !normalized.isEmpty else { return (nil, input.truncated) }
        let output = scalarPrefix(normalized, maximum: maximumLabelScalars)
        return (output.value, input.truncated || output.truncated)
    }

    private static func safeDisplayLabel(_ raw: String) -> (value: String?, truncated: Bool) {
        boundedLabel(raw)
    }

    private static func looksLikePathOrURL(_ value: String) -> Bool {
        value.contains("/") || value.contains("\\") || value.contains("://")
    }

    private static func scalarPrefix(_ raw: String, maximum: Int) -> (value: String, truncated: Bool) {
        var iterator = raw.unicodeScalars.makeIterator()
        var prefix = String()
        prefix.reserveCapacity(maximum)
        for _ in 0..<maximum {
            guard let scalar = iterator.next() else { break }
            prefix.unicodeScalars.append(scalar)
        }
        guard let next = iterator.next() else { return (prefix, false) }
        var extended = prefix
        extended.unicodeScalars.append(next)
        if extended.count == prefix.count, !prefix.isEmpty { prefix = String(prefix.dropLast()) }
        return (prefix, true)
    }
}
