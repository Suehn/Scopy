import XCTest
import ScopyKit

final class SearchMatchContextBuilderTests: XCTestCase {
    func testExactMatchShowsMultipleOccurrencesAndTwoDistantFragments() throws {
        let text = "needle" + String(repeating: " x", count: 45)
            + " needle " + String(repeating: "y ", count: 45) + "needle"

        let context = try XCTUnwrap(makeContext(query: "needle", mode: .exact, text: text))

        XCTAssertEqual(context.occurrenceCount, 3)
        XCTAssertFalse(context.occurrenceCountIsTruncated)
        XCTAssertEqual(context.fragments.count, 2)
        XCTAssertTrue(context.fragments.allSatisfy { !$0.highlightedRanges.isEmpty })
        XCTAssertTrue(context.fragments.flatMap(highlightedText).allSatisfy {
            $0.caseInsensitiveCompare("needle") == .orderedSame
        })
    }

    /// One row per evidence rule: what is highlighted, in the original spelling, from which source,
    /// and how many occurrences are counted.
    private struct EvidenceCase {
        let rule: String
        let query: String
        let mode: SearchMode
        let text: String
        var note: String?
        let highlights: [String]
        var count: Int?
        var sources: [SearchMatchSource]?
    }

    func testEvidenceHighlightsTheMatchInTheOriginalText() throws {
        let cases = [
            // Exact: the whole literal, case-insensitively, in the original spelling.
            EvidenceCase(rule: "punctuation", query: "Agents.md", mode: .exact, text: "prefix AGENTS.md suffix",
                         highlights: ["AGENTS.md"]),
            EvidenceCase(rule: "case variants", query: "alpha", mode: .exact, text: "Alpha alpha ALPHA",
                         highlights: ["Alpha", "alpha", "ALPHA"], count: 3),
            EvidenceCase(rule: "short CJK", query: "搜索", mode: .exact, text: "前文搜索结果后文", highlights: ["搜索"]),
            EvidenceCase(rule: "inside words", query: "ello", mode: .exact, text: "Hello, HELLO",
                         highlights: ["ello", "ELLO"], count: 2),
            EvidenceCase(rule: "inside a CJK run", query: "数学公式", mode: .exact, text: "学习数学公式推导",
                         highlights: ["数学公式"]),
            EvidenceCase(rule: "whitespace unhighlighted", query: "Alpha Beta", mode: .exact, text: "x alpha beta y",
                         note: "alpha", highlights: ["alpha", "beta"], count: 1, sources: [.content]),
            EvidenceCase(rule: "substring inside a larger word", query: "foo", mode: .exact,
                         text: "foobar comes first; standalone foo follows", highlights: ["foo", "foo"], count: 2),
            EvidenceCase(rule: "content and note", query: "foo", mode: .exact, text: "foobar holds the literal",
                         note: "standalone foo too", highlights: ["foo", "foo"], sources: [.content, .note]),
            EvidenceCase(rule: "note only", query: "needle", mode: .exact, text: "unrelated body",
                         note: "saved because the needle is explained here", highlights: ["needle"], sources: [.note]),
            EvidenceCase(rule: "short note only", query: "ab", mode: .exact, text: "unrelated body",
                         note: "ab exists only in the note", highlights: ["ab"], sources: [.note]),
            // Exact: Unicode boundaries map back to whole graphemes of the original text.
            EvidenceCase(rule: "İ lowercases one unit longer", query: "ZMIR", mode: .exact, text: "İstanbul İİ İzmir",
                         highlights: ["zmir"]),
            EvidenceCase(rule: "fullwidth not folded", query: "ABC", mode: .exact, text: "ＡＢＣ marker ABC",
                         highlights: ["ABC"], count: 1),
            EvidenceCase(rule: "Greek diacritic kept", query: "αλφα", mode: .exact, text: "άλφα marker αλφα",
                         highlights: ["αλφα"], count: 1),
            EvidenceCase(rule: "surrogate pairs before the match", query: "needle", mode: .exact,
                         text: String(repeating: "😀 数据，", count: 3_000) + "\r\nneedle。", highlights: ["needle"], count: 1),
            EvidenceCase(rule: "multi-byte scalars before the match", query: "数据", mode: .exact,
                         text: String(repeating: "é😀 ", count: 400) + "前文数据后文", highlights: ["数据"], count: 1),
            EvidenceCase(rule: "canonical equivalence", query: "CAFÉ", mode: .exact, text: "A cafe\u{301} nearby",
                         highlights: ["cafe\u{301}"]),
            EvidenceCase(rule: "short decomposed grapheme", query: "é", mode: .exact, text: "A cafe\u{301} nearby",
                         highlights: ["e\u{301}"]),
            // Fuzzy: the greedy witness, or the contiguous occurrence when it scores higher.
            EvidenceCase(rule: "greedy witness", query: "cmd", mode: .fuzzy, text: "create my document",
                         highlights: ["c", "m", "d"], count: 1),
            EvidenceCase(rule: "earliest greedy witness before a later literal", query: "cmd", mode: .fuzzy,
                         text: "create my document, then cmd", highlights: ["c", "m", "d"]),
            EvidenceCase(rule: "contiguous CJK outscores greedy", query: "原文错了嘛", mode: .fuzzyPlus,
                         text: "也就是你最开始回答的推导和原文有冲突？是原文错了嘛", highlights: ["原文错了嘛"]),
            EvidenceCase(rule: "contiguous ASCII outscores greedy", query: "abc", mode: .fuzzy, text: "ab_abc",
                         highlights: ["abc"]),
            EvidenceCase(rule: "contiguous occurrence in the note", query: "数学题", mode: .fuzzyPlus, text: "数",
                         note: "x数学题", highlights: ["数学题"], sources: [.note]),
            EvidenceCase(rule: "short fuzzy is contiguous", query: "ab", mode: .fuzzy, text: "a then b, followed by ab",
                         highlights: ["ab"], count: 1),
            EvidenceCase(rule: "ASCII inside a decomposed character", query: "cafe", mode: .fuzzy,
                         text: "/Users/example/Cafe\u{301}.txt", highlights: ["Cafe\u{301}"]),
            EvidenceCase(rule: "diacritic grapheme", query: "ca", mode: .fuzzy, text: "A café nearby", highlights: ["ca"]),
            // Regex: every visible match, from either source, on grapheme boundaries.
            EvidenceCase(rule: "all visible matches", query: #"foo\d"#, mode: .regex, text: "foo1 then foo2",
                         highlights: ["foo1", "foo2"], count: 2),
            EvidenceCase(rule: "regex note only", query: #"R-\d+"#, mode: .regex, text: "unrelated body",
                         note: "ticket R-42 is saved here", highlights: ["R-42"], sources: [.note]),
            EvidenceCase(rule: "emoji grapheme", query: "👩‍💻", mode: .regex, text: "before 👩‍💻 after",
                         highlights: ["👩‍💻"]),
        ]
        for row in cases {
            let label = "\(row.mode) \(row.rule)"
            let context = try XCTUnwrap(
                makeContext(query: row.query, mode: row.mode, text: row.text, note: row.note), label
            )
            XCTAssertEqual(context.fragments.flatMap(highlightedText), row.highlights, label)
            if let count = row.count {
                XCTAssertEqual(context.occurrenceCount, count, label)
            }
            if let sources = row.sources {
                XCTAssertEqual(context.fragments.map(\.source), sources, label)
            }
        }
    }

    /// Matches that cover no visible text are reported as positions, with no highlight.
    func testZeroWidthAndInvisibleRegexMatchesAreReportedAsPositions() throws {
        let cases: [(query: String, text: String, count: Int, fragmentTexts: [String]?)] = [
            (#"(?=foo)"#, "foo and foo", 2, nil),
            ("^", "", 1, [""]),
            (#"\s+"#, " \n\t ", 1, [""]),
        ]
        for row in cases {
            let context = try XCTUnwrap(makeContext(query: row.query, mode: .regex, text: row.text), row.query)
            XCTAssertEqual(context.occurrenceCount, row.count, row.query)
            XCTAssertTrue(context.isPositionOnly, row.query)
            XCTAssertTrue(context.fragments.allSatisfy { $0.highlightedRanges.isEmpty }, row.query)
            if let fragmentTexts = row.fragmentTexts {
                XCTAssertEqual(context.fragments.map(\.text), fragmentTexts, row.query)
            }
        }
    }

    func testExactEvidenceRequiresTheLiteralNotItsTokensOrFoldedDiacritics() throws {
        XCTAssertNil(try makeContext(query: "cafe", mode: .exact, text: "A café nearby"))
        XCTAssertNil(try makeContext(query: "cafe", mode: .exact, text: "A cafe\u{301} nearby"))
        XCTAssertNil(try makeContext(query: "foo_bar", mode: .exact, text: "prefix foo bar suffix"))
        XCTAssertNil(try makeContext(query: "foo_bar", mode: .exact, text: "prefix foo.bar suffix"))
        XCTAssertNil(
            try makeContext(
                query: "alpha beta",
                mode: .exact,
                text: "alpha appears in the body",
                note: "the note explains beta"
            )
        )
    }

    func testExactEvidenceKeepsNoteSourceAfterBodyOccurrenceCap() throws {
        let body = Array(repeating: "needle", count: 40).joined(separator: " ")
        let context = try XCTUnwrap(
            makeContext(query: "needle", mode: .exact, text: body, note: "note needle")
        )

        XCTAssertEqual(context.fragments.map(\.source), [.content, .note])
        XCTAssertEqual(context.occurrenceCount, 33)
        XCTAssertTrue(context.occurrenceCountIsTruncated)
        XCTAssertEqual(highlightedText(context.fragments[1]), ["needle"])
    }

    func testFuzzyEvidenceHighlightsAContiguousOccurrenceAfterTheGreedyMatch() throws {
        // Greedy a0 b2 b4 scores 24; "abb" at 3, ending after it, scores 25.
        let ascii = try XCTUnwrap(makeContext(query: "abb", mode: .fuzzy, text: "aababb"))
        XCTAssertEqual(ascii.fragments.flatMap(\.highlightedRanges), [SearchMatchTextRange(offset: 3, length: 3)])

        // Greedy 0, 4, 6 scores 20; 数学题 at 7, before the bound 2 * 6 - 0 - 4 = 8, scores 21.
        let cjk = try XCTUnwrap(makeContext(query: "数学题", mode: .fuzzyPlus, text: "数xxx学y题数学题"))
        XCTAssertEqual(cjk.fragments.flatMap(\.highlightedRanges), [SearchMatchTextRange(offset: 7, length: 3)])

        // At the bound the scores tie and greedy stands: 0, 1, 5 and "abc" at 6 both score 22.
        let tie = try XCTUnwrap(makeContext(query: "abc", mode: .fuzzy, text: "abxxxcabc"))
        XCTAssertEqual(tie.fragments.flatMap(highlightedText), ["ab", "c"])
    }

    func testFuzzyEvidenceFollowsAnOccurrenceAcrossTheNoteSeparator() throws {
        // `a_b_ab\ncd`: greedy 0...8 scores 38, "ab\ncd" at 4 scores 42.
        let context = try XCTUnwrap(makeContext(query: "ab\ncd", mode: .fuzzy, text: "a_b_ab", note: "cd"))
        XCTAssertEqual(context.fragments.map(\.source), [.content, .note])
        XCTAssertEqual(context.fragments.flatMap(highlightedText), ["ab", "cd"])
    }

    func testFuzzyEvidenceMatchesItsDefinitionExhaustively() throws {
        for alphabet in [Array("原文"), Array("ab")] {
            func strings(length: Int) -> [[Character]] {
                guard length > 0 else { return [[]] }
                return strings(length: length - 1).flatMap { prefix in alphabet.map { prefix + [$0] } }
            }
            let texts = (1...9).flatMap(strings(length:))
            for query in [3, 4].flatMap(strings(length:)) {
                let matcher = try SearchMatchContextBuilder.prepare(
                    request: SearchRequest(query: String(query), mode: .fuzzy),
                    coverage: .complete
                )
                for text in texts {
                    let context = try matcher.makeContext(plainText: String(text), note: nil)
                    XCTAssertEqual(
                        context?.fragments.flatMap(\.highlightedRanges),
                        expectedHighlights(text: text, query: query),
                        "\(String(query)) in \(String(text))"
                    )
                }
            }
        }
    }

    func testFuzzyPlusCanExplainTokensAcrossContentAndNote() throws {
        let context = try XCTUnwrap(
            makeContext(
                query: "command 搜",
                mode: .fuzzyPlus,
                text: "run this command now",
                note: "搜索线索"
            )
        )

        XCTAssertEqual(context.fragments.map(\.source), [.content, .note])
        XCTAssertEqual(Set(context.fragments.flatMap(highlightedText).map { $0.lowercased() }), ["command", "搜"])
    }

    func testFuzzyPlusRequiresEveryTermForCompleteCoverage() throws {
        XCTAssertNil(
            try makeContext(
                query: "command missing",
                mode: .fuzzyPlus,
                text: "run this command now"
            )
        )
    }

    func testStagedFuzzyPrefilterExplainsOutOfOrderTokens() throws {
        let context = try XCTUnwrap(
            makeContext(
                query: "alpha beta",
                mode: .fuzzy,
                text: "beta comes before alpha",
                coverage: .stagedRefine
            )
        )

        XCTAssertEqual(Set(context.fragments.flatMap(highlightedText).map { $0.lowercased() }), ["alpha", "beta"])
    }

    func testRegexBacktrackingReportsProgressForCooperativeCancellation() throws {
        enum ExpectedCancellation: Error { case stop }

        let matcher = try SearchMatchContextBuilder.prepare(
            request: SearchRequest(query: "^x|(a+)+$", mode: .regex),
            coverage: .recentOnly(limit: 2000)
        )
        let text = "x" + String(repeating: "a", count: 28) + "!"
        let start = CFAbsoluteTimeGetCurrent()
        var checkCount = 0

        XCTAssertThrowsError(
            try matcher.makeContext(
                plainText: text,
                note: nil,
                cancellationCheck: {
                    checkCount += 1
                    if checkCount == 20 { throw ExpectedCancellation.stop }
                }
            )
        ) { error in
            XCTAssertTrue(error is ExpectedCancellation)
        }
        XCTAssertGreaterThanOrEqual(checkCount, 20)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.5)
    }

    func testInvalidRegexAndWhitespaceSemanticQueriesHaveNoEvidence() throws {
        XCTAssertThrowsError(try makeContext(query: "(", mode: .regex, text: "anything"))
        XCTAssertNil(try makeContext(query: " \n\t ", mode: .exact, text: "anything"))
        XCTAssertNil(try makeContext(query: " \n\t ", mode: .fuzzy, text: "anything"))
        XCTAssertNil(try makeContext(query: " \n\t ", mode: .fuzzyPlus, text: "anything"))
    }

    func testLongTailMatchProducesBoundedSingleLineFragment() throws {
        let context = try XCTUnwrap(
            makeContext(
                query: "needle",
                mode: .exact,
                text: String(repeating: "prefix line\n", count: 1_000) + "tail needle result"
            )
        )
        let fragment = try XCTUnwrap(context.fragments.first)

        XCTAssertLessThanOrEqual(fragment.text.count, 74)
        XCTAssertFalse(fragment.text.contains("\n"))
        XCTAssertTrue(fragment.text.hasPrefix("…"))
        XCTAssertEqual(highlightedText(fragment), ["needle"])
    }

    func testOverlappingFuzzyPlusTermsPreserveTheCompactFragmentWindow() throws {
        let longTerm = "abcdefghijklmnopqrstuvwxyz" + String(repeating: "y", count: 74)
        let context = try XCTUnwrap(
            makeContext(
                query: longTerm + " def",
                mode: .fuzzyPlus,
                text: "before: " + longTerm + " suffix"
            )
        )
        let fragment = try XCTUnwrap(context.fragments.first)

        XCTAssertEqual(context.occurrenceCount, 2)
        XCTAssertEqual(context.fragments.count, 1)
        XCTAssertEqual(fragment.text, "before: " + String(longTerm.prefix(64)) + "…")
        XCTAssertEqual(highlightedText(fragment), [String(longTerm.prefix(64))])
    }

    func testOccurrenceCountingIsBoundedAndReportedAsLowerBound() throws {
        let context = try XCTUnwrap(
            makeContext(query: "needle", mode: .exact, text: Array(repeating: "needle", count: 80).joined(separator: " "))
        )

        XCTAssertEqual(context.occurrenceCount, 32)
        XCTAssertTrue(context.occurrenceCountIsTruncated)
    }

    func testUnicode61SourceScanCooperativelyPropagatesCancellation() throws {
        enum ExpectedCancellation: Error { case stop }

        let matcher = try SearchMatchContextBuilder.prepare(
            request: SearchRequest(query: "needle", mode: .fuzzy),
            coverage: .stagedRefine
        )
        var checkCount = 0

        XCTAssertThrowsError(
            try matcher.makeContext(
                plainText: String(repeating: "word ", count: 50_000),
                note: nil,
                cancellationCheck: {
                    checkCount += 1
                    if checkCount == 10 { throw ExpectedCancellation.stop }
                }
            )
        ) { error in
            XCTAssertTrue(error is ExpectedCancellation)
        }
        XCTAssertGreaterThanOrEqual(checkCount, 10)
    }

    private func makeContext(
        query: String,
        mode: SearchMode,
        text: String,
        note: String? = nil,
        coverage: SearchCoverage = .complete
    ) throws -> SearchMatchContext? {
        try SearchMatchContextBuilder.makeContext(
            plainText: text,
            note: note,
            request: SearchRequest(query: query, mode: mode),
            coverage: coverage
        )
    }

    /// The greedy match, or the first contiguous occurrence when it scores higher: when it starts
    /// before `2 * last - first - 2 * (m - 1)`.
    private func expectedHighlights(text: [Character], query: [Character]) -> [SearchMatchTextRange]? {
        var positions: [Int] = []
        for (position, character) in text.enumerated()
        where positions.count < query.count && character == query[positions.count] {
            positions.append(position)
        }
        guard let first = positions.first, let last = positions.last, positions.count == query.count else { return nil }
        let count = query.count
        if let start = (0...(text.count - count)).first(where: { Array(text[$0..<($0 + count)]) == query }),
           start < 2 * last - first - 2 * (count - 1) {
            positions = Array(start..<(start + count))
        }
        var ranges: [SearchMatchTextRange] = []
        for position in positions {
            if let previous = ranges.last, previous.offset + previous.length == position {
                ranges[ranges.count - 1] = SearchMatchTextRange(offset: previous.offset, length: previous.length + 1)
            } else {
                ranges.append(SearchMatchTextRange(offset: position, length: 1))
            }
        }
        return ranges
    }

    private func highlightedText(_ fragment: SearchMatchFragment) -> [String] {
        let characters = Array(fragment.text)
        return fragment.highlightedRanges.map { range in
            String(characters[range.offset..<(range.offset + range.length)])
        }
    }
}
