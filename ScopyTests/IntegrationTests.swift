import AppKit
import SQLite3
import XCTest
@testable import ScopyKit

@MainActor
final class PollingIntervalSettingTests: XCTestCase {

    private var service: (any ClipboardServiceProtocol)!
    private var tempDirectory: URL?
    private var pasteboard: NSPasteboard!
    private var settingsStore: SettingsStore!

    override func setUp() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-polling-interval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        tempDirectory = baseURL

        settingsStore = SettingsStore(suiteName: baseURL.appendingPathComponent("settings").path)
        var settings = await settingsStore.load()
        settings.clipboardPollingIntervalMs = 2000
        await settingsStore.save(settings)

        pasteboard = NSPasteboard.withUniqueName()

        let dbPath = baseURL.appendingPathComponent("clipboard.db").path
        service = ClipboardServiceFactory.create(
            databasePath: dbPath,
            settingsStore: settingsStore,
            monitorPasteboardName: pasteboard.name.rawValue,
            monitorPollingInterval: nil
        )
        try await service.start()
    }

    override func tearDown() async throws {
        if let service {
            await service.stopAndWait()
        }
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        service = nil
        tempDirectory = nil
        pasteboard = nil
        settingsStore = nil
    }

    func testPollingInterval2000msDelaysCapture() async throws {
        pasteboard.clearContents()
        pasteboard.setString("Delayed capture item", forType: .string)

        try await Task.sleep(nanoseconds: 700_000_000) // 0.7s < 2.0s
        let earlyItems = try await service.fetchRecent(limit: 10, offset: 0)
        XCTAssertFalse(earlyItems.contains(where: { $0.plainText == "Delayed capture item" }))

        await waitForConditionAsync(timeout: 4.0, pollInterval: 0.05) { [service] in
            guard let service else { return false }
            let items = try? await service.fetchRecent(limit: 20, offset: 0)
            return items?.contains(where: { $0.plainText == "Delayed capture item" }) ?? false
        }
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

    func testSaveAndLoadPollingIntervalPersists() async {
        let suiteName = settingsDirectory.appendingPathComponent("settings").path

        let store = SettingsStore(suiteName: suiteName)

        var settings = await store.load()
        settings.clipboardPollingIntervalMs = 1200
        await store.save(settings)

        let loaded = await store.load()
        XCTAssertEqual(loaded.clipboardPollingIntervalMs, 1200)
    }

    func testSaveAndLoadMarkdownLayoutScalePersists() async {
        let suiteName = settingsDirectory.appendingPathComponent("settings").path

        let store = SettingsStore(suiteName: suiteName)

        var settings = await store.load()
        settings.markdownChatGPTLayoutScalePercent = 125
        await store.save(settings)

        let loaded = await store.load()
        XCTAssertEqual(loaded.markdownChatGPTLayoutScalePercent, 125)
    }

    func testSaveAndLoadPngquantSettingsPersist() async {
        let suiteName = settingsDirectory.appendingPathComponent("settings").path

        let store = SettingsStore(suiteName: suiteName)

        var settings = await store.load()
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

        let loaded = await store.load()
        XCTAssertEqual(loaded.pngquantBinaryPath, "/tmp/pngquant")
        XCTAssertFalse(loaded.pngquantMarkdownExportEnabled)
        XCTAssertEqual(loaded.pngquantMarkdownExportQualityMin, 60)
        XCTAssertEqual(loaded.pngquantMarkdownExportQualityMax, 75)
        XCTAssertEqual(loaded.pngquantMarkdownExportSpeed, 11)
        XCTAssertEqual(loaded.pngquantMarkdownExportColors, 128)
        XCTAssertTrue(loaded.pngquantCopyImageEnabled)
        XCTAssertEqual(loaded.pngquantCopyImageQualityMin, 55)
        XCTAssertEqual(loaded.pngquantCopyImageQualityMax, 70)
        XCTAssertEqual(loaded.pngquantCopyImageSpeed, 1)
        XCTAssertEqual(loaded.pngquantCopyImageColors, 64)
    }

    func testPollingIntervalClampedWhenDecoding() async {
        let suiteName = settingsDirectory.appendingPathComponent("settings").path

        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SettingsStore(suiteName: suiteName)

        defaults.set(
            [
                "clipboardPollingIntervalMs": 10
            ],
            forKey: "ScopySettings"
        )
        let minLoaded = await store.load()
        XCTAssertEqual(minLoaded.clipboardPollingIntervalMs, 100)

        defaults.set(
            [
                "clipboardPollingIntervalMs": 99999
            ],
            forKey: "ScopySettings"
        )
        let maxLoaded = await store.load()
        XCTAssertEqual(maxLoaded.clipboardPollingIntervalMs, 2000)
    }

    func testMarkdownLayoutScaleClampedWhenDecoding() async {
        let suiteName = settingsDirectory.appendingPathComponent("settings").path

        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SettingsStore(suiteName: suiteName)

        defaults.set(
            [
                "markdownChatGPTLayoutScalePercent": 175
            ],
            forKey: "ScopySettings"
        )

        let loaded = await store.load()
        XCTAssertEqual(loaded.markdownChatGPTLayoutScalePercent, 175)

        defaults.set(
            [
                "markdownChatGPTLayoutScalePercent": 50
            ],
            forKey: "ScopySettings"
        )
        let minLoaded = await store.load()
        XCTAssertEqual(minLoaded.markdownChatGPTLayoutScalePercent, 80)

        defaults.set(
            [
                "markdownChatGPTLayoutScalePercent": 250
            ],
            forKey: "ScopySettings"
        )
        let maxLoaded = await store.load()
        XCTAssertEqual(maxLoaded.markdownChatGPTLayoutScalePercent, 200)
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

    func testExactShortQueryShowsHint() async throws {
        let viewModel = try await makeViewModel()

        viewModel.searchMode = .exact
        viewModel.searchQuery = "ab"

        let hint = viewModel.searchCoverageHint
        XCTAssertNotNil(hint)
        XCTAssertTrue(hint?.contains("2000") ?? false)
    }

    func testExactLongQueryDoesNotShowHint() async throws {
        let viewModel = try await makeViewModel()

        viewModel.searchMode = .exact
        viewModel.searchQuery = "abc"

        XCTAssertNil(viewModel.searchCoverageHint)
    }

    func testRegexShowsHint() async throws {
        let viewModel = try await makeViewModel()

        viewModel.searchMode = .regex
        viewModel.searchQuery = "Item \\\\d+"

        let hint = viewModel.searchCoverageHint
        XCTAssertNotNil(hint)
        XCTAssertTrue(hint?.contains("2000") ?? false)
    }

    func testFuzzyStagedCoverageShowsProgressHint() async throws {
        let viewModel = try await makeViewModel()

        viewModel.searchMode = .fuzzyPlus
        viewModel.searchQuery = "cmd"
        viewModel.searchCoverage = .stagedRefine

        let hint = viewModel.searchCoverageHint
        XCTAssertNotNil(hint)
        XCTAssertTrue(hint?.contains("full search") ?? false)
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
