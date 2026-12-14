import CoreGraphics
import Foundation

struct VisualRegionPixelDiffBounds: Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct VisualRegionPixelDiffRegion: Equatable {
    let changedPixelCount: Int
    let bounds: VisualRegionPixelDiffBounds
}

struct VisualRegionPixelDiff: Equatable {
    let changedPixelCount: Int
    let bounds: VisualRegionPixelDiffBounds?
    let regions: [VisualRegionPixelDiffRegion]
    let regionsTruncated: Bool
}

/// Produces bounded local fingerprints and pixel-diff summaries for screenshot ROIs.
/// Crop pixels stay in local memory; only digests and aggregate/region metadata leave.
enum VisualRegionPixelAdapter {
    private static let maximumChangedRegions = 64
    // A conservative ceiling for the run, label, and component arrays used by the
    // optional 8-connected component pass. The aggregate diff remains available if
    // this ceiling is reached; region details are then unavailable and marked truncated.
    private static let maximumRegionScratchBytes = 8 * 1024 * 1024
    private static let maximumRegionScratchEntries = 16_384

    private struct ChangedRun {
        let start: Int
        let end: Int
        let component: Int
    }

    private struct UnlabeledRun {
        let start: Int
        let end: Int
    }

    private struct ComponentSummary {
        var changedPixelCount: Int
        var minimumX: Int
        var minimumY: Int
        var maximumX: Int
        var maximumY: Int

        mutating func merge(_ other: ComponentSummary) {
            changedPixelCount += other.changedPixelCount
            minimumX = min(minimumX, other.minimumX)
            minimumY = min(minimumY, other.minimumY)
            maximumX = max(maximumX, other.maximumX)
            maximumY = max(maximumY, other.maximumY)
        }
    }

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

    /// Compares bounded RGBA8 buffers and returns aggregate and capped region metadata.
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
            return VisualRegionPixelDiff(changedPixelCount: 0, bounds: nil,
                                        regions: [], regionsTruncated: false)
        }
        let regionDetails = changedRegions(baseline: baseline, final: final,
                                           width: width, height: height,
                                           originX: originX, originY: originY)
        return VisualRegionPixelDiff(
            changedPixelCount: changedPixelCount,
            bounds: VisualRegionPixelDiffBounds(
                x: originX + minimumX,
                y: originY + minimumY,
                width: maximumX - minimumX + 1,
                height: maximumY - minimumY + 1),
            regions: regionDetails.regions,
            regionsTruncated: regionDetails.truncated)
    }

    /// Enumerates 8-connected changed-pixel components using row runs rather than
    /// per-pixel labels. Scratch arrays are bounded; if they would exceed the budget,
    /// no possibly incomplete component list is returned.
    private static func changedRegions(baseline: Data, final: Data,
                                       width: Int, height: Int,
                                       originX: Int, originY: Int)
        -> (regions: [VisualRegionPixelDiffRegion], truncated: Bool) {
        let bytesPerRow = width * 4
        var previousRuns: [ChangedRun] = []
        var previousComponents: [ComponentSummary] = []
        var selectedRegions: [VisualRegionPixelDiffRegion] = []
        var outputWasTruncated = false

        func pixelChanged(_ x: Int, _ y: Int) -> Bool {
            let offset = y * bytesPerRow + x * 4
            return baseline[offset] != final[offset]
                || baseline[offset + 1] != final[offset + 1]
                || baseline[offset + 2] != final[offset + 2]
                || baseline[offset + 3] != final[offset + 3]
        }

        func comesBefore(_ first: VisualRegionPixelDiffRegion,
                         _ second: VisualRegionPixelDiffRegion) -> Bool {
            if first.bounds.y != second.bounds.y { return first.bounds.y < second.bounds.y }
            if first.bounds.x != second.bounds.x { return first.bounds.x < second.bounds.x }
            if first.bounds.height != second.bounds.height {
                return first.bounds.height < second.bounds.height
            }
            return first.bounds.width < second.bounds.width
        }

        func consider(_ component: ComponentSummary) {
            let candidate = VisualRegionPixelDiffRegion(
                changedPixelCount: component.changedPixelCount,
                bounds: VisualRegionPixelDiffBounds(
                    x: originX + component.minimumX,
                    y: originY + component.minimumY,
                    width: component.maximumX - component.minimumX,
                    height: component.maximumY - component.minimumY))
            if selectedRegions.count < maximumChangedRegions {
                selectedRegions.append(candidate)
                return
            }
            outputWasTruncated = true
            guard let largestIndex = selectedRegions.indices.max(by: {
                comesBefore(selectedRegions[$0], selectedRegions[$1])
            }) else { return }
            if comesBefore(candidate, selectedRegions[largestIndex]) {
                selectedRegions[largestIndex] = candidate
            }
        }

        for y in 0..<height {
            let runBudget = maximumRegionScratchEntries - previousComponents.count
            guard runBudget >= 0 else { return ([], true) }
            var currentRuns: [UnlabeledRun] = []
            var x = 0
            while x < width {
                while x < width && !pixelChanged(x, y) { x += 1 }
                guard x < width else { break }
                let start = x
                while x < width && pixelChanged(x, y) { x += 1 }
                guard currentRuns.count < runBudget else { return ([], true) }
                currentRuns.append(UnlabeledRun(start: start, end: x))
            }

            if currentRuns.isEmpty {
                for component in previousComponents { consider(component) }
                previousComponents.removeAll(keepingCapacity: true)
                previousRuns.removeAll(keepingCapacity: true)
                continue
            }

            let oldComponentCount = previousComponents.count
            let nodeCount = oldComponentCount + currentRuns.count
            guard nodeCount <= maximumRegionScratchEntries,
                  nodeCount <= maximumRegionScratchBytes / 512 else { return ([], true) }
            var parents = Array(0..<nodeCount)
            var summaries = previousComponents
            summaries.reserveCapacity(nodeCount)
            for run in currentRuns {
                summaries.append(ComponentSummary(changedPixelCount: run.end - run.start,
                                                  minimumX: run.start, minimumY: y,
                                                  maximumX: run.end, maximumY: y + 1))
            }
            var touchedOldComponents = Array(repeating: false, count: oldComponentCount)

            var firstPotentialPreviousRun = 0
            for (currentIndex, current) in currentRuns.enumerated() {
                let currentNode = oldComponentCount + currentIndex
                while firstPotentialPreviousRun < previousRuns.count,
                      previousRuns[firstPotentialPreviousRun].end < current.start {
                    firstPotentialPreviousRun += 1
                }
                var previousIndex = firstPotentialPreviousRun
                while previousIndex < previousRuns.count,
                      previousRuns[previousIndex].start <= current.end {
                    let oldComponent = previousRuns[previousIndex].component
                    // Half-open runs are 8-neighbors when their x intervals overlap
                    // or touch at one pixel across adjacent rows.
                    if previousRuns[previousIndex].end >= current.start {
                        touchedOldComponents[oldComponent] = true
                        union(currentNode, oldComponent, parents: &parents, summaries: &summaries)
                    }
                    previousIndex += 1
                }
            }

            for oldIndex in 0..<oldComponentCount where !touchedOldComponents[oldIndex] {
                consider(previousComponents[oldIndex])
            }

            var rootToComponent = Array(repeating: -1, count: nodeCount)
            var nextComponents: [ComponentSummary] = []
            nextComponents.reserveCapacity(currentRuns.count)
            var nextRuns: [ChangedRun] = []
            nextRuns.reserveCapacity(currentRuns.count)
            for (currentIndex, run) in currentRuns.enumerated() {
                let root = findRoot(oldComponentCount + currentIndex, parents: &parents)
                var componentIndex = rootToComponent[root]
                if componentIndex == -1 {
                    componentIndex = nextComponents.count
                    rootToComponent[root] = componentIndex
                    nextComponents.append(summaries[root])
                }
                nextRuns.append(ChangedRun(start: run.start, end: run.end,
                                           component: componentIndex))
            }
            previousComponents = nextComponents
            previousRuns = nextRuns
        }

        for component in previousComponents { consider(component) }
        selectedRegions.sort(by: comesBefore)
        return (selectedRegions, outputWasTruncated)
    }

    private static func findRoot(_ index: Int, parents: inout [Int]) -> Int {
        var root = index
        while parents[root] != root { root = parents[root] }
        var current = index
        while parents[current] != current {
            let next = parents[current]
            parents[current] = root
            current = next
        }
        return root
    }

    private static func union(_ first: Int, _ second: Int,
                              parents: inout [Int], summaries: inout [ComponentSummary]) {
        var firstRoot = findRoot(first, parents: &parents)
        var secondRoot = findRoot(second, parents: &parents)
        guard firstRoot != secondRoot else { return }
        if secondRoot < firstRoot { swap(&firstRoot, &secondRoot) }
        parents[secondRoot] = firstRoot
        summaries[firstRoot].merge(summaries[secondRoot])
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
