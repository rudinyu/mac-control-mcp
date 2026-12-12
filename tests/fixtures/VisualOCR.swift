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

private struct SearchCandidateSummary: Encodable {
    let status: String
    let candidateCount: Int
    let confidenceBucket: String

    enum CodingKeys: String, CodingKey {
        case status
        case candidateCount = "candidate_count"
        case confidenceBucket = "confidence_bucket"
    }
}

private struct WeChatROIDiagnostic: Encodable {
    let english: SearchCandidateSummary
    let traditionalChinese: SearchCandidateSummary
    let simplifiedChinese: SearchCandidateSummary

    enum CodingKeys: String, CodingKey {
        case english
        case traditionalChinese = "traditional_chinese"
        case simplifiedChinese = "simplified_chinese"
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
    let roi1: WeChatROIDiagnostic
    let roi2: WeChatROIDiagnostic
    let imageQuality: ImageQualityDiagnostic

    enum CodingKeys: String, CodingKey {
        case imageWidth = "image_width"
        case imageHeight = "image_height"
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
        var passes: [OCRPass] = []
        for region in regionsOfInterest {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = false
            request.automaticallyDetectsLanguage = false
            request.regionOfInterest = region
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
            } catch {
                let visionError = error as NSError
                fail("recognition_failed:\(safeErrorDomain(visionError.domain)):\(visionError.code)")
            }
            let observations = (request.results ?? []).prefix(500).compactMap { observation -> TextRegion? in
                guard let candidate = observation.topCandidates(1).first,
                      !candidate.string.isEmpty else { return nil }
                let roiRect = observation.boundingBox
                guard roiRect.minX.isFinite, roiRect.minY.isFinite,
                      roiRect.width.isFinite, roiRect.height.isFinite,
                      roiRect.minX >= 0, roiRect.minY >= 0,
                      roiRect.width > 0, roiRect.height > 0,
                      roiRect.maxX <= 1, roiRect.maxY <= 1 else { return nil }
                let rect = VNImageRectForNormalizedRectUsingRegionOfInterest(
                    roiRect, image.width, image.height, region)
                let x = Double(rect.minX) / Double(image.width)
                let y = 1 - Double(rect.maxY) / Double(image.height)
                let width = Double(rect.width) / Double(image.width)
                let height = Double(rect.height) / Double(image.height)
                guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
                      x >= 0, y >= 0, width > 0, height > 0,
                      x + width <= 1, y + height <= 1 else { return nil }
                return TextRegion(
                    text: String(candidate.string.prefix(300)),
                    confidence: candidate.confidence,
                    x: x,
                    y: y,
                    width: width,
                    height: height
                )
            }
            passes.append(OCRPass(observations: Array(observations)))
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
            roi1: wechatROIDiagnostic(image, region: regionsOfInterest[0]),
            roi2: wechatROIDiagnostic(image, region: regionsOfInterest[1]),
            imageQuality: imageQualityDiagnostic(image)
        )
    }

    private static func wechatROIDiagnostic(_ image: CGImage, region: CGRect) -> WeChatROIDiagnostic {
        WeChatROIDiagnostic(
            english: searchCandidateSummary(image, region: region,
                                             languages: ["en-US"], terms: ["search"]),
            traditionalChinese: searchCandidateSummary(image, region: region,
                                                        languages: ["zh-Hant"], terms: ["搜尋"]),
            simplifiedChinese: searchCandidateSummary(image, region: region,
                                                       languages: ["zh-Hans"], terms: ["搜索", "搜寻"])
        )
    }

    private static func searchCandidateSummary(_ image: CGImage, region: CGRect,
                                               languages: [String], terms: [String]) -> SearchCandidateSummary {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        request.regionOfInterest = region
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            return SearchCandidateSummary(status: "unavailable", candidateCount: -1,
                                          confidenceBucket: "unavailable")
        }

        var matchedCount = 0
        var highestConfidence: Float = 0
        for observation in (request.results ?? []).prefix(500) {
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence.isFinite,
                  candidate.confidence >= 0, candidate.confidence <= 1 else {
                continue
            }
            let normalized = candidate.string
                .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard terms.contains(where: { normalized.contains($0) }) else { continue }
            matchedCount += 1
            highestConfidence = max(highestConfidence, candidate.confidence)
        }

        let confidenceBucket: String
        if matchedCount == 0 {
            confidenceBucket = "none"
        } else if highestConfidence >= 0.8 {
            confidenceBucket = "high"
        } else if highestConfidence >= 0.5 {
            confidenceBucket = "medium"
        } else {
            confidenceBucket = "low"
        }
        return SearchCandidateSummary(status: "ok", candidateCount: matchedCount,
                                      confidenceBucket: confidenceBucket)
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
