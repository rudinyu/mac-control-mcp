import AppKit
import Foundation

private var failures = 0

private func check(_ name: String, _ condition: Bool) {
    if condition {
        print("PASS \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

private func solidImage(width: Int = 64, height: Int = 64, color: CGColor = CGColor(gray: 1, alpha: 1)) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

private func color(_ image: CGImage, x: Int, y: Int) -> NSColor? {
    NSBitmapImageRep(cgImage: image).colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
}

private func isOpaqueBlack(_ image: CGImage, x: Int, y: Int) -> Bool {
    guard let pixel = color(image, x: x, y: y) else { return false }
    return (pixel.redComponent < 0.01 && pixel.greenComponent < 0.01 && pixel.blueComponent < 0.01
            && pixel.alphaComponent > 0.99)
}

private func imageWithText() -> CGImage {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 128, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let graphics = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 640, height: 128).fill()
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 72, weight: .bold),
        .foregroundColor: NSColor.black
    ]
    "PRIVATE".draw(at: NSPoint(x: 12, y: 30), withAttributes: attributes)
    "PUBLIC".draw(at: NSPoint(x: 360, y: 30), withAttributes: attributes)
    graphics.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}

@main
private enum ScreenshotMarkupTests {
    static func main() {
        testRasterOrderAndOpaqueRedaction()
        testBadRegionsAreRejected()
        if ProcessInfo.processInfo.environment["MACCONTROL_TEST_VISION"] == "1" {
            testVisionReadsOnlyTheRedactedOutput()
        } else {
            print("SKIP native Vision OCR smoke (set MACCONTROL_TEST_VISION=1 in a host-permitted session)")
        }
        if failures > 0 {
            print("\(failures) screenshot markup test(s) failed")
            exit(1)
        }
        print("All screenshot markup tests passed")
    }

    private static func testRasterOrderAndOpaqueRedaction() {
        let source = solidImage()
        let annotations = [
            ScreenshotMarkup.Annotation(kind: .rectangle,
                                        start: .init(x: 0.10, y: 0.10), end: .init(x: 0.86, y: 0.86),
                                        color: .red, lineWidth: 3),
            ScreenshotMarkup.Annotation(kind: .arrow,
                                        start: .init(x: 0.12, y: 0.82), end: .init(x: 0.82, y: 0.12),
                                        color: .yellow, lineWidth: 3)
        ]
        let redactions = [ScreenshotMarkup.UnitRect(x: 0.25, y: 0.25, width: 0.50, height: 0.50)]
        var OCRSawOpaqueRedaction = false
        do {
            let result = try ScreenshotMarkup.process(source: source, annotations: annotations,
                                                      redactions: redactions, recognizeText: true,
                                                      textRecognizer: { finalImage in
                OCRSawOpaqueRedaction = isOpaqueBlack(finalImage, x: 32, y: 32)
                return ["only final pixels are visible to OCR"]
            })
            check("PNG output", result.png.starts(with: [0x89, 0x50, 0x4e, 0x47]))
            check("preserves image size", result.width == 64 && result.height == 64)
            check("opaque black redaction covers overlapping rectangle and arrow", isOpaqueBlack(result.image, x: 32, y: 32))
            check("annotations remain outside redaction", hasColoredPixelOutsideCentralRedaction(result.image))
            check("OCR runs after redaction", OCRSawOpaqueRedaction && result.recognizedText == ["only final pixels are visible to OCR"])
        } catch {
            check("valid rendering succeeds: \(error.localizedDescription)", false)
        }
    }

    private static func hasColoredPixelOutsideCentralRedaction(_ image: CGImage) -> Bool {
        for x in 0..<64 {
            for y in 0..<64 where !(16..<48).contains(x) || !(16..<48).contains(y) {
                guard let pixel = color(image, x: x, y: y) else { continue }
                if pixel.redComponent > 0.6 && pixel.greenComponent < 0.5 { return true }
            }
        }
        return false
    }

    private static func testBadRegionsAreRejected() {
        let source = solidImage()
        let invalid: [ScreenshotMarkup.UnitRect] = [
            .init(x: 0.9, y: 0.8, width: 0.2, height: 0.1),
            .init(x: 0, y: 0, width: 0, height: 0.2),
            .init(x: .nan, y: 0, width: 0.2, height: 0.2)
        ]
        for (index, region) in invalid.enumerated() {
            do {
                _ = try ScreenshotMarkup.process(source: source, annotations: [], redactions: [region], recognizeText: false)
                check("reject invalid redaction \(index + 1)", false)
            } catch ScreenshotMarkupError.invalidRectangle {
                check("reject invalid redaction \(index + 1)", true)
            } catch {
                check("reject invalid redaction \(index + 1) with region error", false)
            }
        }

        let badArrow = ScreenshotMarkup.Annotation(kind: .arrow, start: .init(x: -0.1, y: 0.2),
                                                   end: .init(x: 0.5, y: 0.5), color: .blue, lineWidth: 3)
        do {
            _ = try ScreenshotMarkup.process(source: source, annotations: [badArrow], redactions: [], recognizeText: false)
            check("reject out-of-bounds annotation point", false)
        } catch ScreenshotMarkupError.invalidPoint {
            check("reject out-of-bounds annotation point", true)
        } catch {
            check("reject out-of-bounds annotation point with point error", false)
        }

        let badWidth = ScreenshotMarkup.Annotation(kind: .rectangle, start: .init(x: 0.1, y: 0.1),
                                                   end: .init(x: 0.8, y: 0.8), color: .red, lineWidth: 33)
        do {
            _ = try ScreenshotMarkup.process(source: source, annotations: [badWidth], redactions: [], recognizeText: false)
            check("reject out-of-range line width", false)
        } catch ScreenshotMarkupError.invalidLineWidth {
            check("reject out-of-range line width", true)
        } catch {
            check("reject out-of-range line width with width error", false)
        }
    }

    private static func testVisionReadsOnlyTheRedactedOutput() {
        do {
            let result = try ScreenshotMarkup.process(
                source: imageWithText(), annotations: [],
                redactions: [.init(x: 0, y: 0, width: 0.45, height: 1)], recognizeText: true)
            let recognized = result.recognizedText.joined(separator: " ").uppercased()
            check("Vision runs locally on the final image", !result.recognizedText.isEmpty)
            check("Vision cannot read text under the black redaction", !recognized.contains("PRIVATE"))
            check("Vision still reads unredacted text", recognized.contains("PUBLIC"))
        } catch {
            check("Vision OCR succeeds on synthetic text: \(error.localizedDescription)", false)
        }
    }
}
