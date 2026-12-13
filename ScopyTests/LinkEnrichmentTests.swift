import Dispatch
import Foundation
import XCTest
@testable import Scopy
@testable import ScopyKit

final class LinkEnrichmentTests: XCTestCase {
    func testAssistantContentGateRecognizesChatGPTCodexAndCitationShapes() {
        XCTAssertTrue(LinkEnrichmentEligibility.isAssistantContent(
            "看这里。\n\n- [OpenAI](https://openai.com/index/a/?utm_source=chatgpt.com)\n"
        ), "ChatGPT copy rewrites links with utm_source=chatgpt.com")
        XCTAssertTrue(LinkEnrichmentEligibility.isAssistantContent(
            "# Plan\n\nSee [render.js](/Users/hh/code/render.js:12) for details."
        ), "Codex output uses absolute local file destinations")
        XCTAssertTrue(LinkEnrichmentEligibility.isAssistantContent(
            "# 今日要闻\n\n结论如上。([AP News][1])\n\n[1]: https://apnews.com/article/x\n"
        ), "assistant markdown with reference citations and headings")
        XCTAssertFalse(LinkEnrichmentEligibility.isAssistantContent(
            "随手记的一段话，带一个链接 https://example.com 而已。"
        ))
        XCTAssertFalse(LinkEnrichmentEligibility.isAssistantContent(
            "- [OpenAI](https://openai.com/index/a/)\n- [OpenAI](https://openai.com/index/b/)\n"
        ), "bare link lists without any assistant signal stay ineligible")
    }

    func testCandidateURLExtractionMatchesOnlyBareLinkLines() {
        let markdown = """
        # 新闻

        - [OpenAI](https://openai.com/index/a/?utm_source=chatgpt.com)
        - [OpenAI](https://openai.com/index/b/?utm_source=chatgpt.com)

        [Solo article](https://example.com/story)

        正文里的 [inline link](https://example.com/inline) 不算。
        - [Video](https://www.youtube.com/watch?v=abc) 已有视频卡，不抓取。
        """
        let urls = LinkEnrichmentEligibility.candidateURLs(in: markdown)
        XCTAssertEqual(urls, [
            "https://openai.com/index/a/?utm_source=chatgpt.com",
            "https://openai.com/index/b/?utm_source=chatgpt.com",
            "https://example.com/story"
        ])
    }

    func testCandidateURLsUnescapeMarkdownPunctuationSoFetchedAndParsedURLsMatch() {
        let markdown = """
        # 图

        - [Image](https://images.example.com/a.png?fm=webp\\&q=90\\&w=3840&utm_source=chatgpt.com)
        - [Image](https://images.example.com/b.png?fm=webp\\&q=90&utm_source=chatgpt.com)
        """
        XCTAssertEqual(LinkEnrichmentEligibility.candidateURLs(in: markdown), [
            "https://images.example.com/a.png?fm=webp&q=90&w=3840&utm_source=chatgpt.com",
            "https://images.example.com/b.png?fm=webp&q=90&utm_source=chatgpt.com"
        ], "backslash-escaped ampersands must unescape to match the parsed AST URL")
    }

    func testAssistantGateStaysLinearOnUnclosedBracketRuns() {
        let unclosedLines = String(repeating: "[unclosed reference label\n", count: 3_000)
        let unclosedGroups = String(repeating: "([a", count: 26_000)
        for sample in [unclosedLines, unclosedGroups] {
            let start = Date()
            XCTAssertFalse(LinkEnrichmentEligibility.isAssistantContent(sample))
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
        }
    }

    func testCandidateURLsSkipFencedCodeBlocks() {
        let markdown = """
        # News

        ```markdown
        - [Fenced](https://example.com/fenced?utm_source=chatgpt.com)
        ``` an info string means this line cannot close the fence
        - [Still fenced](https://example.com/still-fenced)
        ````
        - [Real](https://example.com/real?utm_source=chatgpt.com)
           ~~~~
        [Tilde fenced](https://example.com/tilde)
        ~~~
        [Short closer stays fenced](https://example.com/short)
        ~~~~
        [After](https://example.com/after)
        """
        XCTAssertEqual(LinkEnrichmentEligibility.candidateURLs(in: markdown), [
            "https://example.com/real?utm_source=chatgpt.com",
            "https://example.com/after"
        ])
    }

    func testPayloadFingerprintIsOrderIndependentAndContentSensitive() {
        let a = LinkEnrichmentPayload(
            version: 1, fetchedAt: Date(timeIntervalSince1970: 0),
            entries: ["u1": .init(title: "A"), "u2": .init(title: "B")]
        )
        let b = LinkEnrichmentPayload(
            version: 1, fetchedAt: Date(timeIntervalSince1970: 999),
            entries: ["u2": .init(title: "B"), "u1": .init(title: "A")]
        )
        var c = a
        c.entries["u1"] = .init(title: "Changed")
        XCTAssertEqual(a.fingerprint, b.fingerprint)
        XCTAssertNotEqual(a.fingerprint, c.fingerprint)
    }

    func testStoreRoundTripAndMissReturnsNil() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-enrichment-tests-\(UUID().uuidString)")
        let store = LinkEnrichmentStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missing = await store.payload(forContentKey: "missing")
        XCTAssertNil(missing)
        let payload = LinkEnrichmentPayload(
            version: LinkEnrichmentPayload.formatVersion,
            fetchedAt: Date(),
            entries: ["https://example.com": .init(title: "Example", source: "example.com")]
        )
        await store.write(payload, forContentKey: "key1")
        let cached = await store.payload(forContentKey: "key1")
        XCTAssertEqual(cached, payload)

        let fresh = LinkEnrichmentStore(directory: directory)
        let reloaded = await fresh.payload(forContentKey: "key1")
        XCTAssertEqual(reloaded, payload)
    }

    func testStoreMemoryCacheStaysWithinDiskEntryLimit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-enrichment-memory-tests-\(UUID().uuidString)")
        let store = LinkEnrichmentStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0...LinkEnrichmentStore.maximumEntries {
            await store.write(
                LinkEnrichmentPayload(
                    version: LinkEnrichmentPayload.formatVersion,
                    fetchedAt: Date(),
                    entries: ["https://example.com/\(index)": .init(title: "Entry \(index)")]
                ),
                forContentKey: "key-\(index)"
            )
        }

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).count,
            LinkEnrichmentStore.maximumEntries
        )
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("key-0.json"))
        let evicted = await store.payload(forContentKey: "key-0")
        XCTAssertNil(
            evicted,
            "the oldest memory entry must be evicted when the shared 500-entry limit is exceeded"
        )
    }

    func testURLValidationRejectsNumericIPv4BypassAndPrivateDNSAnswers() {
        let numericFetcher = makeFetcher { _ in ["93.184.216.34"] }
        XCTAssertFalse(numericFetcher.isSafePublicURL("http://2130706433/secret"))
        XCTAssertFalse(numericFetcher.isSafePublicURL("http://198.18.0.6/secret"))
        XCTAssertFalse(numericFetcher.isSafePublicURL("https://198.19.255.254/secret"))

        let privateFetcher = makeFetcher { host in
            host == "private.example" ? ["192.168.1.20"] : ["93.184.216.34"]
        }
        XCTAssertFalse(privateFetcher.isSafePublicURL("https://private.example/secret"))

        let mixedFetcher = makeFetcher { _ in ["93.184.216.34", "192.168.1.20"] }
        XCTAssertFalse(mixedFetcher.isSafePublicURL("https://mixed.example/secret"))

        let unresolvedFetcher = makeFetcher { _ in nil }
        XCTAssertFalse(unresolvedFetcher.isSafePublicURL("https://unresolved.example/secret"))
        XCTAssertTrue(numericFetcher.isSafePublicURL("https://public.example/article"))

        let fakeIPFetcher = makeFetcher { _ in ["198.18.0.6"] }
        XCTAssertTrue(fakeIPFetcher.isSafePublicURL("http://public.example/article"))
        XCTAssertTrue(fakeIPFetcher.isSafePublicURL("https://public.example/article"))

        let fakeIPAndPrivateFetcher = makeFetcher { _ in ["198.18.0.6", "192.168.1.20"] }
        XCTAssertFalse(fakeIPAndPrivateFetcher.isSafePublicURL("https://mixed.example/secret"))

        let fakeIPAndPublicFetcher = makeFetcher { _ in ["198.18.0.6", "93.184.216.34"] }
        XCTAssertTrue(fakeIPAndPublicFetcher.isSafePublicURL("https://mixed.example/article"))
    }

    func testURLValidationRejectsTrailingDotLocalNamesAndTunneledIPv6Answers() {
        let publicFetcher = makeFetcher { _ in ["93.184.216.34"] }
        for url in [
            "http://localhost./secret",
            "http://LOCALHOST../secret",
            "http://router.local./admin",
            "http://printer.localhost./"
        ] {
            XCTAssertFalse(publicFetcher.isSafePublicURL(url), url)
        }
        XCTAssertTrue(publicFetcher.isSafePublicURL("https://example.com./article"))

        for answer in [
            "2002:c0a8:0101::1",
            "2001:0:4136:e378:8000:63bf:3fff:fdd2",
            "64:ff9b::c0a8:0101",
            "2001:db8::1",
            "fe80::1"
        ] {
            XCTAssertFalse(makeFetcher { _ in [answer] }.isSafePublicURL("https://tunnel.example/"), answer)
        }
        XCTAssertTrue(makeFetcher { _ in ["2606:4700::6810:84e5"] }.isSafePublicURL("https://public.example/"))
    }

    func testConnectedRemoteAddressMustBePublicUnlessItIsAProxy() {
        for address in ["127.0.0.1", "10.0.0.8", "192.168.1.20", "::1", "fe80::1%en0", "2002:c0a8:0101::1"] {
            XCTAssertFalse(LinkEnrichmentFetcher.isAllowedRemoteAddress(address, isProxyConnection: false), address)
        }
        XCTAssertTrue(LinkEnrichmentFetcher.isAllowedRemoteAddress("93.184.216.34", isProxyConnection: false))
        XCTAssertTrue(LinkEnrichmentFetcher.isAllowedRemoteAddress("198.18.0.6", isProxyConnection: false),
                      "named hosts may resolve to the local Fake-IP range")
        XCTAssertTrue(LinkEnrichmentFetcher.isAllowedRemoteAddress("127.0.0.1", isProxyConnection: true),
                      "a local HTTP proxy's address says nothing about the origin")
        XCTAssertTrue(LinkEnrichmentFetcher.isAllowedRemoteAddress(nil, isProxyConnection: false))
    }

    func testMetadataParsingStaysLinearOnUnterminatedTags() async {
        let metaPadding = String(repeating: "<meta ", count: 80_000)
        let titlePadding = String(repeating: "<title ", count: 70_000)
        LinkEnrichmentURLProtocolStub.state.configure(.html([
            "/meta": metaPadding + "<meta content='Linear &#X41;rticle' PROPERTY=\"OG:TITLE\">",
            "/title": titlePadding + "<title>Plain title</title>"
        ]))
        let fetcher = makeFetcher { _ in ["93.184.216.34"] }

        let start = Date()
        let entries = await fetcher.enrich(urls: ["https://public.example/meta", "https://public.example/title"])

        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(entries["https://public.example/meta"]?.title, "Linear Article")
        XCTAssertEqual(entries["https://public.example/title"]?.title, "Plain title")
    }

    func testRedirectHookRejectsPrivatelyResolvedTarget() {
        let fetcher = makeFetcher { host in
            host == "private.example" ? ["192.168.1.20"] : ["93.184.216.34"]
        }

        XCTAssertFalse(fetcher.isSafeRedirectURL("http://private.example/secret"))
        XCTAssertTrue(fetcher.isSafeRedirectURL("https://public.example/article"))

        let fakeIPFetcher = makeFetcher { _ in ["198.18.0.6"] }
        XCTAssertTrue(fakeIPFetcher.isSafeRedirectURL("https://public.example/article"))
        XCTAssertFalse(fakeIPFetcher.isSafeRedirectURL("https://198.18.0.6/secret"))
    }

    func testHTMLLimitCancelsTransferBeforeAllChunksArrive() async {
        let stopped = expectation(description: "oversized transfer cancelled")
        let totalChunks = 12
        LinkEnrichmentURLProtocolStub.state.configure(
            .oversized(totalChunks: totalChunks, chunkSize: 64 * 1_024),
            stopped: stopped
        )
        let fetcher = makeFetcher { _ in ["93.184.216.34"] }

        let entries = await fetcher.enrich(urls: ["https://public.example/oversized"])
        await fulfillment(of: [stopped], timeout: 2)

        XCTAssertTrue(entries.isEmpty)
        XCTAssertLessThan(LinkEnrichmentURLProtocolStub.state.chunksSent, totalChunks)
    }

    func testCancelledQueuedContentDoesNotStartNetworkOrFreezeEmptyPayload() async {
        let firstRequestStarted = expectation(description: "first request started")
        LinkEnrichmentURLProtocolStub.state.configure(.neverCompletes, started: firstRequestStarted)
        let fetcher = makeFetcher { _ in ["93.184.216.34"] }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-enrichment-cancel-tests-\(UUID().uuidString)")
        let store = LinkEnrichmentStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workPool = AsyncPermitPool(limit: 1, maxPending: 1)
        let coordinator = LinkEnrichmentCoordinator(
            store: store,
            fetcher: fetcher,
            workPool: workPool
        )
        let firstMarkdown = "# News\n\n- [One](https://public.example/one?utm_source=chatgpt.com)"
        let secondMarkdown = "# News\n\n- [Two](https://public.example/two?utm_source=chatgpt.com)"

        let first = Task { await coordinator.ensureEnrichment(markdown: firstMarkdown) }
        await fulfillment(of: [firstRequestStarted], timeout: 2)
        let second = Task { await coordinator.ensureEnrichment(markdown: secondMarkdown) }
        while await workPool.queuedWaiterCount() == 0 {
            await Task.yield()
        }
        second.cancel()
        await second.value

        XCTAssertEqual(LinkEnrichmentURLProtocolStub.state.requestedHosts, ["public.example"])
        let secondPayload = await store.payload(forContentKey: LinkEnrichmentContentKey.make(for: secondMarkdown))
        XCTAssertNil(secondPayload)

        first.cancel()
        await first.value
        let firstPayload = await store.payload(forContentKey: LinkEnrichmentContentKey.make(for: firstMarkdown))
        XCTAssertNil(firstPayload)
    }

    func testDecodeEntitiesHandlesNamedAndNumericForms() {
        XCTAssertEqual(
            LinkEnrichmentFetcher.decodeEntities("Apple&#8217;s &#x201C;M5&#x201D; &amp; beyond&nbsp;&#8212; a&#32;test"),
            "Apple\u{2019}s \u{201C}M5\u{201D} & beyond\u{00A0}\u{2014} a test"
        )
        XCTAssertEqual(
            LinkEnrichmentFetcher.decodeEntities("&lt;tag&gt; &quot;q&quot; &#39;a&#39; &#xh; &#; &#2000000000;"),
            "<tag> \"q\" 'a' &#xh; &#; &#2000000000;",
            "malformed or out-of-range references stay literal"
        )
        XCTAssertEqual(LinkEnrichmentFetcher.decodeEntities("&#X201C;Q&#X201d;"), "\u{201C}Q\u{201D}")
    }

    func testCancellingHoverKeepsThePinnedConsumerOnTheSameFetch() async throws {
        let started = expectation(description: "shared enrichment request started")
        LinkEnrichmentURLProtocolStub.state.configure(.deferredHTML, started: started)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-enrichment-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LinkEnrichmentStore(directory: directory)
        let coordinator = LinkEnrichmentCoordinator(
            store: store,
            fetcher: makeFetcher { _ in ["93.184.216.34"] },
            workPool: AsyncPermitPool(limit: 1, maxPending: 1)
        )
        let url = "https://public.example/shared?utm_source=chatgpt.com"
        let markdown = "# News\n\n- [One](\(url))"
        let contentKey = LinkEnrichmentContentKey.make(for: markdown)
        let hover = Task { await coordinator.ensureEnrichment(markdown: markdown) }
        await fulfillment(of: [started], timeout: 2)
        let pinned = Task { await coordinator.ensureEnrichment(markdown: markdown) }
        await waitForConsumers(2, coordinator: coordinator, contentKey: contentKey)

        hover.cancel()
        await waitForConsumers(1, coordinator: coordinator, contentKey: contentKey)
        LinkEnrichmentURLProtocolStub.state.completeDeferredHTML()
        await hover.value
        await pinned.value

        let payload = await store.payload(forContentKey: contentKey)
        XCTAssertEqual(try XCTUnwrap(payload).entries[url]?.title, "Shared article")
        XCTAssertEqual(LinkEnrichmentURLProtocolStub.state.requestedURLs.filter { $0 == url }.count, 1)
        let consumers = await coordinator.consumerCountForTesting(contentKey: contentKey)
        XCTAssertEqual(consumers, 0)
    }

    func testNewPreviewCanFetchAfterTheLastConsumerCancels() async throws {
        let started = expectation(description: "first enrichment request started")
        let completing = expectation(description: "URLSession delivered its terminal callback")
        let completionGate = DispatchSemaphore(value: 0)
        defer { completionGate.signal() }
        LinkEnrichmentURLProtocolStub.state.configure(.neverCompletes, started: started)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-enrichment-reopen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LinkEnrichmentStore(directory: directory)
        let pool = AsyncPermitPool(limit: 1, maxPending: 1)
        let fetcher = makeFetcher { _ in ["93.184.216.34"] }
        fetcher.setNextTaskCompletionGateForTesting {
            completing.fulfill()
            _ = completionGate.wait(timeout: .now() + 5)
        }
        let coordinator = LinkEnrichmentCoordinator(store: store, fetcher: fetcher, workPool: pool)
        let url = "https://public.example/reopen?utm_source=chatgpt.com"
        let markdown = "# News\n\n- [One](\(url))"
        let contentKey = LinkEnrichmentContentKey.make(for: markdown)
        let hover = Task { await coordinator.ensureEnrichment(markdown: markdown) }
        await fulfillment(of: [started], timeout: 2)
        hover.cancel()
        await fulfillment(of: [completing], timeout: 2)
        await waitForConsumers(0, coordinator: coordinator, contentKey: contentKey)
        let cancelledPayload = await store.payload(forContentKey: contentKey)
        XCTAssertNil(cancelledPayload)

        let restarted = expectation(description: "new preview starts its own enrichment request")
        LinkEnrichmentURLProtocolStub.state.configure(.deferredHTML, started: restarted)
        let pinned = Task { await coordinator.ensureEnrichment(markdown: markdown) }
        await waitForConsumers(1, coordinator: coordinator, contentKey: contentKey)
        let deadline = Date().addingTimeInterval(2)
        while await pool.queuedWaiterCount() == 0, Date() < deadline { await Task.yield() }
        let draining = await pool.snapshot()
        XCTAssertEqual(draining.activeCount, 1, "Cancellation retains the old permit until URLSession ends")
        XCTAssertEqual(draining.queuedCount, 1, "The new same-key flight waits for actual termination")

        completionGate.signal()
        await hover.value
        await fulfillment(of: [restarted], timeout: 2)
        await waitForConsumers(1, coordinator: coordinator, contentKey: contentKey)
        LinkEnrichmentURLProtocolStub.state.completeDeferredHTML()
        await pinned.value

        let payload = await store.payload(forContentKey: contentKey)
        XCTAssertEqual(try XCTUnwrap(payload).entries[url]?.title, "Shared article")
        let finished = await pool.snapshot()
        XCTAssertEqual(finished.activeCount, 0)
    }

    private func waitForConsumers(
        _ expected: Int,
        coordinator: LinkEnrichmentCoordinator,
        contentKey: String
    ) async {
        let deadline = Date().addingTimeInterval(2)
        while await coordinator.consumerCountForTesting(contentKey: contentKey) != expected,
              Date() < deadline {
            await Task.yield()
        }
        let actual = await coordinator.consumerCountForTesting(contentKey: contentKey)
        XCTAssertEqual(actual, expected)
    }

    private func makeFetcher(
        resolver: @escaping LinkEnrichmentFetcher.HostResolver
    ) -> LinkEnrichmentFetcher {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkEnrichmentURLProtocolStub.self]
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return LinkEnrichmentFetcher(configuration: configuration, hostResolver: resolver)
    }
}

private final class LinkEnrichmentURLProtocolStub: URLProtocol, @unchecked Sendable {
    enum Behavior {
        case oversized(totalChunks: Int, chunkSize: Int)
        case neverCompletes
        case deferredHTML
        case html([String: String])
    }

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var behavior: Behavior = .neverCompletes
        private var hosts: [String] = []
        private var urls: [String] = []
        private var sentChunks = 0
        private var stoppedExpectation: XCTestExpectation?
        private var startedExpectation: XCTestExpectation?
        private var deferredCompletion: (@Sendable () -> Void)?
        private var isResponseReleased = false

        var requestedHosts: [String] {
            lock.withLock { hosts }
        }

        var requestedURLs: [String] {
            lock.withLock { urls }
        }

        var chunksSent: Int {
            lock.withLock { sentChunks }
        }

        func configure(
            _ behavior: Behavior,
            stopped: XCTestExpectation? = nil,
            started: XCTestExpectation? = nil
        ) {
            lock.withLock {
                self.behavior = behavior
                hosts = []
                urls = []
                sentChunks = 0
                stoppedExpectation = stopped
                startedExpectation = started
                deferredCompletion = nil
                isResponseReleased = false
            }
        }

        func begin(request: URLRequest) -> Behavior {
            let started = lock.withLock {
                if let host = request.url?.host { hosts.append(host) }
                if let url = request.url?.absoluteString { urls.append(url) }
                let expectation = startedExpectation
                startedExpectation = nil
                return expectation
            }
            started?.fulfill()
            return lock.withLock { behavior }
        }

        func recordChunk() {
            lock.withLock { sentChunks += 1 }
        }

        func recordStop() {
            let stopped = lock.withLock {
                let expectation = stoppedExpectation
                stoppedExpectation = nil
                return expectation
            }
            stopped?.fulfill()
        }

        func registerDeferredHTML(_ completion: @escaping @Sendable () -> Void) {
            let shouldComplete = lock.withLock {
                if isResponseReleased { return true }
                deferredCompletion = completion
                return false
            }
            if shouldComplete { completion() }
        }

        func completeDeferredHTML() {
            let completion = lock.withLock {
                isResponseReleased = true
                let pending = deferredCompletion
                deferredCompletion = nil
                return pending
            }
            completion?()
        }
    }

    static let state = State()

    private let stopLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let behavior = Self.state.begin(request: request)
        if let url = request.url, url.path == "/favicon.ico",
           let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        switch behavior {
        case .html(let pages):
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: pages[url.path] == nil ? 404 : 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html"]
                  )
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((pages[url.path] ?? "").utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .oversized(let totalChunks, let chunkSize):
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html"]
                  )
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            sendChunk(index: 0, totalChunks: totalChunks, chunkSize: chunkSize)
        case .neverCompletes, .deferredHTML:
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/html"]
                  )
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if case .deferredHTML = behavior {
                Self.state.registerDeferredHTML { [weak self] in
                    guard let self, !self.stopLock.withLock({ self.isStopped }) else { return }
                    self.client?.urlProtocol(self, didLoad: Data("<title>Shared article</title>".utf8))
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }
        }
    }

    override func stopLoading() {
        let shouldRecord = stopLock.withLock {
            guard !isStopped else { return false }
            isStopped = true
            return true
        }
        if shouldRecord { Self.state.recordStop() }
    }

    private func sendChunk(index: Int, totalChunks: Int, chunkSize: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
            guard let self, !self.stopLock.withLock({ self.isStopped }) else { return }
            guard index < totalChunks else {
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }
            var chunk = Data(repeating: 0x78, count: chunkSize)
            if index == 0 {
                chunk.replaceSubrange(0..<24, with: Data("<title>Oversized</title>".utf8))
            }
            Self.state.recordChunk()
            self.client?.urlProtocol(self, didLoad: chunk)
            self.sendChunk(index: index + 1, totalChunks: totalChunks, chunkSize: chunkSize)
        }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
