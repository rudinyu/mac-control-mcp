import AppKit
import Foundation

/// Ordinary .regular AppKit windows used only by the explicitly opted-in OBS-01 runner.
/// This fixture accepts no keyboard or mouse input and writes control/receipt data only
/// beneath the private directory supplied by its parent runner.
@main
struct ComputerUseObservationFixture {
    static func main() {
        guard ProcessInfo.processInfo.environment["MACCONTROL_RUN_OBSERVATION_GUI"] == "1",
              ProcessInfo.processInfo.environment["MACCONTROL_OBSERVATION_USER_IDLE"] == "1",
              let root = argument(after: "--fixture-root"),
              let token = argument(after: "--fixture-root-token"),
              token.count == 32,
              validatePrivateRoot(root, token: token) else {
            print("SAFE_SKIP: fixture_guard")
            exit(78)
        }
        FixtureApplication(root: URL(fileURLWithPath: root, isDirectory: true)).run()
    }

    private static func argument(after name: String) -> String? {
        guard let index = CommandLine.arguments.firstIndex(of: name),
              index + 1 < CommandLine.arguments.count else { return nil }
        return CommandLine.arguments[index + 1]
    }

    private static func validatePrivateRoot(_ path: String, token: String) -> Bool {
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath()
        guard root.path == resolvedRoot.path,
              root.lastPathComponent.hasPrefix("computer-use-observation-"),
              let rootAttributes = try? FileManager.default.attributesOfItem(atPath: root.path),
              rootAttributes[.type] as? FileAttributeType == .typeDirectory else { return false }
        let marker = root.appendingPathComponent(".obs01-private-root")
        guard let markerAttributes = try? FileManager.default.attributesOfItem(atPath: marker.path),
              markerAttributes[.type] as? FileAttributeType == .typeRegular,
              let markerValue = try? String(contentsOf: marker, encoding: .utf8) else { return false }
        return markerValue == token
    }
}

private final class FixtureApplication {
    private let root: URL
    private var windows: [NSWindow] = []
    private var lastCommandID: String?
    private var controlTimer: Timer?

    init(root: URL) { self.root = root }

    func run() {
        let app = NSApplication.shared
        guard app.setActivationPolicy(.regular) else {
            print("SAFE_SKIP: regular_app_activation_policy_unavailable")
            exit(78)
        }
        guard createWindows() else {
            print("SAFE_SKIP: two_windows_do_not_fit_visible_frame")
            exit(78)
        }
        writeReadyReceipt()
        controlTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            self?.pollControlFile()
        }
        app.run()
    }

    private func createWindows() -> Bool {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return false }
        let visibleFrame = screen.visibleFrame
        let gap: CGFloat = 24
        let width = min(500, (visibleFrame.width - 3 * gap) / 2)
        let height = min(300, visibleFrame.height - 2 * gap)
        guard width >= 260, height >= 180 else { return false }

        for index in 0..<2 {
            let originX = visibleFrame.minX + gap + CGFloat(index) * (width + gap)
            let frame = CGRect(x: originX, y: visibleFrame.minY + gap,
                               width: width, height: height)
            guard visibleFrame.contains(frame) else { return false }
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: frame.size),
                                  styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Synthetic Observation Window \(index + 1)"
            window.backgroundColor = index == 0 ? .windowBackgroundColor : .controlBackgroundColor
            window.setFrame(frame, display: false)
            guard visibleFrame.contains(window.frame) else { return false }

            let label = NSTextField(labelWithString: "Synthetic read-only observation fixture")
            let contentHeight = window.contentView?.bounds.height ?? height - 30
            label.frame = CGRect(x: 24, y: contentHeight - 52,
                                 width: max(40, width - 48), height: 28)
            label.setAccessibilityLabel("Synthetic observation marker")
            window.contentView?.addSubview(label)
            window.orderFrontRegardless()
            windows.append(window)
        }
        return windows.count == 2 && windows.allSatisfy { visibleFrame.contains($0.frame) }
    }

    private func writeReadyReceipt() {
        let records: [[String: Any]] = windows.enumerated().map { index, window in
            ["index": index,
             "window_number": window.windowNumber,
             "frame": frameRecord(window.frame)]
        }
        writeJSON(["pid": ProcessInfo.processInfo.processIdentifier,
                   "bundle_id": Bundle.main.bundleIdentifier ?? NSNull(),
                   "windows": records], to: root.appendingPathComponent("ready.json"))
    }

    private func pollControlFile() {
        let url = root.appendingPathComponent("control.json")
        guard let data = try? Data(contentsOf: url),
              let command = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let commandID = command["command_id"] as? String,
              commandID != lastCommandID else { return }
        lastCommandID = commandID

        guard command["command"] as? String == "move_window",
              let index = command["index"] as? Int, windows.indices.contains(index),
              let dx = command["dx"] as? Double, dx.isFinite, abs(dx) <= 80,
              let dy = command["dy"] as? Double, dy.isFinite, abs(dy) <= 80 else {
            writeJSON(["command_id": commandID, "accepted": false],
                      to: root.appendingPathComponent("ack.json"))
            return
        }

        let window = windows[index]
        window.setFrameOrigin(NSPoint(x: window.frame.origin.x + dx,
                                      y: window.frame.origin.y + dy))
        writeJSON(["command_id": commandID, "accepted": true,
                   "frame": frameRecord(window.frame)],
                  to: root.appendingPathComponent("ack.json"))
    }

    private func frameRecord(_ frame: CGRect) -> [String: Double] {
        ["x": frame.origin.x, "y": frame.origin.y,
         "width": frame.width, "height": frame.height]
    }

    private func writeJSON(_ object: [String: Any], to url: URL) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
