import AppKit
import CoreGraphics
import Foundation

@main
private enum ComputerUseZoomTests {
    static func main() {
        testNativePixelMappingPreservesHalfOpenBounds()
        testInvalidRegionsFailClosed()
        testCropProducesExactPixelDimensions()
        testCropUsesImageTopLeftPixelOrigin()
        testAnthropicOutputIsBoundedAndKeepsAspectRatio()
        testCropOutputDoesNotExceedOriginalScreenshotDimensions()
        print("ComputerUseZoomTests: all checks passed")
    }

    private static func testNativePixelMappingPreservesHalfOpenBounds() {
        let fullResolution = ComputerUseZoom.nativePixelRect(
            x: 11, y: 13, width: 31, height: 27,
            coordinateWidth: 640, coordinateHeight: 480,
            imageWidth: 640, imageHeight: 480)
        precondition(fullResolution == ComputerUseZoom.PixelRect(x: 11, y: 13, width: 31, height: 27),
                     "full-resolution token coordinates map to the exact half-open native rectangle")

        let pointSpace = ComputerUseZoom.nativePixelRect(
            x: 639, y: 479, width: 1, height: 1,
            coordinateWidth: 640, coordinateHeight: 480,
            imageWidth: 1280, imageHeight: 960)
        precondition(pointSpace == ComputerUseZoom.PixelRect(x: 1278, y: 958, width: 2, height: 2),
                     "the final point-space pixel maps inside the native image")

        let fractionalBacking = ComputerUseZoom.nativePixelRect(
            x: 3, y: 4, width: 2, height: 3,
            coordinateWidth: 800, coordinateHeight: 600,
            imageWidth: 1601, imageHeight: 1201)
        precondition(fractionalBacking == ComputerUseZoom.PixelRect(x: 6, y: 8, width: 5, height: 7),
                     "point-space edges conservatively cover native pixels under rounded backing dimensions")
    }

    private static func testInvalidRegionsFailClosed() {
        let invalid = [
            (x: -1, y: 0, width: 1, height: 1),
            (x: 0, y: -1, width: 1, height: 1),
            (x: 0, y: 0, width: 0, height: 1),
            (x: 0, y: 0, width: 1, height: 0),
            (x: 640, y: 0, width: 1, height: 1),
            (x: 639, y: 0, width: 2, height: 1),
            (x: 0, y: 480, width: 1, height: 1),
            (x: 0, y: 479, width: 1, height: 2),
        ]
        for region in invalid {
            precondition(ComputerUseZoom.nativePixelRect(
                x: region.x, y: region.y, width: region.width, height: region.height,
                coordinateWidth: 640, coordinateHeight: 480,
                imageWidth: 1280, imageHeight: 960) == nil,
                "invalid region must be rejected")
        }
        precondition(ComputerUseZoom.nativePixelRect(
            x: 0, y: 0, width: 1, height: 1,
            coordinateWidth: 640, coordinateHeight: 480,
            imageWidth: Int.max, imageHeight: 1) == nil,
            "unbounded native dimensions must be rejected before pixel arithmetic")
    }

    private static func testCropProducesExactPixelDimensions() {
        guard let source = makeImage(width: 8, height: 6) else {
            preconditionFailure("synthetic source image must be created")
        }
        let crop = ComputerUseZoom.crop(source, to: .init(x: 2, y: 1, width: 4, height: 3))
        precondition(crop?.width == 4 && crop?.height == 3,
                     "crop dimensions must match the exact half-open rectangle")
        precondition(ComputerUseZoom.crop(source, to: .init(x: 7, y: 0, width: 2, height: 1)) == nil,
                     "out-of-image crops must be rejected")
    }

    private static func testCropUsesImageTopLeftPixelOrigin() {
        // Rows are stored top-to-bottom: red/green, then blue/yellow. These asymmetric
        // sentinels ensure region coordinates are not accidentally interpreted bottom-up.
        let rgba: [UInt8] = [
            255, 0, 0, 255,  0, 255, 0, 255,
            0, 0, 255, 255,  255, 255, 0, 255,
        ]
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let source = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: 8, space: colorSpace,
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false,
                                   intent: .defaultIntent),
              let topLeft = ComputerUseZoom.crop(source, to: .init(x: 0, y: 0, width: 1, height: 1)),
              let bottomRight = ComputerUseZoom.crop(source, to: .init(x: 1, y: 1, width: 1, height: 1)),
              let topLeftData = topLeft.dataProvider?.data as Data?,
              let bottomRightData = bottomRight.dataProvider?.data as Data? else {
            preconditionFailure("asymmetric synthetic pixels and exact crops must be created")
        }
        precondition(Array(topLeftData.prefix(4)) == [255, 0, 0, 255],
                     "the origin crop must select the source's top-left pixel")
        precondition(Array(bottomRightData.prefix(4)) == [255, 255, 0, 255],
                     "the final crop must select the source's bottom-right pixel")
    }

    private static func testAnthropicOutputIsBoundedAndKeepsAspectRatio() {
        guard let source = makeImage(width: 4_000, height: 3_000),
              let prepared = ComputerUseZoom.prepareAnthropicImage(
                source, maximumWidth: 2_576, maximumHeight: 2_576) else {
            preconditionFailure("synthetic crop must produce a bounded JPEG")
        }
        precondition(ComputerUseZoom.fitsAnthropicLimits(width: prepared.image.width,
                                                         height: prepared.image.height))
        precondition(prepared.jpeg.count <= ComputerUseZoom.maximumJPEGBytes)
        precondition(prepared.jpeg.starts(with: [0xff, 0xd8]), "output must be JPEG")
        let sourceRatio = Double(source.width) / Double(source.height)
        let resultRatio = Double(prepared.image.width) / Double(prepared.image.height)
        precondition(abs(sourceRatio - resultRatio) < 0.002,
                     "resizing must retain the crop aspect ratio")

        guard let tiny = makeImage(width: 17, height: 9),
              let unscaled = ComputerUseZoom.prepareAnthropicImage(
                tiny, maximumWidth: 640, maximumHeight: 480) else {
            preconditionFailure("a small crop should remain valid")
        }
        precondition(unscaled.image.width == 17 && unscaled.image.height == 9)
    }

    private static func testCropOutputDoesNotExceedOriginalScreenshotDimensions() {
        guard let crop = makeImage(width: 1_600, height: 900),
              let prepared = ComputerUseZoom.prepareAnthropicImage(
                crop, maximumWidth: 640, maximumHeight: 480) else {
            preconditionFailure("oversized crop must be bounded to the original screenshot dimensions")
        }
        precondition(prepared.image.width <= 640 && prepared.image.height <= 480,
                     "crop image must fit within the full screenshot token's dimensions")
        precondition(ComputerUseZoom.fitsAnthropicLimits(width: prepared.image.width,
                                                         height: prepared.image.height))
        let sourceRatio = Double(crop.width) / Double(crop.height)
        let resultRatio = Double(prepared.image.width) / Double(prepared.image.height)
        precondition(abs(sourceRatio - resultRatio) < 0.003,
                     "fitting to the original screenshot dimensions must preserve aspect ratio")
        precondition(prepared.image.width < crop.width && prepared.image.height < crop.height,
                     "oversized crop must only scale down")
    }

    private static func makeImage(width: Int, height: Int) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
