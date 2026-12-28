import Foundation
import WebKit
import XCTest
@testable import Scopy
@testable import ScopyKit

/// The Markdown preview and export document: detection and source profiles, the prepared
/// document, the single renderer shell and its corpus contract, and computed styles in WebKit.
@MainActor
final class MarkdownRenderingTests: XCTestCase {
    // MARK: - ChatGPT Markdown Renderer

    /// The shell is data plus references: two local stylesheets, one deferred local bundle, the render input as
    /// inert JSON, and a CSP that forbids inline script.
    func testRendererBuildsOneLocalStandaloneDocument() throws {
        let source = "# Title\n\n\\(x + y\\)"
        let html = MarkdownHTMLDocumentBuilder.document(source: source, context: MarkdownRenderContextResolver.defaultContext(for: source))

        XCTAssertTrue(html.contains("<html data-scopy-render-id=\"\(MarkdownPreviewRenderIdentity.placeholder)\">"))
        XCTAssertEqual(tagMatches(#"<link [^>]*>"#, in: html), [
            #"<link id="scopy-katex-stylesheet" rel="stylesheet" href="katex.min.css">"#,
            #"<link id="scopy-document-stylesheet" rel="stylesheet" href="scopy-document.css">"#
        ])
        XCTAssertEqual(tagMatches(#"<script[^>]*>"#, in: html), [
            #"<script type="application/json" id="scopy-render-input">"#,
            #"<script defer src="contrib/scopy-unified-renderer.iife.js">"#
        ])
        let policy = try XCTUnwrap(tagMatches(#"content="default-src[^"]*""#, in: html).first)
        XCTAssertTrue(policy.contains("script-src 'self' file:;"))
        XCTAssertFalse(policy.contains("script-src 'self' 'unsafe-inline'"))
        XCTAssertTrue(policy.contains("connect-src 'none'"))
        XCTAssertTrue(policy.contains("base-uri 'none'"))
        XCTAssertTrue(html.contains(#"<div id="content-scale-shell"><div id="content" dir="auto"></div></div>"#))
        XCTAssertEqual(try renderInput(in: html).source, "# Title\n\n\\(x + y\\)")
    }

    func testScriptBreakingSourceIsEncodedAsData() throws {
        let source = "</script><script>globalThis.pwned=true</script> <!--<script>"
        let html = MarkdownHTMLDocumentBuilder.document(source: source, context: MarkdownRenderContextResolver.defaultContext(for: source))

        XCTAssertFalse(html.contains("</script><script>globalThis"))
        XCTAssertFalse(html.contains("<!--"))
        XCTAssertEqual(try renderInput(in: html).source, source)
    }

    func testThreadWidthUsesLogicalLayoutViewportThreshold() {
        let narrowContext = MarkdownRenderContextResolver.defaultContext(
            for: "Text",
            layoutScale: .percent125
        )
        let wideContext = MarkdownRenderContextResolver.defaultContext(
            for: "Text",
            layoutScale: .percent100
        )
        let narrowOutput = MarkdownHTMLDocumentBuilder.document(source: "Text", context: narrowContext)
        let wideOutput = MarkdownHTMLDocumentBuilder.document(source: "Text", context: wideContext)

        XCTAssertTrue(narrowOutput.contains("--scopy-chatgpt-thread-content-max-width: 640.0px;"))
        XCTAssertFalse(narrowOutput.contains("--scopy-chatgpt-thread-content-max-width: 768.0px;"))
        XCTAssertTrue(wideOutput.contains("--scopy-chatgpt-thread-content-max-width: 768.0px;"))
        XCTAssertFalse(wideOutput.contains("--scopy-chatgpt-thread-content-max-width: 640.0px;"))
        XCTAssertTrue(narrowOutput.contains("--scopy-chatgpt-output-surface-width: 816.0px;"))
        XCTAssertTrue(narrowOutput.contains("--scopy-chatgpt-browser-zoom: 1.25;"))
        XCTAssertEqual(narrowContext.layoutScale, .percent125)
        // The 816px output surface is the canonical wide desktop state: 100% scale renders the
        // 48rem column, and only zooming in (logical viewport < 816) selects the 40rem column.
        XCTAssertEqual(
            MarkdownRenderLayoutConstants.chatGPTWideThreadMinimumViewportWidth,
            MarkdownRenderLayoutConstants.chatGPTOutputSurfaceWidth
        )
        XCTAssertEqual(
            MarkdownRenderLayoutConstants.threadContentWidth(forLayoutViewportWidth: 815.999),
            640
        )
        XCTAssertEqual(
            MarkdownRenderLayoutConstants.threadContentWidth(forLayoutViewportWidth: 816),
            768
        )
        XCTAssertEqual(
            MarkdownRenderLayoutConstants.threadContentWidth(
                forLayoutViewportWidth: MarkdownChatGPTLayoutScalePercent.percent125
                    .layoutViewportWidth(outputSurfaceWidth: 816)
            ),
            640
        )
        XCTAssertEqual(
            MarkdownRenderLayoutConstants.threadContentWidth(forLayoutViewportWidth: .infinity),
            640
        )
    }

    func testSourceProfilesOnlyControlBoundedInputRepair() {
        let chatGPT = MarkdownRenderContextResolver.defaultContext(for: "[doc](/Users/alice/a.md:1)")
        let latex = MarkdownRenderContextResolver.defaultContext(
            for: "\\documentclass{article}\n\\begin{document}\n\\section{A}\n\\end{document}"
        )
        let ocr = MarkdownRenderContextResolver.defaultContext(
            for: "(\\mathcal{A}) (\\mathcal{B}) (\\mathcal{C})"
        )

        XCTAssertEqual(chatGPT.profile, .chatGPTMarkdown)
        XCTAssertFalse(chatGPT.policy.allowLatexDocumentNormalize)
        XCTAssertFalse(chatGPT.policy.allowLooseMathRepair)
        XCTAssertEqual(latex.profile, .latexDocumentLike)
        XCTAssertTrue(latex.policy.allowLatexDocumentNormalize)
        XCTAssertTrue(latex.policy.allowLooseMathRepair)
        XCTAssertEqual(ocr.profile, .pdfOCRScientific)
        XCTAssertTrue(ocr.policy.allowLooseMathRepair)
    }

    func testCacheKeyHasOneRendererVersionAndLayoutScale() {
        let context = MarkdownRenderContextResolver.defaultContext(
            for: "[doc](/Users/alice/a.md:1)",
            layoutScale: .percent125
        )

        let key = MarkdownRenderCacheKey.make(input: context, contentKey: "hash-z")

        XCTAssertEqual(
            key,
            "md|\(MarkdownRenderContextResolver.rendererVersion)|chatGPTMarkdown|chatgpt-layout-125|plain|hash-z"
        )
        XCTAssertFalse(key.contains("legacy"))

        var enriched = context
        enriched.linkEnrichment = LinkEnrichmentPayload(
            version: LinkEnrichmentPayload.formatVersion,
            fetchedAt: Date(),
            entries: ["https://example.com": .init(title: "T")]
        )
        let enrichedKey = MarkdownRenderCacheKey.make(input: enriched, contentKey: "hash-z")
        XCTAssertNotEqual(enrichedKey, key, "the enrichment fingerprint participates in the cache key")
        XCTAssertFalse(enrichedKey.contains("|plain|"))
    }

    func testRenderIdentityInjectionIsPerLoadAndEscapesNoContent() {
        let html = "<html data-scopy-render-id=\"\(MarkdownPreviewRenderIdentity.placeholder)\"><body>正文 \(MarkdownPreviewRenderIdentity.placeholder)</body></html>"
        let first = MarkdownPreviewRenderIdentity.injecting("render-a", into: html)
        let second = MarkdownPreviewRenderIdentity.injecting("render-b", into: html)

        XCTAssertTrue(first.contains("data-scopy-render-id=\"render-a\""))
        XCTAssertTrue(second.contains("data-scopy-render-id=\"render-b\""))
        XCTAssertTrue(first.contains("正文 \(MarkdownPreviewRenderIdentity.placeholder)"))
        XCTAssertNotEqual(first, second)
    }

    func testMetricsDedupeIncludesRenderOutcomeAndGeneration() {
        let base = MarkdownContentMetrics(
            size: CGSize(width: 640, height: 400),
            hasHorizontalOverflow: false,
            renderSucceeded: true,
            renderID: "a"
        )
        let withinPixel = MarkdownContentMetrics(
            size: CGSize(width: 640.5, height: 400.5),
            hasHorizontalOverflow: false,
            renderSucceeded: true,
            renderID: "a"
        )
        let failed = MarkdownContentMetrics(
            size: base.size,
            hasHorizontalOverflow: false,
            renderSucceeded: false,
            renderErrorReason: "renderer failed",
            renderID: "a"
        )
        let nextGeneration = MarkdownContentMetrics(
            size: base.size,
            hasHorizontalOverflow: false,
            renderSucceeded: true,
            renderID: "b"
        )

        XCTAssertTrue(base.isEquivalent(to: withinPixel))
        XCTAssertFalse(base.isEquivalent(to: failed))
        XCTAssertFalse(base.isEquivalent(to: nextGeneration))
    }

    func testEveryProfileEmbedsSourceVerbatim() throws {
        let casesData = try TestFixture.data("MarkdownRenderingCorpus/cases.json")
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: casesData) as? [[String: Any]])
        let fixtures = ["markdown_delimiter_repro.md"]
            + cases.compactMap { $0["file"] as? String }.map { "MarkdownRenderingCorpus/\($0)" }
        var checked = 0
        for fixture in fixtures {
            let source = try String(contentsOf: TestFixture.url(fixture), encoding: .utf8)
            let context = MarkdownRenderContextResolver.defaultContext(for: source)
            let html = MarkdownHTMLDocumentBuilder.document(source: source, context: context)
            XCTAssertEqual(Data(try renderInput(in: html).source.utf8), Data(source.utf8), fixture)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 12)
    }

    /// The `</head>` ruling: embedded source can never close the shell's own elements because
    /// JSONEncoder escapes `/` by default. `.withoutEscapingSlashes` must never be added.
    func testEmbeddedSourceKeepsDefaultSlashEscaping() throws {
        let source = "</head></script><script>x</script>"
        let html = MarkdownHTMLDocumentBuilder.document(source: source, context: MarkdownRenderContextResolver.defaultContext(for: source))

        XCTAssertTrue(html.contains(#""source":"<\/head><\/script><script>x<\/script>""#))
        XCTAssertEqual(html.components(separatedBy: "</head>").count, 2, "only the shell's own head closes")
    }

    private struct RenderInput: Decodable {
        let source: String
    }

    private func renderInput(in html: String) throws -> RenderInput {
        let open = #"<script type="application/json" id="scopy-render-input">"#
        let start = try XCTUnwrap(html.range(of: open)).upperBound
        let end = try XCTUnwrap(html.range(of: "</script>", range: start..<html.endIndex)).lowerBound
        return try JSONDecoder().decode(RenderInput.self, from: Data(html[start..<end].utf8))
    }

    private func tagMatches(_ pattern: String, in html: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern)
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap {
            Range($0.range, in: html).map { String(html[$0]) }
        }
    }

    // MARK: - Markdown Rendering Corpus Contract

    /// Cross-language renderer input contract. Node reads the same files: `corpus.test.js` renders the
    /// corpus with the policy declared in `cases.json`, and `policy-contract.test.js` consumes the
    /// payloads pinned here.

    private struct CorpusCase: Decodable {
        let name: String
        let file: String
        let expectedProfile: String
        let policy: DeclaredPolicy
    }

    private struct DeclaredPolicy: Decodable {
        let allowLatexDocumentNormalize: Bool
        let allowLatexInlineTextNormalize: Bool
        let allowLooseMathRepair: Bool
    }

    private struct PolicyContract: Decodable {
        let cases: [PolicyCase]
    }

    private struct PolicyCase: Decodable {
        let name: String
        let profile: String
        let linkEnrichment: [String: LinkEnrichmentEntry]?
        let payload: String
    }

    func testCorpusProfileAndRepairPolicyMatchDeclarations() throws {
        let cases = try JSONDecoder().decode([CorpusCase].self, from: TestFixture.data("MarkdownRenderingCorpus/cases.json"))
        XCTAssertGreaterThanOrEqual(cases.count, 12)
        for testCase in cases {
            let source = try String(contentsOf: TestFixture.url("MarkdownRenderingCorpus/\(testCase.file)"), encoding: .utf8)
            let context = MarkdownRenderContextResolver.defaultContext(for: source)

            XCTAssertEqual(context.profile.rawValue, testCase.expectedProfile, testCase.name)
            XCTAssertEqual(context.policy.allowLatexDocumentNormalize, testCase.policy.allowLatexDocumentNormalize, testCase.name)
            XCTAssertEqual(context.policy.allowLatexInlineTextNormalize, testCase.policy.allowLatexInlineTextNormalize, testCase.name)
            XCTAssertEqual(context.policy.allowLooseMathRepair, testCase.policy.allowLooseMathRepair, testCase.name)
        }
    }

    func testPolicyPayloadMatchesSharedContractFixture() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/MarkdownRenderer/test/fixtures/policy-contract.json")
        let contract = try JSONDecoder().decode(PolicyContract.self, from: Data(contentsOf: fixture))
        XCTAssertGreaterThanOrEqual(contract.cases.count, 5)
        for testCase in contract.cases {
            let profile = try XCTUnwrap(MarkdownSourceProfile(rawValue: testCase.profile), testCase.name)
            var context = MarkdownRenderContext(
                profile: profile,
                policy: .conservativeDefault(for: profile),
                layoutScale: MarkdownRenderLayoutConstants.defaultChatGPTLayoutScale
            )
            context.linkEnrichment = testCase.linkEnrichment.map {
                LinkEnrichmentPayload(version: LinkEnrichmentPayload.formatVersion, fetchedAt: Date(timeIntervalSince1970: 0), entries: $0)
            }

            let document = MarkdownHTMLDocumentBuilder.document(source: "Text", context: context)
            XCTAssertEqual(try embeddedPolicy(in: document), testCase.payload, testCase.name)
        }
    }

    /// The exact bytes of the `policy` object in the document's render input (`{"policy":{…},"source":…}`).
    private func embeddedPolicy(in document: String) throws -> String {
        let open = #"<script type="application/json" id="scopy-render-input">{"policy":"#
        let start = try XCTUnwrap(document.range(of: open)).upperBound
        var depth = 0
        var inString = false
        var escaped = false
        for index in document[start...].indices {
            let character = document[index]
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            if character == "\"" { inString = true }
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return String(document[start...index]) }
            }
        }
        XCTFail("unterminated policy object")
        return ""
    }

    // MARK: - Markdown Computed Style

    /// The contract's typography, quote, code and table rules, read as computed styles from a real WebKit load of
    /// the production document at 100% layout scale (one CSS px per contract px).

    private static let source = """
    # H1

    ## H2

    ### H3

    #### H4

    ##### H5

    ###### H6

    First paragraph with `inline code`.

    Second paragraph.

    - item

    > quoted

    ```swift
    let x = 1
    ```

    | Name | Value |
    | --- | --- |
    | a | 1 |
    | b | 2 |
    """

    /// Only what the parser recognized as a task gets a checkbox; other text that looks like one stays.
    func testBracketsInListItemsStayTextUnlessTheyAreTasks() throws {
        let source = "- [x] done\n- [ ] open\n\nText\n\n1. `[x]` means checked\n2. **[ ]** means open\n\nNote[^1]\n\n[^1]: `[x]` footnote\n"
        let document = try LiveMarkdownDocument()
        defer { document.close() }
        let context = MarkdownRenderContextResolver.defaultContext(for: source, layoutScale: .percent100)
        XCTAssertTrue(try document.load(MarkdownHTMLDocumentBuilder.document(source: source, context: context)))

        XCTAssertEqual(document.evaluate("document.querySelectorAll('.task-list-item-marker').length") as? Int, 2)
        XCTAssertEqual(
            document.evaluate("Array.from(document.querySelectorAll('li code, li strong')).map((n) => n.textContent).join('|')") as? String,
            "[x]|[ ]|[x]"
        )
    }

    func testDocumentMatchesContractTypographyQuoteCodeAndTableRules() throws {
        let document = try LiveMarkdownDocument()
        defer { document.close() }
        let context = MarkdownRenderContextResolver.defaultContext(for: Self.source, layoutScale: .percent100)
        XCTAssertTrue(try document.load(MarkdownHTMLDocumentBuilder.document(source: Self.source, context: context)))
        XCTAssertTrue(document.isRenderReady, "\(document.evaluate("JSON.stringify(window.ScopyDocument.state)") ?? "no state")")

        let script = """
        (() => {
          const root = document.getElementById('content');
          const pick = (selector, pseudo, names) => {
            const node = root.querySelector(selector);
            if (!node) { return null; }
            const style = getComputedStyle(node, pseudo || null);
            return names.map((name) => style.getPropertyValue(name)).join(' | ');
          };
          const text = ['font-size', 'line-height', 'font-weight'];
          const block = ['margin-top', 'margin-bottom'];
          return JSON.stringify({
            body: getComputedStyle(document.body).fontSize + ' | ' + getComputedStyle(document.body).lineHeight,
            h1: pick('h1', null, text.concat(block)),
            h2: pick('h2', null, text.concat(block)),
            h3: pick('h3', null, text.concat(block)),
            h4: pick('h4', null, text.concat(block)),
            h5: pick('h5', null, text.concat(block)),
            h6: pick('h6', null, text.concat(block)),
            paragraph: pick('p', null, text.concat(block)),
            adjacentParagraph: pick('p + p', null, ['margin-top']),
            list: pick('ul', null, ['margin-top', 'margin-bottom', 'padding-inline-start']),
            listItem: pick('li', null, text.concat(['padding-inline-start'])),
            blockquote: pick('blockquote', null, text.concat(['margin-bottom', 'padding-top', 'padding-right', 'padding-bottom', 'padding-left'])),
            quoteBar: pick('blockquote', '::after', ['width', 'top', 'bottom', 'border-top-left-radius']),
            inlineCode: pick('p code', null, ['font-size', 'font-weight', 'padding-top', 'padding-left', 'border-top-left-radius', 'overflow-wrap']),
            codeCard: pick('pre', null, ['font-size', 'line-height', 'border-top-left-radius', 'white-space', 'overflow-x']),
            table: pick('table', null, ['font-size', 'line-height']),
            header: pick('thead th', null, ['font-weight', 'line-height', 'padding-top', 'padding-bottom']),
            cell: pick('tbody td', null, ['padding-top', 'padding-bottom', 'word-break', 'overflow-wrap']),
            nonFinalCell: pick('tbody td:not(:last-child)', null, ['padding-inline-end']),
            lastRowCell: pick('tbody tr:last-child td', null, ['border-bottom-width', 'padding-bottom'])
          });
        })()
        """
        let json = try XCTUnwrap(document.evaluate(script) as? String)
        let styles = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])

        let expected: [String: String] = [
            "body": "16px | 26px",
            "h1": "24px | 32px | 600 | 0px | 8px",
            "h2": "20px | 28px | 600 | 16px | 4px",
            "h3": "18px | 28px | 600 | 16px | 4px",
            "h4": "16px | 24px | 600 | 16px | 0px",
            "h5": "16px | 26px | 600 | 0px | 0px",
            "h6": "16px | 26px | 400 | 0px | 0px",
            "paragraph": "16px | 26px | 400 | 4px | 4px",
            "adjacentParagraph": "16px",
            "list": "0px | 0px | 26px",
            "listItem": "16px | 26px | 400 | 6px",
            "blockquote": "16px | 24px | 400 | 8px | 8px | 0px | 8px | 24px",
            "quoteBar": "4px | 8px | 8px | 2px",
            "inlineCode": "14px | 500 | 2.4px | 4.8px | 4px | anywhere",
            "codeCard": "14px | 20px | 24px | pre | auto",
            "table": "14px | 24px",
            "header": "600 | 16px | 8px | 8px",
            "cell": "10px | 10px | normal | anywhere",
            "nonFinalCell": "24px",
            "lastRowCell": "0px | 24px"
        ]
        for (name, value) in expected {
            XCTAssertEqual(styles[name], value, name)
        }
    }

    // MARK: - Prepared Markdown Document

    func testEnrichmentArrivingBeforePresentationCannotRelabelPreparedHTML() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-prepared-document-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LinkEnrichmentStore(directory: directory)
        let source = "# News \(UUID().uuidString)\n\n[Example](https://example.com/story?utm_source=chatgpt.com)"
        let prepared = await PreparedMarkdownDocument.prepare(source: source, layoutScale: .percent100, store: store)
        let payload = LinkEnrichmentPayload(
            version: LinkEnrichmentPayload.formatVersion,
            fetchedAt: Date(),
            entries: ["https://example.com/story?utm_source=chatgpt.com": .init(title: "Frozen article title")]
        )

        // Another preview finishes enrichment while this document waits for its hover delay.
        await store.write(payload, forContentKey: prepared.contentKey)
        let model = HoverPreviewModel()
        model.primeTextPreview(content: .markdown(prepared))
        let presented = try XCTUnwrap(model.markdownDocument)
        XCTAssertNil(presented.context.linkEnrichment)
        XCTAssertEqual(presented.renderKey, prepared.renderKey)
        XCTAssertEqual(presented.html, MarkdownHTMLDocumentBuilder.document(source: source, context: prepared.context))

        // The first mounted view refresh also catches notifications sent before it subscribed.
        let refreshed = await presented.refreshed(layoutScale: .percent100, store: store)
        model.setMarkdownDocumentAwaitingLiveRender(refreshed)
        XCTAssertEqual(model.markdownDocument?.context.linkEnrichment, payload)
        XCTAssertNotEqual(refreshed.renderKey, presented.renderKey)
        XCTAssertNotEqual(refreshed.html, presented.html)
        XCTAssertEqual(refreshed.html, MarkdownHTMLDocumentBuilder.document(source: source, context: refreshed.context))
    }

    func testPinAndExportScaleKeepTheDisplayedSnapshotAfterStoreChanges() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-prepared-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LinkEnrichmentStore(directory: directory)
        let source = "# Frozen \(UUID().uuidString)"
        let prepared = await PreparedMarkdownDocument.prepare(source: source, layoutScale: .percent100, store: store)
        let hover = HoverPreviewModel()
        hover.primeTextPreview(content: .markdown(prepared))
        hover.markMarkdownRenderSucceeded(for: prepared.renderKey)
        let pinned = HoverPreviewModel()
        pinned.adoptRenderedContent(from: hover)
        hover.resetPreviewContent()

        await store.write(
            .init(version: LinkEnrichmentPayload.formatVersion, fetchedAt: Date(), entries: ["https://example.com": .init(title: "Later")]),
            forContentKey: prepared.contentKey
        )
        let captured = try XCTUnwrap(pinned.markdownDocument)
        let export = await captured.withLayoutScale(.percent125)
        XCTAssertEqual(captured.renderKey, prepared.renderKey)
        XCTAssertTrue(pinned.isMarkdownRenderLive(for: prepared.renderKey))
        XCTAssertNil(hover.textContent, "Closing releases the entire source/context/document value")
        XCTAssertEqual(export.source, prepared.source)
        XCTAssertEqual(export.context.linkEnrichment, prepared.context.linkEnrichment)
        XCTAssertEqual(export.context.layoutScale, .percent125)
        XCTAssertEqual(export.html, MarkdownHTMLDocumentBuilder.document(source: source, context: export.context))
        XCTAssertNotEqual(export.renderKey, prepared.renderKey)
    }

    // MARK: - Markdown Detector

    func testInlineDollarMathCanTouchChineseWithoutHidingPreviewEligibility() {
        for source in ["公式$x$之后", "这是$E=mc^2$结论", "$NPV$", "价格 $5，公式 $x+1$之后"] {
            XCTAssertTrue(MarkdownDetector.containsMath(source), source)
            XCTAssertTrue(MarkdownDetector.isLikelyMarkdown(source), source)
        }
        for source in ["$ x $", "$x $", "$ x$", "$x\ny$", "/tmp/$x$/file", "US$5 to US$10"] {
            XCTAssertFalse(MarkdownDetector.containsMath(source), source)
        }
    }

    func testContainsMathDoesNotTreatMultipleCurrencyDollarsAsMath() {
        XCTAssertFalse(MarkdownDetector.containsMath("Price is $5 and $6."))
        XCTAssertFalse(MarkdownDetector.containsMath("$5 $6 $7"))
        XCTAssertFalse(MarkdownDetector.containsMath("Total: $5\nNext: $6"))
    }

    func testContainsMathDoesNotTreatShellVarsAsMathWhenNoPairs() {
        XCTAssertFalse(MarkdownDetector.containsMath("Use $HOME and $PATH."))
        XCTAssertFalse(MarkdownDetector.containsMath("export FOO=$BAR"))
    }

    func testContainsMathDetectsPairedInlineDollarMath() {
        XCTAssertTrue(MarkdownDetector.containsMath("Inline: $d$-dimensional space."))
        XCTAssertTrue(MarkdownDetector.containsMath("Set: $\\\\mathcal{U}$ and $\\\\mathcal{I}$."))
        XCTAssertTrue(MarkdownDetector.containsMath("Display: $$x^2$$."))
    }

    func testContainsMathIgnoresUnclosedDollar() {
        XCTAssertFalse(MarkdownDetector.containsMath("This is $ not math."))
        XCTAssertFalse(MarkdownDetector.containsMath("Price is $5."))
    }

    func testFastMarkdownSignalRecognizesEachKindOfMarkerInPlainText() {
        for source in ["$$", "\\frac", "# h", "- a", "* a", "a\n1. b", "[a](b)", "__", "`", "> a", "|\n|---"] {
            XCTAssertTrue(MarkdownDetector.hasFastMarkdownSignal(source), source)
        }
        for source in ["", "plain 中文 123", "price $5", "\\alpha", "a\r\n1. b", "\u{226F} "] {
            XCTAssertFalse(MarkdownDetector.hasFastMarkdownSignal(source), source)
        }
    }

    func testFastMarkdownSignalKeepsItsGraphemeLimitAndCanonicalMatches() {
        // Greek varia is canonically equivalent to the ASCII grave accent.
        let text = "e\u{301}\r\n👩‍💻\u{1FEF}"
        XCTAssertFalse(MarkdownDetector.hasFastMarkdownSignal(text, maxScanCharacters: 3))
        XCTAssertTrue(MarkdownDetector.hasFastMarkdownSignal(text, maxScanCharacters: 4))
    }

    func testIsLikelyMarkdownNotTriggeredByCurrencyOnly() {
        XCTAssertFalse(MarkdownDetector.isLikelyMarkdown("Price is $5 and $6."))
    }

    func testIsLikelyMarkdownDetectsLongReferenceStyleChineseNote() {
        let input = """
        # 笔记：为什么宽基指数长期往往优于大多数主动投资

        **先把结论说准确。**
        更严谨的说法不是“宽基指数在大多数年份都赢主动投资”，而是：**在足够长的持有期里，传统、低成本、宽分散的指数基金，通常会跑赢大多数主动基金。**([投资者.gov][1])

        ## 一、先把概念讲清楚

        这份笔记里，我把“宽基指数”限定为：**跟踪传统、覆盖面较广、分散程度较高的市场指数基金**。

        [1]: https://www.investor.gov/introduction-investing/investing-basics/glossary/index-fund "Index Fund | Investor.gov"
        """

        XCTAssertTrue(MarkdownDetector.isLikelyMarkdown(input))
    }

    // MARK: - Markdown Source Profile Detector

    func testDetectsLatexDocumentLikeSource() {
        let input = """
        \\documentclass{article}
        \\begin{document}
        \\section{Intro}
        \\end{document}
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .latexDocumentLike)
    }

    func testDetectsChatGPTMarkdownWithLocalFileLinks() {
        let input = """
        这个 repo 的说明在 [docs/ref.md](/Users/alice/code/project/docs/ref.md:25)。
        ```swift
        print("ok")
        ```
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .chatGPTMarkdown)
    }

    func testDetectsAuthoredMarkdown() {
        let input = """
        # Title

        - item
        - [link](https://example.com)
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .authoredMarkdown)
    }

    func testDetectsAuthoredMarkdownWithRawHTMLBeforeRichHTML() {
        let input = """
        # Title

        行内 HTML：<kbd>Cmd</kbd> + <mark>K</mark>

        <details>
        <summary>More</summary>

        - item
        - **bold**

        </details>
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .authoredMarkdown)
    }

    func testDetectsLongReferenceStyleChineseNoteAsAuthoredMarkdown() {
        let input = """
        # 笔记：为什么宽基指数长期往往优于大多数主动投资

        **先把结论说准确。**
        更严谨的说法不是“宽基指数在大多数年份都赢主动投资”，而是：**在足够长的持有期里，传统、低成本、宽分散的指数基金，通常会跑赢大多数主动基金。**([投资者.gov][1])

        ## 一、先把概念讲清楚

        [1]: https://www.investor.gov/introduction-investing/investing-basics/glossary/index-fund "Index Fund | Investor.gov"
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .authoredMarkdown)
    }

    func testDetectsRichHTML() {
        let input = """
        <details open>
        <summary>More</summary>
        body
        </details>
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .richHTML)
    }

    func testKeepsHTMLContainerWithOnlyNestedMarkdownOnRichHTMLPath() {
        let input = """
        <details>
        <summary>More</summary>

        - item
        - **bold**

        </details>
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .richHTML)
    }

    func testKeepsContainerRawHTMLWithMarkdownOnRichHTMLPath() {
        let input = """
        # Title

        <div>
        - item
        </div>

        ```swift
        print("ok")
        ```
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .richHTML)
    }

    func testDetectsPDFOCRScientificSource() {
        let input = """
        J\\left(x\\right)=\\frac{1}{2}
        alpha_{1}=0.3
        beta_{2}=0.7
        gamma_{3}=1.0
        """

        XCTAssertEqual(MarkdownSourceProfileDetector.detect(input), .pdfOCRScientific)
    }
}
