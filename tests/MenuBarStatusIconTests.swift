import AppKit
import SwiftUI

// Checks the icon as macOS puts it in the menu bar button, where a dot overlaid in SwiftUI was dropped.
private final class Activity: ObservableObject {
    static let shared = Activity()
    @Published var isActive = false
}

private struct IconLabel: View {
    @ObservedObject var activity = Activity.shared
    var body: some View {
        if activity.isActive, let icon = MenuBarStatusIcon.active(systemImage: "cursorarrow.rays") {
            Image(nsImage: icon)
        } else {
            Image(systemName: "cursorarrow.rays")
        }
    }
}

private struct Pixels { var orange = 0, light = 0, dark = 0 }

@MainActor private func pixels(of image: NSImage, appearance name: NSAppearance.Name) -> Pixels {
    let width = Int(image.size.width) * 2, height = Int(image.size.height) * 2
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = image.size
    NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
    }
    var result = Pixels()
    for x in 0..<width {
        for y in 0..<height {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.4 else { continue }
            if color.redComponent > 0.8, color.blueComponent < 0.45 { result.orange += 1 }
            else if color.redComponent > 0.7 { result.light += 1 }
            else if color.redComponent < 0.3 { result.dark += 1 }
        }
    }
    return result
}

@MainActor private func menuBarImage() -> NSImage? {
    func button(in view: NSView) -> NSButton? {
        if let found = view as? NSButton { return found }
        for child in view.subviews { if let found = button(in: child) { return found } }
        return nil
    }
    return NSApp.windows.lazy.compactMap { $0.contentView.flatMap(button) }.first?.image
}

private final class TestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            for name in ["cursorarrow.rays", "exclamationmark.triangle"] {
                let icon = MenuBarStatusIcon.active(systemImage: name)!
                precondition(!icon.isTemplate, "a template would lose the orange dot")
                let onDark = pixels(of: icon, appearance: .darkAqua), onLight = pixels(of: icon, appearance: .aqua)
                precondition(onDark.orange > 50 && onLight.orange > 50, "the dot must be drawn")
                precondition(onDark.light > 30 && onDark.dark == 0, "the icon must stay readable on a dark menu bar")
                precondition(onLight.dark > 30 && onLight.light == 0, "the icon must stay readable on a light menu bar")
            }
            precondition(MenuBarStatusIcon.active(systemImage: "no.such.symbol") == nil)

            // A session without a menu bar, such as a command sandbox, has no button to check.
            try? await Task.sleep(for: .milliseconds(700))
            guard let idle = menuBarImage() else { print("menu bar icon tests passed (no menu bar button)"); exit(0) }
            precondition(idle.isTemplate, "the idle icon stays a plain template")
            Activity.shared.isActive = true
            try? await Task.sleep(for: .milliseconds(500))
            let active = menuBarImage()!
            precondition(!active.isTemplate && pixels(of: active, appearance: .darkAqua).orange > 50,
                         "the dot must reach the menu bar button")
            Activity.shared.isActive = false
            try? await Task.sleep(for: .milliseconds(500))
            precondition(menuBarImage()!.isTemplate, "the dot must go away when the last operation ends")
            print("menu bar icon tests passed")
            exit(0)
        }
    }
}

@main private struct MenuBarStatusIconTests: App {
    @NSApplicationDelegateAdaptor(TestDelegate.self) private var delegate
    var body: some Scene { MenuBarExtra { Text("Test") } label: { IconLabel() } }
}
