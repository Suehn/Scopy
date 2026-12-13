import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import ScopyKit

/// Observe what other applications can read and what the user sees in history.
@MainActor
final class ClipboardCopyContractTests: XCTestCase {
    private var stack: RealStack!
    private var board: NSPasteboard { stack.pasteboard }

    override func setUp() async throws {
        stack = try await RealStack.service(start: false)
    }

    override func tearDown() async throws {
        await stack?.tearDown()
        stack = nil
    }

    func testFailedCopyPreservesPreviousPasteAndUsage() async throws {
        let external = Data(repeating: 65, count: ScopyThresholds.externalStorageBytes)
        let html = try await stack.insert("external", type: .html, payload: external)
        let image = try await stack.insert("[Image]", type: .image, payload: external)
        let invalid = try await stack.insert("[Image]", type: .image, payload: Data([0, 1, 2, 3]))
        try await stack.start()
        for item in [html, image] {
            try FileManager.default.removeItem(atPath: XCTUnwrap(item.storageRef))
        }
        let service = stack.client
        let before = try await service.fetchRecent(limit: 3, offset: 0)
        XCTAssertEqual(Set(before.map(\.id)), [html.id, image.id, invalid.id])
        board.clearContents()
        XCTAssertTrue(board.setString("previous copy", forType: .string))
        let revision = board.changeCount

        let unknown = UUID()
        await assertFails(.itemNotFound(unknown)) { try await service.copyToClipboard(itemID: unknown) }
        await assertFails(.payloadUnavailable(html.id)) { try await service.copyToClipboard(itemID: html.id) }
        await assertFails(.payloadUnavailable(image.id)) { try await service.copyToClipboardOptimizedForCodex(itemID: image.id) }
        await assertFails(.imageNotRenderable(invalid.id)) { try await service.copyToClipboard(itemID: invalid.id) }

        XCTAssertEqual(board.changeCount, revision)
        XCTAssertEqual(board.string(forType: .string), "previous copy")
        let after = try await service.fetchRecent(limit: 3, offset: 0)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertEqual(after.map(\.useCount), before.map(\.useCount))
    }

    func testLegacyHTMLWithoutPlainTextPastesIntoRichAndPlainEditors() async throws {
        let data = try XCTUnwrap("<html><body>你好 Hello</body></html>".data(using: .utf16))
        let item = try await stack.insert("", type: .html, payload: data)
        try await stack.start()
        try await stack.client.copyToClipboard(itemID: item.id)
        XCTAssertEqual(board.data(forType: .html), data)
        XCTAssertEqual(board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), "你好 Hello")
    }

    func testOnlyOptimizedPaletteReplayOffersExplicitTIFFAndNormalCopyClearsIt() async throws {
        let screenshot = try TestFixture.data("history-replay-real-screenshot-paletted.png")
        let palette = try await stack.insert("[Image]", type: .image, payload: screenshot)
        let original = try XCTUnwrap(solidImage().representation(using: .png, properties: [:]))
        let standard = try await stack.insert("[Image]", type: .image, payload: original)
        try await stack.start()
        let service = stack.client

        // AppKit can synthesize TIFF for data(forType:) even when only PNG was published.
        // Inspect the native item, which is what the narrow reader needs.
        board.clearContents()
        XCTAssertTrue(board.setString("stale text", forType: .string))
        try await service.copyToClipboardOptimizedForCodex(itemID: palette.id)
        XCTAssertNil(board.string(forType: .string))
        let optimized = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(optimized.data(forType: .png), screenshot)
        let tiff = try XCTUnwrap(optimized.data(forType: .tiff))
        let decoded = try decode(tiff, as: .tiff)
        let source = try decode(screenshot, as: .png)
        XCTAssertEqual(decoded.width, source.width)
        XCTAssertEqual(decoded.height, source.height)
        XCTAssertEqual(decoded.colorSpace?.model, .rgb)
        XCTAssertEqual(decoded.bitsPerComponent, 8)

        try await service.copyToClipboard(itemID: palette.id)
        let normal = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(normal.data(forType: .png), screenshot)
        XCTAssertFalse(normal.types.contains(.tiff))
        XCTAssertNotNil(NSImage(pasteboard: board))

        try await service.copyToClipboardOptimizedForCodex(itemID: standard.id)
        let trueColor = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(trueColor.data(forType: .png), original)
        XCTAssertFalse(trueColor.types.contains(.tiff))
    }

    func testLegacyTIFFPastesAsPNGAndInlinePNGCanBeSharedWithoutReencoding() async throws {
        let image = try solidImage()
        let stored = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        let legacy = try await stack.insert("[Image]", type: .image, payload: XCTUnwrap(image.tiffRepresentation))
        let inline = try await stack.insert("[Image]", type: .image, payload: stored)
        try await stack.start()

        try await stack.client.copyToClipboard(itemID: legacy.id)
        let png = try XCTUnwrap(board.pasteboardItems?.first?.data(forType: .png))
        let converted = try decode(png, as: .png)
        XCTAssertEqual(converted.width, image.pixelsWide)
        XCTAssertEqual(converted.height, image.pixelsHigh)
        XCTAssertNotNil(NSImage(pasteboard: board))

        try await stack.client.copyToClipboard(itemID: inline.id)
        XCTAssertEqual(board.data(forType: .png), stored)
        let urls = try await stack.client.fileURLs(itemID: inline.id)
        let url = try XCTUnwrap(urls.first)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(urls.count, 1)
        XCTAssertEqual(url.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: url), stored)
    }

    func testExternalImagePastesAsOriginalFileAndAsPNG() async throws {
        let png = try TestFixture.data("history-replay-real-screenshot-paletted.png")
        let item = try await stack.insert("[Image]", type: .image, payload: png, sizeBytes: ScopyThresholds.externalStorageBytes)
        try await stack.start()
        try await stack.client.copyToClipboard(itemID: item.id)
        let file = URL(fileURLWithPath: try XCTUnwrap(item.storageRef))
        assertPastedFiles([file])
        XCTAssertEqual(try Data(contentsOf: file), png)
        XCTAssertEqual(board.data(forType: .png), png)
    }

    func testTemporaryScreenshotPastesAsImageWhileFinderSelectionsKeepIdentityAndOrder() async throws {
        let finderImage = try TestFixture.url("history-replay-real-screenshot-paletted.png")
        let screenshot = stack.root.appendingPathComponent("temporary.png")
        let bytes = try Data(contentsOf: finderImage)
        try bytes.write(to: screenshot)
        let temporary = try await insertFiles([screenshot])
        let text = stack.root.appendingPathComponent("note.txt")
        try Data("note".utf8).write(to: text)
        let folder = stack.root.appendingPathComponent("folder", isDirectory: true)
        let bundle = stack.root.appendingPathComponent("Demo.app", isDirectory: true)
        for directory in [folder, bundle.appendingPathComponent("Contents")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var selections: [(UUID, [URL])] = []
        for files in [[finderImage], [text], [folder], [bundle], [text, folder]] {
            selections.append((try await insertFiles(files), files))
        }
        try await stack.start()
        try await stack.client.copyToClipboard(itemID: temporary)
        XCTAssertEqual(board.data(forType: .png), bytes)
        XCTAssertNil(board.propertyList(forType: .init("NSFilenamesPboardType")))
        XCTAssertNil(board.data(forType: .fileURL))

        for (id, files) in selections {
            try await stack.client.copyToClipboard(itemID: id)
            assertPastedFiles(files)
            XCTAssertNil(board.data(forType: .png))
        }

        try FileManager.default.removeItem(at: folder)
        let folderID = try XCTUnwrap(selections.first { $0.1 == [folder] }?.0)
        try await stack.client.copyToClipboard(itemID: folderID)
        XCTAssertEqual(board.string(forType: .string), folder.path)
        XCTAssertNil(board.propertyList(forType: .init("NSFilenamesPboardType")))
    }

    private func insertFiles(_ urls: [URL]) async throws -> UUID {
        let paths = urls.map(\.path)
        return try await stack.insert(
            paths.joined(separator: "\n"), type: .file, payload: JSONEncoder().encode(paths), appBundleID: "com.apple.finder"
        ).id
    }

    private func assertPastedFiles(_ files: [URL], file: StaticString = #filePath, line: UInt = #line) {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.map(\.standardizedFileURL), files.map(\.standardizedFileURL), file: file, line: line)
        XCTAssertEqual(board.propertyList(forType: .init("NSFilenamesPboardType")) as? [String], files.map(\.path), file: file, line: line)
    }

    private func solidImage() throws -> NSBitmapImageRep {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemPurple.setFill()
            rect.fill()
            return true
        }
        return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
    }

    private func decode(_ data: Data, as type: UTType) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier)
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func assertFails(
        _ expected: ClipboardCopyError, file: StaticString = #filePath, line: UInt = #line,
        _ copy: () async throws -> Void
    ) async {
        do {
            try await copy()
            XCTFail("Expected \(expected) but copy reported success", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ClipboardCopyError, expected, file: file, line: line)
        }
    }
}
