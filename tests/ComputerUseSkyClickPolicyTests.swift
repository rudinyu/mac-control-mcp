import CoreGraphics
import Darwin
import Foundation

@main
struct ComputerUseSkyClickPolicyTests {
    static func main() throws {
        let defaultRoute = try ComputerUseSkyClickPolicy.isRequested(nil, action: "click", background: true)
        let leftClick = try ComputerUseSkyClickPolicy.isRequested("sky_click", action: "click", background: true)
        let doubleClick = try ComputerUseSkyClickPolicy.isRequested("sky_click", action: "double_click", background: true)
        precondition(!defaultRoute,
                     "omitting the explicit method must preserve the existing route")
        precondition(leftClick)
        precondition(doubleClick)

        try rejected { try ComputerUseSkyClickPolicy.isRequested("mouse", action: "click", background: true) }
        try rejected { try ComputerUseSkyClickPolicy.isRequested("sky_click", action: "right_click", background: true) }
        try rejected { try ComputerUseSkyClickPolicy.isRequested("sky_click", action: "middle_click", background: true) }
        try rejected { try ComputerUseSkyClickPolicy.isRequested("sky_click", action: "triple_click", background: true) }
        try rejected { try ComputerUseSkyClickPolicy.isRequested("sky_click", action: "click", background: false) }

        let identity = ComputerUseScreenshotIdentity(
            screenshotID: "one-use-42", pid: 321, processStartSeconds: 1234,
            processStartMicroseconds: 5678, windowID: 876, background: true,
            fullResolution: false
        )
        func matches(screenshotID id: String? = "one-use-42", pid: pid_t = 321,
                     seconds: Int64 = 1234, microseconds: Int64 = 5678,
                     windowID: CGWindowID = 876, background: Bool = true,
                     fullResolution: Bool = false) -> Bool {
            identity.matches(screenshotID: id, pid: pid,
                             processStartSeconds: seconds,
                             processStartMicroseconds: microseconds,
                             windowID: windowID,
                             background: background,
                             fullResolution: fullResolution)
        }

        precondition(matches(), "the exact screenshot and process/window baseline should authorize the route")
        precondition(!matches(screenshotID: nil) && !matches(screenshotID: "reused-or-other-token"),
                     "missing or different one-use screenshot IDs must fail closed")
        precondition(!matches(pid: 322), "a different process must not inherit screenshot authority")
        precondition(!matches(seconds: 1235) && !matches(microseconds: 5679),
                     "a relaunched PID must not inherit screenshot authority")
        precondition(!matches(windowID: 877), "a different window must not inherit screenshot authority")
        precondition(!matches(background: false), "a different input mode must not inherit screenshot authority")
        precondition(!matches(fullResolution: true), "a different coordinate scale must not inherit screenshot authority")

        print("Computer-use SkyLight click policy tests passed")
    }

    private static func rejected(_ body: () throws -> Bool) throws {
        do {
            _ = try body()
            preconditionFailure("invalid SkyLight click policy request was accepted")
        } catch let failure as ToolFailure {
            precondition(failure.kind == .invalidArgs)
        }
    }
}
