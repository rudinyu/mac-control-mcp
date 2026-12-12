import Foundation

@main
struct ComputerUseObservationAcceptanceTests {
    private static var failures: [String] = []

    static func main() {
        axTimeoutKeepsPixelsUsable()
        thumbnailCaptureCanFallBackToAX()

        if failures.isEmpty {
            print("ComputerUseObservationAcceptanceTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func axTimeoutKeepsPixelsUsable() {
        let timeout = ToolFailure("The target app did not answer the AX request before its timeout.", .appUnresponsive)
        let result = ComputerUseObservationSummary.make(
            imageAvailable: true,
            accessibilityAvailable: false,
            accessibilityPairedToImage: false,
            accessibilityComplete: nil,
            accessibilityReason: timeout.localizedDescription)

        check("AX timeout preserves the captured image as image-only evidence",
              result["status"] as? String == "image_only"
                && result["image_available"] as? Bool == true
                && result["accessibility_available"] as? Bool == false
                && result["reason"] as? String == timeout.localizedDescription
                && (result["evidence"] as? [String] ?? []) == ["validated_window_pixels"])
        check("image-only recovery allows one screenshot-bound action and then a fresh observation",
              (result["next_step"] as? String)?.contains("screenshot_id") == true
                && (result["next_step"] as? String)?.contains("at most one visual action") == true
                && (result["next_step"] as? String)?.contains("fresh observation") == true)
    }

    private static func thumbnailCaptureCanFallBackToAX() {
        let thumbnail = ToolFailure(
            "ScreenCaptureKit returned only a Stage Manager thumbnail; full-window coordinates are unavailable.",
            .unsupported)
        let result = ComputerUseObservationSummary.make(
            imageAvailable: false,
            accessibilityAvailable: true,
            accessibilityPairedToImage: false,
            accessibilityComplete: true,
            accessibilityMatchReason: "AX belongs to the requested window; no full-window pixels were captured.",
            captureError: thumbnail)

        let evidence = result["evidence"] as? [String] ?? []
        let nextStep = result["next_step"] as? String ?? ""
        check("thumbnail-only capture retains AX evidence without claiming pixels or a pair",
              result["status"] as? String == "accessibility_only"
                && result["image_available"] as? Bool == false
                && result["accessibility_available"] as? Bool == true
                && result["paired"] as? Bool == false
                && evidence == ["accessibility_tree"]
                && !(evidence.contains("validated_window_pixels")))
        check("AX fallback explains the thumbnail and forbids pixel coordinates or screenshot IDs",
              result["reason"] as? String == thumbnail.localizedDescription
                && nextStep.contains("no screenshot_id")
                && nextStep.contains("do not send pixel coordinates"))
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
