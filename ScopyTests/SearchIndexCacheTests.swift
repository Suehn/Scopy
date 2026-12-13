import XCTest
@testable import ScopyKit

/// The full-index and short-query-index disk caches: what a reload trusts, what it rejects, and
/// how a rejected or stale cache falls back to the database.
@MainActor
final class SearchIndexCacheTests: XCTestCase {
    // MARK: - Full Index Disk Cache Hardening

    private typealias DiskCachePaths = (cachePath: String, checksumPath: String, metadataPath: String)

    func testDiskCacheHitReportsDiskCacheReason() async throws {
        try await withSeededDatabase { dbPath, _ in
            _ = try await buildFullIndexDiskCache(dbPath: dbPath)

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "diskCache")
            XCTAssertEqual(result.reason, "disk_cache_hit")
        }
    }

    func testMissingMetadataBootstrapsLegacyCacheWithoutDatabaseRebuild() async throws {
        try await withSeededDatabase { dbPath, _ in
            let paths = try await buildFullIndexDiskCache(dbPath: dbPath)
            try? FileManager.default.removeItem(atPath: paths.metadataPath)

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "diskCache")
            XCTAssertEqual(result.reason, "disk_cache_hit")
            XCTAssertTrue(FileManager.default.fileExists(atPath: paths.metadataPath))
        }
    }

    func testFingerprintMismatchFallsBackBeforePayloadValidation() async throws {
        try await withSeededDatabase { dbPath, storage in
            let paths = try await buildFullIndexDiskCache(dbPath: dbPath)
            try corruptCachePayload(at: paths.cachePath)

            let changedText = "item mutated after cache build"
            let changedContent = ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: changedText,
                payload: .none,
                appBundleID: "com.test.app",
                contentHash: "hash-mutated-\(UUID().uuidString)",
                sizeBytes: changedText.utf8.count
            )
            _ = try await storage.upsertItem(changedContent)

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "database")
            XCTAssertEqual(result.reason, "fingerprint_mismatch")
        }
    }

    func testFileChurnWithoutMutationDoesNotInvalidateFullIndexDiskCache() async throws {
        try await withSeededDatabase { dbPath, _ in
            _ = try await buildFullIndexDiskCache(dbPath: dbPath)

            // Simulate quit-time file churn: a WAL checkpoint plus attribute drift on every DB
            // file. Logical content (scopy_meta.mutation_seq) is unchanged, so the cache must
            // stay valid — invalidating here was the production cold-start-rebuild bug.
            let connection = try SQLiteConnection(
                path: dbPath,
                flags: SQLiteConnection.openFlags(for: dbPath, readOnly: false)
            )
            connection.walCheckpointPassive()
            connection.close()
            for path in [dbPath, "\(dbPath)-wal", "\(dbPath)-shm"] where FileManager.default.fileExists(atPath: path) {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(1234)],
                    ofItemAtPath: path
                )
            }

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "diskCache")
            XCTAssertEqual(result.reason, "disk_cache_hit")
        }
    }

    func testTombstoneStaleMetadataSkipsPayloadLoad() async throws {
        try await withSeededDatabase { dbPath, _ in
            let paths = try await buildFullIndexDiskCache(dbPath: dbPath)
            try mutateMetadata(at: paths.metadataPath) { root in
                root["itemCount"] = 128
                root["tombstoneCount"] = 48
                root["tombstoneRatio"] = 48.0 / 128.0
            }
            try corruptCachePayload(at: paths.cachePath)

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "database")
            XCTAssertEqual(result.reason, "tombstone_stale")
        }
    }

    func testChecksumMismatchFallsBackToDatabaseWithExplicitReason() async throws {
        try await withSeededDatabase { dbPath, _ in
            let paths = try await buildFullIndexDiskCache(dbPath: dbPath)
            try corruptCachePayload(at: paths.cachePath)

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "database")
            XCTAssertEqual(result.reason, "checksum_mismatch")
        }
    }

    func testInvalidPostingsStillFallBackWithPayloadInvalidReason() async throws {
        try await withSeededDatabase { dbPath, _ in
            let paths = try await buildFullIndexDiskCache(dbPath: dbPath)
            try corruptPostingsKeepingChecksumConsistent(cachePath: paths.cachePath, checksumPath: paths.checksumPath)

            let result = try await runRefineSearch(dbPath: dbPath)
            XCTAssertEqual(result.source, "database")
            XCTAssertEqual(result.reason, "payload_invalid")
        }
    }

    func testOlderCacheCatchesUpThroughTheCommitJournalInsteadOfRebuilding() async throws {
        try await withSeededDatabase { dbPath, storage in
            _ = try await buildFullIndexDiskCache(dbPath: dbPath, journal: storage.commitJournal)
            let added = try await storage.upsertItem(makeTextContent("item added after the cache"))
            let removed = try await storage.fetchRecent(limit: 200, offset: 0).first { $0.plainText == "item 7" }
            let removedItem = try XCTUnwrap(removed)
            _ = try await storage.softDeleteItem(removedItem.id)

            let result = try await runRefineSearch(dbPath: dbPath, journal: storage.commitJournal, query: "item")
            XCTAssertEqual(result.source, "diskCache")
            XCTAssertEqual(result.reason, "disk_cache_hit")
            XCTAssertTrue(result.ids.contains(added.id), "The replayed insert is searchable")
            XCTAssertFalse(result.ids.contains(removedItem.id), "The replayed deletion is applied")
            XCTAssertEqual(result.ids.count, 128)
        }
    }

    func testOlderCacheWithoutJournalCoverageRebuildsFromDatabase() async throws {
        try await withSeededDatabase { dbPath, storage in
            _ = try await buildFullIndexDiskCache(dbPath: dbPath, journal: storage.commitJournal)
            _ = try await storage.upsertItem(makeTextContent("item added after the cache"))
            // A journal that starts after the cache's commit cannot bridge the gap.
            let laterJournal = StorageCommitJournal()
            laterJournal.reset(to: storage.commitJournal.currentMutationSeq)

            let result = try await runRefineSearch(dbPath: dbPath, journal: laterJournal, query: "item")
            XCTAssertEqual(result.source, "database")
            XCTAssertEqual(result.reason, "fingerprint_mismatch")
        }
    }

    func testOlderCorruptCacheStillFailsItsChecksumBeforeCatchingUp() async throws {
        try await withSeededDatabase { dbPath, storage in
            let paths = try await buildFullIndexDiskCache(dbPath: dbPath, journal: storage.commitJournal)
            try corruptCachePayload(at: paths.cachePath)
            _ = try await storage.upsertItem(makeTextContent("item added after the cache"))

            let result = try await runRefineSearch(dbPath: dbPath, journal: storage.commitJournal, query: "item")
            XCTAssertEqual(result.source, "database")
            XCTAssertEqual(result.reason, "checksum_mismatch")
        }
    }

    func testDiscardedCachesStayDeletedUntilTheIndexHasAppliedTheDeletion() async throws {
        try await withSeededDatabase { dbPath, storage in
            let secret = try await storage.upsertItem(makeTextContent("item secret text"))
            let search = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
            try await search.open()
            _ = try await search.search(
                request: SearchRequest(query: "secret", mode: .fuzzy, forceFullFuzzy: true, limit: 10, offset: 0)
            )
            let paths = await search.debugFullIndexDiskCachePaths()
            let shortPaths = await search.debugShortQueryIndexDiskCachePaths()

            let deletion = try await storage.softDeleteItem(secret.id)
            await search.discardDiskCaches(deletedThrough: deletion.mutationSeq)
            for path in [paths.cachePath, paths.checksumPath, paths.metadataPath, shortPaths.cachePath] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: path), path)
            }

            // The installed index has not applied the deletion yet, so closing must not write it.
            await search.close()
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cachePath))

            let result = try await runRefineSearch(dbPath: dbPath, journal: storage.commitJournal, query: "secret")
            XCTAssertEqual(result.source, "database")
            XCTAssertTrue(result.ids.isEmpty)
        }
    }

    private func withSeededDatabase(
        _ body: (_ dbPath: String, _ storage: StorageService) async throws -> Void
    ) async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-fullindex-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path
        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            try await seedTextCorpus(storage: storage, count: 128)
            try await body(dbPath, storage)
            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    private func seedTextCorpus(storage: StorageService, count: Int) async throws {
        for i in 0..<count {
            let text = "item \(i)"
            let content = ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: text,
                payload: .none,
                appBundleID: "com.test.app",
                contentHash: "hash-\(i)-\(UUID().uuidString)",
                sizeBytes: text.utf8.count
            )
            _ = try await storage.upsertItem(content)
        }
    }

    private func makeTextContent(_ text: String) -> ClipboardMonitor.ClipboardContent {
        ClipboardMonitor.ClipboardContent(
            type: .text,
            plainText: text,
            payload: .none,
            appBundleID: "com.test.app",
            contentHash: "hash-\(UUID().uuidString)",
            sizeBytes: text.utf8.count
        )
    }

    private func buildFullIndexDiskCache(
        dbPath: String,
        journal: StorageCommitJournal? = nil
    ) async throws -> DiskCachePaths {
        let search = SearchEngineImpl(dbPath: dbPath, commitJournal: journal)
        try await search.open()
        let paths: DiskCachePaths
        do {
            _ = try await search.search(
                request: SearchRequest(query: "item", mode: .fuzzy, forceFullFuzzy: true, limit: 10, offset: 0)
            )
            paths = await search.debugFullIndexDiskCachePaths()
            await search.close()
        } catch {
            await search.close()
            throw error
        }

        try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: 2.0)
        try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: 2.0)
        try await Self.waitForFile(at: paths.metadataPath, timeoutSeconds: 2.0)
        return paths
    }

    private func runRefineSearch(dbPath: String) async throws -> (source: String?, reason: String?) {
        let result = try await runRefineSearch(dbPath: dbPath, journal: nil, query: "item")
        return (result.source, result.reason)
    }

    private func runRefineSearch(
        dbPath: String,
        journal: StorageCommitJournal?,
        query: String
    ) async throws -> (source: String?, reason: String?, ids: Set<UUID>) {
        let search = SearchEngineImpl(dbPath: dbPath, commitJournal: journal)
        try await search.open()
        do {
            let result = try await search.search(
                request: SearchRequest(query: query, mode: .fuzzy, forceFullFuzzy: true, limit: 500, offset: 0)
            )
            let source = await search.debugFullIndexLastSnapshotSource()
            let reason = await search.debugFullIndexLastDiskCacheLoadReason()
            await search.close()
            return (source, reason, Set(result.items.map(\.id)))
        } catch {
            await search.close()
            throw error
        }
    }

    private func mutateMetadata(at path: String, mutate: (inout [String: Any]) -> Void) throws {
        let url = URL(fileURLWithPath: path)
        let originalData = try Data(contentsOf: url)
        var format: PropertyListSerialization.PropertyListFormat = .binary
        let any = try PropertyListSerialization.propertyList(from: originalData, options: [], format: &format)
        guard var root = any as? [String: Any] else {
            XCTFail("Unexpected metadata plist root")
            return
        }
        mutate(&root)
        let mutatedData = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        try mutatedData.write(to: url, options: [.atomic])
    }

    private func corruptCachePayload(at path: String) throws {
        let url = URL(fileURLWithPath: path)
        var data = try Data(contentsOf: url)
        guard !data.isEmpty else { return }
        data[0] ^= 0xFF
        try data.write(to: url, options: [.atomic])
    }

    private func corruptPostingsKeepingChecksumConsistent(cachePath: String, checksumPath: String) throws {
        let cacheURL = URL(fileURLWithPath: cachePath)
        let originalData = try Data(contentsOf: cacheURL)
        guard let payload = SearchIndexDiskCache.debugDecodeFullPayload(originalData) else {
            XCTFail("Unexpected cache payload")
            return
        }
        let itemsCount = payload.items.count
        var asciiPostings = payload.asciiCharPostings
        XCTAssertEqual(asciiPostings.count, 128)

        let iIndex = Int(Character("i").asciiValue ?? 0)
        asciiPostings[iIndex].append(UInt32(itemsCount))

        let corruptedData = SearchIndexDiskCache.debugEncodeFullPayload(payload, asciiCharPostings: asciiPostings)
        try corruptedData.write(to: cacheURL, options: [.atomic])

        let checksum = SearchIndexDiskCache.checksumHex(corruptedData)
        try checksum.write(toFile: checksumPath, atomically: true, encoding: .utf8)
    }

    // MARK: - Short Query Index Disk Cache Hardening

    private static let fileWaitTimeoutSeconds: TimeInterval = 10.0

    func testDiskCacheIsUsedWhenChecksumMatches() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-shortindex-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            for i in 0..<128 {
                let text = "item \(i)"
                let content = ClipboardMonitor.ClipboardContent(
                    type: .text,
                    plainText: text,
                    payload: .none,
                    appBundleID: "com.test.app",
                    contentHash: "hash-\(i)-\(UUID().uuidString)",
                    sizeBytes: text.utf8.count
                )
                _ = try await storage.upsertItem(content)
            }

            let search1 = SearchEngineImpl(dbPath: dbPath)
            try await search1.open()
            let paths: (cachePath: String, checksumPath: String)
            await search1.debugStartShortQueryIndexBuild(force: true)
            await search1.debugAwaitShortQueryIndexBuild()
            paths = await search1.debugShortQueryIndexDiskCachePaths()
            await search1.close()

            try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
            try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            let search2 = SearchEngineImpl(dbPath: dbPath)
            try await search2.open()
            await search2.debugStartShortQueryIndexBuild(force: true)
            await search2.debugAwaitShortQueryIndexBuild()

            let source2 = await search2.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source2, "diskCache")
            await search2.close()

            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    func testOlderDiskCacheCatchesUpThroughTheCommitJournal() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-shortindex-catchup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path
        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            for i in 0..<128 {
                let text = "item \(i)"
                _ = try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
                    type: .text, plainText: text, payload: .none, appBundleID: "com.test.app",
                    contentHash: "hash-\(i)-\(UUID().uuidString)", sizeBytes: text.utf8.count
                ))
            }

            let search1 = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
            try await search1.open()
            await search1.debugStartShortQueryIndexBuild(force: true)
            await search1.debugAwaitShortQueryIndexBuild()
            let paths = await search1.debugShortQueryIndexDiskCachePaths()
            await search1.close()
            try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            let added = try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
                type: .text, plainText: "zq added later", payload: .none, appBundleID: "com.test.app",
                contentHash: "hash-added-\(UUID().uuidString)", sizeBytes: 14
            ))

            let search2 = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
            try await search2.open()
            await search2.debugStartShortQueryIndexBuild(force: true)
            await search2.debugAwaitShortQueryIndexBuild()
            let source = await search2.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source, "diskCache")
            let result = try await search2.search(request: SearchRequest(query: "zq", mode: .fuzzy, limit: 50, offset: 0))
            XCTAssertEqual(result.items.map(\.id), [added.id])
            await search2.close()

            // Without a journal that holds the cache's commit, the older cache is rebuilt.
            let search3 = SearchEngineImpl(dbPath: dbPath)
            try await search3.open()
            _ = try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
                type: .text, plainText: "another", payload: .none, appBundleID: "com.test.app",
                contentHash: "hash-another-\(UUID().uuidString)", sizeBytes: 7
            ))
            await search3.debugStartShortQueryIndexBuild(force: true)
            await search3.debugAwaitShortQueryIndexBuild()
            let rebuiltSource = await search3.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(rebuiltSource, "database")
            await search3.close()

            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    func testDiskCacheIsIgnoredWhenChecksumMissingOrMismatched() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-shortindex-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            for i in 0..<128 {
                let text = "item \(i)"
                let content = ClipboardMonitor.ClipboardContent(
                    type: .text,
                    plainText: text,
                    payload: .none,
                    appBundleID: "com.test.app",
                    contentHash: "hash-\(i)-\(UUID().uuidString)",
                    sizeBytes: text.utf8.count
                )
                _ = try await storage.upsertItem(content)
            }

            let search1 = SearchEngineImpl(dbPath: dbPath)
            try await search1.open()
            let paths: (cachePath: String, checksumPath: String)
            await search1.debugStartShortQueryIndexBuild(force: true)
            await search1.debugAwaitShortQueryIndexBuild()
            paths = await search1.debugShortQueryIndexDiskCachePaths()
            await search1.close()

            try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
            try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            // 1) Missing checksum: must fall back to DB build.
            try? FileManager.default.removeItem(atPath: paths.checksumPath)

            let search2 = SearchEngineImpl(dbPath: dbPath)
            try await search2.open()
            await search2.debugStartShortQueryIndexBuild(force: true)
            await search2.debugAwaitShortQueryIndexBuild()
            let source2 = await search2.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source2, "database")
            await search2.close()

            // 2) Corrupt cache payload: checksum mismatch must fall back to DB build.
            let search3 = SearchEngineImpl(dbPath: dbPath)
            try await search3.open()
            let paths2: (cachePath: String, checksumPath: String)
            await search3.debugStartShortQueryIndexBuild(force: true)
            await search3.debugAwaitShortQueryIndexBuild()
            paths2 = await search3.debugShortQueryIndexDiskCachePaths()
            await search3.close()

            try await Self.waitForFile(at: paths2.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
            try await Self.waitForFile(at: paths2.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            var data = try Data(contentsOf: URL(fileURLWithPath: paths2.cachePath))
            if !data.isEmpty {
                data[0] ^= 0xFF
                try data.write(to: URL(fileURLWithPath: paths2.cachePath), options: [.atomic])
            }

            let search4 = SearchEngineImpl(dbPath: dbPath)
            try await search4.open()
            await search4.debugStartShortQueryIndexBuild(force: true)
            await search4.debugAwaitShortQueryIndexBuild()
            let source4 = await search4.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source4, "database")
            await search4.close()

            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    func testDiskCacheIsIgnoredWhenPostingsInvalidEvenIfChecksumMatches() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-shortindex-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            for i in 0..<128 {
                let text = "item \(i)"
                let content = ClipboardMonitor.ClipboardContent(
                    type: .text,
                    plainText: text,
                    payload: .none,
                    appBundleID: "com.test.app",
                    contentHash: "hash-\(i)-\(UUID().uuidString)",
                    sizeBytes: text.utf8.count
                )
                _ = try await storage.upsertItem(content)
            }

            let search1 = SearchEngineImpl(dbPath: dbPath)
            try await search1.open()
            let paths: (cachePath: String, checksumPath: String)
            await search1.debugStartShortQueryIndexBuild(force: true)
            await search1.debugAwaitShortQueryIndexBuild()
            paths = await search1.debugShortQueryIndexDiskCachePaths()
            await search1.close()

            try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
            try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            // Corrupt postings but keep checksum consistent: the loader must reject the cache and fall back.
            let cacheURL = URL(fileURLWithPath: paths.cachePath)
            let originalData = try Data(contentsOf: cacheURL)
            guard let cache = SearchIndexDiskCache.debugDecodeShortCache(originalData) else {
                XCTFail("Unexpected cache payload")
                return
            }
            let slotsCount = cache.slots.count
            var asciiPostings = cache.asciiCharPostings
            XCTAssertEqual(asciiPostings.count, 128)

            // Inject an out-of-bounds slot into a common postings list ('i' in "item").
            let iIndex = Int(Character("i").asciiValue ?? 0)
            asciiPostings[iIndex].append(UInt32(slotsCount))

            let corruptedData = SearchIndexDiskCache.debugEncodeShortCache(
                SearchIndexDiskCache.ShortQueryIndexDiskCacheV2(
                    version: cache.version,
                    mutationSeq: cache.mutationSeq,
                    slots: cache.slots,
                    asciiCharPostings: asciiPostings,
                    asciiBigramPostings: cache.asciiBigramPostings,
                    nonASCIIBigramPostings: cache.nonASCIIBigramPostings
                )
            )
            try corruptedData.write(to: cacheURL, options: [.atomic])

            let checksum = SearchIndexDiskCache.checksumHex(corruptedData)
            try checksum.write(toFile: paths.checksumPath, atomically: true, encoding: .utf8)

            let search2 = SearchEngineImpl(dbPath: dbPath)
            try await search2.open()
            await search2.debugStartShortQueryIndexBuild(force: true)
            await search2.debugAwaitShortQueryIndexBuild()
            let source2 = await search2.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source2, "database")
            await search2.close()

            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    func testDiskCacheRemainsUsableAfterUsageUpserts() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-shortindex-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            let contentHash = "hash-stable-\(UUID().uuidString)"
            let plainText = "cmd"
            let content = ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: plainText,
                payload: .none,
                note: "note-1",
                appBundleID: "com.test.app",
                contentHash: contentHash,
                sizeBytes: plainText.utf8.count
            )

            let inserted = try await storage.upsertItem(content)

            let search1 = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
            try await search1.open()
            let paths: (cachePath: String, checksumPath: String)
            await search1.debugStartShortQueryIndexBuild(force: true)
            await search1.debugAwaitShortQueryIndexBuild()
            paths = await search1.debugShortQueryIndexDiskCachePaths()
            // Let the post-build persist finish so close() persists the updated index.
            try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            // A common "usage update" path: same contentHash => update lastUsedAt/useCount only.
            _ = try await storage.incrementUsage(id: inserted.id, at: Date())
            _ = try await search1.search(request: SearchRequest(query: "", mode: .exact, limit: 1))

            await search1.close()

            try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
            try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

            let search2 = SearchEngineImpl(dbPath: dbPath)
            try await search2.open()
            await search2.debugStartShortQueryIndexBuild(force: true)
            await search2.debugAwaitShortQueryIndexBuild()

            let source2 = await search2.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source2, "diskCache")
            await search2.close()

            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    func testDiskCacheRemainsUsableAfterNoteChangeReindex() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-shortindex-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path

        let storage = StorageService(databasePath: dbPath)
        try await storage.open()
        do {
            let contentHash = "hash-stable-\(UUID().uuidString)"
            let plainText = "cmd"
            let content = ClipboardMonitor.ClipboardContent(
                type: .text,
                plainText: plainText,
                payload: .none,
                note: "note-1",
                appBundleID: "com.test.app",
                contentHash: contentHash,
                sizeBytes: plainText.utf8.count
            )

            let inserted = try await storage.upsertItem(content)

            let search1 = SearchEngineImpl(dbPath: dbPath, commitJournal: storage.commitJournal)
            try await search1.open()
            let paths: (cachePath: String, checksumPath: String)
            do {
                await search1.debugStartShortQueryIndexBuild(force: true)
                await search1.debugAwaitShortQueryIndexBuild()
                paths = await search1.debugShortQueryIndexDiskCachePaths()

                // Ensure the initial DB-built disk cache persist has completed before we mutate the in-memory index.
                try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
                try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)

                // Close and reopen so that:
                // 1) there is no in-flight persist task from the initial DB snapshot
                // 2) we start from the on-disk cache and verify it loads
                await search1.close()
                try await search1.open()
                await search1.debugStartShortQueryIndexBuild(force: true)
                await search1.debugAwaitShortQueryIndexBuild()
                let warmSource = await search1.debugShortQueryIndexLastSnapshotSource()
                XCTAssertEqual(warmSource, "diskCache")

                _ = try await storage.updateNote(id: inserted.id, note: "note-2")
                _ = try await search1.search(request: SearchRequest(query: "", mode: .exact, limit: 1))

                let stats1 = await search1.debugShortQueryIndexStats()
                XCTAssertEqual(stats1.live, 1)
                XCTAssertEqual(stats1.tombstones, 1)

                let cacheModifiedBefore = Self.fileModifiedAt(path: paths.cachePath) ?? .distantPast
                let checksumModifiedBefore = Self.fileModifiedAt(path: paths.checksumPath) ?? .distantPast
                await search1.close()

                try await Self.waitForFile(at: paths.cachePath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
                try await Self.waitForFile(at: paths.checksumPath, timeoutSeconds: Self.fileWaitTimeoutSeconds)
                try await Self.waitForFileModification(
                    at: paths.cachePath,
                    after: cacheModifiedBefore,
                    timeoutSeconds: Self.fileWaitTimeoutSeconds
                )
                try await Self.waitForFileModification(
                    at: paths.checksumPath,
                    after: checksumModifiedBefore,
                    timeoutSeconds: Self.fileWaitTimeoutSeconds
                )
            } catch {
                await search1.close()
                throw error
            }

            let search2 = SearchEngineImpl(dbPath: dbPath)
            try await search2.open()
            await search2.debugStartShortQueryIndexBuild(force: true)
            await search2.debugAwaitShortQueryIndexBuild()

            let source2 = await search2.debugShortQueryIndexLastSnapshotSource()
            XCTAssertEqual(source2, "diskCache")

            let stats2 = await search2.debugShortQueryIndexStats()
            XCTAssertEqual(stats2.live, 1)
            XCTAssertEqual(stats2.tombstones, 1)

            await search2.close()

            await storage.close()
        } catch {
            await storage.close()
            throw error
        }
    }

    private struct WaitForFileError: Error {}

    private static func fileModifiedAt(path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modifiedAt = attrs[.modificationDate] as? Date else {
            return nil
        }
        return modifiedAt
    }

    private static func waitForFile(at path: String, timeoutSeconds: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        }
        XCTFail("Timed out waiting for file: \(path)")
        throw WaitForFileError()
    }

    private static func waitForFileModification(at path: String, after: Date, timeoutSeconds: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let modifiedAt = fileModifiedAt(path: path), modifiedAt > after {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        }
        XCTFail("Timed out waiting for file modification: \(path)")
        throw WaitForFileError()
    }
}
