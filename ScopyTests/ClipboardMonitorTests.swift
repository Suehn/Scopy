import AppKit
import XCTest
@testable import ScopyKit

/// ClipboardMonitor unit tests: pasteboard monitoring and content extraction.
@MainActor
final class ClipboardMonitorTests: XCTestCase {

    var monitor: ClipboardMonitor!
    private var pasteboard: NSPasteboard!
    private var ingestSpoolDirectory: URL!

    override func setUp() async throws {
        pasteboard = NSPasteboard.withUniqueName()
        ingestSpoolDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-clipboard-monitor-ingest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: ingestSpoolDirectory, withIntermediateDirectories: true)
        await ClipboardIngestMetrics.shared.reset()
        monitor = ClipboardMonitor(pasteboard: pasteboard, ingestSpoolDirectory: ingestSpoolDirectory)
    }

    override func tearDown() async throws {
        monitor.stopMonitoring()
        monitor = nil
        pasteboard = nil
        await ClipboardIngestMetrics.shared.reset()
        if let ingestSpoolDirectory {
            try? FileManager.default.removeItem(at: ingestSpoolDirectory)
        }
        ingestSpoolDirectory = nil
    }

    func testClipboardIngestMetricsSummaryAggregatesCountersAndTimestamps() async throws {
        let metrics = ClipboardIngestMetrics.shared

        await metrics.updateQueueSnapshot(pendingCount: 3, activeCount: 2, persistedCount: 7)
        await metrics.recordSoftLimitHit()
        await metrics.recordChangeDelta(1)
        await metrics.recordChangeDelta(5)
        await metrics.recordReplay(count: 0)
        await metrics.recordReplay(count: 4)
        await metrics.recordPersistedEnvelope()
        await metrics.recordAcknowledgedEnvelope()

        let summary = await metrics.getSummary()

        XCTAssertEqual(summary.pendingCount, 3)
        XCTAssertEqual(summary.activeCount, 2)
        XCTAssertEqual(summary.persistedCount, 7)
        XCTAssertEqual(summary.softLimitHitCount, 1)
        XCTAssertEqual(summary.replayCount, 4)
        XCTAssertEqual(summary.changeJumpCount, 1)
        XCTAssertEqual(summary.maxObservedChangeDelta, 5)
        XCTAssertNotNil(summary.lastPersistedAt)
        XCTAssertNotNil(summary.lastAcknowledgedAt)
        XCTAssertNotNil(summary.lastReplayAt)
    }

    // MARK: - Configuration Tests

    func testPollingIntervalConfiguration() {
        // Test setting valid interval
        monitor.setPollingInterval(1.0)
        XCTAssertEqual(monitor.pollingInterval, 1.0)

        // Test clamping to minimum
        monitor.setPollingInterval(0.01)
        XCTAssertEqual(monitor.pollingInterval, 0.1)

        // Test clamping to maximum
        monitor.setPollingInterval(10.0)
        XCTAssertEqual(monitor.pollingInterval, 5.0)
    }

    func testIdlePollingWakesForFirstInteractionAndReturnsToUserCadence() {
        monitor.setPollingInterval(0.5)
        XCTAssertFalse(monitor.shouldPoll(at: 0.1) { false })
        XCTAssertTrue(monitor.shouldPoll(at: 0.5) { false })
        XCTAssertTrue(monitor.shouldPoll(at: 0.6) { true })
        XCTAssertTrue(monitor.shouldPoll(at: 0.7) { false })
        XCTAssertTrue(monitor.shouldPoll(at: 12) { false })
        XCTAssertFalse(monitor.shouldPoll(at: 12.1) { false })
        XCTAssertTrue(monitor.shouldPoll(at: 12.5) { false })
        XCTAssertEqual(monitor.pollingInterval, 0.5)
    }

    func testLargeLFAndMixedSeparatorTextStoreTheSameCanonicalContent() async {
        monitor.setPollingInterval(5)
        monitor.startMonitoring()
        let line = "中文，𠮷 e\u{301} 👩🏽‍💻"
        let expected = Array(repeating: line, count: 1200).joined(separator: "\n")
        let raw = String(repeating: line + "\r\n" + line + "\u{85}" + line + "\u{2029}", count: 400)
        var hashes: [String] = []
        for text in ["  " + expected + "\n", "\u{FEFF}" + raw + "\u{00A0}"] {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            let capture = await captureClipboard()
            XCTAssertTrue(capture?.plainText.utf8.elementsEqual(expected.utf8) == true)
            if let hash = capture?.contentHash { hashes.append(hash) }
        }
        XCTAssertEqual(hashes.count, 2)
        XCTAssertEqual(hashes.first, hashes.last)
    }

    func testSHA256HashVectors() {
        // NIST / FIPS 180-4 standard vectors (hex).
        XCTAssertEqual(
            ClipboardMonitor.computeHashStatic(Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            ClipboardMonitor.computeHashStatic(Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            ClipboardMonitor.computeHashStatic(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
    }

    // MARK: - Clipboard Read Tests

    func testReadEmptyClipboard() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        // Clear clipboard
        pasteboard.clearContents()

        let content = await captureClipboard(expectContent: false)
        // Empty clipboard returns nil
        XCTAssertNil(content)
    }

    func testPasteboardLeftWithoutTypesIsSettledOnTheSecondPoll() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        pasteboard.clearContents()
        let cleared = pasteboard.changeCount
        XCTAssertTrue((pasteboard.types ?? []).isEmpty)

        await monitor.checkClipboard()
        XCTAssertNotEqual(monitor.handledChangeCountForTesting, cleared,
                          "The owner may still be filling a just-cleared pasteboard")
        await monitor.checkClipboard()
        XCTAssertEqual(monitor.handledChangeCountForTesting, cleared,
                       "A pasteboard still empty at the same count must not be reread forever")
    }

    func testStopDropsAFailedDurableCaptureRetryFromThePreviousSession() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        // A regular file where the spool directory belongs makes the durable write fail.
        try FileManager.default.removeItem(at: ingestSpoolDirectory)
        try Data().write(to: ingestSpoolDirectory)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(String(repeating: "durable retry ", count: 5_000), forType: .string))
        await monitor.checkClipboard()

        monitor.stopMonitoring()
        try FileManager.default.removeItem(at: ingestSpoolDirectory)
        try FileManager.default.createDirectory(at: ingestSpoolDirectory, withIntermediateDirectories: true)
        monitor.startMonitoring()
        let content = await captureClipboard(expectContent: false)

        XCTAssertNil(content, "A new session starts from the current changeCount")
        XCTAssertTrue(try IngestSpool.discoverPendingEnvelopeURLs(in: ingestSpoolDirectory).isEmpty)
    }

    func testCaptureDiscardsRepresentationsChangedByLazyProvider() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let log = collectContents()
        defer { log.consumer?.cancel() }

        let provider = ChangingPasteboardDataProvider(
            data: Data("<p>Original</p>".utf8),
            replacement: "Next copy"
        )
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.html]))
        XCTAssertTrue(item.setString("Original", forType: .string))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))

        await monitor.checkClipboard()
        await monitor.checkClipboard()
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            !log.items.isEmpty
        }, message: "The replacement copy should be captured on the next poll")
        XCTAssertEqual(log.items.map(\.type), [.text])
        XCTAssertEqual(log.items.map(\.plainText), ["Next copy"])
    }

    func testCaptureClipboardHTMLNonUTF8ProvidesPlainTextFallback() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let html = "<html><body>你好 Hello</body></html>"
        guard let htmlData = html.data(using: .utf16) else {
            XCTFail("Failed to encode HTML data")
            return
        }

        pasteboard.clearContents()
        pasteboard.setData(htmlData, forType: .html)

        let content = await captureClipboard()
        XCTAssertNotNil(content)
        XCTAssertEqual(content?.type, .html)
        XCTAssertTrue(content?.plainText.contains("你好") ?? false)
        XCTAssertTrue(content?.plainText.contains("Hello") ?? false)
    }

    func testCaptureClipboardHTMLUsesRichPayloadPlainTextEvenWhenStringIsCorrupted() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let expected = #"[\mathbf{e}^L_i = \mathbf{e}_i + \sum_{u\in\mathcal{N}_i} \frac{1}{\sqrt{|\mathcal{N}_i|}\sqrt{|\mathcal{N}_u|}} \mathbf{e}_u]"#
        let html = "<html><body><pre>\(expected)</pre></body></html>"
        let htmlData = Data(html.utf8)

        let corruptedPlain = """
        \\mathbf{e}^L_i
        ==================
        \\mathbf{e}*i + \\sum*{u\\in\\mathcal{N}_i} \\frac{1}{\\sqrt{|\\mathcal{N}_i|}\\sqrt{|\\mathcal{N}_u|}} \\mathbf{e}_u
        """

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(corruptedPlain, forType: .string)
        item.setData(htmlData, forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertNotNil(content)
        XCTAssertEqual(content?.type, .html)
        let text = content?.plainText ?? ""

        XCTAssertTrue(text.contains("\\sum_{u\\in\\mathcal{N}_i}"))
        XCTAssertTrue(text.contains("\\mathbf{e}_i"))
        XCTAssertFalse(text.contains("\\sum*{"))
        XCTAssertFalse(text.contains("================"))
    }

    func testCaptureClipboardHTMLKaTeXUsesAnnotationTeXForPlainText() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let html = """
        <html><body>
        <h3>符号与公式层面的关键修正</h3>
        <p>(1) 不要用 <span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">W_p</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">Wp</span></span> 表示 unbiased Sinkhorn</p>
        <p>你在第3章写：</p>
        <span class="katex-display"><span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">W_p(P,Q)=W_\\varepsilon(P,Q)-\\frac12 W_\\varepsilon(P,P)-\\frac12 W_\\varepsilon(Q,Q).\\quad(3.17)</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">...</span></span></span>
        </body></html>
        """
        let htmlData = Data(html.utf8)

        let corruptedPlain = """
        W
        p
        (P,Q)=W
        """

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(corruptedPlain, forType: .string)
        item.setData(htmlData, forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertNotNil(content)
        XCTAssertEqual(content?.type, .html)

        let text = content?.plainText ?? ""
        XCTAssertTrue(text.contains("$W_p$"))
        XCTAssertTrue(text.contains("$$"))
        XCTAssertTrue(text.contains("W_\\varepsilon(P,Q)"))
        XCTAssertTrue(text.contains("\\frac12"))
        XCTAssertFalse(text.contains("katex"))
    }

    func testCaptureClipboardHTMLPrefersRelatedStructuredMarkdownPlainTextAndKeepsHTMLPayload() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let markdown = """
        # Portfolio construction

        The **allocation rule** has two parts:

        - Keep a liquid reserve.
        - Size risk with $w_i = \\frac{1}{N}$.

        Extra source detail retained only by the authored Markdown.
        """
        let html = """
        <html><body>
        <h1>Portfolio construction</h1>
        <p>The <strong>allocation rule</strong> has two parts:</p>
        <ul><li>Keep a liquid reserve.</li><li>Size risk with
        <span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">w_i = \\frac{1}{N}</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">...</span></span>.</li></ul>
        </body></html>
        """
        let htmlData = Data(html.utf8)

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(htmlData, forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertEqual(content?.plainText, markdown)
        XCTAssertEqual(content?.rawData, htmlData)
        XCTAssertEqual(content?.contentHash, ClipboardMonitor.computeHashStatic(Data(markdown.utf8)))
    }

    func testCaptureClipboardPreservesCompactChineseTableAndInlineEmphasis() async {
        let markdown = """
        # 估值结果

        这是**需要保留的加粗**结论。

        | 情景 | 世界 | 判断 |
        | --- | --- | --- |
        | 悲观 | 利润回落 | 等待 |
        | 基准 | 持续扩张 | 积极 |

        公式：$x$。
        """
        let html = "<h1>估值结果</h1><p>这是<strong>需要保留的加粗</strong>结论。</p><table><tr><th>情景</th><th>世界</th><th>判断</th></tr><tr><td>悲观</td><td>利润回落</td><td>等待</td></tr><tr><td>基准</td><td>持续扩张</td><td>积极</td></tr></table><p>公式：<span class=\"katex\"><annotation encoding=\"application/x-tex\">x</annotation></span>。</p>"
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.plainText, markdown)
        XCTAssertEqual(content?.rawData, Data(html.utf8))
    }

    func testCaptureClipboardRejectsUnrelatedChineseMarkdown() async {
        let markdown = "# 园艺记录\n\n这是**花卉种植**计划，明天修剪枝叶并检查灌溉系统。"
        let html = "<meta charset=\"utf-8\"><h1>估值结果</h1><p>公司收入增长，利润率提升，资本回报改善。</p>"
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertTrue(content?.plainText.contains("公司收入增长") ?? false)
        XCTAssertFalse(content?.plainText.contains("花卉种植") ?? true)
        XCTAssertEqual(content?.rawData, Data(html.utf8))
    }

    func testCaptureClipboardPreservesChineseMarkdownTableWithKaTeXHTML() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let markdown = try String(contentsOf: fixtures.appendingPathComponent("chatgpt_copy_chinese_table.md"), encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let html = try Data(contentsOf: fixtures.appendingPathComponent("chatgpt_copy_chinese_table.html"))
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(html, forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.plainText, markdown)
        XCTAssertEqual(content?.rawData, html)
        XCTAssertEqual(content?.type, .html)
        XCTAssertEqual(content?.contentHash, ClipboardMonitor.computeHashStatic(Data(markdown.utf8)))
    }

    func testCaptureClipboardHTMLPrefersRelatedSingleMarkdownLink() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let markdown = "Read the [Open Codex community renderer](https://github.com/open-codex/opencode) for implementation details."
        let html = "<html><body><p>Read the <a href=\"https://github.com/open-codex/opencode\">Open Codex community renderer</a> for implementation details.</p></body></html>"

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertEqual(content?.plainText, markdown)
    }

    func testCaptureClipboardHTMLPrefersRelatedConsecutiveMarkdownImages() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let markdown = """
        Reference images:

        ![Stock chart](https://example.com/stock.png)
        ![Weather card](https://example.com/weather.png)
        """
        let html = "<html><body><p>Reference images:</p><p>Stock chart<br>Weather card</p></body></html>"

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertEqual(content?.plainText, markdown)
    }

    func testCaptureClipboardHTMLRejectsStructuredMarkdownWithLargeUnrelatedTail() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let shared = "Quarterly summary confirms stable demand and improving service quality."
        let unrelatedTail = Array(repeating: "Unrelated appendix discusses gardening soil irrigation pruning and seeds.", count: 24)
            .joined(separator: "\n")
        let markdown = "# Quarterly summary\n\n\(shared)\n\n## Unrelated appendix\n\n\(unrelatedTail)"
        let html = "<html><body><h1>Quarterly summary</h1><p>\(shared)</p></body></html>"

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertNotEqual(content?.plainText, markdown)
        XCTAssertTrue(content?.plainText.contains(shared) ?? false)
        XCTAssertFalse(content?.plainText.contains("gardening soil") ?? true)
    }

    func testCaptureClipboardHTMLDoesNotPreferUnrelatedStructuredMarkdownOverKaTeXHTML() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let unrelatedMarkdown = """
        # Completely unrelated note

        - Apples are red.
        - Oceans are blue.
        """
        let html = """
        <html><body><p>Equation:
        <span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">E = mc^2</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">...</span></span>
        </p></body></html>
        """

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(unrelatedMarkdown, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertNotEqual(content?.plainText, unrelatedMarkdown)
        XCTAssertTrue(content?.plainText.contains("$E = mc^2$") ?? false)
    }

    func testCaptureClipboardHTMLKeepsKaTeXExtractionForRelatedNonMarkdownPlainText() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let plainText = "Equation E equals m c squared"
        let html = """
        <html><body><p>Equation
        <span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">E = mc^2</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">...</span></span>
        </p></body></html>
        """

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(plainText, forType: .string)
        item.setData(Data(html.utf8), forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertNotEqual(content?.plainText, plainText)
        XCTAssertTrue(content?.plainText.contains("$E = mc^2$") ?? false)
    }

    func testCaptureClipboardHTMLWithoutPlainTextStillUsesHTMLExtraction() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let html = """
        <html><body><h2>Only HTML</h2><p>No plain-text MIME was provided.</p></body></html>
        """
        let htmlData = Data(html.utf8)

        pasteboard.clearContents()
        pasteboard.setData(htmlData, forType: .html)

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertTrue(content?.plainText.contains("Only HTML") ?? false)
        XCTAssertTrue(content?.plainText.contains("No plain-text MIME was provided.") ?? false)
        XCTAssertEqual(content?.rawData, htmlData)
    }

    func testCaptureClipboardRTFPrefersKaTeXAnnotationFromHTMLWhenAvailable() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let html = """
        <html><body>
        <p>Eq: <span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">W_p</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">Wp</span></span></p>
        </body></html>
        """
        let htmlData = Data(html.utf8)

        let attributed = NSAttributedString(string: "RTF fallback W p")
        let range = NSRange(location: 0, length: attributed.length)
        let rtfData = try attributed.data(from: range, documentAttributes: [
            .documentType: NSAttributedString.DocumentType.rtf
        ])

        let corruptedPlain = """
        W
        p
        """

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(corruptedPlain, forType: .string)
        item.setData(rtfData, forType: .rtf)
        item.setData(htmlData, forType: .html)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertNotNil(content)
        XCTAssertEqual(content?.type, .rtf)

        let text = content?.plainText ?? ""
        XCTAssertTrue(text.contains("$W_p$"))
        XCTAssertFalse(text.contains("RTF fallback"))
    }

    func testCaptureClipboardRTFUsesRichPayloadPlainTextEvenWhenStringIsCorrupted() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let expected = #"[\mathbf{e}^L_i = \mathbf{e}_i + \sum_{u\in\mathcal{N}_i} \frac{1}{\sqrt{|\mathcal{N}_i|}\sqrt{|\mathcal{N}_u|}} \mathbf{e}_u]"#
        let attributed = NSAttributedString(string: expected)
        let range = NSRange(location: 0, length: attributed.length)
        let rtfData = try attributed.data(from: range, documentAttributes: [
            .documentType: NSAttributedString.DocumentType.rtf
        ])

        let corruptedPlain = """
        \\mathbf{e}^L_i
        ==================
        \\mathbf{e}*i + \\sum*{u\\in\\mathcal{N}_i} \\frac{1}{\\sqrt{|\\mathcal{N}_i|}\\sqrt{|\\mathcal{N}_u|}} \\mathbf{e}_u
        """

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(corruptedPlain, forType: .string)
        item.setData(rtfData, forType: .rtf)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertNotNil(content)
        XCTAssertEqual(content?.type, .rtf)
        let text = content?.plainText ?? ""

        XCTAssertTrue(text.contains("\\sum_{u\\in\\mathcal{N}_i}"))
        XCTAssertTrue(text.contains("\\mathbf{e}_i"))
        XCTAssertFalse(text.contains("\\sum*{"))
        XCTAssertFalse(text.contains("================"))
    }

    // MARK: - Copy To Clipboard Tests

    func testCopyTextToClipboard() throws {
        try monitor.copyToClipboard(text: "Copied text")

        XCTAssertEqual(pasteboard.string(forType: .string), "Copied text")
    }

    func testCopyDataToClipboard() throws {
        let data = "Binary data".data(using: .utf8)!
        try monitor.copyToClipboard(data: data, type: .string)

        let retrieved = pasteboard.data(forType: .string)
        XCTAssertEqual(retrieved, data)
    }

    /// An unrenderable payload must report failure, not return as if the clipboard had been
    /// replaced: the caller would otherwise close the panel and paste the previous content.
    func testCopyInvalidPNGDataThrowsAndKeepsPreviousClipboardContent() {
        pasteboard.clearContents()
        pasteboard.setString("baseline", forType: .string)

        XCTAssertThrowsError(try monitor.copyToClipboard(data: Data([0x00, 0x01, 0x02]), type: .png)) { error in
            XCTAssertEqual(
                error as? ClipboardMonitor.PasteboardWriteFailure,
                .imageNotRenderable
            )
        }

        XCTAssertEqual(pasteboard.string(forType: .string), "baseline")
        XCTAssertNil(pasteboard.data(forType: .png))
    }

    func testCopyPNGDataProducesCodexReadableImagePayload() throws {
        let pngData = try makeSolidColorPNGData()

        pasteboard.clearContents()
        pasteboard.setString("baseline", forType: .string)

        try monitor.copyToClipboard(data: pngData, type: .png, imageWriteMode: .codexOptimized)

        guard let copiedPNGData = pasteboard.data(forType: .png) else {
            XCTFail("Expected PNG payload on pasteboard")
            return
        }

        XCTAssertTrue(isLikelyPNG(copiedPNGData))
        XCTAssertNotNil(pasteboard.data(forType: .tiff))
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertNotNil(NSImage(pasteboard: pasteboard))
    }

    func testCopyRichTextProvidesPlainTextFallback() throws {
        let attributed = NSAttributedString(string: "Rich text")
        let range = NSRange(location: 0, length: attributed.length)
        let rtfData = try attributed.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )

        try monitor.copyToClipboard(text: "Rich text", data: rtfData, type: .rtf)

        XCTAssertEqual(pasteboard.string(forType: .string), "Rich text")
        XCTAssertEqual(pasteboard.data(forType: .rtf), rtfData)
    }

    func testCopyHTMLProvidesPlainTextFallback() throws {
        let attributed = NSAttributedString(string: "Hello <World>")
        let range = NSRange(location: 0, length: attributed.length)
        let htmlData = try attributed.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.html]
        )

        try monitor.copyToClipboard(text: "Hello <World>", data: htmlData, type: .html)

        XCTAssertEqual(pasteboard.string(forType: .string), "Hello <World>")
        XCTAssertEqual(pasteboard.data(forType: .html), htmlData)
    }

    // MARK: - Content Type Detection Tests

    func testImageContentDetection() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        // Create test image
        let image = NSImage(size: NSSize(width: 10, height: 10))
        image.lockFocus()
        NSColor.red.set()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 10, height: 10))
        image.unlockFocus()

        guard let tiffData = image.tiffRepresentation else { return }

        pasteboard.clearContents()
        pasteboard.setData(tiffData, forType: .tiff)

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .image)
        XCTAssertNotNil(content?.rawData)
    }

    func testJPEGOnlyPasteboardImageProducesPNG() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let tiffData = try XCTUnwrap(makeSolidColorTIFFData())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
        let jpegData = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setData(jpegData, forType: NSPasteboard.PasteboardType("public.jpeg")))

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .image)
        let pngData = try XCTUnwrap(content?.rawData)
        XCTAssertTrue(isLikelyPNG(pngData))
        let capturedBitmap = try XCTUnwrap(NSBitmapImageRep(data: pngData))
        XCTAssertEqual(capturedBitmap.pixelsWide, bitmap.pixelsWide)
        XCTAssertEqual(capturedBitmap.pixelsHigh, bitmap.pixelsHigh)
    }

    func testImageWithTemporaryImageFileURLPrefersImageContent() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        guard let tiffData = makeSolidColorTIFFData() else {
            XCTFail("Failed to generate image data")
            return
        }
        let tempImageURL = try makeTemporaryImageFileURL()
        defer { try? FileManager.default.removeItem(at: tempImageURL.deletingLastPathComponent()) }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(tempImageURL.absoluteString, forType: .fileURL)
        item.setString(tempImageURL.path, forType: .string)
        item.setData(tiffData, forType: .tiff)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .image)
        XCTAssertNotNil(content?.rawData)
    }

    func testTemporaryImageFileURLWithoutImageTypesButDecodableFileStillPrefersImage() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let tempImageURL = try makeTemporaryValidPNGFileURL()
        defer { try? FileManager.default.removeItem(at: tempImageURL.deletingLastPathComponent()) }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(tempImageURL.absoluteString, forType: .fileURL)
        item.setString(tempImageURL.path, forType: .string)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .image)
        guard let rawData = content?.rawData else {
            XCTFail("Expected image payload data")
            return
        }
        XCTAssertTrue(isLikelyPNG(rawData))
    }

    func testWeChatContainerImageFileURLWithoutImageTypesStillPrefersImage() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let rootDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("scopy-wechat-path-\(UUID().uuidString)", isDirectory: true)
        let weChatTempDirectory = rootDirectory
            .appendingPathComponent(
                "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/wxid_test/temp/RWTemp/2026-03",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: weChatTempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDirectory) }

        let image = NSImage(size: NSSize(width: 12, height: 12))
        image.lockFocus()
        NSColor.systemTeal.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 12, height: 12)).fill()
        image.unlockFocus()
        guard let tiffData = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiffData),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            XCTFail("Failed to generate PNG data")
            return
        }

        let imageURL = weChatTempDirectory.appendingPathComponent("wechat-\(UUID().uuidString).png")
        try pngData.write(to: imageURL, options: .atomic)

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(imageURL.absoluteString, forType: .fileURL)
        item.setString(imageURL.path, forType: .string)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .image)
        guard let rawData = content?.rawData else {
            XCTFail("Expected image payload data")
            return
        }
        XCTAssertTrue(isLikelyPNG(rawData))
    }

    func testTemporaryNonImageFileURLStillDetectedAsFile() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let tempTextURL = try makeTemporaryTextFileURL()
        defer { try? FileManager.default.removeItem(at: tempTextURL.deletingLastPathComponent()) }

        pasteboard.clearContents()
        pasteboard.writeObjects([tempTextURL as NSURL])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .file)
        XCTAssertTrue(content?.plainText.contains(tempTextURL.path) ?? false)
    }

    func testFileCaptureRemainsDistinctFromEqualPathText() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let fileURL = try makeTemporaryTextFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        pasteboard.clearContents()
        pasteboard.setString(fileURL.path, forType: .string)
        let capturedText = await captureClipboard()
        let textContent = try XCTUnwrap(capturedText)

        pasteboard.clearContents()
        pasteboard.writeObjects([fileURL as NSURL])
        let capturedFile = await captureClipboard()
        let fileContent = try XCTUnwrap(capturedFile)

        XCTAssertEqual(textContent.type, .text)
        XCTAssertEqual(fileContent.type, .file)
        XCTAssertNotEqual(textContent.contentHash, fileContent.contentHash)

        let storageRoot = ingestSpoolDirectory.appendingPathComponent("dedup-storage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        let storage = StorageService(
            databasePath: storageRoot.appendingPathComponent("clipboard.db").path,
            storageRootURL: storageRoot
        )
        try await storage.open()
        do {
            _ = try await storage.upsertItem(textContent)
            _ = try await storage.upsertItem(fileContent)
        } catch {
            await storage.close()
            throw error
        }
        let itemCount = try await storage.getItemCount()
        let storedItems = try await storage.fetchRecent(limit: 10, offset: 0)
        await storage.close()

        XCTAssertEqual(itemCount, 2)
        XCTAssertEqual(
            Set(storedItems.map { $0.type.rawValue }),
            Set([ClipboardItemType.text.rawValue, ClipboardItemType.file.rawValue])
        )
    }

    func testNonTemporaryImageFileURLWithFileListTypeStillDetectedAsFile() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        guard let tiffData = makeSolidColorTIFFData() else {
            XCTFail("Failed to generate image data")
            return
        }
        let imageURL = try makeNonTemporaryImageFileURL()
        defer { try? FileManager.default.removeItem(at: imageURL.deletingLastPathComponent()) }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(imageURL.absoluteString, forType: .fileURL)
        item.setString(imageURL.path, forType: .string)
        item.setData(tiffData, forType: .tiff)
        pasteboard.writeObjects([item])
        pasteboard.setPropertyList([imageURL.path], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .file)
    }

    func testTableHTMLPrefersHTMLOverImageWhenBothExist() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        // Simulate Office/Excel: image preview + HTML table + plain text.
        let image = NSImage(size: NSSize(width: 10, height: 10))
        image.lockFocus()
        NSColor.red.set()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 10, height: 10))
        image.unlockFocus()

        guard let tiffData = image.tiffRepresentation else { return }

        let html = """
        <html xmlns:x="urn:schemas-microsoft-com:office:excel"><body>
        <table><tr><td>1</td><td>2</td></tr></table>
        </body></html>
        """
        let htmlData = Data(html.utf8)
        let plainText = "1\t2"

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(plainText, forType: .string)
        item.setData(htmlData, forType: .html)
        // A table must not request its image preview. The provider replaces the pasteboard
        // if read, making an eager image read observable through the production capture path.
        let provider = ChangingPasteboardDataProvider(data: tiffData, replacement: "Unexpected image read")
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.tiff]))
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertEqual(content?.plainText, plainText)
        XCTAssertEqual(content?.rawData, htmlData)
    }

    func testImageHTMLKeepsImageWhenHTMLLooksLikeImage() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        // Copy image from browser often includes a small <img ...> HTML snippet; should remain image.
        let image = NSImage(size: NSSize(width: 10, height: 10))
        image.lockFocus()
        NSColor.red.set()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 10, height: 10))
        image.unlockFocus()

        guard let tiffData = image.tiffRepresentation else { return }

        let html = #"<html><body><img src="https://example.com/a.png" /></body></html>"#
        let htmlData = Data(html.utf8)
        let plainText = "https://example.com/a.png"

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(plainText, forType: .string)
        item.setData(htmlData, forType: .html)
        item.setData(tiffData, forType: .tiff)
        pasteboard.writeObjects([item])

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .image)
        XCTAssertNotNil(content?.rawData)
    }

    // MARK: - Hash and Size Tests

    /// Text hashes ignore surrounding whitespace, NBSP/BOM padding and the line-ending spelling,
    /// and nothing else.
    func testTextContentHashNormalizesPaddingAndLineEndingsOnly() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let pairs: [(String, String, sameHash: Bool)] = [
            ("Hash test content", "Hash test content", true),
            ("Content A", "Content B", false),
            ("   normalized   ", "normalized", true),
            ("line1\r\nline2", "line1\nline2", true),
            ("line1\u{2028}line2", "line1\nline2", true),
            ("\u{FEFF}\u{00A0}Normalized\u{00A0}\u{FEFF}", "Normalized", true),
        ]
        for (first, second, sameHash) in pairs {
            pasteboard.clearContents()
            pasteboard.setString(first, forType: .string)
            let firstHash = await captureClipboard()?.contentHash
            pasteboard.clearContents()
            pasteboard.setString(second, forType: .string)
            let secondHash = await captureClipboard()?.contentHash
            XCTAssertNotNil(firstHash, first)
            XCTAssertEqual(firstHash == secondHash, sameHash, "\(first.debugDescription) vs \(second.debugDescription)")
        }
    }

    func testRTFContentHashUsesNormalizedPlainTextNotRawPayload() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let plainText = "Duplicate rich text"

        let a1 = NSMutableAttributedString(string: plainText)
        a1.addAttribute(.font, value: NSFont.systemFont(ofSize: 12), range: NSRange(location: 0, length: a1.length))
        let rtf1 = try a1.data(from: NSRange(location: 0, length: a1.length), documentAttributes: [
            .documentType: NSAttributedString.DocumentType.rtf
        ])

        let a2 = NSMutableAttributedString(string: plainText)
        a2.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 14), range: NSRange(location: 0, length: a2.length))
        let rtf2 = try a2.data(from: NSRange(location: 0, length: a2.length), documentAttributes: [
            .documentType: NSAttributedString.DocumentType.rtf
        ])

        XCTAssertNotEqual(rtf1, rtf2)

        pasteboard.clearContents()
        pasteboard.setString(plainText, forType: .string)
        pasteboard.setData(rtf1, forType: .rtf)
        let content1 = await captureClipboard()

        pasteboard.clearContents()
        pasteboard.setString(plainText, forType: .string)
        pasteboard.setData(rtf2, forType: .rtf)
        let content2 = await captureClipboard()

        XCTAssertEqual(content1?.type, .rtf)
        XCTAssertEqual(content2?.type, .rtf)
        XCTAssertEqual(content1?.plainText, plainText)
        XCTAssertEqual(content2?.plainText, plainText)
        XCTAssertEqual(content1?.contentHash, content2?.contentHash)
    }

    func testHTMLContentHashUsesNormalizedPlainTextNotRawPayload() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let plainText = "Hello <World>"
        let html1 = Data("<html><body><b>Hello <World></b></body></html>".utf8)
        let html2 = Data("<div style=\"color:red\">Hello <World></div>".utf8)
        XCTAssertNotEqual(html1, html2)

        pasteboard.clearContents()
        pasteboard.setString(plainText, forType: .string)
        pasteboard.setData(html1, forType: .html)
        let content1 = await captureClipboard()

        pasteboard.clearContents()
        pasteboard.setString(plainText, forType: .string)
        pasteboard.setData(html2, forType: .html)
        let content2 = await captureClipboard()

        XCTAssertEqual(content1?.type, .html)
        XCTAssertEqual(content2?.type, .html)
        XCTAssertEqual(content1?.plainText, plainText)
        XCTAssertEqual(content2?.plainText, plainText)
        XCTAssertEqual(content1?.contentHash, content2?.contentHash)
    }

    /// Plain strings are captured as text, unchanged, with their UTF-8 size.
    func testTextCaptureKeepsTheStringAndCountsUTF8Bytes() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let texts = [
            "Test clipboard content", "12345", "你好",
            "Hello 👋 World 🌍 \n\t Special \"quotes\" 'and' <html>",
            String(repeating: "a", count: 100_000),
        ]
        for text in texts {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            let content = await captureClipboard()
            let label = String(text.prefix(40))
            XCTAssertEqual(content?.type, .text, label)
            XCTAssertEqual(content?.plainText, text, label)
            XCTAssertEqual(content?.sizeBytes, text.utf8.count, label)
        }
    }

    // MARK: - Monitoring Tests

    func testStartStopMonitoring() {
        // Should not crash
        monitor.startMonitoring()
        monitor.startMonitoring() // Double start should be safe
        monitor.stopMonitoring()
        monitor.stopMonitoring() // Double stop should be safe
    }

    func testMonitorDetectsChanges() async {
        var receivedContent: ClipboardMonitor.ClipboardContent?
        let expectedPrefix = "New clipboard content"

        monitor.setPollingInterval(0.1)

        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)

        // Start monitoring (baseline should not trigger)
        monitor.startMonitoring()

        // Listen for events
        let expectation = XCTestExpectation(description: "Clipboard change detected")
        let task = Task {
            for await content in monitor.contentStream {
                if content.plainText.contains(expectedPrefix) {
                    receivedContent = content
                    expectation.fulfill()
                    break
                }
            }
        }

        // Wait a bit then change clipboard
        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms

        pasteboard.clearContents()
        pasteboard.setString("\(expectedPrefix) \(UUID())", forType: .string)

        await fulfillment(of: [expectation], timeout: 3.0)
        task.cancel()

        XCTAssertNotNil(receivedContent)
        XCTAssertTrue(receivedContent?.plainText.contains(expectedPrefix) ?? false)
    }

    func testMonitorRetriesEmptyGenerationWhenRepresentationsArriveLater() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        pasteboard.clearContents()
        let pendingChangeCount = pasteboard.changeCount
        await monitor.checkClipboard()

        let text = "late marker-bearing content \(UUID())"
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(text, forType: .string))
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"] {
            XCTAssertTrue(item.setData(Data([0x01]), forType: NSPasteboard.PasteboardType(marker)))
        }
        XCTAssertTrue(pasteboard.writeObjects([item]))
        XCTAssertEqual(pasteboard.changeCount, pendingChangeCount)

        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .text)
        XCTAssertEqual(content?.plainText, text)
    }

    func testMonitorEmitsMarkerBearingTextAndContinuesMonitoring() async {
        let markerTypes = [
            "org.nspasteboard.ConcealedType",
            "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType",
            "com.agilebits.onepassword"
        ]
        let markerTexts = markerTypes.map { "marker-bearing-\($0)-\(UUID())" }
        let sentinelText = "post-marker-sentinel-\(UUID())"
        let expectedTexts = markerTexts + [sentinelText]
        let expectations = expectedTexts.map {
            XCTestExpectation(description: "Monitor emitted \($0)")
        }
        var receivedTypes: [String: ClipboardItemType] = [:]

        monitor.setPollingInterval(0.1)
        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)
        monitor.startMonitoring()

        let task = Task {
            for await content in monitor.contentStream {
                guard let index = expectedTexts.firstIndex(of: content.plainText) else { continue }
                receivedTypes[content.plainText] = content.type
                expectations[index].fulfill()
            }
        }
        defer { task.cancel() }

        for index in markerTypes.indices {
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setString(markerTexts[index], forType: .string))
            XCTAssertTrue(item.setData(Data([0x01]), forType: NSPasteboard.PasteboardType(markerTypes[index])))
            XCTAssertTrue(pasteboard.writeObjects([item]))
            await fulfillment(of: [expectations[index]], timeout: 2.0)
        }

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(sentinelText, forType: .string))
        await fulfillment(of: [expectations[markerTypes.count]], timeout: 2.0)

        XCTAssertEqual(receivedTypes.count, expectedTexts.count)
        XCTAssertTrue(expectedTexts.allSatisfy { receivedTypes[$0] == .text })
    }

    func testMonitorPrefersHTMLTableOverImageWhenBothExist() async {
        var receivedContent: ClipboardMonitor.ClipboardContent?
        let expectedText = "1\t2"

        monitor.setPollingInterval(0.1)

        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)

        monitor.startMonitoring()

        let expectation = XCTestExpectation(description: "Clipboard change detected as HTML table")
        let task = Task {
            for await content in monitor.contentStream {
                if content.type == .html, content.plainText == expectedText {
                    receivedContent = content
                    expectation.fulfill()
                    break
                }
            }
        }

        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms

        let image = NSImage(size: NSSize(width: 10, height: 10))
        image.lockFocus()
        NSColor.red.set()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 10, height: 10))
        image.unlockFocus()
        guard let tiffData = image.tiffRepresentation else {
            task.cancel()
            XCTFail("Failed to generate test image TIFF")
            return
        }

        let html = """
        <html xmlns:x="urn:schemas-microsoft-com:office:excel"><body>
        <table><tr><td>1</td><td>2</td></tr></table>
        </body></html>
        """
        let htmlData = Data(html.utf8)

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(expectedText, forType: .string)
        item.setData(htmlData, forType: .html)
        item.setData(tiffData, forType: .tiff)
        pasteboard.writeObjects([item])

        await fulfillment(of: [expectation], timeout: 3.0)
        task.cancel()

        XCTAssertNotNil(receivedContent)
        XCTAssertEqual(receivedContent?.type, .html)
        XCTAssertEqual(receivedContent?.plainText, expectedText)
    }

    func testMonitorEmitsStructuredMarkdownFromRelatedHTMLDualMIME() async {
        let markdown = """
        ## Emitted answer

        - Preserve this Markdown.
        - Keep $x = \\frac{1}{2}$ intact.
        """
        let html = """
        <html><body><h2>Emitted answer</h2><ul><li>Preserve this Markdown.</li><li>Keep
        <span class="katex"><span class="katex-mathml"><math><semantics>
        <annotation encoding="application/x-tex">x = \\frac{1}{2}</annotation>
        </semantics></math></span><span class="katex-html" aria-hidden="true">...</span></span> intact.</li></ul></body></html>
        """
        let htmlData = Data(html.utf8)
        var receivedContent: ClipboardMonitor.ClipboardContent?

        monitor.setPollingInterval(0.1)
        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)
        monitor.startMonitoring()

        let expectation = XCTestExpectation(description: "Structured Markdown emitted from dual MIME")
        let task = Task {
            for await content in monitor.contentStream {
                if content.type == .html, content.plainText == markdown {
                    receivedContent = content
                    expectation.fulfill()
                    break
                }
            }
        }
        defer { task.cancel() }

        try? await Task.sleep(nanoseconds: 100_000_000)
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(markdown, forType: .string)
        item.setData(htmlData, forType: .html)
        pasteboard.writeObjects([item])

        await fulfillment(of: [expectation], timeout: 3.0)
        XCTAssertEqual(receivedContent?.plainText, markdown)
        XCTAssertEqual(receivedContent?.rawData, htmlData)
    }

    func testMonitorPrefersImageWhenTemporaryImageFileURLAndImageBothExist() async throws {
        var receivedContent: ClipboardMonitor.ClipboardContent?

        monitor.setPollingInterval(0.1)
        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)
        monitor.startMonitoring()

        let expectation = XCTestExpectation(description: "Clipboard change detected as image")
        let task = Task {
            for await content in monitor.contentStream {
                if content.type == .image {
                    receivedContent = content
                    expectation.fulfill()
                    break
                }
            }
        }

        try? await Task.sleep(nanoseconds: 100_000_000)

        guard let tiffData = makeSolidColorTIFFData() else {
            task.cancel()
            XCTFail("Failed to generate image data")
            return
        }
        let tempImageURL = try makeTemporaryImageFileURL()
        defer { try? FileManager.default.removeItem(at: tempImageURL.deletingLastPathComponent()) }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(tempImageURL.absoluteString, forType: .fileURL)
        item.setString(tempImageURL.path, forType: .string)
        item.setData(tiffData, forType: .tiff)
        pasteboard.writeObjects([item])

        await fulfillment(of: [expectation], timeout: 3.0)
        task.cancel()

        XCTAssertEqual(receivedContent?.type, .image)
    }

    func testLargeContentSurvivesPollingIntervalChange() async throws {
        monitor.ingestProcessingDelay = .milliseconds(300)
        monitor.setPollingInterval(0.1)

        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)
        monitor.startMonitoring()

        let expectation = XCTestExpectation(description: "Large content delivered after polling interval change")
        let task = Task {
            for await content in monitor.contentStream where content.type == .image {
                if let envelopeURL = content.payload.ingest?.envelopeURL {
                    self.acknowledgeAndCompleteEnvelope(envelopeURL)
                }
                expectation.fulfill()
                break
            }
        }
        defer { task.cancel() }

        try await Task.sleep(nanoseconds: 100_000_000)
        guard let tiffData = makeLargeSolidColorTIFFData() else {
            XCTFail("Failed to generate large TIFF")
            return
        }

        pasteboard.clearContents()
        pasteboard.setData(tiffData, forType: .tiff)

        try await Task.sleep(nanoseconds: 150_000_000)
        monitor.setPollingInterval(0.2)

        await fulfillment(of: [expectation], timeout: 5.0)
        await assertEventually(timeout: 2.0, pollInterval: 0.05, {
            self.pendingEnvelopeCount() == 0
        }, message: "Ingest envelopes should be acknowledged after delivery")
    }

    func testPendingLargeContentReplaysAfterMonitorRestart() async throws {
        monitor.ingestProcessingDelay = .seconds(2)
        monitor.setPollingInterval(0.1)

        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)
        monitor.startMonitoring()

        try await Task.sleep(nanoseconds: 100_000_000)
        guard let tiffData = makeLargeSolidColorTIFFData() else {
            XCTFail("Failed to generate large TIFF")
            return
        }

        pasteboard.clearContents()
        pasteboard.setData(tiffData, forType: .tiff)

        await assertEventually(timeout: 5.0, pollInterval: 0.05, {
            self.pendingEnvelopeCount() > 0
        }, message: "Pending envelope should be persisted before restart")
        monitor.stopMonitoring()

        monitor.ingestProcessingDelay = .zero
        let expectation = XCTestExpectation(description: "Pending envelope replayed after restart")
        let task = Task {
            for await content in monitor.contentStream where content.type == .image {
                if let envelopeURL = content.payload.ingest?.envelopeURL {
                    self.acknowledgeAndCompleteEnvelope(envelopeURL)
                }
                expectation.fulfill()
                break
            }
        }
        defer { task.cancel() }

        monitor.startMonitoring()

        await fulfillment(of: [expectation], timeout: 5.0)
        await assertEventually(timeout: 2.0, pollInterval: 0.05, {
            self.pendingEnvelopeCount() == 0
        }, message: "Replayed ingest envelope should be acknowledged after storage")
    }

    func testLargeTIFFConversionEmitsPNGPayloadFile() async throws {
        monitor.setPollingInterval(0.1)

        pasteboard.clearContents()
        pasteboard.setString("Baseline \(UUID())", forType: .string)
        monitor.startMonitoring()

        let expectation = XCTestExpectation(description: "Large TIFF converted to PNG payload file")
        let task = Task {
            for await content in monitor.contentStream where content.type == .image {
                guard case .file(let file) = content.payload.storage else { continue }
                let data = try? Data(contentsOf: file.url)
                XCTAssertTrue(self.isLikelyPNG(data ?? Data()), "Emitted file payload should contain PNG bytes")
                XCTAssertEqual(content.sizeBytes, data?.count)
                if let envelopeURL = content.payload.ingest?.envelopeURL {
                    self.acknowledgeAndCompleteEnvelope(envelopeURL)
                }
                expectation.fulfill()
                break
            }
        }
        defer { task.cancel() }

        try await Task.sleep(nanoseconds: 100_000_000)
        guard let tiffData = makeLargeNoisyTIFFData() else {
            XCTFail("Failed to generate noisy TIFF")
            return
        }

        pasteboard.clearContents()
        pasteboard.setData(tiffData, forType: .tiff)

        await fulfillment(of: [expectation], timeout: 5.0)
        await assertEventually(timeout: 2.0, pollInterval: 0.05, {
            self.pendingEnvelopeCount() == 0
        }, message: "Envelope should be acknowledged after validation")
    }

    func testEnvelopeWhosePayloadIsGoneIsQuarantinedAndLaterCapturesContinue() async throws {
        let (envelopeURL, payloadURL) = try persistHTMLEnvelope("payload deleted outside Scopy")
        try FileManager.default.removeItem(at: payloadURL)
        let log = collectContents()
        defer { log.consumer?.cancel() }
        monitor.startMonitoring()
        pasteboard.clearContents()
        pasteboard.setString("after missing payload", forType: .string)
        await monitor.checkClipboard()

        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            log.items.count == 1
        }, message: "A payload that no longer exists must not block later captures")
        XCTAssertEqual(log.items.map(\.plainText), ["after missing payload"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: envelopeURL.path + ".quarantine"))
        XCTAssertNil(monitor.captureStatus.blockReason)
    }

    func testMalformedEnvelopeIsQuarantinedWithoutDeletingItsPayload() async throws {
        let bytes = Data("owned source survives quarantine".utf8)
        let (envelopeURL, payloadURL) = try persistHTMLEnvelope("source", bytes: bytes)
        try Data("{".utf8).write(to: envelopeURL)
        // An earlier copy of the same envelope is already isolated under the plain quarantine name.
        let earlierQuarantine = URL(fileURLWithPath: envelopeURL.path + ".quarantine")
        try Data("earlier".utf8).write(to: earlierQuarantine)
        let log = collectContents()
        defer { log.consumer?.cancel() }
        monitor.startMonitoring()
        pasteboard.clearContents()
        pasteboard.setString("after quarantine", forType: .string)
        await monitor.checkClipboard()

        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            log.items.count == 1
        }, message: "A malformed envelope should not permanently block later captures")
        XCTAssertEqual(log.items.map(\.plainText), ["after quarantine"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: envelopeURL.path))
        XCTAssertEqual(try Data(contentsOf: earlierQuarantine), Data("earlier".utf8))
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: ingestSpoolDirectory.path)
            .filter { $0.hasSuffix(".quarantine") }
        XCTAssertEqual(quarantined.count, 2)
        XCTAssertEqual(try Data(contentsOf: payloadURL), bytes)
        XCTAssertNil(monitor.captureStatus.blockReason)
    }

    private func persistHTMLEnvelope(_ plainText: String, bytes: Data? = nil) throws -> (envelope: URL, payload: URL) {
        let bytes = bytes ?? Data("<p>\(plainText)</p>".utf8)
        let envelopeURL = try IngestSpool.persistPendingEnvelope(
            for: ClipboardMonitor.RawClipboardData(
                type: .html, plainText: plainText, rawData: bytes, appBundleID: nil, sizeBytes: bytes.count
            ),
            in: ingestSpoolDirectory
        )
        let envelope = try IngestSpool.loadValidatedEnvelope(
            from: envelopeURL, ingestDirectory: ingestSpoolDirectory, suffix: IngestSpool.pendingEnvelopeSuffix
        )
        return (envelopeURL, ingestSpoolDirectory.appendingPathComponent(try XCTUnwrap(envelope.payloadFileName)))
    }


    func testOwnWriteDuringSuspendedCaptureIsNotRecaptured() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let log = collectContents()
        defer { log.consumer?.cancel() }

        let external = "External copy \(UUID())"
        pasteboard.clearContents()
        pasteboard.setString(external, forType: .string)

        // The capture suspends while its text is processed off the main actor; Scopy writes then.
        let capture = Task { await monitor.checkClipboard() }
        await Task.yield()
        try monitor.copyToClipboard(text: "Scopy paste-back \(UUID())")
        await capture.value

        await monitor.checkClipboard()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(log.items.map(\.plainText), [external])
    }

    func testSlowLargeCaptureStillPrecedesLaterSmallCapture() async throws {
        monitor.ingestProcessingDelay = .milliseconds(300)
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let log = collectContents()
        defer { log.consumer?.cancel() }

        let large = String(repeating: "L", count: 60 * 1024)
        pasteboard.clearContents()
        pasteboard.setString(large, forType: .string)
        await monitor.checkClipboard()

        pasteboard.clearContents()
        pasteboard.setString("small", forType: .string)
        await monitor.checkClipboard()

        await assertEventually(timeout: 3.0, pollInterval: 0.05, {
            log.items.count == 2
        }, message: "Both captures should be delivered")
        XCTAssertEqual(log.items.map(\.sizeBytes), [large.utf8.count, "small".utf8.count])
    }

    // MARK: - Offline HTML Text

    private func capturePlainText(html: Data, string: String? = nil) async -> String? {
        let item = NSPasteboardItem()
        item.setData(html, forType: .html)
        if let string { item.setString(string, forType: .string) }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let content = await captureClipboard()
        XCTAssertEqual(content?.type, .html)
        XCTAssertEqual(content?.rawData, html, "The stored HTML bytes must not change")
        return content?.plainText
    }

    func testHTMLCaptureNeverLoadsReferencedResources() async throws {
        let listener = try LoopbackListener()
        let origin = "http://127.0.0.1:\(listener.port)"
        let html = """
        <html><head><link rel="stylesheet" href="\(origin)/a.css"><style>@import url("\(origin)/b.css");</style></head>
        <body><p>Price&#32;$10 vs $20</p><img src="\(origin)/c.png"><iframe src="\(origin)/d"></iframe></body></html>
        """
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()

        let text = await capturePlainText(html: Data(html.utf8))

        XCTAssertEqual(text, "Price $10 vs $20")
        XCTAssertFalse(listener.acceptConnection(), "Copying a web page must not contact any address in it")
    }

    func testHTMLCaptureDecodesDeclaredAndUndeclaredEncodings() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let body = "<p>公司收入增长，利润率提升</p>"
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        let documents: [(String, Data?)] = [
            ("UTF-8 without a declaration", Data(body.utf8)),
            ("GB2312", "<meta charset=gb2312>\(body)".data(using: gb18030)),
            ("GBK by http-equiv", "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=gbk\">\(body)".data(using: gb18030)),
            ("UTF-16 with a mark", body.data(using: .utf16)),
            ("UTF-16 without a mark", body.data(using: .utf16LittleEndian))
        ]
        for (name, data) in documents {
            let text = await capturePlainText(html: try XCTUnwrap(data))
            XCTAssertEqual(text, "公司收入增长，利润率提升", name)
        }

        // A character cut in half must not turn the rest into another encoding.
        let damaged: [(String, Data?)] = [
            ("UTF-8", Data("<meta charset=utf-8>\(body)".utf8) + [0xE4, 0xB8]),
            ("GBK", "<meta charset=gbk>\(body)".data(using: gb18030).map { $0 + [0xD6] })
        ]
        for (name, data) in damaged {
            let text = await capturePlainText(html: try XCTUnwrap(data))
            XCTAssertEqual(text?.hasPrefix("公司收入增长，利润率提升"), true, "\(name): \(text ?? "nil")")
        }
        let mislabelled = await capturePlainText(html: Data("<meta charset=gbk><p>公</p>".utf8))
        XCTAssertEqual(mislabelled, "公", "Intact UTF-8 wins over a declaration its bytes do not fit")

        let markdown = "# 估值结果\n\n- 公司收入增长\n- 利润率提升"
        let related = "<h1>估值结果</h1><ul><li>公司收入增长</li><li>利润率提升</li></ul>"
        let text = await capturePlainText(html: Data(related.utf8), string: markdown)
        XCTAssertEqual(text, markdown, "Undeclared Chinese HTML must not replace its intact Markdown source")
    }

    /// The expected texts are what AppKit's HTML importer returned for the same fragments. History
    /// was deduplicated by them, so copying the same content again must produce the same text.
    func testHTMLCaptureKeepsTheTextThatExistingHistoryWasHashedWith() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let expectations: [(html: String, text: String)] = [
            ("<h1>T</h1>text<p>a <b> b</b>\n c</p><p></p><p>d<br>e<br></p><div>f</div>g", "T\ntext\na b c\n\nd\ne\nf\ng"),
            ("<table><tr><th>a</th><th>b</th></tr>\n<tr><td>1</td><td></td><td><p>x</p><p>y</p></td></tr></table>tail",
             "a\nb\n1\n\nx\ny\ntail"),
            ("<p>x</p><ul>\n<li>one</li>\n<li>two<ul><li>in</li></ul></li></ul><ol start=3><li>a</li><li><p>b</p><p>c</p></li></ol>",
             "x\n\t•\tone\n\t•\ttwo\n\t◦\tin\n\t3\ta\n\t4\tb\nc"),
            ("<p>q</p><pre>\nx\ty\n\n  z\n</pre><p style='white-space: pre-wrap'>a  b</p>", "q\nx\ty\n\n  z\na  b"),
            ("&lt;p&gt; &amp; &#39;e&#x27; &copy;&nbsp;&hellip;&dollar;5 &bsol; &#128; a < b", "<p> & 'e' © …$5 \\ € a < b"),
            ("<title>t</title><script>if (a<b) x('</p>')</script><style>p{}</style><!-- c --><p>x</p><div style='display:none'>h</div>y", "x\ny"),
            ("<p title='a > b'>quoted</p>", "quoted"),
            ("<html>\n<body>\n<!--StartFragment--><p>a</p><!--EndFragment-->\n</body>\n</html>", "a"),
            ("<p>a\0b</p>\0", "ab"),
            ("<p>x</p><p style='display:none !important'>h</p>y", "x\ny"),
            ("<ul style='display:inline-block'><li>One<li>Two</ul><p>After</p>", "•\tOne\n\t•\tTwo\nAfter")
        ]
        for (html, text) in expectations {
            let captured = await capturePlainText(html: Data(html.utf8))
            XCTAssertEqual(captured, text, html)
        }
    }

    func testImageOnlyHTMLCopiesStayDistinct() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        var hashes = Set<String>()
        for name in ["first", "second"] {
            pasteboard.clearContents()
            pasteboard.setData(Data("<img alt='\(name)' src='data:image/gif;base64,R0lGODlhAQABAAAAACw='>".utf8), forType: .html)
            let content = await captureClipboard()
            XCTAssertEqual(content?.plainText, "")
            hashes.insert(content?.contentHash ?? "")
        }
        XCTAssertEqual(hashes.count, 2, "Two different pictures must not be one history item")
    }

    func testKaTeXExtractionSkipsStylesAndScripts() async {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let html = """
        <style>.katex{color:red}</style><script>render("katex")</script><p>Energy \
        <span class="katex"><annotation encoding="application/x-tex">E = mc^2</annotation></span></p>
        """
        let text = await capturePlainText(html: Data(html.utf8))
        XCTAssertEqual(text, "Energy $E = mc^2$")
    }

    // MARK: - Waiting Captures

    private func copyAndCheck(_ text: String) async {
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(text, forType: .string))
        await monitor.checkClipboard()
    }

    /// A regular file where the spool directory belongs makes every durable write fail.
    private func breakSpool() throws {
        try FileManager.default.removeItem(at: ingestSpoolDirectory)
        try Data().write(to: ingestSpoolDirectory)
    }

    func testUnwritableSpoolKeepsLaterCapturesAndRecoversInOrder() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let log = collectContents()
        defer { log.consumer?.cancel() }
        // Delivery of a first copy shows that the startup replay has already listed the spool.
        await copyAndCheck("before the failure")
        await assertEventually(timeout: 2, pollInterval: 0.01, { log.items.count == 1 })
        log.items.removeAll()
        try breakSpool()

        let large = String(repeating: "durable retry ", count: 5_000) + "end"
        let copies = [large, "first small copy", "second small copy"]
        for copy in copies {
            await copyAndCheck(copy)
            XCTAssertEqual(monitor.handledChangeCountForTesting, pasteboard.changeCount)
        }
        await assertEventually(timeout: 2, pollInterval: 0.01, {
            self.monitor.captureStatus == .init(blockReason: .unwritableStorage)
        }, message: "The user must be able to see that captures are waiting")
        XCTAssertTrue(log.items.isEmpty)

        try FileManager.default.removeItem(at: ingestSpoolDirectory)
        await assertEventually(timeout: 5, pollInterval: 0.01, { log.items.count == copies.count },
                               message: "Every waiting capture must be delivered once the spool is writable")
        XCTAssertEqual(log.items.map(\.plainText), copies)
        XCTAssertEqual(monitor.captureStatus, .init())
        let times = log.items.compactMap(\.capturedAt)
        XCTAssertEqual(times.count, copies.count)
        XCTAssertEqual(times, times.sorted(), "Each capture keeps the time it was copied")
    }

    func testCapturePausesVisiblyAtTheLimitAndKeepsWhatItAccepted() async throws {
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let log = collectContents()
        defer { log.consumer?.cancel() }
        try breakSpool()

        var accepted = [String(repeating: "durable retry ", count: 5_000) + "end"]
        accepted += (1..<ScopyThresholds.ingestMaxPendingItems).map { "small copy \($0)" }
        for copy in accepted { await copyAndCheck(copy) }
        XCTAssertFalse(monitor.captureStatus.isPaused)

        await copyAndCheck("copied while paused")
        XCTAssertTrue(monitor.captureStatus.isPaused)
        XCTAssertNotEqual(monitor.handledChangeCountForTesting, pasteboard.changeCount)

        try FileManager.default.removeItem(at: ingestSpoolDirectory)
        await assertEventually(timeout: 5, pollInterval: 0.01, { log.items.count == accepted.count })
        await assertEventually(timeout: 2, pollInterval: 0.01, { self.monitor.captureStatus == .init() })
        await monitor.checkClipboard()
        await assertEventually(timeout: 2, pollInterval: 0.01, { log.items.count == accepted.count + 1 },
                               message: "The change left unread is read once there is room")
        XCTAssertEqual(log.items.map(\.plainText), accepted + ["copied while paused"])
    }

    func testReplayWaitsForASpoolDirectoryThatCannotBeListed() async throws {
        _ = try persistHTMLEnvelope("left by the previous run")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ingestSpoolDirectory.path)
        let directory = ingestSpoolDirectory.path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory) }
        monitor.setPollingInterval(5.0)
        monitor.startMonitoring()
        let log = collectContents()
        defer { log.consumer?.cancel() }
        await copyAndCheck("copied after the start")
        await assertEventually(timeout: 2, pollInterval: 0.01, {
            self.monitor.captureStatus.blockReason == .unreadableItem
        }, message: "A directory that cannot be listed is not an empty one")
        XCTAssertTrue(log.items.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory)
        await assertEventually(timeout: 5, pollInterval: 0.01, { log.items.count == 2 })
        XCTAssertEqual(log.items.map(\.plainText), ["left by the previous run", "copied after the start"])
        XCTAssertEqual(monitor.captureStatus, .init())
    }

    @MainActor
    private final class ContentLog {
        var items: [ClipboardMonitor.ClipboardContent] = []
        var consumer: Task<Void, Never>?
    }

    private final class ChangingPasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
        let data: Data
        let replacement: String

        init(data: Data, replacement: String) {
            self.data = data
            self.replacement = replacement
        }

        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            item.setData(data, forType: type)
            pasteboard?.clearContents()
            pasteboard?.setString(replacement, forType: .string)
        }
    }

    /// Records every emitted content in order, acknowledging durable envelopes like the service.
    private func collectContents() -> ContentLog {
        let log = ContentLog()
        let stream = monitor.contentStream
        log.consumer = Task {
            for await content in stream {
                if let envelopeURL = content.payload.ingest?.envelopeURL {
                    self.acknowledgeAndCompleteEnvelope(envelopeURL)
                }
                log.items.append(content)
            }
        }
        return log
    }

    /// Drive one production poll and observe its emitted content, including durable image work.
    private func captureClipboard(expectContent: Bool = true) async -> ClipboardMonitor.ClipboardContent? {
        let received = XCTestExpectation(description: "Production capture emitted content")
        received.isInverted = !expectContent
        var result: ClipboardMonitor.ClipboardContent?
        let stream = monitor.contentStream
        let consumer = Task {
            var iterator = stream.makeAsyncIterator()
            result = await iterator.next()
            if result != nil { received.fulfill() }
        }
        defer { consumer.cancel() }
        await monitor.checkClipboard()
        await fulfillment(of: [received], timeout: expectContent ? 3.0 : 0.15)
        return result
    }

    private func makeSolidColorTIFFData() -> Data? {
        let image = NSImage(size: NSSize(width: 12, height: 12))
        image.lockFocus()
        NSColor.systemGreen.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 12, height: 12)).fill()
        image.unlockFocus()
        return image.tiffRepresentation
    }

    private func makeSolidColorPNGData() throws -> Data {
        let image = NSImage(size: NSSize(width: 12, height: 12))
        image.lockFocus()
        NSColor.systemPurple.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 12, height: 12)).fill()
        image.unlockFocus()

        guard let tiffData = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiffData),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ClipboardMonitorTests", code: 3)
        }

        return pngData
    }

    private func makeLargeSolidColorTIFFData() -> Data? {
        let image = NSImage(size: NSSize(width: 640, height: 640))
        image.lockFocus()
        NSColor.systemPink.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 640, height: 640)).fill()
        image.unlockFocus()
        return image.tiffRepresentation
    }

    private func makeLargeNoisyTIFFData(width: Int = 512, height: Int = 512) -> Data? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let bitmap = rep.bitmapData else {
            return nil
        }

        let count = Int(rep.bytesPerRow) * height
        for index in 0..<count {
            bitmap[index] = UInt8.random(in: .min ... .max)
        }

        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        return image.tiffRepresentation
    }

    private func makeTemporaryImageFileURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-clipboard-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("image-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url, options: .atomic)
        return url
    }

    private func makeTemporaryValidPNGFileURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-clipboard-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("image-\(UUID().uuidString).png")

        let image = NSImage(size: NSSize(width: 12, height: 12))
        image.lockFocus()
        NSColor.systemOrange.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 12, height: 12)).fill()
        image.unlockFocus()

        guard let tiffData = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiffData),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ClipboardMonitorTests", code: 1)
        }

        try pngData.write(to: url, options: .atomic)
        return url
    }

    private func makeTemporaryTextFileURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-clipboard-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("note-\(UUID().uuidString).txt")
        try Data("not-image".utf8).write(to: url, options: .atomic)
        return url
    }

    private func makeNonTemporaryImageFileURL() throws -> URL {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("scopy-clipboard-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("image-\(UUID().uuidString).png")

        let image = NSImage(size: NSSize(width: 12, height: 12))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 12, height: 12)).fill()
        image.unlockFocus()

        guard let tiffData = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiffData),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ClipboardMonitorTests", code: 2)
        }

        try pngData.write(to: url, options: .atomic)
        return url
    }

    private func isLikelyPNG(_ data: Data) -> Bool {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= signature.count else { return false }
        return data.prefix(signature.count).elementsEqual(signature)
    }

    private func pendingEnvelopeCount() -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: ingestSpoolDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return urls.filter { $0.lastPathComponent.hasSuffix(".envelope.json") }.count
    }

    private func acknowledgeAndCompleteEnvelope(_ envelopeURL: URL) {
        switch monitor.acknowledgeIngestEnvelope(at: envelopeURL) {
        case .terminal(let acknowledgement):
            XCTAssertTrue(
                monitor.completeTerminalIngestAcknowledgement(acknowledgement),
                "Terminal acknowledgement artifacts should be drained by the caller"
            )
        case .rejected:
            XCTFail("Owned ingest envelope should transition to terminal state")
        }
    }
}
