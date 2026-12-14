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
        testPixelDiffReturnsNullBoundsForUnchangedCrop()
        testPixelDiffCountsSeparatedPixelsInFullImageCoordinates()
        testPixelDiffUsesEightConnectedDeterministicRegions()
        testPixelDiffCapsRegionsInTopLeftOrder()
        testPixelDiffMarksScratchBudgetExhaustionWithoutLosingAggregate()
        testPixelDiffRejectsInvalidAndOverBudgetInputs()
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

    private static func testPixelDiffReturnsNullBoundsForUnchangedCrop() {
        let first = pixelImage(width: 9, height: 7) { _, _ in [12, 34, 56, 255] }
        let same = pixelImage(width: 9, height: 7) { _, _ in [12, 34, 56, 255] }
        guard let diff = VisualRegionPixelAdapter.pixelDiff(
            baseline: first, final: same, x: 3, y: 2, width: 4, height: 3) else {
            preconditionFailure("an identical in-bounds ROI must produce a diff summary")
        }
        precondition(diff.changedPixelCount == 0)
        precondition(diff.bounds == nil, "unchanged pixels must use null bounds")
        precondition(diff.regions.isEmpty && !diff.regionsTruncated,
                     "unchanged pixels must have an empty, complete region list")
    }

    private static func testPixelDiffCountsSeparatedPixelsInFullImageCoordinates() {
        let changedLocations: Set<Int> = [3 + 3 * 10, 7 + 3 * 10, 5 + 6 * 10]
        let baseline = pixelImage(width: 10, height: 8) { _, _ in [0, 0, 0, 255] }
        let final = pixelImage(width: 10, height: 8) { x, y in
            changedLocations.contains(x + y * 10) ? [255, 12, 90, 255] : [0, 0, 0, 255]
        }
        guard let diff = VisualRegionPixelAdapter.pixelDiff(
            baseline: baseline, final: final, x: 2, y: 2, width: 6, height: 5) else {
            preconditionFailure("a bounded crop with separated changes must produce a diff summary")
        }
        precondition(diff.changedPixelCount == 3,
                     "the exact count must not count unchanged pixels inside the bounding rectangle")
        precondition(diff.bounds == VisualRegionPixelDiffBounds(x: 3, y: 3, width: 5, height: 4),
                     "the half-open bounds must include the crop offset in full screenshot pixels")
        precondition(diff.regions == [
            VisualRegionPixelDiffRegion(changedPixelCount: 1,
                                        bounds: VisualRegionPixelDiffBounds(x: 3, y: 3, width: 1, height: 1)),
            VisualRegionPixelDiffRegion(changedPixelCount: 1,
                                        bounds: VisualRegionPixelDiffBounds(x: 7, y: 3, width: 1, height: 1)),
            VisualRegionPixelDiffRegion(changedPixelCount: 1,
                                        bounds: VisualRegionPixelDiffBounds(x: 5, y: 6, width: 1, height: 1))
        ], "separate components must be in deterministic top-to-bottom then left-to-right order")
        precondition(!diff.regionsTruncated)
        if let bounds = diff.bounds {
            precondition(bounds.x + bounds.width == 8 && bounds.y + bounds.height == 7,
                         "the rectangle's right and bottom edges are exclusive")
        }
    }

    private static func testPixelDiffUsesEightConnectedDeterministicRegions() {
        let width = 6
        let height = 4
        let baseline = rgbaBuffer(width: width, height: height, changed: [])
        let final = rgbaBuffer(width: width, height: height,
                               changed: [1 + 1 * width, 2 + 2 * width, 4 + 1 * width])
        guard let diff = VisualRegionPixelAdapter.rgba8Difference(
            baseline: baseline, final: final, width: width, height: height,
            originX: 10, originY: 20) else {
            preconditionFailure("valid synthetic buffers must produce region details")
        }
        precondition(diff.regions == [
            VisualRegionPixelDiffRegion(changedPixelCount: 2,
                                        bounds: VisualRegionPixelDiffBounds(x: 11, y: 21, width: 2, height: 2)),
            VisualRegionPixelDiffRegion(changedPixelCount: 1,
                                        bounds: VisualRegionPixelDiffBounds(x: 14, y: 21, width: 1, height: 1))
        ], "diagonally adjacent pixels share an 8-connected region; equal top rows sort by x")
        precondition(!diff.regionsTruncated)
    }

    private static func testPixelDiffCapsRegionsInTopLeftOrder() {
        let width = 260
        let changed = Set(stride(from: 0, to: width, by: 2))
        guard let diff = VisualRegionPixelAdapter.rgba8Difference(
            baseline: rgbaBuffer(width: width, height: 1, changed: []),
            final: rgbaBuffer(width: width, height: 1, changed: changed),
            width: width, height: 1) else {
            preconditionFailure("valid synthetic buffers must produce a capped region result")
        }
        precondition(diff.changedPixelCount == 130,
                     "the aggregate count remains exact when the returned region list is capped")
        precondition(diff.bounds == VisualRegionPixelDiffBounds(x: 0, y: 0, width: 259, height: 1))
        precondition(diff.regions.count == 64 && diff.regionsTruncated,
                     "the output must cap individual regions and signal omitted components")
        precondition(diff.regions.first?.bounds.x == 0 && diff.regions.last?.bounds.x == 126,
                     "the capped list must contain the first components in top-left order")
    }

    private static func testPixelDiffMarksScratchBudgetExhaustionWithoutLosingAggregate() {
        let width = 40_000
        let changed = Set(stride(from: 0, to: width, by: 2))
        guard let diff = VisualRegionPixelAdapter.rgba8Difference(
            baseline: rgbaBuffer(width: width, height: 1, changed: []),
            final: rgbaBuffer(width: width, height: 1, changed: changed),
            width: width, height: 1) else {
            preconditionFailure("the bounded region-detail pass must not fail the aggregate diff")
        }
        precondition(diff.changedPixelCount == width / 2)
        precondition(diff.bounds == VisualRegionPixelDiffBounds(x: 0, y: 0, width: width - 1, height: 1))
        precondition(diff.regions.isEmpty && diff.regionsTruncated,
                     "scratch exhaustion must omit incomplete details and mark them truncated")
    }

    private static func rgbaBuffer(width: Int, height: Int, changed: Set<Int>) -> Data {
        var bytes = Data(count: width * height * 4)
        for pixel in 0..<(width * height) {
            let value: UInt8 = changed.contains(pixel) ? 255 : 0
            let offset = pixel * 4
            bytes[offset] = value
            bytes[offset + 1] = value
            bytes[offset + 2] = value
            bytes[offset + 3] = 255
        }
        return bytes
    }

    private static func testPixelDiffRejectsInvalidAndOverBudgetInputs() {
        let onePixel = Data([0, 0, 0, 255])
        precondition(VisualRegionPixelAdapter.rgba8Difference(
            baseline: onePixel, final: onePixel, width: 1, height: 1,
            originX: Int.max, originY: 0) == nil,
            "bounds whose half-open endpoint overflows must be rejected")
        precondition(VisualRegionPixelAdapter.rgba8Difference(
            baseline: onePixel, final: onePixel, width: 1, height: 1,
            originX: 0, originY: -1) == nil,
            "negative full-image origins must be rejected")
        precondition(VisualRegionPixelAdapter.rgba8Difference(
            baseline: onePixel, final: onePixel, width: 4096, height: 2049) == nil,
            "the combined baseline and final RGBA8 buffers must stay within 64 MiB")

        let small = pixelImage(width: 2, height: 2) { _, _ in [0, 0, 0, 255] }
        let differentSize = pixelImage(width: 3, height: 2) { _, _ in [0, 0, 0, 255] }
        precondition(VisualRegionPixelAdapter.pixelDiff(
            baseline: small, final: differentSize, x: 0, y: 0, width: 1, height: 1) == nil,
            "different screenshot geometry must fail closed")
        precondition(VisualRegionPixelAdapter.pixelDiff(
            baseline: small, final: small, x: 2, y: 2, width: 1, height: 1) == nil,
            "a crop beyond the screenshot bounds must fail closed")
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
        pixelImage(width: 16, height: 16) { column, row in
            let inside = column >= rect.x && column < rect.x + rect.width
                && row >= rect.y && row < rect.y + rect.height
            return inside ? region + [255] : background + [255]
        }
    }

    private static func pixelImage(width: Int, height: Int,
                                   colorAt: (Int, Int) -> [UInt8]) -> CGImage {
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let color = colorAt(column, row)
                precondition(color.count == 4)
                pixels.append(contentsOf: color)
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
