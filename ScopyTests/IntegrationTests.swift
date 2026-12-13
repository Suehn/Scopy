import AppKit
import SQLite3
import XCTest
@testable import ScopyKit

@MainActor
final class ScopyWorkflowTests: XCTestCase {
    // Inspect the actual installed timer. Checking only a policy function misses a timer
    // still wired to 500 ms, and a 700 ms negative wait accepts a mistaken 1 s setting.
    func testSavedAndLiveIntervalsReachTheMonitor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = SettingsStore(suiteName: root.appendingPathComponent("settings").path)
        var settings = SettingsDTO.default
        settings.clipboardPollingIntervalMs = 2000
        await store.save(settings)
        let board = NSPasteboard.withUniqueName()
        let backend = ClipboardBackend(
            databasePath: root.appendingPathComponent("clipboard.db").path,
            settingsStore: store,
            monitorPasteboardName: board.name.rawValue
        )
        addTeardownBlock { @MainActor in
            await backend.stop()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        try await backend.start()

        for (requested, expected) in [(2000, 2.0), (500, 0.1), (501, 0.501), (100, 0.1), (1000, 1.0)] {
            if requested != settings.clipboardPollingIntervalMs {
                var draft = settings
                draft.clipboardPollingIntervalMs = requested
                settings = try await backend.updateSettings(.from(baseline: settings, draft: draft))
            }
            let scheduled = await backend.scheduledIntervalForTesting()
            XCTAssertEqual(settings.clipboardPollingIntervalMs, requested)
            XCTAssertEqual(try XCTUnwrap(scheduled), expected, accuracy: 0.000_001, "\(requested) ms")
        }
    }

    func testFailedStartCanRecoverAndCaptureOnTheSameService() async throws {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        // A directory where SQLite needs a file blocks the first attempt.
        try FileManager.default.createDirectory(atPath: stack.databasePath, withIntermediateDirectories: false)
        do {
            try await stack.start()
            XCTFail("SQLite cannot use a directory as its database")
        } catch {
            try FileManager.default.removeItem(atPath: stack.databasePath)
        }

        try await stack.start()
        let item = try await stack.capture("after recovery")
        let history = try await stack.client.fetchRecent(limit: 2, offset: 0)
        XCTAssertEqual(history.map(\.id), [item.id])
    }

    func testCaptureNotePinUndoAndRestartUseTheSameHistory() async throws {
        let stack = try await RealStack.service(pollingInterval: nil)
        addTeardownBlock { await stack.tearDown() }
        let service = stack.client
        let first = try await stack.capture("first 中文")
        let second = try await stack.capture("second")
        let recent = try await service.fetchRecent(limit: 3, offset: 0)
        XCTAssertEqual(recent.map(\.id), [second.id, first.id])
        try await service.updateNote(itemID: first.id, note: "唯一备注")
        try await service.pin(itemID: first.id)
        let query = SearchRequest(query: "唯一备注", mode: .exact, limit: 10, offset: 0)
        let matches = try await service.search(query: query)
        XCTAssertEqual(matches.hits.map(\.item.id), [first.id])
        XCTAssertEqual(matches.hits.first?.matchContext?.fragments.map(\.source), [.note])

        _ = try await service.delete(itemID: first.id)
        let deleted = try await service.search(query: query)
        XCTAssertTrue(deleted.hits.isEmpty)
        let restored = try await service.undoDelete(itemID: first.id)
        XCTAssertEqual(restored.items.map(\.id), [first.id])
        _ = try await service.delete(itemID: second.id)
        await service.stopAndWait()

        // Reopen the same data with a new service and an empty in-memory search index.
        let reopened = ClipboardServiceFactory.create(
            databasePath: stack.databasePath, settingsStore: stack.settingsStore,
            monitorPasteboardName: stack.pasteboard.name.rawValue
        )
        addTeardownBlock { @MainActor in await reopened.stopAndWait() }
        try await reopened.start()
        let rows = try await reopened.fetchRecent(limit: 3, offset: 0)
        XCTAssertEqual(rows.map(\.id), [first.id])
        XCTAssertEqual(rows.first?.isPinned, true)
        let after = try await reopened.search(query: query)
        XCTAssertEqual(after.hits.map(\.item.id), [first.id])
        try await reopened.copyToClipboard(itemID: first.id)
        XCTAssertEqual(stack.pasteboard.string(forType: .string), first.plainText)
    }
}

final class SettingsStorePersistenceTests: XCTestCase {
    private var settingsDirectory: URL!

    override func setUpWithError() throws {
        settingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-settingsstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: settingsDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: settingsDirectory)
    }

    func testSettingsSurviveReopeningTheStore() async {
        let path = settingsDirectory.appendingPathComponent("settings").path
        let store = SettingsStore(suiteName: path)
        var settings = await store.load()
        settings.clipboardPollingIntervalMs = 1200
        settings.markdownChatGPTLayoutScalePercent = 125
        settings.pngquantBinaryPath = "/tmp/pngquant"
        settings.pngquantMarkdownExportEnabled = false
        settings.pngquantMarkdownExportQualityMin = 60
        settings.pngquantMarkdownExportQualityMax = 75
        settings.pngquantMarkdownExportSpeed = 11
        settings.pngquantMarkdownExportColors = 128
        settings.pngquantCopyImageEnabled = true
        settings.pngquantCopyImageQualityMin = 55
        settings.pngquantCopyImageQualityMax = 70
        settings.pngquantCopyImageSpeed = 1
        settings.pngquantCopyImageColors = 64
        await store.save(settings)

        let reopened = await SettingsStore(suiteName: path).load()
        XCTAssertEqual(reopened, settings)
    }

    func testOutOfRangeSettingsAreClampedOnRead() async throws {
        let path = settingsDirectory.appendingPathComponent("settings").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: path))
        for (interval, scale, expectedInterval, expectedScale) in [(10, 50, 100, 80), (1200, 175, 1200, 175), (99999, 250, 2000, 200)] {
            defaults.set(["clipboardPollingIntervalMs": interval, "markdownChatGPTLayoutScalePercent": scale], forKey: "ScopySettings")
            let loaded = await SettingsStore(suiteName: path).load()
            XCTAssertEqual(loaded.clipboardPollingIntervalMs, expectedInterval)
            XCTAssertEqual(loaded.markdownChatGPTLayoutScalePercent, expectedScale)
        }
    }

    func testPngquantSettingsClampedWhenDecoding() async {
        let suiteName = settingsDirectory.appendingPathComponent("settings").path

        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SettingsStore(suiteName: suiteName)

        defaults.set(
            [
                "pngquantMarkdownExportSpeed": 999,
                "pngquantMarkdownExportColors": 1,
                "pngquantMarkdownExportQualityMin": 90,
                "pngquantMarkdownExportQualityMax": 10,
                "pngquantCopyImageSpeed": 0,
                "pngquantCopyImageColors": 999
            ],
            forKey: "ScopySettings"
        )

        let loaded = await store.load()
        XCTAssertEqual(loaded.pngquantMarkdownExportSpeed, 11)
        XCTAssertEqual(loaded.pngquantMarkdownExportColors, 2)
        XCTAssertEqual(loaded.pngquantMarkdownExportQualityMin, 90)
        XCTAssertEqual(loaded.pngquantMarkdownExportQualityMax, 90)
        XCTAssertEqual(loaded.pngquantCopyImageSpeed, 1)
        XCTAssertEqual(loaded.pngquantCopyImageColors, 256)
    }
}

@MainActor
final class SearchHintTests: XCTestCase {

    /// A view model over an unstarted real service: the hint depends only on the query state.
    private func makeViewModel() async throws -> HistoryViewModel {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        return stack.makeViewModel()
    }

    func testSearchHintFollowsTheActiveQueryAndDisappearsWhenCoverageIsComplete() async throws {
        let model = try await makeViewModel()
        model.searchMode = .exact
        model.searchQuery = " ab "
        let shortHint = try XCTUnwrap(model.searchCoverageHint)
        XCTAssertTrue(shortHint.contains("2000"))
        model.searchQuery = "abc"
        XCTAssertNil(model.searchCoverageHint)

        model.searchMode = .regex
        let regexHint = try XCTUnwrap(model.searchCoverageHint)
        XCTAssertTrue(regexHint.contains("2000"))
        XCTAssertNotEqual(regexHint, shortHint)
        model.searchMode = .fuzzyPlus
        model.searchCoverage = .stagedRefine
        let progress = try XCTUnwrap(model.searchCoverageHint)
        XCTAssertNotEqual(progress, regexHint)
        model.searchCoverage = .complete
        XCTAssertNil(model.searchCoverageHint)
    }

    func testApplySettingsDoesNotOverrideManualSessionSearchMode() async throws {
        let viewModel = try await makeViewModel()

        var initial = SettingsDTO.default
        initial.defaultSearchMode = .exact
        viewModel.applySettings(initial)

        viewModel.searchMode = .regex

        var updated = SettingsDTO.default
        updated.defaultSearchMode = .fuzzyPlus
        viewModel.applySettings(updated)

        XCTAssertEqual(viewModel.searchMode, .regex)
    }
}

/// Deletes are committed as soft deletes, so a crash inside the Undo window loses nothing and
/// leaves nothing behind: the next start purges the row and its external file.
@MainActor
final class SoftDeleteStartupPurgeTests: XCTestCase {
    func testStartPurgesRowsSoftDeletedBeforeACrashTogetherWithTheirFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-soft-delete-crash-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("clipboard.db").path
        let pasteboard = NSPasteboard.withUniqueName()
        let privatePasteboardName = pasteboard.name.rawValue
        addTeardownBlock {
            await MainActor.run {
                NSPasteboard(name: NSPasteboard.Name(privatePasteboardName)).releaseGlobally()
            }
            try? FileManager.default.removeItem(at: directory)
        }

        let crashed = StorageService(databasePath: path)
        try await crashed.open()
        let bytes = Data(repeating: 0x42, count: StorageService.externalStorageThreshold + 1)
        let deleted = try await crashed.upsertItem(ClipboardMonitor.ClipboardContent(
            type: .image, plainText: "[Image]", payload: .data(bytes),
            appBundleID: nil, contentHash: "crash-inside-undo", sizeBytes: bytes.count
        ))
        let kept = try await crashed.upsertItem(ClipboardMonitor.ClipboardContent(
            type: .text, plainText: "kept", payload: .none,
            appBundleID: nil, contentHash: "crash-kept", sizeBytes: 4
        ))
        let payloadPath = try XCTUnwrap(deleted.storageRef)
        let deletion = try await crashed.softDeleteItem(deleted.id)
        XCTAssertTrue(deletion.deleted)
        // The process dies inside the Undo window: no purge ran.
        await crashed.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadPath))
        XCTAssertEqual(try Self.physicalRowCount(path), 2)

        let backend = ClipboardBackend(
            databasePath: path,
            settingsStore: SettingsStore(suiteName: directory.appendingPathComponent("settings").path),
            monitorPasteboardName: privatePasteboardName,
            monitorPollingInterval: 60
        )
        try await backend.start()
        let undo = try await backend.undoDelete(itemID: deleted.id)
        XCTAssertEqual(undo.missingItemIDs, [deleted.id], "The previous session's Undo is over")
        let page = try await backend.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(page.items.map(\.id), [kept.id])
        XCTAssertEqual(page.total, 1)
        await backend.stop()

        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadPath), "The purge unlinks the unreferenced payload")
        XCTAssertEqual(try Self.physicalRowCount(path), 1)
    }

    private static func physicalRowCount(_ path: String) throws -> Int {
        let connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READONLY)
        defer { connection.close() }
        let statement = try connection.prepare("SELECT COUNT(*) FROM clipboard_items")
        XCTAssertTrue(try statement.step())
        return statement.columnInt(0)
    }
}
