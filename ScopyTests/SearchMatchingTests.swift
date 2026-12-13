import XCTest
@testable import ScopyKit

/// The pure matching and ranking units under search: the FTS query builder, the fuzzy
/// subsequence matcher, the lowered-text matcher and the in-memory full-index ranker.
@MainActor
final class SearchMatchingTests: XCTestCase {
    // MARK: - FTSQuery Builder

    func testBuildSingleTokenQuotesAsPhrase() {
        XCTAssertEqual(FTSQueryBuilder.build(userQuery: "hello"), "\"hello\"")
    }

    func testBuildSplitsWhitespaceIntoAndTerms() {
        XCTAssertEqual(FTSQueryBuilder.build(userQuery: "hello world"), "\"hello\" AND \"world\"")
        XCTAssertEqual(FTSQueryBuilder.build(userQuery: "  hello   world  "), "\"hello\" AND \"world\"")
        XCTAssertEqual(FTSQueryBuilder.build(userQuery: "hello\nworld"), "\"hello\" AND \"world\"")
    }

    func testBuildNormalizesHyphenIntoSpace() {
        XCTAssertEqual(FTSQueryBuilder.build(userQuery: "hello-world"), "\"hello\" AND \"world\"")
    }

    func testBuildStripsWildcardForSafety() {
        XCTAssertEqual(FTSQueryBuilder.build(userQuery: "hel*lo"), "\"hello\"")
    }

    // MARK: - Fuzzy Subsequence

    /// Locks `FuzzySubsequence` to its definition, the better of the leftmost greedy match and the
    /// first contiguous occurrence over UTF-16 units or characters of the lowercased text, and checks
    /// the plain-starter facts its scalar comparison relies on.

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Scalars that read through the String: combining marks, CR LF, Hangul jamo, emoji
    /// sequences, regional indicators, Indic clusters, a prepended mark, canonical singletons
    /// (U+F900 is 豈, U+212B is Å), decomposed and composed forms, and uppercase that lowercases
    /// to more than one scalar.
    private static let pieces: [String] = [
        "a", "b", "c", "e", "=", " ", "原", "文", "错", "豈", "\u{F900}", "Å", "\u{212B}", "A\u{30A}",
        "é", "e\u{301}", "\u{301}", "\u{323}", "\u{2260}", "\u{338}", "\r", "\n", "\r\n", "가", "\u{1100}",
        "\u{1161}", "\u{11A8}", "😀", "\u{1F3FD}", "\u{200D}", "\u{FE0F}", "\u{1F1E8}", "\u{1F1F3}",
        "\u{915}", "\u{94D}", "\u{600}", "\u{903}", "\u{130}", "Σ", "ß", "\u{80}", "\u{10000}",
    ]

    func testScoreMatchesItsDefinitionExhaustively() {
        // Two CJK plain starters; two ASCII letters; ASCII terms among non-ASCII scalars of two,
        // three and four UTF-8 bytes, the last taking two UTF-16 units.
        let cases: [(alphabet: [String], termAlphabet: [String], maxLength: Int)] = [
            (["原", "文"], ["原", "文"], 10),
            (["a", "b"], ["a", "b"], 10),
            (["a", "b", "é", "数", "😀"], ["a", "b"], 5),
        ]
        var mismatches: [String] = []
        var comparisons = 0
        for (alphabet, termAlphabet, maxLength) in cases {
            let texts = (1...maxLength).flatMap { Self.strings(over: alphabet, length: $0) }
            let characters = texts.map { Array($0) }
            let units = texts.map { Array($0.utf16) }
            for term in [3, 4].flatMap({ Self.strings(over: termAlphabet, length: $0) }) {
                let subsequence = FuzzySubsequence(termLower: term)
                let isASCII = term.canBeConverted(to: .ascii)
                for (index, text) in texts.enumerated() {
                    comparisons += 1
                    let got = subsequence.score(textLower: text)
                    let want = isASCII
                        ? Self.definitionScore(units[index], Array(term.utf16))
                        : Self.definitionScore(characters[index], Array(term))
                    if got != want, mismatches.count < 20 {
                        mismatches.append("\(term) in \(text): got \(String(describing: got)) want \(String(describing: want))")
                    }
                }
            }
        }
        XCTAssertGreaterThan(comparisons, 150_000)
        XCTAssertEqual(mismatches, [])
    }

    func testScoreMatchesItsDefinitionOnTextsThatReadThroughTheString() {
        var rng = SplitMix64(state: 1)
        var mismatches: [String] = []
        var contiguousWins = 0
        var characterTerms = 0
        for _ in 0..<20_000 {
            let text = (0..<Int.random(in: 0...24, using: &rng))
                .map { _ in Self.pieces.randomElement(using: &rng)! }
                .joined()
                .lowercased()
            let term = Self.term(from: text, using: &rng)
            guard term.count >= 3 else { continue }
            let got = FuzzySubsequence(termLower: term).score(textLower: text)
            let want = Self.definitionScore(textLower: text, termLower: term)
            if got != want, mismatches.count < 20 {
                mismatches.append("\(term.unicodeScalars.map(\.value)) in \(text.unicodeScalars.map(\.value))")
            }
            if let want, want != Self.greedyScore(textLower: text, termLower: term) { contiguousWins += 1 }
            if !term.canBeConverted(to: .ascii) { characterTerms += 1 }
        }
        XCTAssertEqual(mismatches, [])
        XCTAssertGreaterThan(contiguousWins, 300)
        XCTAssertGreaterThan(characterTerms, 5_000)
    }

    func testScoresTheFirstContiguousOccurrenceWhenItBeatsGreedy() {
        // Greedy takes the earlier 原文: 50 - 11 - 20 = 19; the occurrence at 20 scores 26.
        XCTAssertEqual(
            FuzzySubsequence(termLower: "原文错了嘛").score(textLower: "也就是你最开始回答的推导和原文有冲突？是原文错了嘛"),
            26
        )
        // An occurrence that ends after greedy: a0 b2 b4 scores 24, "abb" at 3 scores 25.
        XCTAssertEqual(FuzzySubsequence(termLower: "abb").score(textLower: "aababb"), 25)
        // One at the bound only ties: a0 b1 c5 and "abc" at 6 both score 22.
        XCTAssertEqual(FuzzySubsequence(termLower: "abc").score(textLower: "abxxxcabc"), 22)
        // Past it, greedy stands: a0 b2 c4 scores 24, "abc" at 6 would score 22.
        XCTAssertEqual(FuzzySubsequence(termLower: "abc").score(textLower: "a_b_c_abc"), 24)
        // UTF-16 units: 😀 is two.
        XCTAssertEqual(FuzzySubsequence(termLower: "abc").score(textLower: "ab😀abc"), 24)
        XCTAssertNil(FuzzySubsequence(termLower: "abc").score(textLower: "acb"))
    }

    /// The scalar comparison relies on two facts about plain starters: each is NFC-stable, so two
    /// of them are canonically equivalent only when they are the same scalar, and any two of them
    /// other than CR LF have a grapheme break between them, so one between two others is a whole
    /// character. A scalar with any joining break property would join one of the probes: "a"
    /// after (Extend, ZWJ, SpacingMark), "가" before (Prepend, L) or after (V, T), "각" after (T),
    /// itself (regional indicator, jamo), and LF after CR.
    func testPlainStartersAreNFCStableAndBreakFromEachOther() {
        var failures: [UInt32] = []
        var checked = 0
        for value in UInt32(0)...0x3FFFF where UTF8Text.isPlainStarter(value) {
            guard let scalar = Unicode.Scalar(value) else { continue }
            checked += 1
            let single = String(scalar)
            let probe = "a" + single + "가" + single + "각" + single + single + (value == 0x0D ? "" : "\n" + single) + "\r"
            if single.precomposedStringWithCanonicalMapping.unicodeScalars.map(\.value) != [value]
                || probe.count != probe.unicodeScalars.count {
                failures.append(value)
            }
        }
        XCTAssertGreaterThan(checked, 150_000)
        XCTAssertEqual(failures, [])
        XCTAssertEqual("\r\n".count, 1, "CR LF is the one pair that joins")
    }

    // MARK: - Definition

    /// The score by definition, on arrays of the compared elements.
    private static func definitionScore(textLower: String, termLower: String) -> Int? {
        if termLower.canBeConverted(to: .ascii) {
            return definitionScore(Array(textLower.utf16), Array(termLower.utf16))
        }
        return definitionScore(Array(textLower), Array(termLower))
    }

    private static func greedyScore(textLower: String, termLower: String) -> Int? {
        if termLower.canBeConverted(to: .ascii) {
            return greedyScore(Array(textLower.utf16), Array(termLower.utf16))
        }
        return greedyScore(Array(textLower), Array(termLower))
    }

    private static func definitionScore<Element: Equatable>(_ text: [Element], _ term: [Element]) -> Int? {
        guard let greedy = greedyScore(text, term) else { return nil }
        let count = term.count
        guard let start = (0...(text.count - count)).first(where: { Array(text[$0..<($0 + count)]) == term }) else {
            return greedy
        }
        return max(greedy, 10 * count - (count - 1) - start)
    }

    private static func greedyScore<Element: Equatable>(_ text: [Element], _ term: [Element]) -> Int? {
        var positions: [Int] = []
        for (position, element) in text.enumerated() where positions.count < term.count && element == term[positions.count] {
            positions.append(position)
        }
        guard positions.count == term.count, let first = positions.first, let last = positions.last else { return nil }
        let span = last - first
        let gaps = last - (term.count - 1)
        return 10 * term.count - span - gaps
    }

    // MARK: - Generation

    private static func strings(over alphabet: [String], length: Int) -> [String] {
        guard length > 0 else { return [""] }
        return strings(over: alphabet, length: length - 1).flatMap { prefix in alphabet.map { prefix + $0 } }
    }

    /// Characters taken in order from the text, sometimes contiguous, sometimes replaced by a
    /// random piece, so most terms match and some contiguously.
    private static func term(from text: String, using rng: inout SplitMix64) -> String {
        let characters = Array(text)
        let count = Int.random(in: 3...5, using: &rng)
        guard characters.count >= count else {
            return (0..<count).map { _ in pieces.randomElement(using: &rng)! }.joined().lowercased()
        }
        var picked: [Character]
        if Bool.random(using: &rng) {
            let start = Int.random(in: 0...(characters.count - count), using: &rng)
            picked = Array(characters[start..<(start + count)])
        } else {
            picked = Array(characters.indices.shuffled(using: &rng).prefix(count).sorted().map { characters[$0] })
        }
        if Int.random(in: 0..<4, using: &rng) == 0 {
            picked[Int.random(in: 0..<count, using: &rng)] = Character(pieces.randomElement(using: &rng)!.lowercased())
        }
        return String(picked).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Lowered Text Matcher

    /// Checks `LoweredTextMatcher` against the `String` matchers it stands in for, on seeded texts long
    /// enough for its 16-byte skip: long runs, special scalars, uppercase stops, four-byte scalars,
    /// combining marks and malformed bytes. Every decided outcome must equal the `String` answer.

    private enum Kind { case codeUnits, characters }

    private static let byteRuns: [[UInt8]] = [
        "a", "c", "C", "m", "M", "d", "e", "E", "i", "I", "k", "K", "o", "s", " ", "x", "1", ";", "`",
        "\r", "\n", "\r\n", "cm", "CM", "cMd", "co", "kel", "config",
        "\u{301}", "\u{308}", "\u{307}", "e\u{301}", "é", "É", "ä", "Ä",
        "\u{212A}", "\u{212B}", "\u{130}", "\u{131}", "\u{2103}", "ß", "\u{1E9E}",
        "\u{600}", "\u{200D}", "\u{FE0F}", "\u{1100}", "\u{1161}", "한", "我", "的", "数",
        "👍", "👍🏽", "🇨🇳", "\u{10000}", "\u{10FFFF}", "Д", "д", "ω", "Σ", "\u{2026}",
        String(repeating: "x", count: 300), String(repeating: "数", count: 40), String(repeating: "👍", count: 40),
    ].map { Array($0.utf8) }

    private static let malformedPieces: [[UInt8]] = [
        [0x80], [0xE4, 0xB8], [0xC0, 0x80], [0xE0, 0x80, 0x80], [0xED, 0xA0, 0x80],
        [0xF0, 0x80, 0x80, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xF5, 0x80, 0x80, 0x80], [0xFF], [0xF0, 0x9F, 0x91],
    ]

    private static let needles: [(String, Kind)] = [
        ("c", .codeUnits), ("cm", .codeUnits), ("k", .codeUnits), ("i", .codeUnits), ("\r\n", .codeUnits),
        ("我", .codeUnits), ("д", .codeUnits), ("我的", .codeUnits),
        ("cmd", .characters), ("kel", .characters), ("config", .characters), ("i", .characters),
        ("k", .characters), ("e", .characters), ("é", .characters), ("ω", .characters), ("한", .characters),
        ("\n한", .characters), ("한\r", .characters),
    ]

    /// CR LF is one character: a needle may neither start at its LF nor end at its CR.
    func testCanonicalHitNeverSplitsCarriageReturnLineFeed() throws {
        let startsAtLF = try XCTUnwrap(LoweredTextMatcher(charactersOf: "\n한"))
        for text in ["\r\n 한 \n 한", "\r\n한 \n한", "x\r\n한"] {
            let want = text.lowercased().range(of: "\n한").map { $0.lowerBound.utf16Offset(in: text) }
            switch startsAtLF.firstMatch(in: text) {
            case .hit(let offset): XCTAssertEqual(offset, want, text.debugDescription)
            case .miss: XCTAssertNil(want, text.debugDescription)
            case .undecided: break
            }
        }
        XCTAssertNotEqual(startsAtLF.firstMatch(in: "\r\n한 \n한"), .hit(utf16Offset: 1))

        let endsAtCR = try XCTUnwrap(LoweredTextMatcher(charactersOf: "한\r"))
        XCTAssertNotEqual(endsAtCR.firstMatch(in: "한\r\n"), .hit(utf16Offset: 0))
        XCTAssertEqual(endsAtCR.firstMatch(in: "한\rx"), .hit(utf16Offset: 0))
    }

    func testDecidedOutcomesAgreeWithLowercasedStringSearch() {
        let matchers = Self.needles.map { needle, kind in
            (needle, kind, kind == .codeUnits ? LoweredTextMatcher(codeUnitsOf: needle) : LoweredTextMatcher(charactersOf: needle))
        }
        var rng = SplitMix64(state: 1)
        var mismatches: [String] = []
        var comparisons = 0
        var decided = 0
        for _ in 0..<1_500 {
            let malformed = Int.random(in: 0..<6, using: &rng) == 0
            var bytes: [UInt8] = []
            for _ in 0..<Int.random(in: 0...60, using: &rng) {
                if malformed && Int.random(in: 0..<20, using: &rng) == 0 {
                    bytes += Self.malformedPieces.randomElement(using: &rng)!
                } else {
                    bytes += Self.byteRuns.randomElement(using: &rng)!
                }
            }
            let text = String(decoding: bytes, as: UTF8.self)
            let lowered = text.lowercased()
            for (needle, kind, matcher) in matchers {
                guard let matcher else {
                    mismatches.append("no matcher for \(needle)")
                    continue
                }
                comparisons += 1
                let outcome = bytes.withUnsafeBufferPointer { matcher.firstMatch(in: $0) }
                let got: Int?
                switch outcome {
                case .undecided: continue
                case .hit(let offset): got = offset
                case .miss: got = nil
                }
                decided += 1
                let want = Self.reference(lowered, needle, kind)
                if got != want {
                    mismatches.append("\(needle) got \(String(describing: got)) want \(String(describing: want)) in \(bytes)")
                }
            }
            let length = bytes.withUnsafeBufferPointer { LoweredTextMatcher.loweredUTF16Length(of: $0) }
            // Decoding replaces malformed bytes, so only well-formed text survives the round trip.
            let wantLength = Array(text.utf8) == bytes ? lowered.utf16.count : nil
            if length != wantLength {
                mismatches.append("length got \(String(describing: length)) want \(String(describing: wantLength)) in \(bytes)")
            }
        }
        XCTAssertEqual(mismatches.count, 0, mismatches.prefix(3).joined(separator: "\n"))
        // Undecided texts fall back to the String matcher, so most must still be decided on bytes.
        XCTAssertGreaterThan(decided * 10, comparisons * 7)
    }

    private static func reference(_ lowered: String, _ needle: String, _ kind: Kind) -> Int? {
        switch kind {
        case .characters:
            return lowered.range(of: needle).map { $0.lowerBound.utf16Offset(in: lowered) }
        case .codeUnits:
            let haystack = Array(lowered.utf16), pattern = Array(needle.utf16)
            guard haystack.count >= pattern.count else { return nil }
            return (0...(haystack.count - pattern.count)).first {
                haystack[$0..<$0 + pattern.count].elementsEqual(pattern)
            }
        }
    }

    // MARK: - Full Index Ranker Golden

    /// Locks the fuzzy ranking rules on an in-memory index: pinned first, the recent/relevance
    /// tie-breaks, the UUID fallback, the recent early stop, staged-vs-complete agreement, deep-paging
    /// cache pages, and the fuzzy+ substring-versus-subsequence scoring split.

    private struct Row {
        let number: Int
        let text: String
        var app: String = "com.a"
        let t: TimeInterval
        var pinned: Bool = false
        var type: ClipboardItemType = .text
    }

    // Fuzzy "abc" scores: 1, 4, 6, 7, 8 = 28; 2 = 27; 3 = 24; 5 never matches.
    private static let rows: [Row] = [
        Row(number: 1, text: "abc first", t: 100),
        Row(number: 2, text: "xabc", t: 200),
        Row(number: 3, text: "a_b_c", app: "com.b", t: 300),
        Row(number: 4, text: "abc pinned", app: "com.b", t: 50, pinned: true),
        Row(number: 5, text: "zzz", t: 400),
        Row(number: 6, text: "abc same time", app: "com.c", t: 200),
        Row(number: 7, text: "abc uuid tie", app: "com.c", t: 200),
        Row(number: 8, text: "abc image", t: 150, type: .image),
        Row(number: 9, text: "数学题", t: 10),
    ]

    // Recent-sort (pinned, last used) groups that straddle page boundaries, with different "abc"
    // scores inside each group: the best row is scanned last at t = 300 and first at t = 200.
    private static let sameTimeRows: [Row] = [
        Row(number: 11, text: "a_b_c", t: 300),
        Row(number: 12, text: "xabc", t: 300),
        Row(number: 13, text: "abc best", t: 300),
        Row(number: 14, text: "abc pinned", t: 10, pinned: true),
        Row(number: 15, text: "abc best", t: 200),
        Row(number: 16, text: "a_b_c", t: 200),
        Row(number: 17, text: "zzz", t: 250),
        Row(number: 18, text: "xabc", t: 200),
        Row(number: 19, text: "xabc", t: 100),
        Row(number: 20, text: "abc x", t: 100),
        Row(number: 21, text: "a_b_c", t: 50),
    ]
    private static let sameTimeRecentOrder = [14, 13, 12, 11, 15, 18, 16, 20, 19, 21]

    private static func uuid(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", number))!
    }

    private static func makeIndex(_ rows: [Row]) -> FullFuzzyIndex {
        var index = FullFuzzyIndex(reserveSlots: rows.count)
        for row in rows {
            index.append(
                IndexedItem(
                    id: uuid(row.number),
                    type: row.type,
                    plainTextLower: row.text,
                    appBundleID: row.app,
                    lastUsedAt: Date(timeIntervalSince1970: row.t),
                    isPinned: row.pinned
                )
            )
        }
        return index
    }

    private let index = SearchMatchingTests.makeIndex(SearchMatchingTests.rows)

    private func numbers(_ slots: [Int], in rows: [Row] = SearchMatchingTests.rows) -> [Int] {
        slots.map { rows[$0].number }
    }

    private func request(
        _ query: String,
        mode: SearchMode = .fuzzy,
        sort: SearchSortMode,
        app: String? = nil,
        type: ClipboardItemType? = nil,
        types: Set<ClipboardItemType>? = nil,
        limit: Int = 10,
        offset: Int = 0
    ) -> SearchRequest {
        SearchRequest(
            query: query,
            mode: mode,
            sortMode: sort,
            appFilter: app,
            typeFilter: type,
            typeFilters: types,
            limit: limit,
            offset: offset
        )
    }

    private func complete(
        _ request: SearchRequest,
        in index: FullFuzzyIndex? = nil,
        cache: inout FullIndexRanker.SortedMatchesCache?
    ) throws -> FullIndexRanker.Page {
        let index = index ?? self.index
        let queryLower = request.query.lowercased()
        return try FullIndexRanker.rankComplete(
            index: index,
            request: request,
            mode: request.mode,
            queryLower: queryLower,
            scorer: FuzzyMatcher.Scorer(queryLower: queryLower, mode: request.mode),
            candidateSlots: FullIndexRanker.candidateSlots(index: index, queryLower: queryLower),
            indexContentVersion: 1,
            cache: &cache,
            perf: nil
        )
    }

    private func complete(_ request: SearchRequest) throws -> FullIndexRanker.Page {
        var cache: FullIndexRanker.SortedMatchesCache?
        return try complete(request, cache: &cache)
    }

    private func staged(_ request: SearchRequest) throws -> FullIndexRanker.Page {
        let queryLower = request.query.lowercased()
        return try FullIndexRanker.rankStaged(
            index: index,
            request: request,
            scorer: FuzzyMatcher.Scorer(queryLower: queryLower, mode: request.mode),
            candidateSlots: FullIndexRanker.candidateSlots(index: index, queryLower: queryLower),
            perf: nil
        )
    }

    // MARK: - Candidates

    func testCandidateSlotsRequireEveryQueryCharacterAndIgnoreWhitespace() {
        XCTAssertEqual(numbers(FullIndexRanker.candidateSlots(index: index, queryLower: "abc")), [1, 2, 3, 4, 6, 7, 8])
        XCTAssertEqual(numbers(FullIndexRanker.candidateSlots(index: index, queryLower: "a b")), [1, 2, 3, 4, 6, 7, 8])
        XCTAssertEqual(numbers(FullIndexRanker.candidateSlots(index: index, queryLower: "学")), [9])
        XCTAssertEqual(FullIndexRanker.candidateSlots(index: index, queryLower: "q"), [])
        XCTAssertEqual(FullIndexRanker.candidateSlots(index: index, queryLower: " ").count, 9)
    }

    func testCandidatesRetainMatchesAcrossCanonicalFormsAndGraphemeBoundaries() {
        let texts = [
            "café cafe\u{301} abc", "cafe\u{301} café a\u{301}bc", "原文错了嘛",
            "å a\u{30A} 原文", "각 \u{1100}\u{1161}\u{11A8}", "😀 👩🏽‍🔬 👩‍🔬",
            "a\r\nbc 原\u{301}文错", "\u{600}a a\u{903}b 原文错", "plain ascii only",
        ]
        let rows = texts.enumerated().map { Row(number: $0.offset + 1, text: $0.element, t: 0) }
        let index = Self.makeIndex(rows)
        for query in ["cafe", "café", "é", "å", "abc", "原文错", "角", "각", "😀", "👩", "👩‍🔬"] {
            for mode in [SearchMode.fuzzy, .fuzzyPlus] {
                let scorer = FuzzyMatcher.Scorer(queryLower: query, mode: mode)
                let matches = Set(texts.indices.filter { scorer.score(textLower: texts[$0]) != nil })
                let candidates = Set(FullIndexRanker.candidateSlots(index: index, queryLower: query))
                XCTAssertTrue(matches.isSubset(of: candidates), "Candidate index dropped a \(mode) match for \(query)")
            }
        }
    }

    // MARK: - Ordering

    func testRelevanceOrdersPinnedThenScoreThenRecencyThenUUID() throws {
        let page = try complete(request("abc", sort: .relevance))
        XCTAssertEqual(numbers(page.slots), [4, 6, 7, 8, 1, 2, 3])
        XCTAssertEqual(page.total, 7)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(page.coverage, .complete)
    }

    func testRecentOrdersPinnedThenRecencyThenScoreThenUUID() throws {
        let page = try complete(request("abc", sort: .recent))
        XCTAssertEqual(numbers(page.slots), [4, 3, 6, 7, 2, 8, 1])
    }

    func testFiltersApplyBeforeRanking() throws {
        XCTAssertEqual(numbers(try complete(request("abc", sort: .relevance, app: "com.a")).slots), [8, 1, 2])
        XCTAssertEqual(numbers(try complete(request("abc", sort: .relevance, type: .text)).slots), [4, 6, 7, 1, 2, 3])
        XCTAssertEqual(numbers(try complete(request("abc", sort: .relevance, type: .text, types: [.image])).slots), [8])
    }

    func testPagesAreConsecutiveAndReportHasMore() throws {
        let first = try complete(request("abc", sort: .relevance, limit: 3, offset: 0))
        let second = try complete(request("abc", sort: .relevance, limit: 3, offset: 3))
        let third = try complete(request("abc", sort: .relevance, limit: 3, offset: 6))
        XCTAssertEqual(numbers(first.slots), [4, 6, 7])
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(numbers(second.slots), [8, 1, 2])
        XCTAssertTrue(second.hasMore)
        XCTAssertEqual(numbers(third.slots), [3])
        XCTAssertFalse(third.hasMore)
        XCTAssertEqual(third.total, 7)
    }

    func testDeepPagingCacheHitReturnsTheSamePageAsAFreshScan() throws {
        var cache: FullIndexRanker.SortedMatchesCache?
        _ = try complete(request("abc", sort: .relevance, limit: 2, offset: 0), cache: &cache)
        XCTAssertNotNil(cache)

        let cached = try complete(request("abc", sort: .relevance, limit: 2, offset: 2), cache: &cache)
        let fresh = try complete(request("abc", sort: .relevance, limit: 2, offset: 2))
        XCTAssertEqual(numbers(cached.slots), [7, 8])
        XCTAssertEqual(numbers(cached.slots), numbers(fresh.slots))
        XCTAssertEqual(cached.total, fresh.total)
        XCTAssertEqual(cached.hasMore, fresh.hasMore)
    }

    func testRecentScoresWholeSameTimeGroupsAndStopsAtTheNext() throws {
        let index = Self.makeIndex(Self.sameTimeRows)
        let expected = Self.sameTimeRecentOrder
        for limit in 1...3 {
            for offset in 0..<expected.count {
                var cache: FullIndexRanker.SortedMatchesCache?
                let page = try complete(request("abc", sort: .recent, limit: limit, offset: offset), in: index, cache: &cache)
                let window = "limit \(limit) offset \(offset)"
                XCTAssertEqual(numbers(page.slots, in: Self.sameTimeRows), Array(expected.dropFirst(offset).prefix(limit)), window)
                XCTAssertEqual(page.hasMore, offset + limit < expected.count, window)
                if page.hasMore {
                    XCTAssertTrue([-1, expected.count].contains(page.total), window)
                } else {
                    XCTAssertEqual(page.total, expected.count, window)
                }
            }
        }

        // The pinned row and the whole t = 300 group cover the page and one more hit.
        var cache: FullIndexRanker.SortedMatchesCache?
        let first = try complete(request("abc", sort: .recent, limit: 1, offset: 0), in: index, cache: &cache)
        XCTAssertEqual(numbers(first.slots, in: Self.sameTimeRows), [14])
        XCTAssertEqual(first.total, -1)
        XCTAssertEqual(cache?.recentScan?.scanned, 4)
    }

    func testRecentDeepPagesContinueTheScanFromTheCache() throws {
        let index = Self.makeIndex(Self.sameTimeRows)
        var cache: FullIndexRanker.SortedMatchesCache?
        var seen: [Int] = []
        for offset in stride(from: 0, through: Self.sameTimeRecentOrder.count, by: 2) {
            let page = try complete(request("abc", sort: .recent, limit: 2, offset: offset), in: index, cache: &cache)
            seen += numbers(page.slots, in: Self.sameTimeRows)
        }
        XCTAssertEqual(seen, Self.sameTimeRecentOrder)
        XCTAssertNil(cache?.recentScan)
        XCTAssertEqual(cache?.totalMatches, Self.sameTimeRecentOrder.count)
    }

    func testStagedRecentAndCompleteRecentAgreeOnDistinctTimestamps() throws {
        // Every match here has a distinct lastUsedAt, so lazy scoring after the recency pre-sort
        // must produce the page the full heap produces.
        for (limit, offset) in [(10, 0), (2, 1), (3, 0)] {
            let stagedPage = try staged(request("abc", sort: .recent, app: "com.a", limit: limit, offset: offset))
            let completePage = try complete(request("abc", sort: .recent, app: "com.a", limit: limit, offset: offset))
            XCTAssertEqual(numbers(stagedPage.slots), numbers(completePage.slots), "limit \(limit) offset \(offset)")
            XCTAssertEqual(stagedPage.hasMore, completePage.hasMore, "limit \(limit) offset \(offset)")
        }
        XCTAssertEqual(numbers(try staged(request("abc", sort: .recent, app: "com.a")).slots), [2, 8, 1])
    }

    func testStagedRelevanceKeepsTheHeapOrderAndUnknownTotal() throws {
        let page = try staged(request("abc", sort: .relevance, limit: 3, offset: 0))
        XCTAssertEqual(numbers(page.slots), [4, 6, 7])
        XCTAssertEqual(page.total, -1)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.coverage, .stagedRefine)
    }

    func testPrefilterMergeKeepsEveryPinnedCandidate() {
        let candidates = FullIndexRanker.candidateSlots(index: index, queryLower: "abc")
        let merged = FullIndexRanker.mergePrefilter(candidateSlots: candidates, ftsSlots: [0, 1], index: index)
        XCTAssertEqual(Set(numbers(merged)), [1, 2, 4])
    }

    // MARK: - Scoring

    func testFuzzyScoresRewardContiguousEarlyMatches() {
        let scorer = FuzzyMatcher.Scorer(queryLower: "abc", mode: .fuzzy)
        XCTAssertEqual(scorer.score(textLower: "abc first"), 28)
        XCTAssertEqual(scorer.score(textLower: "xabc"), 27)
        XCTAssertEqual(scorer.score(textLower: "a_b_c"), 24)
        XCTAssertNil(scorer.score(textLower: "acb"))
        XCTAssertEqual(FuzzyMatcher.Scorer(queryLower: "ab", mode: .fuzzy).score(textLower: "xxab"), 17)
    }

    func testFuzzyPlusASCIIWordsOfThreeOrMoreCharactersMatchAsSubstrings() {
        let scorer = FuzzyMatcher.Scorer(queryLower: "abc def", mode: .fuzzyPlus)
        XCTAssertEqual(scorer.score(textLower: "abc def"), 52)
        XCTAssertNil(scorer.score(textLower: "abdc def"), "a subsequence is not enough for a 3+ character ASCII word")
    }

    func testFuzzyPlusShortAndNonASCIIWordsUseTheFuzzyQueryScore() {
        let short = FuzzyMatcher.Scorer(queryLower: "ab cd", mode: .fuzzyPlus)
        XCTAssertEqual(short.score(textLower: "xab cd"), 33)
        XCTAssertNil(short.score(textLower: "a b c d"))

        let cjk = FuzzyMatcher.Scorer(queryLower: "数学题", mode: .fuzzyPlus)
        XCTAssertEqual(cjk.score(textLower: "数x学y题"), 24)
        XCTAssertEqual(cjk.score(textLower: "数学题"), 28)
    }

    func testTopKSelectorKeepsTheBestElements() {
        var selector = TopKSelector<Int>(capacity: 3) { $0 > $1 }
        for value in [5, 1, 9, 3, 7, 2, 8] {
            selector.offer(value)
        }
        XCTAssertEqual(selector.sortedElements(), [9, 8, 7])
        XCTAssertEqual(TopKSelector<Int>(capacity: 0) { $0 > $1 }.sortedElements(), [])
    }
}
