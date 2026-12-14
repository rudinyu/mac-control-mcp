import AppKit
import Foundation

/// A UUID-scoped, local-only AX text-selection target for the opt-in acceptance test.
/// The window is shown behind the current desktop windows and is never activated by
/// this process. Its editor is made the window's initial first responder so the test
/// can verify background AX focus without sending mouse or keyboard input.
private enum AXTextSelectionFixtureContent {
    static let value = "前言：重複句😀｜中段——重複句｜結尾🧪"
    static let controlInfoKey = "MACCONTROLAXTextSelectionControlPath"
    static let responseInfoKey = "MACCONTROLAXTextSelectionResponsePath"
}

private final class AXTextSelectionFixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var editor: NSTextView?
    private var controlURL: URL?
    private var responseURL: URL?
    private var lastCommandID: String?
    private var timer: Timer?
    private var initialResponderSetRequestSucceeded = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let controlPath = Bundle.main.object(forInfoDictionaryKey: AXTextSelectionFixtureContent.controlInfoKey) as? String,
              let responsePath = Bundle.main.object(forInfoDictionaryKey: AXTextSelectionFixtureContent.responseInfoKey) as? String else {
            fputs("AX text selection fixture is missing its private control paths.\n", stderr)
            NSApp.terminate(nil)
            return
        }

        controlURL = URL(fileURLWithPath: controlPath)
        responseURL = URL(fileURLWithPath: responsePath)

        let frame = NSRect(x: 0, y: 0, width: 680, height: 218)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered,
                              defer: false)
        window.title = "MacControl AX Text Selection Fixture"
        window.isReleasedWhenClosed = false
        window.center()

        let label = NSTextField(labelWithString: "Background AX fixture — no typing is required")
        label.frame = NSRect(x: 18, y: 176, width: 640, height: 20)
        label.font = .systemFont(ofSize: 13, weight: .medium)

        let scrollView = NSScrollView(frame: NSRect(x: 16, y: 18, width: 648, height: 148))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.autoresizingMask = [.width, .height]

        let editor = NSTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        editor.string = AXTextSelectionFixtureContent.value
        editor.isEditable = true
        editor.isSelectable = true
        editor.isRichText = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.font = .systemFont(ofSize: 17)
        editor.setAccessibilityIdentifier("mac-control-ax-text-selection-fixture-editor")
        scrollView.documentView = editor

        if let contentView = window.contentView {
            contentView.addSubview(label)
            contentView.addSubview(scrollView)
        }
        window.initialFirstResponder = editor
        self.window = window
        self.editor = editor
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        initialResponderSetRequestSucceeded = window.makeFirstResponder(editor)

        // orderBack makes the fixture visible without covering the user's current
        // foreground window. It does not activate the app or send input.
        window.orderBack(nil)

        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.readControlRequest()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func readControlRequest() {
        guard let controlURL,
              let data = try? Data(contentsOf: controlURL),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let requestID = request["id"] as? String,
              !requestID.isEmpty,
              requestID != lastCommandID,
              let command = request["command"] as? String else { return }

        lastCommandID = requestID
        switch command {
        case "snapshot":
            publishSnapshot(id: requestID)
        case "stop":
            publish(["id": requestID, "stopped": true], to: responseURL)
            timer?.invalidate()
            timer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NSApp.terminate(nil)
            }
        default:
            publish(["id": requestID, "error": "unsupported_command"], to: responseURL)
        }
    }

    private func publishSnapshot(id: String) {
        guard let editor, let window else {
            publish(["id": id, "error": "fixture_not_ready"], to: responseURL)
            return
        }
        let selected = editor.selectedRange()
        let payload: [String: Any] = [
            "id": id,
            "bundle_id": Bundle.main.bundleIdentifier ?? "",
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "value": editor.string,
            "selected_range": ["location": selected.location, "length": selected.length],
            "first_responder": window.firstResponder === editor,
            "window_is_key": window.isKeyWindow,
            "window_is_visible": window.isVisible,
            "initial_responder_set_request_succeeded": initialResponderSetRequestSucceeded
        ]
        publish(payload, to: responseURL)
    }

    private func publish(_ payload: [String: Any], to url: URL?) {
        guard let url,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

@main
private struct AXTextSelectionFixtureApp {
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let delegate = AXTextSelectionFixtureDelegate()
        application.delegate = delegate
        application.run()
    }
}
