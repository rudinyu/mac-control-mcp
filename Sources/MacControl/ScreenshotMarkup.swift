import AppKit
import CoreFoundation
import CoreText
import Foundation
import Vision

enum ScreenshotMarkupError: LocalizedError {
    case tooManyShapes
    case invalidPoint
    case invalidRectangle
    case invalidLineWidth
    case numberedCandidatesRequireOCRCandidates
    case candidateMarkerPlacementFailed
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
        case .numberedCandidatesRequireOCRCandidates:
            return "number_ocr_candidates requires include_ocr_candidates:true and ocr:true."
        case .candidateMarkerPlacementFailed:
            return "A numbered OCR candidate marker could not be placed safely outside redactions and candidate text."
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

enum IndexedCandidateClickError: LocalizedError {
    case invalidScope
    case coordinateConflict
    case screenshotMismatch
    case staleCapture
    case invalidIndex
    case candidateUnavailable
    case invalidBounds
    case protectedPoint

    var errorDescription: String? {
        switch self {
        case .invalidScope:
            return "ocr_candidate_index requires action=click, background:true, and method=auto or mouse."
        case .coordinateConflict:
            return "ocr_candidate_index cannot be combined with x, y, to_x, or to_y."
        case .screenshotMismatch:
            return "ocr_candidate_index requires the exact latest numbered mac_screenshot_markup screenshot_id."
        case .staleCapture:
            return "The numbered OCR screenshot or captured window identity is stale; capture the window again."
        case .invalidIndex:
            return "ocr_candidate_index must be a positive integer."
        case .candidateUnavailable:
            return "The requested numbered OCR candidate is unavailable in the exact screenshot."
        case .invalidBounds:
            return "The numbered OCR candidate has invalid bounds in the captured image."
        case .protectedPoint:
            return "The numbered OCR candidate center intersects a protected screenshot region."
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

    /// Resolve only the stored numeric bounds for an explicitly numbered candidate. The caller separately
    /// revalidates the live PID/process-start/window through the normal background-input path before dispatch.
    static func indexedCandidateClickPoint(
        rawIndex: Any?, action: String, background: Bool, method: String,
        screenshotID: String?, numberedScreenshotID: String?,
        coordinateArgumentsPresent: Set<String>, candidateBoundsByIndex: [Int: PixelRect],
        captureIdentityMatches: Bool, imageWidth: Int, imageHeight: Int,
        protectedRects: [CGRect]
    ) throws -> CGPoint {
        guard action == "click", background, method == "auto" || method == "mouse" else {
            throw IndexedCandidateClickError.invalidScope
        }
        guard coordinateArgumentsPresent.isEmpty else {
            throw IndexedCandidateClickError.coordinateConflict
        }
        guard let screenshotID, !screenshotID.isEmpty,
              numberedScreenshotID == screenshotID else {
            throw IndexedCandidateClickError.screenshotMismatch
        }
        guard captureIdentityMatches, imageWidth > 0, imageHeight > 0 else {
            throw IndexedCandidateClickError.staleCapture
        }
        guard let number = rawIndex as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw IndexedCandidateClickError.invalidIndex
        }
        let rawValue = number.doubleValue
        guard rawValue.isFinite, rawValue >= 1, rawValue.rounded(.towardZero) == rawValue,
              rawValue < Double(Int.max) else {
            throw IndexedCandidateClickError.invalidIndex
        }
        let index = Int(rawValue)
        guard let bounds = candidateBoundsByIndex[index] else {
            throw IndexedCandidateClickError.candidateUnavailable
        }
        guard bounds.x >= 0, bounds.y >= 0, bounds.width > 0, bounds.height > 0,
              bounds.x < imageWidth, bounds.y < imageHeight,
              bounds.width <= imageWidth - bounds.x,
              bounds.height <= imageHeight - bounds.y else {
            throw IndexedCandidateClickError.invalidBounds
        }
        let point = CGPoint(x: Double(bounds.x) + Double(bounds.width) / 2,
                            y: Double(bounds.y) + Double(bounds.height) / 2)
        guard point.x >= 0, point.y >= 0,
              point.x < CGFloat(imageWidth), point.y < CGFloat(imageHeight) else {
            throw IndexedCandidateClickError.invalidBounds
        }
        guard !pointIntersectsRedaction(point, rects: protectedRects) else {
            throw IndexedCandidateClickError.protectedPoint
        }
        return point
    }

    struct TextObservation {
        let text: String
        let boundingBox: CGRect
        let confidence: Double
    }

    private struct CandidateDraft {
        let observation: TextObservation
        let bounds: PixelRect
        let originalIndex: Int
    }

    struct TextCandidate {
        let text: String
        let bounds: PixelRect
        let confidence: Double
        let textTruncated: Bool
        let index: Int?
        let markerBounds: PixelRect?

        init(text: String, bounds: PixelRect, confidence: Double, textTruncated: Bool,
             index: Int? = nil, markerBounds: PixelRect? = nil) {
            self.text = text
            self.bounds = bounds
            self.confidence = confidence
            self.textTruncated = textTruncated
            self.index = index
            self.markerBounds = markerBounds
        }
    }

    struct Rendered {
        let image: CGImage
        let png: Data
        let recognizedText: [String]
        let recognizedTextCandidates: [TextCandidate]
        let candidateMarkerRects: [PixelRect]
        let width: Int
        let height: Int
    }

    static let maximumShapes = 50
    static let maximumTextCandidates = 100
    static let maximumCandidateTextLength = 512
    static let maximumCandidateTextCharacters = 10_000
    private static let maximumRecognitionObservations = 300
    private static let maximumRecognizedTextCharacters = 20_000
    private static let candidateMarkerHeight = 18
    private static let candidateMarkerGap = 2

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
                        numberTextCandidates: Bool = false,
                        textRecognizer: ((CGImage) throws -> [String])? = nil,
                        candidateRecognizer: ((CGImage) throws -> [TextObservation])? = nil) throws -> Rendered {
        guard !numberTextCandidates || (includeTextCandidates && recognizeText) else {
            throw ScreenshotMarkupError.numberedCandidatesRequireOCRCandidates
        }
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

        guard let redactedImage = context.makeImage() else { throw ScreenshotMarkupError.renderFailed }

        let recognizedText: [String]
        var recognizedTextCandidates: [TextCandidate]
        var candidateMarkerRects: [PixelRect] = []
        var candidateObservationRects: [CGRect] = []
        if recognizeText {
            do {
                if includeTextCandidates {
                    let observations: [TextObservation]
                    if let candidateRecognizer {
                        observations = try candidateRecognizer(redactedImage)
                    } else {
                        observations = try recognizeObservations(redactedImage)
                    }
                    if let textRecognizer {
                        recognizedText = try textRecognizer(redactedImage)
                    } else {
                        recognizedText = legacyTextLines(from: observations)
                    }
                    recognizedTextCandidates = makeTextCandidates(
                        from: observations, width: width, height: height,
                        stableTopLeftOrder: numberTextCandidates
                    )
                    if numberTextCandidates {
                        candidateObservationRects = candidateObservationPixelRects(
                            from: observations, width: width, height: height
                        )
                    }
                } else if let textRecognizer {
                    recognizedText = try textRecognizer(redactedImage)
                    recognizedTextCandidates = []
                } else {
                    recognizedText = legacyTextLines(from: try recognizeObservations(redactedImage))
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

        let outputImage: CGImage
        if numberTextCandidates {
            let numbered = try numberCandidates(recognizedTextCandidates,
                                                candidateObservationRects: candidateObservationRects,
                                                redactions: redactions,
                                                width: width, height: height)
            recognizedTextCandidates = numbered.candidates
            candidateMarkerRects = numbered.markerRects
            outputImage = try imageByDrawingCandidateMarkers(on: redactedImage,
                                                              candidates: recognizedTextCandidates)
        } else {
            outputImage = redactedImage
        }
        guard let png = NSBitmapImageRep(cgImage: outputImage).representation(using: .png, properties: [:]) else {
            throw ScreenshotMarkupError.encodeFailed
        }
        guard png.count <= 32 * 1024 * 1024 else { throw ScreenshotMarkupError.imageTooLarge }
        return Rendered(image: outputImage, png: png, recognizedText: recognizedText,
                        recognizedTextCandidates: recognizedTextCandidates,
                        candidateMarkerRects: candidateMarkerRects,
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
                                           height: Int, stableTopLeftOrder: Bool) -> [TextCandidate] {
        guard width > 0, height > 0 else { return [] }
        var drafts: [CandidateDraft] = observations.prefix(maximumRecognitionObservations).enumerated().compactMap { element in
            let (index, observation) = element
            guard !observation.text.isEmpty,
                  observation.confidence.isFinite,
                  (0...1).contains(observation.confidence),
                  let bounds = pixelBounds(for: observation.boundingBox, width: width, height: height) else {
                return nil
            }
            return CandidateDraft(observation: observation, bounds: bounds, originalIndex: index)
        }
        if stableTopLeftOrder {
            drafts.sort(by: candidateDraftPrecedes)
        }

        var candidates: [TextCandidate] = []
        var characterBudget = maximumCandidateTextCharacters
        for draft in drafts {
            guard candidates.count < maximumTextCandidates, characterBudget > 0 else { break }
            let observation = draft.observation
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
            candidates.append(TextCandidate(text: text, bounds: draft.bounds,
                                            confidence: observation.confidence,
                                            textTruncated: text != observation.text))
            characterBudget -= scalarCount
        }
        return candidates
    }

    private static func candidateDraftPrecedes(_ lhs: CandidateDraft, _ rhs: CandidateDraft) -> Bool {
        if lhs.bounds.y != rhs.bounds.y { return lhs.bounds.y < rhs.bounds.y }
        if lhs.bounds.x != rhs.bounds.x { return lhs.bounds.x < rhs.bounds.x }
        if lhs.observation.text != rhs.observation.text { return lhs.observation.text < rhs.observation.text }
        if lhs.bounds.height != rhs.bounds.height { return lhs.bounds.height < rhs.bounds.height }
        if lhs.bounds.width != rhs.bounds.width { return lhs.bounds.width < rhs.bounds.width }
        if lhs.observation.confidence != rhs.observation.confidence {
            return lhs.observation.confidence > rhs.observation.confidence
        }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func numberCandidates(_ candidates: [TextCandidate],
                                         candidateObservationRects: [CGRect], redactions: [UnitRect],
                                         width: Int, height: Int)
        throws -> (candidates: [TextCandidate], markerRects: [PixelRect]) {
        guard !candidates.isEmpty else { return ([], []) }
        let redactionRects = redactionPixelRects(redactions, width: width, height: height)
        var placedMarkerRects: [CGRect] = []
        var numbered: [TextCandidate] = []
        var markerBounds: [PixelRect] = []
        numbered.reserveCapacity(candidates.count)
        markerBounds.reserveCapacity(candidates.count)

        for (offset, candidate) in candidates.enumerated() {
            let index = offset + 1
            guard let marker = placeCandidateMarker(index: index, candidate: candidate.bounds,
                                                    candidateRects: candidateObservationRects,
                                                    redactionRects: redactionRects,
                                                    placedMarkerRects: placedMarkerRects,
                                                    width: width, height: height) else {
                throw ScreenshotMarkupError.candidateMarkerPlacementFailed
            }
            let rect = CGRect(x: CGFloat(marker.x), y: CGFloat(marker.y),
                              width: CGFloat(marker.width), height: CGFloat(marker.height))
            placedMarkerRects.append(rect.insetBy(dx: -1, dy: -1))
            markerBounds.append(marker)
            numbered.append(TextCandidate(text: candidate.text, bounds: candidate.bounds,
                                          confidence: candidate.confidence,
                                          textTruncated: candidate.textTruncated,
                                          index: index, markerBounds: marker))
        }
        return (numbered, markerBounds)
    }

    private static func candidateObservationPixelRects(from observations: [TextObservation],
                                                        width: Int, height: Int) -> [CGRect] {
        observations.prefix(maximumRecognitionObservations).compactMap { observation in
            guard !observation.text.isEmpty,
                  observation.confidence.isFinite,
                  (0...1).contains(observation.confidence),
                  let bounds = pixelBounds(for: observation.boundingBox, width: width, height: height) else {
                return nil
            }
            return CGRect(x: CGFloat(bounds.x), y: CGFloat(bounds.y),
                          width: CGFloat(bounds.width), height: CGFloat(bounds.height))
                .insetBy(dx: -1, dy: -1)
        }
    }

    private static func placeCandidateMarker(index: Int, candidate: PixelRect,
                                             candidateRects: [CGRect], redactionRects: [CGRect],
                                             placedMarkerRects: [CGRect], width: Int, height: Int) -> PixelRect? {
        let markerWidth = max(18, String(index).count * 7 + 8)
        let markerHeight = candidateMarkerHeight
        let gap = candidateMarkerGap
        let candidateRight = candidate.x + candidate.width
        let candidateBottom = candidate.y + candidate.height
        let positions = [
            (candidate.x, candidate.y - gap - markerHeight),
            (candidateRight - markerWidth, candidate.y - gap - markerHeight),
            (candidateRight + gap, candidate.y),
            (candidateRight + gap, candidateBottom - markerHeight),
            (candidate.x, candidateBottom + gap),
            (candidateRight - markerWidth, candidateBottom + gap),
            (candidate.x - markerWidth - gap, candidate.y),
            (candidate.x - markerWidth - gap, candidateBottom - markerHeight)
        ]
        for (x, y) in positions {
            guard x >= 0, y >= 0, x + markerWidth <= width, y + markerHeight <= height else { continue }
            let marker = CGRect(x: CGFloat(x), y: CGFloat(y),
                                width: CGFloat(markerWidth), height: CGFloat(markerHeight))
            let safetyRect = marker.insetBy(dx: -1, dy: -1)
            guard !redactionRects.contains(where: { $0.intersects(safetyRect) }),
                  !candidateRects.contains(where: { $0.intersects(safetyRect) }),
                  !placedMarkerRects.contains(where: { $0.intersects(safetyRect) }) else { continue }
            return PixelRect(x: x, y: y, width: markerWidth, height: markerHeight)
        }
        return nil
    }

    private static func imageByDrawingCandidateMarkers(on image: CGImage,
                                                       candidates: [TextCandidate]) throws -> CGImage {
        guard !candidates.isEmpty else { return image }
        let width = image.width
        let height = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                        | CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw ScreenshotMarkupError.renderFailed
        }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(bounds)
        context.setBlendMode(.normal)
        context.draw(image, in: bounds)

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 11, nil)
        let textColor = CGColor(gray: 1, alpha: 1)
        let fillColor = CGColor(red: 0.04, green: 0.20, blue: 0.58, alpha: 1)
        for candidate in candidates {
            guard let index = candidate.index, let marker = candidate.markerBounds else {
                throw ScreenshotMarkupError.candidateMarkerPlacementFailed
            }
            let rect = CGRect(x: CGFloat(marker.x),
                              y: CGFloat(height - marker.y - marker.height),
                              width: CGFloat(marker.width), height: CGFloat(marker.height))
            let path = CGPath(roundedRect: rect, cornerWidth: rect.height / 2,
                              cornerHeight: rect.height / 2, transform: nil)
            context.addPath(path)
            context.setFillColor(fillColor)
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(textColor)
            context.setLineWidth(1)
            context.strokePath()

            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor
            ]
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: String(index), attributes: attributes)
            )
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            context.textPosition = CGPoint(x: rect.midX - textWidth / 2,
                                           y: rect.midY - (ascent - descent) / 2)
            CTLineDraw(line, context)
        }
        guard let markedImage = context.makeImage() else { throw ScreenshotMarkupError.renderFailed }
        return markedImage
    }

    static func candidateMarkerPixelRects(_ markers: [PixelRect]) -> [CGRect] {
        markers.map {
            CGRect(x: CGFloat($0.x), y: CGFloat($0.y),
                   width: CGFloat($0.width), height: CGFloat($0.height)).insetBy(dx: -0.5, dy: -0.5)
        }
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
