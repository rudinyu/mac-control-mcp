import Foundation
import Darwin
import CoreGraphics

/// The identity recorded by a screenshot or by the Accessibility window matched to it.
/// PID alone is insufficient because macOS can reuse it after an app quits.
struct ComputerUseObservationIdentity {
    let pid: pid_t
    let processStart: timeval
    let windowID: UInt32
    let frame: CGRect?
}

/// Whether two observations are known to describe the same live window at the same position.
enum ComputerUseObservationAssociation {
    enum Reason: String, Equatable {
        case processChanged = "process_changed"
        case windowChanged = "window_changed"
        case positionUnavailable = "position_unavailable"
        case positionChanged = "position_changed"
    }

    enum Result: Equatable {
        case paired
        case unpaired(Reason)
    }

    /// Result of reading an AX tree between the selected-window check and the live identity check.
    /// Keeping the callback inside this seam makes the exact read interval injectable in offline tests.
    enum ReadResult<Value> {
        case success(value: Value, match: Result)
        case failure(error: Error, initialMatch: Result)
    }

    /// Reads the AX tree even when the initial identity does not match, then compares the live
    /// identity sampled after that read. An initial mismatch remains authoritative.
    static func readAndCompare<Value>(image: ComputerUseObservationIdentity,
                                      selected: ComputerUseObservationIdentity,
                                      read: () throws -> Value,
                                      currentIdentity: () -> ComputerUseObservationIdentity) -> ReadResult<Value> {
        let initialMatch = compare(image, selected)
        do {
            let value = try read()
            let currentMatch = compare(image, currentIdentity())
            return .success(value: value, match: initialMatch == .paired ? currentMatch : initialMatch)
        } catch {
            return .failure(error: error, initialMatch: initialMatch)
        }
    }

    /// Confirms that an AX window was matched to the exact requested public window ID.
    /// When the runtime AX window-number bridge is unavailable, the caller may rely on the
    /// existing unique full-frame match instead.
    static func matchesRequestedWindow(requestedWindowID: UInt32, screenWindowID: UInt32,
                                       accessibilityWindowID: UInt32?, framesMatch: Bool) -> Bool {
        guard screenWindowID == requestedWindowID else { return false }
        if let accessibilityWindowID { return accessibilityWindowID == requestedWindowID }
        return framesMatch
    }

    /// Frames use Quartz points. A one-point tolerance matches the existing AX-to-window pairing guard.
    static func compare(_ image: ComputerUseObservationIdentity,
                        _ accessibility: ComputerUseObservationIdentity) -> Result {
        guard image.pid == accessibility.pid,
              image.processStart.tv_sec == accessibility.processStart.tv_sec,
              image.processStart.tv_usec == accessibility.processStart.tv_usec else {
            return .unpaired(.processChanged)
        }
        guard image.windowID == accessibility.windowID else { return .unpaired(.windowChanged) }
        guard let imageFrame = image.frame, let accessibilityFrame = accessibility.frame,
              valid(imageFrame), valid(accessibilityFrame) else {
            return .unpaired(.positionUnavailable)
        }
        guard abs(imageFrame.minX - accessibilityFrame.minX) <= 1,
              abs(imageFrame.minY - accessibilityFrame.minY) <= 1,
              abs(imageFrame.width - accessibilityFrame.width) <= 1,
              abs(imageFrame.height - accessibilityFrame.height) <= 1 else {
            return .unpaired(.positionChanged)
        }
        return .paired
    }

    private static func valid(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.width.isFinite && frame.height.isFinite
            && frame.width > 0 && frame.height > 0
    }
}

/// Keeps capture diagnostics needed to choose a safe follow-up window after an AX-only result.
enum ComputerUseCaptureRecovery {
    static func details(from error: Error) -> [String: Any]? {
        guard let failure = error as? ToolFailure, !failure.details.isEmpty else { return nil }
        return failure.details
    }

    static func candidateWindowIDs(in details: [String: Any]?) -> [UInt32] {
        let candidates = details?["candidates"] as? [[String: Any]] ?? []
        return candidates.compactMap { candidate in
            guard let id = candidate["window_id"] as? Int, id > 0, id <= Int(UInt32.max) else { return nil }
            return UInt32(id)
        }
    }

    static func nextStep(imageAvailable: Bool, details: [String: Any]?) -> String? {
        guard !imageAvailable, !candidateWindowIDs(in: details).isEmpty else { return nil }
        return "Choose a window_id from capture_details.candidates and request a fresh screenshot with include_accessibility=true; this result has no pixel coordinates or screenshot_id."
    }
}

/// Describes which parts of a computer-use observation are safe to use together.
/// `imageAvailable` reports whether pixels were physically returned; `screenshotBaselineValid`
/// reports whether those pixels still authorize visual input or can be paired with AX refs.
enum ComputerUseObservationSummary {
    static func make(imageAvailable: Bool,
                     accessibilityAvailable: Bool,
                     accessibilityPairedToImage: Bool,
                     accessibilityComplete: Bool?,
                     accessibilityReason: String? = nil,
                     accessibilityMatchReason: String? = nil,
                     captureError: Error? = nil,
                     screenshotBaselineValid: Bool = true) -> [String: Any] {
        let paired = imageAvailable && screenshotBaselineValid && accessibilityPairedToImage
        let status: String
        if !screenshotBaselineValid { status = "invalidated" }
        else if !imageAvailable { status = "accessibility_only" }
        else if !accessibilityAvailable { status = "image_only" }
        else if paired, accessibilityComplete == true { status = "paired" }
        else if paired { status = "partial" }
        else { status = "unpaired" }

        let reason = captureError?.localizedDescription
            ?? accessibilityReason
            ?? accessibilityMatchReason
            ?? (accessibilityComplete == false ? "The AX tree is partial; missing elements are not confirmed absent." : nil)

        // A baseline can become stale while the optional AX read is in progress. The returned data remains
        // physically present for diagnostics, but none of it should be treated as action evidence.
        let evidence = (imageAvailable && screenshotBaselineValid ? ["validated_window_pixels"] : [])
            + (accessibilityAvailable && screenshotBaselineValid ? ["accessibility_tree"] : [])
            + (paired ? ["process_window_position_match"] : [])

        let captureDetails = captureError.flatMap { ComputerUseCaptureRecovery.details(from: $0) }
        let nextStep: String
        if !screenshotBaselineValid {
            nextStep = "Discard the returned pixels and all AX refs from this observation. Request a fresh screenshot and AX observation before any visual or AX action; no screenshot_id was issued."
        } else if let candidateNextStep = ComputerUseCaptureRecovery.nextStep(
            imageAvailable: imageAvailable, details: captureDetails) {
            nextStep = candidateNextStep
        } else {
            switch status {
            case "paired": nextStep = "Use the matched pixels or AX refs for one action, then inspect the returned result before another effect."
            case "partial": nextStep = "Use only reported AX elements; missing elements remain unknown, and inspect the pixels before choosing a visual fallback."
            case "unpaired": nextStep = "Use the AX tree and pixels independently; do not assume an AX element corresponds to a location in this image."
            case "image_only": nextStep = "Inspect the image and use its screenshot_id for at most one visual action; request a fresh observation before another effect."
            default: nextStep = "Use the AX tree or refs; no screenshot_id was issued, so do not send pixel coordinates. Resolve the capture reason before visual input."
            }
        }

        return ["status": status, "paired": paired,
                "image_available": imageAvailable, "baseline_valid": screenshotBaselineValid,
                "accessibility_available": accessibilityAvailable,
                "reason": reason.map { $0 as Any } ?? NSNull(),
                "evidence": evidence, "next_step": nextStep]
    }
}

/// Chooses structured failure guidance for a computer-use response. A posted input always keeps
/// OUTCOME_UNKNOWN precedence; before any event is posted, capture invalidation outranks AX status.
struct ComputerUseObservationResponseFailure {
    let code: String?
    let retry: String?

    static func resolve(eventPosted: Bool,
                        captureError: Error?,
                        accessibilityCode: String?,
                        accessibilityRetry: String?) -> ComputerUseObservationResponseFailure {
        if eventPosted {
            return ComputerUseObservationResponseFailure(code: FailureKind.outcomeUnknown.rawValue,
                                                         retry: FailureKind.outcomeUnknown.retry)
        }
        if let captureError {
            let failure = captureError as? ToolFailure
            let kind = failure?.kind ?? .outcomeUnknown
            return ComputerUseObservationResponseFailure(code: kind.rawValue, retry: kind.retry)
        }
        return ComputerUseObservationResponseFailure(code: accessibilityCode, retry: accessibilityRetry)
    }
}
