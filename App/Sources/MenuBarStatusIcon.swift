import AppKit

/// The menu bar icon while agents operate. macOS keeps only the image of a MenuBarExtra label and draws a
/// template in one color, so a dot overlaid in SwiftUI is dropped. The icon and its dot must be one
/// non-template image.
enum MenuBarStatusIcon {
    static let dotDiameter: CGFloat = 7

    static func active(systemImage name: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular)) else { return nil }
        let size = NSSize(width: symbol.size.width + 4, height: symbol.size.height + 2)
        // Drawn on demand, so labelColor follows the light or dark menu bar.
        let image = NSImage(size: size, flipped: false) { _ in
            let frame = NSRect(origin: .zero, size: symbol.size)
            symbol.draw(in: frame)
            NSColor.labelColor.set()
            frame.fill(using: .sourceAtop)
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: size.width - dotDiameter, y: size.height - dotDiameter,
                                        width: dotDiameter, height: dotDiameter)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}
