import Foundation
import Darwin

@main
struct ComputerUseObservationTests {
    private static var failures: [String] = []

    static func main() {
        let start = timeval(tv_sec: 100, tv_usec: 42)
        let image = identity(pid: 123, start: start, windowID: 456,
                             frame: CGRect(x: 100, y: 200, width: 600, height: 400))

        check("same process, window and frame pair", compare(image, image) == .paired)
        let onePointDrift = identity(pid: 123, start: start, windowID: 456,
                                     frame: CGRect(x: 101, y: 199, width: 601, height: 399))
        check("one-point measurement tolerance pairs", compare(image, onePointDrift) == .paired)
        check("different process is not paired",
              compare(image, identity(pid: 124, start: start, windowID: 456, frame: image.frame))
                == .unpaired(.processChanged))
        check("relaunch with reused PID is not paired",
              compare(image, identity(pid: 123, start: timeval(tv_sec: 101, tv_usec: 42),
                                      windowID: 456, frame: image.frame))
                == .unpaired(.processChanged))
        check("different window is not paired",
              compare(image, identity(pid: 123, start: start, windowID: 457, frame: image.frame))
                == .unpaired(.windowChanged))
        check("missing frame is not paired",
              compare(image, identity(pid: 123, start: start, windowID: 456, frame: nil))
                == .unpaired(.positionUnavailable))
        check("moved window is not paired",
              compare(image, identity(pid: 123, start: start, windowID: 456,
                                      frame: CGRect(x: 102, y: 200, width: 600, height: 400)))
                == .unpaired(.positionChanged))
        check("invalid size is not paired",
              compare(image, identity(pid: 123, start: start, windowID: 456,
                                      frame: CGRect(x: 100, y: 200, width: 0, height: 400)))
                == .unpaired(.positionUnavailable))

        var currentIdentity = image
        var axReadCount = 0
        let stableRead = ComputerUseObservationAssociation.readAndCompare(
            image: image, selected: image,
            read: { axReadCount += 1; return "AX tree" },
            currentIdentity: { currentIdentity })
        check("stable identity pairs around the AX tree read",
              readMatch(stableRead) == .paired && axReadCount == 1)

        let mismatchedInitial = identity(pid: 123, start: timeval(tv_sec: 101, tv_usec: 42),
                                         windowID: 456, frame: image.frame)
        currentIdentity = image
        axReadCount = 0
        let initialMismatchRead = ComputerUseObservationAssociation.readAndCompare(
            image: image, selected: mismatchedInitial,
            read: {
                axReadCount += 1
                currentIdentity = identity(pid: 123, start: start, windowID: 457, frame: image.frame)
                return "AX tree"
            },
            currentIdentity: { currentIdentity })
        check("initial mismatch still reads AX and takes precedence over post-read mismatch",
              readMatch(initialMismatchRead) == .unpaired(.processChanged) && axReadCount == 1)

        let reusedPID = identity(pid: 123, start: timeval(tv_sec: 101, tv_usec: 42),
                                 windowID: 456, frame: image.frame)
        check("same PID with changed process start during AX read fails closed",
              readMatch(readWithMutation(image: image, changedIdentity: reusedPID))
                == .unpaired(.processChanged))
        let changedWindow = identity(pid: 123, start: start, windowID: 457, frame: image.frame)
        check("changed window ID during AX read fails closed",
              readMatch(readWithMutation(image: image, changedIdentity: changedWindow))
                == .unpaired(.windowChanged))
        let movedFrame = identity(pid: 123, start: start, windowID: 456,
                                  frame: CGRect(x: 102, y: 200, width: 600, height: 400))
        check("moved frame during AX read fails closed",
              readMatch(readWithMutation(image: image, changedIdentity: movedFrame))
                == .unpaired(.positionChanged))
        let resizedFrame = identity(pid: 123, start: start, windowID: 456,
                                    frame: CGRect(x: 100, y: 200, width: 602, height: 400))
        check("resized frame during AX read fails closed",
              readMatch(readWithMutation(image: image, changedIdentity: resizedFrame))
                == .unpaired(.positionChanged))

        let requestedNonfocusedWindow: UInt32 = 202
        check("requested nonfocused window rejects the focused AX window",
              !ComputerUseObservationAssociation.matchesRequestedWindow(
                requestedWindowID: requestedNonfocusedWindow, screenWindowID: requestedNonfocusedWindow,
                accessibilityWindowID: 101, framesMatch: false))
        check("requested nonfocused window accepts its exact AX window ID",
              ComputerUseObservationAssociation.matchesRequestedWindow(
                requestedWindowID: requestedNonfocusedWindow, screenWindowID: requestedNonfocusedWindow,
                accessibilityWindowID: requestedNonfocusedWindow, framesMatch: false))
        check("requested window without AX ID requires a unique frame match",
              !ComputerUseObservationAssociation.matchesRequestedWindow(
                requestedWindowID: requestedNonfocusedWindow, screenWindowID: requestedNonfocusedWindow,
                accessibilityWindowID: nil, framesMatch: false)
              && ComputerUseObservationAssociation.matchesRequestedWindow(
                requestedWindowID: requestedNonfocusedWindow, screenWindowID: requestedNonfocusedWindow,
                accessibilityWindowID: nil, framesMatch: true))

        var ambiguousCapture = ToolFailure("The app has multiple eligible windows.", .appAmbiguous)
        ambiguousCapture.details["candidates"] = [["window_id": 101], ["window_id": 202]]
        let details = ComputerUseCaptureRecovery.details(from: ambiguousCapture)
        check("AX-only capture details retain finite candidate window IDs",
              ComputerUseCaptureRecovery.candidateWindowIDs(in: details) == [101, 202])
        check("candidate recovery directs a fresh screenshot with a listed window ID",
              ComputerUseCaptureRecovery.nextStep(imageAvailable: false, details: details)?.contains("capture_details.candidates") == true)
        check("candidate recovery does not replace available pixels",
              ComputerUseCaptureRecovery.nextStep(imageAvailable: true, details: details) == nil)

        let staleCapture = ToolFailure("The screenshot baseline changed during the AX read.", .staleScreenshot)
        let invalidated = ComputerUseObservationSummary.make(
            imageAvailable: true, accessibilityAvailable: true, accessibilityPairedToImage: true,
            accessibilityComplete: true, accessibilityReason: nil, accessibilityMatchReason: nil,
            captureError: staleCapture, screenshotBaselineValid: false)
        let invalidatedEvidence = invalidated["evidence"] as? [String] ?? []
        let invalidatedNextStep = invalidated["next_step"] as? String ?? ""
        check("invalidated baseline keeps physical image availability truthful",
              invalidated["image_available"] as? Bool == true && invalidated["baseline_valid"] as? Bool == false)
        check("invalidated baseline is not paired and has no actionable evidence",
              invalidated["status"] as? String == "invalidated" && invalidated["paired"] as? Bool == false
                && invalidatedEvidence.isEmpty
                && !invalidatedEvidence.contains("validated_window_pixels")
                && !invalidatedEvidence.contains("accessibility_tree"))
        check("invalidated baseline directs callers to discard pixels and AX refs and observe again",
              ["Discard", "pixels", "AX refs", "fresh screenshot", "before any visual or AX action"]
                .allSatisfy(invalidatedNextStep.contains))

        let captureFailure = ComputerUseObservationResponseFailure.resolve(
            eventPosted: false, captureError: staleCapture,
            accessibilityCode: FailureKind.permissionDenied.rawValue,
            accessibilityRetry: FailureKind.permissionDenied.retry)
        check("capture invalidation drives response code and retry",
              captureFailure.code == FailureKind.staleScreenshot.rawValue && captureFailure.retry == "refresh")
        let postedFailure = ComputerUseObservationResponseFailure.resolve(
            eventPosted: true, captureError: staleCapture,
            accessibilityCode: nil, accessibilityRetry: nil)
        check("posted input keeps OUTCOME_UNKNOWN precedence over capture failure",
              postedFailure.code == FailureKind.outcomeUnknown.rawValue && postedFailure.retry == "check")

        let pairedSummary = ComputerUseObservationSummary.make(
            imageAvailable: true, accessibilityAvailable: true, accessibilityPairedToImage: true,
            accessibilityComplete: true)
        check("valid paired observation retains pixel and AX evidence",
              pairedSummary["status"] as? String == "paired"
                && (pairedSummary["evidence"] as? [String] ?? []).contains("validated_window_pixels")
                && (pairedSummary["evidence"] as? [String] ?? []).contains("accessibility_tree")
                && (pairedSummary["next_step"] as? String)?.contains("matched pixels or AX refs") == true)

        let unpairedSummary = ComputerUseObservationSummary.make(
            imageAvailable: true, accessibilityAvailable: true, accessibilityPairedToImage: false,
            accessibilityComplete: true)
        check("valid unpaired observation retains independent-evidence guidance",
              unpairedSummary["status"] as? String == "unpaired"
                && (unpairedSummary["next_step"] as? String)?.contains("independently") == true)

        let imageOnlySummary = ComputerUseObservationSummary.make(
            imageAvailable: true, accessibilityAvailable: false, accessibilityPairedToImage: false,
            accessibilityComplete: nil)
        check("valid image-only observation retains its one-use screenshot guidance",
              imageOnlySummary["status"] as? String == "image_only"
                && (imageOnlySummary["evidence"] as? [String] ?? []) == ["validated_window_pixels"]
                && (imageOnlySummary["next_step"] as? String)?.contains("screenshot_id") == true)

        if failures.isEmpty {
            print("ComputerUseObservationTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func identity(pid: pid_t, start: timeval, windowID: UInt32,
                                 frame: CGRect?) -> ComputerUseObservationIdentity {
        ComputerUseObservationIdentity(pid: pid, processStart: start, windowID: windowID, frame: frame)
    }

    private static func compare(_ first: ComputerUseObservationIdentity,
                                _ second: ComputerUseObservationIdentity) -> ComputerUseObservationAssociation.Result {
        ComputerUseObservationAssociation.compare(first, second)
    }

    private static func readWithMutation(image: ComputerUseObservationIdentity,
                                         changedIdentity: ComputerUseObservationIdentity)
        -> ComputerUseObservationAssociation.ReadResult<String> {
        var currentIdentity = image
        return ComputerUseObservationAssociation.readAndCompare(
            image: image, selected: image,
            read: {
                currentIdentity = changedIdentity
                return "AX tree"
            },
            currentIdentity: { currentIdentity })
    }

    private static func readMatch<Value>(
        _ result: ComputerUseObservationAssociation.ReadResult<Value>)
        -> ComputerUseObservationAssociation.Result? {
        guard case let .success(_, match) = result else { return nil }
        return match
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
