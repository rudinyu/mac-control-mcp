import Foundation

/// Bounded, one-use screenshot sessions for `mac_computer_use`.
///
/// The registry is intentionally a small value type: MCP tool calls are serialized by the
/// server's existing input lock, and callers supply monotonic time so expiry stays deterministic
/// in tests and is unaffected by wall-clock changes.
struct ComputerUseSessionRegistry<Value> {
    private struct Entry {
        let value: Value
        let generationStamp: TargetProcessObservationStamp?
        let expiresAt: TimeInterval
        let estimatedBytes: Int
    }

    private let maximumCount: Int
    private let lifetime: TimeInterval
    private let maximumEstimatedBytes: Int
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []
    private var retainedEstimatedBytes = 0

    init(maximumCount: Int = ComputerUseSessionRegistryLimits.maximumCount,
         lifetime: TimeInterval = ComputerUseSessionRegistryLimits.lifetime,
         maximumEstimatedBytes: Int = ComputerUseSessionRegistryLimits.maximumEstimatedBytes) {
        precondition(maximumCount > 0)
        precondition(lifetime > 0 && lifetime.isFinite)
        precondition(maximumEstimatedBytes > 0)
        self.maximumCount = maximumCount
        self.lifetime = lifetime
        self.maximumEstimatedBytes = maximumEstimatedBytes
    }

    var count: Int { entries.count }
    var estimatedBytes: Int { retainedEstimatedBytes }

    /// Returns a privacy-bounded snapshot for this helper and drops expired observations first.
    mutating func status(now: TimeInterval) -> ComputerUseSessionRegistryStatus {
        if now.isFinite { purgeExpired(now: now) }
        return ComputerUseSessionRegistryStatus(
            retainedObservations: entries.count,
            estimatedImageBytes: retainedEstimatedBytes,
            maximumObservations: maximumCount,
            maximumEstimatedImageBytes: maximumEstimatedBytes,
            maximumAgeSeconds: lifetime
        )
    }

    /// Registers a fresh token, evicting expired and oldest entries as needed. Returns false for
    /// malformed input or a single image that exceeds the retained-image budget.
    @discardableResult
    mutating func register(_ value: Value, screenshotID: String, estimatedBytes: Int,
                           now: TimeInterval,
                           generationStamp: TargetProcessObservationStamp? = nil) -> Bool {
        guard now.isFinite, !screenshotID.isEmpty, estimatedBytes >= 0,
              estimatedBytes <= maximumEstimatedBytes else { return false }
        purgeExpired(now: now)
        remove(screenshotID)

        let expiresAt = now + lifetime
        guard expiresAt.isFinite else { return false }
        while entries.count >= maximumCount
                || retainedEstimatedBytes > maximumEstimatedBytes - estimatedBytes {
            guard let oldest = insertionOrder.first else { break }
            remove(oldest)
        }

        entries[screenshotID] = Entry(value: value, generationStamp: generationStamp,
                                      expiresAt: expiresAt,
                                      estimatedBytes: estimatedBytes)
        insertionOrder.append(screenshotID)
        retainedEstimatedBytes += estimatedBytes
        return true
    }

    /// Returns a live session without consuming its one-use authorization.
    mutating func lookup(_ screenshotID: String, now: TimeInterval) -> Value? {
        guard now.isFinite else { return nil }
        purgeExpired(now: now)
        return entries[screenshotID]?.value
    }

    /// A generation-aware lookup retires a token as soon as its observation is stale.
    mutating func lookup(_ screenshotID: String, now: TimeInterval,
                         isGenerationCurrent: (TargetProcessObservationStamp) -> Bool) -> Value? {
        guard now.isFinite else { return nil }
        purgeExpired(now: now)
        guard let entry = entries[screenshotID], let stamp = entry.generationStamp,
              isGenerationCurrent(stamp) else {
            remove(screenshotID)
            return nil
        }
        return entry.value
    }

    mutating func contains(_ screenshotID: String, now: TimeInterval) -> Bool {
        lookup(screenshotID, now: now) != nil
    }

    /// Removes and returns exactly the requested live session.
    mutating func consume(_ screenshotID: String, now: TimeInterval) -> Value? {
        guard now.isFinite else { return nil }
        purgeExpired(now: now)
        return remove(screenshotID)
    }

    @discardableResult
    mutating func remove(_ screenshotID: String) -> Value? {
        guard let entry = entries.removeValue(forKey: screenshotID) else { return nil }
        insertionOrder.removeAll { $0 == screenshotID }
        retainedEstimatedBytes -= entry.estimatedBytes
        return entry.value
    }

    @discardableResult
    mutating func removeAll(where shouldRemove: (Value) -> Bool) -> Int {
        let matchingIDs = insertionOrder.filter { id in
            guard let entry = entries[id] else { return false }
            return shouldRemove(entry.value)
        }
        for id in matchingIDs { remove(id) }
        return matchingIDs.count
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: true)
        insertionOrder.removeAll(keepingCapacity: true)
        retainedEstimatedBytes = 0
    }

    private mutating func purgeExpired(now: TimeInterval) {
        let expiredIDs = insertionOrder.filter { id in
            guard let entry = entries[id] else { return true }
            return entry.expiresAt <= now
        }
        for id in expiredIDs { remove(id) }
    }
}

struct ComputerUseSessionRegistryStatus: Equatable {
    let retainedObservations: Int
    let estimatedImageBytes: Int
    let maximumObservations: Int
    let maximumEstimatedImageBytes: Int
    let maximumAgeSeconds: TimeInterval

    var json: [String: Any] {
        [
            "scope": "responding_helper",
            "retained_observations": retainedObservations,
            "estimated_image_bytes": estimatedImageBytes,
            "maximum_observations": maximumObservations,
            "maximum_estimated_image_bytes": maximumEstimatedImageBytes,
            "maximum_age_seconds": maximumAgeSeconds,
        ]
    }
}

enum ComputerUseSessionRegistryLimits {
    static let maximumCount = 6
    static let lifetime: TimeInterval = 60
    // CGImage pixel storage dominates session memory. This budget lets one large supported
    // capture remain usable while bounding the retained image set under typical multi-window use.
    static let maximumEstimatedBytes = 384 * 1024 * 1024
}
