import CoreGraphics
import Foundation

struct VisualRegionPixelDiffBounds: Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct VisualRegionPixelDiff: Equatable {
    let changedPixelCount: Int
    let bounds: VisualRegionPixelDiffBounds?
}

/// Produces a bounded fingerprint for a top-left pixel rectangle in a screenshot.
/// Only the digest leaves this adapter; crop pixels stay in local memory.
enum VisualRegionPixelAdapter {
    /// Maps an already bounds-checked top-left pixel rectangle into the selected window's
    /// Quartz frame. Pixel rectangles that touch image edges use the exact frame edge so
    /// floating-point scaling cannot put a valid ROI a fraction outside its window.
    static func windowRegionFrame(x: Int, y: Int, width: Int, height: Int,
                                  imageWidth: Int, imageHeight: Int,
                                  windowFrame: CGRect) -> CGRect? {
        guard x >= 0, y >= 0, width > 0, height > 0,
              imageWidth > 0, imageHeight > 0,
              x <= imageWidth, y <= imageHeight,
              width <= imageWidth - x, height <= imageHeight - y,
              windowFrame.origin.x.isFinite, windowFrame.origin.y.isFinite,
              windowFrame.width.isFinite, windowFrame.height.isFinite,
              windowFrame.width > 0, windowFrame.height > 0,
              windowFrame.maxX.isFinite, windowFrame.maxY.isFinite else { return nil }

        let left = x == 0 ? windowFrame.minX
            : windowFrame.minX + CGFloat(x) * windowFrame.width / CGFloat(imageWidth)
        let top = y == 0 ? windowFrame.minY
            : windowFrame.minY + CGFloat(y) * windowFrame.height / CGFloat(imageHeight)
        let requestedRight = x + width == imageWidth ? windowFrame.maxX
            : windowFrame.minX + CGFloat(x + width) * windowFrame.width / CGFloat(imageWidth)
        let requestedBottom = y + height == imageHeight ? windowFrame.maxY
            : windowFrame.minY + CGFloat(y + height) * windowFrame.height / CGFloat(imageHeight)
        guard [left, top, requestedRight, requestedBottom].allSatisfy(\.isFinite) else { return nil }

        let right = min(windowFrame.maxX, max(left, requestedRight))
        let bottom = min(windowFrame.maxY, max(top, requestedBottom))
        var regionWidth = right - left
        var regionHeight = bottom - top
        while left + regionWidth > windowFrame.maxX { regionWidth = regionWidth.nextDown }
        while top + regionHeight > windowFrame.maxY { regionHeight = regionHeight.nextDown }
        guard regionWidth > 0, regionHeight > 0 else { return nil }
        let regionFrame = CGRect(x: left, y: top, width: regionWidth, height: regionHeight)
        guard regionFrame.minX >= windowFrame.minX, regionFrame.minY >= windowFrame.minY,
              regionFrame.maxX <= windowFrame.maxX, regionFrame.maxY <= windowFrame.maxY else { return nil }
        return regionFrame
    }

    static func fingerprint(image: CGImage, x: Int, y: Int, width: Int, height: Int) -> String? {
        guard let pixels = rgba8Crop(image: image, x: x, y: y, width: width, height: height) else {
            return nil
        }
        return VisualRegionFingerprint.rgba8Pixels(pixels, width: width, height: height,
                                                   bytesPerRow: width * 4)
    }

    /// Compares two screenshot ROIs after rendering them to top-to-bottom RGBA8.
    /// The combined pair of pixel buffers is bounded by the existing 64 MiB input limit.
    static func pixelDiff(baseline: CGImage, final: CGImage,
                          x: Int, y: Int, width: Int, height: Int) -> VisualRegionPixelDiff? {
        guard baseline.width == final.width, baseline.height == final.height,
              let byteCount = rgba8ByteCount(width: width, height: height),
              byteCount <= VisualRegionFingerprint.maximumPixelInputBytes / 2,
              let baselinePixels = rgba8Crop(image: baseline, x: x, y: y, width: width, height: height),
              let finalPixels = rgba8Crop(image: final, x: x, y: y, width: width, height: height) else {
            return nil
        }
        return rgba8Difference(baseline: baselinePixels, final: finalPixels,
                               width: width, height: height, originX: x, originY: y)
    }

    /// Compares bounded RGBA8 buffers and returns only count and full-image pixel bounds.
    /// Bounds use a half-open rectangle: [x, x + width) × [y, y + height).
    static func rgba8Difference(baseline: Data, final: Data,
                                width: Int, height: Int,
                                originX: Int = 0, originY: Int = 0) -> VisualRegionPixelDiff? {
        guard let byteCount = rgba8ByteCount(width: width, height: height),
              byteCount <= VisualRegionFingerprint.maximumPixelInputBytes / 2,
              baseline.count == byteCount, final.count == byteCount,
              originX >= 0, originY >= 0,
              originX <= Int.max - width, originY <= Int.max - height else { return nil }

        var changedPixelCount = 0
        var minimumX = width
        var minimumY = height
        var maximumX = -1
        var maximumY = -1
        for localY in 0..<height {
            let rowOffset = localY * width * 4
            for localX in 0..<width {
                let offset = rowOffset + localX * 4
                if baseline[offset] != final[offset]
                    || baseline[offset + 1] != final[offset + 1]
                    || baseline[offset + 2] != final[offset + 2]
                    || baseline[offset + 3] != final[offset + 3] {
                    changedPixelCount += 1
                    minimumX = min(minimumX, localX)
                    minimumY = min(minimumY, localY)
                    maximumX = max(maximumX, localX)
                    maximumY = max(maximumY, localY)
                }
            }
        }

        guard changedPixelCount > 0 else {
            return VisualRegionPixelDiff(changedPixelCount: 0, bounds: nil)
        }
        return VisualRegionPixelDiff(
            changedPixelCount: changedPixelCount,
            bounds: VisualRegionPixelDiffBounds(
                x: originX + minimumX,
                y: originY + minimumY,
                width: maximumX - minimumX + 1,
                height: maximumY - minimumY + 1))
    }

    private static func rgba8Crop(image: CGImage, x: Int, y: Int,
                                  width: Int, height: Int) -> Data? {
        guard let byteCount = rgba8ByteCount(width: width, height: height),
              byteCount <= VisualRegionFingerprint.maximumPixelInputBytes,
              x >= 0, y >= 0,
              x <= image.width, y <= image.height,
              width <= image.width - x, height <= image.height - y,
              let crop = image.cropping(to: CGRect(x: x, y: y, width: width, height: height)),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let bytesPerRow = width * 4
        var pixels = Data(count: byteCount)
        let rendered = pixels.withUnsafeMutableBytes { storage -> Bool in
            guard let baseAddress = storage.baseAddress,
                  let context = CGContext(data: baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                            | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? pixels : nil
    }

    private static func rgba8ByteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0, width <= Int.max / 4 else { return nil }
        let bytesPerRow = width * 4
        guard height <= Int.max / bytesPerRow else { return nil }
        return bytesPerRow * height
    }
}
