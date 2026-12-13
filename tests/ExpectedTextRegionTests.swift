import CoreGraphics
import Foundation

@main
private enum ExpectedTextRegionTests {
    private static var failures: [String] = []

    static func main() {
        testValidationAndNormalization()
        testTraditionalChineseAndEnglishMatching()
        testCropIsTheOnlyImageSentToRecognition()
        testTextDiffIsNormalizedBooleanEvidence()
        testOCRFailureIsRedacted()
        testRecognitionFailurePropagates()
        testStopReasonFailureDetails()
        testTextAndPixelStabilityAreBothRequired()

        if failures.isEmpty {
            print("ExpectedTextRegionTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func testValidationAndNormalization() {
        check("missing expected text remains disabled", (try? ExpectedTextRegion.validatedExpectedText(nil)) == nil)
        check("blank expected text is rejected", validationFails(" \n\t"))
        check("empty expected text is rejected", validationFails(""))
        check("expected text over 256 Unicode scalars is rejected",
              validationFails(String(repeating: "x", count: ExpectedTextRegion.maximumExpectedTextLength + 1)))
        check("expected text at the scalar limit is accepted",
              (try? ExpectedTextRegion.validatedExpectedText(String(repeating: "字", count: 256))) != nil)
        check("case, compatibility, diacritic, and whitespace normalization is stable",
              ExpectedTextRegion.normalize("  ＰＡＹＭＥＮＴ   cafe\u{301} ") == "payment cafe")
    }

    private static func testTraditionalChineseAndEnglishMatching() {
        check("Traditional Chinese substring matches within a local OCR line",
              ExpectedTextRegion.matches(normalizedExpectedText: "付款完成",
                                         recognizedLines: ["狀態：付款完成，請稍候"]))
        check("English matching ignores case and normalized accents",
              ExpectedTextRegion.matches(normalizedExpectedText: "cafe ready",
                                         recognizedLines: ["CAFÉ", "READY"]))
        check("a missing phrase does not match",
              !ExpectedTextRegion.matches(normalizedExpectedText: "付款完成",
                                          recognizedLines: ["正在載入"]))
    }

    private static func testCropIsTheOnlyImageSentToRecognition() {
        let image = makeImage(width: 8, height: 6)
        let sourceFingerprint = VisualRegionPixelAdapter.fingerprint(
            image: image, x: 2, y: 1, width: 3, height: 2)
        var recognitionCalled = false
        let observed = try? ExpectedTextRegion.textObserved(
            normalizedExpectedText: "payment ready", in: image,
            x: 2, y: 1, width: 3, height: 2) { crop in
                recognitionCalled = true
                check("recognizer receives exactly the requested ROI dimensions",
                      crop.width == 3 && crop.height == 2)
                check("cropped pixels match the same top-left ROI fingerprint",
                      VisualRegionPixelAdapter.fingerprint(image: crop, x: 0, y: 0,
                                                           width: crop.width, height: crop.height) == sourceFingerprint)
                return ["Payment", "READY"]
            }
        check("local OCR matches text returned from the crop", observed == true)
        check("recognizer was called", recognitionCalled)

        var invalidRegionReachedRecognizer = false
        do {
            _ = try ExpectedTextRegion.textObserved(
                normalizedExpectedText: "anything", in: image,
                x: 7, y: 0, width: 2, height: 2) { _ in
                    invalidRegionReachedRecognizer = true
                    return ["anything"]
                }
            check("out-of-image OCR crop is rejected", false)
        } catch let error as ExpectedTextRegionError {
            check("out-of-image OCR crop fails closed", error == .invalidRegion)
        } catch {
            check("out-of-image OCR crop has the expected error", false)
        }
        check("invalid region never reaches the recognizer", !invalidRegionReachedRecognizer)
    }

    private static func testRecognitionFailurePropagates() {
        let image = makeImage(width: 4, height: 4)
        do {
            _ = try ExpectedTextRegion.textObserved(
                normalizedExpectedText: "ready", in: image,
                x: 1, y: 1, width: 2, height: 2) { _ in
                    throw ExpectedTextRegionError.recognitionFailed
                }
            check("Vision errors cannot produce a successful observation", false)
        } catch let error as ExpectedTextRegionError {
            check("Vision errors propagate as a fail-closed recognition error",
                  error == .recognitionFailed)
        } catch {
            check("Vision errors retain the fail-closed error type", false)
        }
    }

    private static func testTextDiffIsNormalizedBooleanEvidence() {
        let image = makeImage(width: 5, height: 5)
        let secret = "PRIVATE_OCR_TEXT_SENTINEL"
        var combinedPasses = 0
        do {
            let baseline = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    ["Payment", "CAFÉ"]
                }
            let finalSame = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    [" payment cafe\u{301} "]
                }
            let finalChanged = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    ["Payment pending"]
                }
            check("same local text after normalization reports no change",
                  !finalSame.differs(from: baseline))
            check("changed local text reports only a boolean change result",
                  finalChanged.differs(from: baseline))

            let combined = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    combinedPasses += 1
                    return ["Payment complete"]
                }
            check("one OCR observation supports expected_text and text-diff comparison",
                  combined.matches(normalizedExpectedText: "payment complete")
                      && combined.differs(from: baseline))
            check("combined expected_text and diff reuse one OCR pass per observation",
                  combinedPasses == 1)

            let secretObservation = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    [secret]
                }
            let differentObservation = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    ["different text"]
                }

            let output: [String: Any] = ["region_stability": [
                "text_changed": differentObservation.differs(from: secretObservation)
            ]]
            let encoded = String(data: try JSONSerialization.data(withJSONObject: output), encoding: .utf8) ?? ""
            check("serialized text-diff evidence contains no recognized text", !encoded.contains(secret))
            check("serialized text-diff evidence contains only the boolean field",
                  encoded.contains("text_changed") && !encoded.contains("Payment"))
        } catch {
            check("offline OCR observations are available for comparison", false)
        }

        do {
            _ = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 3, height: 3) { _ in
                    throw NSError(domain: secret, code: 1)
                }
            check("OCR errors cannot produce a text-diff observation", false)
        } catch {
            check("OCR failure is caught without creating a text-diff result", true)
        }
    }

    private static func testOCRFailureIsRedacted() {
        let image = makeImage(width: 4, height: 4)
        let rawError = "PRIVATE_OCR_ERROR_SENTINEL"
        do {
            _ = try ExpectedTextRegion.textObservation(
                in: image, x: 1, y: 1, width: 2, height: 2) { _ in
                    throw NSError(domain: rawError, code: 17)
                }
            check("OCR failure does not create a comparison", false)
        } catch {
            let result = failureResult(ExpectedTextRegion.recognitionFailure())
            let content = result["content"] as? [[String: Any]] ?? []
            let encoded = content.first?["text"] as? String ?? ""
            check("OCR failure output omits the raw error", !encoded.contains(rawError))
            check("OCR failure output does not expose screenshot or OCR data",
                  !encoded.contains("screenshot_id") && !encoded.contains("recognized_text"))
            check("OCR failure is a generic fail-closed tool error",
                  encoded.contains("ACTION_UNSUPPORTED") && encoded.contains("no screenshot token was issued"))
        }
    }

    private static func testStopReasonFailureDetails() {
        let mappings: [(VisualRegionStopReason, FailureKind, String)] = [
            (.timedOut, .timeout, "safe"),
            (.noProgress, .timeout, "safe"),
            (.cycleDetected, .timeout, "safe"),
            (.observationLimit, .timeout, "safe"),
            (.scopeChanged, .staleScreenshot, "refresh"),
            (.snapshotExpired, .staleScreenshot, "refresh"),
            (.invalidPolicy, .unsupported, "fix"),
            (.invalidScope, .unsupported, "fix"),
            (.incompleteObservation, .unsupported, "fix"),
            (.invalidFingerprint, .unsupported, "fix"),
            (.invalidTime, .unsupported, "fix")
        ]

        for (reason, expectedKind, expectedRetry) in mappings {
            let decision = VisualRegionStabilityDecision(status: .stopped(reason), diff: nil,
                                                        stableObservationCount: 4, observationCount: 7)
            let failure = ExpectedTextRegion.failure(decision: decision, expectedTextRequested: true)
            check("\(reason.rawValue) preserves its existing failure code", failure.kind.rawValue == expectedKind.rawValue)
            check("\(reason.rawValue) preserves its retry classification", failure.kind.retry == expectedRetry)
            guard let details = failure.details["region_wait"] as? [String: Any] else {
                check("\(reason.rawValue) includes structured region_wait details", false)
                continue
            }
            check("\(reason.rawValue) is exposed exactly", details["stop_reason"] as? String == reason.rawValue)
            check("\(reason.rawValue) includes its observation count", details["observation_count"] as? Int == 7)
            check("\(reason.rawValue) includes its stable count", details["stable_observation_count"] as? Int == 4)
            check("\(reason.rawValue) exposes the fresh-observation contract",
                  details["needs_fresh_observation"] as? Bool == reason.needsFreshObservation)
            check("\(reason.rawValue) details contain no OCR, image, or screenshot data",
                  Set(details.keys) == Set(["stop_reason", "observation_count",
                                            "stable_observation_count", "needs_fresh_observation"]))
            check("\(reason.rawValue) details do not issue a screenshot token",
                  failure.details["screenshot_id"] == nil)

            let content = failureResult(failure)["content"] as? [[String: Any]] ?? []
            let errorJSON = (content.first?["text"] as? String).flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let encodedError = errorJSON?["error"] as? [String: Any]
            let encodedRegionWait = encodedError?["region_wait"] as? [String: Any]
            check("\(reason.rawValue) details survive MCP error encoding",
                  encodedRegionWait?["stop_reason"] as? String == reason.rawValue)
        }

        let oversized = VisualRegionStabilityDecision(status: .stopped(.observationLimit), diff: nil,
                                                      stableObservationCount: 5_000, observationCount: 5_000)
        let oversizedFailure = ExpectedTextRegion.failure(decision: oversized, expectedTextRequested: false)
        let oversizedDetails = oversizedFailure.details["region_wait"] as? [String: Any]
        check("stop counts are capped at the engine observation limit",
              oversizedDetails?["observation_count"] as? Int == VisualRegionStabilityPolicy.maximumAllowedObservations
                  && oversizedDetails?["stable_observation_count"] as? Int == VisualRegionStabilityPolicy.maximumAllowedObservations)

        let negative = VisualRegionStabilityDecision(status: .stopped(.timedOut), diff: nil,
                                                     stableObservationCount: -2, observationCount: -1)
        let negativeFailure = ExpectedTextRegion.failure(decision: negative, expectedTextRequested: false)
        let negativeDetails = negativeFailure.details["region_wait"] as? [String: Any]
        check("malformed negative stop counts are clamped to zero",
              negativeDetails?["observation_count"] as? Int == 0
                  && negativeDetails?["stable_observation_count"] as? Int == 0)
    }

    private static func testTextAndPixelStabilityAreBothRequired() {
        let timeout: UInt64 = 100
        check("expected-text absence uses the whole deadline",
              ExpectedTextRegion.noProgressAfterNanoseconds(timeoutNanoseconds: timeout,
                                                           requiresChange: false,
                                                           expectedText: "ready") == timeout)
        check("require_change keeps the whole deadline without expected text",
              ExpectedTextRegion.noProgressAfterNanoseconds(timeoutNanoseconds: timeout,
                                                           requiresChange: true,
                                                           expectedText: nil) == timeout)
        check("pixel-only no-progress interval remains unchanged",
              ExpectedTextRegion.noProgressAfterNanoseconds(timeoutNanoseconds: 8_000_000_000,
                                                           requiresChange: false,
                                                           expectedText: nil) == 3_000_000_000)
        let tenSecondObservationLimit = ExpectedTextRegion.maximumObservationCount(
            timeoutNanoseconds: 10_000_000_000)
        let tenSecondPauseBudget = 10_000_000_000 / ExpectedTextRegion.observationPauseSliceNanoseconds
        check("10-second timeout observation cap exceeds the former 120-observation limit",
              tenSecondObservationLimit > 120)
        check("10-second cap covers one sample per 10 ms plus initial and deadline margin",
              tenSecondObservationLimit >= Int(tenSecondPauseBudget + 2))
        check("10-second observation cap remains within the engine's validated maximum",
              tenSecondObservationLimit <= VisualRegionStabilityPolicy.maximumAllowedObservations)
        let expectedTimeout = ExpectedTextRegion.timeoutMessage(expectedTextRequested: true)
        check("expected-text timeout names both conditions without claiming pixel-only failure",
              expectedTimeout.contains("expected text")
                  && expectedTimeout.contains("pixel stability")
                  && !expectedTimeout.contains("pixels did not reach a stable state"))
        check("pixel-only timeout wording stays unchanged",
              ExpectedTextRegion.timeoutMessage(expectedTextRequested: false)
                  == "The region pixels did not reach a stable state before the bounded wait stopped; no screenshot token was issued.")

        let scope = VisualRegionScope(
            window: .init(pid: 42, processStartSeconds: 1, processStartMicroseconds: 0, windowID: 9),
            windowFrame: CGRect(x: 0, y: 0, width: 100, height: 80),
            regionFrame: CGRect(x: 10, y: 10, width: 40, height: 20))
        let metadata = VisualRegionFingerprint.metadataItems([])!
        func pixel(_ value: UInt8) -> String {
            VisualRegionFingerprint.rgba8Pixels(Data([value, 0, 0, 255]), width: 1, height: 1)!
        }
        func policy(noProgress: UInt64, timeout: UInt64) -> VisualRegionStabilityPolicy {
            VisualRegionStabilityPolicy(stableForNanoseconds: 20,
                                        noProgressAfterNanoseconds: noProgress,
                                        timeoutAfterNanoseconds: timeout,
                                        maximumObservationAgeNanoseconds: timeout,
                                        minimumStableObservations: 2,
                                        minimumNoProgressObservations: 3,
                                        maximumObservations: 20)
        }
        func observation(_ value: UInt8, at time: UInt64) -> VisualRegionObservation {
            VisualRegionObservation(scope: scope, pixelFingerprint: pixel(value),
                                    metadataFingerprint: metadata, isComplete: true,
                                    capturedAtNanoseconds: time)
        }

        var absent = VisualRegionStabilityEngine(expectedScope: scope,
                                                  policy: policy(noProgress: timeout, timeout: timeout),
                                                  startedAtNanoseconds: 0)
        for time: UInt64 in [0, 30, 60, 99] {
            let decision = absent.observe(observation(0, at: time), conditionSatisfied: false,
                                          nowNanoseconds: time)
            check("absent expected text waits until its deadline at \(time)", decision.status == .waiting)
        }
        let absentDeadline = absent.observe(observation(0, at: 100), conditionSatisfied: false,
                                            nowNanoseconds: 100)
        check("absent expected text times out without success",
              absentDeadline.stopReason == .timedOut)

        var moving = VisualRegionStabilityEngine(expectedScope: scope,
                                                 policy: policy(noProgress: timeout, timeout: timeout),
                                                 startedAtNanoseconds: 0)
        let observedText = ExpectedTextRegion.matches(normalizedExpectedText: "ready",
                                                     recognizedLines: ["READY"])
        let movingDecisions = [
            moving.observe(observation(1, at: 0), conditionSatisfied: observedText, nowNanoseconds: 0),
            moving.observe(observation(2, at: 30), conditionSatisfied: observedText, nowNanoseconds: 30),
            moving.observe(observation(3, at: 60), conditionSatisfied: observedText, nowNanoseconds: 60)
        ]
        check("visible expected text cannot satisfy a changing pixel region",
              movingDecisions.allSatisfy { $0.status == .waiting })

        var stable = VisualRegionStabilityEngine(expectedScope: scope,
                                                 policy: policy(noProgress: timeout, timeout: timeout),
                                                 startedAtNanoseconds: 0)
        _ = stable.observe(observation(1, at: 0), conditionSatisfied: observedText, nowNanoseconds: 0)
        let success = stable.observe(observation(1, at: 30), conditionSatisfied: observedText,
                                     nowNanoseconds: 30)
        check("expected text plus stable pixels completes", success.status == .stable)

        var changed = VisualRegionStabilityEngine(expectedScope: scope,
                                                  policy: policy(noProgress: timeout, timeout: timeout),
                                                  startedAtNanoseconds: 0,
                                                  requiresPixelChange: true,
                                                  baselinePixelFingerprint: pixel(1),
                                                  baselineMetadataFingerprint: metadata)
        let unchangedDecision = changed.observe(observation(1, at: 0),
                                                conditionSatisfied: observedText,
                                                nowNanoseconds: 0)
        check("require_change blocks text present on the baseline image",
              unchangedDecision.status == .waiting)
        _ = changed.observe(observation(2, at: 30), conditionSatisfied: observedText, nowNanoseconds: 30)
        let changedSuccess = changed.observe(observation(2, at: 60),
                                             conditionSatisfied: observedText,
                                             nowNanoseconds: 60)
        check("require_change still needs the text and stable changed pixels",
              changedSuccess.status == .stable)
    }

    private static func validationFails(_ text: String) -> Bool {
        do {
            _ = try ExpectedTextRegion.validatedExpectedText(text)
            return false
        } catch {
            return true
        }
    }

    private static func makeImage(width: Int, height: Int) -> CGImage {
        var bytes = [UInt8]()
        bytes.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                bytes.append(UInt8(x * 23))
                bytes.append(UInt8(y * 31))
                bytes.append(UInt8((x + y) * 13))
                bytes.append(255)
            }
        }
        let data = Data(bytes) as CFData
        let provider = CGDataProvider(data: data)!
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                      | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)!
    }

    private static func check(_ description: String, _ condition: Bool) {
        if !condition { failures.append(description) }
    }
}
