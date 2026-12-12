import AppKit
import CoreGraphics
import Foundation

@main
private enum VisualRegionPixelAdapterTests {
    static func main() {
        let region = (x: 4, y: 5, width: 6, height: 7)
        let first = image(background: [255, 255, 255], region: [255, 0, 0], rect: region)
        let outsideChanged = image(background: [0, 0, 0], region: [255, 0, 0], rect: region)
        let insideChanged = image(background: [255, 255, 255], region: [0, 0, 255], rect: region)

        let baseline = VisualRegionPixelAdapter.fingerprint(image: first, x: region.x, y: region.y,
                                                            width: region.width, height: region.height)
        let sameRegion = VisualRegionPixelAdapter.fingerprint(image: outsideChanged, x: region.x, y: region.y,
                                                              width: region.width, height: region.height)
        let changedRegion = VisualRegionPixelAdapter.fingerprint(image: insideChanged, x: region.x, y: region.y,
                                                                 width: region.width, height: region.height)
        precondition(baseline != nil && baseline == sameRegion,
                     "pixels outside the requested rectangle must not affect its fingerprint")
        precondition(baseline != changedRegion,
                     "changing pixels inside the requested rectangle must change its fingerprint")
        precondition(VisualRegionPixelAdapter.fingerprint(image: first, x: -1, y: 0, width: 1, height: 1) == nil)
        precondition(VisualRegionPixelAdapter.fingerprint(image: first, x: 15, y: 15, width: 2, height: 2) == nil)
        testTopLeftPixelRows()
        testFractionalWindowEdgesRemainInScope()
        let deadline = ComputerUseWaitDeadline(uptimeNanoseconds: 100)
        precondition(deadline.remainingNanoseconds(at: 99) == 1)
        do {
            try deadline.check(at: 99)
        } catch {
            preconditionFailure("a time before the deadline must remain valid")
        }
        for now: UInt64 in [100, 101] {
            do {
                try deadline.check(at: now)
                preconditionFailure("the deadline boundary must fail without issuing a token")
            } catch let failure as ToolFailure {
                precondition(failure.kind == .timeout)
            } catch {
                preconditionFailure("the deadline must report the timeout failure kind")
            }
        }
        print("Visual region pixel adapter tests passed")
    }

    private static func testTopLeftPixelRows() {
        let original = image(background: [0, 0, 255], region: [255, 0, 0], rect: (0, 0, 16, 8))
        let changedTop = image(background: [0, 0, 255], region: [0, 255, 0], rect: (0, 0, 16, 8))
        let changedBottom = image(background: [255, 255, 0], region: [255, 0, 0], rect: (0, 0, 16, 8))
        let originalTop = fingerprint(original, y: 0)
        let originalBottom = fingerprint(original, y: 12)
        precondition(originalTop != originalBottom, "the synthetic top and bottom bands must differ")
        precondition(originalTop != fingerprint(changedTop, y: 0),
                     "top-left y=0 must observe changes in the screenshot's top band")
        precondition(originalTop == fingerprint(changedBottom, y: 0),
                     "bottom-band changes must not affect a top-left y=0 crop")
        precondition(originalBottom == fingerprint(changedTop, y: 12),
                     "top-band changes must not affect the lower pixel rows")
        precondition(originalBottom != fingerprint(changedBottom, y: 12),
                     "a lower y coordinate must observe changes in the screenshot's bottom band")
    }

    private static func testFractionalWindowEdgesRemainInScope() {
        let windowFrame = CGRect(x: -1920, y: 41.125, width: 131.001, height: 80.003)
        guard let regionFrame = VisualRegionPixelAdapter.windowRegionFrame(
            x: 43, y: 22, width: 88, height: 58,
            imageWidth: 131, imageHeight: 80, windowFrame: windowFrame) else {
            preconditionFailure("a valid pixel ROI touching the right and bottom edges must map")
        }
        precondition(regionFrame.minX >= windowFrame.minX && regionFrame.minY >= windowFrame.minY)
        precondition(regionFrame.maxX <= windowFrame.maxX,
                     "rounding must not put a right-edge region outside the window")
        precondition(regionFrame.maxY <= windowFrame.maxY,
                     "rounding must not put a bottom-edge region outside the window")

        let scope = VisualRegionScope(
            window: .init(pid: 23, processStartSeconds: 1, processStartMicroseconds: 0, windowID: 7),
            windowFrame: windowFrame, regionFrame: regionFrame)
        let pixelFingerprint = VisualRegionFingerprint.rgba8Pixels(Data([0, 0, 0, 255]), width: 1, height: 1)!
        let metadataFingerprint = VisualRegionFingerprint.metadataItems([])!
        var engine = VisualRegionStabilityEngine(expectedScope: scope, startedAtNanoseconds: 100)
        let decision = engine.observe(
            VisualRegionObservation(scope: scope, pixelFingerprint: pixelFingerprint,
                                    metadataFingerprint: metadataFingerprint, isComplete: true,
                                    capturedAtNanoseconds: 100),
            conditionSatisfied: true, nowNanoseconds: 100)
        guard case .waiting = decision.status else {
            preconditionFailure("the valid fractional-frame ROI must not be rejected as an invalid scope")
        }
    }

    private static func fingerprint(_ image: CGImage, y: Int) -> String? {
        VisualRegionPixelAdapter.fingerprint(image: image, x: 2, y: y, width: 5, height: 4)
    }

    private static func image(background: [UInt8], region: [UInt8],
                              rect: (x: Int, y: Int, width: Int, height: Int)) -> CGImage {
        let width = 16
        let height = 16
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let inside = column >= rect.x && column < rect.x + rect.width
                    && row >= rect.y && row < rect.y + rect.height
                let color = inside ? region : background
                pixels.append(contentsOf: color)
                pixels.append(255)
            }
        }
        let data = Data(pixels) as CFData
        let provider = CGDataProvider(data: data)!
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                      | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)!
    }
}
