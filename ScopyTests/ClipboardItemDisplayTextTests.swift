import Foundation
import ScopyKit
import XCTest
@testable import Scopy

/// The display text of a clipboard item and the word and line metrics shown beside it.
@MainActor
final class ClipboardItemDisplayTextTests: XCTestCase {
    func testTextMetadataShowsWordAndLineCountsAndTheLastFifteenCharacters() {
        let examples: [(text: String, words: Int, lines: Int, tail: String)] = [
            ("", 0, 1, ""),
            ("hello world", 2, 1, "hello world"),
            ("你好 世界", 4, 1, "你好 世界"),
            ("你好 hello world，123", 5, 1, "...hello world，123"),
            ("don’t stop", 2, 1, "don’t stop"),
            ("v0.43.13", 3, 1, "v0.43.13"),
            ("a\r\nb", 2, 3, "a  b"),
            ("\n\n", 0, 3, "  "),
            ("a\u{2028}b\u{2029}c", 3, 3, "a\u{2028}b\u{2029}c"),
            ("emoji🙂test\nnext", 3, 2, "emoji🙂test next"),
            ("1234567890123456", 1, 1, "...234567890123456"),
            ("X👩🏽‍💻12345678901234", 2, 1, "...👩🏽‍💻12345678901234")
        ]
        for (text, words, lines, tail) in examples {
            let display = ClipboardItemDisplayText.shared.displayTexts(for: makeTextItem(plainText: text))
            let counts = "\(String(localized: "\(words) words")) · \(String(localized: "\(lines) lines"))"
            XCTAssertEqual(display.metadata, "\(counts) · \(tail)", text.debugDescription)
            XCTAssertEqual(TextMetrics.displayWordUnitCount(for: text), words, text.debugDescription)
        }
    }

    func testFileRowsShowTheFirstFilenameCountSizeAndNote() {
        let display = ClipboardItemDisplayText.shared
        let unknown = String(localized: "Unknown size")
        let single = makeFileItem(plainText: "/tmp/report.txt", note: "draft", fileSizeBytes: nil)
        XCTAssertEqual(display.title(for: single), "report.txt")
        XCTAssertEqual(display.metadata(for: single), "\(unknown) · draft")

        let multiple = makeFileItem(plainText: "\n/tmp/a.txt\n\n/tmp/b.txt\n", note: "note", fileSizeBytes: 1024)
        let pair = display.displayTexts(for: multiple)
        XCTAssertEqual(pair.title, String(localized: "\("a.txt") + \(1) more"))
        XCTAssertEqual(pair.metadata, "\(String(localized: "\(2) files")) · \(Localization.formatBytes(1024)) · note")
        XCTAssertEqual(display.cachedTitle(for: multiple), pair.title)
        XCTAssertEqual(display.cachedMetadata(for: multiple), pair.metadata)

        let empty = makeFileItem(plainText: "/tmp/empty.dat", note: nil, fileSizeBytes: 0)
        XCTAssertEqual(display.metadata(for: empty), Localization.formatBytes(0))
        let large = makeFileItem(plainText: "/tmp/large.dat", note: nil, fileSizeBytes: 5 * 1024 * 1024 * 1024)
        XCTAssertTrue(display.metadata(for: large).hasSuffix("GB"), "5 GiB must not wrap to MB")
    }

    @MainActor
    func testTextSearchMetadataPrefixIsStructuredIndependentlyFromTailSeparators() {
        let item = makeTextItem(plainText: "first · second · third")

        let display = ClipboardItemDisplayText.shared.displayTexts(for: item)

        let expectedPrefix = "\(String(localized: "\(3) words")) · \(String(localized: "\(1) lines"))"
        XCTAssertEqual(display.searchMetadataPrefix, expectedPrefix)
        XCTAssertTrue(display.metadata.hasPrefix(expectedPrefix + " · "))
    }

    @MainActor
    func testPrewarmCachesTitleAndMetadata() async {
        let item = makeTextItem(plainText: "hello world")
        ClipboardItemDisplayText.shared.clearCaches()

        XCTAssertNil(ClipboardItemDisplayText.shared.cachedTitle(for: item))
        XCTAssertNil(ClipboardItemDisplayText.shared.cachedMetadata(for: item))

        let task = ClipboardItemDisplayText.shared.prewarm(items: [item])
        await task?.value

        let cachedTitle = ClipboardItemDisplayText.shared.cachedTitle(for: item)
        let cachedMetadata = ClipboardItemDisplayText.shared.cachedMetadata(for: item)

        XCTAssertEqual(cachedTitle, ClipboardItemDisplayText.shared.title(for: item))
        XCTAssertEqual(cachedMetadata, ClipboardItemDisplayText.shared.metadata(for: item))
    }

    @MainActor
    func testDisplayCacheSeparatesSameIDMissingHashEqualLengthContent() {
        let itemID = UUID(uuidString: "77777777-7777-7777-7777-777777777777")!
        let first = makeTextItem(id: itemID, contentHash: "", plainText: "AB")
        let replacement = makeTextItem(id: itemID, contentHash: "", plainText: "CD")
        ClipboardItemDisplayText.shared.clearCaches()

        XCTAssertEqual(ClipboardItemDisplayText.shared.title(for: first), "AB")
        XCTAssertNil(ClipboardItemDisplayText.shared.cachedTitle(for: replacement))
        XCTAssertEqual(ClipboardItemDisplayText.shared.title(for: replacement), "CD")
    }

    @MainActor
    func testDisplayCachesEvictOldestRevisionAndAdmitReplacementAtExactCapacity() {
        let cache = ClipboardItemDisplayText.shared
        cache.configureCacheCapacityForTesting(2)
        defer { cache.restoreDefaultCacheCapacityForTesting() }

        let replacedID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let first = makeTextItem(id: replacedID, contentHash: "", plainText: "first")
        let second = makeTextItem(plainText: "second")
        let replacement = makeTextItem(id: replacedID, contentHash: "", plainText: "replacement")

        _ = cache.displayTexts(for: first)
        _ = cache.displayTexts(for: second)
        XCTAssertEqual(cache.cacheEntryCountsForTesting.title, 2)
        XCTAssertEqual(cache.cacheEntryCountsForTesting.metadata, 2)

        _ = cache.displayTexts(for: replacement)

        XCTAssertNil(cache.cachedTitle(for: first))
        XCTAssertNil(cache.cachedMetadata(for: first))
        XCTAssertEqual(cache.cachedTitle(for: second), "second")
        XCTAssertEqual(cache.cachedTitle(for: replacement), "replacement")
        XCTAssertEqual(cache.cacheEntryCountsForTesting.title, 2)
        XCTAssertEqual(cache.cacheEntryCountsForTesting.metadata, 2)
    }

    @MainActor
    func testDisplayPrewarmCoalescesRapidSupersessionAndCleansBookkeeping() async {
        let cache = ClipboardItemDisplayText.shared
        cache.configureCacheCapacityForTesting(2)
        defer { cache.restoreDefaultCacheCapacityForTesting() }

        let staleItems = [
            makeTextItem(plainText: "stale-one"),
            makeTextItem(plainText: "stale-two")
        ]
        let latestItems = [
            makeTextItem(plainText: "latest-one"),
            makeTextItem(plainText: "latest-two")
        ]

        let firstWorker = cache.prewarm(items: staleItems)
        let coalescedWorker = cache.prewarm(items: latestItems)
        XCTAssertNotNil(firstWorker)
        XCTAssertNotNil(coalescedWorker)

        await coalescedWorker?.value

        XCTAssertNil(cache.cachedTitle(for: staleItems[0]))
        XCTAssertNil(cache.cachedMetadata(for: staleItems[1]))
        XCTAssertEqual(cache.cachedTitle(for: latestItems[0]), "latest-one")
        XCTAssertNotNil(cache.cachedMetadata(for: latestItems[1]))
        XCTAssertEqual(cache.prewarmInFlightCountForTesting, 0)
        XCTAssertFalse(cache.hasActivePrewarmWorkerForTesting)
        XCTAssertEqual(cache.cacheEntryCountsForTesting.title, 2)
        XCTAssertEqual(cache.cacheEntryCountsForTesting.metadata, 2)
    }

    @MainActor
    func testAllCachedLatestPrewarmCancelsStaleWorkWithoutAdmission() async {
        let cache = ClipboardItemDisplayText.shared
        cache.configureCacheCapacityForTesting(2)
        defer { cache.restoreDefaultCacheCapacityForTesting() }

        let latestItems = [
            makeTextItem(plainText: "cached-latest-one"),
            makeTextItem(plainText: "cached-latest-two")
        ]
        for item in latestItems {
            _ = cache.displayTexts(for: item)
        }
        let staleItems = [
            makeTextItem(plainText: "stale-old-search-one"),
            makeTextItem(plainText: "stale-old-search-two")
        ]

        let worker = cache.prewarm(items: staleItems)
        XCTAssertNotNil(worker)
        XCTAssertNil(cache.prewarm(items: latestItems))
        await worker?.value

        XCTAssertNil(cache.cachedTitle(for: staleItems[0]))
        XCTAssertNil(cache.cachedMetadata(for: staleItems[1]))
        XCTAssertEqual(cache.cachedTitle(for: latestItems[0]), "cached-latest-one")
        XCTAssertNotNil(cache.cachedMetadata(for: latestItems[1]))
        XCTAssertEqual(cache.prewarmInFlightCountForTesting, 0)
        XCTAssertFalse(cache.hasActivePrewarmWorkerForTesting)
    }

    @MainActor
    func testPresentationPrewarmCachesFilePreviewAndMenuSignalWithoutExactCapability() async {
        let markdownItem = makeTextItem(plainText: "# Title\n\nBody")
        let plainItem = makeTextItem(plainText: "plain sentence")
        let fileItem = makeFileItem(plainText: "/tmp/scopy-note.md", note: nil, fileSizeBytes: nil)

        HistoryItemPresentationCache.shared.clearCaches()

        XCTAssertNil(HistoryItemPresentationCache.shared.cachedMarkdownExportCapability(for: markdownItem))
        XCTAssertNil(HistoryItemPresentationCache.shared.cachedMarkdownMenuSignal(for: markdownItem))
        XCTAssertNil(HistoryItemPresentationCache.shared.cachedMarkdownMenuSignal(for: plainItem))
        XCTAssertNil(HistoryItemPresentationCache.shared.cachedFilePreview(for: fileItem))

        let task = HistoryItemPresentationCache.shared.prewarm(items: [markdownItem, plainItem, fileItem])
        await task?.value

        XCTAssertNil(HistoryItemPresentationCache.shared.cachedMarkdownExportCapability(for: markdownItem))
        XCTAssertNil(HistoryItemPresentationCache.shared.cachedMarkdownExportCapability(for: plainItem))
        XCTAssertEqual(HistoryItemPresentationCache.shared.cachedMarkdownMenuSignal(for: markdownItem), true)
        XCTAssertEqual(HistoryItemPresentationCache.shared.cachedMarkdownMenuSignal(for: plainItem), false)

        let cachedFilePreview = HistoryItemPresentationCache.shared.cachedFilePreview(for: fileItem)
        XCTAssertEqual(cachedFilePreview?.path, "/tmp/scopy-note.md")
        XCTAssertEqual(cachedFilePreview?.isMarkdown, true)

        XCTAssertTrue(HistoryItemPresentationCache.shared.markdownExportCapability(for: markdownItem))
        XCTAssertEqual(HistoryItemPresentationCache.shared.cachedMarkdownExportCapability(for: markdownItem), true)
        XCTAssertTrue(HistoryItemPresentationCache.shared.canExportPNG(for: markdownItem, filePreview: nil))
        XCTAssertTrue(HistoryItemPresentationCache.shared.canExportPNG(for: fileItem, filePreview: cachedFilePreview))
    }

    private func makeTextItem(
        id: UUID = UUID(),
        contentHash: String = UUID().uuidString,
        plainText: String
    ) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: id,
            type: .text,
            contentHash: contentHash,
            plainText: plainText,
            appBundleID: nil,
            createdAt: Date(),
            lastUsedAt: Date(),
            isPinned: false,
            sizeBytes: plainText.utf8.count,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
    }

    private func makeFileItem(plainText: String, note: String?, fileSizeBytes: Int?) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: UUID(),
            type: .file,
            contentHash: UUID().uuidString,
            plainText: plainText,
            note: note,
            appBundleID: nil,
            createdAt: Date(),
            lastUsedAt: Date(),
            isPinned: false,
            sizeBytes: plainText.utf8.count,
            fileSizeBytes: fileSizeBytes,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
    }
}
