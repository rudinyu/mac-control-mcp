import Foundation

struct AgentDisplayProcessIdentity: Codable, Equatable {
    let pid: Int32
    let startSeconds: Int64
    let startMicroseconds: Int32

    var isValid: Bool {
        pid > 0 && startSeconds > 0 && (0..<1_000_000).contains(startMicroseconds)
    }
}

struct AgentDisplayWindowIdentity: Codable, Equatable {
    let process: AgentDisplayProcessIdentity
    let windowID: UInt32

    var isValid: Bool { process.isValid && windowID != 0 }
}

enum AgentDisplayLocalRestorePreflight: Equatable {
    case ready
    case accessibilityRequired
    case sessionUnavailable
    case curtainUnavailable

    static func evaluate(accessibilityTrusted: Bool, sessionAvailable: Bool,
                         curtainIsOff: Bool) -> Self {
        guard accessibilityTrusted else { return .accessibilityRequired }
        guard sessionAvailable else { return .sessionUnavailable }
        guard curtainIsOff else { return .curtainUnavailable }
        return .ready
    }
}

struct AgentDisplayRect: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite
            && width > 0 && height > 0
            && (x + width).isFinite && (y + height).isFinite
    }

    func approximatelyEquals(_ other: AgentDisplayRect, tolerance: Double = 1) -> Bool {
        isValid && other.isValid && tolerance.isFinite && tolerance >= 0
            && abs(x - other.x) <= tolerance && abs(y - other.y) <= tolerance
            && abs(width - other.width) <= tolerance && abs(height - other.height) <= tolerance
    }

    func isContained(in bounds: AgentDisplayRect, tolerance: Double = 0) -> Bool {
        guard isValid, bounds.isValid, tolerance.isFinite, tolerance >= 0 else { return false }
        return x >= bounds.x - tolerance && y >= bounds.y - tolerance
            && x + width <= bounds.x + bounds.width + tolerance
            && y + height <= bounds.y + bounds.height + tolerance
    }

    func contains(centerX: Double, centerY: Double) -> Bool {
        isValid && centerX.isFinite && centerY.isFinite
            && centerX >= x && centerX <= x + width
            && centerY >= y && centerY <= y + height
    }
}

enum AgentDisplayPlacementPhase: String, Codable {
    case preparing
    case parked
    case restoring
    case recoveryRequired = "recovery_required"
}

struct AgentDisplayRestoreRecord: Codable, Equatable {
    let recordID: UUID
    let identity: AgentDisplayWindowIdentity
    let sourceDisplayID: UInt32
    let sourceDisplayUUID: String
    let sourceDisplayBounds: AgentDisplayRect
    let originalFrame: AgentDisplayRect
    var agentDisplayID: UInt32?
    var agentDisplayBounds: AgentDisplayRect?
    var requestedFrame: AgentDisplayRect?
    var placedFrame: AgentDisplayRect?
    var phase: AgentDisplayPlacementPhase

    var isWellFormed: Bool {
        guard identity.isValid, sourceDisplayID != 0,
              UUID(uuidString: sourceDisplayUUID) != nil,
              sourceDisplayBounds.isValid, originalFrame.isValid,
              originalFrame.isContained(in: sourceDisplayBounds) else { return false }
        if let agentDisplayID, agentDisplayID == 0 || agentDisplayID == sourceDisplayID { return false }
        if let agentDisplayBounds, !agentDisplayBounds.isValid { return false }
        if let requestedFrame, !requestedFrame.isValid { return false }
        if let placedFrame, !placedFrame.isValid { return false }
        switch phase {
        case .preparing:
            return placedFrame == nil
                && ((agentDisplayID == nil && agentDisplayBounds == nil && requestedFrame == nil)
                    || (agentDisplayID != nil && agentDisplayBounds != nil && requestedFrame != nil))
        case .parked, .restoring:
            guard agentDisplayID != nil, let agentDisplayBounds, let requestedFrame, let placedFrame else { return false }
            return requestedFrame.approximatelyEquals(placedFrame) && placedFrame.isContained(in: agentDisplayBounds)
        case .recoveryRequired:
            if (agentDisplayID == nil) != (agentDisplayBounds == nil)
                || (agentDisplayID == nil) != (requestedFrame == nil) { return false }
            return true
        }
    }

    func matchesOriginalDisplay(id: UInt32, uuid: String?, bounds: AgentDisplayRect,
                                requireSavedBounds: Bool = false) -> Bool {
        id == sourceDisplayID && uuid == sourceDisplayUUID && bounds.isValid
            && originalFrame.isContained(in: bounds)
            && (!requireSavedBounds || bounds.approximatelyEquals(sourceDisplayBounds))
    }
}

enum AgentDisplayPlacementError: Error, Equatable {
    case disabled
    case invalidIdentity
    case invalidGeometry
    case invalidDisplay
    case alreadyTracked
    case capacityExceeded
    case recordNotFound
    case wrongPhase
    case identityChanged
    case placementNotVerified
    case restoreNotVerified
    case recoveryRequiresLocalConfirmation
    case originalDisplayUnavailable
    case agentDisplayUnavailable
}

/// Decides when a display that was just created can be used. macOS lists it a moment later, and can still move it
/// while other displays come and go, so its position has to be the same for several readings in a row.
struct AgentDisplayReadiness: Equatable {
    static let requiredReadings = 3
    private var last: AgentDisplayRect?
    private var readings = 0

    /// Returns the bounds once they are settled. `listed` says whether macOS lists the display now.
    mutating func observe(listed: Bool, bounds: AgentDisplayRect) -> AgentDisplayRect? {
        guard listed, bounds.isValid else {
            last = nil
            readings = 0
            return nil
        }
        readings = last == bounds ? readings + 1 : 1
        last = bounds
        return readings >= Self.requiredReadings ? bounds : nil
    }
}

/// Decides when a parked window is gone for good. A window that ended with its process is gone at once; one missing
/// from the window list has to stay missing, because a single list can be incomplete.
struct AgentDisplayMissingWindows {
    enum Presence { case present, missing, processEnded, unknown }
    static let requiredMisses = 3
    private var misses: [UUID: Int] = [:]

    mutating func goneRecords(_ readings: [UUID: Presence]) -> Set<UUID> {
        misses = misses.filter { readings[$0.key] != nil }
        var gone = Set<UUID>()
        for (id, presence) in readings {
            switch presence {
            case .present: misses[id] = nil
            case .unknown: break
            case .processEnded: gone.insert(id)
            case .missing:
                misses[id, default: 0] += 1
                if misses[id, default: 0] >= Self.requiredMisses { gone.insert(id) }
            }
        }
        return gone
    }
}

/// Pure placement and restoration decisions shared by the Helper and app-owned display coordinator.
/// It contains no AX calls, display creation, filesystem I/O, or runtime probing.
struct AgentDisplayPlacementState: Codable, Equatable {
    static let maximumOutstandingRecords = 16

    private(set) var enabled: Bool
    private(set) var records: [AgentDisplayRestoreRecord] = []

    private enum CodingKeys: String, CodingKey { case enabled, records }

    init(enabled: Bool = false) {
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let enabled = try container.decode(Bool.self, forKey: .enabled)
        let records = try container.decode([AgentDisplayRestoreRecord].self, forKey: .records)
        let uniqueRecordIDs = Set(records.map(\.recordID))
        let uniqueWindowIDs = Set(records.map(\.identity.windowID))
        guard records.count <= Self.maximumOutstandingRecords,
              uniqueRecordIDs.count == records.count,
              uniqueWindowIDs.count == records.count,
              records.allSatisfy(\.isWellFormed) else {
            throw DecodingError.dataCorruptedError(forKey: .records, in: container,
                                                   debugDescription: "Invalid agent-display restore state")
        }
        self.enabled = enabled
        self.records = records
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(records, forKey: .records)
    }

    mutating func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
    }

    mutating func prepareMove(identity: AgentDisplayWindowIdentity, sourceDisplayID: UInt32,
                              sourceDisplayUUID: String, sourceDisplayBounds: AgentDisplayRect,
                              originalFrame: AgentDisplayRect) throws -> AgentDisplayRestoreRecord {
        guard enabled else { throw AgentDisplayPlacementError.disabled }
        guard identity.isValid else { throw AgentDisplayPlacementError.invalidIdentity }
        guard sourceDisplayID != 0 else { throw AgentDisplayPlacementError.invalidDisplay }
        guard UUID(uuidString: sourceDisplayUUID) != nil,
              sourceDisplayBounds.isValid,
              originalFrame.isValid,
              originalFrame.isContained(in: sourceDisplayBounds) else {
            throw AgentDisplayPlacementError.invalidGeometry
        }
        guard records.count < Self.maximumOutstandingRecords else { throw AgentDisplayPlacementError.capacityExceeded }
        guard !records.contains(where: { $0.identity.windowID == identity.windowID }) else {
            throw AgentDisplayPlacementError.alreadyTracked
        }
        let record = AgentDisplayRestoreRecord(
            recordID: UUID(), identity: identity, sourceDisplayID: sourceDisplayID,
            sourceDisplayUUID: sourceDisplayUUID, sourceDisplayBounds: sourceDisplayBounds,
            originalFrame: originalFrame, agentDisplayID: nil, agentDisplayBounds: nil, requestedFrame: nil,
            placedFrame: nil, phase: .preparing
        )
        records.append(record)
        return record
    }

    mutating func attachAgentDisplay(recordID: UUID, displayID: UInt32,
                                     displayBounds: AgentDisplayRect,
                                     inset: Double = 40) throws -> AgentDisplayRestoreRecord {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard records[index].phase == .preparing else { throw AgentDisplayPlacementError.wrongPhase }
        guard displayID != 0, displayID != records[index].sourceDisplayID else {
            throw AgentDisplayPlacementError.invalidDisplay
        }
        guard displayBounds.isValid, inset.isFinite, inset >= 0 else {
            throw AgentDisplayPlacementError.invalidGeometry
        }
        guard let target = Self.targetFrame(for: records[index].originalFrame,
                                            in: displayBounds, inset: inset) else {
            throw AgentDisplayPlacementError.invalidGeometry
        }
        records[index].agentDisplayID = displayID
        records[index].agentDisplayBounds = displayBounds
        records[index].requestedFrame = target
        return records[index]
    }

    mutating func confirmMove(recordID: UUID, observedIdentity: AgentDisplayWindowIdentity,
                              observedFrame: AgentDisplayRect) throws -> AgentDisplayRestoreRecord {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard observedIdentity == records[index].identity else { throw AgentDisplayPlacementError.identityChanged }
        guard records[index].phase == .preparing,
              let requestedFrame = records[index].requestedFrame,
              let displayBounds = records[index].agentDisplayBounds,
              let displayID = records[index].agentDisplayID,
              displayID != 0 else { throw AgentDisplayPlacementError.wrongPhase }
        guard observedFrame.approximatelyEquals(requestedFrame)
                && observedFrame.isContained(in: displayBounds) else {
            throw AgentDisplayPlacementError.placementNotVerified
        }
        records[index].placedFrame = observedFrame
        records[index].phase = .parked
        return records[index]
    }

    mutating func abortMove(recordID: UUID, observedIdentity: AgentDisplayWindowIdentity?,
                            observedFrame: AgentDisplayRect?) throws -> Bool {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard records[index].phase == .preparing else { throw AgentDisplayPlacementError.wrongPhase }
        guard observedIdentity == records[index].identity else {
            records[index].phase = .recoveryRequired
            return false
        }
        guard let observedFrame, observedFrame.isValid else {
            records[index].phase = .recoveryRequired
            return false
        }
        if observedFrame.approximatelyEquals(records[index].originalFrame) {
            records.remove(at: index)
            return true
        }
        records[index].placedFrame = observedFrame
        records[index].phase = .recoveryRequired
        return false
    }

    mutating func prepareRestore(identity: AgentDisplayWindowIdentity, currentFrame: AgentDisplayRect,
                                 availableDisplayIDs: Set<UInt32>,
                                 localRecoveryConfirmed: Bool = false) throws -> AgentDisplayRestoreRecord {
        guard identity.isValid else { throw AgentDisplayPlacementError.invalidIdentity }
        guard currentFrame.isValid else { throw AgentDisplayPlacementError.invalidGeometry }
        guard let index = records.firstIndex(where: { $0.identity.windowID == identity.windowID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard records[index].identity == identity else { throw AgentDisplayPlacementError.identityChanged }
        if records[index].phase == .recoveryRequired && !localRecoveryConfirmed {
            throw AgentDisplayPlacementError.recoveryRequiresLocalConfirmation
        }
        guard records[index].phase == .parked || records[index].phase == .recoveryRequired else {
            throw AgentDisplayPlacementError.wrongPhase
        }
        guard availableDisplayIDs.contains(records[index].sourceDisplayID) else {
            throw AgentDisplayPlacementError.originalDisplayUnavailable
        }
        if !localRecoveryConfirmed {
            guard let placedFrame = records[index].placedFrame,
                  currentFrame.approximatelyEquals(placedFrame) else {
                throw AgentDisplayPlacementError.placementNotVerified
            }
        }
        records[index].phase = .restoring
        return records[index]
    }

    mutating func confirmRestore(recordID: UUID, observedIdentity: AgentDisplayWindowIdentity,
                                 observedFrame: AgentDisplayRect) throws -> Bool {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard observedIdentity == records[index].identity else { throw AgentDisplayPlacementError.identityChanged }
        guard records[index].phase == .restoring else { throw AgentDisplayPlacementError.wrongPhase }
        guard observedFrame.approximatelyEquals(records[index].originalFrame) else {
            records[index].phase = .recoveryRequired
            throw AgentDisplayPlacementError.restoreNotVerified
        }
        records.remove(at: index)
        return records.isEmpty
    }

    mutating func failRestore(recordID: UUID) throws {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard records[index].phase == .restoring else { throw AgentDisplayPlacementError.wrongPhase }
        records[index].phase = .recoveryRequired
    }

    mutating func cancelRestore(recordID: UUID, preserveRecoveryRequired: Bool = false) throws {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        guard records[index].phase == .restoring else { throw AgentDisplayPlacementError.wrongPhase }
        records[index].phase = preserveRecoveryRequired ? .recoveryRequired : .parked
    }

    mutating func markAgentDisplayUnavailable(_ displayID: UInt32) {
        guard displayID != 0 else { return }
        for index in records.indices where records[index].agentDisplayID == displayID {
            records[index].phase = .recoveryRequired
        }
    }

    mutating func markRecoveryRequired(recordID: UUID) throws {
        guard let index = records.firstIndex(where: { $0.recordID == recordID }) else {
            throw AgentDisplayPlacementError.recordNotFound
        }
        records[index].phase = .recoveryRequired
    }

    /// Forgets windows that no longer exist: there is nothing left to bring back, and a record kept for one could
    /// never be restored. Returns whether anything changed.
    mutating func removeRecords(_ ids: Set<UUID>) -> Bool {
        let before = records.count
        records.removeAll { ids.contains($0.recordID) }
        return records.count != before
    }

    mutating func markAllRecoverable() {
        for index in records.indices where records[index].phase != .parked {
            records[index].phase = .recoveryRequired
        }
    }

    static func targetFrame(for original: AgentDisplayRect, in display: AgentDisplayRect,
                            inset: Double = 40) -> AgentDisplayRect? {
        guard original.isValid, display.isValid, inset.isFinite, inset >= 0,
              original.width <= display.width, original.height <= display.height else { return nil }
        let x = min(display.x + inset, display.x + display.width - original.width)
        let y = min(display.y + inset, display.y + display.height - original.height)
        let target = AgentDisplayRect(x: x, y: y, width: original.width, height: original.height)
        return target.isContained(in: display) ? target : nil
    }
}
