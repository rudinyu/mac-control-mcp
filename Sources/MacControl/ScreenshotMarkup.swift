import AppKit
import Foundation
import Vision

enum ScreenshotMarkupError: LocalizedError {
    case tooManyShapes
    case invalidPoint
    case invalidRectangle
    case invalidLineWidth
    case imageTooLarge
    case renderFailed
    case encodeFailed
    case recognitionFailed(String)

    var errorDescription: String? {
        switch self {
        case .tooManyShapes:
            return "A screenshot can have at most 50 annotations and 50 redactions."
        case .invalidPoint:
            return "Annotation points must be finite normalized coordinates from 0 to 1."
        case .invalidRectangle:
            return "Redactions must have positive width and height and stay inside the image."
        case .invalidLineWidth:
            return "Annotation line_width must be a finite number from 1 to 32 pixels."
        case .imageTooLarge:
            return "The screenshot is too large to process safely."
        case .renderFailed:
            return "The screenshot could not be rendered."
        case .encodeFailed:
            return "The marked screenshot could not be encoded as PNG."
        case .recognitionFailed(let message):
            return "Local text recognition failed: \(message)"
        }
    }
}

// Shared by the MacControl app and MCP server. Coordinates are normalized to the image, with (0, 0) at its
// top-left. The returned image and PNG contain only rendered pixels; source pixels are never included separately.
enum ScreenshotMarkup {
    struct WindowPair: Equatable {
        let accessibilityIndex: Int
        let screenWindowID: UInt32
    }

    struct Point {
        let x: Double
        let y: Double
    }

    struct UnitRect {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    enum Kind: String {
        case rectangle
        case arrow
    }

    enum StrokeColor: String {
        case red
        case orange
        case yellow
        case green
        case blue
        case white

        fileprivate var cgColor: CGColor {
            switch self {
            case .red: return CGColor(red: 0.95, green: 0.12, blue: 0.10, alpha: 1)
            case .orange: return CGColor(red: 1.00, green: 0.43, blue: 0.05, alpha: 1)
            case .yellow: return CGColor(red: 1.00, green: 0.83, blue: 0.00, alpha: 1)
            case .green: return CGColor(red: 0.10, green: 0.70, blue: 0.25, alpha: 1)
            case .blue: return CGColor(red: 0.08, green: 0.38, blue: 0.95, alpha: 1)
            case .white: return CGColor(gray: 1, alpha: 1)
            }
        }
    }

    struct Annotation {
        let kind: Kind
        let start: Point
        let end: Point
        let color: StrokeColor
        // Width in pixels in the returned image.
        let lineWidth: Double
    }

    // Vision boxes use normalized coordinates with a bottom-left origin. PixelRect is the corresponding
    // half-open rectangle in the final returned image, with a top-left origin.
    struct PixelRect: Equatable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    struct TextObservation {
        let text: String
        let boundingBox: CGRect
        let confidence: Double
    }

    struct TextCandidate {
        let text: String
        let bounds: PixelRect
        let confidence: Double
        let textTruncated: Bool
    }

    struct Rendered {
        let image: CGImage
        let png: Data
        let recognizedText: [String]
        let recognizedTextCandidates: [TextCandidate]
        let width: Int
        let height: Int
    }

    static let maximumShapes = 50
    static let maximumTextCandidates = 100
    static let maximumCandidateTextLength = 512
    static let maximumCandidateTextCharacters = 10_000
    private static let maximumRecognitionObservations = 300
    private static let maximumRecognizedTextCharacters = 20_000

    // A selected AX window may be chosen from a larger app window set only when the match is one-to-one in
    // both directions. Without a ref, the image must identify exactly one pair for the app.
    static func uniqueWindowPair(_ pairs: [WindowPair], selecting accessibilityIndex: Int?) -> WindowPair? {
        guard let accessibilityIndex else { return pairs.count == 1 ? pairs.first : nil }
        let selected = pairs.filter { $0.accessibilityIndex == accessibilityIndex }
        guard selected.count == 1, let pair = selected.first else { return nil }
        let reverse = pairs.filter { $0.screenWindowID == pair.screenWindowID }
        guard reverse.count == 1, reverse[0].accessibilityIndex == accessibilityIndex else { return nil }
        return pair
    }

    // An explicit AX ref may use a direct title+geometry match even when the app has sibling windows.
    // Without a ref, the app-wide request must have exactly one geometry pair; one title match must not
    // hide a second plausible window whose titles differ between the APIs.
    static func selectedWindowPair(geometryPairs: [WindowPair], titlePairs: [WindowPair],
                                   selecting accessibilityIndex: Int?) -> WindowPair? {
        if let accessibilityIndex {
            if let direct = uniqueWindowPair(titlePairs, selecting: accessibilityIndex) { return direct }
            return uniqueWindowPair(geometryPairs, selecting: accessibilityIndex)
        }
        return uniqueWindowPair(geometryPairs, selecting: nil)
    }

    // The renderer rounds redactions out to whole pixels. Keep the same top-left pixel bounds so coordinate
    // input cannot act on a pixel the returned image has covered.
    static func redactionPixelRects(_ redactions: [UnitRect], width: Int, height: Int) -> [CGRect] {
        guard width > 0, height > 0 else { return [] }
        return redactions.map { redaction in
            let minX = floor(redaction.x * Double(width))
            let maxX = ceil((redaction.x + redaction.width) * Double(width))
            let minY = floor(redaction.y * Double(height))
            let maxY = ceil((redaction.y + redaction.height) * Double(height))
            return CGRect(x: CGFloat(minX), y: CGFloat(minY), width: CGFloat(maxX - minX), height: CGFloat(maxY - minY))
                .insetBy(dx: -0.5, dy: -0.5)
        }
    }

    static func pointIntersectsRedaction(_ point: CGPoint, rects: [CGRect]) -> Bool {
        rects.contains { $0.contains(point) }
    }

    static func segmentIntersectsRedaction(from start: CGPoint, to end: CGPoint, rects: [CGRect]) -> Bool {
        rects.contains { segmentIntersectsRectangle(from: start, to: end, rectangle: $0) }
    }

    private static func segmentIntersectsRectangle(from start: CGPoint, to end: CGPoint,
                                                   rectangle: CGRect) -> Bool {
        let dx = end.x - start.x
        let dy = end.y - start.y
        var lower: CGFloat = 0
        var upper: CGFloat = 1
        let p = [-dx, dx, -dy, dy]
        let q = [start.x - rectangle.minX, rectangle.maxX - start.x,
                 start.y - rectangle.minY, rectangle.maxY - start.y]
        for index in p.indices {
            if p[index] == 0 {
                if q[index] < 0 { return false }
                continue
            }
            let ratio = q[index] / p[index]
            if p[index] < 0 {
                if ratio > upper { return false }
                lower = max(lower, ratio)
            } else {
                if ratio < lower { return false }
                upper = min(upper, ratio)
            }
        }
        return lower <= upper
    }

    // The optional recognizers are test seams. The normal app and MCP path use Vision on the final raster.
    static func process(source: CGImage, annotations: [Annotation], redactions: [UnitRect], recognizeText: Bool,
                        includeTextCandidates: Bool = false,
                        textRecognizer: ((CGImage) throws -> [String])? = nil,
                        candidateRecognizer: ((CGImage) throws -> [TextObservation])? = nil) throws -> Rendered {
        guard annotations.count <= maximumShapes, redactions.count <= maximumShapes else {
            throw ScreenshotMarkupError.tooManyShapes
        }
        guard source.width > 0, source.height > 0,
              source.width <= 16_384, source.height <= 16_384,
              source.width <= 40_000_000 / source.height else {
            throw ScreenshotMarkupError.imageTooLarge
        }

        for redaction in redactions { try validate(redaction) }
        for annotation in annotations {
            try validate(annotation.start)
            try validate(annotation.end)
            guard annotation.start.x != annotation.end.x || annotation.start.y != annotation.end.y else {
                throw ScreenshotMarkupError.invalidPoint
            }
            if annotation.kind == .rectangle,
               (annotation.start.x == annotation.end.x || annotation.start.y == annotation.end.y) {
                throw ScreenshotMarkupError.invalidPoint
            }
            guard annotation.lineWidth.isFinite, (1...32).contains(annotation.lineWidth) else {
                throw ScreenshotMarkupError.invalidLineWidth
            }
        }

        let width = source.width
        let height = source.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw ScreenshotMarkupError.renderFailed
        }

        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(bounds)
        context.setBlendMode(.normal)
        context.draw(source, in: bounds)
        context.saveGState()
        context.clip(to: bounds)

        // Marks are first rasterized into the output buffer. The opaque redactions below are the final draw
        // operation so they cover both screenshot pixels and any annotation that crossed a private region.
        for annotation in annotations {
            let start = pixelPoint(annotation.start, width: width, height: height)
            let end = pixelPoint(annotation.end, width: width, height: height)
            context.setStrokeColor(annotation.color.cgColor)
            context.setLineWidth(CGFloat(annotation.lineWidth))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            switch annotation.kind {
            case .rectangle:
                let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                  width: abs(end.x - start.x), height: abs(end.y - start.y))
                context.stroke(rect)
            case .arrow:
                strokeArrow(from: start, to: end, lineWidth: CGFloat(annotation.lineWidth), in: context)
            }
        }

        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for redaction in redactions {
            let rect = CGRect(x: CGFloat(redaction.x) * CGFloat(width),
                              y: CGFloat(1 - redaction.y - redaction.height) * CGFloat(height),
                              width: CGFloat(redaction.width) * CGFloat(width),
                              height: CGFloat(redaction.height) * CGFloat(height))
            context.fill(rect.integral)
        }
        context.restoreGState()

        guard let finalImage = context.makeImage() else { throw ScreenshotMarkupError.renderFailed }
        guard let png = NSBitmapImageRep(cgImage: finalImage).representation(using: .png, properties: [:]) else {
            throw ScreenshotMarkupError.encodeFailed
        }
        guard png.count <= 32 * 1024 * 1024 else { throw ScreenshotMarkupError.imageTooLarge }

        let recognizedText: [String]
        let recognizedTextCandidates: [TextCandidate]
        if recognizeText {
            do {
                if includeTextCandidates {
                    let observations: [TextObservation]
                    if let candidateRecognizer {
                        observations = try candidateRecognizer(finalImage)
                    } else {
                        observations = try recognizeObservations(finalImage)
                    }
                    if let textRecognizer {
                        recognizedText = try textRecognizer(finalImage)
                    } else {
                        recognizedText = legacyTextLines(from: observations)
                    }
                    recognizedTextCandidates = makeTextCandidates(from: observations, width: width, height: height)
                } else if let textRecognizer {
                    recognizedText = try textRecognizer(finalImage)
                    recognizedTextCandidates = []
                } else {
                    recognizedText = legacyTextLines(from: try recognizeObservations(finalImage))
                    recognizedTextCandidates = []
                }
            } catch let error as ScreenshotMarkupError {
                throw error
            } catch {
                throw ScreenshotMarkupError.recognitionFailed(error.localizedDescription)
            }
        } else {
            recognizedText = []
            recognizedTextCandidates = []
        }
        return Rendered(image: finalImage, png: png, recognizedText: recognizedText,
                        recognizedTextCandidates: recognizedTextCandidates,
                        width: width, height: height)
    }

    private static func validate(_ point: Point) throws {
        guard point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else {
            throw ScreenshotMarkupError.invalidPoint
        }
    }

    private static func validate(_ rect: UnitRect) throws {
        guard rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
              rect.x + rect.width <= 1, rect.y + rect.height <= 1 else {
            throw ScreenshotMarkupError.invalidRectangle
        }
    }

    private static func pixelPoint(_ point: Point, width: Int, height: Int) -> CGPoint {
        CGPoint(x: CGFloat(point.x) * CGFloat(width), y: CGFloat(1 - point.y) * CGFloat(height))
    }

    private static func strokeArrow(from start: CGPoint, to end: CGPoint, lineWidth: CGFloat, in context: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = sqrt(dx * dx + dy * dy)
        guard length > 0 else { return }
        let ux = dx / length
        let uy = dy / length
        let head = min(length * 0.35, max(8, lineWidth * 3))
        let wing = head * 0.62
        let base = CGPoint(x: end.x - ux * head, y: end.y - uy * head)
        let perpendicular = CGPoint(x: -uy * wing, y: ux * wing)

        context.beginPath()
        context.move(to: start)
        context.addLine(to: end)
        context.move(to: end)
        context.addLine(to: CGPoint(x: base.x + perpendicular.x, y: base.y + perpendicular.y))
        context.move(to: end)
        context.addLine(to: CGPoint(x: base.x - perpendicular.x, y: base.y - perpendicular.y))
        context.strokePath()
    }

    private static func recognizeObservations(_ image: CGImage) throws -> [TextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            throw ScreenshotMarkupError.recognitionFailed(error.localizedDescription)
        }
        return (request.results ?? []).prefix(maximumRecognitionObservations).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, !candidate.string.isEmpty else { return nil }
            return TextObservation(text: candidate.string,
                                   boundingBox: observation.boundingBox,
                                   confidence: Double(candidate.confidence))
        }
    }

    private static func legacyTextLines(from observations: [TextObservation]) -> [String] {
        var lines: [String] = []
        var characterBudget = maximumRecognizedTextCharacters
        for observation in observations.prefix(maximumRecognitionObservations) {
            guard characterBudget > 0, !observation.text.isEmpty else { continue }
            let line = String(observation.text.prefix(min(observation.text.count, characterBudget)))
            lines.append(line)
            characterBudget -= line.count
        }
        return lines
    }

    private static func makeTextCandidates(from observations: [TextObservation], width: Int,
                                           height: Int) -> [TextCandidate] {
        guard width > 0, height > 0 else { return [] }
        var candidates: [TextCandidate] = []
        var characterBudget = maximumCandidateTextCharacters
        for observation in observations.prefix(maximumRecognitionObservations) {
            guard candidates.count < maximumTextCandidates,
                  characterBudget > 0,
                  !observation.text.isEmpty,
                  observation.confidence.isFinite,
                  (0...1).contains(observation.confidence),
                  let bounds = pixelBounds(for: observation.boundingBox, width: width, height: height) else {
                continue
            }
            let scalarLimit = min(observation.text.unicodeScalars.count,
                                  min(maximumCandidateTextLength, characterBudget))
            guard scalarLimit > 0 else { continue }
            var text = ""
            var scalarCount = 0
            for character in observation.text {
                let characterScalars = character.unicodeScalars.count
                guard scalarCount + characterScalars <= scalarLimit else { break }
                text.append(character)
                scalarCount += characterScalars
            }
            guard scalarCount > 0 else { continue }
            candidates.append(TextCandidate(text: text, bounds: bounds,
                                            confidence: observation.confidence,
                                            textTruncated: text != observation.text))
            characterBudget -= scalarCount
        }
        return candidates
    }

    // Reject invalid or partially out-of-image Vision boxes instead of rounding them into misleading coordinates.
    // No crop is applied in this feature: the returned pixel bounds always refer to the complete final raster.
    private static func pixelBounds(for box: CGRect, width: Int, height: Int) -> PixelRect? {
        let minX = Double(box.minX)
        let minY = Double(box.minY)
        let maxX = Double(box.maxX)
        let maxY = Double(box.maxY)
        guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite,
              box.width > 0, box.height > 0,
              minX >= 0, minY >= 0, maxX <= 1, maxY <= 1 else {
            return nil
        }

        let left = Int(floor(minX * Double(width)))
        let top = Int(floor((1 - maxY) * Double(height)))
        let right = Int(ceil(maxX * Double(width)))
        let bottom = Int(ceil((1 - minY) * Double(height)))
        guard left >= 0, top >= 0, right <= width, bottom <= height,
              right > left, bottom > top else {
            return nil
        }
        return PixelRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}
