import XCTest
import WebKit
@testable import ScopyKit

@testable import Scopy

@MainActor
final class WebViewLifecycleTests: XCTestCase {

    func testScrollConfigurationRetriesWhenWebKitScrollViewAppearsLate() {
        let resolvedScrollView = NSScrollView()
        var resolutionAttempts = 0
        let controller = MarkdownPreviewWebViewController(scrollViewResolver: { _ in
            resolutionAttempts += 1
            return resolutionAttempts == 1 ? nil : resolvedScrollView
        })

        controller.setShouldScroll(true)

        XCTAssertTrue(
            runMainLoopUntil(timeout: 2) { controller.scrollConfigurationCount == 1 },
            "Expected a failed first resolver pass to retry the same desired scroll state"
        )
        XCTAssertGreaterThanOrEqual(resolutionAttempts, 2)
        XCTAssertTrue(resolvedScrollView.hasVerticalScroller)
    }

    func testStaleReusableOwnerCannotDetachCurrentPopover() {
        let controller = MarkdownPreviewWebViewController()
        let firstOwner = UUID()
        let currentOwner = UUID()

        controller.beginOwnership(firstOwner)
        controller.beginOwnership(currentOwner)
        controller.endOwnership(firstOwner)

        XCTAssertTrue(controller.owns(currentOwner))
        XCTAssertTrue(controller.webView.navigationDelegate === controller)
        XCTAssertTrue(controller.webView.uiDelegate === controller)

        controller.endOwnership(currentOwner)
        XCTAssertNil(controller.webView.navigationDelegate)
        XCTAssertNil(controller.webView.uiDelegate)
    }

    func testStaleOwnerCannotCancelCurrentOwnersFirstNavigation() {
        let scrollView = NSScrollView()
        let controller = MarkdownPreviewWebViewController(scrollViewResolver: { _ in scrollView })
        let staleOwner = UUID()
        let currentOwner = UUID()
        let html = "<html><body>first navigation</body></html>"

        controller.beginOwnership(staleOwner)
        controller.setShouldScroll(true)
        controller.loadHTMLIfNeeded(html)
        controller.beginOwnership(currentOwner)
        controller.endOwnership(staleOwner)

        for _ in 0..<100 {
            controller.setShouldScroll(true)
            controller.loadHTMLIfNeeded(html)
        }

        XCTAssertTrue(controller.owns(currentOwner))
        XCTAssertTrue(controller.webView.navigationDelegate === controller)
        XCTAssertTrue(controller.webView.uiDelegate === controller)
        XCTAssertEqual(controller.bridgeAttachmentCount, 1)
        XCTAssertEqual(controller.scrollConfigurationCount, 1)
        XCTAssertEqual(controller.navigationStartCount, 1)
        controller.endOwnership(currentOwner)
    }

    func testRepeatedIdenticalUpdatesDoNotRestartNavigationOrReconfigureBridge() {
        let scrollView = NSScrollView()
        let controller = MarkdownPreviewWebViewController(scrollViewResolver: { _ in scrollView })
        let owner = UUID()
        let html = "<html><body>stable</body></html>"

        controller.beginOwnership(owner)
        for _ in 0..<100 {
            controller.setShouldScroll(true)
            controller.loadHTMLIfNeeded(html)
        }

        XCTAssertEqual(controller.bridgeAttachmentCount, 1)
        XCTAssertEqual(controller.scrollConfigurationCount, 1)
        XCTAssertEqual(controller.navigationStartCount, 1)
    }

    func testDeferredMetricsCannotCrossOwnerRenderOrRenderKeyBoundary() {
        let controller = MarkdownPreviewWebViewController()
        let firstOwner = UUID()
        let secondOwner = UUID()
        var deliveries: [String] = []

        controller.beginOwnership(firstOwner)
        controller.loadHTMLIfNeeded("<html><body>first</body></html>")
        let firstIdentity = controller.metricDeliveryIdentity
        controller.onContentSizeChange = { _ in deliveries.append("first") }
        controller.scheduleMetricsDelivery(
            MarkdownContentMetrics(
                size: CGSize(width: 320, height: 200),
                hasHorizontalOverflow: false,
                renderID: firstIdentity.renderID
            ),
            capturedIdentity: firstIdentity
        )

        controller.beginOwnership(secondOwner)
        let ownershipTransferIdentity = controller.metricDeliveryIdentity
        controller.scheduleMetricsDelivery(
            MarkdownContentMetrics(
                size: CGSize(width: 320, height: 220),
                hasHorizontalOverflow: false,
                renderID: ownershipTransferIdentity.renderID
            ),
            capturedIdentity: ownershipTransferIdentity
        )
        controller.onContentSizeChange = { _ in deliveries.append("second") }
        controller.loadHTMLIfNeeded("<html><body>second</body></html>")
        let secondIdentity = controller.metricDeliveryIdentity
        controller.scheduleMetricsDelivery(
            MarkdownContentMetrics(
                size: CGSize(width: 320, height: 240),
                hasHorizontalOverflow: false,
                renderID: secondIdentity.renderID
            ),
            capturedIdentity: secondIdentity
        )

        XCTAssertTrue(runMainLoopUntil(timeout: 1) { deliveries.count == 1 })
        XCTAssertEqual(deliveries, ["second"])
        XCTAssertNotEqual(firstIdentity.ownerID, secondIdentity.ownerID)
        XCTAssertNotEqual(firstIdentity.renderID, secondIdentity.renderID)
        XCTAssertNotEqual(firstIdentity.renderKey, secondIdentity.renderKey)
    }

    func testWebContentProcessTerminationEmitsFailureAndOnlyNewOwnerCanRetry() {
        let controller = MarkdownPreviewWebViewController()
        let firstOwner = UUID()
        let html = "<html><body>terminates</body></html>"
        var receivedMetrics: MarkdownContentMetrics?

        controller.beginOwnership(firstOwner)
        controller.onContentSizeChange = { receivedMetrics = $0 }
        controller.loadHTMLIfNeeded(html)
        XCTAssertEqual(controller.navigationStartCount, 1)

        controller.webViewWebContentProcessDidTerminate(controller.webView)

        XCTAssertTrue(runMainLoopUntil(timeout: 1) { receivedMetrics != nil })
        XCTAssertEqual(receivedMetrics?.renderSucceeded, false)
        XCTAssertEqual(receivedMetrics?.renderErrorReason, "Web content process terminated")

        controller.loadHTMLIfNeeded(html)
        XCTAssertEqual(controller.navigationStartCount, 1, "A terminal failure must not spin the same owner into a retry loop")

        controller.beginOwnership(UUID())
        controller.loadHTMLIfNeeded(html)
        XCTAssertEqual(controller.navigationStartCount, 2, "A new owner may explicitly retry the failed document")
    }

    func testScrollbarIgnoresLayoutBoundsChangesAndShowsForOriginScroll() throws {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        scrollView.hasVerticalScroller = true
        scrollView.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 480))
        scrollView.layoutSubtreeIfNeeded()
        let hider = ScrollbarAutoHider()
        hider.attach(to: scrollView)
        hider.applyHiddenState()
        let verticalScroller = try XCTUnwrap(scrollView.verticalScroller)
        let clipView = scrollView.contentView

        clipView.setFrameSize(NSSize(width: 220, height: 120))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clipView)
        XCTAssertTrue(verticalScroller.isHidden)
        XCTAssertEqual(verticalScroller.alphaValue, 0)

        clipView.setBoundsOrigin(NSPoint(x: 0, y: 24))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clipView)
        XCTAssertFalse(verticalScroller.isHidden)
        XCTAssertEqual(verticalScroller.alphaValue, 1)

        hider.detach()
    }

    func testMetricsReconciliationDoesNotHideScrollersDuringActiveScroll() throws {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        scrollView.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 480))
        scrollView.layoutSubtreeIfNeeded()
        let controller = MarkdownPreviewWebViewController(scrollViewResolver: { _ in scrollView })
        controller.setShouldScroll(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        let verticalScroller = try XCTUnwrap(scrollView.verticalScroller)
        let clipView = scrollView.contentView
        clipView.setBoundsOrigin(NSPoint(x: 0, y: 24))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clipView)
        XCTAssertFalse(verticalScroller.isHidden)
        XCTAssertEqual(verticalScroller.alphaValue, 1)

        controller.reconcileScrollbarAttachmentAfterMetrics()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        XCTAssertFalse(verticalScroller.isHidden)
        XCTAssertEqual(verticalScroller.alphaValue, 1)
    }

    func testMarkdownPreviewWebViewControllerDeinitializesAfterRelease() {
        weak var weakController: MarkdownPreviewWebViewController?

        autoreleasepool {
            let controller = MarkdownPreviewWebViewController()
            controller.onContentSizeChange = { _ in }
            controller.loadHTMLIfNeeded("<html><body>hi</body></html>")
            weakController = controller
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(weakController, "Expected controller to deinit (no retain cycle via script message handler)")
    }

    func testTableColumnModelFinalizesImageFallbackAndStaysStableDuringProbes() throws {
        let document = try LiveMarkdownDocument()
        defer { document.close() }
        let alt = String(repeating: "a", count: 35)
        let source = "| Image | Note |\n| --- | --- |\n| ![\(alt)](missing-table-image.png) | done |"

        XCTAssertTrue(try document.load(MarkdownHTMLDocumentBuilder.document(source: source, context: MarkdownRenderContextResolver.defaultContext(for: source))))
        XCTAssertTrue(document.isRenderReady)
        XCTAssertEqual(
            document.evaluate("document.querySelector('tbody td').textContent") as? String,
            alt + " · 图片无法显示"
        )
        let columnSizes = document.evaluate("""
        Array.from(document.querySelectorAll('table tr > :first-child'), cell =>
            [cell.getAttribute('data-col-size'), cell.getAttribute('data-scopy-col-size')])
        """) as? [[String]]
        XCTAssertEqual(columnSizes, [["md", "md"], ["md", "md"]], "The final image fallback must participate in column sizing")

        _ = document.evaluate("""
        window.__tableMutationCount = 0;
        window.__tableProbeDone = false;
        window.__tableObserver = new MutationObserver(records => { window.__tableMutationCount += records.length; });
        window.__tableObserver.observe(document.getElementById('content'), {
            subtree: true, attributes: true,
            attributeFilter: ['data-col-size', 'data-scopy-col-size', 'data-scopy-table-model']
        });
        window.ScopyDocument.probeLayoutHeight();
        window.ScopyDocument.probeLayoutHeight();
        window.ScopyDocument.probeLayoutHeight();
        window.ScopyDocument.reportHeight(true);
        setTimeout(() => { window.__tableProbeDone = true; }, 180);
        true
        """)
        XCTAssertTrue(document.wait(until: "window.__tableProbeDone === true", timeout: 3))
        XCTAssertEqual((document.evaluate("window.__tableMutationCount") as? NSNumber)?.intValue, 0)
        _ = document.evaluate("window.__tableObserver.disconnect(); true")
    }

    func testImagesAndSourceIconsSettleWithFallbackAndInlineGeometry() throws {
        let png = try Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ScopyTests/Fixtures/Markdown/Assets/chatgpt-rich/favicon-hsbc-hk-32.png"))
        let icon = TestGate()
        defer { icon.open() }
        let handler = SourceIconSchemeHandler(load: { _ in
            await icon.wait()
            return png
        })
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: SourceIconSchemeHandler.scheme)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 816, height: 900), configuration: configuration)
        let document = try LiveMarkdownDocument(webView: webView)
        defer { document.close() }
        let source = """
        正文 [大象官方说明](https://support.platform.elebank.com/personal/zh-hk) 与 [汇丰 FPS 常见问题](https://www.hsbc.com.hk/campaigns/fps/faq/)，以及 [站点标题](https://new-site.example/private?token=secret)。

        ![示意图](missing-diagram.png)

        ```scopy-rich
        {"version":2,"type":"news","items":[{"title":"损坏图标仍保留正文","url":"https://example.org/","favicon":{"src":"data:image/png;base64,AAAA"}}]}
        ```
        """
        let mentions = "[PDF](/tmp/report.pdf) [Word](/tmp/report.docx) [Word again](/tmp/report.docx) [图片](/tmp/image.png) [视频](/tmp/movie.mp4) [音频](/tmp/audio.wav) [Google Sheets](app://google-sheets) [Google Sheets again](app://google-sheets)"
        let updatedSource = source + "\n\n" + mentions
        document.controlDeadlines()
        try document.beginLoad(MarkdownHTMLDocumentBuilder.document(
            source: updatedSource, context: MarkdownRenderContextResolver.defaultContext(for: updatedSource)
        ))
        XCTAssertTrue(document.wait(until: """
            window.testDeadlines?.has(10000) && window.ScopyDocument?.state.stylesheetReady &&
            document.querySelectorAll('img.scopy-link-origin-icon[data-scopy-image-state="ready"]').length === 2
            """, timeout: 5))
        XCTAssertTrue(runMainLoopUntil(timeout: 5) { icon.entered > 0 })
        // Cross the ordinary image and font budgets while the native icon is still loading.
        XCTAssertEqual(document.evaluate("testDeadlines.has(3000)") as? Bool, false)
        _ = document.evaluate("testDeadlines.fireThrough(3200)")
        XCTAssertEqual(document.evaluate("window.ScopyDocument.state.renderComplete") as? Bool, false)
        icon.open()
        XCTAssertTrue(document.wait(until: "window.ScopyDocument.state.renderComplete", timeout: 5))
        guard document.isRenderReady else {
            XCTFail("Real WebKit document did not reach terminal success: \(document.evaluate("JSON.stringify(window.ScopyDocument.state)") ?? "no response")")
            return
        }
        let checks = """
        (() => {
          const root = document.getElementById('content');
          const images = [...root.querySelectorAll('img.scopy-link-origin-icon')];
          const first = images[0];
          const label = first.nextElementSibling;
          const range = document.createRange();
          range.selectNodeContents(label);
          const iconBox = first.getBoundingClientRect(), labelBox = range.getClientRects()[0];
          const loaded = images.length === 3 && images.every(i => i.complete && i.naturalWidth > 0);
          const aligned = iconBox.width > 0 && iconBox.width <= 32 && iconBox.left < labelBox.left && Math.abs(iconBox.top - labelBox.top) < 8;
          const fallback = root.querySelector('svg.scopy-rich-origin-icon[data-scopy-image-state="error"]');
          const native = root.querySelector('img[data-scopy-native-source-icon]');
          const nativeReady = !!native && native.naturalWidth > 0 && native.dataset.scopyImageState === 'ready'
            && native.getBoundingClientRect().width <= 20
            && native.nextElementSibling.textContent === '站点标题';
          const brokenImage = root.querySelector('.scopy-image-terminal-fallback[data-scopy-image-state="error"]');
          const imageFallback = !!brokenImage && brokenImage.textContent === '示意图 · 图片无法显示';
          const mentions = [...root.querySelectorAll('.scopy-mention-icon')];
          const mentionGeometry = mentions.length === 8 && mentions.every(box => {
            const svg = box.querySelector('svg'), b = box.getBoundingClientRect(), g = svg.getBoundingClientRect();
            return Math.abs(g.width - 16) < 0.1 && Math.abs(g.height - 16) < 0.1 && Math.abs(g.top + g.height / 2 - b.top - b.height / 2) < 0.5;
          });
          const originalMediaColor = getComputedStyle(root.querySelector('.scopy-codex-icon--video path')).fill === 'rgb(146, 79, 247)';
          window.ScopyDocument.export.prepare();
          const afterIcons = root.querySelectorAll('img.scopy-link-origin-icon');
          return JSON.stringify({loaded, aligned, nativeReady, imageFallback, mentionGeometry, originalMediaColor,
            compactIconFallback: !!fallback && !fallback.parentElement.textContent.includes('图片无法显示'),
            exportPreservesIcons: afterIcons.length === images.length});
        })()
        """
        let json = try XCTUnwrap(document.evaluate(checks) as? String).data(using: .utf8)!
        let outcomes = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Bool])
        for (name, passed) in outcomes { XCTAssertTrue(passed, name) }
    }

    func testPreviewResizingPreservesCanonicalLineBreaksAndFitsDisplayWithoutReloading() throws {
        let controller = MarkdownPreviewWebViewController()
        let owner = UUID()
        controller.beginOwnership(owner)
        defer { controller.endOwnership(owner) }
        controller.webView.frame = CGRect(x: 0, y: 0, width: 360, height: 600)
        let document = try LiveMarkdownDocument(webView: controller.webView)
        defer { document.close() }
        let window = document.window
        let source = "# Stable preview\n\n" + String(repeating: "窗口调整大小时保留原有排版与缩放规则，表格和代码只在自身范围滚动。", count: 15)
            + "\n\n```text\n" + String(repeating: "long_code_", count: 150) + "\n```"
        // Cover both overlay and space-reserving scrollbars independently of the host's preference.
        for (scale, scrollbarWidth, columnWidth) in [(80, 15, 768), (115, 0, 640)] {
            let context = MarkdownRenderContextResolver.defaultContext(for: source, layoutScale: MarkdownChatGPTLayoutScalePercent(settingsValue: scale))
            let html = MarkdownHTMLDocumentBuilder.document(source: source, context: context)
            XCTAssertTrue(try document.load(html, name: "layout-\(scale)-\(scrollbarWidth).html"))
            XCTAssertTrue(document.isRenderReady, "Live document at \(scale)% must render")
            _ = document.evaluate("""
                (() => {
                  const style = document.createElement('style');
                  style.textContent = 'html { overflow-y: scroll; } ::-webkit-scrollbar { width: \(scrollbarWidth)px; height: \(scrollbarWidth)px; }';
                  document.head.appendChild(style);
                })()
                """)
            let initialParagraphHeight = try XCTUnwrap(document.evaluate("document.querySelector('#content p').offsetHeight") as? Double)
            _ = document.evaluate("window.__scopyLayoutRegressionIdentity = document.getElementById('content'); true")
            for width in [360, 816, 900, 360] {
                window.setContentSize(CGSize(width: width, height: 600))
                XCTAssertTrue(document.wait(until: "innerWidth === \(width)", timeout: 5))
                let checks = """
                (() => {
                  const root = document.documentElement, content = document.getElementById('content');
                  window.ScopyDocument.probeLayoutHeight();
                  const paragraph = content.querySelector('p').getBoundingClientRect();
                  const shell = document.getElementById('content-scale-shell').getBoundingClientRect();
                  const contentBox = content.getBoundingClientRect();
                  const viewport = innerWidth;
                  const code = content.querySelector('.scopy-code-card-scroll') || content.querySelector('pre');
                  return {
                    geometry: JSON.stringify({ viewport, clientWidth: root.clientWidth, paragraph: paragraph.toJSON(), shell: shell.toJSON(), content: contentBox.toJSON(), scrollX, shellMargin: getComputedStyle(document.getElementById('content-scale-shell')).marginLeft }),
                    shellCentered: Math.abs(shell.left - Math.max(0, (root.clientWidth - shell.width) / 2)) < 2,
                    paragraphCentered: Math.abs(paragraph.left + paragraph.width / 2 - shell.left - shell.width / 2) < 2,
                    scrollbarWidth: Math.abs(viewport - root.clientWidth - \(scrollbarWidth)) < 1,
                    fits: Math.abs(shell.width - Math.min(816, viewport)) < 2 && root.scrollWidth <= viewport + 1,
                    scale: Math.abs(parseFloat(getComputedStyle(root).getPropertyValue('--scopy-chatgpt-preview-scale')) - \(Double(scale) / 100) * Math.min(1, viewport / 816)) < 0.001,
                    layoutWidth: Math.abs(content.offsetWidth - 816 / \(Double(scale) / 100)) < 1,
                    lineBreaks: content.querySelector('p').offsetHeight === \(initialParagraphHeight),
                    columnWidth: content.querySelector('p').offsetWidth === \(columnWidth),
                    sameDocument: content === window.__scopyLayoutRegressionIdentity,
                    localOverflow: code.scrollWidth > code.clientWidth
                  };
                })()
                """
                let values = try XCTUnwrap(document.evaluate(checks) as? [String: Any])
                let geometry = try XCTUnwrap(values["geometry"] as? String)
                for (name, value) in values where name != "geometry" {
                    let passed = try XCTUnwrap(value as? Bool)
                    XCTAssertTrue(passed, "\(name), width \(width), scale \(scale), scrollbar \(scrollbarWidth): \(geometry)")
                }
            }
        }
    }

    /// The unowned prewarm WebView is offscreen and gets no animation frames. Its paint deadline must not replace
    /// the rendered document with a failure before a popover shows it.
    func testHiddenPrewarmWaitsForVisibilityInsteadOfFailingThePaintDeadline() throws {
        let document = try LiveMarkdownDocument()
        defer { document.close() }
        document.window.contentView = nil
        let source = "# Prewarmed\n\nBody"
        document.controlDeadlines()
        // Keep the second visibility transition inside the two-frame paint wait.
        document.webView.configuration.userContentController.addUserScript(WKUserScript(source: """
            (() => {
              const paint = window.requestAnimationFrame.bind(window), frames = [];
              window.requestAnimationFrame = callback => frames.push(callback);
              window.resumePaint = () => {
                window.requestAnimationFrame = paint;
                frames.forEach(callback => paint(callback));
              };
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        try document.beginLoad(MarkdownHTMLDocumentBuilder.document(
            source: source, context: MarkdownRenderContextResolver.defaultContext(for: source)
        ))
        XCTAssertTrue(document.wait(until: """
            document.visibilityState === 'hidden' && window.ScopyDocument?.state.fontsReady &&
            window.ScopyDocument.state.stylesheetReady && window.ScopyDocument.state.imagesReady
            """, timeout: 5))
        XCTAssertEqual(document.evaluate("testDeadlines.has(1500)") as? Bool, false)
        document.window.contentView = document.webView
        XCTAssertTrue(document.wait(until: "document.visibilityState === 'visible' && testDeadlines.has(1500)", timeout: 5))
        document.window.contentView = nil
        XCTAssertTrue(document.wait(until: "document.visibilityState === 'hidden'", timeout: 5))
        _ = document.evaluate("testDeadlines.fireThrough(2500)")
        XCTAssertFalse(document.isRenderReady)
        XCTAssertEqual(document.evaluate("window.ScopyDocument.state.renderFailed") as? Bool, false)
        XCTAssertEqual(document.evaluate("document.querySelector('#content h1').textContent") as? String, "Prewarmed")

        document.window.contentView = document.webView
        _ = document.evaluate("resumePaint()")
        XCTAssertTrue(document.wait(until: "window.ScopyDocument.isRenderReady()", timeout: 5))
    }

    func testMissingKaTeXStylesheetIsATerminalFailure() throws {
        let document = try LiveMarkdownDocument()
        defer { document.close() }
        try FileManager.default.removeItem(at: document.assetRoot.appendingPathComponent("katex.min.css"))
        let source = "$$E=mc^2$$"
        document.controlDeadlines()
        try document.beginLoad(MarkdownHTMLDocumentBuilder.document(
            source: source, context: MarkdownRenderContextResolver.defaultContext(for: source)
        ))
        XCTAssertTrue(document.wait(until: "window.testDeadlines?.has(2500) || window.ScopyDocument?.state.renderComplete", timeout: 5))
        _ = document.evaluate("testDeadlines.fireThrough(2500)")
        XCTAssertTrue(document.wait(until: "window.ScopyDocument.state.renderComplete", timeout: 5))
        XCTAssertFalse(document.isRenderReady)
        XCTAssertEqual(document.evaluate("window.ScopyDocument.state.renderFailed") as? Bool, true)
        // Whether a missing file-URL stylesheet fires `error` depends on the WebKit build: macOS 15.7 waits for the
        // stylesheet deadline, the macos-15 CI image reports the failure. Both end the document as a failure.
        XCTAssertTrue(document.wait(until: "Boolean(window.ScopyDocument.state.unifiedErrorReason)", timeout: 5))
        let reason = document.evaluate("String(window.ScopyDocument.state.unifiedErrorReason || '')") as? String
        XCTAssertTrue(reason == "stylesheet timeout" || reason == "stylesheet failed", "unexpected reason: \(reason ?? "nil")")
    }

    private func runMainLoopUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }
}
