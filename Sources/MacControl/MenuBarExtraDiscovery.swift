import Foundation
import ApplicationServices

enum MenuBarExtraAXReadPolicy {
    static func acceptsMessagingTimeoutResult(_ result: AXError) -> Bool {
        result == .success
    }
}

/// Stable identity for the one app whose public Accessibility extras menu is being read.
/// The bundle ID, PID, and process start time travel together so a reused PID cannot inherit a result.
struct MenuBarExtraProcessIdentity: Hashable {
    let bundleIdentifier: String
    let pid: Int32
    let processStartSeconds: Int64
    let processStartMicroseconds: Int32
}

enum MenuBarExtraTargetActivationPolicy: Equatable {
    case regular
    case accessory
    case prohibited
}

struct MenuBarExtraTargetCandidate: Equatable {
    let identity: MenuBarExtraProcessIdentity
    let localizedName: String?
    let activationPolicy: MenuBarExtraTargetActivationPolicy
}

enum MenuBarExtraTargetResolution: Equatable {
    case unique(MenuBarExtraProcessIdentity)
    case notFound
    case ambiguous
}

enum MenuBarExtraTargetResolver {
    static func resolve(query rawQuery: String,
                        from candidates: [MenuBarExtraTargetCandidate]) -> MenuBarExtraTargetResolution {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .notFound }
        let eligible = candidates.filter {
            $0.identity.pid > 0
                && !$0.identity.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.activationPolicy != .prohibited
        }
        let bundleMatches = eligible.filter {
            $0.identity.bundleIdentifier.caseInsensitiveCompare(query) == .orderedSame
        }
        let matches = bundleMatches.isEmpty
            ? eligible.filter { $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame }
            : bundleMatches
        let identities = Set(matches.map(\.identity))
        guard !identities.isEmpty else { return .notFound }
        guard identities.count == 1, let identity = identities.first else { return .ambiguous }
        return .unique(identity)
    }
}

enum MenuBarExtraRequiredStringRead {
    case value(String)
    case missing
    case unsupported
    case failed
    case malformed
}

enum MenuBarExtraLabelRead {
    /// A bounded public AXTitle or AXDescription read. AXValue is never used.
    case value(String)
    case missing
    case unsupported
    case failed
    case malformed
}

struct MenuBarExtraItemObservation {
    let owner: MenuBarExtraProcessIdentity?
    let role: MenuBarExtraRequiredStringRead
    let label: MenuBarExtraLabelRead
}

enum MenuBarExtraChildrenRead {
    case complete([MenuBarExtraItemObservation])
    case unsupported
    case failed
    case incomplete
    case exceededLimit
}

struct MenuBarExtraRootObservation {
    let owner: MenuBarExtraProcessIdentity?
    let role: MenuBarExtraRequiredStringRead
    let children: MenuBarExtraChildrenRead
}

enum MenuBarExtraRootRead {
    case value(MenuBarExtraRootObservation)
    case missing
    case unsupported
    case failed
    case malformed
}

struct MenuBarExtraSnapshot {
    let extrasMenuBar: MenuBarExtraRootRead
}

/// A reader can only return the explicitly requested app's AX snapshot; the interface has no action,
/// activation, screenshot, or system-wide enumeration operation.
protocol MenuBarExtraSnapshotReader {
    func snapshot(for owner: MenuBarExtraProcessIdentity) -> MenuBarExtraSnapshot
}

enum MenuBarExtraDiscoveryStatus: String {
    case found
    case none
    case unknown
    case unavailable
}

struct MenuBarExtraDiscoveredItem: Equatable {
    let index: Int
    let label: String?
    let labelTruncated: Bool
}

struct MenuBarExtraDiscoverySummary: Equatable {
    let status: MenuBarExtraDiscoveryStatus
    let complete: Bool
    let items: [MenuBarExtraDiscoveredItem]

    var message: String {
        switch status {
        case .found: "Read-only app-owned menu bar extras were found."
        case .none: "The app-owned extras menu bar was read completely and contains no items."
        case .unknown: "The requested app's extras menu bar could not be matched unambiguously."
        case .unavailable: "The requested app's extras menu bar could not be read completely or is unsupported."
        }
    }
}

enum MenuBarExtraDiscovery {
    static let maximumItems = 32
    /// Matches JSON Schema maxLength by counting Unicode scalars, not Swift grapheme clusters.
    static let maximumLabelScalars = 120
    static let maximumInputScalars = 4_096

    static func discover(owner: MenuBarExtraProcessIdentity,
                         using reader: MenuBarExtraSnapshotReader) -> MenuBarExtraDiscoverySummary {
        summarize(owner: owner, snapshot: reader.snapshot(for: owner))
    }

    static func summarize(owner: MenuBarExtraProcessIdentity,
                          snapshot: MenuBarExtraSnapshot) -> MenuBarExtraDiscoverySummary {
        guard case .value(let root) = snapshot.extrasMenuBar else {
            switch snapshot.extrasMenuBar {
            case .missing, .unsupported, .failed: return result(.unavailable)
            case .malformed: return result(.unknown)
            case .value: break
            }
            return result(.unavailable)
        }
        guard let rootOwner = root.owner else { return result(.unavailable) }
        guard rootOwner == owner else { return result(.unknown) }
        switch root.role {
        case .value("AXMenuBar"): break
        case .value: return result(.unknown)
        case .missing, .unsupported, .failed, .malformed: return result(.unavailable)
        }

        let observations: [MenuBarExtraItemObservation]
        switch root.children {
        case .complete(let values): observations = values
        case .exceededLimit: return result(.unknown)
        case .unsupported, .failed, .incomplete: return result(.unavailable)
        }
        guard observations.count <= maximumItems else { return result(.unknown) }

        var items: [MenuBarExtraDiscoveredItem] = []
        items.reserveCapacity(observations.count)
        for (offset, observation) in observations.enumerated() {
            guard let itemOwner = observation.owner else { return result(.unavailable) }
            guard itemOwner == owner else { return result(.unknown) }
            switch observation.role {
            case .value("AXMenuBarItem"): break
            case .value: return result(.unknown)
            case .missing, .unsupported, .failed, .malformed: return result(.unavailable)
            }
            switch observation.label {
            case .failed, .malformed: return result(.unavailable)
            case .value, .missing, .unsupported: break
            }
            let bounded = Self.boundedLabel(observation.label)
            items.append(MenuBarExtraDiscoveredItem(index: offset + 1,
                                                    label: bounded.value,
                                                    labelTruncated: bounded.truncated))
        }
        return MenuBarExtraDiscoverySummary(status: items.isEmpty ? .none : .found,
                                            complete: true,
                                            items: items)
    }

    private static func result(_ status: MenuBarExtraDiscoveryStatus) -> MenuBarExtraDiscoverySummary {
        MenuBarExtraDiscoverySummary(status: status, complete: false, items: [])
    }

    private static func boundedLabel(_ read: MenuBarExtraLabelRead) -> (value: String?, truncated: Bool) {
        guard case .value(let raw) = read else { return (nil, false) }
        let (boundedInput, inputTruncated) = boundedScalarPrefix(raw)
        let normalized = normalize(boundedInput)
        guard !normalized.isEmpty else { return (nil, inputTruncated) }
        let (boundedOutput, outputTruncated) = boundedScalarPrefix(
            normalized, maximumScalars: maximumLabelScalars)
        return (boundedOutput, inputTruncated || outputTruncated)
    }

    static func boundedAppName(_ raw: String) -> String {
        let (boundedInput, _) = boundedScalarPrefix(raw)
        let normalized = normalize(boundedInput)
        return boundedScalarPrefix(normalized, maximumScalars: maximumLabelScalars).value
    }

    private static func normalize(_ input: String) -> String {
        let separators = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        return input.components(separatedBy: separators)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Bound untrusted AX/localized strings before splitting or normalization. If clipping cuts
    /// through a composed Character, drop that final cluster so returned text stays well formed.
    private static func boundedScalarPrefix(_ raw: String,
                                            maximumScalars: Int = maximumInputScalars)
        -> (value: String, truncated: Bool) {
        var iterator = raw.unicodeScalars.makeIterator()
        var prefix = String()
        prefix.reserveCapacity(maximumScalars)
        for _ in 0..<maximumScalars {
            guard let scalar = iterator.next() else { break }
            prefix.unicodeScalars.append(scalar)
        }
        let nextScalar = iterator.next()
        let truncated = nextScalar != nil
        if let nextScalar, !prefix.isEmpty {
            var extended = prefix
            extended.unicodeScalars.append(nextScalar)
            if extended.count == prefix.count {
                // The boundary splits a composed Character (combining mark, modifier, regional
                // indicator pair, etc.); remove the partial cluster while staying within budget.
                prefix = String(prefix.dropLast())
            }
        }
        return (prefix, truncated)
    }
}
