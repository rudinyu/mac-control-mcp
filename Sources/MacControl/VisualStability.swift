import CoreGraphics
import CryptoKit
import Foundation

/// Stable identity and Quartz-point geometry for one window and one requested region.
/// The region and window frames use the same screen coordinate space.
struct VisualRegionScope: Equatable {
    struct WindowIdentity: Equatable {
        let pid: Int32
        let processStartSeconds: Int64
        let processStartMicroseconds: Int32
        let windowID: UInt32

        fileprivate var isValid: Bool {
            pid > 0 && processStartSeconds >= 0
                && (0..<1_000_000).contains(processStartMicroseconds)
                && windowID != 0
        }
    }

    let window: WindowIdentity
    let windowFrame: CGRect
    let regionFrame: CGRect

    fileprivate var isValid: Bool {
        guard window.isValid, Self.isFinitePositive(windowFrame), Self.isFinitePositive(regionFrame) else {
            return false
        }
        return regionFrame.minX >= windowFrame.minX
            && regionFrame.minY >= windowFrame.minY
            && regionFrame.maxX <= windowFrame.maxX
            && regionFrame.maxY <= windowFrame.maxY
    }

    private static func isFinitePositive(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.width.isFinite && rect.height.isFinite
            && rect.width > 0 && rect.height > 0
            && rect.maxX.isFinite && rect.maxY.isFinite
    }
}

/// Hashes region evidence before it enters the stability engine. Pixel bytes and metadata strings
/// are consumed transiently; only their SHA-256 fingerprints are retained internally. Adapters
/// and tool output must expose change booleans and reason codes, never fingerprints: hashes of
/// short UI text can be guessed.
enum VisualRegionFingerprint {
    static let maximumPixelInputBytes = 64 * 1024 * 1024
    static let maximumMetadataItems = 4_096
    static let maximumMetadataItemBytes = 16 * 1024
    static let maximumMetadataBytes = 1024 * 1024

    /// Hashes top-to-bottom RGBA8 pixels for one cropped region. `bytesPerRow` may include
    /// padding, but the supplied Data must contain exactly `bytesPerRow * height` bytes.
    /// Padding is excluded from the digest. Returns nil for invalid dimensions, stride,
    /// overflow, mismatched length, or input above the fixed memory bound.
    static func rgba8Pixels(_ bytes: Data, width: Int, height: Int,
                            bytesPerRow requestedBytesPerRow: Int? = nil) -> String? {
        guard width > 0, height > 0, width <= Int.max / 4 else {
            return nil
        }
        let pixelBytesPerRow = width * 4
        let bytesPerRow = requestedBytesPerRow ?? pixelBytesPerRow
        guard bytesPerRow >= pixelBytesPerRow,
              height <= Int.max / bytesPerRow,
              bytesPerRow * height == bytes.count,
              bytes.count <= maximumPixelInputBytes else { return nil }

        var hasher = SHA256()
        hasher.update(data: Data("visual-region-rgba8-v1".utf8))
        var dimensions = Data()
        append(UInt64(width), to: &dimensions)
        append(UInt64(height), to: &dimensions)
        hasher.update(data: dimensions)
        for row in 0..<height {
            let start = row * bytesPerRow
            hasher.update(data: bytes[start..<(start + pixelBytesPerRow)])
        }
        return sha256HexBytes(hasher.finalize())
    }

    /// Hashes ordered metadata items after Unicode NFC normalization and length-prefix encoding.
    /// Item order is significant so callers can preserve visual or accessibility reading order.
    static func metadataItems(_ items: [String]) -> String? {
        guard items.count <= maximumMetadataItems else { return nil }
        var payload = Data("visual-region-metadata-v1".utf8)
        for item in items {
            guard item.utf8.count <= maximumMetadataItemBytes else { return nil }
            let normalized = Data(item.precomposedStringWithCanonicalMapping.utf8)
            guard normalized.count <= maximumMetadataItemBytes,
                  payload.count <= maximumMetadataBytes - 8,
                  normalized.count <= maximumMetadataBytes - payload.count - 8 else { return nil }
            append(UInt64(normalized.count), to: &payload)
            payload.append(normalized)
        }
        guard payload.count <= maximumMetadataBytes else { return nil }
        return sha256Hex(payload)
    }

    fileprivate static func isValidSHA256Hex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    private static func append(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xff))
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return sha256HexBytes(SHA256.hash(data: data), digits: digits)
    }

    private static func sha256HexBytes<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        sha256HexBytes(bytes, digits: Array("0123456789abcdef".utf8))
    }

    private static func sha256HexBytes<Bytes: Sequence>(_ bytes: Bytes, digits: [UInt8]) -> String where Bytes.Element == UInt8 {
        var result = [UInt8]()
        result.reserveCapacity(64)
        for byte in bytes {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

/// One complete, compact observation. It contains no screenshot or raw metadata.
struct VisualRegionObservation: Equatable {
    let scope: VisualRegionScope
    let pixelFingerprint: String
    let metadataFingerprint: String
    let isComplete: Bool
    let capturedAtNanoseconds: UInt64
}

struct VisualRegionStabilityPolicy: Equatable {
    static let maximumAllowedTimeoutNanoseconds: UInt64 = 60_000_000_000
    static let maximumAllowedObservations = 1_024

    let stableForNanoseconds: UInt64
    let noProgressAfterNanoseconds: UInt64
    let timeoutAfterNanoseconds: UInt64
    let maximumObservationAgeNanoseconds: UInt64
    let minimumStableObservations: Int
    let minimumNoProgressObservations: Int
    let maximumObservations: Int

    var isValid: Bool {
        stableForNanoseconds > 0 && noProgressAfterNanoseconds > 0
            && timeoutAfterNanoseconds > 0 && maximumObservationAgeNanoseconds > 0
            && minimumStableObservations >= 2 && minimumNoProgressObservations >= 2
            && maximumObservations >= minimumStableObservations
            && maximumObservations >= minimumNoProgressObservations
            && maximumObservations <= Self.maximumAllowedObservations
            && stableForNanoseconds <= timeoutAfterNanoseconds
            && noProgressAfterNanoseconds <= timeoutAfterNanoseconds
            && timeoutAfterNanoseconds <= Self.maximumAllowedTimeoutNanoseconds
            && maximumObservationAgeNanoseconds <= timeoutAfterNanoseconds
    }

    static let `default` = VisualRegionStabilityPolicy(
        stableForNanoseconds: 500_000_000,
        noProgressAfterNanoseconds: 3_000_000_000,
        timeoutAfterNanoseconds: 10_000_000_000,
        maximumObservationAgeNanoseconds: 2_000_000_000,
        minimumStableObservations: 2,
        minimumNoProgressObservations: 3,
        maximumObservations: 30)
}

struct VisualRegionDiffEvidence: Equatable {
    let pixelsChanged: Bool
    let metadataChanged: Bool

    fileprivate init(previousPixelFingerprint: String, currentPixelFingerprint: String,
                     previousMetadataFingerprint: String, currentMetadataFingerprint: String) {
        pixelsChanged = previousPixelFingerprint != currentPixelFingerprint
        metadataChanged = previousMetadataFingerprint != currentMetadataFingerprint
    }

    var changed: Bool { pixelsChanged || metadataChanged }
}

enum VisualRegionStopReason: String, Equatable {
    case invalidPolicy = "invalid_policy"
    case invalidScope = "invalid_scope"
    case scopeChanged = "scope_changed"
    case incompleteObservation = "incomplete_observation"
    case invalidFingerprint = "invalid_fingerprint"
    case invalidTime = "invalid_time"
    case snapshotExpired = "snapshot_expired"
    case timedOut = "timed_out"
    case noProgress = "no_progress"
    case cycleDetected = "cycle_detected"
    case observationLimit = "observation_limit"

    var needsFreshObservation: Bool {
        switch self {
        case .invalidScope, .scopeChanged, .incompleteObservation, .invalidFingerprint, .snapshotExpired:
            return true
        case .invalidPolicy, .invalidTime, .timedOut, .noProgress, .cycleDetected, .observationLimit:
            return false
        }
    }
}

enum VisualRegionStabilityStatus: Equatable {
    case waiting
    case stable
    case stopped(VisualRegionStopReason)
}

struct VisualRegionStabilityDecision: Equatable {
    let status: VisualRegionStabilityStatus
    let diff: VisualRegionDiffEvidence?
    let stableObservationCount: Int
    let observationCount: Int

    var stopReason: VisualRegionStopReason? {
        guard case let .stopped(reason) = status else { return nil }
        return reason
    }

    var needsFreshObservation: Bool { stopReason?.needsFreshObservation ?? false }
}

/// Pure, bounded state machine for deciding when one scoped region is stable.
/// The engine keeps fingerprints and timestamps only, never captured pixels or metadata text.
struct VisualRegionStabilityEngine {
    private let expectedScope: VisualRegionScope
    private let policy: VisualRegionStabilityPolicy
    private let startedAtNanoseconds: UInt64
    private let requiresPixelChange: Bool
    private let baselinePixelFingerprint: String?
    private let baselineMetadataFingerprint: String?

    private var previousObservation: VisualRegionObservation?
    private var stateHistory: [String] = []
    private var lastChangeAtNanoseconds: UInt64?
    private var conditionTrueSinceNanoseconds: UInt64?
    private var stableObservationCount = 0
    private var observationCount = 0
    private var terminalDecision: VisualRegionStabilityDecision?

    init(expectedScope: VisualRegionScope,
         policy: VisualRegionStabilityPolicy = .default,
         startedAtNanoseconds: UInt64,
         requiresPixelChange: Bool = false,
         baselinePixelFingerprint: String? = nil,
         baselineMetadataFingerprint: String? = nil) {
        self.expectedScope = expectedScope
        self.policy = policy
        self.startedAtNanoseconds = startedAtNanoseconds
        self.requiresPixelChange = requiresPixelChange
        self.baselinePixelFingerprint = baselinePixelFingerprint
        self.baselineMetadataFingerprint = baselineMetadataFingerprint
    }

    mutating func observe(_ observation: VisualRegionObservation,
                          conditionSatisfied: Bool,
                          nowNanoseconds: UInt64) -> VisualRegionStabilityDecision {
        if let terminalDecision { return terminalDecision }
        guard policy.isValid else { return stop(.invalidPolicy) }
        guard !requiresPixelChange
                || (baselinePixelFingerprint.map(VisualRegionFingerprint.isValidSHA256Hex) == true
                    && baselineMetadataFingerprint.map(VisualRegionFingerprint.isValidSHA256Hex) == true) else {
            return stop(.invalidFingerprint)
        }
        guard expectedScope.isValid, observation.scope.isValid else { return stop(.invalidScope) }
        guard observation.scope == expectedScope else { return stop(.scopeChanged) }
        guard observation.isComplete else { return stop(.incompleteObservation) }
        guard VisualRegionFingerprint.isValidSHA256Hex(observation.pixelFingerprint),
              VisualRegionFingerprint.isValidSHA256Hex(observation.metadataFingerprint) else {
            return stop(.invalidFingerprint)
        }
        guard nowNanoseconds >= startedAtNanoseconds,
              nowNanoseconds >= observation.capturedAtNanoseconds else {
            return stop(.invalidTime)
        }
        guard nowNanoseconds - observation.capturedAtNanoseconds <= policy.maximumObservationAgeNanoseconds else {
            return stop(.snapshotExpired)
        }
        if let previousObservation,
           observation.capturedAtNanoseconds <= previousObservation.capturedAtNanoseconds {
            return stop(.invalidTime)
        }

        observationCount += 1
        let state = stateKey(for: observation)
        let satisfiedCondition = conditionSatisfied
            && (!requiresPixelChange || observation.pixelFingerprint != baselinePixelFingerprint)
        var diff: VisualRegionDiffEvidence?

        if let previousObservation {
            diff = VisualRegionDiffEvidence(
                previousPixelFingerprint: previousObservation.pixelFingerprint,
                currentPixelFingerprint: observation.pixelFingerprint,
                previousMetadataFingerprint: previousObservation.metadataFingerprint,
                currentMetadataFingerprint: observation.metadataFingerprint)

            if diff?.changed == true {
                if stateHistory.dropLast().contains(state) { return stop(.cycleDetected, diff: diff) }
                stateHistory.append(state)
                lastChangeAtNanoseconds = observation.capturedAtNanoseconds
                stableObservationCount = 1
            } else {
                stableObservationCount += 1
            }
        } else {
            if requiresPixelChange,
               let baselinePixelFingerprint, let baselineMetadataFingerprint,
               observation.pixelFingerprint != baselinePixelFingerprint
                    || observation.metadataFingerprint != baselineMetadataFingerprint {
                stateHistory = [stateKey(pixelFingerprint: baselinePixelFingerprint,
                                         metadataFingerprint: baselineMetadataFingerprint), state]
            } else {
                stateHistory = [state]
            }
            lastChangeAtNanoseconds = observation.capturedAtNanoseconds
            stableObservationCount = 1
        }

        previousObservation = observation
        if satisfiedCondition {
            if conditionTrueSinceNanoseconds == nil {
                conditionTrueSinceNanoseconds = observation.capturedAtNanoseconds
            }
        } else {
            conditionTrueSinceNanoseconds = nil
        }

        // The global deadline is hard: a late sample cannot turn an expired wait into success.
        if nowNanoseconds - startedAtNanoseconds >= policy.timeoutAfterNanoseconds {
            return stop(.timedOut, diff: diff)
        }

        let stableDuration = observation.capturedAtNanoseconds - (lastChangeAtNanoseconds ?? observation.capturedAtNanoseconds)
        let conditionDuration = conditionTrueSinceNanoseconds.map {
            observation.capturedAtNanoseconds - $0
        } ?? 0
        if satisfiedCondition,
           stableObservationCount >= policy.minimumStableObservations,
           stableDuration >= policy.stableForNanoseconds,
           conditionDuration >= policy.stableForNanoseconds {
            return finish(.stable, diff: diff)
        }

        if !satisfiedCondition,
           stableObservationCount >= policy.minimumNoProgressObservations,
           stableDuration >= policy.noProgressAfterNanoseconds {
            return stop(.noProgress, diff: diff)
        }

        if observationCount >= policy.maximumObservations {
            return stop(.observationLimit, diff: diff)
        }
        return decision(.waiting, diff: diff)
    }

    private func stateKey(for observation: VisualRegionObservation) -> String {
        stateKey(pixelFingerprint: observation.pixelFingerprint,
                 metadataFingerprint: observation.metadataFingerprint)
    }

    private func stateKey(pixelFingerprint: String, metadataFingerprint: String) -> String {
        "\(pixelFingerprint):\(metadataFingerprint)"
    }

    private mutating func finish(_ status: VisualRegionStabilityStatus,
                                 diff: VisualRegionDiffEvidence?) -> VisualRegionStabilityDecision {
        let result = decision(status, diff: diff)
        terminalDecision = result
        return result
    }

    private mutating func stop(_ reason: VisualRegionStopReason,
                               diff: VisualRegionDiffEvidence? = nil) -> VisualRegionStabilityDecision {
        finish(.stopped(reason), diff: diff)
    }

    private func decision(_ status: VisualRegionStabilityStatus,
                          diff: VisualRegionDiffEvidence?) -> VisualRegionStabilityDecision {
        VisualRegionStabilityDecision(status: status, diff: diff,
                                      stableObservationCount: stableObservationCount,
                                      observationCount: observationCount)
    }
}
