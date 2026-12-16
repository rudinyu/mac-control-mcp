import Foundation

/// Identifies one running application process without reading its windows or user activity.
struct FrontmostApplicationIdentity: Equatable {
    let bundleIdentifier: String
    let processIdentifier: Int32
    let processStartTime: TimeInterval?

    init?(
        bundleIdentifier: String?,
        processIdentifier: Int32,
        processStartTime: TimeInterval? = nil
    ) {
        guard let bundleIdentifier,
              !bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              processIdentifier > 0,
              processStartTime.map({ $0.isFinite && $0 >= 0 }) ?? true
        else { return nil }

        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.processStartTime = processStartTime
    }
}

enum FrontmostApplicationChange: Equatable {
    case unchanged
    case changed
    case unavailable
}

/// Holds only the current baseline identity and fails closed when it cannot be verified.
struct FrontmostApplicationChangeDetector {
    private var baseline: FrontmostApplicationIdentity?

    /// Establishes a baseline for startup or an explicit Return Control action.
    mutating func start(identity: FrontmostApplicationIdentity?) -> Bool {
        guard let identity else {
            baseline = nil
            return false
        }
        baseline = identity
        return true
    }

    /// Reports a process identity change and advances the baseline for the next poll.
    mutating func observe(identity: FrontmostApplicationIdentity?) -> FrontmostApplicationChange {
        guard let baseline, let identity else {
            self.baseline = nil
            return .unavailable
        }
        guard identity == baseline else {
            self.baseline = identity
            return .changed
        }
        return .unchanged
    }
}
