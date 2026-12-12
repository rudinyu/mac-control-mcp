import CoreGraphics
import Foundation
import ImageIO
import Vision

private struct TextRegion: Encodable {
    let text: String
    let confidence: Float
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

private struct OCRResult: Encodable {
    let imageWidth: Int
    let imageHeight: Int
    let observations: [TextRegion]

    enum CodingKeys: String, CodingKey {
        case imageWidth = "image_width"
        case imageHeight = "image_height"
        case observations
    }
}

private struct OCRPass: Encodable {
    let observations: [TextRegion]
}

private struct WeChatFallbackResult: Encodable {
    let imageWidth: Int
    let imageHeight: Int
    let passes: [OCRPass]

    enum CodingKeys: String, CodingKey {
        case imageWidth = "image_width"
        case imageHeight = "image_height"
        case passes
    }
}

private struct ImageQualityDiagnostic: Encodable {
    let status: String
    let brightnessBucket: String
    let contrastBucket: String
    let clippingBucket: String

    enum CodingKeys: String, CodingKey {
        case status
        case brightnessBucket = "brightness_bucket"
        case contrastBucket = "contrast_bucket"
        case clippingBucket = "clipping_bucket"
    }
}

private struct WeChatSearchDiagnostic: Encodable {
    let imageWidth: Int
    let imageHeight: Int
    let fullFrame: OCRPass
    let roi1: OCRPass
    let roi2: OCRPass
    let imageQuality: ImageQualityDiagnostic

    enum CodingKeys: String, CodingKey {
        case imageWidth = "image_width"
        case imageHeight = "image_height"
        case fullFrame = "full_frame"
        case roi1 = "roi_1"
        case roi2 = "roi_2"
        case imageQuality = "image_quality"
    }
}

@main
private struct VisualOCR {
    static func main() {
        let imageData = FileHandle.standardInput.readDataToEndOfFile()
        guard !imageData.isEmpty,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            fail("invalid_image")
        }

        if CommandLine.arguments.count == 6, CommandLine.arguments[1] == "--gray-crop" {
            guard let x = Double(CommandLine.arguments[2]),
                  let y = Double(CommandLine.arguments[3]),
                  let width = Double(CommandLine.arguments[4]),
                  let height = Double(CommandLine.arguments[5]),
                  let crop = grayscaleCrop(image, x: x, y: y, width: width, height: height) else {
                fail("invalid_crop")
            }
            FileHandle.standardOutput.write(Data(crop))
            return
        }

        if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--wechat-search-fallback" {
            let payload = wechatSearchFallback(image)
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                FileHandle.standardOutput.write(try encoder.encode(payload))
            } catch {
                fail("result_encoding_failed")
            }
            return
        }

        if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--wechat-search-diagnostic" {
            let payload = wechatSearchDiagnostic(image)
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                FileHandle.standardOutput.write(try encoder.encode(payload))
            } catch {
                fail("result_encoding_failed")
            }
            return
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            let visionError = error as NSError
            fail("recognition_failed:\(safeErrorDomain(visionError.domain)):\(visionError.code)")
        }

        let observations = (request.results ?? []).prefix(500).compactMap { observation -> TextRegion? in
            guard let candidate = observation.topCandidates(1).first,
                  !candidate.string.isEmpty else { return nil }
            let rect = observation.boundingBox
            guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
                  rect.minX >= 0, rect.minY >= 0, rect.width > 0, rect.height > 0,
                  rect.maxX <= 1, rect.maxY <= 1 else { return nil }
            return TextRegion(
                text: String(candidate.string.prefix(300)),
                confidence: candidate.confidence,
                x: Double(rect.minX),
                y: Double(1 - rect.maxY),
                width: Double(rect.width),
                height: Double(rect.height)
            )
        }
        let payload = OCRResult(imageWidth: image.width, imageHeight: image.height,
                                observations: Array(observations))
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(payload))
        } catch {
            fail("result_encoding_failed")
        }
    }

    private static func fail(_ code: String) -> Never {
        FileHandle.standardError.write(Data("visual_ocr_error:\(code)\n".utf8))
        exit(1)
    }

    private static func safeErrorDomain(_ domain: String) -> String {
        let isSafeTypeName = domain.range(
            of: "^[A-Za-z][A-Za-z0-9_.-]{0,63}$", options: .regularExpression) != nil
        return isSafeTypeName ? domain : "other"
    }

    private static func wechatSearchFallback(_ image: CGImage) -> WeChatFallbackResult {
        // Vision's normalized ROI uses a bottom-left origin. Both overlapping ROIs
        // cover the allowed header band, with a small margin for the label bounds.
        // Convert ROI-relative boxes back to the full screenshot before comparing.
        let regionsOfInterest = [
            CGRect(x: 0, y: 0.45, width: 0.76, height: 0.55),
            CGRect(x: 0, y: 0.48, width: 0.72, height: 0.52),
        ]
        let passes = regionsOfInterest.map {
            OCRPass(observations: recognizedTextRegions(
                image, region: $0, languages: ["en-US"],
                usesLanguageCorrection: false, automaticallyDetectsLanguage: false))
        }
        return WeChatFallbackResult(imageWidth: image.width, imageHeight: image.height, passes: passes)
    }

    private static func wechatSearchDiagnostic(_ image: CGImage) -> WeChatSearchDiagnostic {
        let regionsOfInterest = [
            CGRect(x: 0, y: 0.45, width: 0.76, height: 0.55),
            CGRect(x: 0, y: 0.48, width: 0.72, height: 0.52),
        ]
        return WeChatSearchDiagnostic(
            imageWidth: image.width,
            imageHeight: image.height,
            fullFrame: OCRPass(observations: recognizedTextRegions(
                image, region: nil, languages: ["zh-Hant", "en-US"],
                usesLanguageCorrection: true, automaticallyDetectsLanguage: true)),
            roi1: OCRPass(observations: recognizedTextRegions(
                image, region: regionsOfInterest[0], languages: ["en-US"],
                usesLanguageCorrection: false, automaticallyDetectsLanguage: false)),
            roi2: OCRPass(observations: recognizedTextRegions(
                image, region: regionsOfInterest[1], languages: ["en-US"],
                usesLanguageCorrection: false, automaticallyDetectsLanguage: false)),
            imageQuality: imageQualityDiagnostic(image)
        )
    }

    private static func recognizedTextRegions(_ image: CGImage, region: CGRect?,
                                              languages: [String], usesLanguageCorrection: Bool,
                                              automaticallyDetectsLanguage: Bool) -> [TextRegion] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = usesLanguageCorrection
        request.automaticallyDetectsLanguage = automaticallyDetectsLanguage
        if let region {
            request.regionOfInterest = region
        }
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            let visionError = error as NSError
            fail("recognition_failed:\(safeErrorDomain(visionError.domain)):\(visionError.code)")
        }

        return (request.results ?? []).prefix(500).compactMap { observation -> TextRegion? in
            guard let candidate = observation.topCandidates(1).first,
                  !candidate.string.isEmpty else { return nil }
            guard candidate.confidence.isFinite else {
                fail("invalid_observation")
            }
            let observationRect = observation.boundingBox
            guard observationRect.minX.isFinite, observationRect.minY.isFinite,
                  observationRect.width.isFinite, observationRect.height.isFinite,
                  observationRect.minX >= 0, observationRect.minY >= 0,
                  observationRect.width > 0, observationRect.height > 0,
                  observationRect.maxX <= 1, observationRect.maxY <= 1 else { return nil }
            let x: Double
            let y: Double
            let width: Double
            let height: Double
            if let region {
                let rect = VNImageRectForNormalizedRectUsingRegionOfInterest(
                    observationRect, image.width, image.height, region)
                x = Double(rect.minX) / Double(image.width)
                y = 1 - Double(rect.maxY) / Double(image.height)
                width = Double(rect.width) / Double(image.width)
                height = Double(rect.height) / Double(image.height)
            } else {
                // Match the primary full-frame OCR path directly to avoid pixel-rounding drift.
                x = Double(observationRect.minX)
                y = Double(1 - observationRect.maxY)
                width = Double(observationRect.width)
                height = Double(observationRect.height)
            }
            guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
                  x >= 0, y >= 0, width > 0, height > 0,
                  x + width <= 1, y + height <= 1 else { return nil }
            return TextRegion(
                text: String(candidate.string.prefix(300)), confidence: candidate.confidence,
                x: x, y: y, width: width, height: height)
        }
    }

    private static func imageQualityDiagnostic(_ image: CGImage) -> ImageQualityDiagnostic {
        guard let pixels = grayscaleCrop(image, x: 0, y: 0, width: 1, height: 1), !pixels.isEmpty else {
            return ImageQualityDiagnostic(status: "unavailable", brightnessBucket: "unavailable",
                                          contrastBucket: "unavailable", clippingBucket: "unavailable")
        }

        let stride = max(1, (pixels.count + 4095) / 4096)
        var count = 0
        var sum = 0.0
        var squaredSum = 0.0
        var clipped = 0
        for index in Swift.stride(from: 0, to: pixels.count, by: stride) {
            let value = Double(pixels[index])
            count += 1
            sum += value
            squaredSum += value * value
            if value <= 8 || value >= 247 { clipped += 1 }
        }
        guard count > 0 else {
            return ImageQualityDiagnostic(status: "unavailable", brightnessBucket: "unavailable",
                                          contrastBucket: "unavailable", clippingBucket: "unavailable")
        }

        let mean = sum / Double(count)
        let deviation = sqrt(max(0, squaredSum / Double(count) - mean * mean))
        let clippingPercent = Double(clipped) * 100 / Double(count)
        let brightness = mean < 45 ? "dark" : (mean > 210 ? "bright" : "balanced")
        let contrast = deviation < 22 ? "low" : (deviation < 55 ? "moderate" : "high")
        let clipping = clippingPercent < 2 ? "low" : (clippingPercent < 10 ? "moderate" : "high")
        return ImageQualityDiagnostic(status: "ok", brightnessBucket: brightness,
                                      contrastBucket: contrast, clippingBucket: clipping)
    }

    private static func grayscaleCrop(_ image: CGImage, x: Double, y: Double,
                                      width: Double, height: Double) -> [UInt8]? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              x >= 0, y >= 0, width > 0, height > 0, x + width <= 1, y + height <= 1 else {
            return nil
        }
        let left = max(0, Int(floor(x * Double(image.width))))
        let top = max(0, Int(floor(y * Double(image.height))))
        let right = min(image.width, Int(ceil((x + width) * Double(image.width))))
        let bottom = min(image.height, Int(ceil((y + height) * Double(image.height))))
        guard right > left, bottom > top,
              image.width <= 16_384, image.height <= 16_384,
              image.width * image.height <= 40_000_000 else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let rendered = pixels.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(data: storage.baseAddress,
                                          width: image.width,
                                          height: image.height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: image.width,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                return false
            }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0,
                                           width: image.width, height: image.height))
            return true
        }
        guard rendered else { return nil }

        var crop: [UInt8] = []
        crop.reserveCapacity((right - left) * (bottom - top))
        // The bitmap context's byte rows follow CGImage's top-left pixel coordinate space.
        for row in top..<bottom {
            let start = row * image.width + left
            crop.append(contentsOf: pixels[start..<(start + right - left)])
        }
        return crop
    }
}
