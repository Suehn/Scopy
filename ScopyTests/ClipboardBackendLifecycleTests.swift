import AppKit
import Darwin
import SQLite3
import XCTest
@testable import ScopyKit

private actor BackendLifecycleGate {
    private var paused = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        guard !paused else { return }
        paused = true
        arrivals.forEach { $0.resume() }
        arrivals.removeAll()
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilPaused() async {
        guard !paused else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor CleanupCommitGate {
    private var didPause = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        guard !didPause else { return }
        didPause = true
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilPaused() async {
        if didPause { return }
        await withCheckedContinuation { continuation in
            arrivalWaiters.append(continuation)
        }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

/// ClipboardBackend start, stop, publication and cleanup lifetimes on real storage.
@MainActor
final class ClipboardBackendLifecycleTests: XCTestCase {
    func testStartFailureDoesNotPoisonServiceAndIsRetryable() async throws {
        let invalidDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-start-invalid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidDBURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: invalidDBURL) }

        let store = SettingsStore(suiteName: invalidDBURL.appendingPathComponent("settings").path)
        let pasteboard = NSPasteboard.withUniqueName()
        let service = ClipboardBackend(
            databasePath: invalidDBURL.path,
            settingsStore: store,
            monitorPasteboardName: pasteboard.name.rawValue,
            monitorPollingInterval: 0.1
        )

        do {
            try await service.start()
            XCTFail("Expected start() to throw for invalid database path")
        } catch { }

        do {
            try await service.start()
            XCTFail("Expected start() to throw again (retryable) for invalid database path")
        } catch { }
    }

    func testShutdownJoinsDurableWriteAndNextBackendReplaysItExactlyOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-ingest-shutdown-\(UUID().uuidString)", isDirectory: true)
        let spool = directory.appendingPathComponent("ingest", isDirectory: true)
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasteboard = NSPasteboard.withUniqueName()
        let monitor = ClipboardMonitor(pasteboard: pasteboard, pollingInterval: 60, ingestSpoolDirectory: spool)
        let gate = BackendLifecycleGate()
        monitor.beforeDurablePersistenceForTesting = { await gate.pause() }
        monitor.startMonitoring()
        let text = String(repeating: "durable capture at shutdown ", count: 4_000) + "end"
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(text, forType: .string))

        let capture = Task { await monitor.checkClipboard() }
        await gate.waitUntilPaused()
        var didStop = false
        let shutdown = Task {
            await monitor.stopAndWait()
            didStop = true
        }
        await waitForConditionAsync(timeout: 2, pollInterval: 0.01) {
            monitor.isShuttingDownForTesting
        }
        XCTAssertFalse(didStop, "An in-flight durable write still owns the spool")
        await gate.release()
        await capture.value
        await shutdown.value

        let pending = try IngestSpool.discoverPendingEnvelopeURLs(in: spool)
        XCTAssertEqual(pending.count, 1)
        let envelope = try IngestSpool.loadValidatedEnvelope(
            from: XCTUnwrap(pending.first), ingestDirectory: spool, suffix: IngestSpool.pendingEnvelopeSuffix
        )
        XCTAssertEqual(envelope.plainText, text)

        let databasePath = directory.appendingPathComponent("clipboard.db").path
        let settingsStore = SettingsStore(suiteName: directory.appendingPathComponent("settings").path)
        await settingsStore.save(.default)
        let backend = ClipboardBackend(
            databasePath: databasePath,
            settingsStore: settingsStore,
            monitorPasteboardName: pasteboard.name.rawValue,
            monitorPollingInterval: 60
        )
        try await backend.start()
        await waitForConditionAsync(timeout: 3, pollInterval: 0.01) {
            let items = try? await backend.fetchRecent(limit: 10, offset: 0)
            return items?.count == 1 && (try? IngestSpool.discoverPendingEnvelopeURLs(in: spool).isEmpty) == true
        }
        await backend.stop()

        let verifier = StorageService(databasePath: databasePath)
        try await verifier.open()
        let stored = try await verifier.fetchRecent(limit: 10, offset: 0)
        let receipts = try await verifier.repository.ingestReceiptCount()
        await verifier.close()
        XCTAssertEqual(stored.map(\.plainText), [text])
        XCTAssertEqual(stored.first?.useCount, 1)
        XCTAssertEqual(receipts, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: spool.path).isEmpty)
    }

    func testCommitPublisherComputesFileSizeFromPayloadFreeCaptureSummary() async throws {
        let fixture = try await makeHistoryFixture(monitorPollingInterval: 0.1)
        let fileURL = fixture.directory.appendingPathComponent("captured-file.txt")
        let fileData = Data("file metadata must survive payload-free publication".utf8)
        try fileData.write(to: fileURL)
        let inserted = expectation(description: "file capture published")
        let metadata = expectation(description: "computed file size published")
        var capturedID: UUID?
        let observer = Task {
            for await event in fixture.backend.eventStream {
                guard case .history(let committed) = event,
                      case .itemsChanged(let items, let kind) = committed.change,
                      let item = items.first(where: { $0.type == .file && $0.plainText == fileURL.path }) else {
                    continue
                }
                switch kind {
                case .inserted:
                    capturedID = item.id
                    XCTAssertNil(item.fileSizeBytes)
                    inserted.fulfill()
                case .metadata:
                    XCTAssertEqual(item.id, capturedID)
                    XCTAssertEqual(item.fileSizeBytes, fileData.count)
                    metadata.fulfill()
                    return
                default:
                    continue
                }
            }
        }
        defer { observer.cancel() }
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.writeObjects([fileURL as NSURL]))
        await fulfillment(of: [inserted, metadata], timeout: 3, enforceOrder: true)
        await fixture.backend.stop()

        let verifier = StorageService(databasePath: fixture.directory.appendingPathComponent("clipboard.db").path)
        addTeardownBlock { await verifier.close() }
        try await verifier.open()
        let stored = try await verifier.findByID(XCTUnwrap(capturedID))
        let item = try XCTUnwrap(stored)
        XCTAssertNotNil(item.rawData, "The captured file must have inline URL bytes that the journal omits")
        XCTAssertEqual(item.fileSizeBytes, fileData.count)
    }

    func testCommitPublisherPreservesTransactionValuesAndClearWaitsForPublication() async throws {
        let fixture = try await makeHistoryFixture()
        let gate = BackendLifecycleGate()
        await fixture.backend.setHistoryPublicationInterlockForTesting { _ in await gate.pause() }
        let clearDelivered = expectation(description: "clear commit published after both note commits")
        var changes: [CommittedHistoryChange] = []
        let observer = Task {
            for await event in fixture.backend.eventStream {
                guard case .history(let committed) = event else { continue }
                changes.append(committed)
                if case .itemsCleared = committed.change {
                    clearDelivered.fulfill()
                    return
                }
            }
        }
        defer { observer.cancel() }

        try await fixture.backend.updateNote(itemID: fixture.itemID, note: "first committed note")
        await gate.waitUntilPaused()
        try await fixture.backend.updateNote(itemID: fixture.itemID, note: "second committed note")
        let clear = Task { try await fixture.backend.clearAll() }
        await waitForConditionAsync(timeout: 2, pollInterval: 0.01) {
            await fixture.backend.isDrainingHistoryForTesting
        }
        let clearedSnapshot = try await fixture.backend.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(clearedSnapshot.total, 0)
        XCTAssertTrue(changes.isEmpty, "A paused publisher cannot complete the clear publication barrier")
        await gate.release()
        try await clear.value
        await fulfillment(of: [clearDelivered], timeout: 2)
        await fixture.backend.stop()

        XCTAssertEqual(changes.map(\.mutationSeq), Array((fixture.initialMutationSeq + 1)...(fixture.initialMutationSeq + 3)))
        XCTAssertEqual(changes.map(\.totalCount), [1, 1, 0])
        guard changes.count == 3,
              case .itemsChanged(let first, kind: .content) = changes[0].change,
              case .itemsChanged(let second, kind: .content) = changes[1].change,
              case .itemsCleared(let deletedIDs) = changes[2].change else {
            return XCTFail("Expected the two immutable note commits followed by the exact clear set")
        }
        XCTAssertEqual(first.first?.note, "first committed note")
        XCTAssertEqual(second.first?.note, "second committed note")
        XCTAssertEqual(deletedIDs, [fixture.itemID])
        XCTAssertEqual(changes.last?.mutationSeq, clearedSnapshot.mutationSeq)
    }

    func testClearAndDeleteRemoveSearchIndexDiskCaches() async throws {
        for operation in ["clear", "delete"] {
            let fixture = try await makeHistoryFixture()
            let names = [
                "clipboard.db.fullindex.v9.bin", "clipboard.db.fullindex.v9.bin.crc32",
                "clipboard.db.fullindex.v9.bin.metadata.plist", "clipboard.db.shortindex.v5.bin",
                "clipboard.db.shortindex.v5.bin.crc32", "clipboard.db.fullindex.v8.bin",
            ]
            let urls = names.map { fixture.directory.appendingPathComponent($0) }
            for url in urls {
                try Data("publication fixture".utf8).write(to: url)
            }

            if operation == "clear" {
                try await fixture.backend.clearAll()
            } else {
                let page = try await fixture.backend.fetchHistoryPage(limit: 10, after: nil)
                let item = try XCTUnwrap(page.items.first { $0.id == fixture.itemID })
                _ = try await fixture.backend.delete(itemID: item.id)
            }

            for url in urls {
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(operation): \(url.lastPathComponent)")
            }
            await fixture.backend.stop()
        }
    }

    func testSlowPublisherReportsResnapshotWhenItsCommitLogPositionExpires() async throws {
        let fixture = try await makeHistoryFixture()
        let gate = BackendLifecycleGate()
        await fixture.backend.setHistoryPublicationInterlockForTesting { _ in await gate.pause() }
        let gapDelivered = expectation(description: "expired log cursor requests a snapshot")
        var deliveredSequences: [Int64] = []
        var gapSequence: Int64?
        let observer = Task {
            for await event in fixture.backend.eventStream {
                switch event {
                case .history(let committed):
                    deliveredSequences.append(committed.mutationSeq)
                case .historyResnapshotRequired(let mutationSeq):
                    gapSequence = mutationSeq
                    gapDelivered.fulfill()
                    return
                default:
                    continue
                }
            }
        }
        defer { observer.cancel() }

        try await fixture.backend.updateNote(itemID: fixture.itemID, note: "held commit")
        await gate.waitUntilPaused()
        for index in 0...StorageCommitJournal.capacity {
            try await fixture.backend.updateNote(itemID: fixture.itemID, note: "later commit \(index)")
        }
        let snapshot = try await fixture.backend.fetchHistoryPage(limit: 10, after: nil)
        await gate.release()
        await fulfillment(of: [gapDelivered], timeout: 3)
        await fixture.backend.stop()

        XCTAssertEqual(deliveredSequences, [fixture.initialMutationSeq + 1])
        XCTAssertEqual(gapSequence, snapshot.mutationSeq)
        XCTAssertEqual(snapshot.items.first?.note, "later commit \(StorageCommitJournal.capacity)")
    }

    func testOversizedCapturedCommitConvergesWhileBackendIsRunning() async throws {
        let fixture = try await makeHistoryFixture(monitorPollingInterval: 0.01)
        let backend = fixture.backend

        let oversizedPublished = expectation(description: "oversized commit requests a snapshot")
        let clearPublished = expectation(description: "clear remains observable after the journal gap")
        var gapSequence: Int64?
        var clearCommit: CommittedHistoryChange?
        let observer = Task {
            for await event in backend.eventStream {
                switch event {
                case .historyResnapshotRequired(let mutationSeq):
                    gapSequence = mutationSeq
                    oversizedPublished.fulfill()
                case .history(let commit):
                    if case .itemsCleared = commit.change {
                        clearCommit = commit
                        clearPublished.fulfill()
                        return
                    }
                default:
                    break
                }
            }
        }
        defer { observer.cancel() }

        let sentinel = " active oversized capture sentinel"
        let text = String(repeating: "x", count: 8_650_772 - sentinel.utf8.count) + sentinel
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.setString(text, forType: .string))
        await fulfillment(of: [oversizedPublished], timeout: 15)

        let page = try await backend.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(page.total, 2)
        XCTAssertEqual(page.mutationSeq, gapSequence)
        let captured = try XCTUnwrap(page.items.first { $0.plainText.hasSuffix(sentinel) })
        XCTAssertEqual(captured.plainText.utf8.count, 8_650_772)
        // Verify the search snapshot after a journal gap without timing giant-text match evidence.
        let searchRequest = SearchRequest(query: "", mode: .exact, typeFilter: .text, limit: 10)
        let search = try await backend.search(query: searchRequest)
        XCTAssertEqual(Set(search.hits.map(\.item.id)), [fixture.itemID, captured.id])
        XCTAssertEqual(search.total, 2)
        XCTAssertEqual(search.mutationSeq, page.mutationSeq)

        try await backend.clearAll()
        await fulfillment(of: [clearPublished], timeout: 3)
        guard let clearCommit,
              case .itemsCleared(let deletedIDs) = clearCommit.change else {
            return XCTFail("The live publisher must resume with the exact clear commit")
        }
        XCTAssertEqual(Set(deletedIDs), [fixture.itemID, captured.id])
        XCTAssertEqual(clearCommit.totalCount, 0)
        XCTAssertEqual(clearCommit.mutationSeq, page.mutationSeq + 1)
        let emptyPage = try await backend.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertTrue(emptyPage.items.isEmpty)
        XCTAssertEqual(emptyPage.total, 0)
        let emptySearch = try await backend.search(query: searchRequest)
        XCTAssertTrue(emptySearch.hits.isEmpty)
        XCTAssertEqual(emptySearch.total, 0)
        XCTAssertEqual(emptySearch.mutationSeq, emptyPage.mutationSeq)
    }

    /// Copies `texts` one by one through the private pasteboard, waiting until each was read.
    private func copy(_ texts: [String], to pasteboard: NSPasteboard) async {
        for text in texts {
            let baseline = await ClipboardIngestMetrics.shared.getSummary().changeJumpCount
            pasteboard.clearContents()
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.setString(text, forType: .string))
            await waitForConditionAsync(timeout: 3, pollInterval: 0.01) {
                await ClipboardIngestMetrics.shared.getSummary().changeJumpCount > baseline
            }
        }
    }

    private func lockDatabase(in directory: URL) throws -> OpaquePointer {
        var locker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("clipboard.db").path, &locker), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(locker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        return try XCTUnwrap(locker)
    }

    func testCapturesAreStoredAfterTheContentDirectoryWasRemoved() async throws {
        let fixture = try await makeHistoryFixture(monitorPollingInterval: 0.01)
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("content"))
        // Rich data this large is stored in its own file.
        let html = "<p>large rich copy</p><!--" + String(repeating: "x", count: 200_000) + "-->"
        fixture.pasteboard.clearContents()
        XCTAssertTrue(fixture.pasteboard.setData(Data(html.utf8), forType: .html))
        var stored: [ClipboardItemDTO] = []
        await waitForConditionAsync(timeout: 3, pollInterval: 0.02) {
            stored = (try? await fixture.backend.fetchRecent(limit: 10, offset: 0)) ?? []
            return stored.count == 2
        }
        XCTAssertEqual(stored.first?.plainText, "large rich copy")
        XCTAssertNotNil(stored.first?.storageRef)
    }

    func testCapturesSurviveADatabaseThatStaysLockedAndAreStoredOnceInOrder() async throws {
        let fixture = try await makeHistoryFixture(monitorPollingInterval: 0.01)
        var blocks: [CaptureBlock?] = []
        let observer = Task {
            for await event in fixture.backend.eventStream {
                if case .captureBlocked(let block) = event { blocks.append(block) }
            }
        }
        defer { observer.cancel() }
        let locker = try lockDatabase(in: fixture.directory)
        defer { sqlite3_close(locker) }
        let lockedAt = ContinuousClock.now
        // One capture that exists only in memory and one with an envelope on disk.
        let copies = ["small copy while locked", String(repeating: "large copy while locked ", count: 4_000) + "end"]
        await copy(copies, to: fixture.pasteboard)
        await waitForConditionAsync(timeout: 3, pollInterval: 0.01) {
            blocks == [CaptureBlock(reason: .unwritableStorage, isPaused: false)]
        }
        // Outlast the few quick attempts after which a capture used to be dropped.
        try await Task.sleep(until: lockedAt + .milliseconds(2_600))
        XCTAssertEqual(sqlite3_exec(locker, "COMMIT", nil, nil, nil), SQLITE_OK)

        var stored: [ClipboardItemDTO] = []
        await waitForConditionAsync(timeout: 6, pollInterval: 0.02) {
            stored = (try? await fixture.backend.fetchRecent(limit: 10, offset: 0)) ?? []
            return stored.count == 3 && blocks.count == 2
        }
        XCTAssertEqual(stored.prefix(2).map(\.plainText), copies.reversed())
        XCTAssertEqual(stored.prefix(2).map(\.useCount), [1, 1])
        XCTAssertEqual(blocks.last, .some(nil), "The warning must disappear once everything is saved")
    }

    func testStopKeepsCapturesThatALockedDatabaseRefusedForTheNextStart() async throws {
        let fixture = try await makeHistoryFixture(monitorPollingInterval: 0.01)
        let locker = try lockDatabase(in: fixture.directory)
        defer { sqlite3_close(locker) }
        let copies = ["first copy while locked", "second copy while locked"]
        await copy(copies, to: fixture.pasteboard)

        let stoppedIn = await ContinuousClock().measure { await fixture.backend.stop() }
        XCTAssertLessThan(stoppedIn, .seconds(4), "Quit gives the backend five seconds")
        XCTAssertEqual(sqlite3_exec(locker, "COMMIT", nil, nil, nil), SQLITE_OK)

        try await fixture.backend.start()
        var stored: [ClipboardItemDTO] = []
        await waitForConditionAsync(timeout: 3, pollInterval: 0.02) {
            stored = (try? await fixture.backend.fetchRecent(limit: 10, offset: 0)) ?? []
            return stored.count == 3
        }
        XCTAssertEqual(stored.prefix(2).map(\.plainText), copies.reversed())
        XCTAssertEqual(stored.prefix(2).map(\.useCount), [1, 1])
    }

    func testStopStoresSmallCapturesQueuedBehindAnUnreadableEnvelope() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-ingest-queue-stop-\(UUID().uuidString)", isDirectory: true)
        let spool = directory.appendingPathComponent("ingest", isDirectory: true)
        let envelopeURL = try IngestSpool.persistPendingEnvelope(
            for: ClipboardMonitor.RawClipboardData(
                type: .text, plainText: "unreadable for now", rawData: nil, appBundleID: nil, sizeBytes: 18
            ),
            in: spool
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: envelopeURL.path)
        let settingsStore = SettingsStore(suiteName: directory.appendingPathComponent("settings").path)
        await settingsStore.save(.default)
        let pasteboard = NSPasteboard.withUniqueName()
        let backend = ClipboardBackend(
            databasePath: directory.appendingPathComponent("clipboard.db").path,
            settingsStore: settingsStore, monitorPasteboardName: pasteboard.name.rawValue,
            monitorPollingInterval: 0.01
        )
        addTeardownBlock {
            await backend.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        try await backend.start()
        let copies = ["queued first", "queued second"]
        await copy(copies, to: pasteboard)
        let queuedItems = try await backend.fetchRecent(limit: 10, offset: 0)
        XCTAssertTrue(queuedItems.isEmpty, "Both copies wait behind the unreadable envelope")
        await backend.stop()

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: envelopeURL.path)
        let verifier = StorageService(databasePath: directory.appendingPathComponent("clipboard.db").path)
        try await verifier.open()
        let stored = try await verifier.fetchRecent(limit: 10, offset: 0)
        await verifier.close()
        XCTAssertEqual(stored.map(\.plainText), copies.reversed())
        XCTAssertTrue(FileManager.default.fileExists(atPath: envelopeURL.path), "The envelope replays on the next start")
    }

    func testCompressedReplayKeepsItsCaptureTime() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-ingest-compressed-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let binary = directory.appendingPathComponent("pngquant-test-double")
        let script = """
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --output) shift; output="$1" ;;
                --) shift; input="$1" ;;
            esac
            shift
        done
        /usr/bin/head -c 64 "$input" > "$output"
        """
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let settingsStore = SettingsStore(suiteName: directory.appendingPathComponent("settings").path)
        var settings = SettingsDTO.default
        settings.pngquantBinaryPath = binary.path
        settings.pngquantCopyImageEnabled = true
        settings.showImageThumbnails = false
        await settingsStore.save(settings)
        let png = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scopy/Assets.xcassets/AppIcon.appiconset/icon_16x16.png"))
        let capturedAt = Date().addingTimeInterval(-3_600)
        try IngestSpool.persistPendingEnvelope(
            for: ClipboardMonitor.RawClipboardData(
                type: .image, plainText: "", rawData: png, appBundleID: nil, sizeBytes: png.count, capturedAt: capturedAt
            ),
            in: directory.appendingPathComponent("ingest", isDirectory: true)
        )
        let backend = ClipboardBackend(
            databasePath: directory.appendingPathComponent("clipboard.db").path, settingsStore: settingsStore,
            monitorPasteboardName: NSPasteboard.withUniqueName().name.rawValue, monitorPollingInterval: 60
        )
        addTeardownBlock {
            await backend.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        try await backend.start()
        var stored: [ClipboardItemDTO] = []
        await waitForConditionAsync(timeout: 5, pollInterval: 0.02) {
            stored = (try? await backend.fetchRecent(limit: 10, offset: 0)) ?? []
            return stored.count == 1
        }
        let item = try XCTUnwrap(stored.first)
        XCTAssertEqual(item.sizeBytes, 64, "The fixture must take the compression path")
        XCTAssertEqual(item.createdAt.timeIntervalSince(capturedAt), 0, accuracy: 0.001)
        XCTAssertEqual(item.lastUsedAt.timeIntervalSince(capturedAt), 0, accuracy: 0.001)
    }

    func testStopCancelsInlineCompressionAndStillStoresQueuedInMemoryCaptures() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-ingest-compression-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let binary = directory.appendingPathComponent("pngquant-test-double")
        let script = """
        #!/bin/bash
        trap 'printf cancelled > "$0.cancelled"; exit 0' TERM
        printf '%s' "$$" > "$0.pid.tmp"
        /bin/mv "$0.pid.tmp" "$0.pid"
        SECONDS=0
        while (( SECONDS < 6 )); do :; done
        """
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let settingsStore = SettingsStore(suiteName: directory.appendingPathComponent("settings").path)
        var settings = SettingsDTO.default
        settings.pngquantBinaryPath = binary.path
        settings.pngquantCopyImageEnabled = true
        settings.showImageThumbnails = false
        await settingsStore.save(settings)
        let pasteboard = NSPasteboard.withUniqueName()
        let backend = ClipboardBackend(
            databasePath: directory.appendingPathComponent("clipboard.db").path,
            settingsStore: settingsStore, monitorPasteboardName: pasteboard.name.rawValue,
            monitorPollingInterval: 0.01
        )
        let privatePasteboardName = pasteboard.name.rawValue
        addTeardownBlock {
            await backend.stop()
            await MainActor.run {
                NSPasteboard(name: NSPasteboard.Name(privatePasteboardName)).releaseGlobally()
            }
            try? FileManager.default.removeItem(at: directory)
        }
        try await backend.start()
        let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scopy/Assets.xcassets/AppIcon.appiconset/icon_16x16.png")
        let data = try Data(contentsOf: fixtureURL)
        XCTAssertLessThan(data.count, ScopyThresholds.ingestSpoolBytes)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setData(data, forType: .png))
        let pidURL = URL(fileURLWithPath: binary.path + ".pid")
        await waitForConditionAsync(timeout: 3, pollInterval: 0.01) {
            FileManager.default.fileExists(atPath: pidURL.path)
        }
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidURL, encoding: .utf8)))
        // The consumer is busy compressing, so this small copy waits in the content stream.
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("queued behind the image", forType: .string))
        try await Task.sleep(for: .milliseconds(500))
        await backend.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: binary.path + ".cancelled"),
                      "Stop must cancel the compressor instead of waiting for its normal exit")
        XCTAssertEqual(Darwin.kill(pid, 0), -1, "Stop must join the actual compressor process")
        XCTAssertEqual(errno, ESRCH)

        let verifier = StorageService(databasePath: directory.appendingPathComponent("clipboard.db").path)
        try await verifier.open()
        let stored = try await verifier.fetchRecent(limit: 10, offset: 0)
        await verifier.close()
        XCTAssertEqual(stored.map(\.plainText), ["queued behind the image"],
                       "An in-memory capture cannot replay; the cancelled image envelope can")
    }

    private func makeHistoryFixture(monitorPollingInterval: TimeInterval = 60) async throws -> (
        backend: ClipboardBackend, directory: URL, itemID: UUID, initialMutationSeq: Int64,
        pasteboard: NSPasteboard
    ) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-commit-publication-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databasePath = directory.appendingPathComponent("clipboard.db").path
        let seed = StorageService(databasePath: databasePath)
        try await seed.open()
        let item = try await seed.upsertItem(ClipboardMonitor.ClipboardContent(
            type: .text, plainText: "publication fixture", payload: .none,
            appBundleID: nil, contentHash: "publication-fixture", sizeBytes: 19
        ))
        await seed.close()
        let settings = SettingsStore(suiteName: directory.appendingPathComponent("settings").path)
        await settings.save(.default)
        let pasteboard = NSPasteboard.withUniqueName()
        let backend = ClipboardBackend(
            databasePath: databasePath, settingsStore: settings,
            monitorPasteboardName: pasteboard.name.rawValue, monitorPollingInterval: monitorPollingInterval
        )
        try await backend.start()
        let privatePasteboardName = pasteboard.name.rawValue
        addTeardownBlock {
            await backend.stop()
            await MainActor.run {
                NSPasteboard(name: NSPasteboard.Name(privatePasteboardName)).releaseGlobally()
            }
            try? FileManager.default.removeItem(at: directory)
        }
        let page = try await backend.fetchHistoryPage(limit: 10, after: nil)
        return (backend, directory, item.id, page.mutationSeq, pasteboard)
    }

    // MARK: - Clipboard Service Cleanup

    func testStopDrainsCommittedCleanupAndKeepsItsWriterLockAfterCallerCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-cleanup-cancellation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let databasePath = directory.appendingPathComponent("clipboard.db").path
        let seedStorage = StorageService(databasePath: databasePath)
        try await seedStorage.open()
        let oldest = try await seedStorage.upsertItem(makeTextContent("oldest"))
        try await Task.sleep(nanoseconds: 10_000_000)
        _ = try await seedStorage.upsertItem(makeTextContent("newest"))
        await seedStorage.close()

        let settingsStore = SettingsStore(suiteName: directory.appendingPathComponent("settings").path)
        await settingsStore.save(.default)

        let service = ClipboardBackend(
            databasePath: databasePath,
            settingsStore: settingsStore,
            monitorPasteboardName: NSPasteboard.withUniqueName().name.rawValue,
            monitorPollingInterval: 60
        )
        try await service.start()

        let gate = CleanupCommitGate()
        let publicationGate = CleanupCommitGate()
        await service.setHistoryPublicationInterlockForTesting { _ in
            await publicationGate.pause()
        }
        await service.setCleanupInterlockForTesting { point in
            guard case .afterCommitBeforeFileCleanup(let deletedItemIDs) = point,
                  deletedItemIDs.contains(oldest.id) else { return }
            await gate.pause()
        }

        let removalDelivered = expectation(description: "committed cleanup bulk event delivered")
        var deliveredIDs: [UUID] = []
        let eventTask = Task { @MainActor in
            for await event in service.eventStream {
                guard case .history(let committed) = event,
                      case .itemsRemoved(let itemIDs) = committed.change else { continue }
                deliveredIDs = itemIDs
                removalDelivered.fulfill()
                return
            }
        }
        defer { eventTask.cancel() }

        var patch = SettingsPatch()
        patch.maxItems = 1
        let updateTask = Task {
            try await service.updateSettings(patch)
        }

        await gate.waitUntilPaused()
        await publicationGate.waitUntilPaused()
        updateTask.cancel()
        let stopTask = Task { await service.stop() }
        await waitForConditionAsync(timeout: 2, pollInterval: 0.01) {
            await service.isDrainingStorageRequestsForTesting
        }
        do {
            _ = try await service.fetchRecent(limit: 1, offset: 0)
            XCTFail("Shutdown must reject new storage requests while draining the admitted ones")
        } catch {
            if case ClipboardBackend.ClipboardBackendError.notStarted = error {
                // Expected: the admitted cleanup owns the store, but new callers cannot borrow it.
            } else {
                XCTFail("Unexpected shutdown admission error: \(error)")
            }
        }

        let lockPath = directory.appendingPathComponent(StorageRootLock.lockFileName).path
        do {
            let descriptor = try StorageRootLock.lockFile(atPath: lockPath)
            close(descriptor)
            XCTFail("Shutdown released its writer lock while committed cleanup was still paused")
        } catch {
            XCTAssertEqual(error as? StorageRootLock.HeldByAnotherProcess, .init(rootPath: directory.path))
        }

        await gate.release()
        await waitForConditionAsync(timeout: 2, pollInterval: 0.01) {
            await service.isDrainingHistoryForTesting
        }
        do {
            let descriptor = try StorageRootLock.lockFile(atPath: lockPath)
            close(descriptor)
            XCTFail("Shutdown released its writer lock before publishing the final committed sequence")
        } catch {
            XCTAssertEqual(error as? StorageRootLock.HeldByAnotherProcess, .init(rootPath: directory.path))
        }
        await publicationGate.release()
        await fulfillment(of: [removalDelivered], timeout: 2.0)
        _ = try? await updateTask.value
        await stopTask.value
        let reacquired = try StorageRootLock.lockFile(atPath: lockPath)
        close(reacquired)

        XCTAssertEqual(deliveredIDs, [oldest.id])
        let verifier = StorageService(databasePath: databasePath)
        try await verifier.open()
        let remainingCount = try await verifier.getItemCount()
        await verifier.close()
        XCTAssertEqual(remainingCount, 1)
    }

    private func makeTextContent(_ text: String) -> ClipboardMonitor.ClipboardContent {
        ClipboardMonitor.ClipboardContent(
            type: .text,
            plainText: text,
            payload: .none,
            appBundleID: "com.scopy.tests",
            contentHash: "cleanup-\(text)-\(UUID().uuidString)",
            sizeBytes: text.utf8.count
        )
    }
}
