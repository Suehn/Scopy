import AppKit
import SQLite3
import XCTest
@testable import ScopyKit

private actor IngestReceiptResolutionGate {
    private var candidatePath: String?
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause(candidatePath: String?) async {
        self.candidatePath = candidatePath
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilPaused() async -> String? {
        if candidatePath != nil { return candidatePath }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
        return candidatePath
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

@MainActor
final class StorageCommitProtocolTests: XCTestCase {
    private struct EnvelopeFixture: Codable {
        let id: UUID
        let typeRawValue: String
        let plainText: String
        let appBundleID: String?
        let sizeBytes: Int
        let precomputedHash: String?
        let imageDataWasTIFF: Bool
        let payloadFileName: String?
        let capturedAt: Date?
    }

    private var temporaryDirectories: [URL] = []
    private var storages: [StorageService] = []

    override func tearDown() async throws {
        for storage in storages.reversed() {
            await storage.close()
        }
        storages.removeAll()
        for directory in temporaryDirectories.reversed() {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories.removeAll()
    }

    func testIngestReceiptMakesNewItemReplayExactlyOnce() async throws {
        let storage = try await makeStorage(prefix: "scopy-ingest-receipt-new")
        let ingestID = UUID()
        let content = try makeInlineContent(text: "exact-once-new", ingestID: ingestID)

        let first = try await storage.upsertItemWithOutcome(content)
        guard case .inserted(let inserted) = first else {
            return XCTFail("First envelope application must insert")
        }
        XCTAssertEqual(inserted.useCount, 1)
        let receiptCount = try await storage.repository.ingestReceiptCount()
        XCTAssertEqual(receiptCount, 1)
        let committedSequence = storage.commitJournal.currentMutationSeq

        let replay = try await storage.upsertItemWithOutcome(content)
        guard case .alreadyApplied(let replayed) = replay else {
            return XCTFail("Receipt replay must be a no-op")
        }
        XCTAssertEqual(replayed?.id, inserted.id)
        let replayedItem = try await storage.findByID(inserted.id)
        let itemCount = try await storage.getItemCount()
        XCTAssertEqual(replayedItem?.useCount, 1)
        XCTAssertEqual(itemCount, 1)
        XCTAssertEqual(storage.commitJournal.currentMutationSeq, committedSequence)
    }

    func testIngestReceiptMakesExistingHashReplayIncrementOnlyOnce() async throws {
        let storage = try await makeStorage(prefix: "scopy-ingest-receipt-dedup")
        let seed = try makeInlineContent(text: "existing-hash", ingestID: nil)
        let seeded = try await storage.upsertItem(seed)
        let ingestID = UUID()
        let incoming = try makeInlineContent(text: "existing-hash", ingestID: ingestID)

        let first = try await storage.upsertItemWithOutcome(incoming)
        guard case .updated(let updated) = first else {
            return XCTFail("First distinct envelope must record one deduplicated use")
        }
        XCTAssertEqual(updated.id, seeded.id)
        XCTAssertEqual(updated.useCount, 2)
        let committedSequence = storage.commitJournal.currentMutationSeq

        let replay = try await storage.upsertItemWithOutcome(incoming)
        guard case .alreadyApplied(let replayed) = replay else {
            return XCTFail("Same envelope must not increment twice")
        }
        XCTAssertEqual(replayed?.useCount, 2)
        let current = try await storage.findByID(seeded.id)
        XCTAssertEqual(current?.useCount, 2)
        XCTAssertEqual(storage.commitJournal.currentMutationSeq, committedSequence)
    }

    func testStoredCaptureIsRecognizedByContentAndCaptureTime() async throws {
        let storage = try await makeStorage(prefix: "scopy-stored-capture")
        let text = "capture whose commit reported a failure"
        let hash = ClipboardMonitor.computeHashStatic(Data(text.utf8))
        let first = Date(timeIntervalSince1970: 1_700_000_000.123_456)
        func content(at capturedAt: Date) -> ClipboardMonitor.ClipboardContent {
            ClipboardMonitor.ClipboardContent(
                type: .text, plainText: text, payload: .none, appBundleID: nil,
                contentHash: hash, sizeBytes: text.utf8.count, capturedAt: capturedAt
            )
        }
        var isStored = try await storage.hasStored(contentHash: hash, capturedAt: first)
        XCTAssertFalse(isStored)
        _ = try await storage.upsertItemWithOutcome(content(at: first))
        isStored = try await storage.hasStored(contentHash: hash, capturedAt: first)
        XCTAssertTrue(isStored, "A committed capture must not be repeated and counted twice")

        let second = first.addingTimeInterval(1)
        isStored = try await storage.hasStored(contentHash: hash, capturedAt: second)
        XCTAssertFalse(isStored, "Copying the same content again is another use")
        await storage.close()
    }

    func testReceiptPreventsDeletedItemResurrection() async throws {
        let storage = try await makeStorage(prefix: "scopy-ingest-receipt-delete")
        let ingestID = UUID()
        let content = try makeInlineContent(text: "delete-before-replay", ingestID: ingestID)
        let inserted = try await storage.upsertItem(content)
        let deletion = try await storage.softDeleteItem(inserted.id)
        XCTAssertTrue(deletion.deleted)
        let committedSequence = deletion.mutationSeq

        let replay = try await storage.upsertItemWithOutcome(content)
        guard case .alreadyApplied(let item) = replay else {
            return XCTFail("Receipt must remain authoritative after item deletion")
        }
        XCTAssertNil(item)
        let count = try await storage.getItemCount()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(storage.commitJournal.currentMutationSeq, committedSequence)
    }

    /// A soft delete commits at once: every live read, the counters, and the journal treat the
    /// row as deleted, and a restore brings back the same row with an insert fact.
    func testSoftDeleteHidesTheRowFromLiveReadsUntilRestored() async throws {
        let storage = try await makeStorage(prefix: "scopy-soft-delete")
        let kept = try await storage.upsertItem(try makeInlineContent(text: "kept row", ingestID: nil))
        let target = try await storage.upsertItem(try makeInlineContent(text: "deleted row", ingestID: nil))
        let before = storage.commitJournal.currentMutationSeq

        let deletion = try await storage.softDeleteItem(target.id)
        XCTAssertTrue(deletion.deleted)
        XCTAssertEqual(deletion.mutationSeq, before + 1)
        let missingByID = try await storage.findByID(target.id)
        XCTAssertNil(missingByID)
        let recent = try await storage.fetchRecent(limit: 10, offset: 0)
        XCTAssertEqual(recent.map(\.id), [kept.id])
        let page = try await storage.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(page.items.map(\.id), [kept.id])
        XCTAssertEqual(page.total, 1)
        let count = try await storage.getItemCount()
        XCTAssertEqual(count, 1)
        let snapshot = try await storage.fetchHistoryItems(itemIDs: [target.id])
        XCTAssertTrue(snapshot.items.isEmpty)
        guard case .changes(let deletedEntries, _) = storage.commitJournal.read(after: before),
              case .deleted(let ids) = try XCTUnwrap(deletedEntries.first).change else {
            return XCTFail("A soft delete publishes its deletion fact")
        }
        XCTAssertEqual(ids, [target.id])
        let repeated = try await storage.softDeleteItem(target.id)
        XCTAssertFalse(repeated.deleted)
        XCTAssertEqual(storage.commitJournal.currentMutationSeq, deletion.mutationSeq)

        let restored = try await storage.restoreSoftDeletedItem(target.id)
        XCTAssertEqual(restored.item?.id, target.id)
        XCTAssertEqual(restored.item?.useCount, target.useCount)
        XCTAssertEqual(
            try XCTUnwrap(restored.item).lastUsedAt.timeIntervalSince1970,
            target.lastUsedAt.timeIntervalSince1970,
            accuracy: 1e-6
        )
        guard case .changes(let restoredEntries, _) = storage.commitJournal.read(after: deletion.mutationSeq),
              let restoreEntry = restoredEntries.first,
              case .upserted(let item, .inserted) = restoreEntry.change else {
            return XCTFail("A restore is published as an insert")
        }
        XCTAssertEqual(item.id, target.id)
        XCTAssertEqual(restored.mutationSeq, restoreEntry.mutationSeq, "The restore reports its own commit")
        let restoredCount = try await storage.getItemCount()
        XCTAssertEqual(restoredCount, 2)
        let restoredAgain = try await storage.restoreSoftDeletedItem(target.id)
        XCTAssertNil(restoredAgain.item, "A live row has nothing to restore")
        XCTAssertEqual(restoredAgain.mutationSeq, restored.mutationSeq)
    }

    /// Recopying the content of a soft-deleted row revives that row (one more use, newer
    /// recency) instead of inserting a second row, through both capture paths.
    func testRecopyRevivesTheSoftDeletedRow() async throws {
        for usesIngestEnvelope in [false, true] {
            let storage = try await makeStorage(prefix: "scopy-soft-delete-recopy")
            let text = "recopied while undoable"
            let original = try await storage.upsertItem(try makeInlineContent(text: text, ingestID: nil))
            let deletion = try await storage.softDeleteItem(original.id)
            XCTAssertTrue(deletion.deleted)

            let recopy = try await storage.upsertItemWithOutcome(
                try makeInlineContent(text: text, ingestID: usesIngestEnvelope ? UUID() : nil)
            )
            guard case .updated(let revived) = recopy else {
                return XCTFail("A recopy updates the existing row")
            }
            XCTAssertEqual(revived.id, original.id)
            XCTAssertEqual(revived.useCount, original.useCount + 1)
            XCTAssertGreaterThanOrEqual(revived.lastUsedAt, original.lastUsedAt)
            guard case .changes(let entries, _) = storage.commitJournal.read(after: deletion.mutationSeq),
                  case .upserted(let item, .inserted) = try XCTUnwrap(entries.first).change else {
                return XCTFail("A revived row is published as an insert, so search indexes take it back")
            }
            XCTAssertEqual(item.id, original.id)
            let count = try await storage.getItemCount()
            XCTAssertEqual(count, 1)
            let recent = try await storage.fetchRecent(limit: 10, offset: 0)
            XCTAssertEqual(recent.map(\.id), [original.id])
            let restored = try await storage.restoreSoftDeletedItem(original.id)
            XCTAssertNil(restored.item, "Undo after the recopy has nothing left to restore")
        }
    }

    /// The external file of a soft-deleted row stays owned until the purge: orphan cleanup keeps
    /// it, Undo reads it back, and only the purge (which publishes nothing) removes it.
    func testSoftDeletedPayloadSurvivesOrphanCleanupUntilPurged() async throws {
        let storage = try await makeStorage(prefix: "scopy-soft-delete-payload")
        let bytes = Data(repeating: 0x5A, count: StorageService.externalStorageThreshold + 1)
        let item = try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
            type: .image, plainText: "[Image]", payload: .data(bytes),
            appBundleID: "com.test.storage-commit", contentHash: "soft-delete-payload", sizeBytes: bytes.count
        ))
        let payloadPath = try XCTUnwrap(item.storageRef)

        _ = try await storage.softDeleteItem(item.id)
        try await storage.cleanupOrphanedFiles()
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadPath), "Orphan cleanup keeps an undoable payload")
        let restoration = try await storage.restoreSoftDeletedItem(item.id)
        let restored = try XCTUnwrap(restoration.item)
        let restoredBytes = await storage.loadPayloadData(for: restored)
        XCTAssertEqual(restoredBytes, bytes)

        let deletion = try await storage.softDeleteItem(item.id)
        let notYetExpired = try await storage.purgeSoftDeletedItems(
            deletedAtOrBefore: Date().addingTimeInterval(-60)
        )
        XCTAssertTrue(notYetExpired.isEmpty, "A row inside its retention is not purged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadPath))
        let purged = try await storage.purgeSoftDeletedItems(deletedAtOrBefore: nil)
        XCTAssertEqual(purged, [item.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadPath))
        XCTAssertEqual(storage.commitJournal.currentMutationSeq, deletion.mutationSeq, "The purge publishes nothing")
        let count = try await storage.getItemCount()
        XCTAssertEqual(count, 0)
        let totalSize = try await storage.getTotalSize()
        XCTAssertEqual(totalSize, 0)
        let afterPurge = try await storage.restoreSoftDeletedItem(item.id)
        XCTAssertNil(afterPurge.item)
    }

    /// Clearing history also purges soft-deleted rows, pinned or not, but reports only the live
    /// rows it cleared.
    func testClearPurgesSoftDeletedRowsAndReportsOnlyLiveOnes() async throws {
        let storage = try await makeStorage(prefix: "scopy-soft-delete-clear")
        let pinned = try await storage.upsertItem(try makeInlineContent(text: "pinned deleted", ingestID: nil))
        try await storage.setPin(pinned.id, pinned: true)
        let live = try await storage.upsertItem(try makeInlineContent(text: "live", ingestID: nil))
        _ = try await storage.softDeleteItem(pinned.id)
        let before = storage.commitJournal.currentMutationSeq

        try await storage.deleteAllExceptPinned()

        guard case .changes(let entries, _) = storage.commitJournal.read(after: before),
              case .clearedUnpinned(let ids) = try XCTUnwrap(entries.first).change else {
            return XCTFail("Clear publishes its fact")
        }
        XCTAssertEqual(ids, [live.id])
        let restored = try await storage.restoreSoftDeletedItem(pinned.id)
        XCTAssertNil(restored.item, "The clear purged the soft-deleted pinned row")
        let count = try await storage.getItemCount()
        XCTAssertEqual(count, 0)
    }

    /// Deleting most rows replaces the per-row index deletes with a rebuild; a later single delete
    /// must find the triggers in place.
    func testDeletingMostRowsLeavesBothTextIndexesMatchingTheTable() async throws {
        let storage = try await makeStorage(prefix: "scopy-bulk-delete")
        for index in 0..<30 {
            _ = try await storage.upsertItem(try makeInlineContent(text: "bulk row \(index)", ingestID: nil))
        }
        let pinned = try await storage.upsertItem(try makeInlineContent(text: "pinned row", ingestID: nil))
        try await storage.setPin(pinned.id, pinned: true)
        let connection = try SQLiteConnection(path: storage.databaseFilePath, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX)
        defer { connection.close() }
        func matches(_ table: String, _ word: String) throws -> Int {
            // Fails unless the index holds exactly the rows of `clipboard_items`.
            try connection.execute("INSERT INTO \(table)(\(table), rank) VALUES('integrity-check', 1)")
            let stmt = try connection.prepare("SELECT COUNT(*) FROM \(table) WHERE \(table) MATCH '\(word)'")
            _ = try stmt.step()
            return stmt.columnInt(0)
        }
        let tables = ["clipboard_fts", "clipboard_fts_trigram"]

        var policy = StorageService.CleanupPolicy()
        policy.maxItems = 10
        try await storage.performCleanup(policy: policy)
        for table in tables { XCTAssertEqual(try matches(table, "bulk"), 10, table) }

        let newest = try await storage.fetchRecent(limit: 5, offset: 0)
        let single = try XCTUnwrap(newest.first { !$0.isPinned })
        _ = try await storage.softDeleteItem(single.id)
        _ = try await storage.purgeSoftDeletedItems(deletedAtOrBefore: nil)
        for table in tables { XCTAssertEqual(try matches(table, "bulk"), 9, table) }

        try await storage.deleteAllExceptPinned()
        for table in tables {
            XCTAssertEqual(try matches(table, "bulk"), 0, table)
            XCTAssertEqual(try matches(table, "pinned"), 1, table)
        }
        _ = try await storage.upsertItem(try makeInlineContent(text: "bulk again", ingestID: nil))
        for table in tables { XCTAssertEqual(try matches(table, "bulk"), 1, table) }
    }

    func testInsertFailureRetainsDurableSpoolSource() async throws {
        let directory = try makeTemporaryDirectory(prefix: "scopy-ingest-retained-source")
        let databasePath = directory.appendingPathComponent("clipboard.db").path
        let storage = StorageService(databasePath: databasePath, storageRootURL: directory)
        storages.append(storage)
        try await storage.open()

        let injector = try SQLiteConnection(
            path: databasePath,
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        )
        try injector.execute(
            """
            CREATE TRIGGER fail_ingest_insert
            BEFORE INSERT ON clipboard_items
            BEGIN
                SELECT RAISE(ABORT, 'forced ingest failure');
            END
            """
        )

        let sourceData = Data(repeating: 0x5A, count: StorageService.externalStorageThreshold + 8_192)
        let content = try await makeDurableContent(sourceData, in: directory)
        let sourceURL = try XCTUnwrap(content.payload.ingest).payloadURL

        do {
            _ = try await storage.upsertItemWithOutcome(content)
            XCTFail("Injected insert failure must escape")
        } catch {
            // Expected.
        }

        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceData)
        let itemCount = try await storage.getItemCount()
        let receiptCount = try await storage.repository.ingestReceiptCount()
        XCTAssertEqual(itemCount, 0)
        XCTAssertEqual(receiptCount, 0)
        XCTAssertEqual(storage.commitJournal.currentMutationSeq, 0)
        let contentDirectory = directory.appendingPathComponent("content", isDirectory: true)
        let managedFiles = try FileManager.default.contentsOfDirectory(atPath: contentDirectory.path)
        XCTAssertTrue(managedFiles.isEmpty, "Failed ingest candidate must be reclaimed")
    }

    func testReceiptResolutionKeepsFailedCandidateProtectedFromOrphanCleanup() async throws {
        let directory = try makeTemporaryDirectory(prefix: "scopy-ingest-resolution-guard")
        let databasePath = directory.appendingPathComponent("clipboard.db").path
        let storage = StorageService(databasePath: databasePath, storageRootURL: directory)
        storages.append(storage)
        try await storage.open()

        let injector = try SQLiteConnection(
            path: databasePath,
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        )
        try injector.execute(
            """
            CREATE TRIGGER fail_guarded_ingest_insert
            BEFORE INSERT ON clipboard_items
            BEGIN
                SELECT RAISE(ABORT, 'forced guarded ingest failure');
            END
            """
        )

        let sourceData = Data(repeating: 0x6B, count: StorageService.externalStorageThreshold + 4_096)
        let content = try await makeDurableContent(sourceData, in: directory)
        let sourceURL = try XCTUnwrap(content.payload.ingest).payloadURL

        let gate = IngestReceiptResolutionGate()
        await storage.setIngestCommitInterlockForTesting { point in
            guard case .beforeReceiptResolution(let candidatePath) = point else { return }
            await gate.pause(candidatePath: candidatePath)
        }
        let upsert = Task { try await storage.upsertItemWithOutcome(content) }
        let pausedCandidatePath = await gate.waitUntilPaused()
        let candidatePath = try XCTUnwrap(pausedCandidatePath)

        XCTAssertTrue(FileManager.default.fileExists(atPath: candidatePath))
        try await storage.cleanupOrphanedFiles()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: candidatePath),
            "Receipt resolution must retain the candidate cleanup guard"
        )

        await gate.release()
        do {
            _ = try await upsert.value
            XCTFail("Injected insert failure must escape")
        } catch {
            // Expected after receipt resolution proves the transaction did not commit.
        }
        await storage.setIngestCommitInterlockForTesting(nil)

        XCTAssertFalse(FileManager.default.fileExists(atPath: candidatePath))
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceData)
    }

    func testSchemaVersionSevenMigratesForwardAndRecreatesIngestReceipts() async throws {
        let directory = try makeTemporaryDirectory(prefix: "scopy-ingest-v8-migration")
        let databasePath = directory.appendingPathComponent("clipboard.db").path
        let initial = StorageService(databasePath: databasePath, storageRootURL: directory)
        try await initial.open()
        await initial.close()

        let mutator = try SQLiteConnection(
            path: databasePath,
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        )
        try mutator.execute("DROP TABLE ingest_receipts")
        try mutator.execute("PRAGMA user_version = 7")
        mutator.close()

        let migrated = StorageService(databasePath: databasePath, storageRootURL: directory)
        storages.append(migrated)
        try await migrated.open()

        let inspector = try SQLiteConnection(
            path: databasePath,
            flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        )
        let version = try inspector.prepare("PRAGMA user_version")
        XCTAssertTrue(try version.step())
        XCTAssertEqual(Int32(version.columnInt(0)), SQLiteMigrations.currentUserVersion)
        let receiptTable = try inspector.prepare(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='ingest_receipts'"
        )
        XCTAssertTrue(try receiptTable.step())
        XCTAssertEqual(receiptTable.columnInt(0), 1)
        let integrity = try inspector.prepare("PRAGMA integrity_check")
        XCTAssertTrue(try integrity.step())
        XCTAssertEqual(integrity.columnText(0), "ok")
    }

    func testTerminalAcknowledgementIsRecoverableAndContained() throws {
        let spool = try makeTemporaryDirectory(prefix: "scopy-ingest-terminal")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("scopy-terminal-\(UUID().uuidString)"))
        let monitor = ClipboardMonitor(pasteboard: pasteboard, ingestSpoolDirectory: spool)
        let id = UUID()
        let payload = Data(repeating: 0x2A, count: 4_096)
        let envelopeURL = try writeEnvelope(id: id, payload: payload, in: spool)

        let acknowledgement: ClipboardMonitor.TerminalIngestAcknowledgement
        switch monitor.acknowledgeIngestEnvelope(at: envelopeURL) {
        case .terminal(let terminal):
            acknowledgement = terminal
        case .rejected:
            return XCTFail("Owned pending envelope should transition to terminal")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: envelopeURL.path))
        XCTAssertEqual(monitor.pendingTerminalIngestAcknowledgements().map(\.ingestID), [id])

        let restarted = ClipboardMonitor(pasteboard: pasteboard, ingestSpoolDirectory: spool)
        let recovered = try XCTUnwrap(restarted.pendingTerminalIngestAcknowledgements().first)
        XCTAssertEqual(recovered.ingestID, acknowledgement.ingestID)
        XCTAssertTrue(restarted.completeTerminalIngestAcknowledgement(recovered))
        XCTAssertTrue(restarted.pendingTerminalIngestAcknowledgements().isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: spool.appendingPathComponent("\(id.uuidString).payload").path
            )
        )

        let foreignDirectory = try makeTemporaryDirectory(prefix: "scopy-ingest-foreign")
        let foreignEnvelope = try writeEnvelope(id: UUID(), payload: Data([1, 2, 3]), in: foreignDirectory)
        guard case .rejected = monitor.acknowledgeIngestEnvelope(at: foreignEnvelope) else {
            return XCTFail("Foreign acknowledgement URL must fail closed")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignEnvelope.path))
    }

    func testPayloadTraversalAndSymlinkEscapeFailClosed() throws {
        let spool = try makeTemporaryDirectory(prefix: "scopy-ingest-containment")
        let outside = try makeTemporaryDirectory(prefix: "scopy-ingest-outside")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("scopy-containment-\(UUID().uuidString)"))
        let monitor = ClipboardMonitor(pasteboard: pasteboard, ingestSpoolDirectory: spool)

        let traversalID = UUID()
        let outsideVictim = outside.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: outsideVictim)
        let traversalEnvelope = try writeEnvelope(
            id: traversalID,
            payloadFileName: "../\(outsideVictim.lastPathComponent)",
            in: spool
        )
        guard case .rejected = monitor.acknowledgeIngestEnvelope(at: traversalEnvelope) else {
            return XCTFail("Traversal payload filename must reject acknowledgement")
        }
        XCTAssertEqual(try Data(contentsOf: outsideVictim), Data("keep".utf8))

        let symlinkID = UUID()
        let symlinkEnvelope = try writeEnvelope(
            id: symlinkID,
            payloadFileName: "\(symlinkID.uuidString).payload",
            in: spool
        )
        let symlinkPayload = spool.appendingPathComponent("\(symlinkID.uuidString).payload")
        try FileManager.default.createSymbolicLink(at: symlinkPayload, withDestinationURL: outsideVictim)
        let terminal: ClipboardMonitor.TerminalIngestAcknowledgement
        switch monitor.acknowledgeIngestEnvelope(at: symlinkEnvelope) {
        case .terminal(let value): terminal = value
        case .rejected: return XCTFail("Envelope itself is owned and may become terminal")
        }
        XCTAssertFalse(monitor.completeTerminalIngestAcknowledgement(terminal))
        XCTAssertEqual(try Data(contentsOf: outsideVictim), Data("keep".utf8))
        XCTAssertEqual(monitor.pendingTerminalIngestAcknowledgements().map(\.ingestID), [symlinkID])
    }

    func testLegacyPendingPairMigrationRemainsReplayable() async throws {
        let legacy = try makeTemporaryDirectory(prefix: "scopy-ingest-legacy")
        let current = try makeTemporaryDirectory(prefix: "scopy-ingest-current")
        let id = UUID()
        let payload = Data(repeating: 0x7C, count: 8_192)
        let legacyEnvelope = try writeEnvelope(id: id, payload: payload, in: legacy)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("scopy-migration-\(UUID().uuidString)"))

        await Task.detached(priority: .utility) {
            ClipboardMonitor.prepareIngestSpoolDirectory(
                current,
                legacyDirectory: legacy
            )
        }.value

        _ = ClipboardMonitor(
            pasteboard: pasteboard,
            pollingInterval: nil,
            ingestSpoolDirectory: current,
            legacyIngestSpoolDirectory: legacy,
            spoolAlreadyPrepared: true
        )

        let currentEnvelope = current.appendingPathComponent(legacyEnvelope.lastPathComponent)
        let currentPayload = current.appendingPathComponent("\(id.uuidString).payload")
        XCTAssertTrue(FileManager.default.fileExists(atPath: currentEnvelope.path))
        XCTAssertEqual(try Data(contentsOf: currentPayload), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyEnvelope.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: legacy.appendingPathComponent("\(id.uuidString).payload").path
            )
        )
    }

    func testPendingEnvelopesReplayInCaptureOrderAndKeepTheirCaptureTime() async throws {
        let spool = try makeTemporaryDirectory(prefix: "scopy-ingest-capture-order")
        let now = Date()
        // File creation order disagrees with capture order; the legacy envelope has no capture
        // time and falls back to its creation date.
        let late = try writeEnvelope(
            id: UUID(), payload: Data(repeating: 0x01, count: 4_096), capturedAt: now.addingTimeInterval(-60), in: spool
        )
        let legacy = try writeEnvelope(id: UUID(), payload: Data(repeating: 0x02, count: 4_096), in: spool)
        let early = try writeEnvelope(
            id: UUID(), payload: Data(repeating: 0x03, count: 4_096), capturedAt: now.addingTimeInterval(-120), in: spool
        )
        for (url, created) in [(late, -30.0), (legacy, -90.0), (early, -10.0)] {
            try FileManager.default.setAttributes(
                [.creationDate: now.addingTimeInterval(created)], ofItemAtPath: url.path
            )
        }

        XCTAssertEqual(
            try IngestSpool.discoverPendingEnvelopeURLs(in: spool).map(\.lastPathComponent),
            [early, legacy, late].map(\.lastPathComponent)
        )

        let outcome = await IngestEnvelopeProcessor.buildContent(from: early, ingestDirectory: spool, delay: .zero)
        guard case .content(let content) = outcome else { return XCTFail("A valid envelope must produce content") }
        let storage = try await makeStorage(prefix: "scopy-ingest-capture-time")
        let stored = try await storage.upsertItem(content)
        let expected = now.addingTimeInterval(-120).timeIntervalSince1970
        XCTAssertEqual(stored.createdAt.timeIntervalSince1970, expected, accuracy: 0.001)
        XCTAssertEqual(stored.lastUsedAt.timeIntervalSince1970, expected, accuracy: 0.001)
    }

    func testAcknowledgingAPendingEnvelopeBesideItsTerminalMarkerRemovesThePendingCopy() throws {
        let spool = try makeTemporaryDirectory(prefix: "scopy-ingest-terminal-duplicate")
        let monitor = ClipboardMonitor(
            pasteboard: NSPasteboard(name: NSPasteboard.Name("scopy-terminal-dup-\(UUID().uuidString)")),
            ingestSpoolDirectory: spool
        )
        let id = UUID()
        let pending = try writeEnvelope(id: id, payload: Data(repeating: 0x2A, count: 4_096), in: spool)
        let marker = spool.appendingPathComponent("\(id.uuidString).envelope.acked")
        try FileManager.default.copyItem(at: pending, to: marker)

        guard case .terminal(let acknowledgement) = monitor.acknowledgeIngestEnvelope(at: pending) else {
            return XCTFail("A pending copy of an acknowledged envelope must not block the FIFO")
        }
        XCTAssertEqual(acknowledgement.ingestID, id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(try IngestSpool.discoverPendingEnvelopeURLs(in: spool).isEmpty)
    }

    func testStalePayloadOfAQuarantinedEnvelopeRemains() throws {
        let spool = try makeTemporaryDirectory(prefix: "scopy-ingest-quarantine-authority")
        let id = UUID()
        let payload = spool.appendingPathComponent("\(id.uuidString).payload")
        try Data("quarantined".utf8).write(to: payload)
        // A second quarantine of the same envelope gets a unique infix.
        try Data("{}".utf8).write(
            to: spool.appendingPathComponent("\(id.uuidString).envelope.json.\(UUID().uuidString).quarantine")
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-(25 * 60 * 60))], ofItemAtPath: payload.path
        )

        ClipboardMonitor.prepareIngestSpoolDirectory(spool, legacyDirectory: nil)

        XCTAssertEqual(try Data(contentsOf: payload), Data("quarantined".utf8))
    }

    func testStaleStandalonePayloadIsReclaimedButEnvelopeOwnedPayloadRemains() throws {
        let spool = try makeTemporaryDirectory(prefix: "scopy-ingest-orphan-payload")
        let orphanID = UUID()
        let orphanURL = spool.appendingPathComponent("\(orphanID.uuidString).payload")
        try Data("orphan".utf8).write(to: orphanURL)

        let liveID = UUID()
        let liveEnvelope = try writeEnvelope(
            id: liveID,
            payload: Data("live".utf8),
            in: spool
        )
        let livePayload = spool.appendingPathComponent("\(liveID.uuidString).payload")
        let staleDate = Date().addingTimeInterval(-(25 * 60 * 60))
        try FileManager.default.setAttributes(
            [.modificationDate: staleDate],
            ofItemAtPath: orphanURL.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: staleDate],
            ofItemAtPath: livePayload.path
        )

        ClipboardMonitor.prepareIngestSpoolDirectory(spool, legacyDirectory: nil)

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveEnvelope.path))
        XCTAssertEqual(try Data(contentsOf: livePayload), Data("live".utf8))
    }

    func testLegacyMigrationRejectsDestinationSymlinkWithoutDeletingSource() throws {
        let legacy = try makeTemporaryDirectory(prefix: "scopy-ingest-legacy-symlink")
        let current = try makeTemporaryDirectory(prefix: "scopy-ingest-current-symlink")
        let outside = try makeTemporaryDirectory(prefix: "scopy-ingest-migration-outside")
        let id = UUID()
        let payload = Data("preserve legacy source".utf8)
        let legacyEnvelope = try writeEnvelope(id: id, payload: payload, in: legacy)
        let legacyPayload = legacy.appendingPathComponent("\(id.uuidString).payload")
        let outsideVictim = outside.appendingPathComponent("victim")
        try payload.write(to: outsideVictim)
        let destinationPayload = current.appendingPathComponent("\(id.uuidString).payload")
        try FileManager.default.createSymbolicLink(
            at: destinationPayload,
            withDestinationURL: outsideVictim
        )

        ClipboardMonitor.prepareIngestSpoolDirectory(
            current,
            legacyDirectory: legacy
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyEnvelope.path))
        XCTAssertEqual(try Data(contentsOf: legacyPayload), payload)
        XCTAssertEqual(try Data(contentsOf: outsideVictim), payload)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: current.appendingPathComponent(legacyEnvelope.lastPathComponent).path
            )
        )
    }

    private func makeInlineContent(
        text: String,
        ingestID: UUID?
    ) throws -> ClipboardMonitor.ClipboardContent {
        let hash = ClipboardMonitor.computeHashStatic(Data(text.utf8))
        let payload: CapturedPayload
        if let ingestID {
            let directory = try makeTemporaryDirectory(prefix: "scopy-inline-receipt")
            let envelope = IngestSpool.Envelope(
                id: ingestID, typeRawValue: ClipboardItemType.text.rawValue, plainText: text,
                appBundleID: "com.test.storage-commit", sizeBytes: text.utf8.count,
                precomputedHash: hash, imageDataWasTIFF: false, payloadFileName: nil,
                capturedAt: nil
            )
            payload = .original(nil, envelope: envelope, ingestDirectory: directory)
        } else {
            payload = .none
        }
        return ClipboardMonitor.ClipboardContent(
            type: .text,
            plainText: text,
            payload: payload,
            appBundleID: "com.test.storage-commit",
            contentHash: hash,
            sizeBytes: text.utf8.count
        )
    }

    private func makeDurableContent(_ bytes: Data, in directory: URL) async throws -> ClipboardMonitor.ClipboardContent {
        let envelopeURL = try IngestSpool.persistPendingEnvelope(
            for: ClipboardMonitor.RawClipboardData(
                type: .image, plainText: "durable source", rawData: bytes,
                appBundleID: "com.test.storage-commit", sizeBytes: bytes.count
            ),
            in: directory
        )
        let outcome = await IngestEnvelopeProcessor.buildContent(
            from: envelopeURL, ingestDirectory: directory, delay: .zero
        )
        guard case .content(let content) = outcome else {
            XCTFail("A persisted valid envelope must produce content")
            throw CocoaError(.fileReadUnknown)
        }
        return content
    }

    private func makeStorage(prefix: String) async throws -> StorageService {
        let directory = try makeTemporaryDirectory(prefix: prefix)
        let storage = StorageService(
            databasePath: directory.appendingPathComponent("clipboard.db").path,
            storageRootURL: directory
        )
        storages.append(storage)
        try await storage.open()
        return storage
    }

    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    @discardableResult
    private func writeEnvelope(id: UUID, payload: Data, capturedAt: Date? = nil, in directory: URL) throws -> URL {
        let payloadFileName = "\(id.uuidString).payload"
        try payload.write(to: directory.appendingPathComponent(payloadFileName))
        return try writeEnvelope(id: id, payloadFileName: payloadFileName, capturedAt: capturedAt, in: directory)
    }

    private func writeEnvelope(
        id: UUID,
        payloadFileName: String?,
        capturedAt: Date? = nil,
        in directory: URL
    ) throws -> URL {
        let fixture = EnvelopeFixture(
            id: id,
            typeRawValue: ClipboardItemType.image.rawValue,
            plainText: "[Image]",
            appBundleID: "com.test.storage-commit",
            sizeBytes: 4_096,
            precomputedHash: nil,
            imageDataWasTIFF: false,
            payloadFileName: payloadFileName,
            capturedAt: capturedAt
        )
        let envelopeURL = directory.appendingPathComponent("\(id.uuidString).envelope.json")
        try JSONEncoder().encode(fixture).write(to: envelopeURL)
        return envelopeURL
    }
}
