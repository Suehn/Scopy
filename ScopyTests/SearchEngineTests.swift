import SQLite3
import XCTest
@testable import ScopyKit

private actor ControlledSearchBuild {
    private var arrived = false
    private var released = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func run() async {
        arrived = true
        arrivals.forEach { $0.resume() }
        arrivals.removeAll()
        if !released {
            await withCheckedContinuation { releaseWaiter = $0 }
        }
    }

    func waitUntilRunning() async {
        if !arrived { await withCheckedContinuation { arrivals.append($0) } }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

/// SearchEngineImpl modes, paging, index lifetimes and SQL paths on real storage. Exact search
/// against an independent oracle lives in SearchDifferentialOracleTests.
@MainActor
final class SearchEngineTests: XCTestCase {
    var storage: StorageService!
    var search: SearchEngineImpl!

    override func setUp() async throws {
        storage = StorageService(databasePath: Self.makeSharedInMemoryDatabasePath())
        try await storage.open()
        search = SearchEngineImpl(dbPath: storage.databaseFilePath, commitJournal: storage.commitJournal)
        try await search.open()
    }

    override func tearDown() async throws {
        await search.close()
        await storage.close()
        storage = nil
        search = nil
    }

    // MARK: - Basic Search Tests

    func testUnicodeShortFuzzyMembershipIsStableAcrossSQLShortAndFullIndexes() async throws {
        let accent = try await storage.upsertItem(makeContent("ÉCOLE"))
        let greek = try await storage.upsertItem(makeContent("Ωmega"))
        let umlaut = try await storage.upsertItem(makeContent("Äpfel"))
        let kelvin = try await storage.upsertItem(makeContent("KELVIN"))
        let note = try await storage.upsertItem(makeContent("note only"))
        _ = try await storage.updateNote(id: note.id, note: "ÉCOLE Ωmega Äpfel KELVIN")
        let decomposed = try await storage.upsertItem(makeContent("E\u{301}E\u{301}"))
        let emoji = try await storage.upsertItem(makeContent("☺️"))
        let dottedI = try await storage.upsertItem(makeContent("İK"))
        let kelvinSign = try await storage.upsertItem(makeContent("\u{212A}m"))
        let korean = try await storage.upsertItem(makeContent("대한민국"))
        let jamo = try await storage.upsertItem(makeContent("하\u{11AB}"))
        _ = try await storage.upsertItem(makeContent("한\u{301}"))
        let variant = try await storage.upsertItem(makeContent("我\u{FE00}"))
        let cyrillic = try await storage.upsertItem(makeContent("ДОМ"))
        let brief = try await storage.upsertItem(makeContent("ЙОД"))
        let decomposedBrief = try await storage.upsertItem(makeContent("и\u{306}"))
        let kana = try await storage.upsertItem(makeContent("か\u{3099}"))
        let cases: [(String, Set<UUID>)] = [
            ("é", [accent.id, note.id, decomposed.id]),
            ("ω", [greek.id, note.id]),
            ("ä", [umlaut.id, note.id]),
            ("k", [kelvin.id, note.id, dottedI.id, kelvinSign.id]),
            ("한", [korean.id, jamo.id]),
            ("我", [variant.id]),
            ("д", [cyrillic.id, brief.id]),
            ("й", [brief.id, decomposedBrief.id]),
            ("が", [kana.id]),
            ("ke", [kelvin.id, note.id]),
            ("i", [kelvin.id, note.id, dottedI.id]),
            ("ik", []),
            ("éé", [decomposed.id]),
            ("☺", [emoji.id]),
            ("e", [accent.id, greek.id, umlaut.id, kelvin.id, note.id, decomposed.id]),
            ("z", [])
        ]
        var orderedResults: [String: [UUID]] = [:]
        await search.close()
        for state in ["sql", "short", "full"] {
            let engine = SearchEngineImpl(dbPath: storage.databaseFilePath, commitJournal: storage.commitJournal)
            try await engine.open()
            if state == "short" {
                try await engine.prepareShortQueryIndex()
            } else if state == "full" {
                _ = try await engine.search(request: SearchRequest(query: "warmup", mode: .fuzzy, forceFullFuzzy: true))
            }
            for mode in [SearchMode.fuzzy, .fuzzyPlus] {
                for sort in [SearchSortMode.recent, .relevance] {
                    for (query, expected) in cases {
                        let result = try await engine.search(
                            request: SearchRequest(query: query, mode: mode, sortMode: sort, limit: 50, offset: 0)
                        )
                        XCTAssertEqual(Set(result.items.map(\.id)), expected, "\(state) \(mode) \(sort) \(query)")
                        let key = "\(mode) \(sort) \(query)"
                        if let ordered = orderedResults[key] {
                            XCTAssertEqual(result.items.map(\.id), ordered, "\(state) \(key)")
                        } else {
                            orderedResults[key] = result.items.map(\.id)
                        }
                        XCTAssertEqual(result.total, expected.count)
                        XCTAssertEqual(result.coverage, .complete)
                        XCTAssertFalse(result.hasMore)
                    }
                }
            }
            await engine.close()
        }
    }

    func testFuzzyPlusUnicodeMembershipIsStableAcrossForcedSearchAndSorts() async throws {
        let kelvin = try await storage.upsertItem(makeContent("KELVIN"))
        let accent = try await storage.upsertItem(makeContent("ÉCOLE"))
        let decomposed = try await storage.upsertItem(makeContent("E\u{301}COLE"))
        let note = try await storage.upsertItem(makeContent("note target"))
        _ = try await storage.updateNote(id: note.id, note: "KELVIN ÉCOLE search")
        let plain = try await storage.upsertItem(makeContent("search"))
        _ = try await storage.upsertItem(makeContent("ſearch"))
        let asciiI = try await storage.upsertItem(makeContent("istanbul"))
        _ = try await storage.upsertItem(makeContent("İSTANBUL"))
        let emoji = try await storage.upsertItem(makeContent("👍🏽 ab"))
        let latte = try await storage.upsertItem(makeContent("CAFE latte"))
        _ = try await storage.upsertItem(makeContent("cafe\u{301}"))
        let cup = try await storage.upsertItem(makeContent("☕cafe文"))
        let cases: [(String, Set<UUID>)] = [
            ("cafe", [latte.id, cup.id]),
            ("kelvin", [kelvin.id, note.id]),
            ("KELVIN", [kelvin.id, note.id]),
            ("search", [plain.id, note.id]),
            ("kelvin search", [note.id]),
            ("istanbul", [asciiI.id]),
            ("👍 a", [emoji.id]),
            ("👍 ab", [emoji.id])
        ]
        await search.invalidateCache()
        for sort in [SearchSortMode.recent, .relevance] {
            for (query, expected) in cases {
                for forced in [false, true] {
                    let result = try await search.search(request: SearchRequest(
                        query: query, mode: .fuzzyPlus, sortMode: sort,
                        forceFullFuzzy: forced, limit: 50, offset: 0
                    ))
                    XCTAssertEqual(Set(result.items.map(\.id)), expected, "\(sort) forced=\(forced) \(query)")
                    XCTAssertEqual(result.total, expected.count)
                    XCTAssertEqual(result.coverage, .complete)
                }
            }
        }
        // The Unicode trigram adapter is also used by non-ASCII substring fallbacks.
        let store = SearchReadStore(dbPath: storage.databaseFilePath)
        try store.open()
        defer { store.close() }
        for sort in [SearchSortMode.recent, .relevance] {
            let request = SearchRequest(query: "école", mode: .exact, sortMode: sort, limit: 50, offset: 0)
            let page = try store.searchTrigram(tokens: ["école"], sortMode: sort, filters: .init(request), window: .init(request))
            XCTAssertEqual(Set(page.items.map(\.id)), [accent.id, decomposed.id, note.id])
        }
    }

    func testExactSearchRanksPinnedThenEarliestMatchAndPagesTheFullHistory() async throws {
        let late = try await storage.upsertItem(makeContent("xxxx needle"))
        let early = try await storage.upsertItem(makeContent("needle first"))
        let pinned = try await storage.upsertItem(makeContent("zzzzzzzz needle"))
        try await storage.setPin(pinned.id, pinned: true)
        let noteOnly = try await storage.upsertItem(makeContent("body"))
        _ = try await storage.updateNote(id: noteOnly.id, note: "the NEEDLE")
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("filler \(i)"))
        }
        await search.invalidateCache()

        let relevance = try await search.search(
            request: SearchRequest(query: "needle", mode: .exact, sortMode: .relevance, limit: 50, offset: 0)
        )
        XCTAssertEqual(relevance.items.map(\.id), [pinned.id, early.id, noteOnly.id, late.id], "note position 4 ranks between 0 and 5")
        XCTAssertEqual(relevance.coverage, .complete)

        let recent = try await search.search(
            request: SearchRequest(query: "needle", mode: .exact, sortMode: .recent, limit: 2, offset: 1)
        )
        XCTAssertEqual(recent.items.map(\.id), [noteOnly.id, early.id])
        XCTAssertTrue(recent.hasMore)
    }

    func testZeroWidthJoinerQueriesNeverFailTheSearch() async throws {
        let persian = try await storage.upsertItem(makeContent("من می‌خواهم بروم"))
        await search.invalidateCache()

        for mode in [SearchMode.exact, .fuzzy, .fuzzyPlus] {
            let result = try await search.search(
                request: SearchRequest(query: "می‌خواهم", mode: mode, limit: 50, offset: 0)
            )
            XCTAssertEqual(result.items.map(\.id), [persian.id], "\(mode)")
        }
    }

    func testEvidencePreparationFailureKeepsStagedRefineResults() async throws {
        let item = try await storage.upsertItem(makeContent("من می‌خواهم بروم"))
        let raw = SearchEngineImpl.SearchResult(
            items: [item],
            total: 1,
            hasMore: false,
            coverage: .stagedRefine,
            searchTimeMs: 0,
            mutationSeq: 1
        )
        for mode in [SearchMode.fuzzy, .fuzzyPlus] {
            let request = SearchRequest(query: "می‌خواهم", mode: mode, limit: 50, offset: 0)
            let attached = try SearchMatchContextBuilder.attach(to: raw, request: request)
            XCTAssertEqual(attached.items.map(\.id), [item.id], "\(mode)")
        }
    }

    func testSemicolonAndBacktickQueriesMatchTheirCanonicalSingletons() async throws {
        let greekQuestion = try await storage.upsertItem(makeContent("a\u{37E}b marker"))
        let varia = try await storage.upsertItem(makeContent("c\u{1FEF}d marker"))
        await search.invalidateCache()

        for forced in [false, true] {
            for (query, expected) in [("a;b", greekQuestion.id), ("c`d", varia.id), ("A;B MARK", greekQuestion.id)] {
                let result = try await search.search(request: SearchRequest(
                    query: query, mode: .fuzzyPlus, forceFullFuzzy: forced, limit: 50, offset: 0
                ))
                XCTAssertEqual(result.items.map(\.id), [expected], "fuzzy+ forced=\(forced) \(query)")
            }
        }
        for (query, expected) in [("a;b mark", greekQuestion.id), ("c`d", varia.id)] {
            let result = try await search.search(request: SearchRequest(query: query, mode: .exact, limit: 50, offset: 0))
            XCTAssertEqual(result.items.map(\.id), [expected], "exact \(query)")
            XCTAssertNotNil(result.matchContexts[expected], "exact \(query) evidence")
        }
    }

    func testExactShortQueryUsesRecentOnlyCoverage() async throws {
        let target = try await storage.upsertItem(makeContent("ab_target_oldest"))
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Item \(i)"))
        }
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .exact, limit: 50, offset: 0)
        )

        XCTAssertFalse(result.items.contains(where: { $0.id == target.id }))
        XCTAssertEqual(result.coverage, .recentOnly(limit: 2000))
    }

    func testTwoCharacterExactFindsRecentNoteOnlyMatchWithEvidence() async throws {
        let target = try await storage.upsertItem(makeContent("unrelated body"))
        _ = try await storage.updateNote(id: target.id, note: "saved under ab")
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .exact, limit: 50, offset: 0)
        )

        XCTAssertEqual(result.items.map(\.id), [target.id])
        let context = try XCTUnwrap(result.matchContexts[target.id])
        XCTAssertEqual(context.fragments.map(\.source), [.note])
        XCTAssertEqual(context.fragments.flatMap(highlightedText), ["ab"])
        XCTAssertEqual(result.coverage, .recentOnly(limit: 2000))
    }

    func testWhitespaceOnlyExactQueryUsesAllItemsWithFilters() async throws {
        try await populateTestData(count: 5)

        let query = " \n\t "
        let result = try await search.search(
            request: SearchRequest(query: query, mode: .exact, limit: 50, offset: 0)
        )

        XCTAssertEqual(result.items.count, 5)
        XCTAssertEqual(result.coverage, .complete)
    }

    func testWhitespacePaddedShortExactQueryStaysRecentOnly() async throws {
        let oldTarget = try await storage.upsertItem(makeContent("ab_target_oldest"))
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Item \(i) filler"))
        }
        let recentTarget = try await storage.upsertItem(makeContent("ab_target_recent"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: " ab ", mode: .exact, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.id == recentTarget.id }))
        XCTAssertFalse(result.items.contains(where: { $0.id == oldTarget.id }))
        XCTAssertEqual(result.coverage, .recentOnly(limit: 2000))
    }

    func testWhitespacePaddedLongExactQueryFindsOlderCompleteHistoryMatch() async throws {
        let oldTarget = try await storage.upsertItem(makeContent("abc_target_oldest"))
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Item \(i) filler"))
        }
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: " abc ", mode: .exact, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.id == oldTarget.id }))
        XCTAssertEqual(result.coverage, .complete)
    }

    func testFuzzySearchMatchesASCIIAbbreviationsAsSubsequence() async throws {
        _ = try await storage.upsertItem(makeContent("command"))
        _ = try await storage.upsertItem(makeContent("commit"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "cmd", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 50, offset: 0)
        )

        XCTAssertTrue(
            result.items.contains(where: { $0.plainText.localizedCaseInsensitiveContains("command") }),
            "fuzzy should match ASCII subsequence abbreviations (cmd -> command)"
        )
    }

    func testFuzzyPlusRequiresContiguousASCIIWords() async throws {
        _ = try await storage.upsertItem(makeContent("Here we go", type: .text))
        _ = try await storage.upsertItem(makeContent("/Users/test/WeChat Files/9d5520c5d3e1ce6da40d435f5300958f.png", type: .file))
        await search.invalidateCache()

        let request = SearchRequest(query: "Here we", mode: .fuzzyPlus, limit: 50, offset: 0)
        let result = try await search.search(request: request)

        XCTAssertTrue(result.items.contains { $0.plainText.localizedCaseInsensitiveContains("Here we") })
        XCTAssertFalse(result.items.contains { $0.type == .file }, "ASCII long-word fuzzyPlus should not match gappy file paths")
    }

    func testFuzzyPlusTabTokensMatchIdenticallyInFullIndexAndForcedSearch() async throws {
        let target = try await storage.upsertItem(makeContent("alpha bridge beta"))
        _ = try await storage.upsertItem(makeContent("alpha only"))
        _ = try await storage.upsertItem(makeContent("beta only"))
        await search.invalidateCache()

        let query = "alpha\tbeta"
        let complete = try await search.search(
            request: SearchRequest(
                query: query,
                mode: .fuzzyPlus,
                forceFullFuzzy: false,
                limit: 50,
                offset: 0
            )
        )
        let forced = try await search.search(
            request: SearchRequest(
                query: query,
                mode: .fuzzyPlus,
                forceFullFuzzy: true,
                limit: 50,
                offset: 0
            )
        )

        XCTAssertEqual(complete.coverage, .complete)
        XCTAssertEqual(forced.coverage, .complete)
        XCTAssertEqual(Set(complete.items.map(\.id)), [target.id])
        XCTAssertEqual(Set(forced.items.map(\.id)), [target.id])
        let context = try XCTUnwrap(complete.matchContexts[target.id])
        XCTAssertEqual(Set(context.fragments.flatMap(highlightedText).map { $0.lowercased() }), ["alpha", "beta"])
    }

    func testFuzzyPlusNewlineTokensStayConsistentAcrossStagedAndRefinedSearch() async throws {
        let target = try await storage.upsertItem(makeContent("gamma bridge delta"))
        _ = try await storage.upsertItem(makeContent("gamma only"))
        _ = try await storage.upsertItem(makeContent("delta only"))
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))
        await search.invalidateCache()

        let query = "gamma\ndelta"
        let staged = try await search.search(
            request: SearchRequest(
                query: query,
                mode: .fuzzyPlus,
                forceFullFuzzy: false,
                limit: 50,
                offset: 0
            )
        )
        let refined = try await search.search(
            request: SearchRequest(
                query: query,
                mode: .fuzzyPlus,
                forceFullFuzzy: true,
                limit: 50,
                offset: 0
            )
        )

        XCTAssertEqual(staged.coverage, .stagedRefine)
        XCTAssertEqual(refined.coverage, .complete)
        XCTAssertEqual(Set(staged.items.map(\.id)), [target.id])
        XCTAssertEqual(Set(refined.items.map(\.id)), [target.id])
        XCTAssertNotNil(staged.matchContexts[target.id])
        XCTAssertNotNil(refined.matchContexts[target.id])
    }

    func testExactEvidenceKeepsFullwidthAndAccentedGreekLettersDistinct() async throws {
        let fullwidth = try await storage.upsertItem(makeContent("ＡＢＣ marker ABC"))
        let greek = try await storage.upsertItem(makeContent("άλφα marker αλφα"))
        await search.invalidateCache()

        let asciiResult = try await search.search(
            request: SearchRequest(query: "ABC", mode: .exact, limit: 50, offset: 0)
        )
        let asciiContext = try XCTUnwrap(asciiResult.matchContexts[fullwidth.id])
        XCTAssertEqual(asciiContext.occurrenceCount, 1)
        XCTAssertEqual(asciiContext.fragments.flatMap(highlightedText), ["ABC"])

        let greekResult = try await search.search(
            request: SearchRequest(query: "αλφα", mode: .exact, limit: 50, offset: 0)
        )
        let greekContext = try XCTUnwrap(greekResult.matchContexts[greek.id])
        XCTAssertEqual(greekContext.occurrenceCount, 1)
        XCTAssertEqual(greekContext.fragments.flatMap(highlightedText), ["αλφα"])
    }

    func testFuzzySearchRetainsCandidateWhenUnicodeNormalizationPreventsMatchEvidence() async throws {
        let problemHit = try await storage.upsertItem(
            makeContent("/Users/example/Cafe\u{301}.txt", type: .file)
        )
        let normalHit = try await storage.upsertItem(
            makeContent("/Users/example/Cafe.txt", type: .file)
        )
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(
                query: "fe",
                mode: .fuzzy,
                forceFullFuzzy: true,
                limit: 50,
                offset: 0
            )
        )

        XCTAssertEqual(Set(result.items.map(\.id)), [problemHit.id, normalHit.id])
        XCTAssertNil(result.matchContexts[problemHit.id])
        XCTAssertNotNil(result.matchContexts[normalHit.id])
    }

    func testSearchDeadlineInterruptsActiveSQLiteQueryPromptly() async throws {
        await search.close()

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI
        XCTAssertEqual(sqlite3_open_v2(storage.databaseFilePath, &db, flags, nil), SQLITE_OK)
        guard let db else {
            XCTFail("Failed to open timeout fixture database")
            return
        }
        defer { sqlite3_close(db) }

        func execute(_ sql: String) throws {
            var message: UnsafeMutablePointer<CChar>?
            let code = sqlite3_exec(db, sql, nil, nil, &message)
            defer { sqlite3_free(message) }
            guard code == SQLITE_OK else {
                throw NSError(
                    domain: "SQLiteTimeoutFixture",
                    code: Int(code),
                    userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "SQLite error"]
                )
            }
        }

        // The exact query below runs on clipboard_fts_trigram alone; skip unicode61 indexing.
        try execute("DROP TRIGGER IF EXISTS clipboard_ai")
        try execute("DROP TRIGGER IF EXISTS clipboard_ad")
        try execute("DROP TRIGGER IF EXISTS clipboard_au")

        let terms = (0..<128).map { "deadline_token_\($0)" }
        let searchableText = terms.joined(separator: " ")
        let insertSQL = """
            WITH RECURSIVE seq(i) AS (
                SELECT 1
                UNION ALL
                SELECT i + 1 FROM seq WHERE i < ?1
            )
            INSERT INTO clipboard_items (
                id, type, content_hash, plain_text, app_bundle_id,
                created_at, last_used_at, use_count, is_pinned, size_bytes
            )
            SELECT
                printf('%08x-0000-4000-8000-%012x', i, i),
                'text',
                printf('deadline-hash-%d', i),
                ?2,
                'com.test.timeout',
                i,
                i,
                1,
                0,
                length(?2)
            FROM seq
            """
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &statement, nil), SQLITE_OK)
        guard let statement else {
            XCTFail("Failed to prepare timeout fixture insert")
            return
        }
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_bind_int(statement, 1, 8_000), SQLITE_OK)
        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        XCTAssertEqual(sqlite3_bind_text(statement, 2, searchableText, -1, sqliteTransient), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        try execute("UPDATE scopy_meta SET mutation_seq = mutation_seq + 1 WHERE id = 1")

        search = SearchEngineImpl(dbPath: storage.databaseFilePath, searchTimeout: 0.02)
        try await search.open()

        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await search.search(
                request: SearchRequest(
                    query: searchableText,
                    mode: .exact,
                    sortMode: .relevance,
                    limit: 50,
                    offset: 0
                )
            )
            XCTFail("Expected the controlled SQLite query to exceed its search deadline")
        } catch SearchEngineImpl.SearchError.timeout {
            // The deadline cancels the SQL task while sqlite3_step occupies the engine actor.
        }
        let timeoutElapsed = CFAbsoluteTimeGetCurrent() - startedAt
        print("SQLite timeout interrupt returned in \(String(format: "%.1f", timeoutElapsed * 1_000))ms")
        XCTAssertLessThan(
            timeoutElapsed,
            1.0,
            "Timed-out SQLite work should be interrupted instead of delaying search return"
        )

        let nextPage = try await search.search(request: SearchRequest(query: "", mode: .exact, limit: 3))
        XCTAssertEqual(nextPage.items.count, 3, "The cancelled statement must leave the connection reusable")
        XCTAssertTrue(nextPage.hasMore)
    }

    func testCloseReopenDiscardsRecentAndFullIndexSnapshots() async throws {
        let original = try await storage.upsertItem(makeContent("alpha original"))
        let shortRequest = SearchRequest(query: "al", mode: .exact)
        let fullRequest = SearchRequest(query: "alpha", mode: .fuzzy, forceFullFuzzy: true)
        let recentBeforeClose = try await search.search(request: shortRequest)
        let fullBeforeClose = try await search.search(request: fullRequest)
        XCTAssertEqual(recentBeforeClose.items.map(\.id), [original.id])
        XCTAssertEqual(fullBeforeClose.items.map(\.id), [original.id])

        await search.close()
        _ = try await storage.softDeleteItem(original.id)
        let replacement = try await storage.upsertItem(makeContent("alpha replacement"))
        try await search.open()

        let recentAfterReopen = try await search.search(request: shortRequest)
        let fullAfterReopen = try await search.search(request: fullRequest)
        XCTAssertEqual(recentAfterReopen.items.map(\.id), [replacement.id])
        XCTAssertEqual(fullAfterReopen.items.map(\.id), [replacement.id])
    }

    func testRegexWithoutAPatternShowsEveryRowTheFiltersAccept() async throws {
        let text = try await storage.upsertItem(makeContent("plain"))
        _ = try await storage.upsertItem(makeContent("/tmp/file", type: .file))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "", mode: .regex, typeFilter: .text, limit: 50, offset: 0)
        )

        XCTAssertEqual(result.items.map(\.id), [text.id])
        XCTAssertEqual(result.coverage, .complete)
    }

    /// The first page comes from the full index, later pages from the trigram index.
    func testFuzzyPlusPagesOfOneSearchShareOneRanking() async throws {
        for index in 0..<48 { _ = try await storage.upsertItem(makeContent("red blue \(index)")) }
        // The second word decides these: the first one alone ranks them the other way round.
        _ = try await storage.upsertItem(makeContent("red " + String(repeating: "x", count: 32) + " blue"))
        _ = try await storage.upsertItem(makeContent("_red blue"))
        let noted = try await storage.upsertItem(makeContent("red " + String(repeating: "y", count: 12)))
        _ = try await storage.updateNote(id: noted.id, note: "blue")
        await search.invalidateCache()

        func page(_ limit: Int, _ offset: Int, forced: Bool) async throws -> SearchEngineImpl.SearchResult {
            try await search.search(request: SearchRequest(
                query: "red blue", mode: .fuzzyPlus, sortMode: .relevance, forceFullFuzzy: forced, limit: limit, offset: offset
            ))
        }
        let whole = try await page(100, 0, forced: false)
        let first = try await page(49, 0, forced: false)
        let rest = try await page(50, 49, forced: true)

        XCTAssertEqual(whole.coverage, .complete)
        XCTAssertEqual(whole.items.count, 51)
        XCTAssertEqual((first.items + rest.items).map(\.id), whole.items.map(\.id))
    }

    func testRegexFindsRecentNoteOnlyMatchWithEvidence() async throws {
        let target = try await storage.upsertItem(makeContent("unrelated body"))
        _ = try await storage.updateNote(id: target.id, note: "ticket R-42 is saved here")
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: #"R-\d+"#, mode: .regex, limit: 50, offset: 0)
        )

        XCTAssertEqual(result.items.map(\.id), [target.id])
        let context = try XCTUnwrap(result.matchContexts[target.id])
        XCTAssertEqual(context.fragments.map(\.source), [.note])
        XCTAssertEqual(context.fragments.flatMap(highlightedText), ["R-42"])
        XCTAssertEqual(result.coverage, .recentOnly(limit: 2000))
    }

    func testRegexEvidenceCancellationStopsCatastrophicBacktracking() async throws {
        let text = "x" + String(repeating: "a", count: 30) + "!"
        _ = try await storage.upsertItem(makeContent(text))
        await search.invalidateCache()

        let task = Task {
            try await search.search(
                request: SearchRequest(
                    query: "^x|(a+)+$",
                    mode: .regex,
                    limit: 50,
                    offset: 0
                )
            )
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        let cancellationStart = CFAbsoluteTimeGetCurrent()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled catastrophic regex search unexpectedly completed")
        } catch is CancellationError {
            // Expected: progress callbacks make Foundation's synchronous matcher cooperative.
        }
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - cancellationStart, 1.0)
        let nextPage = try await search.search(request: SearchRequest(query: "", mode: .exact, limit: 1))
        XCTAssertEqual(nextPage.items.map(\.plainText), [text])
    }

    func testRegexRecentOnlyExcludesOldMatchesBeyondRecentCache() async throws {
        let oldest = try await storage.upsertItem(makeContent("Regex note 777"))
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Filler \(i)"))
        }
        let recent = try await storage.upsertItem(makeContent("Regex note 888"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "Regex\\s+note\\s+\\d+", mode: .regex, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.id == recent.id }))
        XCTAssertFalse(result.items.contains(where: { $0.id == oldest.id }))
        XCTAssertEqual(result.coverage, .recentOnly(limit: 2000))
    }

    func testSearchPagination() async throws {
        try await populateTestData(count: 45)

        var seen = Set<UUID>()
        for (offset, count, hasMore) in [(0, 20, true), (20, 20, true), (40, 5, false)] {
            let page = try await search.search(
                request: SearchRequest(query: "Item", mode: .fuzzy, limit: 20, offset: offset)
            )
            XCTAssertEqual(page.items.count, count, "offset \(offset)")
            XCTAssertEqual(page.hasMore, hasMore, "offset \(offset)")
            let ids = Set(page.items.map(\.id))
            XCTAssertTrue(seen.isDisjoint(with: ids), "offset \(offset)")
            seen.formUnion(ids)
        }
        XCTAssertEqual(seen.count, 45)
    }

    func testFuzzyExpandedFirstPagePreservesInitialOrdering() async throws {
        try await populateTestData(count: 120)

        let firstPage = try await search.search(
            request: SearchRequest(query: "Item", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 20, offset: 0)
        )
        let expandedFirstPage = try await search.search(
            request: SearchRequest(query: "Item", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 40, offset: 0)
        )

        XCTAssertEqual(firstPage.items.map(\.id), Array(expandedFirstPage.items.prefix(20)).map(\.id))
        XCTAssertTrue(expandedFirstPage.hasMore)
    }


    func testFuzzyTopKCapDoesNotAdvertiseUnreachableNextPage() {
        XCTAssertTrue(
            FullIndexRanker.hasReachableNextFuzzyPage(
                availableTopMatches: 50_000,
                offset: 49_900,
                limit: 50
            )
        )
        XCTAssertFalse(
            FullIndexRanker.hasReachableNextFuzzyPage(
                availableTopMatches: 50_000,
                offset: 49_950,
                limit: 50
            )
        )
        XCTAssertFalse(
            FullIndexRanker.hasReachableNextFuzzyPage(
                availableTopMatches: 50_000,
                offset: 50_000,
                limit: 50
            )
        )
    }

    func testFTSUpdateTriggerOnlyFiresOnPlainTextChange() async throws {
        // Verify migration installs the optimized trigger definition (v2).
        let dbPath = storage.databaseFilePath
        var db: OpaquePointer?
        defer {
            if let db {
                sqlite3_close(db)
            }
        }

        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        XCTAssertEqual(sqlite3_open_v2(dbPath, &db, flags, nil), SQLITE_OK, "Failed to open database for inspection")
        guard let db else {
            XCTFail("Database handle is nil")
            return
        }

        func querySingleText(_ sql: String) -> String? {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            guard let cString = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: cString)
        }

        func querySingleInt(_ sql: String) -> Int? {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int(stmt, 0))
        }

        let userVersion = querySingleInt("PRAGMA user_version") ?? 0
        XCTAssertGreaterThanOrEqual(userVersion, 2, "Expected migration user_version >= 2")

        let triggerSQL = querySingleText("SELECT sql FROM sqlite_master WHERE type='trigger' AND name='clipboard_au'")
        XCTAssertNotNil(triggerSQL, "Expected clipboard_au trigger to exist")
        XCTAssertTrue(triggerSQL?.contains("AFTER UPDATE OF plain_text") == true)
        XCTAssertTrue(triggerSQL?.contains("WHEN OLD.plain_text IS NOT NEW.plain_text") == true)
    }

    // MARK: - Filter Tests

    func testFilteredPaginationHasMore() async throws {
        for i in 0..<60 {
            _ = try await storage.upsertItem(makeContent("Item \(i)", app: "com.test.paged"))
        }
        await search.invalidateCache()

        let firstPage = try await search.search(
            request: SearchRequest(query: "", mode: .exact, appFilter: "com.test.paged", limit: 30, offset: 0)
        )
        XCTAssertEqual(firstPage.items.count, 30)
        XCTAssertTrue(firstPage.hasMore)

        let secondPage = try await search.search(
            request: SearchRequest(query: "", mode: .exact, appFilter: "com.test.paged", limit: 30, offset: 30)
        )
        XCTAssertGreaterThan(secondPage.items.count, 0)
        XCTAssertEqual(secondPage.total, 60)
    }

    // MARK: - Cache Invalidation Tests

    func testCacheInvalidation() async throws {
        try await populateTestData(count: 10)

        // First search
        let request = SearchRequest(query: "Item", mode: .fuzzy, limit: 50, offset: 0)
        let result1 = try await search.search(request: request)

        // Add new item
        _ = try await storage.upsertItem(makeContent("New Item 999"))

        // Invalidate cache
        await search.invalidateCache()

        // Search again
        let result2 = try await search.search(request: request)

        // Should have one more item
        XCTAssertGreaterThan(result2.total, result1.total)
    }

    func testCorpusMetricsRefreshDoesNotForceShortQueryPrefilter() async throws {
        // Regression guard:
        // Short (<= 2 chars) fuzzy queries must still search the full history without relying on a cache-limited prefilter,
        // even when the corpus becomes "heavy".
        let block = "Here we describe the formalism of the time-dependent spin wave theory. "
        let longText = String(repeating: block, count: 200) // ~14k chars

        for i in 0..<40 {
            _ = try await storage.upsertItem(makeContent("LongDoc \(i)\n" + longText))
        }
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "zz", mode: .fuzzyPlus, sortMode: .relevance, limit: 50, offset: 0)
        )
        XCTAssertEqual(result.coverage, .complete)
    }

    // MARK: - CJK / Substring Fallback

    func testExactSearchFindsCJKRunInsideLongerRun() async throws {
        _ = try await storage.upsertItem(makeContent("这是一份基于你提供的音频内容的逐字稿为了确保内容完整"))
        _ = try await storage.upsertItem(makeContent("逐字 稿"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "逐字稿", mode: .exact, sortMode: .relevance, limit: 10, offset: 0)
        )
        XCTAssertEqual(result.items.count, 1)
        XCTAssertTrue(result.items[0].plainText.contains("逐字稿"))
        XCTAssertEqual(result.coverage, .complete)
    }

    func testFuzzyPlusFindsOldCJKItemBeyondRecentCacheWhenFTSMisses() async throws {
        // Ensure the match is older than the 2k recent-cache window.
        let target = try await storage.upsertItem(makeContent("这是一个很长的中文字符串包含逐字稿在中间用于测试"))

        // Make corpus "heavy" so fuzzy+ prefers FTS fast-path; unicode61 FTS cannot match CJK substrings reliably.
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))

        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Filler \(i)"))
        }
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "逐字稿", mode: .fuzzyPlus, sortMode: .relevance, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.id == target.id }))
        XCTAssertEqual(result.coverage, .stagedRefine)
    }

    func testFuzzyPlusSkipsFullIndexWhenSubstringOnlyQueryHasNoMatches() async throws {
        // Make the corpus "heavy" so fuzzyPlus prefers the FTS fast-path first.
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))
        await search.invalidateCache()

#if DEBUG
        let before = await search.debugFullIndexHealth()
        XCTAssertFalse(before.isBuilt)
#endif

        // "cmd" has no contiguous substring match in this dataset. Without the substring-only SQL fallback,
        // fuzzyPlus would proceed to build a full in-memory index and scan the entire corpus.
        let result = try await search.search(
            request: SearchRequest(query: "cmd", mode: .fuzzyPlus, sortMode: .relevance, limit: 50, offset: 0)
        )

        XCTAssertEqual(result.items.count, 0)
        XCTAssertEqual(result.coverage, .complete)

#if DEBUG
        let after = await search.debugFullIndexHealth()
        XCTAssertFalse(after.isBuilt)
#endif
    }

    func testFuzzyPlusSubstringOnlyFallbackEscapesLikeWildcards() async throws {
        // Ensure the substring-only fallback is used (heavy corpus + FTS miss),
        // then verify SQL LIKE wildcards are escaped and treated literally.
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))
        _ = try await storage.upsertItem(makeContent("abcdef"))
        await search.invalidateCache()

#if DEBUG
        let before = await search.debugFullIndexHealth()
        XCTAssertFalse(before.isBuilt)
#endif

        let result = try await search.search(
            request: SearchRequest(query: "a_c", mode: .fuzzyPlus, sortMode: .relevance, limit: 50, offset: 0)
        )
        XCTAssertEqual(result.items.count, 0)

#if DEBUG
        let after = await search.debugFullIndexHealth()
        XCTAssertFalse(after.isBuilt)
#endif
    }

    func testForceFullFuzzyPlusUsesSubstringFallbackWithoutBuildingFullIndex() async throws {
        _ = try await storage.upsertItem(makeContent("command center"))
        _ = try await storage.upsertItem(makeContent("committee notes"))
        await search.invalidateCache()

#if DEBUG
        let before = await search.debugFullIndexHealth()
        XCTAssertFalse(before.isBuilt)
#endif

        let result = try await search.search(
            request: SearchRequest(query: "command", mode: .fuzzyPlus, sortMode: .relevance, forceFullFuzzy: true, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.plainText.localizedCaseInsensitiveContains("command") }))
        XCTAssertEqual(result.coverage, .complete)

#if DEBUG
        let after = await search.debugFullIndexHealth()
        XCTAssertFalse(after.isBuilt)
#endif
    }

    func testFuzzySearchUsesFTSPrefilterForOldASCIIHitInHeavyCorpus() async throws {
        let target = try await storage.upsertItem(makeContent("velocityterm archive note"))
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Filler \(i)"))
        }
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "velocityterm", mode: .fuzzy, sortMode: .relevance, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.id == target.id }))
        XCTAssertEqual(result.coverage, .stagedRefine)
    }

    func testFuzzySearchFallsBackToRecentCacheWhenFTSMisses() async throws {
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))
        let target = try await storage.upsertItem(makeContent("command center"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "cmd", mode: .fuzzy, sortMode: .relevance, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.contains(where: { $0.id == target.id }))
        XCTAssertEqual(result.coverage, .stagedRefine)
        XCTAssertEqual(result.total, -1)
    }

    func testFuzzySearchReturnsEmptyStagedRefineWhenInteractivePrefilterMisses() async throws {
        _ = try await storage.upsertItem(makeContent(String(repeating: "a", count: 120_000)))
        _ = try await storage.upsertItem(makeContent("recent item"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "zzzzx", mode: .fuzzy, sortMode: .relevance, limit: 50, offset: 0)
        )

        XCTAssertTrue(result.items.isEmpty)
        XCTAssertEqual(result.total, 0)
        XCTAssertFalse(result.hasMore)
        XCTAssertEqual(result.coverage, .stagedRefine)
    }

    // MARK: - Edge Cases

    /// FTS and LIKE metacharacters are literal to Exact, and Fuzzy and Fuzzy+ still return every
    /// literal hit instead of failing the query.
    func testSpecialCharactersInQuery() async throws {
        let quotes = try await storage.upsertItem(makeContent("Test with \"quotes\""))
        let star = try await storage.upsertItem(makeContent("Test with * asterisk"))
        let dash = try await storage.upsertItem(makeContent("Test with - dash"))
        await search.invalidateCache()

        let cases: [(query: String, expected: Set<UUID>)] = [
            ("\"", [quotes.id]), ("*", [star.id]), ("-", [dash.id]), ("\"quotes\"", [quotes.id]),
            ("* aster", [star.id]), ("with - d", [dash.id]), ("test\"", []), ("test*", []), ("test-word", []),
        ]
        for (query, expected) in cases {
            let exact = try await search.search(request: SearchRequest(query: query, mode: .exact, limit: 50, offset: 0))
            XCTAssertEqual(Set(exact.items.map(\.id)), expected, "exact \(query)")
            for mode in [SearchMode.fuzzy, .fuzzyPlus] {
                let result = try await search.search(request: SearchRequest(query: query, mode: mode, limit: 50, offset: 0))
                XCTAssertTrue(expected.isSubset(of: Set(result.items.map(\.id))), "\(mode) \(query)")
            }
        }
    }

    func testInvalidRegex() async throws {
        try await populateTestData(count: 5)

        let request = SearchRequest(query: "[invalid(regex", mode: .regex, limit: 50, offset: 0)

        do {
            _ = try await search.search(request: request)
            XCTFail("Should have thrown for invalid regex")
        } catch SearchEngineImpl.SearchError.invalidQuery {
            // Expected
        }
    }

    func testFuzzyPinnedItemsRankFirst() async throws {
        let pinned = try await storage.upsertItem(makeContent("axbyc"))
        try await storage.setPin(pinned.id, pinned: true)
        _ = try await storage.upsertItem(makeContent("abc"))
        await search.invalidateCache()

        let request = SearchRequest(query: "abc", mode: .fuzzy, limit: 10, offset: 0)
        let result = try await search.search(request: request)

        XCTAssertEqual(result.items.first?.id, pinned.id)
    }

    /// Pinned short-query hits rank first on the bounded fallback and again once the short-query
    /// index is built, for ASCII and CJK alike, with the hit outside the recent window.
    func testShortQueryPinnedItemsRankFirst() async throws {
        var pinnedIDs: [String: UUID] = [:]
        for query in ["ab", "数学"] {
            let pinned = try await storage.upsertItem(makeContent("\(query.uppercased()) pinned"))
            try await storage.setPin(pinned.id, pinned: true)
            pinnedIDs[query] = pinned.id
            try await Task.sleep(nanoseconds: 10_000_000)
            _ = try await storage.upsertItem(makeContent("\(query) unpinned"))
        }
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Item \(i) filler"))
        }
        await search.invalidateCache()

        for indexBuilt in [false, true] {
            if indexBuilt {
                await search.debugAwaitShortQueryIndexBuild()
                let health = await search.debugShortQueryIndexHealth()
                XCTAssertTrue(health.isBuilt)
            }
            for (query, pinnedID) in pinnedIDs {
                let result = try await search.search(
                    request: SearchRequest(query: query, mode: .fuzzyPlus, sortMode: .relevance, limit: 10, offset: 0)
                )
                XCTAssertEqual(result.items.first?.id, pinnedID, "\(query) index built: \(indexBuilt)")
            }
        }
    }

    func testShortQueryCandidatesPagingIsDeterministicWithLargeHitSet() async throws {
        var inserted: [ClipboardStoredItem] = []
        inserted.reserveCapacity(30)
        for i in 0..<30 {
            inserted.append(try await storage.upsertItem(makeContent("ab item \(i)")))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .fuzzyPlus, sortMode: .relevance, limit: 5, offset: 10)
        )

        let expectedIDs = [19, 18, 17, 16, 15].map { inserted[$0].id }
        XCTAssertEqual(result.items.map(\.id), expectedIDs)
        XCTAssertTrue(result.hasMore)
    }

    func testShortQueryUsesBoundedFallbackWhileIndexBuildRemainsPending() async throws {
#if DEBUG
        let target = try await storage.upsertItem(makeContent("ab immediate SQL fallback"))
        let pendingBuild = Task.detached(priority: .utility) { () -> Void in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        defer { pendingBuild.cancel() }
        await search.debugInstallPendingShortQueryIndexBuild(pendingBuild)

        let startedAt = CFAbsoluteTimeGetCurrent()
        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .fuzzyPlus, sortMode: .relevance, limit: 10, offset: 0)
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - startedAt

        XCTAssertTrue(result.items.contains(where: { $0.id == target.id }))
        XCTAssertLessThan(elapsed, 0.5, "Short queries must not wait for an indefinitely pending index build")
#else
        throw XCTSkip("Requires DEBUG build for controlled index-build state")
#endif
    }

    func testShortQueryIndexRebuildsAfterTombstones() async throws {
#if !DEBUG
        throw XCTSkip("Requires DEBUG build for index health inspection")
#endif

        for i in 0..<3000 {
            _ = try await storage.upsertItem(makeContent("ab item \(i) filler"))
        }

        await search.invalidateCache()
        _ = try await search.search(request: SearchRequest(query: "ab", mode: .fuzzyPlus, sortMode: .relevance, limit: 10, offset: 0))

        await search.debugAwaitShortQueryIndexBuild()
        var stats = await search.debugShortQueryIndexStats()
        XCTAssertTrue(stats.isBuilt)
        XCTAssertEqual(stats.tombstones, 0)
        XCTAssertEqual(stats.slots, stats.live)

        let toDelete = try await storage.fetchRecent(limit: 900, offset: 0)
        var startedRebuild = false
        for item in toDelete {
            _ = try await storage.softDeleteItem(item.id)
            _ = try await search.search(request: SearchRequest(query: "", mode: .exact, limit: 1))

            let health = await search.debugShortQueryIndexHealth()
            if health.isBuilding {
                startedRebuild = true
                break
            }
        }
        XCTAssertTrue(startedRebuild, "Expected short query index rebuild to start after tombstones threshold")

        await search.debugAwaitShortQueryIndexBuild()
        stats = await search.debugShortQueryIndexStats()
        XCTAssertTrue(stats.isBuilt)
        XCTAssertEqual(stats.tombstones, 0)
        XCTAssertEqual(stats.slots, stats.live)
    }

    func testFuzzySearchSortModesOrderByLastUsedAtOrScore() async throws {
        _ = try await storage.upsertItem(makeContent("abc"))
        try await Task.sleep(nanoseconds: 10_000_000)
        _ = try await storage.upsertItem(makeContent("axbyc"))
        await search.invalidateCache()

        // "axbyc" is newer but a worse fuzzy match than "abc".
        let recent = try await search.search(
            request: SearchRequest(query: "abc", mode: .fuzzy, sortMode: .recent, limit: 10, offset: 0)
        )
        XCTAssertEqual(recent.items.prefix(2).map(\.plainText), ["axbyc", "abc"])
        XCTAssertGreaterThan(recent.items[0].lastUsedAt, recent.items[1].lastUsedAt)
        let relevance = try await search.search(
            request: SearchRequest(query: "abc", mode: .fuzzy, sortMode: .relevance, limit: 10, offset: 0)
        )
        XCTAssertEqual(relevance.items.first?.plainText, "abc")
    }

    func testFuzzyPlusSearchSortModeRelevanceUsesScore() async throws {
        _ = try await storage.upsertItem(makeContent("hello world"))
        try await Task.sleep(nanoseconds: 10_000_000)
        _ = try await storage.upsertItem(makeContent("xx hello yy world"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "hello world", mode: .fuzzyPlus, sortMode: .relevance, limit: 10, offset: 0)
        )
        XCTAssertGreaterThanOrEqual(result.items.count, 2)
        XCTAssertTrue(result.items[0].plainText.localizedCaseInsensitiveContains("hello world"))
    }

    func testShortQueryUsesFullIndexWhenAvailableAndRanksByMatchPosition() async throws {
        let better = try await storage.upsertItem(makeContent("abxxxx"))
        try await Task.sleep(nanoseconds: 10_000_000)
        _ = try await storage.upsertItem(makeContent("xxabxx"))
        await search.invalidateCache()

        // Build the full index with a longer query first, so short queries can reuse it.
        _ = try await search.search(
            request: SearchRequest(query: "abx", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 10, offset: 0)
        )

        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .fuzzy, sortMode: .relevance, limit: 10, offset: 0)
        )
        XCTAssertGreaterThanOrEqual(result.items.count, 2)
        XCTAssertEqual(result.items.first?.id, better.id, "Relevance should prefer earlier match position for short queries")
    }

    func testFullIndexPrefilterSupportsMixedASCIIAndNonASCIICharacters() async throws {
        let target = try await storage.upsertItem(makeContent("a学b"))
        _ = try await storage.upsertItem(makeContent("ab"))
        _ = try await storage.upsertItem(makeContent("学b"))
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "a学b", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 50, offset: 0)
        )
        XCTAssertEqual(result.items.map(\.id), [target.id])
    }

    func testFullIndexUpdatesOnTextChangeWithoutForcingRebuild() async throws {
        let noteOnly = try await storage.upsertItem(makeContent("xxxxxxxx"))
        await search.invalidateCache()

        // Build full index first.
        _ = try await search.search(
            request: SearchRequest(query: "xxx", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 10, offset: 0)
        )

        guard try await storage.updateNote(id: noteOnly.id, note: "ab") != nil else {
            XCTFail("updateNote returned nil")
            return
        }

        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .fuzzy, sortMode: .relevance, limit: 10, offset: 0)
        )
        XCTAssertTrue(result.items.contains { $0.id == noteOnly.id })
    }

    func testShortQueryRelevancePrefersPlainTextMatchesOverNoteMatches() async throws {
        let plainMatch = try await storage.upsertItem(makeContent("ab"))
        try await Task.sleep(nanoseconds: 10_000_000)

        let noteOnly = try await storage.upsertItem(makeContent("xxxxxxxx"))
        _ = try await storage.updateNote(id: noteOnly.id, note: "ab")
        await search.invalidateCache()

        let result = try await search.search(
            request: SearchRequest(query: "ab", mode: .fuzzy, sortMode: .relevance, limit: 10, offset: 0)
        )
        XCTAssertGreaterThanOrEqual(result.items.count, 2)
        XCTAssertEqual(result.items.first?.id, plainMatch.id)
    }

    func testShortQuerySearchesFullHistoryWithoutPrefilter() async throws {
        let target = try await storage.upsertItem(makeContent("zz_target_oldest"))
        for i in 0..<2001 {
            _ = try await storage.upsertItem(makeContent("Item \(i)"))
        }
        await search.invalidateCache()

        let result = try await search.search(request: SearchRequest(query: "zz", mode: .fuzzy, limit: 50, offset: 0))
        XCTAssertTrue(result.items.contains(where: { $0.id == target.id }))
        XCTAssertEqual(result.coverage, .complete)

        let forced = try await search.search(
            request: SearchRequest(query: "zz", mode: .fuzzy, forceFullFuzzy: true, limit: 50, offset: 0)
        )
        XCTAssertTrue(forced.items.contains(where: { $0.id == target.id }))
        XCTAssertEqual(forced.coverage, .complete)
    }

    // MARK: - Search SQLGolden

    /// Short-query paging on hand-built rows: `last_used_at` ties and the relevance prefix cut keep
    /// one order across the SQL scan, the short-query index and the full index, and next pages reread
    /// after a commit.

    private struct Row {
        let number: Int
        let text: String
        var note: String?
        let app: String
        let type: ClipboardItemType
        let t: TimeInterval
        var pinned = false
    }

    private static let sameTimeRows: [Row] = [
        Row(number: 1, text: "xxab", app: "com.a", type: .text, t: 300),
        Row(number: 2, text: "xab", app: "com.a", type: .text, t: 300),
        Row(number: 3, text: "ab best", app: "com.a", type: .text, t: 300),
        Row(number: 4, text: "ab pinned", app: "com.a", type: .text, t: 10, pinned: true),
        Row(number: 5, text: "ab best", app: "com.a", type: .text, t: 200),
        Row(number: 6, text: "xxab", app: "com.a", type: .text, t: 200),
        Row(number: 7, text: "zzz", app: "com.a", type: .text, t: 250),
        Row(number: 8, text: "xab", app: "com.a", type: .text, t: 200),
        Row(number: 9, text: "xab", app: "com.a", type: .text, t: 100),
        Row(number: 10, text: "ab x", app: "com.a", type: .text, t: 100),
        Row(number: 11, text: "zz", note: "ab in the note", app: "com.a", type: .text, t: 50),
    ]
    private static let sameTimeRecentOrder = [4, 3, 2, 1, 5, 8, 6, 10, 9, 11]

    // Plain texts around the 4 KB prefix that the short-query path reads first: an "ab" score is
    // 19 minus the first match's UTF-16 offset in `plain + "\n" + note`.
    private static let prefixRows: [Row] = [
        Row(number: 1, text: "ab start", app: "com.a", type: .text, t: 100),
        Row(number: 2, text: String(repeating: "x", count: 5000) + "ab", app: "com.a", type: .text, t: 200),
        // The match spans the 4096-byte cut.
        Row(number: 3, text: String(repeating: "x", count: 4095) + "ab", app: "com.b", type: .text, t: 300),
        // Multibyte characters before the cut: it moves back to two ASCII bytes.
        Row(number: 4, text: String(repeating: "x", count: 4090) + "ééé" + "ab", app: "com.a", type: .text, t: 350),
        Row(number: 5, text: String(repeating: "x", count: 5000), note: "ab", app: "com.a", type: .text, t: 150),
        // No two ASCII bytes in the first 4 KB to cut between.
        Row(number: 6, text: String(repeating: "数", count: 2000) + "ab", app: "com.b", type: .text, t: 250),
        Row(number: 7, text: String(repeating: "x", count: 6000) + "ab", app: "com.a", type: .text, t: 50, pinned: true),
        Row(number: 8, text: "xab", app: "com.a", type: .text, t: 120),
        Row(number: 9, text: "xxab", app: "com.b", type: .text, t: 130),
        Row(number: 10, text: "zzz", app: "com.a", type: .text, t: 400),
        // "é" queries: a combining mark right after the cut, a match spanning it, decomposed forms.
        Row(number: 11, text: String(repeating: "x", count: 4094) + "é\u{323} é", app: "com.b", type: .text, t: 410),
        Row(number: 12, text: String(repeating: "x", count: 4095) + "é", app: "com.a", type: .text, t: 420),
        Row(number: 13, text: String(repeating: "x", count: 5000) + "e\u{301}", app: "com.a", type: .text, t: 430),
        Row(number: 14, text: "é first", app: "com.a", type: .text, t: 440),
        // A hit late in the prefix, and a row the prefix leaves undecided that outranks it.
        Row(number: 15, text: String(repeating: "x", count: 3999) + "ab", app: "com.a", type: .text, t: 460),
        Row(
            number: 16,
            text: String(repeating: "数", count: 1300) + "xx" + String(repeating: "数", count: 60) + "ab"
                + String(repeating: "数", count: 10),
            app: "com.b",
            type: .text,
            t: 470
        ),
    ]
    private static let prefixRelevanceOrder = [7, 1, 8, 9, 16, 6, 15, 4, 3, 2, 5]

    private static func uuid(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", number))!
    }

    private static func number(_ id: UUID) -> String {
        String(Int(id.uuidString.suffix(12), radix: 16) ?? -1)
    }

    func testRecentShortQueryPagesKeepSameTimeRowsInScoreOrder() async throws {
        let dbPath = try makeFixtureDatabase(Self.sameTimeRows)

        let scanEngine = SearchEngineImpl(dbPath: dbPath)
        try await scanEngine.open()
        try await assertRecentWindows(scanEngine, path: "scan")
        await scanEngine.close()

        #if DEBUG
        let shortEngine = SearchEngineImpl(dbPath: dbPath)
        try await shortEngine.open()
        await shortEngine.debugStartShortQueryIndexBuild(force: true)
        await shortEngine.debugAwaitShortQueryIndexBuild()
        let shortHealth = await shortEngine.debugShortQueryIndexHealth()
        XCTAssertTrue(shortHealth.isBuilt)
        try await assertRecentWindows(shortEngine, path: "short")
        await shortEngine.close()
        #endif

        // A longer query builds the full index, which then serves the short query.
        let fullEngine = SearchEngineImpl(dbPath: dbPath)
        try await fullEngine.open()
        _ = try await fullEngine.search(request: SearchRequest(query: "abc", mode: .fuzzy))
        #if DEBUG
        let fullHealth = await fullEngine.debugFullIndexHealth()
        XCTAssertTrue(fullHealth.isBuilt)
        #endif
        try await assertRecentWindows(fullEngine, path: "full")
        await fullEngine.close()
    }

    func testRelevanceShortQueryPagesAgreeAcrossThePrefixCut() async throws {
        let dbPath = try makeFixtureDatabase(Self.prefixRows)
        var engines: [(String, SearchEngineImpl)] = []
        let scanEngine = SearchEngineImpl(dbPath: dbPath)
        try await scanEngine.open()
        engines.append(("scan", scanEngine))
        #if DEBUG
        let shortEngine = SearchEngineImpl(dbPath: dbPath)
        try await shortEngine.open()
        await shortEngine.debugStartShortQueryIndexBuild(force: true)
        await shortEngine.debugAwaitShortQueryIndexBuild()
        let shortHealth = await shortEngine.debugShortQueryIndexHealth()
        XCTAssertTrue(shortHealth.isBuilt)
        engines.append(("short", shortEngine))
        #endif
        // A full pass builds the full index, which then serves the short queries.
        let fullEngine = SearchEngineImpl(dbPath: dbPath)
        try await fullEngine.open()
        _ = try await fullEngine.search(request: SearchRequest(query: "abc", mode: .fuzzy, forceFullFuzzy: true))
        #if DEBUG
        let fullHealth = await fullEngine.debugFullIndexHealth()
        XCTAssertTrue(fullHealth.isBuilt)
        #endif
        engines.append(("full", fullEngine))

        // The full index's String scorer is every path's reference, on every window and filter.
        var reference: [String: [String]] = [:]
        for (path, engine) in engines.reversed() {
            for query in ["ab", "é"] {
                var pages: [String] = []
                for limit in 1...3 {
                    for offset in 0...Self.prefixRows.count {
                        let result = try await engine.search(
                            request: SearchRequest(query: query, mode: .fuzzy, sortMode: .relevance, limit: limit, offset: offset)
                        )
                        let ids = result.items.map { Self.number($0.id) }.joined(separator: ",")
                        pages.append("\(query) limit \(limit) offset \(offset): [\(ids)] more=\(result.hasMore)")
                    }
                }
                for app in ["com.a", "com.b"] {
                    let result = try await engine.search(
                        request: SearchRequest(query: query, mode: .fuzzy, sortMode: .relevance, appFilter: app, limit: 50)
                    )
                    pages.append("\(query) \(app): [\(result.items.map { Self.number($0.id) }.joined(separator: ","))]")
                }
                if let expected = reference[query] {
                    XCTAssertEqual(pages, expected, "\(path) \(query)")
                } else {
                    reference[query] = pages
                }
            }
            await engine.close()
        }

        // And "ab" against the order its scores give.
        let order = Self.prefixRelevanceOrder
        func ids(_ numbers: some Sequence<Int>) -> String { numbers.map(String.init).joined(separator: ",") }
        var expected: [String] = []
        for limit in 1...3 {
            for offset in 0...Self.prefixRows.count {
                expected.append("ab limit \(limit) offset \(offset): [\(ids(order.dropFirst(offset).prefix(limit)))] more=\(offset + limit < order.count)")
            }
        }
        for app in ["com.a", "com.b"] {
            expected.append("ab \(app): [\(ids(order.filter { Self.prefixRows[$0 - 1].app == app }))]")
        }
        XCTAssertEqual(reference["ab"], expected)
    }

    func testRecentShortQueryNextPageRestartsAfterACommit() async throws {
        let dbPath = try makeFixtureDatabase(Self.sameTimeRows)
        let engine = SearchEngineImpl(dbPath: dbPath)
        try await engine.open()
        func page(offset: Int) async throws -> [String] {
            try await engine.search(
                request: SearchRequest(query: "ab", mode: .fuzzy, sortMode: .recent, limit: 2, offset: offset)
            ).items.map { Self.number($0.id) }
        }

        let first = try await page(offset: 0)
        XCTAssertEqual(first, ["4", "3"])
        // Row 11, the oldest hit, is used again and becomes the newest unpinned row.
        let writer = try SQLiteConnection(path: dbPath, flags: SQLITE_OPEN_READWRITE)
        try writer.execute("UPDATE clipboard_items SET last_used_at = 1000 WHERE id = '\(Self.uuid(11).uuidString)'")
        try writer.execute("UPDATE scopy_meta SET mutation_seq = mutation_seq + 1 WHERE id = 1")
        writer.close()
        let second = try await page(offset: 2)
        XCTAssertEqual(second, ["3", "2"], "the next page must come from the committed order")
        await engine.close()
    }

    func testRelevanceShortQueryScoresAreReadAgainAfterACommit() async throws {
        let dbPath = try makeFixtureDatabase(Self.sameTimeRows)
        let engine = SearchEngineImpl(dbPath: dbPath)
        try await engine.open()
        func page(offset: Int) async throws -> [String] {
            try await engine.search(
                request: SearchRequest(query: "ab", mode: .fuzzy, sortMode: .relevance, limit: 2, offset: offset)
            ).items.map { Self.number($0.id) }
        }

        // Pinned 4, then score 19 newest first: 3, 5, 10; score 18: 2, 8, 9.
        let first = try await page(offset: 0)
        let second = try await page(offset: 2)
        XCTAssertEqual(first, ["4", "3"])
        XCTAssertEqual(second, ["5", "10"])
        // Row 7 now starts with "ab" and was used last, so it ranks right after the pinned row.
        let writer = try SQLiteConnection(path: dbPath, flags: SQLITE_OPEN_READWRITE)
        try writer.execute(
            "UPDATE clipboard_items SET plain_text = 'ab new', last_used_at = 400 WHERE id = '\(Self.uuid(7).uuidString)'"
        )
        try writer.execute("UPDATE scopy_meta SET mutation_seq = mutation_seq + 1 WHERE id = 1")
        writer.close()
        let firstAgain = try await page(offset: 0)
        let secondAgain = try await page(offset: 2)
        XCTAssertEqual(firstAgain, ["4", "7"], "the page must come from the committed scores")
        XCTAssertEqual(secondAgain, ["3", "5"])
        await engine.close()
    }

    // ASCII words that the short index's bigrams narrow, beside what a substring of whole
    // characters must not lose to them: canonical stand-ins for ";" (U+037E), "`" (U+1FEF) and "K"
    // (the Kelvin sign), combining marks, joiners, ignorables, ligatures and CR LF. A lone ";" or
    // "`" lets a row with only the stand-in pass the full index's character filter.
    private static let bigramPieces = [
        "config", "CONFIG", "con", "fig", "Con fig", "co;nf", "co\u{37E}nf", "a`b", "a\u{1FEF}b",
        "\u{212A}ey", "key", "KEY", "ke\u{301}y", "k\u{200D}ey", "ke\u{AD}y", "e\u{200B}y", "c\u{307}on",
        "\u{130}on", "\u{FB01}g", "\r\n", " ", "-", "x", "ion", "数据", ";", "`",
    ]

    func testFuzzyPlusFullIndexFindsTheSameRowsThroughTheShortIndexBigrams() async throws {
        #if DEBUG
        var state: UInt64 = 1
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        func piece() -> String { Self.bigramPieces[next(Self.bigramPieces.count)] }
        let rows = (1...400).map { number in
            Row(
                number: number,
                text: (0..<next(12)).map { _ in piece() }.joined(),
                note: next(4) == 0 ? piece() + piece() : nil,
                app: "com.a",
                type: .text,
                t: TimeInterval(next(40))
            )
        }
        let dbPath = try makeFixtureDatabase(rows)

        // Below the short index's corpus size, only a forced build creates it.
        let plainEngine = SearchEngineImpl(dbPath: dbPath)
        try await plainEngine.open()
        let bigramEngine = SearchEngineImpl(dbPath: dbPath)
        try await bigramEngine.open()
        await bigramEngine.debugStartShortQueryIndexBuild(force: true)
        await bigramEngine.debugAwaitShortQueryIndexBuild()
        let plainHealth = await plainEngine.debugShortQueryIndexHealth()
        let bigramHealth = await bigramEngine.debugShortQueryIndexHealth()
        XCTAssertFalse(plainHealth.isBuilt)
        XCTAssertTrue(bigramHealth.isBuilt)

        let queries = [
            "config", "con", "fig", "onf", "nfi", "co;nf", "o;n", "a`b", "key", "ion", "con fig", "fig con",
            "a key", "co fig", "数据 config", "x con",
        ]
        var matchedQueries = 0
        // Fuzzy mode and fuzzy+ words under three characters match as subsequences: no bigram applies.
        for mode in [SearchMode.fuzzyPlus, .fuzzy] {
            for query in queries {
                for sortMode in [SearchSortMode.relevance, .recent] {
                    let request = SearchRequest(query: query, mode: mode, sortMode: sortMode, limit: 500, offset: 0)
                    let label = "\(mode) \"\(query)\" \(sortMode)"
                    let plain = try await plainEngine.search(request: request)
                    let narrowed = try await bigramEngine.search(request: request)
                    XCTAssertEqual(narrowed.items.map(\.id), plain.items.map(\.id), label)
                    XCTAssertEqual(narrowed.total, plain.total, label)
                    XCTAssertEqual(narrowed.hasMore, plain.hasMore, label)
                    if !plain.items.isEmpty { matchedQueries += 1 }
                }
            }
        }
        XCTAssertGreaterThan(matchedQueries, 2 * queries.count)
        await plainEngine.close()
        await bigramEngine.close()
        #endif
    }

    /// Every window, in deepening order, has the reference order's rows, `hasMore`, and a total that
    /// is exact on the last page and otherwise exact or unknown.
    private func assertRecentWindows(_ engine: SearchEngineImpl, path: String) async throws {
        let expected = Self.sameTimeRecentOrder
        for limit in 1...3 {
            for offset in 0..<expected.count {
                let result = try await engine.search(
                    request: SearchRequest(query: "ab", mode: .fuzzy, sortMode: .recent, limit: limit, offset: offset)
                )
                let window = "\(path) limit \(limit) offset \(offset)"
                XCTAssertEqual(
                    result.items.map { Self.number($0.id) },
                    expected.dropFirst(offset).prefix(limit).map(String.init),
                    window
                )
                XCTAssertEqual(result.hasMore, offset + limit < expected.count, window)
                if result.hasMore {
                    XCTAssertTrue([-1, expected.count].contains(result.total), window)
                } else {
                    XCTAssertEqual(result.total, expected.count, window)
                }
            }
        }
    }

    private func makeFixtureDatabase(_ rows: [Row]) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-sql-golden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("clipboard.db").path

        let connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { connection.close() }
        try SQLiteMigrations.migrateIfNeeded(connection)

        do {
            let insert = try connection.prepare(
                """
                INSERT INTO clipboard_items
                    (id, type, content_hash, plain_text, note, app_bundle_id, created_at, last_used_at,
                     use_count, is_pinned, size_bytes)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
                """
            )
            for row in rows {
                insert.reset()
                try insert.bindText(Self.uuid(row.number).uuidString, at: 1)
                try insert.bindText(row.type.rawValue, at: 2)
                try insert.bindText("hash-\(row.number)", at: 3)
                try insert.bindText(row.text, at: 4)
                try insert.bindText(row.note, at: 5)
                try insert.bindText(row.app, at: 6)
                try insert.bindDouble(row.t, at: 7)
                try insert.bindDouble(row.t, at: 8)
                try insert.bindInt(row.pinned ? 1 : 0, at: 9)
                try insert.bindInt(row.text.utf8.count, at: 10)
                XCTAssertFalse(try insert.step())
            }
        }
        return path
    }

    // MARK: - Full Index Cold Build

    /// A row the index cannot decode fails the cold build; publishing the index without it would
    /// make fuzzy results silently incomplete.
    func testUndecodableRowFailsColdBuildInsteadOfPublishingPartialIndex() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-cold-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("clipboard.db").path

        let connection = try SQLiteConnection(path: dbPath, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SQLiteMigrations.migrateIfNeeded(connection)
        for (id, type) in [("00000000-0000-4000-8000-000000000001", "text"), ("00000000-0000-4000-8000-000000000002", "bogus")] {
            try connection.execute(
                """
                INSERT INTO clipboard_items (id, type, content_hash, plain_text, created_at, last_used_at, size_bytes)
                VALUES ('\(id)', '\(type)', 'hash-\(id)', 'alpha \(type)', 1, 1, 10)
                """
            )
        }
        connection.close()

        let search = SearchEngineImpl(dbPath: dbPath)
        try await search.open()
        do {
            _ = try await search.search(
                request: SearchRequest(query: "alpha", mode: .fuzzy, forceFullFuzzy: true, limit: 10, offset: 0)
            )
            XCTFail("A cold build over an undecodable row must fail")
        } catch is CancellationError {
            XCTFail("The build failed, it was not cancelled")
        } catch {}
        #if DEBUG
        let health = await search.debugFullIndexHealth()
        XCTAssertFalse(health.isBuilt)
        #endif
        await search.close()
    }

    // MARK: - Full Index Warmup Continuity

    /// The full index is independent of the query, so typing must keep one interactive warm-up
    /// build running instead of cancel/restarting it per keystroke (which starved the build and
    /// forced repeated full-table scans on heavy corpora).

    func testTypingDifferentQueriesKeepsOneInteractiveWarmupBuild() async throws {
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-warmup-continuity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            // ≥ 2000 items qualifies the corpus for background warm-up; one long item makes it
            // "heavy" so fuzzy queries take the staged interactive path that triggers warm-up.
            for i in 0..<2_050 {
                try await upsertText(storage: storage, text: "warm item \(i)")
            }
            try await upsertText(storage: storage, text: String(repeating: "x", count: 120_000))

            let search = SearchEngineImpl(dbPath: dbPath)
            try await search.open()
            do {
                await search.prepareSearchSession()
                let onOpen = await search.debugFullIndexBuildGeneration()
                XCTAssertGreaterThan(onOpen, 0)
                await search.prepareSearchSession()
                _ = try await search.search(
                    request: SearchRequest(query: "warm", mode: .fuzzy, limit: 50, offset: 0)
                )
                let generationAfterFirstQuery = await search.debugFullIndexBuildGeneration()
                XCTAssertEqual(generationAfterFirstQuery, onOpen, "Panel reopens and typing share one warmup")

                _ = try await search.search(
                    request: SearchRequest(query: "warmi", mode: .fuzzy, limit: 50, offset: 0)
                )
                _ = try await search.search(
                    request: SearchRequest(query: "warmit", mode: .fuzzy, limit: 50, offset: 0)
                )
                let generationAfterTyping = await search.debugFullIndexBuildGeneration()
                XCTAssertEqual(
                    generationAfterTyping, generationAfterFirstQuery,
                    "Typing must reuse the in-flight warm-up build instead of cancel/restarting it"
                )

                await search.debugAwaitFullIndexBuild()
                let health = await search.debugFullIndexHealth()
                XCTAssertTrue(health.isBuilt)
                await search.close()
            } catch {
                await search.close()
                throw error
            }
            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    private func upsertText(storage: StorageService, text: String) async throws {
        let content = ClipboardMonitor.ClipboardContent(
            type: .text,
            plainText: text,
            payload: .none,
            appBundleID: "com.test.app",
            contentHash: "hash-\(UUID().uuidString)",
            sizeBytes: text.utf8.count
        )
        _ = try await storage.upsertItem(content)
    }

    // MARK: - Full Index Tombstone Upsert Stale

    func testFullIndexMarksStaleAfterUpsertTombstonesAndRebuildsInBackground() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-upsert-tombstone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path
        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        var search: SearchEngineImpl?
        do {
            var firstItem: ClipboardStoredItem?
            for i in 0..<64 {
                let text = "item \(i)"
                let content = ClipboardMonitor.ClipboardContent(
                    type: .text,
                    plainText: text,
                    payload: .none,
                    appBundleID: "com.test.app",
                    contentHash: "hash-\(i)-\(UUID().uuidString)",
                    sizeBytes: text.utf8.count
                )
                let inserted = try await storage.upsertItem(content)
                if firstItem == nil { firstItem = inserted }
            }

            guard let target = firstItem else {
                XCTFail("Failed to insert seed item")
                await storage.close()
                return
            }

            let engine = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
            search = engine
            try await engine.open()

            // Build full index first.
            _ = try await engine.search(request: SearchRequest(query: "item", mode: .fuzzy, sortMode: .relevance, forceFullFuzzy: true, limit: 10, offset: 0))
            var health = await engine.debugFullIndexHealth()
            XCTAssertTrue(health.isBuilt)
            XCTAssertFalse(health.isStale)
            XCTAssertEqual(health.slots, 64)
            XCTAssertEqual(health.tombstones, 0)

            // Repeated note updates should create tombstones; once past threshold, index should be marked stale and rebuilt.
            for i in 0..<64 {
                guard try await storage.updateNote(id: target.id, note: "note \(i)") != nil else {
                    XCTFail("updateNote returned nil")
                    break
                }
                _ = try await engine.search(request: SearchRequest(query: "", mode: .exact, limit: 1))

                let build = await engine.debugFullIndexBuildHealth()
                if build { break }
            }

            await engine.debugAwaitFullIndexBuild()

            health = await engine.debugFullIndexHealth()
            XCTAssertTrue(health.isBuilt)
            XCTAssertFalse(health.isStale)
            XCTAssertEqual(health.slots, 64)
            XCTAssertEqual(health.tombstones, 0)

            await engine.close()
            search = nil
            await storage.close()
        } catch {
            if let search {
                await search.close()
            }
            await storage.close()
            throw error
        }
    }

    // MARK: - Search Index Maintenance

    /// One reader's reset must not consume the cleanup facts another reader needs to maintain
    /// its indexes incrementally.
    func testCommittedCleanupSurvivesAnotherReaderInvalidation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-index-maintenance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        var inserted: [ClipboardStoredItem] = []
        for i in 0..<100 {
            let text = "maintained entry \(i)"
            inserted.append(try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: text,
                payload: .none,
                appBundleID: "com.test.app",
                contentHash: "maintained-\(i)",
                sizeBytes: text.utf8.count
            )))
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        let search = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
        try await search.open()
        let otherReader = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
        try await otherReader.open()
        await search.debugStartShortQueryIndexBuild(force: true)
        await search.debugAwaitShortQueryIndexBuild()
        let everything = SearchRequest(query: "maintained", mode: .fuzzy, forceFullFuzzy: true, limit: 200, offset: 0)
        _ = try await search.search(request: everything)
        let builtHealth = await search.debugFullIndexHealth()
        XCTAssertTrue(builtHealth.isBuilt)

        var policy = StorageService.CleanupPolicy()
        policy.maxItems = 90
        let cleanup = try await storage.performCleanup(mode: .light, policy: policy)
        XCTAssertEqual(cleanup.deletedItemIDs.count, 10)
        await otherReader.invalidateCache()
        _ = try await search.search(request: SearchRequest(query: "", mode: .exact, limit: 1))

        let fullHealth = await search.debugFullIndexHealth()
        XCTAssertTrue(fullHealth.isBuilt)
        XCTAssertEqual(fullHealth.tombstones, 10)
        let shortStats = await search.debugShortQueryIndexStats()
        XCTAssertTrue(shortStats.isBuilt)
        XCTAssertEqual(shortStats.tombstones, 10)

        let found = Set(try await search.search(request: everything).items.map(\.id))
        let deleted = Set(cleanup.deletedItemIDs)
        XCTAssertTrue(found.isDisjoint(with: deleted))
        XCTAssertEqual(found, Set(inserted.map(\.id)).subtracting(deleted))

        await search.close()
        await otherReader.close()
        await storage.close()
    }

    // MARK: - Search Session Memory

    /// After an idle trim releases the full index, the next session reloads it and sees new rows.
    func testIdleTrimReleasesFullIndexAndNextSearchRestoresIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-session-memory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbPath = directory.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        func content(_ text: String) -> ClipboardMonitor.ClipboardContent {
            ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: text,
                payload: .none,
                appBundleID: "com.test.app",
                contentHash: "hash-\(text)",
                sizeBytes: text.utf8.count
            )
        }
        for i in 0..<50 {
            _ = try await storage.upsertItem(content("session entry \(i)"))
        }

        let search = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
        try await search.open()
        func fullFuzzy(_ query: String) -> SearchRequest {
            SearchRequest(query: query, mode: .fuzzy, forceFullFuzzy: true, limit: 100, offset: 0)
        }
        _ = try await search.search(request: fullFuzzy("session"))
        let built = await search.debugFullIndexHealth()
        XCTAssertTrue(built.isBuilt)

        await search.trimSessionMemory(.idle)
        let trimmed = await search.debugFullIndexHealth()
        XCTAssertFalse(trimmed.isBuilt)

        let added = try await storage.upsertItem(content("session zebra"))

        let result = try await search.search(request: fullFuzzy("zebra"))
        XCTAssertEqual(result.items.map(\.id), [added.id])
        let restored = await search.debugFullIndexHealth()
        XCTAssertTrue(restored.isBuilt)
        let source = await search.debugFullIndexLastSnapshotSource()
        XCTAssertTrue(["diskCache", "database"].contains(source), "unexpected source \(String(describing: source))")

        await search.close()
        await storage.close()
    }

    // MARK: - Search Build Lifetime

    func testCloseJoinsBuildCancelledByEarlierInvalidation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-search-close-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("clipboard.db").path
        let repository = SQLiteClipboardRepository(dbPath: path)
        try await repository.open()
        let engine = SearchEngineImpl(dbPath: path, commitJournal: repository.commitJournal)
        try await engine.open()

        let retired = ControlledSearchBuild()
        let retiredCancelled = expectation(description: "The first build was cancelled")
        let retiredTask = Task.detached {
            await withTaskCancellationHandler {
                await retired.run()
            } onCancel: {
                retiredCancelled.fulfill()
            }
        }
        await retired.waitUntilRunning()
        await engine.debugInstallPendingShortQueryIndexBuild(retiredTask)
        await engine.invalidateCache()
        await fulfillment(of: [retiredCancelled], timeout: 2)

        let active = ControlledSearchBuild()
        let closeEntered = expectation(description: "Close cancelled the current build")
        let activeTask = Task.detached {
            await withTaskCancellationHandler {
                await active.run()
            } onCancel: {
                closeEntered.fulfill()
            }
        }
        await active.waitUntilRunning()
        await engine.debugInstallPendingShortQueryIndexBuild(activeTask)
        let returned = expectation(description: "Close returned before the retired worker finished")
        returned.isInverted = true
        let closeTask = Task {
            await engine.close()
            returned.fulfill()
        }
        await fulfillment(of: [closeEntered], timeout: 2)
        do {
            try await engine.open()
            XCTFail("Open must not enter a closing engine")
        } catch SearchEngineImpl.SearchError.databaseNotOpen {
        }
        let secondReturned = expectation(description: "A concurrent close must join the first close")
        secondReturned.isInverted = true
        let secondClose = Task {
            await engine.close()
            secondReturned.fulfill()
        }
        await active.release()
        await activeTask.value
        // The active worker ended, but the earlier invalidation still owns real unfinished work.
        await fulfillment(of: [returned, secondReturned], timeout: 0.05)
        await retired.release()
        await closeTask.value
        await secondClose.value
        try await engine.open()
        let reopened = try await engine.search(request: SearchRequest(query: "", mode: .exact))
        XCTAssertTrue(reopened.items.isEmpty)
        await engine.close()
        await repository.close()
    }

    // MARK: - Helpers

    private func populateTestData(count: Int = 50) async throws {
        for i in 0..<count {
            let text: String
            if i % 3 == 0 {
                text = "Hello World Item \(i)"
            } else if i % 3 == 1 {
                text = "Test Item \(i) with some data"
            } else {
                text = "Item \(i) random content xyz"
            }
            _ = try await storage.upsertItem(makeContent(text))
        }
        await search.invalidateCache()
    }

    private static func makeSharedInMemoryDatabasePath() -> String {
        "file:scopy_test_\(UUID().uuidString)?mode=memory&cache=shared"
    }

    private func makeContent(
        _ text: String,
        type: ClipboardItemType = .text,
        app: String = "com.test.app"
    ) -> ClipboardMonitor.ClipboardContent {
        ClipboardMonitor.ClipboardContent(
            type: type,
            plainText: text,
            payload: .none,
            appBundleID: app,
            contentHash: String(text.hashValue),
            sizeBytes: text.utf8.count
        )
    }

    private func highlightedText(_ fragment: SearchMatchFragment) -> [String] {
        let characters = Array(fragment.text)
        return fragment.highlightedRanges.map { range in
            String(characters[range.offset..<(range.offset + range.length)])
        }
    }
}
