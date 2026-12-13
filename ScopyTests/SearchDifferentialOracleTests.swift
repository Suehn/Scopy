import Foundation
import XCTest
@testable import ScopyKit

/// Checks `SearchEngineImpl` against independent statements of its contract on a seeded corpus of
/// hard text: composed and decomposed accents, combining marks, ZWNJ/ZWJ, emoji sequences, CRLF,
/// the `;`/U+037E and `` ` ``/U+1FEF canonical singletons, the length-changing lowercase of `İ`,
/// and capitals whose case pair is newer than SQLite's case-folding tables (Cherokee, Georgian
/// Mtavruli, Adlam).
///
/// - Exact search is compared with a naive oracle: the trimmed, lowercased query as one
///   `String.range(of:)` substring of the lowercased content or note (product spec, Exact row),
///   with the filters and the shared ranking rule (`SearchRankKey`) applied by hand.
/// - Fuzzy and Fuzzy+ have no simple oracle, so every index path must agree with every other: the
///   cold engine, the short-query index, the warm full index, and an engine that reloads both disk
///   caches and catches up through the commit journal after further writes.
/// - Match evidence must exist for every exact hit, stay inside its fragment, and highlight the match.
@MainActor
final class SearchDifferentialOracleTests: XCTestCase {
    private struct Entry {
        let id: UUID
        let text: String
        let note: String?
        let type: ClipboardItemType
        let appBundleID: String?
        let isPinned: Bool
        let lastUsedAt: Date
    }

    private var stack: RealStack!
    private var corpus: [Entry] = []

    private static let apps: [String?] = ["com.a.editor", "com.b.browser", nil]
    private static let types: [ClipboardItemType] = [.text, .rtf, .html]

    /// Hand-picked hard strings; the seeded generator also splices them into longer texts.
    private static let fragments: [String] = [
        "hello world", "Hello WORLD", "HeLLo-World again",
        "数学公式推导", "学习数学公式推导", "中文 mixed 文本 数学",
        "café au lait", "cafe\u{301} noir", "CAFÉ CRÈME", "naïve", "nai\u{308}ve plan",
        "e\u{301}\u{302} stacked", "a\u{323}\u{302} dotted",
        "می\u{200C}خواهم", "👨\u{200D}👩\u{200D}👧 family", "a\u{200D}b joined",
        "🎉 party 🎉", "👍🏽 ok",
        "line one\r\nline two", "tail\r\n",
        "a;b semicolon", "a\u{37E}b greek question",
        "`code` tick", "x\u{1FEF}y varia",
        "İstanbul", "İİİ abc", "i\u{307}stanbul",
        "\u{13E3}\u{13B3}\u{13A9} cherokee", "\u{1C93}\u{1C90}\u{1CA5}\u{1C90} mtavruli", "\u{10D3}\u{10D0}\u{10E5}\u{10D0} mkhedruli",
        "\u{1E900}\u{1E923}\u{1E924}\u{1E922} adlam",
        "Straße", "STRASSE",
        "Kelvin \u{212A}", "ΩMEGA ωmega",
        "path/to/File_Name.swift", "C:\\Users\\Report (final).docx",
        "Note-only body",
    ]

    private static let notes: [String?] = [
        nil, nil, nil, "note-only-token", "数学 note", "CAFÉ note", "i\u{307} dotted note", "x`y note",
    ]

    override func setUp() async throws {
        stack = try await RealStack.engine()
        corpus = try await seedCorpus(count: 96, seed: 0x5C0B_5EED)
    }

    override func tearDown() async throws {
        await stack?.tearDown()
        stack = nil
        corpus = []
    }

    // MARK: - Exact oracle

    func testExactSearchMatchesNaiveOracleAcrossQueriesFiltersAndSorts() async throws {
        let queries = [
            // One and two characters: the recent-cache scan.
            "o", "O", "é", "e\u{301}", "数", "数学", ";", "\u{37E}", "`", "\u{1FEF}", "İ", "i\u{307}",
            "k", "\u{212A}", "ß", "ss", "👍", "🎉", "\u{200C}", "\u{200D}", " a ", "ω",
            // Three or more: trigram candidates verified in Swift.
            "hello", "HELLO WORLD", "lo-wor", "公式推", "数学公式", "café", "cafe\u{301}", "CAFÉ",
            "naïve", "nai\u{308}ve", "a;b", "a\u{37E}b", "x`y", "x\u{1FEF}y", "`co", "one\r\nline",
            "istanbul", "İstanbul", "i\u{307}stanbul", "straße", "strasse", "kelvin \u{212A}",
            "\u{ABB3}\u{AB83}\u{AB79}", "\u{13E3}\u{13B3}\u{13A9}", "\u{10D3}\u{10D0}\u{10E5}", "\u{1C93}\u{1C90}\u{1CA5}",
            "\u{1E922}\u{1E923}\u{1E924}", "\u{1E900}\u{1E923}\u{1E924}",
            "ωmega", "ΩMEGA", "file_name.swift", "(final).docx", "\\users\\", "note-only-token",
            "数学 note", "👨\u{200D}👩", "🎉 party", "missing-from-corpus",
        ]
        let filters: [(app: String?, type: ClipboardItemType?, types: Set<ClipboardItemType>?)] = [
            (nil, nil, nil), ("com.a.editor", nil, nil), (nil, .rtf, nil), (nil, nil, [.rtf, .html]),
            ("com.b.browser", nil, [.text]),
        ]

        var checked = 0
        for query in queries {
            for filter in filters {
                for sort in [SearchSortMode.recent, .relevance] {
                    let request = SearchRequest(
                        query: query, mode: .exact, sortMode: sort,
                        appFilter: filter.app, typeFilter: filter.type, typeFilters: filter.types,
                        limit: 500, offset: 0
                    )
                    let label = "\(debugLabel(query)) \(sort) app=\(filter.app ?? "-") type=\(filter.type?.rawValue ?? "-") types=\(filter.types.map { $0.map(\.rawValue).sorted() } ?? [])"
                    let result = try await stack.search.search(request: request)
                    let expected = exactOracle(request)
                    XCTAssertEqual(result.items.map(\.id), expected, label)
                    XCTAssertEqual(result.total, expected.count, label)
                    XCTAssertFalse(result.hasMore, label)
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    XCTAssertEqual(
                        result.coverage,
                        trimmed.count <= 2 ? .recentOnly(limit: 2000) : .complete,
                        label
                    )
                    if sort == .relevance, filter.app == nil, filter.type == nil, filter.types == nil {
                        try assertExactEvidence(result, query: trimmed, label: label)
                    }
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, queries.count * filters.count * 2)
    }

    func testExactPagesConcatenateToTheFullRanking() async throws {
        for query in ["hello", "数学", "café", "note"] {
            for sort in [SearchSortMode.recent, .relevance] {
                let full = try await stack.search.search(
                    request: SearchRequest(query: query, mode: .exact, sortMode: sort, limit: 500)
                ).items.map(\.id)
                XCTAssertGreaterThan(full.count, 5, "\(query) \(sort) needs several pages")
                var paged: [UUID] = []
                var offset = 0
                while true {
                    let page = try await stack.search.search(
                        request: SearchRequest(query: query, mode: .exact, sortMode: sort, limit: 4, offset: offset)
                    )
                    paged += page.items.map(\.id)
                    offset += 4
                    guard page.hasMore else {
                        XCTAssertEqual(page.total, paged.count, "\(query) \(sort)")
                        break
                    }
                    XCTAssertEqual(page.total, -1, "an open page reports an unknown total")
                }
                XCTAssertEqual(paged, full, "\(query) \(sort)")
            }
        }
    }

    /// An empty query lists every row the filters admit, pinned first and then by recency, in every
    /// text mode; regex keeps the same filters over the recent cache with a case-insensitive pattern.
    func testEmptyQueryAndRegexMatchTheOracleUnderEveryFilter() async throws {
        let filters: [(app: String?, type: ClipboardItemType?, types: Set<ClipboardItemType>?)] = [
            (nil, nil, nil), ("com.a.editor", nil, nil), (nil, .html, nil), (nil, nil, [.text, .rtf]),
            // `typeFilters` wins over `typeFilter`.
            ("com.b.browser", .html, [.text]),
        ]
        for filter in filters {
            let label = "app=\(filter.app ?? "-") type=\(filter.type?.rawValue ?? "-") types=\(filter.types.map { $0.map(\.rawValue).sorted() } ?? [])"
            for mode in [SearchMode.exact, .fuzzy, .fuzzyPlus] {
                for sort in [SearchSortMode.recent, .relevance] {
                    let request = SearchRequest(query: "", mode: mode, sortMode: sort, appFilter: filter.app,
                                                typeFilter: filter.type, typeFilters: filter.types, limit: 500)
                    let result = try await stack.search.search(request: request)
                    XCTAssertEqual(result.items.map(\.id), oracle(request) { _ in true }, "empty \(mode) \(sort) \(label)")
                    XCTAssertTrue(result.matchContexts.isEmpty, "an empty query has no evidence")
                }
            }
            for pattern in ["^hello", "a.b", "数学|公式", "\\d", "STRASSE", "e\u{301}", "\\(final\\)", "🎉\\s"] {
                let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
                let request = SearchRequest(query: pattern, mode: .regex, sortMode: .relevance, appFilter: filter.app,
                                            typeFilter: filter.type, typeFilters: filter.types, limit: 500)
                let result = try await stack.search.search(request: request)
                let expected = oracle(request) { field in
                    regex.firstMatch(in: field, range: NSRange(field.startIndex..., in: field)) != nil
                }
                XCTAssertEqual(result.items.map(\.id), expected, "regex \(debugLabel(pattern)) \(label)")
                XCTAssertEqual(result.coverage, .recentOnly(limit: 2000))
                XCTAssertEqual(Set(result.matchContexts.keys), Set(expected), "regex evidence for every hit")
            }
        }
    }

    /// `"İ".lowercased()` is two scalars that SQLite's trigram tokenizer keeps apart from the
    /// precomposed capital, so the candidate lookup must also try U+0130 for a query of three or more
    /// characters. One- and two-character queries scan the recent cache.
    func testExactTrigramQueryFindsPrecomposedDottedCapitalI() async throws {
        let precomposed = try await stack.insert("Visit İstanbul soon")
        for query in ["İstanbul", "i\u{307}stanbul"] {
            let result = try await stack.search.search(request: SearchRequest(query: query, mode: .exact, limit: 500))
            XCTAssertTrue(result.items.contains { $0.id == precomposed.id }, debugLabel(query))
        }
    }

    // MARK: - Fuzzy cross-path differential

    func testFuzzyAndFuzzyPlusAgreeAcrossColdShortFullAndReloadedDiskCaches() async throws {
        let queries = ["o", "数", "é", "ab", "数学", "cf", "hlo", "wrld", "数学公", "cafe", "café", "istanbul",
                       "strasse", "x`y", "a;b", "hello world", "数学 note", "👍", "party 🎉", "kelvin", "zzzz"]

        // Cold: no index in memory or on disk; short queries take the SQL fallback.
        let cold = try await stack.makeSearchEngine()
        let coldResults = try await fuzzyResults(cold, queries: queries)
        await stack.close(cold)
        try await removeDiskCaches(of: stack.search)

        // Short index, then the warm full index, on one engine.
        let warm = stack.search
        try await warm.prepareShortQueryIndex()
        let shortResults = try await fuzzyResults(warm, queries: queries)
        _ = try await warm.search(request: SearchRequest(query: "warmup", mode: .fuzzy, forceFullFuzzy: true))
        let fullHealth = await warm.debugFullIndexHealth()
        XCTAssertTrue(fullHealth.isBuilt)
        let fullResults = try await fuzzyResults(warm, queries: queries)

        assertSameResults(coldResults, shortResults, "cold vs short index")
        assertSameResults(coldResults, fullResults, "cold vs full index")

        // Closing persists both caches. Further writes must reach a relaunched engine through the
        // journal, and its answers must equal a cold rebuild over the same rows.
        let fullCache = await warm.debugFullIndexDiskCachePaths()
        let shortCache = await warm.debugShortQueryIndexDiskCachePaths()
        await stack.close(warm)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fullCache.cachePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shortCache.cachePath))

        let storage = try XCTUnwrap(stack.storage)
        let added = try await stack.insert("hello cafe 数学 added after the caches", note: "zzzz late note")
        let removed = try XCTUnwrap(corpus.first { $0.text.contains("hello") })
        _ = try await storage.softDeleteItem(removed.id)
        let repinned = try XCTUnwrap(corpus.first { !$0.isPinned && $0.text.contains("数学") })
        try await storage.setPin(repinned.id, pinned: true)

        let reloaded = try await stack.makeSearchEngine()
        await reloaded.debugStartShortQueryIndexBuild(force: true)
        await reloaded.debugAwaitShortQueryIndexBuild()
        let reloadedShortSource = await reloaded.debugShortQueryIndexLastSnapshotSource()
        XCTAssertEqual(reloadedShortSource, "diskCache")
        let reloadedResults = try await fuzzyResults(reloaded, queries: queries)
        let reloadedFullSource = await reloaded.debugFullIndexLastSnapshotSource()
        XCTAssertEqual(reloadedFullSource, "diskCache")
        await stack.close(reloaded)

        try removeDiskCaches(fullCache: fullCache, shortCache: shortCache)
        let rebuilt = try await stack.makeSearchEngine()
        let rebuiltResults = try await fuzzyResults(rebuilt, queries: queries)
        let rebuiltSource = await rebuilt.debugFullIndexLastSnapshotSource()
        XCTAssertEqual(rebuiltSource, "database")

        assertSameResults(rebuiltResults, reloadedResults, "rebuilt vs reloaded disk caches")
        let addedHits = reloadedResults.filter { $0.value.contains(added.id) }
        XCTAssertFalse(addedHits.isEmpty, "the journal-replayed insert is searchable")
        XCTAssertTrue(reloadedResults.values.allSatisfy { !$0.contains(removed.id) }, "the replayed delete is applied")
    }

    // MARK: - Evidence

    func testEvidenceNeverThrowsOnMalformedOrInvisibleQueries() async throws {
        let queries = ["\u{301}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{FFFD}", "\"", "\"unterminated", "'", "*", "a*",
                       "%", "_", "(", ")", "^", "-", "NEAR(", "a OR b", "col:val", "\\", "'; DROP TABLE x; --",
                       "\u{200D}\u{200D}\u{200D}", "\u{1F3FD}", "\r\n\u{301}x", String(repeating: "🎉", count: 300)]
        for query in queries {
            for mode in [SearchMode.exact, .fuzzy, .fuzzyPlus] {
                for forced in [false, true] {
                    let request = SearchRequest(query: query, mode: mode, forceFullFuzzy: forced, limit: 500)
                    let label = "\(mode) forced=\(forced) \(debugLabel(query))"
                    let result: SearchEngineImpl.SearchResult
                    do {
                        result = try await stack.search.search(request: request)
                    } catch {
                        XCTFail("\(label) threw \(error)")
                        continue
                    }
                    for (id, context) in result.matchContexts {
                        XCTAssertTrue(result.items.contains { $0.id == id }, label)
                        assertFragmentRangesAreValid(context, label: label)
                    }
                }
            }
            for entry in corpus {
                for mode in [SearchMode.exact, .fuzzy, .fuzzyPlus] {
                    XCTAssertNoThrow(try SearchMatchContextBuilder.makeContext(
                        plainText: entry.text, note: entry.note,
                        request: SearchRequest(query: query, mode: mode), coverage: .complete
                    ), "\(mode) \(debugLabel(query))")
                }
            }
        }
    }

    // MARK: - Oracle

    /// Rows the filters admit and `matches` accepts in the plain text or note, in recency order.
    private func oracle(_ request: SearchRequest, matches: (String) -> Bool) -> [UUID] {
        corpus.filter { entry in
            if let app = request.appFilter, entry.appBundleID != app { return false }
            if let types = request.typeFilters, !types.isEmpty {
                guard types.contains(entry.type) else { return false }
            } else if let type = request.typeFilter, entry.type != type {
                return false
            }
            return matches(entry.text) || entry.note.map(matches) == true
        }.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }.map(\.id)
    }

    /// The product rule written out directly, independent of the engine's matchers and SQL.
    private func exactOracle(_ request: SearchRequest) -> [UUID] {
        let needle = request.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isShort = needle.count <= 2
        let hits: [(entry: Entry, position: Int)] = corpus.compactMap { entry in
            if let app = request.appFilter, entry.appBundleID != app { return nil }
            if let types = request.typeFilters, !types.isEmpty {
                guard types.contains(entry.type) else { return nil }
            } else if let type = request.typeFilter, entry.type != type {
                return nil
            }
            let positions = [entry.text, entry.note].compactMap { field -> Int? in
                guard let field else { return nil }
                let lowered = field.lowercased()
                guard let range = lowered.range(of: needle) else { return nil }
                return lowered.utf16.distance(from: lowered.startIndex, to: range.lowerBound)
            }
            guard let position = positions.min() else { return nil }
            return (entry, position)
        }
        // Short queries scan the recent cache in recency order whatever the sort mode.
        let byRelevance = request.sortMode == .relevance && !isShort
        return hits.sorted { lhs, rhs in
            if lhs.entry.isPinned != rhs.entry.isPinned { return lhs.entry.isPinned }
            if byRelevance, lhs.position != rhs.position { return lhs.position < rhs.position }
            if lhs.entry.lastUsedAt != rhs.entry.lastUsedAt { return lhs.entry.lastUsedAt > rhs.entry.lastUsedAt }
            return lhs.entry.id.uuidString < rhs.entry.id.uuidString
        }.map(\.entry.id)
    }

    private func assertExactEvidence(
        _ result: SearchEngineImpl.SearchResult,
        query: String,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let needle = query.lowercased()
        // A fragment is a single line, so a match across a line break is highlighted as joined text.
        let comparesHighlight = !query.contains(where: \.isNewline)
        for item in result.items {
            let context = try XCTUnwrap(result.matchContexts[item.id], "\(label): evidence for every hit", file: file, line: line)
            XCTAssertEqual(context.mode, .exact, label, file: file, line: line)
            XCTAssertFalse(context.isPositionOnly, "\(label): an exact hit highlights its match", file: file, line: line)
            XCTAssertGreaterThanOrEqual(context.occurrenceCount, 1, label, file: file, line: line)
            assertFragmentRangesAreValid(context, label: label, file: file, line: line)
            guard comparesHighlight else { continue }
            let highlights = context.fragments.flatMap { fragment in
                fragment.highlightedRanges.map { range -> String in
                    let start = fragment.text.index(fragment.text.startIndex, offsetBy: range.offset)
                    let end = fragment.text.index(start, offsetBy: range.length)
                    return String(fragment.text[start..<end])
                }
            }
            // Words of a multi-word match are highlighted separately, adjacent occurrences merge into
            // one range, and ranges widen to whole characters: each highlight is part of the match or
            // contains it.
            XCTAssertFalse(highlights.isEmpty, label, file: file, line: line)
            // A format character (ZWJ, ZWNJ) inside a highlight makes `String.range(of:)` compare
            // whole composed sequences, so it cannot confirm the byte-level hit; such ranges are only
            // checked for bounds above.
            for highlight in highlights where !highlight.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) {
                let lowered = highlight.lowercased()
                XCTAssertTrue(
                    needle.range(of: lowered) != nil || lowered.range(of: needle) != nil,
                    "\(label): highlight \(debugLabel(highlight)) belongs to the match",
                    file: file, line: line
                )
            }
        }
    }

    private func assertFragmentRangesAreValid(
        _ context: SearchMatchContext,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(context.fragments.isEmpty, label, file: file, line: line)
        for fragment in context.fragments {
            let length = fragment.text.count
            for range in fragment.highlightedRanges {
                XCTAssertGreaterThanOrEqual(range.offset, 0, label, file: file, line: line)
                XCTAssertGreaterThan(range.length, 0, label, file: file, line: line)
                XCTAssertLessThanOrEqual(range.offset + range.length, length, "\(label): range inside its fragment", file: file, line: line)
            }
        }
    }

    // MARK: - Fuzzy helpers

    private typealias FuzzyResults = [String: [UUID]]

    private func fuzzyResults(_ engine: SearchEngineImpl, queries: [String]) async throws -> FuzzyResults {
        var results: FuzzyResults = [:]
        // Short queries first, so that they reach the cold SQL fallback or the short index before a
        // longer query builds or loads the full index.
        for query in queries.sorted(by: { $0.count < $1.count }) {
            for mode in [SearchMode.fuzzy, .fuzzyPlus] {
                for sort in [SearchSortMode.recent, .relevance] {
                    let result = try await engine.search(request: SearchRequest(
                        query: query, mode: mode, sortMode: sort, forceFullFuzzy: true, limit: 500
                    ))
                    let key = "\(mode) \(sort) \(debugLabel(query))"
                    XCTAssertEqual(result.coverage, .complete, key)
                    XCTAssertEqual(result.total, result.items.count, key)
                    results[key] = result.items.map(\.id)
                }
            }
        }
        return results
    }

    private func assertSameResults(
        _ lhs: FuzzyResults,
        _ rhs: FuzzyResults,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(Set(lhs.keys), Set(rhs.keys), label, file: file, line: line)
        XCTAssertTrue(lhs.values.contains { !$0.isEmpty }, "\(label): the queries must hit something", file: file, line: line)
        for key in lhs.keys.sorted() {
            XCTAssertEqual(lhs[key], rhs[key], "\(label): \(key)", file: file, line: line)
        }
    }

    private func removeDiskCaches(of engine: SearchEngineImpl) async throws {
        let full = await engine.debugFullIndexDiskCachePaths()
        let short = await engine.debugShortQueryIndexDiskCachePaths()
        try removeDiskCaches(fullCache: full, shortCache: short)
    }

    private func removeDiskCaches(
        fullCache: (cachePath: String, checksumPath: String, metadataPath: String),
        shortCache: (cachePath: String, checksumPath: String)
    ) throws {
        for path in [fullCache.cachePath, fullCache.checksumPath, fullCache.metadataPath,
                     shortCache.cachePath, shortCache.checksumPath]
        where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    // MARK: - Corpus

    private func seedCorpus(count: Int, seed: UInt64) async throws -> [Entry] {
        var random = SplitMix64(seed: seed)
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        var entries: [Entry] = []
        for index in 0..<count {
            let text: String
            if index < Self.fragments.count {
                text = Self.fragments[index]
            } else {
                let parts = (0..<(1 + Int(random.next() % 3))).map { _ in
                    Self.fragments[Int(random.next() % UInt64(Self.fragments.count))]
                }
                text = parts.joined(separator: random.next() % 2 == 0 ? " " : "\n")
            }
            let note = Self.notes[Int(random.next() % UInt64(Self.notes.count))]
            let app = Self.apps[Int(random.next() % UInt64(Self.apps.count))]
            let type = Self.types[Int(random.next() % UInt64(Self.types.count))]
            let pinned = random.next() % 7 == 0
            // Distinct, shuffled recency so the oracle's tie-breaks are exercised only by design.
            let lastUsedAt = base.addingTimeInterval(Double(random.next() % 1_000_000) + Double(index) / 1_000)
            let stored = try await stack.insert(
                text, type: type, appBundleID: app, note: note, pinned: pinned, lastUsedAt: lastUsedAt
            )
            XCTAssertEqual(stored.plainText, text, "storage must keep the text byte for byte")
            entries.append(Entry(
                id: stored.id, text: stored.plainText, note: stored.note, type: stored.type,
                appBundleID: stored.appBundleID, isPinned: stored.isPinned, lastUsedAt: stored.lastUsedAt
            ))
        }
        XCTAssertTrue(entries.contains(where: \.isPinned) && entries.contains { !$0.isPinned })
        return entries
    }

    private func debugLabel(_ text: String) -> String {
        text.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 ? String($0) : String(format: "\\u{%X}", $0.value) }.joined()
    }

    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
