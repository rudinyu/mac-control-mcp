import CoreGraphics
import Darwin

/// The identity bound to a `mac_computer_use` screenshot. SkyLight visual clicks use this tool's
/// token and captured process/window baseline; they do not consult the legacy `mac_mouse` capture.
struct ComputerUseScreenshotIdentity: Equatable {
    let screenshotID: String
    let pid: pid_t
    let processStartSeconds: Int64
    let processStartMicroseconds: Int64
    let windowID: CGWindowID
    let background: Bool
    let fullResolution: Bool

    func matches(screenshotID candidateID: String?, pid candidatePID: pid_t,
                 processStartSeconds candidateStartSeconds: Int64,
                 processStartMicroseconds candidateStartMicroseconds: Int64,
                 windowID candidateWindowID: CGWindowID,
                 background candidateBackground: Bool,
                 fullResolution candidateFullResolution: Bool) -> Bool {
        guard let candidateID else { return false }
        return screenshotID == candidateID
            && pid == candidatePID
            && processStartSeconds == candidateStartSeconds
            && processStartMicroseconds == candidateStartMicroseconds
            && windowID == candidateWindowID
            && background == candidateBackground
            && fullResolution == candidateFullResolution
    }
}

enum ComputerUseSkyClickPolicy {
    /// `method` is an explicit opt-in. Omitting it preserves the existing computer-use event route.
    static func isRequested(_ rawMethod: Any?, action: String, background: Bool) throws -> Bool {
        guard let rawMethod else { return false }
        guard let method = rawMethod as? String, method == "sky_click" else {
            throw ToolFailure("method must be sky_click when supplied to mac_computer_use.")
        }
        guard action == "click" || action == "double_click" else {
            throw ToolFailure("method=sky_click supports only action=click or action=double_click.")
        }
        guard background else {
            throw ToolFailure("method=sky_click requires background:true.")
        }
        return true
    }
}
