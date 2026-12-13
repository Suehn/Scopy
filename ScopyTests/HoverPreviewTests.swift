import AppKit
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Scopy
@testable import ScopyKit

private final class RenderProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var rendered = false

    var hasRendered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rendered
    }

    func markRendered() {
        lock.lock()
        rendered = true
        lock.unlock()
    }
}

/// The history hover preview: intent and liveness policies, the preview pipeline, the image
/// cache and quality policy, and text sizing.
@MainActor
final class HoverPreviewTests: XCTestCase {
    override func tearDown() {
        MainActor.assumeIsolated {
            HoverPreviewImageCache.shared.removeAll()
            HistoryItemPresentationCache.shared.clearCaches()
        }
        super.tearDown()
    }

    func testMarkdownPopoverWidthUsesSharedPreviewFramePolicy() {
        XCTAssertEqual(
            HoverPreviewScreenMetrics.maxMarkdownPopoverWidthPoints(),
            HoverPreviewScreenMetrics.maxPopoverWidthPoints(),
            accuracy: 0.5
        )
    }

    func testCancelledQueuedPreviewTaskDoesNotRunOperation() async {
        let pool = AsyncPermitPool(limit: 1, maxPending: 1)
        let probe = RenderProbe()
        let initialPermit = await pool.acquire()
        XCTAssertTrue(initialPermit)

        let task = Task {
            await HistoryHoverPreviewPipeline.runBudgetedDetached(
                using: pool,
                priority: .utility
            ) {
                probe.markRendered()
            }
        }
        await waitForCondition { await pool.queuedWaiterCount() > 0 }
        task.cancel()
        _ = await task.value

        XCTAssertFalse(probe.hasRendered)
        await pool.release()
    }

    func testCancelledPreviewWorkerKeepsItsPermitUntilWorkReturns() async {
        let pool = AsyncPermitPool(limit: 1, maxPending: 1)
        let cancelled = expectation(description: "worker received cancellation")
        let gate = TestGate()
        let task = Task {
            await HistoryHoverPreviewPipeline.runBudgetedDetached(using: pool, priority: .utility) {
                await withTaskCancellationHandler {
                    await gate.wait()
                    return 42
                } onCancel: {
                    cancelled.fulfill()
                }
            }
        }
        await gate.waitForEntry()
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 1)

        let occupied = await pool.snapshot()
        XCTAssertEqual(occupied.activeCount, 1, "Cancellation must not release a running decoder's permit")
        gate.open()
        let result = await task.value
        XCTAssertNil(result, "A cancelled worker must not deliver a late result")
        let finished = await pool.snapshot()
        XCTAssertEqual(finished.activeCount, 0)
    }

    func testCancellingImagePreviewCancelsPreparationWaitingForData() async throws {
        let item = makeItem(type: .image, contentHash: UUID().uuidString, plainText: "Image")
        let request = HistoryHoverPreviewPipeline.ImageRequest(
            revision: ClipboardItemContentRevision(item: item), storageRef: nil,
            delay: 0, scale: 1, targetWidthPoints: 64, maxLongSidePixels: 1_024
        )
        let readStarted = expectation(description: "image data read started")
        var releaseRead: CheckedContinuation<Data?, Never>?
        var events: [HistoryHoverPreviewPipeline.Event] = []
        let task = Task { @MainActor in
            await HistoryHoverPreviewPipeline.run(
                request: .image(request),
                getImageData: {
                    await withCheckedContinuation { continuation in
                        releaseRead = continuation
                        readStarted.fulfill()
                    }
                },
                isCurrent: { true },
                emit: { events.append($0) }
            )
        }
        await fulfillment(of: [readStarted], timeout: 1)
        task.cancel()
        let eventCountAtCancellation = events.count
        releaseRead?.resume(returning: Data())
        await task.value

        XCTAssertEqual(events.count, eventCountAtCancellation, "Cancelled preparation cannot publish late image state")
    }

    func testHoverReusesDecodedPixelsUntilScaleOrContentChanges() async throws {
        let id = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try writePNG(width: 256, height: 128, to: url)
        let landscape = try Data(contentsOf: url)
        try writePNG(width: 128, height: 256, to: url)
        let portrait = try Data(contentsOf: url)
        var reads = 0

        // Same ID, missing hash, equal text length. A stale hit would show a landscape
        // preview for a portrait image, even though the row itself looks unchanged.
        func hover(_ text: String, _ data: Data, scale: CGFloat) async throws -> CGSize {
            let item = makeItem(id: id, type: .image, contentHash: "", plainText: text)
            let request = HistoryHoverPreviewPipeline.ImageRequest(
                revision: ClipboardItemContentRevision(item: item), storageRef: nil,
                delay: 0, scale: scale, targetWidthPoints: 64, maxLongSidePixels: 1_024
            )
            var images: [CGImage] = []
            var events: [HistoryHoverPreviewPipeline.Event] = []
            await HistoryHoverPreviewPipeline.run(
                request: .image(request),
                getImageData: { reads += 1; return data },
                isCurrent: { true },
                emit: { event in
                    if case .image(let image?) = event { images.append(image) }
                    events.append(event)
                }
            )
            XCTAssertEqual(presentedKinds(events), [.image])
            XCTAssertEqual(images.count, 1)
            let image = try XCTUnwrap(images.first)
            return CGSize(width: image.width, height: image.height)
        }

        let first = try await hover("AB", landscape, scale: 1)
        let repeated = try await hover("AB", landscape, scale: 1)
        XCTAssertEqual(first, CGSize(width: 64, height: 32))
        XCTAssertEqual(repeated, first)
        XCTAssertEqual(reads, 1, "A second hover must reuse the decoded image")
        let retina = try await hover("AB", landscape, scale: 2)
        XCTAssertEqual(retina, CGSize(width: 128, height: 64))
        let replaced = try await hover("CD", portrait, scale: 2)
        XCTAssertEqual(replaced, CGSize(width: 128, height: 256))
    }

    func testTextPreviewSeparatesSameIDMissingHashEqualLengthContent() async throws {
        let itemID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let first = makeItem(id: itemID, type: .text, contentHash: "", plainText: "# AB")
        let replacement = makeItem(id: itemID, type: .text, contentHash: "", plainText: "# CD")
        var documents: [PreparedMarkdownDocument] = []
        for item in [first, replacement] {
            await HistoryHoverPreviewPipeline.run(
                request: .text(HistoryHoverPreviewPipeline.textRequest(item: item, delay: 0)),
                isCurrent: { true },
                emit: { event in
                    if case .text(let state) = event, let document = state.content?.document {
                        documents.append(document)
                    }
                }
            )
        }

        XCTAssertEqual(documents.map(\.source), [first.plainText, replacement.plainText])
        XCTAssertNotEqual(try XCTUnwrap(documents.first).renderKey, try XCTUnwrap(documents.last).renderKey)
    }

    func testFilePreviewKeepsQuickLookSeparateFromImageDecoding() throws {
        let item = makeItem(type: .file, contentHash: "file-hash", plainText: "/tmp/image.png")
        func plan(for path: String, width: CGFloat) throws -> HistoryHoverPreviewPipeline.FilePlan {
            HistoryHoverPreviewPipeline.filePlan(for: .init(
                revision: ClipboardItemContentRevision(item: item),
                previewInfo: try XCTUnwrap(FilePreviewSupport.previewInfo(from: path, requireExists: false)),
                isMarkdown: false, delay: 0, markdownLayoutScale: .percent100,
                scale: 2, targetWidthPoints: width, targetHeightPoints: 300, maxLongSidePixels: 10_000
            ))
        }
        let image = try plan(for: "/tmp/image.png", width: 500)
        let wide = try plan(for: "/tmp/other.pdf", width: 500)
        let tall = try plan(for: "/tmp/other.pdf", width: 100)
        XCTAssertNotEqual(image.cacheKey, wide.cacheKey)
        XCTAssertNotEqual(wide.cacheKey, tall.cacheKey)
        XCTAssertEqual(wide.quickLookMaxSidePixels, 1000)
        XCTAssertEqual(tall.quickLookMaxSidePixels, 600)
    }

    func testMarkdownFilePreviewPresentsBeforeRenderCompletes() async throws {
        let markdownURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("md")
        defer { try? FileManager.default.removeItem(at: markdownURL) }
        try "# File Title\n\nBody".write(to: markdownURL, atomically: true, encoding: .utf8)

        let itemID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let item = makeItem(
            id: itemID,
            type: .file,
            contentHash: UUID().uuidString,
            plainText: markdownURL.path
        )
        let request = HistoryHoverPreviewPipeline.FileRequest(
            revision: ClipboardItemContentRevision(item: item),
            previewInfo: FilePreviewSupport.previewInfo(from: markdownURL.path, requireExists: true)!,
            isMarkdown: true,
            delay: 0,
            markdownLayoutScale: MarkdownRenderLayoutConstants.defaultChatGPTLayoutScale,
            scale: 1,
            targetWidthPoints: 500,
            targetHeightPoints: 400,
            maxLongSidePixels: 10_000
        )

        var events: [HistoryHoverPreviewPipeline.Event] = []
        await HistoryHoverPreviewPipeline.run(
            request: .file(request),
            isCurrent: { true },
            emit: { events.append($0) }
        )

        let textStates = events.compactMap { event -> HistoryHoverPreviewPipeline.TextPreviewState? in
            if case .text(let state) = event { return state }
            return nil
        }
        let renderRequests = events.compactMap { event -> HistoryHoverPreviewPipeline.MarkdownRenderRequest? in
            if case .renderMarkdown(let request) = event { return request }
            return nil
        }

        XCTAssertNil(textStates.first?.content?.text)
        XCTAssertTrue(textStates.first?.content?.isMarkdown == true)
        XCTAssertEqual(textStates.last?.content?.text, "# File Title\n\nBody")
        XCTAssertTrue(textStates.last?.content?.isMarkdown == true)
        XCTAssertNil(textStates.last?.content?.document)
        XCTAssertEqual(presentedKinds(events), [.file])
        XCTAssertEqual(renderRequests.count, 1)
        XCTAssertEqual(renderRequests.first?.source, "# File Title\n\nBody")
    }

    func testMarkdownFilePreviewPresentsPlaceholderBeforeFileReadCompletes() async throws {
        let markdownURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("md")
        let request = HistoryHoverPreviewPipeline.MarkdownFileRequest(
            cacheKey: "file|delayed-read",
            url: markdownURL,
            delay: 0,
            markdownLayoutScale: MarkdownRenderLayoutConstants.defaultChatGPTLayoutScale
        )
        let readStarted = expectation(description: "markdown file read started")
        var releaseRead: CheckedContinuation<String?, Never>?
        var events: [HistoryHoverPreviewPipeline.Event] = []

        let task = Task { @MainActor in
            await HistoryHoverPreviewPipeline.run(
                request: .markdownFile(request),
                readTextFile: { _, _ in
                    readStarted.fulfill()
                    return await withCheckedContinuation { continuation in
                        releaseRead = continuation
                    }
                },
                isCurrent: { true },
                emit: { events.append($0) }
            )
        }

        await fulfillment(of: [readStarted], timeout: 1)

        let initialTextStates = events.compactMap { event -> HistoryHoverPreviewPipeline.TextPreviewState? in
            if case .text(let state) = event { return state }
            return nil
        }
        XCTAssertNil(initialTextStates.first?.content?.text)
        XCTAssertTrue(initialTextStates.first?.content?.isMarkdown == true)
        XCTAssertEqual(presentedKinds(events), [.file])

        releaseRead?.resume(returning: "# Delayed File\n\nBody")
        await task.value

        let finalTextStates = events.compactMap { event -> HistoryHoverPreviewPipeline.TextPreviewState? in
            if case .text(let state) = event { return state }
            return nil
        }
        XCTAssertEqual(finalTextStates.last?.content?.text, "# Delayed File\n\nBody")
        XCTAssertTrue(finalTextStates.last?.content?.isMarkdown == true)
        XCTAssertEqual(presentedKinds(events), [.file])
    }

    func testTextPreviewUsesCachedMarkdownCapabilityAndCachedHTMLMetrics() async {
        let item = makeItem(type: .text, contentHash: "cached-markdown", plainText: "# Title\n\nBody")
        let request = HistoryHoverPreviewPipeline.textRequest(item: item, delay: 0)
        let document = await PreparedMarkdownDocument.prepare(source: item.plainText, layoutScale: request.markdownLayoutScale)
        let renderCacheKey = document.renderKey
        HistoryItemPresentationCache.shared.storeMarkdownExportCapability(true, for: item)
        MarkdownPreviewCache.shared.setMetrics(
            MarkdownContentMetrics(size: CGSize(width: 12, height: 80), hasHorizontalOverflow: true),
            forKey: renderCacheKey
        )

        var events: [HistoryHoverPreviewPipeline.Event] = []
        await HistoryHoverPreviewPipeline.run(
            request: .text(HistoryHoverPreviewPipeline.textRequest(item: item, delay: 0)),
            isCurrent: { true },
            emit: { events.append($0) }
        )

        let textStates = events.compactMap { event -> HistoryHoverPreviewPipeline.TextPreviewState? in
            if case .text(let state) = event { return state }
            return nil
        }
        // Cached HTML and metrics arrive in the single text state that precedes presentation.
        XCTAssertEqual(textStates.count, 1)
        XCTAssertEqual(textStates.first?.content?.text, "# Title\n\nBody")
        XCTAssertTrue(textStates.first?.content?.isMarkdown == true)
        XCTAssertEqual(textStates.last?.content?.document?.html, document.html)
        XCTAssertEqual(
            textStates.last?.markdownContentSize?.width ?? 0,
            HoverPreviewScreenMetrics.maxMarkdownPopoverWidthPoints(),
            accuracy: 0.5
        )
        XCTAssertEqual(presentedKinds(events), [.text])
    }

    func testExpiredMarkdownFileCacheKeepsEachSourceWithItsPreparedDocument() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).md")
        let item = makeItem(type: .file, contentHash: UUID().uuidString, plainText: url.path)
        let revision = ClipboardItemContentRevision(item: item)
        let cacheKey = HistoryHoverPreviewPipeline.markdownFileCacheKey(revision: revision)
        let old = await PreparedMarkdownDocument.prepare(source: "# Old file", layoutScale: .percent100)
        MarkdownPreviewCache.shared.setFilePreview(
            .init(text: old.source, document: old, fetchedAt: .distantPast),
            forKey: cacheKey
        )
        let request = HistoryHoverPreviewPipeline.FileRequest(
            revision: revision,
            previewInfo: try XCTUnwrap(FilePreviewSupport.previewInfo(from: url.path, requireExists: false)),
            isMarkdown: true, delay: 0, markdownLayoutScale: .percent100,
            scale: 1, targetWidthPoints: 500, targetHeightPoints: 400, maxLongSidePixels: 10_000
        )
        var events: [HistoryHoverPreviewPipeline.Event] = []
        await HistoryHoverPreviewPipeline.run(
            request: .file(request),
            readTextFile: { _, _ in "# Changed file" },
            isCurrent: { true },
            emit: { events.append($0) }
        )
        let states = events.compactMap { event -> HistoryHoverPreviewPipeline.TextPreviewState? in
            if case .text(let state) = event { return state }
            return nil
        }
        XCTAssertEqual(states.first?.content?.document?.renderKey, old.renderKey)
        XCTAssertEqual(states.first?.content?.text, old.source)
        XCTAssertEqual(states.last?.content?.text, "# Changed file")
        XCTAssertNil(states.last?.content?.document)

        let render = try XCTUnwrap(events.compactMap { event -> HistoryHoverPreviewPipeline.MarkdownRenderRequest? in
            if case .renderMarkdown(let request) = event { return request }
            return nil
        }.first)
        let task = HistoryHoverPreviewPipeline.makeMarkdownRenderTask(
            request: render,
            isCurrent: { true },
            emit: { events.append($0) }
        )
        await task.value
        let updated = try XCTUnwrap(MarkdownPreviewCache.shared.filePreview(forKey: cacheKey)?.document)
        XCTAssertEqual(updated.source, "# Changed file")
        XCTAssertNotEqual(updated.renderKey, old.renderKey)
        XCTAssertEqual(updated.html, MarkdownHTMLDocumentBuilder.document(source: updated.source, context: updated.context))
    }

    func testMarkdownTextPreviewPresentsBeforeRenderMetricsArrive() async {
        let item = makeItem(type: .text, contentHash: "fresh-markdown", plainText: "# Fresh Title\n\nBody")
        HistoryItemPresentationCache.shared.storeMarkdownExportCapability(true, for: item)

        var events: [HistoryHoverPreviewPipeline.Event] = []
        await HistoryHoverPreviewPipeline.run(
            request: .text(HistoryHoverPreviewPipeline.textRequest(item: item, delay: 0)),
            isCurrent: { true },
            emit: { events.append($0) }
        )

        let textStates = events.compactMap { event -> HistoryHoverPreviewPipeline.TextPreviewState? in
            if case .text(let state) = event { return state }
            return nil
        }
        let renderRequests = events.compactMap { event -> HistoryHoverPreviewPipeline.MarkdownRenderRequest? in
            if case .renderMarkdown(let request) = event { return request }
            return nil
        }

        // The document is rendered during the delay and handed to the WebView (prewarm) before
        // the popover is requested; no on-demand render follows.
        let prewarms = events.compactMap { event -> String? in
            if case .prewarmMarkdownDocument(let document) = event { return document.html }
            return nil
        }
        XCTAssertEqual(textStates.count, 1)
        XCTAssertEqual(textStates.first?.content?.text, "# Fresh Title\n\nBody")
        XCTAssertTrue(textStates.first?.content?.isMarkdown == true)
        XCTAssertNotNil(textStates.first?.content?.document)
        XCTAssertNil(textStates.first?.markdownContentSize, "No metrics before the WebView reported any")
        XCTAssertEqual(prewarms.count, 1)
        XCTAssertEqual(prewarms.first, textStates.first?.content?.document?.html)
        XCTAssertEqual(presentedKinds(events), [.text])
        XCTAssertEqual(renderRequests.count, 0)
        XCTAssertEqual(events.firstIndex { if case .prewarmMarkdownDocument = $0 { return true } else { return false } } ?? -1 < (events.firstIndex { if case .present = $0 { return true } else { return false } } ?? -1), true)
    }

    func testMarkdownRenderTaskRendersBeforeFinalLivenessGate() async {
        let probe = RenderProbe()
        let request = HistoryHoverPreviewPipeline.MarkdownRenderRequest(
            source: "# Title\n\nBody",
            layoutScale: .percent100,
            target: .text
        )
        var emittedHTML: [String] = []

        let task = HistoryHoverPreviewPipeline.makeMarkdownRenderTask(
            request: request,
            isCurrent: { probe.hasRendered },
            emit: { event in
                if case .markdownDocument(let document) = event {
                    emittedHTML.append(document.html)
                }
            },
            prepareDocument: { source, layoutScale in
                let document = await PreparedMarkdownDocument.prepare(source: source, layoutScale: layoutScale)
                probe.markRendered()
                return document
            }
        )

        await task.value

        XCTAssertEqual(emittedHTML.count, 1)
        XCTAssertTrue(emittedHTML.first?.contains("scopy-render-input") == true)
    }

    func testMarkdownRenderTaskDropsHTMLWhenFinalLivenessFails() async {
        let probe = RenderProbe()
        let request = HistoryHoverPreviewPipeline.MarkdownRenderRequest(
            source: "# Stale\n\nBody",
            layoutScale: .percent100,
            target: .text
        )
        var emittedHTML: [String] = []

        let task = HistoryHoverPreviewPipeline.makeMarkdownRenderTask(
            request: request,
            isCurrent: { false },
            emit: { event in
                if case .markdownDocument(let document) = event {
                    emittedHTML.append(document.html)
                }
            },
            prepareDocument: { source, layoutScale in
                let document = await PreparedMarkdownDocument.prepare(source: source, layoutScale: layoutScale)
                probe.markRendered()
                return document
            }
        )

        await task.value

        XCTAssertTrue(probe.hasRendered)
        XCTAssertTrue(emittedHTML.isEmpty)
    }

    func testSuppressionGatePreventsTextPreviewEvents() async {
        let item = makeItem(type: .text, contentHash: "suppressed", plainText: "plain")
        var events: [HistoryHoverPreviewPipeline.Event] = []

        await HistoryHoverPreviewPipeline.run(
            request: .text(HistoryHoverPreviewPipeline.textRequest(item: item, delay: 0)),
            isCurrent: { false },
            emit: { events.append($0) }
        )

        XCTAssertTrue(events.isEmpty)
    }

    func testImageGeometryIsKnownBeforeThePopoverPresents() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-hover-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try writePNG(width: 40, height: 10, to: url)
        let item = makeItem(type: .image, contentHash: UUID().uuidString, plainText: "Image")
        let request = HistoryHoverPreviewPipeline.ImageRequest(
            revision: ClipboardItemContentRevision(item: item),
            storageRef: url.path,
            delay: 0.6,  // the 300 ms prefetch starts well before the popover
            scale: 1,
            targetWidthPoints: 64,
            maxLongSidePixels: 1_024
        )

        var events: [HistoryHoverPreviewPipeline.Event] = []
        await HistoryHoverPreviewPipeline.run(request: .image(request), isCurrent: { true }, emit: { events.append($0) })

        let sizeIndex = try XCTUnwrap(events.firstIndex { if case .imagePixelSize(let size) = $0 { return size == CGSize(width: 40, height: 10) } else { return false } })
        let presentIndex = try XCTUnwrap(events.firstIndex { if case .present = $0 { return true } else { return false } })
        XCTAssertLessThan(sizeIndex, presentIndex)
    }

    func testOtherFileKindPrefetchesQuickLookStillBeforePresenting() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-hover-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("quick look".utf8).write(to: url)
        let item = makeItem(type: .file, contentHash: UUID().uuidString, plainText: url.path)
        let info = try XCTUnwrap(FilePreviewSupport.previewInfo(from: url.path, requireExists: true))
        XCTAssertEqual(info.kind, .other)
        let request = HistoryHoverPreviewPipeline.FileRequest(
            revision: ClipboardItemContentRevision(item: item),
            previewInfo: info,
            isMarkdown: false,
            delay: 0.6,  // the 300 ms prefetch starts well before the popover
            markdownLayoutScale: MarkdownRenderLayoutConstants.defaultChatGPTLayoutScale,
            scale: 1,
            targetWidthPoints: 200,
            targetHeightPoints: 200,
            maxLongSidePixels: 1_024
        )

        var events: [HistoryHoverPreviewPipeline.Event] = []
        await HistoryHoverPreviewPipeline.run(request: .file(request), isCurrent: { true }, emit: { events.append($0) })

        let availabilityIndex = try XCTUnwrap(events.firstIndex { if case .fileAvailability(true) = $0 { return true } else { return false } })
        let presentIndex = try XCTUnwrap(events.firstIndex { if case .present(.file) = $0 { return true } else { return false } })
        XCTAssertLessThan(availabilityIndex, presentIndex)
        XCTAssertTrue(events.contains { if case .image(.some) = $0 { return true } else { return false } })
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func presentedKinds(_ events: [HistoryHoverPreviewPipeline.Event]) -> [HoverPreviewPopoverKind] {
        events.compactMap { event in
            if case .present(let kind) = event { return kind }
            return nil
        }
    }

    private func makeItem(
        id: UUID = UUID(),
        type: ClipboardItemType,
        contentHash: String,
        plainText: String
    ) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: id,
            type: type,
            contentHash: contentHash,
            plainText: plainText,
            note: nil,
            appBundleID: "com.scopy.tests",
            createdAt: Date(),
            lastUsedAt: Date(),
            isPinned: false,
            sizeBytes: plainText.utf8.count,
            fileSizeBytes: nil,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
    }

    // MARK: - Hover Preview Intent Policy

    private let target = CGRect(x: 100, y: 100, width: 100, height: 100)

    func testSafeTriangleSupportsTargetsOnEverySide() throws {
        let cases: [(origin: CGPoint, inside: CGPoint)] = [
            (CGPoint(x: 0, y: 150), CGPoint(x: 50, y: 150)),
            (CGPoint(x: 300, y: 150), CGPoint(x: 250, y: 150)),
            (CGPoint(x: 150, y: 0), CGPoint(x: 150, y: 50)),
            (CGPoint(x: 150, y: 300), CGPoint(x: 150, y: 250))
        ]

        for value in cases {
            let triangle = try XCTUnwrap(
                HoverPreviewIntentPolicy.safeTriangle(
                    origin: value.origin,
                    targetFrame: target,
                    padding: 0
                )
            )
            XCTAssertTrue(triangle.contains(value.inside, boundaryTolerance: 0.001))
        }
    }

    func testSafeTriangleSupportsDiagonalAndNegativeScreenCoordinates() throws {
        let negativeTarget = CGRect(x: -500, y: -300, width: 180, height: 240)
        let origin = CGPoint(x: -700, y: -500)
        let triangle = try XCTUnwrap(
            HoverPreviewIntentPolicy.safeTriangle(origin: origin, targetFrame: negativeTarget, padding: 8)
        )

        XCTAssertTrue(triangle.contains(CGPoint(x: -580, y: -380), boundaryTolerance: 0.5))
        XCTAssertFalse(triangle.contains(CGPoint(x: -760, y: -350), boundaryTolerance: 0.5))
    }

    func testSafeTriangleIncludesTargetCornersAndRejectsOutsidePoint() throws {
        let origin = CGPoint(x: 0, y: 150)
        let triangle = try XCTUnwrap(
            HoverPreviewIntentPolicy.safeTriangle(origin: origin, targetFrame: target, padding: 0)
        )

        XCTAssertTrue(triangle.contains(triangle.firstTargetPoint, boundaryTolerance: 0.001))
        XCTAssertTrue(triangle.contains(triangle.secondTargetPoint, boundaryTolerance: 0.001))
        XCTAssertFalse(triangle.contains(CGPoint(x: 50, y: 250), boundaryTolerance: 0.001))
    }

    func testSafeTriangleRejectsDegenerateAndNonFiniteGeometry() {
        XCTAssertNil(
            HoverPreviewIntentPolicy.safeTriangle(
                origin: CGPoint(x: 0, y: 0),
                targetFrame: .zero,
                padding: 0
            )
        )
        XCTAssertNil(
            HoverPreviewIntentPolicy.safeTriangle(
                origin: CGPoint(x: CGFloat.nan, y: 0),
                targetFrame: target,
                padding: 0
            )
        )
        XCTAssertNil(
            HoverPreviewIntentPolicy.safeTriangle(
                origin: CGPoint(x: 0, y: 0),
                targetFrame: CGRect(x: 100, y: 100, width: CGFloat.infinity, height: 100),
                padding: 0
            )
        )
    }

    func testMissingTargetUsesGraceThenDismisses() {
        var session = HoverPreviewIntentPolicy.Session(origin: .zero, targetFrame: nil)

        XCTAssertEqual(
            session.evaluate(pointer: .zero, targetFrame: nil, elapsed: 0.119),
            .keepAlive(.initialGrace)
        )
        XCTAssertEqual(
            session.evaluate(pointer: .zero, targetFrame: nil, elapsed: 0.120),
            .dismiss(.targetUnavailable)
        )
    }

    func testDirectedTravelSurvivesDelayedLayoutJitterAndResizeUntilArrival() {
        let origin = CGPoint(x: 0, y: 150)
        var session = HoverPreviewIntentPolicy.Session(origin: origin, targetFrame: nil)
        let resized = CGRect(x: 120, y: 80, width: 160, height: 180)
        XCTAssertEqual(session.evaluate(pointer: origin, targetFrame: nil, elapsed: 0.04), .keepAlive(.initialGrace))
        for (time, x, frame) in [(0.08, 20, target), (0.10, 15, target), (0.14, 30, resized), (0.19, 95, resized)] {
            let point = CGPoint(x: x, y: 150)
            XCTAssertEqual(session.evaluate(pointer: point, targetFrame: frame, elapsed: time),
                           .keepAlive(.movingTowardTarget), "Pointer at \(point)")
        }
        let arrival = CGPoint(x: 140, y: 150)
        XCTAssertEqual(session.evaluate(pointer: arrival, targetFrame: resized, elapsed: 0.24), .keepAlive(.insideTarget))
        // A missing AppKit hover callback must not leave a timer alive indefinitely.
        XCTAssertEqual(session.evaluate(pointer: arrival, targetFrame: resized, elapsed: 0.500), .dismiss(.expired))
    }

    func testAcquiredTargetDisappearingDismissesImmediately() {
        var session = makeHorizontalSession()
        XCTAssertEqual(session.evaluate(pointer: CGPoint(x: 1, y: 150), targetFrame: nil, elapsed: 0.01),
                       .dismiss(.targetLost))
    }

    func testStationaryPointerDismissesAfterInitialGrace() {
        var session = makeHorizontalSession()

        XCTAssertEqual(
            session.evaluate(pointer: CGPoint(x: 0, y: 150), targetFrame: target, elapsed: 0.119),
            .keepAlive(.initialGrace)
        )
        XCTAssertEqual(
            session.evaluate(pointer: CGPoint(x: 0, y: 150), targetFrame: target, elapsed: 0.120),
            .dismiss(.noIntent)
        )
    }

    func testLeavingTriangleDismissesImmediately() {
        var session = makeHorizontalSession()

        XCTAssertEqual(
            session.evaluate(pointer: CGPoint(x: 20, y: 260), targetFrame: target, elapsed: 0.02),
            .dismiss(.outsideCorridor)
        )
    }

    func testReversingBeyondToleranceDismisses() {
        var session = makeHorizontalSession()
        _ = session.evaluate(pointer: CGPoint(x: 20, y: 150), targetFrame: target, elapsed: 0.04)

        XCTAssertEqual(
            session.evaluate(pointer: CGPoint(x: 10, y: 150), targetFrame: target, elapsed: 0.08),
            .dismiss(.reversed)
        )
    }

    func testActivatedIntentDismissesWhenProgressStalls() {
        var session = makeHorizontalSession()
        _ = session.evaluate(pointer: CGPoint(x: 20, y: 150), targetFrame: target, elapsed: 0.04)

        XCTAssertEqual(
            session.evaluate(pointer: CGPoint(x: 20, y: 150), targetFrame: target, elapsed: 0.201),
            .dismiss(.stalled)
        )
    }

    private func makeHorizontalSession() -> HoverPreviewIntentPolicy.Session {
        HoverPreviewIntentPolicy.Session(
            origin: CGPoint(x: 0, y: 150),
            targetFrame: target
        )
    }

    // MARK: - Hover Preview Intent Controller

    func testControllerDismissesOnceWhenPointerLeavesCorridor() async {
        let script = CursorScript(
            points: [CGPoint(x: 0, y: 150), CGPoint(x: 20, y: 260)],
            step: 0.02
        )
        let controller = HoverPreviewIntentController(dependencies: script.dependencies)
        let dismissed = expectation(description: "dismissed")
        dismissed.expectedFulfillmentCount = 1
        var finishCount = 0

        controller.start(
            exitPoint: CGPoint(x: 0, y: 150),
            targetFrame: { CGRect(x: 100, y: 100, width: 100, height: 100) },
            shouldKeepAlive: { false },
            onDismiss: { dismissed.fulfill() },
            onFinish: { finishCount += 1 }
        )

        await fulfillment(of: [dismissed], timeout: 1)
        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(finishCount, 1)
    }

    func testCancelStopsControllerWithoutDismissing() async {
        let script = CursorScript(points: [CGPoint(x: 0, y: 150)], step: 0.01, suspends: true)
        let controller = HoverPreviewIntentController(dependencies: script.dependencies)
        var dismissCount = 0
        var finishCount = 0

        controller.start(
            exitPoint: CGPoint(x: 0, y: 150),
            targetFrame: { CGRect(x: 100, y: 100, width: 100, height: 100) },
            shouldKeepAlive: { false },
            onDismiss: { dismissCount += 1 },
            onFinish: { finishCount += 1 }
        )
        XCTAssertTrue(controller.isActive)

        controller.cancel()
        await Task.yield()

        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(dismissCount, 0)
        XCTAssertEqual(finishCount, 1)
    }

    func testControllerKeepsDirectedTravelAlivePastFixedGraceUntilTargetReached() async {
        let script = CursorScript(
            points: [
                CGPoint(x: 0, y: 150),
                CGPoint(x: 3, y: 150),
                CGPoint(x: 10, y: 150),
                CGPoint(x: 20, y: 150),
                CGPoint(x: 35, y: 150),
                CGPoint(x: 50, y: 150),
                CGPoint(x: 70, y: 150),
                CGPoint(x: 90, y: 150),
                CGPoint(x: 105, y: 150)
            ],
            step: 0.025
        )
        let controller = HoverPreviewIntentController(dependencies: script.dependencies)
        var dismissCount = 0

        controller.start(
            exitPoint: CGPoint(x: 0, y: 150),
            targetFrame: { CGRect(x: 100, y: 100, width: 100, height: 100) },
            shouldKeepAlive: { script.currentPoint.x >= 100 },
            onDismiss: { dismissCount += 1 }
        )

        await waitForCondition { !controller.isActive }
        XCTAssertEqual(dismissCount, 0)
        XCTAssertGreaterThan(script.elapsed, 0.120)
        XCTAssertLessThan(script.elapsed, 0.500)
    }

    func testControllerStopsAtHardTimeoutWhenHoverCallbackNeverArrives() async {
        let points = (0...40).map { index in
            CGPoint(x: CGFloat(index * 3), y: 150)
        }
        let script = CursorScript(points: points, step: 0.02)
        let controller = HoverPreviewIntentController(dependencies: script.dependencies)
        let dismissed = expectation(description: "hard-timeout dismissal")
        dismissed.expectedFulfillmentCount = 1

        controller.start(
            exitPoint: CGPoint(x: 0, y: 150),
            targetFrame: { CGRect(x: 1_000, y: 100, width: 100, height: 100) },
            shouldKeepAlive: { false },
            onDismiss: { dismissed.fulfill() }
        )

        await fulfillment(of: [dismissed], timeout: 1)

        XCTAssertFalse(controller.isActive)
        XCTAssertGreaterThanOrEqual(script.elapsed, 0.500)
        XCTAssertLessThan(script.elapsed, 0.540)
    }

    func testStartingNewIntentFinishesPreviousGenerationWithoutDismissingIt() async {
        let script = CursorScript(points: [CGPoint(x: 0, y: 150)], step: 0.01, suspends: true)
        let controller = HoverPreviewIntentController(dependencies: script.dependencies)
        var firstDismissCount = 0
        var firstFinishCount = 0
        var secondFinishCount = 0

        controller.start(
            exitPoint: CGPoint(x: 0, y: 150),
            targetFrame: { CGRect(x: 100, y: 100, width: 100, height: 100) },
            shouldKeepAlive: { false },
            onDismiss: { firstDismissCount += 1 },
            onFinish: { firstFinishCount += 1 }
        )
        controller.start(
            exitPoint: CGPoint(x: 0, y: 150),
            targetFrame: { CGRect(x: 100, y: 100, width: 100, height: 100) },
            shouldKeepAlive: { true },
            onDismiss: { XCTFail("Replacement intent should finish through liveness") },
            onFinish: { secondFinishCount += 1 }
        )

        await waitForCondition { !controller.isActive }
        XCTAssertEqual(firstDismissCount, 0)
        XCTAssertEqual(firstFinishCount, 1)
        XCTAssertEqual(secondFinishCount, 1)
    }

    @MainActor
    private final class CursorScript {
        private var points: [CGPoint]
        private var index = 0
        private var now: TimeInterval = 0
        private let step: TimeInterval
        private let suspends: Bool

        init(points: [CGPoint], step: TimeInterval, suspends: Bool = false) {
            self.points = points
            self.step = step
            self.suspends = suspends
        }

        var dependencies: HoverPreviewIntentController.Dependencies {
            HoverPreviewIntentController.Dependencies(
                cursorLocation: { [weak self] in
                    guard let self, !self.points.isEmpty else { return .zero }
                    return self.points[min(self.index, self.points.count - 1)]
                },
                uptime: { [weak self] in self?.now ?? 0 },
                sleep: { [weak self] _ in
                    guard let self else { return }
                    if self.suspends {
                        try await Task.sleep(nanoseconds: 10_000_000_000)
                    }
                    self.now += self.step
                    self.index = min(self.index + 1, max(0, self.points.count - 1))
                    await Task.yield()
                }
            )
        }

        var currentPoint: CGPoint {
            guard !points.isEmpty else { return .zero }
            return points[min(index, points.count - 1)]
        }

        var elapsed: TimeInterval {
            now
        }
    }

    // MARK: - Hover Preview Liveness Policy

    func testMarkdownRenderStaysCurrentWhenRowHoverTransfersToPresentedPopover() {
        XCTAssertTrue(
            HoverPreviewLivenessPolicy.isMarkdownRenderCurrent(
                isTaskCancelled: false,
                isPreviewInteractionSuppressed: false,
                isRowHovering: false,
                isPopoverHovering: false,
                isTextPreviewPresented: false,
                isFilePreviewPresented: true,
                sourceMatchesPreviewText: true
            )
        )
    }

    func testNonMarkdownPreviewDoesNotStayCurrentAfterRowHoverEnds() {
        XCTAssertFalse(
            HoverPreviewLivenessPolicy.isRequestCurrent(
                isTaskCancelled: false,
                isPreviewInteractionSuppressed: false,
                isRowHovering: false,
                isPopoverHovering: false,
                isTextPreviewPresented: false,
                isFilePreviewPresented: true,
                allowPresentedPopover: false
            )
        )
    }

    func testMarkdownRenderRequiresMatchingPreviewText() {
        XCTAssertFalse(
            HoverPreviewLivenessPolicy.isMarkdownRenderCurrent(
                isTaskCancelled: false,
                isPreviewInteractionSuppressed: false,
                isRowHovering: false,
                isPopoverHovering: true,
                isTextPreviewPresented: true,
                isFilePreviewPresented: false,
                sourceMatchesPreviewText: false
            )
        )
    }

    // MARK: - Hover Preview Image Cache

    func testCacheReturnsAndExpiresWithSlidingTTL() async {
        var now = Date(timeIntervalSince1970: 0)
        let cache = HoverPreviewImageCache(ttl: 60, now: { now })

        let image = makeTestImage(width: 8, height: 8)
        cache.setImage(image, forKey: "k")

        XCTAssertNotNil(cache.image(forKey: "k"))

        now = Date(timeIntervalSince1970: 59)
        XCTAssertNotNil(cache.image(forKey: "k"))

        now = Date(timeIntervalSince1970: 120)
        XCTAssertNil(cache.image(forKey: "k"))
    }

    func testCleanupLoopRunsOnlyWhileEntriesExist() async {
        let cache = HoverPreviewImageCache(ttl: 0.01, cleanupInterval: 0.02)
        XCTAssertFalse(cache.isCleanupLoopRunning)

        cache.setImage(makeTestImage(width: 8, height: 8), forKey: "k")
        XCTAssertTrue(cache.isCleanupLoopRunning)

        await waitForCondition(timeout: 2) { !cache.isCleanupLoopRunning }
        XCTAssertNil(cache.image(forKey: "k"))
    }

    private func makeTestImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
        XCTAssertNotNil(ctx)
        return ctx!.makeImage()!
    }

    // MARK: - Hover Preview Image Quality Policy

    func testImageDecodeBudgetUsesDisplayedWidthAfterEXIFRotation() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 800, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        for orientation in [1, 6] {
            let encoded = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                encoded, "public.jpeg" as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))

            let data = encoded as Data
            let displayedSize = orientation == 1 ? CGSize(width: 800, height: 200) : CGSize(width: 200, height: 800)
            XCTAssertEqual(HoverPreviewLoader.displayPixelSize(from: data), displayedSize)
            let decoded = try XCTUnwrap(HoverPreviewLoader.makePreviewCGImage(
                from: data, targetWidthPixels: 100, maxLongSidePixels: 1_000
            ))
            XCTAssertEqual(decoded.width, 100, "The width budget applies to the oriented preview")
            XCTAssertEqual(decoded.height, orientation == 1 ? 25 : 400)
        }
    }

    func testPlanKeepsFullScaleForNormalImages() {
        let plan = HoverPreviewImageQualityPolicy.plan(
            sourceWidthPixels: 3000,
            sourceHeightPixels: 2000,
            idealTargetWidthPixels: 1280
        )
        XCTAssertEqual(plan.scaleFactor, 1.0, accuracy: 0.0001)
        XCTAssertEqual(plan.effectiveTargetWidthPixels, 1280)
        XCTAssertEqual(plan.maxPixelSize, 1280)
        XCTAssertGreaterThan(plan.effectiveTargetHeightPixels, 0)
        XCTAssertLessThan(plan.effectiveTargetHeightPixels, 1280)
    }

    func testPlanReducesScaleForVeryTallImagesToFitPixelBudget() {
        let plan = HoverPreviewImageQualityPolicy.plan(
            sourceWidthPixels: 2000,
            sourceHeightPixels: 100_000,
            idealTargetWidthPixels: 1280
        )
        XCTAssertLessThan(plan.scaleFactor, 1.0)
        XCTAssertGreaterThan(plan.scaleFactor, 0.85)
        XCTAssertGreaterThan(plan.effectiveTargetWidthPixels, 1_100)
        XCTAssertLessThanOrEqual(plan.maxPixelSize, HoverPreviewImageQualityPolicy.maxSidePixels)
    }

    func testPlanRespectsMaxSidePixelsForExtremeTallImages() {
        let plan = HoverPreviewImageQualityPolicy.plan(
            sourceWidthPixels: 1000,
            sourceHeightPixels: 100_000,
            idealTargetWidthPixels: 1280
        )
        XCTAssertLessThan(plan.scaleFactor, 1.0)
        XCTAssertLessThanOrEqual(plan.maxPixelSize, HoverPreviewImageQualityPolicy.maxSidePixels)
        XCTAssertGreaterThan(plan.maxPixelSize, 10_000)
    }

    func testPlanDoesNotBudgetForUpscalingBeyondSourceWidth() {
        let plan = HoverPreviewImageQualityPolicy.plan(
            sourceWidthPixels: 1080,
            sourceHeightPixels: 61_572,
            idealTargetWidthPixels: 1280
        )
        XCTAssertLessThan(plan.scaleFactor, 1.0)
        XCTAssertGreaterThan(plan.scaleFactor, 0.95)
        XCTAssertGreaterThanOrEqual(plan.effectiveTargetWidthPixels, 1_000)
        XCTAssertLessThanOrEqual(plan.maxPixelSize, HoverPreviewImageQualityPolicy.maxSidePixels)
    }

    // MARK: - Hover Preview Text Sizing

    func testPreferredWidthShrinksForShortSingleLineText() {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let padding: CGFloat = 16
        let maxWidth: CGFloat = 500

        let w = HoverPreviewTextSizing.preferredWidth(
            for: "file_search",
            font: font,
            padding: padding,
            maxWidth: maxWidth
        )
        XCTAssertGreaterThan(w, 0)
        XCTAssertLessThan(w, maxWidth)
    }

    func testPreferredWidthStaysMaxForMultiLineText() {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let padding: CGFloat = 16
        let maxWidth: CGFloat = 500

        let w = HoverPreviewTextSizing.preferredWidth(
            for: "a\nb\nc",
            font: font,
            padding: padding,
            maxWidth: maxWidth
        )
        XCTAssertGreaterThan(w, 0)
        XCTAssertLessThan(w, maxWidth)
    }

    func testPreferredTextHeightIncreasesWithNewlines() {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let h1 = HoverPreviewTextSizing.preferredTextHeight(
            for: "a",
            font: font,
            contentWidth: 200,
            maxHeight: 1_000
        )
        let h2 = HoverPreviewTextSizing.preferredTextHeight(
            for: "a\nb\nc",
            font: font,
            contentWidth: 200,
            maxHeight: 1_000
        )
        XCTAssertGreaterThan(h2, h1)
    }
}
