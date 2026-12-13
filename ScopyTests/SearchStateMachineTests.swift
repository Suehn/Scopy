import XCTest
@testable import ScopyKit

/// The view model's search lifecycle over the real service: superseded queries, paging,
/// failures, settings changes and committed changes during an active query. Interception only
/// holds or fails a request; every result comes from SQLite and the search engine.
@MainActor
final class SearchStateMachineTests: XCTestCase {
    typealias Gate = InterceptingClipboardService.Gate

    /// A started service stack seeded through `seed`, and a view model over it.
    private func makeViewModel(
        _ seed: (RealStack) async throws -> Void
    ) async throws -> (RealStack, HistoryViewModel) {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await seed(stack)
        try await stack.start()
        let viewModel = stack.makeViewModel()
        addTeardownBlock { viewModel.stop() }
        return (stack, viewModel)
    }

    private func search(_ viewModel: HistoryViewModel, _ query: String, mode: SearchMode = .exact) {
        viewModel.searchMode = mode
        viewModel.searchQuery = query
        viewModel.search()
    }

    // MARK: - Superseded work

    func testClearingSearchCancelsInFlightLoadMore() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insertItems(60, prefix: "alpha")
            try await stack.insert("recent", lastUsedAt: Date().addingTimeInterval(60))
        }
        let paging = Gate()
        stack.client.onSearch = { request, proceed in
            if request.offset > 0 { await paging.wait() }
            return try await proceed()
        }

        search(viewModel, "alpha")
        await waitForCondition(timeout: 2.0, pollInterval: 0.01, {
            viewModel.loadedCount == HistoryViewModel.initialPageSize && !viewModel.isLoading
        })
        XCTAssertTrue(viewModel.canLoadMore)
        XCTAssertEqual(viewModel.searchMatchContexts.count, HistoryViewModel.initialPageSize)
        XCTAssertTrue(viewModel.items.allSatisfy { viewModel.searchMatchContext(for: $0.id) != nil })

        let loadMore = Task { await viewModel.loadMore() }
        await waitForCondition(timeout: 1.0, pollInterval: 0.005, { paging.entered == 1 })

        search(viewModel, "")
        await waitForCondition(timeout: 2.0, pollInterval: 0.01, {
            viewModel.items.first?.plainText == "recent" && !viewModel.isLoading
        })
        paging.open()
        _ = await loadMore.result

        let firstPage = try await stack.client.fetchHistoryPage(limit: HistoryViewModel.initialPageSize, after: nil)
        XCTAssertEqual(viewModel.items.map(\.id), firstPage.items.map(\.id), "The late page is not appended")
        XCTAssertEqual(viewModel.items.first?.plainText, "recent")
        XCTAssertTrue(viewModel.searchMatchContexts.isEmpty)
    }

    func testCancelledLoadMoreCannotClearLoadingOwnedByNewSearch() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insertItems(HistoryViewModel.initialPageSize + 1, prefix: "alpha")
            try await stack.insert("beta result")
        }
        let alphaMore = Gate()
        let beta = Gate()
        stack.client.onSearch = { request, proceed in
            if request.query == "alpha", request.offset > 0 { await alphaMore.wait() }
            if request.query == "beta" { await beta.wait() }
            return try await proceed()
        }
        defer {
            alphaMore.open()
            beta.open()
        }

        search(viewModel, "alpha")
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.loadedCount == HistoryViewModel.initialPageSize && !viewModel.isLoading
        }
        let alphaFirstPage = viewModel.items.map(\.id)

        let pagingTask = Task { await viewModel.loadMore() }
        await waitForCondition(timeout: 1.0, pollInterval: 0.005) {
            alphaMore.entered == 1 && viewModel.isLoading
        }

        search(viewModel, "beta")
        await waitForCondition(timeout: 1.0, pollInterval: 0.005) {
            beta.entered == 1 && viewModel.isLoading
        }

        alphaMore.open()
        await pagingTask.value

        XCTAssertTrue(viewModel.isLoading, "The held beta search still owns the loading state")
        XCTAssertEqual(viewModel.items.map(\.id), alphaFirstPage, "The alpha projection stays until beta lands")
        XCTAssertEqual(viewModel.searchMatchContexts.count, HistoryViewModel.initialPageSize)

        beta.open()
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.map(\.plainText) == ["beta result"] && !viewModel.isLoading
        }

        XCTAssertEqual(viewModel.items.map(\.plainText), ["beta result"])
        XCTAssertNotNil(viewModel.searchMatchContext(for: try XCTUnwrap(viewModel.items.first).id))
    }

    func testReplacingQueryClearsProjectionAndRejectsDelayedOldEvidence() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insert("alpha result")
            try await stack.insert("beta result")
        }
        let alpha = Gate()
        var finishedAlpha = 0
        stack.client.onSearch = { request, proceed in
            guard request.query == "alpha" else { return try await proceed() }
            defer { finishedAlpha += 1 }
            await alpha.wait()
            return try await proceed()
        }

        search(viewModel, "alpha")
        await waitForCondition(timeout: 1.0, pollInterval: 0.005) { alpha.entered == 1 }

        search(viewModel, "beta")
        XCTAssertTrue(viewModel.items.isEmpty, "Nothing had landed for alpha yet, so nothing is retained")
        XCTAssertTrue(viewModel.searchMatchContexts.isEmpty)

        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.first?.plainText == "beta result" && !viewModel.isLoading
        }
        alpha.open()
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) { finishedAlpha == 1 }
        await Task.yield()

        XCTAssertEqual(viewModel.items.map(\.plainText), ["beta result"])
        XCTAssertEqual(viewModel.searchMatchContext(for: viewModel.items[0].id)?.mode, .exact)
    }

    /// A slower, older query that finishes last does not replace the newer query's result, and
    /// queries typed before any search started coalesce into the latest one.
    func testSearchVersionPreventsStaleResults() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insertItems(200, prefix: "Test item")
        }
        let slow = Gate()
        var finished: [String] = []
        stack.client.onSearch = { request, proceed in
            defer { finished.append(request.query) }
            if request.query == "1" { await slow.wait() }
            return try await proceed()
        }
        viewModel.searchMode = .exact
        for query in ["T", "Te", "Test item 2"] {
            viewModel.searchQuery = query
            viewModel.search()
        }
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            finished == ["Test item 2"] && !viewModel.isLoading
        }, message: "Unstarted queries should coalesce into the latest input")
        XCTAssertEqual(Set(viewModel.items.map(\.plainText)), Set(["Test item 2"] + (20...29).map { "Test item \($0)" }))

        search(viewModel, "1")
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            slow.entered == 1
        }, message: "The slow search starts before the newer search supersedes it")

        search(viewModel, "2")
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            finished.last == "2" && !viewModel.isLoading && !viewModel.items.isEmpty
        }, message: "The newer search completes first")
        let newer = viewModel.items.map(\.id)
        XCTAssertTrue(viewModel.items.allSatisfy { $0.plainText.contains("2") })
        XCTAssertEqual(newer.count, 38, "Every number below 200 with the digit 2")

        slow.open()
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            finished.contains("1")
        }, message: "The slow search eventually completes")
        await Task.yield()
        XCTAssertEqual(viewModel.items.map(\.id), newer)
    }

    /// An older plain load does not replace a later search's result.
    func testLoadDoesNotOverwriteNewerSearchResults() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insertItems(200, prefix: "Test item")
        }
        let load = Gate()
        stack.client.onFetchHistoryPage = { _, proceed in
            let page = try await proceed()
            await load.wait()
            return page
        }

        let loadTask = Task { await viewModel.load() }
        await assertEventually(timeout: 1.0, pollInterval: 0.01, {
            load.entered == 1
        }, message: "The plain load must start before the newer query")

        search(viewModel, "199")
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            viewModel.items.map(\.plainText) == ["Test item 199"] && !viewModel.isLoading
        }, message: "Newer search should complete before the held load returns")

        load.open()
        await loadTask.value

        XCTAssertEqual(viewModel.items.map(\.plainText), ["Test item 199"])
        XCTAssertEqual(viewModel.totalCount, 1)
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertFalse(viewModel.isLoading)
    }

    // MARK: - Paging

    func testExactRecentOnlyPagingDoesNotTriggerFullRefine() async throws {
        try await assertRecentOnlyPagingStaysRecentOnly(mode: .exact, query: "ab")
    }

    func testRegexRecentOnlyPagingDoesNotTriggerFullRefine() async throws {
        try await assertRecentOnlyPagingStaysRecentOnly(mode: .regex, query: "ab \\d+")
    }

    /// Short Exact and Regex queries scan only the recent rows; paging them asks for the next
    /// recent-only page instead of a full-history refine.
    private func assertRecentOnlyPagingStaysRecentOnly(mode: SearchMode, query: String) async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insertItems(HistoryViewModel.initialPageSize + 10, prefix: "ab")
        }
        search(viewModel, query, mode: mode)
        await waitForCondition(timeout: 2.0, pollInterval: 0.01, {
            viewModel.loadedCount == HistoryViewModel.initialPageSize && viewModel.canLoadMore && !viewModel.isLoading
        })
        await viewModel.loadMore()

        let requests = stack.client.searchRequests
        XCTAssertEqual(requests.count, 2, "\(mode)")
        XCTAssertFalse(requests[1].forceFullFuzzy)
        XCTAssertEqual(requests[1].offset, HistoryViewModel.initialPageSize)
        XCTAssertEqual(requests[1].limit, HistoryViewModel.loadMorePageSize)
        XCTAssertEqual(viewModel.searchCoverage, .recentOnly(limit: 2000))
        XCTAssertEqual(viewModel.loadedCount, HistoryViewModel.initialPageSize + 10)
    }

    func testSuccessfulLoadMorePreservesExistingEvidenceAndAddsCompleteNewEvidence() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insertItems(HistoryViewModel.initialPageSize + 2, prefix: "needle")
        }
        search(viewModel, "needle")
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.loadedCount == HistoryViewModel.initialPageSize
                && viewModel.searchMatchContexts.count == HistoryViewModel.initialPageSize
                && !viewModel.isLoading
        }
        let firstPage = viewModel.items.map(\.id)
        let firstContext = try XCTUnwrap(viewModel.searchMatchContext(for: firstPage[0]))
        let secondContext = try XCTUnwrap(viewModel.searchMatchContext(for: firstPage[1]))

        await viewModel.loadMore()

        XCTAssertEqual(Array(viewModel.items.map(\.id).prefix(firstPage.count)), firstPage)
        XCTAssertEqual(viewModel.items.count, HistoryViewModel.initialPageSize + 2)
        XCTAssertEqual(viewModel.searchMatchContexts.count, HistoryViewModel.initialPageSize + 2)
        XCTAssertEqual(viewModel.searchMatchContext(for: firstPage[0]), firstContext)
        XCTAssertEqual(viewModel.searchMatchContext(for: firstPage[1]), secondContext)
        XCTAssertTrue(viewModel.items.allSatisfy { viewModel.searchMatchContext(for: $0.id) != nil })
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertEqual(stack.client.searchRequests.last?.offset, HistoryViewModel.initialPageSize)
    }

    // MARK: - Failures and settings

    func testFailedSearchKeepsPreviousRowsAndReportsFailureInsteadOfNoResults() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insert("foo row")
            try await stack.insert("bar row")
        }
        stack.client.onSearch = { request, proceed in
            if request.query == "bar" { throw InterceptingClipboardService.InjectedFailure() }
            return try await proceed()
        }

        search(viewModel, "foo", mode: .regex)
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.count == 1 && !viewModel.isLoading
        }
        let previousRow = viewModel.items[0].id

        search(viewModel, "bar", mode: .regex)
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            stack.client.searchRequests.last?.query == "bar" && !viewModel.isLoading
        }

        XCTAssertEqual(viewModel.items.map(\.id), [previousRow])
        XCTAssertNotNil(viewModel.searchMatchContext(for: previousRow))
        XCTAssertNotNil(viewModel.fetchFailureMessage)
        XCTAssertEqual(viewModel.searchCoverage, .incomplete)

        stack.client.onSearch = nil
        viewModel.search()
        XCTAssertNil(viewModel.fetchFailureMessage, "A retry clears the failure as soon as it starts")
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.first?.plainText == "bar row" && !viewModel.isLoading
        }
        XCTAssertNil(viewModel.fetchFailureMessage)
    }

    func testPersistedModeChangeWithActiveQueryStartsFreshSearch() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insert("needle row")
        }

        viewModel.searchQuery = "needle"
        viewModel.search()
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.count == 1 && !viewModel.isLoading
        }
        XCTAssertEqual(stack.client.searchRequests.last?.mode, .fuzzyPlus)

        var updatedSettings = SettingsDTO.default
        updatedSettings.defaultSearchMode = .exact
        viewModel.applySettings(updatedSettings)
        XCTAssertEqual(viewModel.items.count, 1, "The previous projection stays until the fresh search lands")
        XCTAssertEqual(viewModel.searchMatchContexts.count, 1)
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            stack.client.searchRequests.last?.mode == .exact && !viewModel.isLoading
        }

        XCTAssertEqual(viewModel.items.first.flatMap { viewModel.searchMatchContext(for: $0.id)?.mode }, .exact)
    }

    // MARK: - Committed changes during a query

    /// A copy records a use: the row moves in time but keeps its evidence, without a new search.
    func testMetadataOnlyItemUpdateKeepsSearchOrderAndEvidenceWithoutRequery() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insert("needle row", lastUsedAt: Date().addingTimeInterval(-60))
        }
        search(viewModel, "needle")
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.count == 1 && !viewModel.isLoading
        }

        let original = try XCTUnwrap(viewModel.items.first)
        let originalContext = try XCTUnwrap(viewModel.searchMatchContext(for: original.id))
        let requestCount = stack.client.searchRequests.count

        try await stack.client.copyToClipboard(itemID: original.id)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())

        XCTAssertEqual(stack.client.searchRequests.count, requestCount)
        XCTAssertEqual(viewModel.items.map(\.id), [original.id])
        XCTAssertGreaterThan(try XCTUnwrap(viewModel.items.first).lastUsedAt, original.lastUsedAt)
        XCTAssertEqual(viewModel.items.first?.useCount, original.useCount + 1)
        XCTAssertEqual(viewModel.searchMatchContext(for: original.id), originalContext)
    }

    /// A note edit is a content change: the active query runs again, so the evidence follows the
    /// new note and the row leaves once the note no longer matches.
    func testContentUpdateReplacesThenRemovesEvidenceForActiveQuery() async throws {
        let (stack, viewModel) = try await makeViewModel { stack in
            try await stack.insert("document body", note: "needle old note")
        }
        search(viewModel, "needle")
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            viewModel.items.count == 1 && !viewModel.isLoading
        }
        let itemID = try XCTUnwrap(viewModel.items.first).id
        let originalContext = try XCTUnwrap(viewModel.searchMatchContext(for: itemID))
        let requestCount = stack.client.searchRequests.count

        try await stack.client.updateNote(itemID: itemID, note: "needle replacement note")
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            stack.client.searchRequests.count == requestCount + 1
                && viewModel.items.first?.note == "needle replacement note"
                && !viewModel.isLoading
        }

        let replacementContext = try XCTUnwrap(viewModel.searchMatchContext(for: itemID))
        XCTAssertNotEqual(replacementContext, originalContext)
        XCTAssertTrue(replacementContext.fragments.contains { fragment in
            fragment.source == .note && fragment.text.contains("replacement")
        })

        try await stack.client.updateNote(itemID: itemID, note: "no longer matching")
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await waitForCondition(timeout: 2.0, pollInterval: 0.005) {
            stack.client.searchRequests.count == requestCount + 2 && !viewModel.isLoading
        }

        XCTAssertTrue(viewModel.items.isEmpty)
        XCTAssertNil(viewModel.searchMatchContext(for: itemID))
        XCTAssertTrue(viewModel.searchMatchContexts.isEmpty)
    }
}
