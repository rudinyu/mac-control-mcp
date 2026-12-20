import AppKit
import CoreServices
import Darwin
import Foundation

private enum ClipboardSourceFixtureConfig {
    static let formatKey = "MACCONTROLClipboardFixtureFormat"
    static let receiptKey = "MACCONTROLClipboardFixtureReceiptPath"
    static let stopKey = "MACCONTROLClipboardFixtureStopPath"
    static let bundleIDKey = "MACCONTROLClipboardFixtureBundleID"
    static let runOptInKey = "MACCONTROLClipboardFixtureRunOptIn"
    static let idleAttestedKey = "MACCONTROLClipboardFixtureIdleAttested"
    static let dedicatedAccountAttestedKey = "MACCONTROLClipboardFixtureDedicatedAccountAttested"

    static let pngData = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX3sAAAAASUVORK5CYII="
    )!
    static let rtfData = Data("{\\rtf1\\ansi\\deff0 {\\fonttbl {\\f0 Helvetica;}}\\f0\\fs24 CodexSyntheticClipboardRTF}".utf8)

    static func trueValue(_ key: String) -> Bool {
        Bundle.main.object(forInfoDictionaryKey: key) as? Bool == true
    }

    static func validatedFormat() -> (String, NSPasteboard.PasteboardType, Data)? {
        guard let format = Bundle.main.object(forInfoDictionaryKey: formatKey) as? String else { return nil }
        switch format {
        case "png": return (format, .png, pngData)
        case "rtf": return (format, NSPasteboard.PasteboardType("public.rtf"), rtfData)
        default: return nil
        }
    }
}

@MainActor
private final class ClipboardSourceReceiverTextView: NSTextView {
    var recordPasteEvent: (() -> Void)?

    override func paste(_ sender: Any?) {
        // Intentionally do not call super.paste: the fixture records only receipt of Command-V
        // and never reads clipboard data that may have changed after the synthetic seed.
        recordPasteEvent?()
    }
}

@MainActor
private final class ClipboardSourceFixtureAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let info = Bundle.main.infoDictionary ?? [:]
    private var format = ""
    private var receiptURL: URL?
    private var stopURL: URL?
    private var seedChangeCount: Int?
    private var seedByteCount = 0
    private var pasteEventCount = 0
    private var window: NSWindow?
    private var stopTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ClipboardSourceFixtureConfig.trueValue(ClipboardSourceFixtureConfig.runOptInKey),
              ClipboardSourceFixtureConfig.trueValue(ClipboardSourceFixtureConfig.idleAttestedKey),
              ClipboardSourceFixtureConfig.trueValue(ClipboardSourceFixtureConfig.dedicatedAccountAttestedKey),
              let bundleID = info[ClipboardSourceFixtureConfig.bundleIDKey] as? String,
              Bundle.main.bundleIdentifier == bundleID,
              let receiptPath = info[ClipboardSourceFixtureConfig.receiptKey] as? String,
              let stopPath = info[ClipboardSourceFixtureConfig.stopKey] as? String,
              let seed = ClipboardSourceFixtureConfig.validatedFormat() else {
            NSApp.terminate(nil)
            return
        }
        format = seed.0
        receiptURL = URL(fileURLWithPath: receiptPath)
        stopURL = URL(fileURLWithPath: stopPath)

        // The first general pasteboard access is the explicitly authorized synthetic seed.
        // No source payload is read, exported, or backed up before or after this write.
        let item = NSPasteboardItem()
        item.setData(seed.2, forType: seed.1)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            writeReceipt(seedReady: false, message: "synthetic_seed_write_failed")
            NSApp.terminate(nil)
            return
        }
        seedChangeCount = pasteboard.changeCount
        seedByteCount = seed.2.count

        let contentRect = NSRect(x: 0, y: 0, width: 520, height: 300)
        let receiverWindow = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        receiverWindow.title = "Synthetic Clipboard Receiver"
        receiverWindow.isReleasedWhenClosed = false
        receiverWindow.delegate = self

        let scrollView = NSScrollView(frame: contentRect)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        let receiver = ClipboardSourceReceiverTextView(frame: contentRect)
        receiver.isEditable = true
        receiver.isRichText = true
        receiver.setAccessibilityLabel("Synthetic Clipboard Receiver")
        receiver.setAccessibilityIdentifier("clipboard-source-receiver")
        receiver.recordPasteEvent = { [weak self] in
            guard let self else { return }
            self.pasteEventCount += 1
            self.writeReceipt(seedReady: true, message: "receiver_paste_event")
        }
        scrollView.documentView = receiver
        receiverWindow.contentView = scrollView
        receiverWindow.initialFirstResponder = receiver
        window = receiverWindow
        receiverWindow.orderFrontRegardless()

        writeReceipt(seedReady: true, message: "synthetic_source_seeded")
        stopTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.checkForStopRequest()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    private func checkForStopRequest() {
        guard let stopURL, FileManager.default.fileExists(atPath: stopURL.path) else { return }
        stopTimer?.invalidate()
        stopTimer = nil
        writeReceipt(seedReady: seedChangeCount != nil, message: "fixture_stopped")
        // Deliberately do not clear, restore, or reseed the pasteboard. Any synthetic item or
        // later change is left in the dedicated disposable account for the operator to manage.
        NSApp.terminate(nil)
    }

    private func writeReceipt(seedReady: Bool, message: String) {
        guard let receiptURL else { return }
        var receipt: [String: Any] = [
            "bundle_id": Bundle.main.bundleIdentifier ?? "",
            "pid": ProcessInfo.processInfo.processIdentifier,
            "seed_ready": seedReady,
            "format": format,
            "seed_byte_count": seedByteCount,
            "paste_event_count": pasteEventCount,
            "paste_event_scope": "command_v_receiver_receipt_only",
            "payload_consumed_verified": false,
            "clipboard_cleanup": "not_attempted",
            "synthetic_item_may_remain": true,
            "message": message,
        ]
        if let seedChangeCount { receipt["seed_change_count"] = seedChangeCount }
        guard JSONSerialization.isValidJSONObject(receipt),
              let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) else { return }
        try? data.write(to: receiptURL, options: .atomic)
    }
}

@main
@MainActor
struct ClipboardSourceFixtureMain {
    static func main() {
        if CommandLine.arguments.dropFirst().contains("--register") {
            let result = LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
            exit(result == noErr ? 0 : 1)
        }
        guard ClipboardSourceFixtureConfig.trueValue(ClipboardSourceFixtureConfig.runOptInKey),
              ClipboardSourceFixtureConfig.trueValue(ClipboardSourceFixtureConfig.idleAttestedKey),
              ClipboardSourceFixtureConfig.trueValue(ClipboardSourceFixtureConfig.dedicatedAccountAttestedKey) else {
            exit(78)
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--seed-count-unchanged",
           let expected = Int(CommandLine.arguments[2]) {
            // This read-only metadata check does not request any clipboard representation.
            exit(NSPasteboard.general.changeCount == expected ? 0 : 3)
        }

        guard ClipboardSourceFixtureConfig.validatedFormat() != nil else {
            exit(78)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = ClipboardSourceFixtureAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
