import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

private enum ScreenshotEditorError: LocalizedError, Equatable {
    case screenLocked
    case curtainActive
    case screenRecordingPermission
    case noDisplay
    case captureFailed(String)
    case noScreenshot

    var errorDescription: String? {
        switch self {
        case .screenLocked:
            return String(localized: "Unlock the Mac before capturing a screenshot.")
        case .curtainActive:
            return String(localized: "The Screen Curtain is on or changing. Restore the displays before capturing a screenshot.")
        case .screenRecordingPermission:
            return String(localized: "Allow MacControl to record the screen in System Settings, then try again.")
        case .noDisplay:
            return String(localized: "No display is available to capture.")
        case .captureFailed(let reason):
            return String(localized: "Screen capture failed: \(reason)")
        case .noScreenshot:
            return String(localized: "Capture a screenshot before using this control.")
        }
    }
}

enum ScreenshotEditorTool: String, CaseIterable, Identifiable {
    case arrow
    case rectangle
    case redact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .arrow: return String(localized: "Arrow")
        case .rectangle: return String(localized: "Rectangle")
        case .redact: return String(localized: "Redact")
        }
    }

    var symbol: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle.dashed"
        case .redact: return "rectangle.black.and.white"
        }
    }
}

enum ScreenshotStrokeChoice: String, CaseIterable, Identifiable {
    case red
    case orange
    case yellow
    case green
    case blue
    case white

    var id: String { rawValue }

    var title: String {
        switch self {
        case .red: return String(localized: "Red")
        case .orange: return String(localized: "Orange")
        case .yellow: return String(localized: "Yellow")
        case .green: return String(localized: "Green")
        case .blue: return String(localized: "Blue")
        case .white: return String(localized: "White")
        }
    }

    var color: Color {
        switch self {
        case .red: return Color(red: 0.95, green: 0.12, blue: 0.10)
        case .orange: return Color(red: 1.00, green: 0.43, blue: 0.05)
        case .yellow: return Color(red: 1.00, green: 0.83, blue: 0.00)
        case .green: return Color(red: 0.10, green: 0.70, blue: 0.25)
        case .blue: return Color(red: 0.08, green: 0.38, blue: 0.95)
        case .white: return .white
        }
    }

    var markupColor: ScreenshotMarkup.StrokeColor {
        switch self {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .white: return .white
        }
    }
}

struct ScreenshotDraft: Equatable {
    let tool: ScreenshotEditorTool
    let color: ScreenshotStrokeChoice
    let start: CGPoint
    var end: CGPoint
}

@MainActor
final class ScreenshotEditorModel: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ScreenshotEditorModel()
    static let shortcutLabel = "Control-Option-Command-5"

    @Published private(set) var image: CGImage?
    @Published private(set) var annotations: [ScreenshotMarkup.Annotation] = []
    @Published private(set) var redactions: [ScreenshotMarkup.UnitRect] = []
    @Published private(set) var draft: ScreenshotDraft?
    @Published private(set) var isCapturing = false
    @Published private(set) var isProcessing = false
    @Published private(set) var shortcutRegistered = false
    var canUndo: Bool { !undoStack.isEmpty }
    @Published private(set) var status = String(localized: "Ready to capture.")
    @Published private(set) var recognizedText: String?
    @Published var selectedTool: ScreenshotEditorTool = .arrow
    @Published var selectedColor: ScreenshotStrokeChoice = .red

    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var editorWindow: NSWindow?
    private var undoStack: [Bool] = [] // true removes a redaction; false removes an annotation.
    private var exportGeneration = 0

    private override init() { super.init() }

    func installGlobalShortcut() {
        guard eventHandler == nil, hotKey == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), screenshotHotKeyHandler, 1, &eventType,
                                            nil, &eventHandler)
        guard installed == noErr else {
            shortcutRegistered = false
            return
        }
        let identifier = EventHotKeyID(signature: OSType(0x4D435343), id: 1)
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_5), modifiers, identifier,
                                             GetApplicationEventTarget(), 0, &hotKey)
        shortcutRegistered = registered == noErr
        if !shortcutRegistered { hotKey = nil }
    }

    func capture() {
        guard !isCapturing else { return }
        guard !isProcessing else {
            status = String(localized: "Wait for the current export to finish before capturing again.")
            return
        }
        guard draft == nil else {
            status = String(localized: "Finish the current mark before capturing again.")
            return
        }
        guard CurtainCoordinator.shared.phase == .off else {
            showCaptureError(ScreenshotEditorError.curtainActive)
            return
        }
        guard !sessionIsLocked else {
            showCaptureError(ScreenshotEditorError.screenLocked)
            return
        }

        isCapturing = true
        status = String(localized: "Capturing the main display…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if !CGPreflightScreenCaptureAccess() {
                    _ = CGRequestScreenCaptureAccess()
                    guard CGPreflightScreenCaptureAccess() else {
                        throw ScreenshotEditorError.screenRecordingPermission
                    }
                }

                // A menu item starts this task just before its menu closes. Let it disappear before reading the
                // display; the ScreenCaptureKit filter below also excludes every visible MacControl window.
                try await Task.sleep(nanoseconds: 180_000_000)
                let captured = try await Self.captureMainDisplay()
                guard CurtainCoordinator.shared.phase == .off else { throw ScreenshotEditorError.curtainActive }
                guard !self.sessionIsLocked else { throw ScreenshotEditorError.screenLocked }
                self.load(captured)
                self.showEditor()
            } catch {
                self.showCaptureError(error)
            }
            self.isCapturing = false
        }
    }

    func beginDraft(tool: ScreenshotEditorTool, color: ScreenshotStrokeChoice, at point: CGPoint) {
        guard !isProcessing else { return }
        draft = ScreenshotDraft(tool: tool, color: color, start: point, end: point)
        recognizedText = nil
    }

    func updateDraft(to point: CGPoint) {
        guard !isProcessing else { return }
        guard var draft else { return }
        draft.end = point
        self.draft = draft
    }

    func finishDraft(at point: CGPoint, imageWidth: Int, imageHeight: Int) {
        guard !isProcessing else { draft = nil; return }
        guard var draft else { return }
        draft.end = point
        self.draft = nil
        let dx = abs(draft.end.x - draft.start.x)
        let dy = abs(draft.end.y - draft.start.y)
        let minimumWidth = 3.0 / CGFloat(max(1, imageWidth))
        let minimumHeight = 3.0 / CGFloat(max(1, imageHeight))

        switch draft.tool {
        case .arrow:
            let distance = hypot(dx * CGFloat(imageWidth), dy * CGFloat(imageHeight))
            guard distance >= 5 else { status = String(localized: "Drag farther to add an arrow."); return }
            guard annotations.count < ScreenshotMarkup.maximumShapes else {
                status = String(localized: "You can add up to 50 annotations.")
                return
            }
            annotations.append(ScreenshotMarkup.Annotation(kind: .arrow,
                                                            start: markupPoint(draft.start), end: markupPoint(draft.end),
                                                            color: draft.color.markupColor, lineWidth: 4))
            undoStack.append(false)
        case .rectangle:
            guard dx >= minimumWidth, dy >= minimumHeight else {
                status = String(localized: "Drag out a larger rectangle to add a mark.")
                return
            }
            guard annotations.count < ScreenshotMarkup.maximumShapes else {
                status = String(localized: "You can add up to 50 annotations.")
                return
            }
            annotations.append(ScreenshotMarkup.Annotation(kind: .rectangle,
                                                            start: markupPoint(draft.start), end: markupPoint(draft.end),
                                                            color: draft.color.markupColor, lineWidth: 4))
            undoStack.append(false)
        case .redact:
            guard dx >= minimumWidth, dy >= minimumHeight else {
                status = String(localized: "Drag out a larger area to redact.")
                return
            }
            guard redactions.count < ScreenshotMarkup.maximumShapes else {
                status = String(localized: "You can add up to 50 redactions.")
                return
            }
            let x = min(draft.start.x, draft.end.x)
            let y = min(draft.start.y, draft.end.y)
            redactions.append(ScreenshotMarkup.UnitRect(x: Double(x), y: Double(y),
                                                         width: Double(dx), height: Double(dy)))
            undoStack.append(true)
        }
        recognizedText = nil
        status = String(localized: "Markup added. Redactions are solid black in exported images.")
    }

    func cancelDraft() { draft = nil }

    func undo() {
        guard !isProcessing, draft == nil else { return }
        guard let wasRedaction = undoStack.popLast() else { return }
        if wasRedaction { redactions.removeLast() } else { annotations.removeLast() }
        recognizedText = nil
        status = String(localized: "Last mark removed.")
    }

    func clearMarks() {
        guard !isProcessing, draft == nil, !undoStack.isEmpty else { return }
        annotations.removeAll()
        redactions.removeAll()
        undoStack.removeAll()
        recognizedText = nil
        status = String(localized: "All marks cleared.")
    }

    func copyImage() { processCurrent(recognizeText: false, action: .copyImage) }
    func savePNG() { processCurrent(recognizeText: false, action: .savePNG) }
    func copyText() { processCurrent(recognizeText: true, action: .copyText) }

    private enum ExportAction: Equatable { case copyImage, savePNG, copyText }

    private func processCurrent(recognizeText: Bool, action: ExportAction) {
        guard !isCapturing else {
            status = String(localized: "Wait for the new capture to finish before exporting.")
            return
        }
        guard !isProcessing else { return }
        guard draft == nil else {
            status = String(localized: "Finish or cancel the current mark before exporting.")
            return
        }
        guard let source = image else {
            showCaptureError(ScreenshotEditorError.noScreenshot)
            return
        }
        let annotations = self.annotations
        let redactions = self.redactions
        exportGeneration += 1
        let generation = exportGeneration
        isProcessing = true
        status = action == .copyText
            ? String(localized: "Reading text from the marked image…")
            : String(localized: "Preparing the marked PNG…")

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let rendered = try await Task.detached(priority: .userInitiated) {
                    try ScreenshotMarkup.process(source: source, annotations: annotations,
                                                 redactions: redactions, recognizeText: recognizeText)
                }.value
                guard self.exportGeneration == generation else { return }
                switch action {
                case .copyImage:
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    guard pasteboard.setData(rendered.png, forType: .png) else {
                        throw NSError(domain: "ScreenshotEditor", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: String(localized: "Could not copy the PNG to the clipboard.")])
                    }
                    self.status = String(localized: "Marked screenshot copied as PNG.")
                case .savePNG:
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.png]
                    panel.nameFieldStringValue = "MacControl Screenshot.png"
                    panel.canCreateDirectories = true
                    let response = panel.runModal()
                    guard self.exportGeneration == generation else { return }
                    guard response == .OK, let url = panel.url else {
                        self.status = String(localized: "Save canceled.")
                        self.isProcessing = false
                        return
                    }
                    try rendered.png.write(to: url, options: .atomic)
                    self.status = String(localized: "Marked PNG saved.")
                case .copyText:
                    let text = rendered.recognizedText.joined(separator: "\n")
                    self.recognizedText = text
                    guard !text.isEmpty else {
                        self.status = String(localized: "No text was found in the marked image.")
                        break
                    }
                    NSPasteboard.general.clearContents()
                    guard NSPasteboard.general.setString(text, forType: .string) else {
                        throw NSError(domain: "ScreenshotEditor", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: String(localized: "Could not copy the recognized text.")])
                    }
                    self.status = String(localized: "Recognized text copied. Redacted areas were excluded.")
                }
            } catch {
                guard self.exportGeneration == generation else { return }
                self.status = String(localized: "Error: \(error.localizedDescription)")
            }
            self.isProcessing = false
        }
    }

    private func load(_ captured: CGImage) {
        image = captured
        annotations.removeAll()
        redactions.removeAll()
        undoStack.removeAll()
        draft = nil
        recognizedText = nil
        selectedTool = .arrow
        selectedColor = .red
        status = String(localized: "Drag on the image to add an arrow, rectangle, or redaction.")
    }

    private func showEditor() {
        NSApp.setActivationPolicy(.regular)
        let window: NSWindow
        if let editorWindow {
            window = editorWindow
        } else {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
            created.identifier = NSUserInterfaceItemIdentifier("screenshot-editor")
            created.title = String(localized: "Screenshot Markup")
            created.minSize = NSSize(width: 820, height: 580)
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: ScreenshotEditorView(model: self))
            created.delegate = self
            editorWindow = created
            window = created
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === editorWindow else { return }
        // A detached render may finish after the editor closes. Invalidate its result so it cannot write an old
        // screenshot to the clipboard or a file after the user has dismissed the editor.
        exportGeneration += 1
        isProcessing = false
        editorWindow = nil
        image = nil
        annotations.removeAll()
        redactions.removeAll()
        undoStack.removeAll()
        draft = nil
        recognizedText = nil
        status = String(localized: "Screenshot cleared from memory.")
        let setupIsVisible = NSApp.windows.contains {
            $0.identifier?.rawValue.contains("setup") == true && $0.isVisible
        }
        if !setupIsVisible { (NSApp.delegate as? AppDelegate)?.leaveDock() }
    }

    private func showCaptureError(_ error: Error) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Screenshot was not captured")
        alert.informativeText = error.localizedDescription
        if error as? ScreenshotEditorError == .screenRecordingPermission {
            alert.addButton(withTitle: String(localized: "Open Screen Recording Settings…"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn,
               let url = PrivacyPane.settingsURL(for: .screenRecording,
                                                macOSVersion: ProcessInfo.processInfo.operatingSystemVersion) {
                NSWorkspace.shared.open(url)
            }
        } else {
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
        }
        let setupIsVisible = NSApp.windows.contains {
            $0.identifier?.rawValue.contains("setup") == true && $0.isVisible
        }
        if !setupIsVisible { (NSApp.delegate as? AppDelegate)?.leaveDock() }
    }

    private var sessionIsLocked: Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }

    private func markupPoint(_ point: CGPoint) -> ScreenshotMarkup.Point {
        ScreenshotMarkup.Point(x: Double(point.x), y: Double(point.y))
    }

    private static func captureMainDisplay() async throws -> CGImage {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                throw ScreenshotEditorError.noDisplay
            }
            let ownWindows = content.windows.filter {
                $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
                    || OperationPromptWindowPolicy.excludesCaptureWindow(
                        bundleIdentifier: $0.owningApplication?.bundleIdentifier)
            }
            let configuration = SCStreamConfiguration()
            let mode = CGDisplayCopyDisplayMode(display.displayID)
            configuration.width = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(display.displayID))
            configuration.height = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(display.displayID))
            guard configuration.width > 0, configuration.height > 0 else { throw ScreenshotEditorError.noDisplay }
            configuration.showsCursor = false
            return try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: ownWindows),
                configuration: configuration)
        } catch let error as ScreenshotEditorError {
            throw error
        } catch {
            throw ScreenshotEditorError.captureFailed(error.localizedDescription)
        }
    }
}

private let screenshotHotKeyHandler: EventHandlerUPP = { _, event, _ in
    guard let event else { return OSStatus(eventNotHandledErr) }
    var pressed = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
    guard status == noErr, pressed.signature == OSType(0x4D435343), pressed.id == 1 else {
        return OSStatus(eventNotHandledErr)
    }
    Task { @MainActor in ScreenshotEditorModel.shared.capture() }
    return noErr
}

private struct ScreenshotEditorView: View {
    @ObservedObject var model: ScreenshotEditorModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                controls
                    .frame(width: 218)
                    .padding(18)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(nsColor: .controlBackgroundColor))
                Divider()
                VStack(spacing: 0) {
                    ScreenshotCanvas(model: model)
                        .padding(18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if let text = model.recognizedText {
                        recognizedTextPanel(text)
                    }
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                        if let image = model.image {
                            Text("\(image.width) × \(image.height) px")
                                .font(.caption.monospacedDigit())
                        } else {
                            Text("No screenshot")
                                .font(.caption)
                        }
                        Spacer()
                        Text(model.status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }
        }
        .frame(minWidth: 820, minHeight: 580)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "viewfinder")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text("Screenshot Markup").font(.headline)
                Text("Capture, mark up, and share from this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.capture()
            } label: {
                Label("New Capture", systemImage: "camera")
            }
            .disabled(model.isCapturing || model.isProcessing || model.draft != nil)
            .help("Capture the main display. MacControl's own windows are left out.")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Mark Up").font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 7) {
                ForEach(ScreenshotEditorTool.allCases) { tool in toolButton(tool) }
            }
            .disabled(model.isProcessing || model.draft != nil)

            if model.selectedTool != .redact {
                Picker("Stroke Color", selection: $model.selectedColor) {
                    ForEach(ScreenshotStrokeChoice.allCases) { color in
                        HStack {
                            Circle().fill(color.color).frame(width: 10, height: 10)
                            Text(color.title)
                        }
                        .tag(color)
                    }
                }
                .pickerStyle(.menu)
                .disabled(model.isProcessing || model.draft != nil)
            } else {
                Label("Solid black cover", systemImage: "eye.slash.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Button("Undo") { model.undo() }
                    .disabled(!model.canUndo || model.isProcessing || model.draft != nil)
                Button("Clear Marks") { model.clearMarks() }
                    .disabled(!model.canUndo || model.isProcessing || model.draft != nil)
            }
            .controlSize(.small)

            Spacer(minLength: 14)

            Button {
                model.copyImage()
            } label: {
                Label("Copy Image", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.image == nil || model.isCapturing || model.isProcessing || model.draft != nil)

            Button {
                model.savePNG()
            } label: {
                Label("Save PNG…", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.image == nil || model.isCapturing || model.isProcessing || model.draft != nil)

            Button {
                model.copyText()
            } label: {
                Label("Copy Text", systemImage: "text.viewfinder")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.image == nil || model.isCapturing || model.isProcessing || model.draft != nil)
            Text("On-device OCR reads the final image after redactions.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func toolButton(_ tool: ScreenshotEditorTool) -> some View {
        if model.selectedTool == tool {
            Button {
                model.selectedTool = tool
            } label: {
                Label(tool.title, systemImage: tool.symbol)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        } else {
            Button {
                model.selectedTool = tool
            } label: {
                Label(tool.title, systemImage: tool.symbol)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
    }

    private func recognizedTextPanel(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Recognized Text", systemImage: "text.viewfinder")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Copy Text") { model.copyText() }
                    .controlSize(.small)
                    .disabled(model.isCapturing || model.isProcessing || model.draft != nil)
            }
            ScrollView {
                Text(text.isEmpty ? String(localized: "No text was found in the marked image.") : text)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .frame(height: 150)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45))
    }
}

private struct ScreenshotCanvas: View {
    @ObservedObject var model: ScreenshotEditorModel

    var body: some View {
        GeometryReader { geometry in
            let canvasSize = geometry.size
            let imageRect = fittedImageRect(canvasSize, image: model.image)
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(nsColor: .underPageBackgroundColor))
                if let cgImage = model.image, imageRect.width > 0, imageRect.height > 0 {
                    Image(nsImage: NSImage(cgImage: cgImage,
                                           size: NSSize(width: cgImage.width, height: cgImage.height)))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: imageRect.width, height: imageRect.height)
                        .position(x: imageRect.midX, y: imageRect.midY)
                    Canvas { context, size in
                        var drawing = context
                        drawMarkup(in: &drawing, size: size, imageRect: imageRect, image: cgImage)
                    }
                } else {
                    ContentUnavailableView("No Screenshot", systemImage: "viewfinder",
                                           description: Text("Press Control-Option-Command-5 or choose New Capture."))
                }
            }
            .allowsHitTesting(!model.isProcessing)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary, lineWidth: 1))
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { value in
                    guard let cgImage = model.image,
                          let start = normalized(value.startLocation, imageRect: imageRect, clamp: false),
                          let end = normalized(value.location, imageRect: imageRect, clamp: true) else { return }
                    if model.draft == nil {
                        model.beginDraft(tool: model.selectedTool, color: model.selectedColor, at: start)
                    }
                    model.updateDraft(to: end)
                    _ = cgImage
                }
                .onEnded { value in
                    guard let cgImage = model.image,
                          let start = normalized(value.startLocation, imageRect: imageRect, clamp: false),
                          let end = normalized(value.location, imageRect: imageRect, clamp: true) else {
                        model.cancelDraft()
                        return
                    }
                    if model.draft == nil {
                        model.beginDraft(tool: model.selectedTool, color: model.selectedColor, at: start)
                    }
                    model.finishDraft(at: end, imageWidth: cgImage.width, imageHeight: cgImage.height)
                })
                .accessibilityLabel("Screenshot canvas")
        }
    }

    private func fittedImageRect(_ size: CGSize, image: CGImage?) -> CGRect {
        guard let image, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }

    private func normalized(_ point: CGPoint, imageRect: CGRect, clamp: Bool) -> CGPoint? {
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }
        guard clamp || imageRect.contains(point) else { return nil }
        let x = min(max(point.x, imageRect.minX), imageRect.maxX)
        let y = min(max(point.y, imageRect.minY), imageRect.maxY)
        return CGPoint(x: (x - imageRect.minX) / imageRect.width,
                       y: (y - imageRect.minY) / imageRect.height)
    }

    private func drawMarkup(in context: inout GraphicsContext, size: CGSize, imageRect: CGRect, image: CGImage) {
        let scale = imageRect.width / CGFloat(image.width)
        let lineWidth = max(1, CGFloat(4) * scale)
        for annotation in model.annotations {
            let start = canvasPoint(annotation.start, imageRect: imageRect)
            let end = canvasPoint(annotation.end, imageRect: imageRect)
            let color = color(for: annotation.color)
            if annotation.kind == .rectangle {
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(start.x - end.x), height: abs(start.y - end.y))
                context.stroke(Path(rect), with: .color(color), lineWidth: lineWidth)
            } else {
                context.stroke(arrowPath(from: start, to: end, lineWidth: lineWidth, imageScale: scale),
                               with: .color(color), lineWidth: lineWidth)
            }
        }
        if let draft = model.draft, draft.tool != .redact {
            let start = canvasPoint(draft.start, imageRect: imageRect)
            let end = canvasPoint(draft.end, imageRect: imageRect)
            if draft.tool == .rectangle {
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(start.x - end.x), height: abs(start.y - end.y))
                context.stroke(Path(rect), with: .color(draft.color.color), lineWidth: lineWidth)
            } else {
                context.stroke(arrowPath(from: start, to: end, lineWidth: lineWidth, imageScale: scale),
                               with: .color(draft.color.color), lineWidth: lineWidth)
            }
        }
        // Opaque redactions are drawn last so the preview matches the exported pixels.
        for redaction in model.redactions {
            let rect = CGRect(x: imageRect.minX + CGFloat(redaction.x) * imageRect.width,
                              y: imageRect.minY + CGFloat(redaction.y) * imageRect.height,
                              width: CGFloat(redaction.width) * imageRect.width,
                              height: CGFloat(redaction.height) * imageRect.height)
            context.fill(Path(rect), with: .color(.black))
        }
        if let draft = model.draft, draft.tool == .redact {
            let start = canvasPoint(draft.start, imageRect: imageRect)
            let end = canvasPoint(draft.end, imageRect: imageRect)
            let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                              width: abs(start.x - end.x), height: abs(start.y - end.y))
            context.fill(Path(rect), with: .color(.black))
        }
        _ = size
    }

    private func canvasPoint(_ point: ScreenshotMarkup.Point, imageRect: CGRect) -> CGPoint {
        CGPoint(x: imageRect.minX + CGFloat(point.x) * imageRect.width,
                y: imageRect.minY + CGFloat(point.y) * imageRect.height)
    }

    private func canvasPoint(_ point: CGPoint, imageRect: CGRect) -> CGPoint {
        CGPoint(x: imageRect.minX + point.x * imageRect.width,
                y: imageRect.minY + point.y * imageRect.height)
    }

    private func arrowPath(from start: CGPoint, to end: CGPoint, lineWidth: CGFloat, imageScale: CGFloat) -> Path {
        var path = Path()
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return path }
        let ux = dx / length
        let uy = dy / length
        let head = min(length * 0.35, max(8 * imageScale, lineWidth * 3))
        let wing = head * 0.62
        let base = CGPoint(x: end.x - ux * head, y: end.y - uy * head)
        let perpendicular = CGPoint(x: -uy * wing, y: ux * wing)
        path.move(to: start)
        path.addLine(to: end)
        path.move(to: end)
        path.addLine(to: CGPoint(x: base.x + perpendicular.x, y: base.y + perpendicular.y))
        path.move(to: end)
        path.addLine(to: CGPoint(x: base.x - perpendicular.x, y: base.y - perpendicular.y))
        return path
    }

    private func color(for color: ScreenshotMarkup.StrokeColor) -> Color {
        switch color {
        case .red: return ScreenshotStrokeChoice.red.color
        case .orange: return ScreenshotStrokeChoice.orange.color
        case .yellow: return ScreenshotStrokeChoice.yellow.color
        case .green: return ScreenshotStrokeChoice.green.color
        case .blue: return ScreenshotStrokeChoice.blue.color
        case .white: return ScreenshotStrokeChoice.white.color
        }
    }
}
