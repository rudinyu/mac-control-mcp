import Foundation

@main
struct TextSelectionTests {
    static func main() throws {
        try resolvesTraditionalChineseWithContext()
        try rejectsAmbiguousAndOverlappingMatches()
        try reportsNotFoundAndContextMismatchSeparately()
        try returnsSelectionAndInsertionPointsInUTF16()
        try matchesCombiningSequencesLiterally()
        try rejectsRangesInsideComposedCharacters()
        try rejectsStaleTextWithoutEchoingContent()
        try refusesOverlongAndExcessiveWorkRequests()
        print("TextSelectionTests passed (8 cases)")
    }

    private static func resolvesTraditionalChineseWithContext() throws {
        let range = try TextSelectionResolver.resolve(
            in: "草稿：第一句。請保留。第二句。",
            matching: "第二句",
            prefix: "請保留。"
        )
        expect(range == NSRange(location: 11, length: 3), "Traditional Chinese range should use UTF-16 offsets")

        let suffixRange = try TextSelectionResolver.resolve(
            in: "one target; target end",
            matching: "target",
            suffix: " end"
        )
        expect(suffixRange == NSRange(location: 12, length: 6), "suffix context should identify the exact second occurrence")
    }

    private static func rejectsAmbiguousAndOverlappingMatches() throws {
        try expectFailure(.ambiguous) {
            try TextSelectionResolver.resolve(in: "go go", matching: "go")
        }
        try expectFailure(.ambiguous) {
            try TextSelectionResolver.resolve(in: "aaaa", matching: "aa")
        }
        try expectFailure(.ambiguous) {
            try TextSelectionResolver.resolve(in: "same: same:", matching: "same", suffix: ":")
        }
    }

    private static func reportsNotFoundAndContextMismatchSeparately() throws {
        try expectFailure(.notFound) {
            try TextSelectionResolver.resolve(in: "草稿", matching: "不存在")
        }
        try expectFailure(.emptyTarget) {
            try TextSelectionResolver.resolve(in: "草稿", matching: "")
        }
        try expectFailure(.contextMismatch) {
            try TextSelectionResolver.resolve(in: "before draft after", matching: "draft", prefix: "other ")
        }
        try expectFailure(.contextMismatch) {
            try TextSelectionResolver.resolve(in: "before draft after", matching: "draft", suffix: "else")
        }
    }

    private static func returnsSelectionAndInsertionPointsInUTF16() throws {
        let source = "🙂漢字"
        let selection = try TextSelectionResolver.resolve(in: source, matching: "字")
        let before = try TextSelectionResolver.resolve(in: source, matching: "字", placement: .before)
        let after = try TextSelectionResolver.resolve(in: source, matching: "字", placement: .after)
        expect(selection == NSRange(location: 3, length: 1), "supplementary characters before a match count as two UTF-16 units")
        expect(before == NSRange(location: 3, length: 0), "before placement should be a zero-length range")
        expect(after == NSRange(location: 4, length: 0), "after placement should follow the match")

        let emoji = try TextSelectionResolver.resolve(in: "A🙂B", matching: "🙂")
        expect(emoji == NSRange(location: 1, length: 2), "emoji selection should cover both UTF-16 surrogate units")
    }

    private static func matchesCombiningSequencesLiterally() throws {
        let decomposed = "e\u{0301} and e\u{0301}"
        let range = try TextSelectionResolver.resolve(
            in: decomposed,
            matching: "e\u{0301}",
            prefix: "and "
        )
        expect(range == NSRange(location: 7, length: 2), "decomposed accent should keep its UTF-16 location and length")

        try expectFailure(.notFound) {
            try TextSelectionResolver.resolve(in: decomposed, matching: "é")
        }
    }

    private static func rejectsRangesInsideComposedCharacters() throws {
        let decomposed = "e\u{0301}"
        try expectFailure(.invalidBoundary) {
            try TextSelectionResolver.resolve(in: decomposed, matching: "e")
        }

        let joinedEmoji = "👩🏽‍💻 end"
        let wholeEmoji = try TextSelectionResolver.resolve(in: joinedEmoji, matching: "👩🏽‍💻")
        expect(wholeEmoji == NSRange(location: 0, length: 7), "joined emoji should be selected as one composed sequence")
        try expectFailure(.invalidBoundary) {
            try TextSelectionResolver.resolve(in: joinedEmoji, matching: "👩🏽")
        }
    }

    private static func rejectsStaleTextWithoutEchoingContent() throws {
        let unchanged = try TextSelectionResolver.resolve(
            in: "private draft",
            matching: "draft",
            expectedFullText: "private draft"
        )
        expect(unchanged == NSRange(location: 8, length: 5), "an exact expected full-text snapshot should remain usable")

        try expectFailure(.staleText) {
            try TextSelectionResolver.resolve(
                in: "private draft 2",
                matching: "draft",
                expectedFullText: "private draft 1"
            )
        }

        do {
            _ = try TextSelectionResolver.resolve(in: "secret draft", matching: "absent")
            preconditionFailure("missing target should fail")
        } catch {
            let description = String(describing: error)
            expect(!description.contains("secret draft"), "error descriptions must not include source text")
            expect(!description.contains("absent"), "error descriptions must not include target text")
        }

        try expectFailure(.staleText) {
            try TextSelectionResolver.resolve(
                in: "café",
                matching: "café",
                expectedFullText: "cafe\u{0301}"
            )
        }
    }

    private static func refusesOverlongAndExcessiveWorkRequests() throws {
        try expectFailure(.textTooLong) {
            try TextSelectionResolver.resolve(
                in: String(repeating: "a", count: TextSelectionResolver.maxSourceUTF16Units + 1),
                matching: "a"
            )
        }
        try expectFailure(.textTooLong) {
            try TextSelectionResolver.resolve(
                in: "small",
                matching: String(repeating: "a", count: TextSelectionResolver.maxPatternUTF16Units + 1)
            )
        }
        try expectFailure(.textTooLong) {
            try TextSelectionResolver.resolve(
                in: "small",
                matching: "a",
                prefix: String(repeating: "p", count: TextSelectionResolver.maxPatternUTF16Units + 1)
            )
        }
        try expectFailure(.textTooLong) {
            try TextSelectionResolver.resolve(
                in: "small",
                matching: "a",
                expectedFullText: String(repeating: "e", count: TextSelectionResolver.maxSourceUTF16Units + 1)
            )
        }
        try expectFailure(.workLimitExceeded) {
            try TextSelectionResolver.resolve(
                in: String(repeating: "x", count: 20_000),
                matching: String(repeating: "y", count: 1_000)
            )
        }
    }

    private static func expectFailure(
        _ expected: TextSelectionResolver.ResolutionError,
        _ body: () throws -> NSRange
    ) throws {
        do {
            _ = try body()
            preconditionFailure("expected resolver error: \(expected)")
        } catch let error as TextSelectionResolver.ResolutionError {
            expect(error == expected, "expected \(expected), received \(error)")
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { preconditionFailure(message) }
    }
}
