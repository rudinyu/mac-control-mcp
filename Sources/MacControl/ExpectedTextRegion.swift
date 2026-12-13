import CoreGraphics
import Foundation
import Vision

enum ExpectedTextRegionError: Error, Equatable, LocalizedError {
    case emptyExpectedText
    case expectedTextTooLong
    case invalidRegion
    case recognitionFailed

    var errorDescription: String? {
        switch self {
        case .emptyExpectedText: return "expected_text must contain non-whitespace text."
        case .expectedTextTooLong: return "expected_text exceeds the 256-character limit."
        case .invalidRegion: return "The expected-text region is not a valid in-image pixel rectangle."
        case .recognitionFailed: return "Local Vision recognition failed; no screenshot token was issued."
        }
    }
}

/// Local-only matching for `mac_computer_use action=wait_region`.
/// Vision receives only a copied CGImage crop, never the complete screenshot.
enum ExpectedTextRegion {
    struct TextObservation {
        private let normalizedText: String

        init(recognizedLines: [String]) {
            normalizedText = ExpectedTextRegion.normalize(recognizedLines.joined(separator: " "))
        }

        func matches(normalizedExpectedText: String) -> Bool {
            let expected = ExpectedTextRegion.normalize(normalizedExpectedText)
            return !expected.isEmpty && !normalizedText.isEmpty && normalizedText.contains(expected)
        }

        func differs(from other: TextObservation) -> Bool {
            normalizedText != other.normalizedText
        }
    }

    static let maximumExpectedTextLength = 256
    static let observationPauseSliceNanoseconds: UInt64 = 10_000_000
    private static let maximumRecognitionCandidates = 256
    private static let maximumRecognizedCharacters = 32_768

    static func validatedExpectedText(_ value: String?) throws -> String? {
        guard let value else { return nil }
        guard value.unicodeScalars.count <= maximumExpectedTextLength else {
            throw ExpectedTextRegionError.expectedTextTooLong
        }
        let normalized = normalize(value)
        guard !normalized.isEmpty else { throw ExpectedTextRegionError.emptyExpectedText }
        return normalized
    }

    static func normalize(_ value: String) -> String {
        let folded = value.precomposedStringWithCompatibilityMapping.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func matches(normalizedExpectedText: String, recognizedLines: [String]) -> Bool {
        TextObservation(recognizedLines: recognizedLines)
            .matches(normalizedExpectedText: normalizedExpectedText)
    }

    static func noProgressAfterNanoseconds(timeoutNanoseconds: UInt64,
                                           requiresChange: Bool,
                                           expectedText: String?) -> UInt64 {
        requiresChange || expectedText != nil
            ? timeoutNanoseconds
            : min(3_000_000_000, timeoutNanoseconds)
    }

    static func maximumObservationCount(timeoutNanoseconds: UInt64) -> Int {
        let pauseCount = timeoutNanoseconds / observationPauseSliceNanoseconds
            + (timeoutNanoseconds % observationPauseSliceNanoseconds == 0 ? 0 : 1)
        let requiredCount = pauseCount + 2 // Initial sample and a deadline-boundary margin.
        return Int(min(requiredCount,
                       UInt64(VisualRegionStabilityPolicy.maximumAllowedObservations)))
    }

    static func timeoutMessage(expectedTextRequested: Bool) -> String {
        if expectedTextRequested {
            return "The expected text and region pixel stability conditions were not both met before the bounded wait stopped; no screenshot token was issued."
        }
        return "The region pixels did not reach a stable state before the bounded wait stopped; no screenshot token was issued."
    }

    static func recognitionFailure() -> ToolFailure {
        ToolFailure("Local Vision recognition failed inside the requested region; no screenshot token was issued.", .unsupported)
    }

    static func failure(decision: VisualRegionStabilityDecision,
                        expectedTextRequested: Bool) -> ToolFailure {
        guard let reason = decision.stopReason else {
            return ToolFailure("The region wait ended without a stop reason; no screenshot token was issued.", .internalError)
        }

        let failure: ToolFailure
        switch reason {
        case .timedOut, .noProgress, .cycleDetected, .observationLimit:
            failure = ToolFailure(timeoutMessage(expectedTextRequested: expectedTextRequested), .timeout)
        case .scopeChanged, .snapshotExpired:
            failure = ToolFailure("The selected window or region scope changed during the wait; capture it again before another action.", .staleScreenshot)
        case .invalidPolicy, .invalidScope, .incompleteObservation, .invalidFingerprint, .invalidTime:
            failure = ToolFailure("The region stability observation could not be safely validated; capture a fresh screenshot and retry.", .unsupported)
        }

        let maximum = VisualRegionStabilityPolicy.maximumAllowedObservations
        let observationCount = min(max(decision.observationCount, 0), maximum)
        let stableObservationCount = min(max(decision.stableObservationCount, 0), observationCount)
        var result = failure
        result.details["region_wait"] = [
            "stop_reason": reason.rawValue,
            "observation_count": observationCount,
            "stable_observation_count": stableObservationCount,
            "needs_fresh_observation": reason.needsFreshObservation
        ]
        return result
    }

    static func crop(image: CGImage, x: Int, y: Int, width: Int, height: Int) throws -> CGImage {
        guard x >= 0, y >= 0, width > 0, height > 0,
              x <= image.width, y <= image.height,
              width <= image.width - x, height <= image.height - y,
              let crop = image.cropping(to: CGRect(x: x, y: y, width: width, height: height)),
              crop.width == width, crop.height == height else {
            throw ExpectedTextRegionError.invalidRegion
        }
        return crop
    }

    static func textObserved(normalizedExpectedText: String,
                             in image: CGImage,
                             x: Int, y: Int, width: Int, height: Int,
                             recognize: (CGImage) throws -> [String]) throws -> Bool {
        try textObservation(in: image, x: x, y: y, width: width, height: height,
                            recognize: recognize)
            .matches(normalizedExpectedText: normalizedExpectedText)
    }

    static func textObservation(in image: CGImage,
                                x: Int, y: Int, width: Int, height: Int,
                                recognize: (CGImage) throws -> [String]) throws -> TextObservation {
        let region = try crop(image: image, x: x, y: y, width: width, height: height)
        return TextObservation(recognizedLines: try recognize(region))
    }

    static func visionTextObservation(in image: CGImage,
                                      x: Int, y: Int, width: Int, height: Int) throws -> TextObservation {
        try textObservation(in: image, x: x, y: y, width: width, height: height,
                            recognize: recognizeWithVision)
    }

    static func visionTextObserved(normalizedExpectedText: String,
                                   in image: CGImage,
                                   x: Int, y: Int, width: Int, height: Int) throws -> Bool {
        try visionTextObservation(in: image, x: x, y: y, width: width, height: height)
            .matches(normalizedExpectedText: normalizedExpectedText)
    }

    private static func recognizeWithVision(_ crop: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        do {
            try VNImageRequestHandler(cgImage: crop).perform([request])
        } catch {
            throw ExpectedTextRegionError.recognitionFailed
        }

        var lines: [String] = []
        var remainingCharacters = maximumRecognizedCharacters
        for observation in (request.results ?? []).prefix(maximumRecognitionCandidates) {
            guard remainingCharacters > 0,
                  let candidate = observation.topCandidates(1).first,
                  !candidate.string.isEmpty else { continue }
            let line = String(candidate.string.prefix(remainingCharacters))
            lines.append(line)
            remainingCharacters -= line.unicodeScalars.count
        }
        return lines
    }
}
