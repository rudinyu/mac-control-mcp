import CoreGraphics
import Foundation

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
        guard x >= 0, y >= 0, width > 0, height > 0,
              x <= image.width, y <= image.height,
              width <= image.width - x, height <= image.height - y,
              width <= Int.max / 4 else { return nil }
        let bytesPerRow = width * 4
        guard height <= Int.max / bytesPerRow,
              bytesPerRow * height <= VisualRegionFingerprint.maximumPixelInputBytes,
              let crop = image.cropping(to: CGRect(x: x, y: y, width: width, height: height)),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        var pixels = Data(count: bytesPerRow * height)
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
        guard rendered else { return nil }
        return VisualRegionFingerprint.rgba8Pixels(pixels, width: width, height: height,
                                                   bytesPerRow: bytesPerRow)
    }
}
