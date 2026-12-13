import Foundation
import XCTest
import ScopyKit

@testable import Scopy

@MainActor
final class HistoryItemMarkdownExportControllerTests: XCTestCase {
    private let exportResolutionPercentUserDefaultsKey = "ScopyMarkdownExportResolutionPercent"

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            HistoryItemPresentationCache.shared.clearCaches()
        }
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: exportResolutionPercentUserDefaultsKey)
        MainActor.assumeIsolated {
            HistoryItemPresentationCache.shared.clearCaches()
        }
        super.tearDown()
    }

    func testOpeningTheMenuDoesNotComputeExactExportEligibility() async {
        let cache = HistoryItemPresentationCache.shared
        for (type, text, expected) in [
            (ClipboardItemType.text, "# Title\n\n- bullet", true),
            (.html, "\n**cached**\n", true),
            (.text, "just a plain sentence", false)
        ] {
            let item = makeItem(type: type, plainText: text)
            let revision = ClipboardItemContentRevision(item: item)
            let offered = HistoryItemMarkdownExportController.canOfferPNGMenuItem(
                item: item, contentRevision: revision, filePreviewInfo: nil
            )
            XCTAssertEqual(offered, expected, text)
            XCTAssertEqual(cache.cachedMarkdownMenuSignal(for: revision), expected, text)
            XCTAssertNil(cache.cachedMarkdownExportCapability(for: revision), "Opening the menu must stay cheap")
            XCTAssertEqual(HistoryItemMarkdownExportController.canExportPNG(item: item, filePreviewInfo: nil), expected, text)
            XCTAssertEqual(cache.cachedMarkdownExportCapability(for: revision), expected, text)
            if offered {
                let source = await HistoryItemMarkdownExportController.loadMarkdownSource(item: item, filePreviewInfo: nil)
                XCTAssertEqual(source, text, "Export must preserve the original whitespace")
            }
        }
    }

    func testPreviewDecisionSupersedesTheInitialMenuHintInBothDirections() {
        for (text, initial) in [("plain text", false), ("# Heading", true)] {
            let item = makeItem(type: .text, plainText: text)
            XCTAssertEqual(HistoryItemMarkdownExportController.canOfferPNGMenuItem(item: item, filePreviewInfo: nil), initial)
            HistoryItemPresentationCache.shared.storeMarkdownExportCapability(!initial, for: item)
            XCTAssertEqual(HistoryItemMarkdownExportController.canOfferPNGMenuItem(item: item, filePreviewInfo: nil), !initial)
        }
    }

    func testFileMenuEligibilityAndLoadedSourceAgree() async throws {
        let text = "# 标题\n\n- bullet\n"
        for (name, eligible) in [("note.md", true), ("note.txt", false)] {
            let url = try createTemporaryFile(named: name, contents: text)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let item = makeItem(type: .file, plainText: url.path)
            let preview = try XCTUnwrap(FilePreviewSupport.previewInfo(from: url.path))
            XCTAssertEqual(HistoryItemMarkdownExportController.canOfferPNGMenuItem(item: item, filePreviewInfo: preview), eligible, name)
            XCTAssertEqual(HistoryItemMarkdownExportController.canExportPNG(item: item, filePreviewInfo: preview), eligible, name)
            let source = await HistoryItemMarkdownExportController.loadMarkdownSource(item: item, filePreviewInfo: preview)
            XCTAssertEqual(source, eligible ? text : nil, name)
        }
    }

    func testExportResolutionUsesStoredSelectionAndFallsBackForUnsupportedValues() {
        for (percent, scale) in [(150, 1.5), (125, 1.0), (200, 2.0)] {
            UserDefaults.standard.set(percent, forKey: exportResolutionPercentUserDefaultsKey)
            XCTAssertEqual(HistoryItemMarkdownExportController.defaultResolutionScale(), CGFloat(scale), "\(percent)%")
        }
    }

    private func makeItem(type: ClipboardItemType, plainText: String) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: UUID(),
            type: type,
            contentHash: UUID().uuidString,
            plainText: plainText,
            appBundleID: "com.test.app",
            createdAt: Date(timeIntervalSince1970: 1),
            lastUsedAt: Date(timeIntervalSince1970: 2),
            isPinned: false,
            sizeBytes: plainText.utf8.count,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
    }

    private func createTemporaryFile(named name: String, contents: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-markdown-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
