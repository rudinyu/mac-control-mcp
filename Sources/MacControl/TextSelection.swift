import Foundation

/// Resolves one exact text occurrence to a macOS-compatible UTF-16 range.
///
/// Matching is literal at the UTF-16 code-unit level. Prefix and suffix, when
/// supplied, must appear immediately around the target. The resolver rejects
/// ranges that would split a composed character sequence.
enum TextSelectionResolver {
    // Keep matching bounded even when AX exposes a very large field value.
    static let maxSourceUTF16Units = 100_000
    static let maxPatternUTF16Units = 2_000
    static let maxComparisonWorkUnits = 10_000_000

    enum Placement {
        case select
        case before
        case after
    }

    /// Errors intentionally contain no source text, target text, or context.
    enum ResolutionError: Error, Equatable {
        case emptyTarget
        case notFound
        case contextMismatch
        case ambiguous
        case staleText
        case invalidBoundary
        case textTooLong
        case workLimitExceeded
    }

    /// Finds a unique exact occurrence and returns its selection or insertion range.
    ///
    /// `expectedFullText` performs a literal UTF-16 comparison before matching,
    /// so callers can reject a field that changed since it was observed.
    static func resolve(
        in text: String,
        matching target: String,
        prefix: String? = nil,
        suffix: String? = nil,
        placement: Placement = .select,
        expectedFullText: String? = nil
    ) throws -> NSRange {
        let sourceLength = text.utf16.count
        let targetLength = target.utf16.count
        let prefixLength = prefix?.utf16.count ?? 0
        let suffixLength = suffix?.utf16.count ?? 0
        let expectedLength = expectedFullText?.utf16.count ?? 0

        guard sourceLength <= maxSourceUTF16Units,
              expectedLength <= maxSourceUTF16Units,
              targetLength <= maxPatternUTF16Units,
              prefixLength <= maxPatternUTF16Units,
              suffixLength <= maxPatternUTF16Units else {
            throw ResolutionError.textTooLong
        }
        guard targetLength > 0 else { throw ResolutionError.emptyTarget }
        guard sourceLength >= targetLength else { throw ResolutionError.notFound }

        // Each candidate can compare the target, prefix, and suffix in full. Refuse the
        // worst case before allocating UTF-16 buffers or scanning an unbounded number of
        // candidates; the scan below never does more comparisons than this estimate.
        let candidateCount = sourceLength - targetLength + 1
        let comparisonWidth = targetLength + prefixLength + suffixLength
        guard comparisonWidth > 0,
              candidateCount <= maxComparisonWorkUnits / comparisonWidth else {
            throw ResolutionError.workLimitExceeded
        }

        if let expectedFullText {
            guard text.utf16.elementsEqual(expectedFullText.utf16) else {
                throw ResolutionError.staleText
            }
        }

        let sourceUnits = Array(text.utf16)
        let targetUnits = Array(target.utf16)
        let prefixUnits = Array((prefix ?? "").utf16)
        let suffixUnits = Array((suffix ?? "").utf16)
        let lastStart = sourceUnits.count - targetUnits.count
        var foundTarget = false
        var foundContext = false
        var validMatchCount = 0
        var uniqueLocation: Int?

        // Calculate grapheme boundaries once, rather than expanding every candidate range.
        var composedBoundaries = [Bool](repeating: false, count: sourceUnits.count + 1)
        composedBoundaries[0] = true
        var composedOffset = 0
        for character in text {
            composedOffset += character.utf16.count
            composedBoundaries[composedOffset] = true
        }

        // Advance by one code unit so overlapping exact matches are also counted.
        for location in 0...lastStart where contains(targetUnits, in: sourceUnits, at: location) {
            foundTarget = true
            let targetEnd = location + targetUnits.count
            guard has(prefixUnits, immediatelyBefore: location, in: sourceUnits),
                  has(suffixUnits, immediatelyAfter: targetEnd, in: sourceUnits) else {
                continue
            }
            foundContext = true
            guard composedBoundaries[location], composedBoundaries[targetEnd] else { continue }
            validMatchCount += 1
            uniqueLocation = location
        }

        guard foundTarget else { throw ResolutionError.notFound }
        guard foundContext else { throw ResolutionError.contextMismatch }
        guard validMatchCount > 0, let location = uniqueLocation else {
            throw ResolutionError.invalidBoundary
        }
        guard validMatchCount == 1 else { throw ResolutionError.ambiguous }

        let targetEnd = location + targetUnits.count
        switch placement {
        case .select:
            return NSRange(location: location, length: targetUnits.count)
        case .before:
            return NSRange(location: location, length: 0)
        case .after:
            return NSRange(location: targetEnd, length: 0)
        }
    }

    private static func contains(_ needle: [UInt16], in haystack: [UInt16], at location: Int) -> Bool {
        guard !needle.isEmpty,
              location >= 0,
              location <= haystack.count - needle.count else {
            return false
        }

        for offset in needle.indices where haystack[location + offset] != needle[offset] {
            return false
        }
        return true
    }

    private static func has(_ context: [UInt16], immediatelyBefore location: Int, in text: [UInt16]) -> Bool {
        guard !context.isEmpty else { return true }
        guard context.count <= location else { return false }
        return contains(context, in: text, at: location - context.count)
    }

    private static func has(_ context: [UInt16], immediatelyAfter location: Int, in text: [UInt16]) -> Bool {
        guard !context.isEmpty else { return true }
        guard location <= text.count - context.count else { return false }
        return contains(context, in: text, at: location)
    }
}
