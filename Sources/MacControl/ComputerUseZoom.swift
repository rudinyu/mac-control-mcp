import AppKit
import CoreGraphics
import Foundation

/// Bounded pixel geometry and image preparation for the read-only computer-use zoom action.
enum ComputerUseZoom {
    struct PixelRect: Equatable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        var maxX: Int { x + width }
        var maxY: Int { y + height }
    }

    struct PreparedImage {
        let image: CGImage
        let jpeg: Data
    }

    static let maximumImageDimension = 16_384
    static let maximumImagePixels = 40_000_000
    static let maximumAnthropicDimension = 2_576
    static let maximumAnthropicVisualTokens = 4_784
    static let maximumJPEGBytes = 20 * 1_024 * 1_024

    /// Convert an exact half-open rectangle in the current screenshot coordinate space to the
    /// same window capture's native pixel space. `floor`/`ceil` include every native pixel touched
    /// by a point-space pixel when the screenshot was captured at one pixel per point.
    static func nativePixelRect(x: Int, y: Int, width: Int, height: Int,
                                coordinateWidth: Int, coordinateHeight: Int,
                                imageWidth: Int, imageHeight: Int) -> PixelRect? {
        guard x >= 0, y >= 0, width > 0, height > 0,
              coordinateWidth > 0, coordinateHeight > 0,
              imageWidth > 0, imageHeight > 0,
              x <= coordinateWidth, y <= coordinateHeight,
              width <= coordinateWidth - x, height <= coordinateHeight - y,
              imageWidth <= maximumImageDimension, imageHeight <= maximumImageDimension,
              imageWidth <= maximumImagePixels / imageHeight else { return nil }

        let scaleX = Double(imageWidth) / Double(coordinateWidth)
        let scaleY = Double(imageHeight) / Double(coordinateHeight)
        let left = Int(floor(Double(x) * scaleX))
        let top = Int(floor(Double(y) * scaleY))
        let right = Int(ceil(Double(x + width) * scaleX))
        let bottom = Int(ceil(Double(y + height) * scaleY))
        guard left >= 0, top >= 0, right > left, bottom > top,
              right <= imageWidth, bottom <= imageHeight else { return nil }
        return PixelRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    static func crop(_ image: CGImage, to rect: PixelRect) -> CGImage? {
        guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
              rect.x <= image.width, rect.y <= image.height,
              rect.width <= image.width - rect.x, rect.height <= image.height - rect.y,
              rect.width <= maximumImagePixels / rect.height else { return nil }
        let cropRect = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        guard let cropped = image.cropping(to: cropRect),
              cropped.width == rect.width, cropped.height == rect.height else { return nil }
        return cropped
    }

    static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0,
              width <= maximumImageDimension, height <= maximumImageDimension,
              width <= maximumImagePixels / height,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Scale a crop only as much as needed to satisfy the Anthropic image dimension and patch
    /// limits. Integer dimensions are chosen from one common scale so aspect ratio is preserved
    /// within one output pixel.
    static func prepareAnthropicImage(_ crop: CGImage, maximumWidth: Int,
                                     maximumHeight: Int) -> PreparedImage? {
        guard crop.width > 0, crop.height > 0,
              maximumWidth > 0, maximumHeight > 0,
              maximumWidth <= maximumImageDimension, maximumHeight <= maximumImageDimension,
              crop.width <= maximumImageDimension, crop.height <= maximumImageDimension,
              crop.width <= maximumImagePixels / crop.height else { return nil }

        let outputMaximumWidth = min(maximumWidth, maximumAnthropicDimension)
        let outputMaximumHeight = min(maximumHeight, maximumAnthropicDimension)
        if fitsOutputLimits(width: crop.width, height: crop.height,
                            maximumWidth: outputMaximumWidth, maximumHeight: outputMaximumHeight),
           let jpeg = NSBitmapImageRep(cgImage: crop).representation(
            using: .jpeg, properties: [.compressionFactor: 0.9]),
           !jpeg.isEmpty, jpeg.count <= maximumJPEGBytes {
            return PreparedImage(image: crop, jpeg: jpeg)
        }

        let limitScale = min(1.0, min(
            Double(outputMaximumWidth) / Double(crop.width),
            min(Double(outputMaximumHeight) / Double(crop.height),
                Double(maximumAnthropicDimension) / Double(max(crop.width, crop.height)))
        ))
        var low = 0.0
        var high = limitScale
        for _ in 0..<48 {
            let middle = (low + high) / 2
            let dimensions = scaledDimensions(crop.width, crop.height, scale: middle)
            if fitsOutputLimits(width: dimensions.width, height: dimensions.height,
                                maximumWidth: outputMaximumWidth, maximumHeight: outputMaximumHeight) {
                low = middle
            } else {
                high = middle
            }
        }
        var dimensions = scaledDimensions(crop.width, crop.height, scale: low)
        if dimensions.width == 0 || dimensions.height == 0 {
            dimensions = (1, 1)
        }
        guard fitsOutputLimits(width: dimensions.width, height: dimensions.height,
                               maximumWidth: outputMaximumWidth, maximumHeight: outputMaximumHeight),
              let image = dimensions.width == crop.width && dimensions.height == crop.height
                ? Optional(crop)
                : resize(crop, width: dimensions.width, height: dimensions.height),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(
                using: .jpeg, properties: [.compressionFactor: 0.9]),
              !jpeg.isEmpty, jpeg.count <= maximumJPEGBytes else { return nil }
        return PreparedImage(image: image, jpeg: jpeg)
    }

    private static func fitsOutputLimits(width: Int, height: Int,
                                         maximumWidth: Int, maximumHeight: Int) -> Bool {
        width <= maximumWidth && height <= maximumHeight
            && fitsAnthropicLimits(width: width, height: height)
    }

    static func fitsAnthropicLimits(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, max(width, height) <= maximumAnthropicDimension else { return false }
        let columns = (width + 27) / 28
        let rows = (height + 27) / 28
        return columns <= maximumAnthropicVisualTokens / rows
    }

    private static func scaledDimensions(_ width: Int, _ height: Int, scale: Double) -> (width: Int, height: Int) {
        (max(1, Int(floor(Double(width) * scale))), max(1, Int(floor(Double(height) * scale))))
    }
}
