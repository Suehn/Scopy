import AppKit
import XCTest

@testable import ScopyKit

@MainActor
final class MarkdownExportServiceTests: XCTestCase {

    func testWritePNGToPasteboardWritesPNG() throws {
        // NOTE: We avoid exercising WKWebView snapshotting in unit tests because the tests run in an independent
        // bundle mode and WebKit snapshotting can fail without the hosted test runner / entitlements.
        let pngData = try makePNGData()

        let pasteboardName = NSPasteboard.Name("ScopyTests.MarkdownExportServiceTests.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: pasteboardName)
        pasteboard.clearContents()
        pasteboard.setString("stale-text", forType: .string)
        pasteboard.setData(Data("<p>stale-html</p>".utf8), forType: .html)

        try MarkdownExportService.writePNGToPasteboard(pngData: pngData, pasteboard: pasteboard)

        XCTAssertNotNil(pasteboard.data(forType: .png))
        XCTAssertNotNil(pasteboard.data(forType: .tiff))
        XCTAssertNotNil(NSImage(pasteboard: pasteboard))
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertNil(pasteboard.data(forType: .html))
    }

    func testTiledCanvasKeepsFractionalBoundariesAndOverlapOrder() throws {
        func tile(_ components: [CGFloat]) throws -> CGImage {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 16,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: colorSpace, components: components)))
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
            return try XCTUnwrap(context.makeImage())
        }
        let canvas = try ExportRaster.makeTiledCanvas(width: 8, height: 12)
        ExportRaster.drawTile(
            try tile([1, 0, 0, 1]), on: canvas,
            contentStartPoints: 0, captureHeightPoints: 3, outputScaleFactor: 1.5
        )
        ExportRaster.drawTile(
            try tile([0, 1, 0, 1]), on: canvas,
            contentStartPoints: 2, captureHeightPoints: 3, outputScaleFactor: 1.5
        )
        let pixels = canvas.pixels.assumingMemoryBound(to: UInt8.self)
        for row in 0..<12 {
            let expected: [UInt8] = row < 3 ? [255, 0, 0, 255] : (row < 8 ? [0, 255, 0, 255] : [255, 255, 255, 255])
            for column in 0..<8 {
                let offset = row * canvas.bytesPerRow + column * 4
                XCTAssertEqual(Array(UnsafeBufferPointer(start: pixels.advanced(by: offset), count: 4)), expected, "row \(row), column \(column)")
            }
        }
    }

    func testDeniedPasteboardAuthorizationPreservesEveryExistingRepresentation() throws {
        let pngData = try makePNGData()
        let pasteboardName = NSPasteboard.Name("ScopyTests.MarkdownExportServiceTests.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: pasteboardName)
        let originalString = "preserve-text"
        let originalHTML = Data("<p>preserve-html</p>".utf8)
        pasteboard.clearContents()
        pasteboard.setString(originalString, forType: .string)
        pasteboard.setData(originalHTML, forType: .html)
        let changeCountBeforeWrite = pasteboard.changeCount

        let didWrite = try MarkdownExportService.writePNGToPasteboard(
            pngData: pngData,
            pasteboard: pasteboard,
            authorization: { false }
        )

        XCTAssertFalse(didWrite)
        XCTAssertEqual(pasteboard.changeCount, changeCountBeforeWrite)
        XCTAssertEqual(pasteboard.string(forType: .string), originalString)
        XCTAssertEqual(pasteboard.data(forType: .html), originalHTML)
        XCTAssertNil(pasteboard.data(forType: .png))
    }

    func testChangedPasteboardDeniesCommitWritesOnlyErrorDumpAndPreservesNewerCopy() throws {
        let pngData = try makePNGData()
        let pasteboardName = NSPasteboard.Name("ScopyTests.MarkdownExportLease.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: pasteboardName)
        pasteboard.clearContents()
        pasteboard.setString("before-export", forType: .string)
        let lease = MarkdownExportService.PasteboardWriteLease(pasteboard: pasteboard)

        pasteboard.clearContents()
        pasteboard.setString("newer-user-copy", forType: .string)
        pasteboard.setData(Data("<p>newer</p>".utf8), forType: .html)
        let newerChangeCount = pasteboard.changeCount

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-export-commit-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dumpURL = directory.appendingPathComponent("success.png")
        let errorURL = directory.appendingPathComponent("error.txt")
        let outcome = MarkdownExportService.ExportOutcome(
            pngData: pngData,
            stats: MarkdownExportService.ExportStats(finalPNGBytes: pngData.count, pngquantApplied: false)
        )

        let result = MarkdownExportService.commitRenderedExport(
            outcome,
            pasteboard: pasteboard,
            lease: lease,
            authorizePasteboardWrite: { true },
            dumpURL: dumpURL,
            errorDumpURL: errorURL
        )

        guard case .failure(let error) = result else {
            return XCTFail("Expected changed pasteboard to reject commit")
        }
        XCTAssertTrue(error is MarkdownExportService.ExportError)
        XCTAssertEqual(pasteboard.changeCount, newerChangeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "newer-user-copy")
        XCTAssertEqual(pasteboard.data(forType: .html), Data("<p>newer</p>".utf8))
        XCTAssertNil(pasteboard.data(forType: .png))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dumpURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: errorURL.path))
    }

    func testPasteboardEncodingFailureDoesNotCreateSuccessDumpOrClearClipboard() throws {
        let pasteboardName = NSPasteboard.Name("ScopyTests.MarkdownExportFailure.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: pasteboardName)
        pasteboard.clearContents()
        pasteboard.setString("keep-me", forType: .string)
        let lease = MarkdownExportService.PasteboardWriteLease(pasteboard: pasteboard)
        let changeCount = pasteboard.changeCount

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-export-failure-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dumpURL = directory.appendingPathComponent("success.png")
        let errorURL = directory.appendingPathComponent("error.txt")
        let invalidPNG = Data("not-a-png".utf8)
        let outcome = MarkdownExportService.ExportOutcome(
            pngData: invalidPNG,
            stats: MarkdownExportService.ExportStats(finalPNGBytes: invalidPNG.count, pngquantApplied: false)
        )

        let result = MarkdownExportService.commitRenderedExport(
            outcome,
            pasteboard: pasteboard,
            lease: lease,
            authorizePasteboardWrite: { true },
            dumpURL: dumpURL,
            errorDumpURL: errorURL
        )

        guard case .failure = result else {
            return XCTFail("Expected invalid image payload to fail")
        }
        XCTAssertEqual(pasteboard.changeCount, changeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "keep-me")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dumpURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: errorURL.path))
    }

    func testMarkdownExportConcurrencyGateBoundsActiveAndPendingWork() {
        let gate = MarkdownExportConcurrencyGate(limit: 2, maximumPendingCount: 1)
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let rejected = UUID()
        var started: [UUID] = []

        XCTAssertEqual(gate.submit(id: first) { started.append(first) }, .started)
        XCTAssertEqual(gate.submit(id: second) { started.append(second) }, .started)
        XCTAssertEqual(gate.submit(id: third) { started.append(third) }, .queued)
        XCTAssertEqual(gate.submit(id: rejected) { started.append(rejected) }, .rejected)
        XCTAssertEqual(gate.activeCount, 2)
        XCTAssertEqual(gate.pendingCount, 1)
        XCTAssertEqual(started, [first, second])

        gate.finish(id: first)
        XCTAssertEqual(gate.activeCount, 2)
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertEqual(started, [first, second, third])
        XCTAssertFalse(gate.activeIDs.contains(first))
        XCTAssertTrue(gate.activeIDs.contains(third))
    }

    func testMarkdownExportCancellationHandleRunsCancellationOnlyOnce() {
        var cancellationCount = 0
        let handle = MarkdownExportService.CancellationHandle {
            cancellationCount += 1
        }

        handle.cancel()
        handle.cancel()

        XCTAssertEqual(cancellationCount, 1)
    }

    func testCancellingQueuedExportRemovesOnlyItsPendingWork() throws {
        let gate = ExportCoordinator.concurrencyGate
        let activeIDs = (0..<gate.limit).map { _ in UUID() }
        for id in activeIDs { XCTAssertEqual(gate.submit(id: id) {}, .started) }
        defer { for id in activeIDs { gate.finish(id: id) } }
        var results: [Result<MarkdownExportService.ExportOutcome, Error>] = []

        let handle = MarkdownExportService.exportToPNGData(html: "queued document") { results.append($0) }
        XCTAssertEqual(gate.pendingCount, 1)
        handle.cancel()
        handle.cancel()

        XCTAssertEqual(results.count, 1)
        guard case .failure(let error) = try XCTUnwrap(results.first) else {
            return XCTFail("Expected queued cancellation to fail")
        }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertEqual(gate.activeIDs, Set(activeIDs))
    }

    func testWritePNGToPasteboardPreservesPalettedPrimaryPNGBytes() throws {
        let pngData = try loadRealPalettedFixturePNGData()

        let pasteboardName = NSPasteboard.Name("ScopyTests.MarkdownExportServiceTests.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: pasteboardName)
        try MarkdownExportService.writePNGToPasteboard(pngData: pngData, pasteboard: pasteboard)

        XCTAssertEqual(pasteboard.data(forType: .png), pngData)
        XCTAssertNotNil(pasteboard.data(forType: .tiff))
        XCTAssertNotNil(NSImage(pasteboard: pasteboard))
    }

    func testLateLayoutMessageFromPreviousPhaseIsIgnored() throws {
        func message(phase: Int, event: String) throws -> ExportLayoutMessage {
            try XCTUnwrap(ExportLayoutMessage(body: [
                "phase": phase, "event": event, "frames": 12, "stableFrames": 3, "height": 480, "live": 480,
                "fonts": "loaded", "renderReady": true, "renderFailed": false, "renderErrorReason": ""
            ] as [String: Any]))
        }
        var phases = ExportLayoutPhases()
        _ = phases.begin()
        let current = phases.begin()

        XCTAssertFalse(phases.receive(try message(phase: current - 1, event: "settled")))
        XCTAssertNil(phases.latest, "a settle from the previous wait must not satisfy the current one")
        XCTAssertTrue(phases.receive(try message(phase: current, event: "settled")))
        XCTAssertEqual(phases.latest?.sample.height, 480)
    }

    /// The host panel is ordered out once the document is ready, so animation frames stop and no settle is pushed;
    /// the export must still finish through the time-based fallback.
    func testOccludedExportFallsBackToTimeBasedSettle() async throws {
        ExportCoordinator.ordersOutHostWindowForTesting = true
        defer { ExportCoordinator.ordersOutHostWindowForTesting = false }
        let source = "# Occluded export\n\nThe host panel leaves the screen after the document is ready."
        let html = MarkdownHTMLDocumentBuilder.document(source: source, context: MarkdownRenderContextResolver.defaultContext(for: source))

        let result = await withCheckedContinuation { continuation in
            MarkdownExportService.exportToPNGData(html: html) { continuation.resume(returning: $0) }
        }

        let png = try result.get().pngData
        XCTAssertEqual(Array(png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    /// Cancelling an export stops its encoding (pngquant is terminated) and hands the concurrency slot back only after
    /// that work has exited, so cancel-and-retry cannot exceed the two concurrent exports.
    func testCancelledExportReleasesItsSlotOnlyAfterEncodingWorkExits() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-slow-pngquant-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let started = scratch.appendingPathComponent("pngquant-started")
        let slowPngquant = scratch.appendingPathComponent("slow-pngquant")
        try "#!/bin/sh\ntouch '\(started.path)'\nexec sleep 30\n".write(to: slowPngquant, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowPngquant.path)
        let options = PngquantService.Options(binaryPath: slowPngquant.path, qualityMin: 60, qualityMax: 80, speed: 4, colors: 256)
        let gate = ExportCoordinator.concurrencyGate
        let idleCount = gate.activeCount
        var result: Result<MarkdownExportService.ExportOutcome, Error>?

        let source = "# Slow encoder\n\nBody"
        let handle = MarkdownExportService.exportToPNGData(
            html: MarkdownHTMLDocumentBuilder.document(source: source, context: MarkdownRenderContextResolver.defaultContext(for: source)),
            pngquantOptions: options
        ) { result = $0 }
        try await waitUntil(timeout: 20) { FileManager.default.fileExists(atPath: started.path) || result != nil }
        XCTAssertNil(result, "the export must reach encoding before it is cancelled")
        handle.cancel()

        guard case .failure(let error) = result else { return XCTFail("cancel must complete the export") }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(gate.activeCount, idleCount + 1, "the slot stays taken while pngquant is being stopped")
        try await waitUntil(timeout: 3) { gate.activeCount == idleCount }
    }

    /// A page whose JavaScript never yields leaves every `evaluateJavaScript` reply pending. Cancelling must still end
    /// the pipeline and hand the concurrency slot back instead of waiting for a reply that never comes.
    func testCancelledExportWithHungWebContentReleasesItsSlot() async throws {
        let html = """
        <!doctype html><html><body><p>hang</p>
        <script>window.ScopyDocument = { export: new Proxy({}, { get: () => () => { for (;;) {} } }) };</script>
        </body></html>
        """
        let gate = ExportCoordinator.concurrencyGate
        let idleCount = gate.activeCount
        var result: Result<MarkdownExportService.ExportOutcome, Error>?

        let handle = MarkdownExportService.exportToPNGData(html: html) { result = $0 }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertNil(result, "the export must still be waiting on the hung page")
        XCTAssertEqual(gate.activeCount, idleCount + 1)
        handle.cancel()

        guard case .failure(let error) = result else { return XCTFail("cancel must complete the export") }
        XCTAssertTrue(error is CancellationError)
        try await waitUntil(timeout: 3) { gate.activeCount == idleCount }
    }

    func testExportPasteboardRedirectDependsOnlyOnTheExplicitName() {
        XCTAssertEqual(
            MarkdownExportService.exportPasteboardName(environment: ["SCOPY_EXPORT_PASTEBOARD_NAME": "ScopyE2E.run.export"]),
            NSPasteboard.Name("ScopyE2E.run.export")
        )
        XCTAssertNil(MarkdownExportService.exportPasteboardName(environment: ["SCOPY_EXPORT_PASTEBOARD_NAME": ""]))
        XCTAssertNil(MarkdownExportService.exportPasteboardName(environment: [:]))
    }

    func testPreallocationFallsBackOnlyWhenTheVolumeCannotPreallocate() {
        for code in [ENOTSUP, EOPNOTSUPP, EINVAL] {
            XCTAssertFalse(ExportBitmapStorage.preallocationFailureIsFatal(code), "errno \(code)")
        }
        for code in [ENOSPC, EDQUOT, EIO] {
            XCTAssertTrue(ExportBitmapStorage.preallocationFailureIsFatal(code), "errno \(code)")
        }
    }

    func testStaleExportDirectorySweepRemovesOnlyOldExportDirectories() throws {
        let fileManager = FileManager.default
        let parent = fileManager.temporaryDirectory.appendingPathComponent("scopy-export-sweep-\(UUID().uuidString)")
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: parent) }
        let now = Date()
        func directory(_ name: String, age: TimeInterval) throws -> URL {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("pixels".utf8).write(to: url.appendingPathComponent("export.pam"))
            try fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            return url
        }
        let stale = try directory(ExportBitmapStorage.directoryPrefix + "stale", age: 7_200)
        let live = try directory(ExportBitmapStorage.directoryPrefix + "live", age: 60)
        let unrelated = try directory("other-app-cache", age: 7_200)

        ExportBitmapStorage.cleanupStaleExportDirectories(in: parent, now: now)

        XCTAssertFalse(fileManager.fileExists(atPath: stale.path))
        XCTAssertTrue(fileManager.fileExists(atPath: live.path))
        XCTAssertTrue(fileManager.fileExists(atPath: unrelated.path))
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met within \(timeout) s") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func loadRealPalettedFixturePNGData() throws -> Data {
        try TestFixture.data("history-replay-real-screenshot-paletted.png")
    }

    private func makePNGData() throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(
                domain: "MarkdownExportServiceTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create bitmap rep"]
            )
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 64, height: 32)).fill()
        NSColor.black.setFill()
        NSBezierPath(rect: NSRect(x: 8, y: 8, width: 48, height: 16)).fill()
        NSGraphicsContext.restoreGraphicsState()

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(
                domain: "MarkdownExportServiceTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"]
            )
        }
        return pngData
    }
}
