import AppKit
import Observation
import SQLite3
@testable import ScopyKit
import XCTest

/// The history view model over the real service: committed deletes and Undo, selection, quick
/// slots, paging, search refreshes, staged refine, read/commit races and gap recovery. Every row,
/// page, search result and commit comes from SQLite and the search engine. Interception only holds
/// or fails a call, and a few events the backend cannot produce on demand (a gap, a thumbnail for
/// text, a bulk commit) are synthesized over rows that really changed.
@MainActor
final class HistoryViewModelRegressionTests: XCTestCase {
    typealias Gate = InterceptingClipboardService.Gate

    // MARK: - Undo and deletion

    func testDeleteCommitsAtOnceAndTheUndoOfferExpires() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        var undoCalls = 0
        stack.client.onUndoDelete = { _, proceed in
            undoCalls += 1
            return try await proceed()
        }
        await viewModel.load()
        let target = viewModel.items[1]

        await viewModel.delete(target)

        XCTAssertFalse(viewModel.items.contains { $0.id == target.id }, "The row leaves the list at once")
        XCTAssertEqual(viewModel.loadedCount, 2)
        XCTAssertEqual(viewModel.undoableDeletionID, target.id)
        let liveAfterDelete = try await isLive(stack, target.id)
        XCTAssertFalse(liveAfterDelete, "The backend delete is committed at once")

        await waitUntil(timeout: 2.0) { viewModel.undoableDeletionID == nil }
        XCTAssertNil(viewModel.undoableDeletionID, "The Undo offer ends with its window")
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        XCTAssertEqual(viewModel.totalCount, 2)
        await viewModel.undoPendingDeletion()
        XCTAssertEqual(undoCalls, 0, "An expired offer restores nothing")
        let liveAfterUndo = try await isLive(stack, target.id)
        XCTAssertFalse(liveAfterUndo)
    }

    func testUndoRestoresRowAndSelection() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        let order = viewModel.items.map(\.id)
        let target = viewModel.items[1]

        await viewModel.delete(target)
        await viewModel.undoPendingDeletion()

        XCTAssertEqual(viewModel.items.map(\.id), order, "Undo puts the row back where it sorts")
        XCTAssertEqual(viewModel.selectedID, target.id)
        XCTAssertNil(viewModel.undoableDeletionID)
        let page = try await stack.client.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(page.items.map(\.id), order, "Undo restores the backend row")
    }

    /// A recopy inside the window revives the soft-deleted row in SQLite; the published row ends
    /// the Undo offer whether it arrives as a commit or through a gap snapshot.
    func testRecopyDuringUndoWindowShowsTheRevivedRowAndEndsTheOffer() async throws {
        for deliversGap in [false, true] {
            let stack = try await makeStack { _ in }
            let viewModel = makeViewModel(stack)
            // A captured row has the production content hash that a recopy matches.
            let target = try await stack.capture("recopied row")
            try await stack.capture("newer row 1")
            try await stack.capture("newer row 2")
            for _ in 0..<3 { _ = try await stack.nextHistoryEvent() }
            await viewModel.load()
            XCTAssertEqual(viewModel.items.map(\.id).last, target.id)

            await viewModel.delete(target)
            let deletion = try await stack.nextHistoryEvent()
            let revived = try await stack.capture(target.plainText)
            XCTAssertEqual(revived.id, target.id, "The recopy revived the soft-deleted row")
            let revival = try await stack.nextHistoryEvent()
            if deliversGap {
                await viewModel.handleEvent(try await gapEvent(stack))
            } else {
                await viewModel.handleEvent(deletion)
                await viewModel.handleEvent(revival)
            }

            XCTAssertEqual(viewModel.items.first?.id, target.id, "The recopied row is back at the top")
            XCTAssertEqual(viewModel.items.first?.useCount, target.useCount + 1)
            if !deliversGap { XCTAssertNil(viewModel.undoableDeletionID) }
            await viewModel.undoPendingDeletion()
            XCTAssertNil(viewModel.undoableDeletionID)
            XCTAssertEqual(viewModel.items.filter { $0.id == target.id }.count, 1, "Undo cannot duplicate the revived row")
            XCTAssertNil(viewModel.actionErrorMessage)
        }
    }

    func testPanelCloseEndsTheUndoOfferButKeepsTheDeletion() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let viewModel = makeViewModel(stack)
        var undoCalls = 0
        stack.client.onUndoDelete = { _, proceed in
            undoCalls += 1
            return try await proceed()
        }
        await viewModel.load()
        let target = viewModel.items[1]

        await viewModel.delete(target)
        viewModel.dismissUndoDeletion()
        await viewModel.undoPendingDeletion()

        XCTAssertNil(viewModel.undoableDeletionID)
        let live = try await isLive(stack, target.id)
        XCTAssertFalse(live)
        XCTAssertFalse(viewModel.items.contains { $0.id == target.id })
        XCTAssertEqual(undoCalls, 0)
    }

    func testFailedDeleteRestoresTheRowAndReportsError() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let viewModel = makeViewModel(stack)
        stack.client.onDelete = { _, _ in throw InterceptingClipboardService.InjectedFailure() }
        await viewModel.load()
        let target = viewModel.items[1]
        viewModel.selectedID = target.id

        await viewModel.deleteSelectedItem()

        XCTAssertNotNil(viewModel.actionErrorMessage)
        XCTAssertNil(viewModel.undoableDeletionID, "Nothing was deleted, so nothing is undoable")
        let page = try await stack.client.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(viewModel.items.map(\.id), page.items.map(\.id), "A failed delete puts the row back")
        XCTAssertTrue(viewModel.items.contains { $0.id == target.id })
    }

    /// The newest delete owns the Undo slot even when an older delete resumes after it.
    func testDeleteResumingAfterANewerOneLeavesTheNewestUndoable() async throws {
        for searches in [false, true] {
            let stack = try await makeStack { _ = try await $0.insertItems(4) }
            let viewModel = makeViewModel(stack)
            let firstDelete = Gate()
            var deletes = 0
            var restored: [UUID] = []
            stack.client.onDelete = { _, proceed in
                deletes += 1
                if deletes == 1 { await firstDelete.wait() }
                return try await proceed()
            }
            stack.client.onUndoDelete = { id, proceed in
                restored.append(id)
                return try await proceed()
            }
            await viewModel.load()
            if searches {
                viewModel.searchQuery = "item"
                viewModel.searchMode = .exact
                viewModel.search()
                await waitUntil(timeout: 2.0) { !viewModel.isLoading && !stack.client.searchRequests.isEmpty }
            }
            let (first, second, third, fourth) = (viewModel.items[0], viewModel.items[1], viewModel.items[2], viewModel.items[3])

            let firstTask = Task { await viewModel.delete(first) }
            await waitUntil(timeout: 1.0) { firstDelete.entered == 1 }
            await viewModel.delete(second)
            XCTAssertEqual(viewModel.undoableDeletionID, second.id)
            firstDelete.open()
            await firstTask.value
            XCTAssertEqual(viewModel.undoableDeletionID, second.id, "The resumed older delete keeps its hands off the slot")
            await waitUntil(timeout: 1.0) { !viewModel.isLoading }

            await viewModel.undoPendingDeletion()
            if searches { await waitForSearchToFinish(in: viewModel) }
            XCTAssertEqual(restored, [second.id])
            XCTAssertEqual(viewModel.items.map(\.id), [second.id, third.id, fourth.id])
            XCTAssertFalse(viewModel.items.contains { $0.id == first.id })
        }
    }

    /// Committed deletes keep SQLite and the loaded rows aligned, so the next page neither
    /// repeats nor skips a row.
    func testPagingAfterDeletesNeitherRepeatsNorSkipsRows() async throws {
        for searches in [false, true] {
            let stack = try await unstartedStack()
            let all = try await stack.insertItems(120).map(\.id)
            try await stack.start()
            let viewModel = makeViewModel(stack)
            await viewModel.load()
            if searches {
                viewModel.searchQuery = "item"
                viewModel.searchMode = .exact
                viewModel.search()
                await waitUntil(timeout: 2.0) { !viewModel.isLoading && !stack.client.searchRequests.isEmpty }
            }

            await viewModel.delete(viewModel.items[0])
            await viewModel.delete(viewModel.items[0])
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            await waitUntil(timeout: 2.0) { !viewModel.isLoading }
            await viewModel.loadMore()

            XCTAssertEqual(viewModel.items.map(\.id), Array(all.dropFirst(2)), "No duplicate and no gap")
        }
    }

    func testUndoOfADeepRowKeepsTheLoadedPages() async throws {
        let stack = try await unstartedStack()
        let all = try await stack.insertItems(60).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.items.count, 60)
        let target = viewModel.items[55]

        await viewModel.delete(target)
        let newest = try await stack.capture("captured meanwhile")
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await viewModel.undoPendingDeletion()

        XCTAssertEqual(viewModel.items.map(\.id), [newest.id] + all, "Undo puts the row back between its neighbours without dropping the loaded pages")
        XCTAssertEqual(viewModel.selectedID, target.id)
    }

    func testDeletingTheSelectedRowChoosesItsVisibleNeighbourOrClearsSelection() async throws {
        let cases: [(count: Int, deletedIndex: Int, nextIndex: Int?)] = [
            (3, 1, 2), (3, 2, 1), (1, 0, nil)
        ]
        for scenario in cases {
            let stack = try await unstartedStack()
            let items = try await stack.insertItems(scenario.count).map(\.id)
            try await stack.start()
            let viewModel = makeViewModel(stack)
            await viewModel.load()
            viewModel.selectedID = items[scenario.deletedIndex]

            await viewModel.deleteSelectedItem()

            let nextID = scenario.nextIndex.map { items[$0] }
            XCTAssertEqual(viewModel.selectedID, nextID)
            XCTAssertEqual(viewModel.items.map(\.id), items.enumerated().filter {
                $0.offset != scenario.deletedIndex
            }.map(\.element))
            await viewModel.selectCurrent()
            XCTAssertEqual(stack.client.copiedItemIDs, nextID.map { [$0] } ?? [])
            await viewModel.undoPendingDeletion()
        }
    }

    /// ⌥⌫ pressed again while the previous delete is still inside the backend acts on the row the
    /// selection moved to, and the resumed delete does not take that selection back.
    func testConsecutiveDeletesOfTheSelectionWalkDownTheList() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(4).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        let firstDelete = Gate()
        var deletes = 0
        stack.client.onDelete = { _, proceed in
            deletes += 1
            if deletes == 1 { await firstDelete.wait() }
            return try await proceed()
        }
        await viewModel.load()
        viewModel.selectedID = items[0]

        let first = Task { await viewModel.deleteSelectedItem() }
        await waitUntil(timeout: 1.0) { firstDelete.entered == 1 }
        XCTAssertEqual(viewModel.selectedID, items[1], "The selection moves before the delete suspends")

        await viewModel.deleteSelectedItem()
        XCTAssertEqual(viewModel.selectedID, items[2])
        firstDelete.open()
        await first.value

        XCTAssertEqual(viewModel.selectedID, items[2], "The resumed delete keeps the newer selection")
        XCTAssertEqual(viewModel.items.map(\.id), [items[2], items[3]])
        let snapshot = try await stack.client.fetchHistoryItems(itemIDs: Set(items))
        XCTAssertEqual(snapshot.missingItemIDs, [items[0], items[1]])
        XCTAssertEqual(viewModel.undoableDeletionID, items[1])
    }

    func testRemovingTheSelectedItemClearsSelection() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let viewModel = makeViewModel(stack)
        await viewModel.load()

        let selectedID = viewModel.items[1].id
        viewModel.selectedID = selectedID
        _ = try await stack.client.delete(itemID: selectedID)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())

        XCTAssertNil(viewModel.selectedID)
        XCTAssertFalse(viewModel.items.contains { $0.id == selectedID })
    }

    // MARK: - Quick slots and keyboard

    func testQuickSlotHintsFollowTheDisplayedOrder() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(3, pinned: [0]).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()

        viewModel.setQuickSlotHintsVisible(true)
        XCTAssertEqual(viewModel.rowLiveState.state(for: items[1]).quickSlot, 2)

        viewModel.isPinnedCollapsed = true
        XCTAssertEqual(viewModel.rowLiveState.state(for: items[1]).quickSlot, 1, "Collapsing the pinned row renumbers the hints")
        XCTAssertNil(viewModel.rowLiveState.state(for: items[0]).quickSlot)

        let newest = try await stack.capture("newest")
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        XCTAssertEqual(viewModel.rowLiveState.state(for: newest.id).quickSlot, 1, "A new front row takes slot 1")
        XCTAssertEqual(viewModel.rowLiveState.state(for: items[1]).quickSlot, 2)

        viewModel.setQuickSlotHintsVisible(false)
        XCTAssertNil(viewModel.rowLiveState.state(for: newest.id).quickSlot)
    }

    func testQuickSlotCopiesNthDisplayedRowAndSkipsCollapsedPinned() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(3, pinned: [0]).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        var closeCount = 0
        viewModel.closePanelHandler = { closeCount += 1 }
        await viewModel.load()

        await viewModel.selectQuickSlot(1)
        XCTAssertEqual(stack.client.copiedItemIDs, [items[0]], "Slot 1 is the first displayed row, the pinned one")
        XCTAssertEqual(closeCount, 1, "⌘n copies and closes like ⏎")

        viewModel.isPinnedCollapsed = true
        await viewModel.selectQuickSlot(1)
        XCTAssertEqual(stack.client.copiedItemIDs.last, items[1], "A collapsed pinned row takes no slot")

        await viewModel.selectQuickSlot(3)
        XCTAssertEqual(stack.client.copiedItemIDs.count, 2, "A slot past the displayed rows does nothing")
    }

    func testKeyboardNavigationSkipsCollapsedPinnedRows() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(3, pinned: [0]).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        let pinnedID = items[0]

        await viewModel.selectCurrent()
        XCTAssertTrue(stack.client.copiedItemIDs.isEmpty, "Enter without a selection must not copy")
        viewModel.highlightPrevious()
        XCTAssertEqual(viewModel.selectedID, items[2])
        viewModel.highlightNext()
        XCTAssertEqual(viewModel.selectedID, pinnedID, "Down wraps from the last row")
        viewModel.highlightNext()
        XCTAssertEqual(viewModel.selectedID, items[1])
        viewModel.highlightPrevious()
        XCTAssertEqual(viewModel.selectedID, pinnedID)
        viewModel.isPinnedCollapsed = true
        XCTAssertNil(viewModel.selectedID, "Collapsing hides the pinned row, so it cannot stay the ⏎/⌥⌫ target")

        viewModel.highlightNext()
        XCTAssertEqual(viewModel.selectedID, items[1])
        viewModel.highlightPrevious()
        XCTAssertEqual(viewModel.selectedID, items[2], "Wrapping upward skips the hidden pinned row")
        var closeCount = 0
        viewModel.closePanelHandler = { closeCount += 1 }
        await viewModel.selectCurrent()
        XCTAssertEqual(stack.client.copiedItemIDs, [items[2]])
        XCTAssertEqual(closeCount, 1)
    }

    // MARK: - Recent list paging and commits

    func testPinnedPageQuotaAndPinEventsPreserveTheObservedGroups() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(120, pinned: Set(0..<30)).map(\.id)
        try await stack.start()
        let settings = SettingsViewModel(service: stack.client)
        let viewModel = HistoryViewModel(service: stack.client, settingsViewModel: settings)
        defer { viewModel.stop() }
        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedItems.map(\.id), Array(items.prefix(30)))
        XCTAssertEqual(viewModel.unpinnedItems.count, HistoryViewModel.initialPageSize)
        XCTAssertEqual(viewModel.loadedCount, 80)
        await waitUntil(timeout: 2.0) { settings.storageStats.itemCount == 120 }
        XCTAssertEqual(settings.storageStats.itemCount, 120)
        XCTAssertTrue(viewModel.canLoadMore)
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.items.map(\.id), items)
        XCTAssertFalse(viewModel.canLoadMore)
        let fetchCount = stack.client.historyPageCursors.count
        await viewModel.loadMore()
        XCTAssertEqual(stack.client.historyPageCursors.count, fetchCount)

        let invalidated = expectation(description: "Pin event updates the observed list groups")
        withObservationTracking {
            _ = viewModel.pinnedItems
            _ = viewModel.unpinnedItems
        } onChange: {
            invalidated.fulfill()
        }
        try await stack.client.pin(itemID: items[30])
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await fulfillment(of: [invalidated], timeout: 1)
        XCTAssertEqual(viewModel.pinnedItems.map(\.id), Array(items.prefix(31)))
        XCTAssertEqual(viewModel.unpinnedItems.map(\.id), Array(items.dropFirst(31)))
        XCTAssertEqual(viewModel.items.map(\.id), items)
    }

    /// One commit that removes rows inside and beyond the loaded pages, as a cleanup publishes it.
    /// The rows are deleted for real; the single commit naming all three is synthetic.
    func testBulkCleanupKeepsLoadedDepthAndDoesNotCountTheSameCommitTwice() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(400).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        await viewModel.loadMore()
        let loadedIDs = viewModel.items.map(\.id)
        let deletedIDs = [items[3], items[31], items[370]]
        for id in deletedIDs { _ = try await stack.client.delete(itemID: id) }
        let cleanup = try await stack.syntheticCommit(.itemsRemoved(deletedIDs))

        await viewModel.handleEvent(cleanup)

        XCTAssertEqual(viewModel.items.map(\.id), loadedIDs.filter { !deletedIDs.contains($0) })
        XCTAssertEqual(viewModel.loadedCount, 348)
        XCTAssertEqual(viewModel.totalCount, 397)
        XCTAssertTrue(viewModel.canLoadMore)
        await viewModel.load()
        await viewModel.handleEvent(cleanup)
        XCTAssertEqual(viewModel.totalCount, 397)
        let firstPage = try await stack.client.fetchHistoryPage(limit: HistoryViewModel.initialPageSize, after: nil)
        XCTAssertEqual(viewModel.items.map(\.id), firstPage.items.map(\.id))
    }

    func testLoadMergesCommittedChangesAndFinishesAfterOneRead() async throws {
        let stack = try await unstartedStack()
        let original = try await stack.insert("original", lastUsedAt: Date().addingTimeInterval(-100))
        try await stack.start()
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        var newestID: UUID?
        stack.client.onFetchHistoryPage = { _, proceed in
            let page = try await proceed()
            stack.client.onFetchHistoryPage = nil
            // Commits that land after the page's snapshot and before it reaches the view model.
            let removed = try await stack.capture("insert then remove")
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            _ = try await stack.client.delete(itemID: removed.id)
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            newestID = try await stack.capture("newest").id
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            try await stack.client.updateNote(itemID: original.id, note: "changed during the read")
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            await Task.yield()
            return page
        }

        await viewModel.load()

        XCTAssertEqual(stack.client.historyPageCursors.count, 1)
        XCTAssertEqual(viewModel.items.map(\.id), [try XCTUnwrap(newestID), original.id])
        XCTAssertEqual(viewModel.items.last?.note, "changed during the read")
        XCTAssertEqual(viewModel.totalCount, 2)
        XCTAssertFalse(viewModel.isLoading)
    }

    /// The backend generates thumbnails only for images, so the thumbnail event is synthetic.
    func testRecentSnapshotKeepsThumbnailWhenANewerPinIsMerged() async throws {
        let stack = try await unstartedStack()
        let stored = try await stack.insert("thumbnail identity")
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        let item = try XCTUnwrap(viewModel.items.first)
        XCTAssertEqual(item.id, stored.id)
        let path = "/tmp/scopy-preserved-thumbnail.png"
        await viewModel.handleEvent(.thumbnailUpdated(
            itemID: item.id, expectedType: item.type,
            expectedContentHash: item.contentHash, thumbnailPath: path
        ))
        stack.client.onFetchHistoryPage = { _, proceed in
            let page = try await proceed()
            stack.client.onFetchHistoryPage = nil
            try await stack.client.pin(itemID: item.id)
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            return page
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.items.first?.isPinned, true)
        XCTAssertEqual(viewModel.items.first?.thumbnailPath, path)
        XCTAssertEqual(viewModel.items.first?.useCount, item.useCount)
    }

    func testTailSnapshotDoesNotAdvanceLoadedPrefixOrHideDelayedDeletion() async throws {
        let stack = try await unstartedStack()
        let original = try await stack.insertItems(400).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        try await stack.client.updateNote(itemID: original[3], note: "prefix changed before tail read")
        let prefixChange = try await stack.nextHistoryEvent()
        _ = try await stack.client.delete(itemID: original[4])
        let prefixDeletion = try await stack.nextHistoryEvent()
        await viewModel.loadMore()

        await viewModel.handleEvent(prefixChange)
        await viewModel.handleEvent(prefixDeletion)

        XCTAssertEqual(viewModel.items.first { $0.id == original[3] }?.note, "prefix changed before tail read")
        XCTAssertFalse(viewModel.items.contains { $0.id == original[4] })
        XCTAssertEqual(viewModel.totalCount, 399)
    }

    func testFirstPageMountDoesNotPrefetchUntilScrollingOrKeyboardNavigation() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(120) }
        let model = makeViewModel(stack)
        try await search(model, stack, "item")
        XCTAssertEqual(model.loadedCount, HistoryViewModel.initialPageSize)
        let trigger = model.items[HistoryViewModel.initialPageSize - HistoryViewModel.loadMorePrefetchRows]
        model.rowDidAppear(itemID: trigger.id)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(stack.client.searchRequests.map(\.offset), [0])
        model.scrollDidStart()
        model.rowDidAppear(itemID: trigger.id)
        model.scrollDidEnd()
        await waitUntil(timeout: 3) { !model.isLoading && model.loadedCount == 120 }
        XCTAssertEqual(stack.client.searchRequests.map(\.offset), [0, HistoryViewModel.initialPageSize])
        try await search(model, stack, "item")
        model.selectedID = model.items[9].id
        model.highlightNext()
        await waitUntil(timeout: 3) { !model.isLoading && model.loadedCount == 120 }
        XCTAssertEqual(stack.client.searchRequests.last?.offset, HistoryViewModel.initialPageSize)
        XCTAssertEqual(model.selectedID, trigger.id)
    }

    func testVisibleLongSearchMatchesUseOriginalTextAndNeverPublishSupersededEvidence() async throws {
        let stack = try await makeStack { stack in
            _ = try await stack.insert(String(repeating: "中文 👨‍👩‍👦 e\u{301} ", count: 2000) + "alpha", note: "beta")
            _ = try await stack.insert("short alpha")
        }
        let model = makeViewModel(stack)
        let reference = try await stack.client.base.search(query: SearchRequest(query: "alpha", mode: .exact))
        let long = try XCTUnwrap(reference.hits.first { $0.item.note == "beta" })
        let expected = try XCTUnwrap(long.matchContext)
        let id = long.item.id
        try await search(model, stack, "alpha")
        XCTAssertEqual(model.items.map(\.id), reference.hits.map(\.item.id))
        XCTAssertEqual(model.searchMatchContexts.count, 1)
        XCTAssertNil(model.searchMatchContext(for: id))
        var delivered: [SearchMatchContext] = []
        let row = HistoryRowLiveStateFanout.RegistrationToken(itemID: id)
        model.rowLiveState.register(row) { state in
            if let context = state.evidence { delivered.append(context) }
        }
        model.rowLiveState.unregister(row)
        model.rowLiveState.register(row) { state in
            if let context = state.evidence { delivered.append(context) }
        }
        await waitUntil(timeout: 3) { delivered.count == 1 }
        XCTAssertEqual(delivered, [expected])
        try await search(model, stack, "beta")
        let note = try await stack.client.base.search(query: SearchRequest(query: "beta", mode: .exact))
        let expectedNote = try XCTUnwrap(note.hits.first?.matchContext)
        await waitUntil(timeout: 3) { delivered.last == expectedNote }
        XCTAssertEqual(delivered, [expected, expectedNote])
        XCTAssertEqual(model.searchMatchContext(for: id), expectedNote)
        model.rowLiveState.unregister(row)
        try await search(model, stack, "alpha")
        model.rowLiveState.register(row) { state in
            if let context = state.evidence { delivered.append(context) }
        }
        model.rowLiveState.removeEvidence(for: id)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(model.searchMatchContext(for: id))
        XCTAssertEqual(delivered, [expected, expectedNote])
    }

    func testConcurrentLoadMoreCallsShareTheInFlightRequest() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(700) }
        let viewModel = makeViewModel(stack)
        let paging = Gate()
        stack.client.onFetchHistoryPage = { cursor, proceed in
            if cursor != nil { await paging.wait() }
            return try await proceed()
        }
        defer { paging.open() }
        await viewModel.load()

        let first = Task { await viewModel.loadMore() }
        await waitUntil(timeout: 1.0) { paging.entered == 1 }

        let secondStarted = expectation(description: "Second load-more call started")
        let second = Task {
            secondStarted.fulfill()
            await viewModel.loadMore()
        }
        await fulfillment(of: [secondStarted], timeout: 1.0)
        await Task.yield()
        XCTAssertEqual(stack.client.historyPageCursors.count, 2)

        paging.open()
        await first.value
        await second.value

        XCTAssertEqual(stack.client.historyPageCursors.count, 2)
        XCTAssertEqual(viewModel.items.count, HistoryViewModel.initialPageSize + HistoryViewModel.loadMorePageSize)
    }

    /// A hotkey reopen after the panel was closed past the stale interval starts over, with or
    /// without a query: the list is its first page again (every pinned row and the first unpinned
    /// page, continuing after that page's last row), the list is asked to scroll to its top, and
    /// paging down still reaches the oldest row in order.
    func testStaleReopenStartsOverAtTheFirstPageAndPagingStillReachesTheOldestRow() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(Self.firstTwoPages + HistoryViewModel.loadMorePageSize + 20, pinned: [5]).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        await viewModel.load()
        await viewModel.loadMore()
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.loadedCount, 1 + Self.firstTwoPages + HistoryViewModel.loadMorePageSize)

        let firstPage = try await stack.client.base.fetchHistoryPage(limit: HistoryViewModel.initialPageSize, after: nil)
        let firstPageIDs = (firstPage.pinnedItems + firstPage.items).map(\.id)
        await reopenAfterTheStaleInterval(viewModel)
        XCTAssertEqual(viewModel.loadedCount, firstPageIDs.count)
        XCTAssertTrue(viewModel.items.map(\.id) == firstPageIDs, "Every pinned row and the first unpinned page")
        XCTAssertTrue(viewModel.canLoadMore)

        for _ in 0..<5 where viewModel.canLoadMore { await viewModel.loadMore() }
        XCTAssertFalse(viewModel.canLoadMore, "loaded \(viewModel.loadedCount)")
        let allIDs = [items[5]] + items.enumerated().filter { $0.offset != 5 }.map(\.element)
        XCTAssertTrue(viewModel.items.map(\.id) == allIDs, "Paging continues after the first page to the oldest row")

        viewModel.searchQuery = "item 1"
        viewModel.search()
        await waitForSearchToFinish(in: viewModel)
        await reopenAfterTheStaleInterval(viewModel)
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertTrue(viewModel.items.map(\.id) == firstPageIDs, "The cleared query shows the first page")
    }

    func testSlowDetailedStorageStatsDoesNotBlockFirstScreenLoad() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let detailedStats = Gate()
        stack.client.onDetailedStorageStats = { _, proceed in
            await detailedStats.wait()
            return try await proceed()
        }
        let settings = SettingsViewModel(service: stack.client)
        let viewModel = HistoryViewModel(service: stack.client, settingsViewModel: settings)
        defer {
            detailedStats.open()
            viewModel.stop()
        }

        let loadReturned = expectation(description: "First screen load returned")
        let loadTask = Task {
            await viewModel.load()
            loadReturned.fulfill()
        }

        await fulfillment(of: [loadReturned], timeout: 2.0)
        await waitUntil(timeout: 2.0) { detailedStats.entered == 1 }
        XCTAssertEqual(detailedStats.entered, 1, "Detailed storage stats started")
        XCTAssertEqual(viewModel.items.count, 3)
        XCTAssertFalse(viewModel.isLoading)

        let expected = try await stack.client.base.getDetailedStorageStats()
        let diskSizeUpdated = expectation(description: "Background disk stats applied")
        withObservationTracking {
            _ = settings.diskSizeBytes
        } onChange: {
            diskSizeUpdated.fulfill()
        }
        detailedStats.open()
        await fulfillment(of: [diskSizeUpdated], timeout: 2.0)
        await loadTask.value

        XCTAssertEqual(settings.diskSizeBytes, expected.totalSizeBytes)
    }

    // MARK: - Gap recovery

    /// A gap event stands for commits the bounded event queue dropped; the rows really changed.
    func testGapResnapshotsRetainedIdentitiesAndPreservesUnknownOnFailedRead() async throws {
        let stack = try await unstartedStack()
        let original = try await stack.insertItems(80).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        var pointReads: [Set<UUID>] = []
        stack.client.onFetchHistoryItems = { ids, _ in
            pointReads.append(ids)
            throw InterceptingClipboardService.InjectedFailure()
        }
        await viewModel.load()
        let surviving = original[3], removed = original[4]
        viewModel.retainedContentItemIDs = { [surviving, removed] }
        viewModel.replaceItemsForTesting([try XCTUnwrap(viewModel.items.first)])
        try await stack.client.updateNote(itemID: surviving, note: "changed while offscreen")
        _ = try await stack.client.delete(itemID: removed)
        let gap = try await gapEvent(stack)

        await viewModel.handleEvent(gap)

        XCTAssertFalse(viewModel.contentRevisionReconciliationSnapshot.wasDeleted(removed))
        XCTAssertNotNil(viewModel.fetchFailureMessage)
        stack.client.onFetchHistoryItems = { ids, proceed in
            pointReads.append(ids)
            return try await proceed()
        }
        await viewModel.handleEvent(gap)
        let snapshot = viewModel.contentRevisionReconciliationSnapshot
        XCTAssertEqual(pointReads.last, [original[0], surviving, removed])
        let currentSnapshot = try await stack.client.base.fetchHistoryItems(itemIDs: [surviving])
        let current = try XCTUnwrap(currentSnapshot.items.first)
        XCTAssertEqual(current.note, "changed while offscreen")
        XCTAssertEqual(snapshot.revision(for: surviving), ClipboardItemContentRevision(item: current))
        XCTAssertTrue(snapshot.wasDeleted(removed))
        XCTAssertFalse(snapshot.wasDeleted(original[79]), "Outside the point-read scope is unknown")
        XCTAssertEqual(viewModel.totalCount, 79)
    }

    func testGapCoversAResourceOwnerAdmittedFromOldRowsAndDoesNotReplaceANewQuery() async throws {
        let stack = try await unstartedStack()
        let original = try await stack.insertItems(80).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        await viewModel.load()
        let originalLoadedIDs = Set(viewModel.items.map(\.id))
        let removed = try XCTUnwrap(viewModel.items.first { $0.id == original[4] })
        let store = HistoryItemInteractionSessionStore()
        viewModel.retainedContentItemIDs = { store.retainedItemIDs }
        let state = HistoryItemInteractionState(revision: ClipboardItemContentRevision(item: removed))
        _ = try await stack.client.delete(itemID: removed.id)
        var pointReads: [Set<UUID>] = []
        stack.client.onFetchHistoryItems = { ids, proceed in
            pointReads.append(ids)
            let snapshot = try await proceed()
            XCTAssertTrue(viewModel.items.contains { $0.id == removed.id }, "The old row is still actionable during the read")
            state.rowController.presentNoteEditor(note: "opened during the gap")
            let attachment = store.makeAttachmentToken()
            state.activateViewAttachment(attachment)
            XCTAssertTrue(store.registerExplicitWork(state, attachmentToken: attachment))
            viewModel.searchMode = .exact
            viewModel.searchQuery = "item"
            viewModel.search()
            await self.waitForSearchToFinish(in: viewModel)
            return snapshot
        }

        await viewModel.handleEvent(try await gapEvent(stack))
        store.reconcile(snapshot: viewModel.contentRevisionReconciliationSnapshot)

        XCTAssertEqual(pointReads.last, originalLoadedIDs)
        XCTAssertTrue(state.isTornDown)
        XCTAssertFalse(store.contains(state))
        XCTAssertEqual(stack.client.historyPageCursors.count, 1, "The user's newer search owns the projection")
        XCTAssertEqual(viewModel.searchQuery, "item")
        XCTAssertFalse(viewModel.items.contains { $0.id == removed.id })
    }

    /// The purge that ends Undo runs at the next start (or ten seconds later), so the stack restarts.
    func testUndoAfterAGapRestoresTheRowAndAPurgedRowStaysGone() async throws {
        let stack = try await unstartedStack()
        let original = try await stack.insertItems(3).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        await viewModel.delete(try XCTUnwrap(viewModel.items.first))

        await viewModel.handleEvent(try await gapEvent(stack))
        XCTAssertEqual(viewModel.undoableDeletionID, original[0])
        XCTAssertFalse(viewModel.items.contains { $0.id == original[0] })
        await viewModel.undoPendingDeletion()
        XCTAssertEqual(viewModel.items.map(\.id), original)

        await viewModel.delete(try XCTUnwrap(viewModel.items.first))
        let service = try XCTUnwrap(stack.service)
        await service.stopAndWait()
        try await service.start()
        await viewModel.handleEvent(try await gapEvent(stack))
        await viewModel.undoPendingDeletion()
        XCTAssertNil(viewModel.undoableDeletionID)
        XCTAssertFalse(viewModel.items.contains { $0.id == original[0] })
        XCTAssertNil(viewModel.actionErrorMessage, "A purged row is simply gone")
        let live = try await isLive(stack, original[0])
        XCTAssertFalse(live)
    }

    func testOversizedRecopyRevivesTheSoftDeletedRowBeforeItsGapIsConsumed() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-history-oversized-undo-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pasteboard = NSPasteboard.withUniqueName()
        let privatePasteboardName = pasteboard.name.rawValue
        let service = RealClipboardService(
            databasePath: directory.appendingPathComponent("clipboard.db").path,
            settingsStore: SettingsStore(suiteName: directory.appendingPathComponent("settings").path),
            monitorPasteboardName: privatePasteboardName,
            monitorPollingInterval: 0.01
        )
        addTeardownBlock {
            await service.stopAndWait()
            await MainActor.run {
                NSPasteboard(name: NSPasteboard.Name(privatePasteboardName)).releaseGlobally()
            }
            try? FileManager.default.removeItem(at: directory)
        }
        try await service.start()
        let viewModel = HistoryViewModel(service: service, settingsViewModel: SettingsViewModel(service: service))
        viewModel.configureTiming(.longUndoWindowRegressionTests)
        await viewModel.load()
        let captured = expectation(description: "large capture gap applied to history")
        let recaptured = expectation(description: "large usage gap held before UI consumption")
        var gapCount = 0
        var deferredGap: ClipboardEvent?
        let events = Task { @MainActor in
            for await event in service.eventStream {
                if case .historyResnapshotRequired = event {
                    gapCount += 1
                    if gapCount == 2 {
                        deferredGap = event
                        recaptured.fulfill()
                        continue
                    }
                }
                await viewModel.handleEvent(event)
                if case .historyResnapshotRequired = event, gapCount == 1 { captured.fulfill() }
            }
        }
        defer {
            events.cancel()
            viewModel.stop()
        }
        let sentinel = " oversized recapture undo sentinel"
        let text = String(repeating: "x", count: 8_650_772 - sentinel.utf8.count) + sentinel
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(text, forType: .string))
        await fulfillment(of: [captured], timeout: 15)
        let item = try XCTUnwrap(viewModel.items.first { $0.plainText.hasSuffix(sentinel) })
        XCTAssertEqual(item.plainText.utf8.count, 8_650_772)
        await viewModel.delete(item)
        XCTAssertEqual(viewModel.undoableDeletionID, item.id)

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(text, forType: .string))
        await fulfillment(of: [recaptured], timeout: 15)

        XCTAssertEqual(gapCount, 2)
        XCTAssertEqual(viewModel.undoableDeletionID, item.id, "The UI has not learned about the newer copy")
        let revived = try await service.fetchHistoryItems(itemIDs: [item.id])
        XCTAssertTrue(revived.missingItemIDs.isEmpty, "The recopy revived the soft-deleted row in SQLite")
        XCTAssertEqual(revived.items.first?.useCount, item.useCount + 1)
        // Undo finds the row live again: nothing to restore, and no failure to report.
        await viewModel.undoPendingDeletion()
        XCTAssertNil(viewModel.undoableDeletionID)
        XCTAssertNil(viewModel.actionErrorMessage)
        await viewModel.handleEvent(try XCTUnwrap(deferredGap))
        XCTAssertEqual(viewModel.items.map(\.id), [item.id])
        XCTAssertEqual(viewModel.items.first?.useCount, item.useCount + 1)
        let stats = try await service.getStorageStats()
        XCTAssertEqual(stats.itemCount, 1, "One row owns the content; the recopy inserted no second row")
    }

    /// Real SQLite, search engine, and event delivery: a soft-deleted row leaves every search
    /// path at once, and Undo after a query change brings it back for the query on screen.
    func testRealStackSoftDeleteLeavesEverySearchAndUndoFollowsTheCurrentQuery() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-history-soft-delete-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("clipboard.db").path
        let seed = StorageService(databasePath: path)
        try await seed.open()
        for text in ["needle alpha", "needle beta", "other gamma"] {
            _ = try await seed.upsertItem(ClipboardMonitor.ClipboardContent(
                type: .text, plainText: text, payload: .none,
                appBundleID: nil, contentHash: "soft-delete-\(text)", sizeBytes: text.utf8.count
            ))
        }
        await seed.close()
        let pasteboard = NSPasteboard.withUniqueName()
        let privatePasteboardName = pasteboard.name.rawValue
        let service = RealClipboardService(
            databasePath: path,
            settingsStore: SettingsStore(suiteName: directory.appendingPathComponent("settings").path),
            monitorPasteboardName: privatePasteboardName,
            monitorPollingInterval: 60
        )
        addTeardownBlock {
            await service.stopAndWait()
            await MainActor.run {
                NSPasteboard(name: NSPasteboard.Name(privatePasteboardName)).releaseGlobally()
            }
            try? FileManager.default.removeItem(at: directory)
        }
        try await service.start()
        let viewModel = HistoryViewModel(service: service, settingsViewModel: SettingsViewModel(service: service))
        viewModel.configureTiming(.longUndoWindowRegressionTests)
        let events = Task { @MainActor in
            for await event in service.eventStream { await viewModel.handleEvent(event) }
        }
        defer {
            events.cancel()
            viewModel.stop()
        }
        await viewModel.load()
        viewModel.searchMode = .exact
        viewModel.searchQuery = "needle"
        viewModel.search()
        await waitUntil(timeout: 5) { viewModel.items.count == 2 && !viewModel.isLoading }
        let target = try XCTUnwrap(viewModel.items.first { $0.plainText == "needle alpha" })
        let kept = try XCTUnwrap(viewModel.items.first { $0.plainText == "needle beta" })
        // Warm the in-memory indexes so the deletion must reach them through the commit journal.
        for request in Self.searchesForAlpha {
            let page = try await service.search(query: request)
            XCTAssertTrue(page.hits.contains { $0.item.id == target.id }, "\(request.mode) \(request.query)")
        }

        await viewModel.delete(target)
        await waitUntil(timeout: 5) { viewModel.items.map(\.id) == [kept.id] && !viewModel.isLoading }
        XCTAssertEqual(viewModel.items.map(\.id), [kept.id])
        for request in Self.searchesForAlpha {
            let page = try await service.search(query: request)
            XCTAssertFalse(page.hits.contains { $0.item.id == target.id }, "\(request.mode) \(request.query) \(request.sortMode)")
        }
        let recent = try await service.fetchRecent(limit: 10, offset: 0)
        XCTAssertFalse(recent.contains { $0.id == target.id })

        viewModel.searchQuery = "gamma"
        viewModel.search()
        await waitUntil(timeout: 5) { viewModel.items.count == 1 && !viewModel.isLoading }
        await viewModel.undoPendingDeletion()
        await waitUntil(timeout: 5) { !viewModel.isLoading }
        XCTAssertEqual(viewModel.items.map(\.plainText), ["other gamma"], "The restored row does not match the query on screen")
        viewModel.searchQuery = "alpha"
        viewModel.search()
        await waitUntil(timeout: 5) { viewModel.items.map(\.id) == [target.id] && !viewModel.isLoading }
        XCTAssertEqual(viewModel.items.map(\.id), [target.id], "The restored row is searchable again")
        for request in Self.searchesForAlpha {
            let page = try await service.search(query: request)
            XCTAssertTrue(page.hits.contains { $0.item.id == target.id }, "restored: \(request.mode) \(request.query)")
        }
    }

    private static let searchesForAlpha: [SearchRequest] = [
        SearchRequest(query: "alpha", mode: .exact),
        SearchRequest(query: "al", mode: .exact, sortMode: .recent),
        SearchRequest(query: "al", mode: .exact, sortMode: .relevance),
        SearchRequest(query: "alpha", mode: .fuzzy),
        SearchRequest(query: "alpha", mode: .fuzzy, forceFullFuzzy: true),
        SearchRequest(query: "alpha", mode: .fuzzyPlus, forceFullFuzzy: true),
        SearchRequest(query: "alp.a", mode: .regex),
    ]

    func testRealHistoryPagesMergeDelayedCommitsAndQuitPersistsDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scopy-history-contract-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("clipboard.db").path
        let writer = StorageService(databasePath: path)
        try await writer.open()
        for index in 0..<700 {
            _ = try await writer.upsertItem(ClipboardMonitor.ClipboardContent(
                type: .text, plainText: "history contract \(index)", payload: .none,
                appBundleID: nil, contentHash: "history-contract-\(index)", sizeBytes: 20
            ))
        }
        let original = try await writer.fetchRecent(limit: 700, offset: 0)
        await writer.close()
        let service = ClipboardServiceFactory.create(databasePath: path,
            settingsStore: SettingsStore(suiteName: root.appendingPathComponent("settings").path),
            monitorPasteboardName: "scopy-history-contract-\(UUID())", monitorPollingInterval: 60)
        try await service.start()
        var commits: [CommittedHistoryChange] = []
        let events = Task { @MainActor in
            for await event in service.eventStream {
                if case .history(let commit) = event { commits.append(commit) }
            }
        }
        defer { events.cancel() }
        let client = InterceptingClipboardService(base: service)
        let viewModel = HistoryViewModel(service: client, settingsViewModel: SettingsViewModel(service: client))
        viewModel.configureTiming(.longUndoWindowRegressionTests)
        await viewModel.load()
        XCTAssertEqual(viewModel.items.map(\.id), original.prefix(50).map(\.id))
        let selected = original[10].id
        viewModel.selectedID = selected

        try await service.pin(itemID: original[200].id)
        _ = try await service.delete(itemID: original[3].id)
        await waitUntil(timeout: 2) { commits.count == 2 }
        await viewModel.loadMore()
        for commit in commits { await viewModel.handleEvent(.history(commit)) }
        await viewModel.handleEvent(.history(commits[0]))
        let firstPages = try await service.fetchRecent(limit: viewModel.items.count, offset: 0)
        XCTAssertEqual(viewModel.items.map(\.id), firstPages.map(\.id))

        // Pause a real, already-read page before its single UI commit. Newer events
        // must win even when the returned cursor and rows predate both writes.
        let gate = Gate()
        client.onFetchHistoryPage = { _, proceed in
            let page = try await proceed()
            await gate.wait()
            return page
        }
        let pagination = Task { await viewModel.loadMore() }
        await waitUntil(timeout: 2) { gate.entered == 1 }
        XCTAssertEqual(gate.entered, 1)
        try await service.pin(itemID: original[690].id)
        _ = try await service.delete(itemID: original[600].id)
        await waitUntil(timeout: 2) { commits.count == 4 }
        for commit in commits.dropFirst(2) { await viewModel.handleEvent(.history(commit)) }
        gate.open()
        await pagination.value
        client.onFetchHistoryPage = nil
        for _ in 0..<3 where viewModel.canLoadMore { await viewModel.loadMore() }

        let authoritative = try await service.fetchRecent(limit: 1000, offset: 0)
        XCTAssertEqual(viewModel.items.map(\.id), authoritative.map(\.id))
        XCTAssertEqual(authoritative.count, 698)
        XCTAssertEqual(Set(viewModel.pinnedItems.map(\.id)), [original[200].id, original[690].id])
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertEqual(viewModel.selectedID, selected)
        let deleted = try XCTUnwrap(viewModel.items.first { $0.id == selected })
        await viewModel.delete(deleted)
        XCTAssertEqual(viewModel.undoableDeletionID, selected)
        // Quit inside the Undo window: the committed soft delete persists without any flush.
        viewModel.stop()
        await service.stopAndWait()
        let reopened = StorageService(databasePath: path)
        try await reopened.open()
        let persisted = try await reopened.fetchRecent(limit: 1000, offset: 0)
        XCTAssertFalse(persisted.contains { $0.id == selected })
        XCTAssertEqual(persisted.count, 697)
        await reopened.close()
        XCTAssertEqual(try Self.physicalRowCount(path), 700, "Soft-deleted rows wait for the next start")

        // The next start purges every row whose Undo ended with the previous session.
        let restarted = ClipboardServiceFactory.create(databasePath: path,
            settingsStore: SettingsStore(suiteName: root.appendingPathComponent("settings").path),
            monitorPasteboardName: "scopy-history-contract-\(UUID())", monitorPollingInterval: 60)
        try await restarted.start()
        let undo = try await restarted.undoDelete(itemID: selected)
        XCTAssertEqual(undo.missingItemIDs, [selected], "A purged row cannot be restored")
        await restarted.stopAndWait()
        XCTAssertEqual(try Self.physicalRowCount(path), 697)
    }

    private static func physicalRowCount(_ path: String) throws -> Int {
        let connection = try SQLiteConnection(path: path, flags: SQLITE_OPEN_READONLY)
        defer { connection.close() }
        let statement = try connection.prepare("SELECT COUNT(*) FROM clipboard_items")
        XCTAssertTrue(try statement.step())
        return statement.columnInt(0)
    }

    // MARK: - Search refreshes

    func testClearUpdatesACompleteFilteredTotalWithoutUsingTheGlobalSurvivorCount() async throws {
        let stack = try await unstartedStack()
        let matchingPinned = try await stack.insert("needle pinned", pinned: true, lastUsedAt: Date().addingTimeInterval(-1))
        _ = try await stack.insert("unrelated pinned", pinned: true, lastUsedAt: Date().addingTimeInterval(-2))
        _ = try await stack.insert("needle removed")
        try await stack.start()
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .exact)
        XCTAssertEqual(viewModel.totalCount, 2)

        try await stack.client.clearAll()
        await viewModel.handleEvent(try await stack.nextHistoryEvent())

        XCTAssertEqual(viewModel.items.map(\.id), [matchingPinned.id])
        XCTAssertEqual(viewModel.totalCount, 1, "Only one of the two global survivors matches the query")
        XCTAssertFalse(viewModel.canLoadMore)
    }

    /// "ndlmtch" is a fuzzy subsequence of "needle match" that no FTS token, substring or recent
    /// cache scan finds, so the engine's staged first page is empty and only the refine finds it.
    func testEmptyStagedPrefilterIsNotPublishedWhileRefineIsPending() async throws {
        let stack = try await unstartedStack()
        let filler = try await insertHeavyFiller(stack)
        let other = try await stack.insert("other", lastUsedAt: Date().addingTimeInterval(-2))
        let match = try await stack.insert("needle match", lastUsedAt: Date().addingTimeInterval(-1))
        try await stack.start()
        let refine = Gate()
        stack.client.onSearch = { request, proceed in
            guard request.forceFullFuzzy else { return try await proceed() }
            await refine.wait()
            throw InterceptingClipboardService.InjectedFailure()
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        await viewModel.load()
        let recent = [match.id, other.id, filler.id]
        let revision = viewModel.projectionGeneration

        viewModel.searchMode = .fuzzy
        viewModel.searchQuery = "ndlmtch"
        viewModel.search()
        await waitUntil(timeout: 5) { refine.entered == 1 }
        let staged = try await stack.client.base.search(query: SearchRequest(query: "ndlmtch", mode: .fuzzy))
        XCTAssertEqual(staged.coverage, .stagedRefine)
        XCTAssertTrue(staged.hits.isEmpty, "The real prefilter found nothing")

        XCTAssertEqual(viewModel.items.map(\.id), recent, "The empty prefilter page is not published")
        XCTAssertEqual(viewModel.projectionGeneration, revision)
        XCTAssertTrue(viewModel.isLoading, "Loading lasts until the refine lands")

        viewModel.selectedID = other.id
        refine.open()
        await waitForSearchToFinish(in: viewModel)
        XCTAssertEqual(viewModel.items.map(\.id), recent)
        XCTAssertEqual(viewModel.selectedID, other.id)
        XCTAssertNotNil(viewModel.fetchFailureMessage)
        XCTAssertEqual(viewModel.searchCoverage, .incomplete)
        stack.client.onSearch = nil
        viewModel.search()
        await waitUntil(timeout: 5) { viewModel.searchCoverage == .complete && !viewModel.isLoading }
        XCTAssertEqual(viewModel.items.map(\.id), [match.id])
        XCTAssertEqual(viewModel.projectionGeneration, revision + 1, "The refine replaces the rows once")
        XCTAssertEqual(viewModel.searchCoverage, .complete)
    }

    func testNewItemRefreshesActiveSemanticSearchWithoutDisturbingSelectionOrScroll() async throws {
        let stack = try await makeStack { _ = try await $0.insert("needle original") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        await viewModel.load()
        try await search(viewModel, stack, "needle", mode: .exact)
        let original = try XCTUnwrap(viewModel.items.first)

        viewModel.selectedID = original.id
        viewModel.scrollDidStart()
        let newItem = try await stack.capture("new needle result")
        let refreshed = expectation(description: "Active search projection refreshed")
        withObservationTracking {
            _ = viewModel.projectionGeneration
        } onChange: {
            refreshed.fulfill()
        }

        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await fulfillment(of: [refreshed], timeout: 2.0)

        XCTAssertEqual(Set(viewModel.items.map(\.id)), [original.id, newItem.id])
        XCTAssertEqual(viewModel.selectedID, original.id)
        XCTAssertTrue(viewModel.isScrolling)
        XCTAssertEqual(stack.client.searchRequests.count, 2)
    }

    func testNewItemJoiningAFilteredListCountsOnceAndKeepsTheOldestRowReachable() async throws {
        let stack = try await unstartedStack()
        let items = try await stack.insertItems(HistoryViewModel.initialPageSize + 1).map(\.id)
        try await stack.start()
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        await viewModel.load()
        viewModel.typeFilter = .text
        try await search(viewModel, stack)
        XCTAssertEqual(viewModel.loadedCount, HistoryViewModel.initialPageSize)

        let newItem = try await stack.capture("new")
        let insertion = try await stack.nextHistoryEvent()
        await viewModel.handleEvent(insertion)
        await viewModel.handleEvent(insertion)

        XCTAssertEqual(viewModel.items.first?.id, newItem.id)
        XCTAssertEqual(viewModel.loadedCount, HistoryViewModel.initialPageSize + 1)
        XCTAssertEqual(viewModel.totalCount, -1, "The engine leaves the total unknown while more rows exist")
        XCTAssertTrue(viewModel.canLoadMore)
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.items.last?.id, items.last)
        XCTAssertEqual(viewModel.loadedCount, items.count + 1, "The new row is listed once")
        XCTAssertEqual(viewModel.totalCount, items.count + 1)
        XCTAssertFalse(viewModel.canLoadMore)
    }

    func testHistoryChangesDuringADeepSearchKeepTheLoadedDepthAndPageInOrder() async throws {
        let pageDepth = Self.firstTwoPages
        let stack = try await makeStack { _ = try await $0.insertItems(pageDepth + 20, prefix: "needle") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .fuzzy)
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.loadedCount, pageDepth)

        // The refresh for a capture is held in flight; a page requested meanwhile waits for it.
        let refresh = Gate()
        var holdsNextSearch = true
        stack.client.onSearch = { _, proceed in
            if holdsNextSearch {
                holdsNextSearch = false
                await refresh.wait()
            }
            return try await proceed()
        }
        let captured = try await stack.capture("needle")
        let refreshing = Task { await viewModel.handleEvent(try await stack.nextHistoryEvent()) }
        await waitUntil(timeout: 5) { refresh.entered == 1 }
        let requestCount = stack.client.searchRequests.count
        let paging = Task { await viewModel.loadMore() }
        await Task.yield() // the main-actor task runs up to its wait on the paging slot
        refresh.open()
        _ = await refreshing.result
        await paging.value

        XCTAssertEqual(stack.client.searchRequests.count, requestCount, "Paging waited instead of reading an offset the capture moved")
        XCTAssertEqual(stack.client.searchRequests.last?.offset, 0)
        XCTAssertEqual(stack.client.searchRequests.last?.limit, pageDepth)
        XCTAssertEqual(viewModel.loadedCount, pageDepth, "The capture joins without collapsing the paged rows")
        XCTAssertEqual(viewModel.items.first?.id, captured.id)

        let deleted = viewModel.items[pageDepth - 10]
        _ = try await stack.client.delete(itemID: deleted.id)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await viewModel.loadMore()
        await waitForSearchToFinish(in: viewModel)

        XCTAssertEqual(viewModel.loadedCount, pageDepth - 1, "A deletion keeps the paged rows too")
        XCTAssertFalse(viewModel.items.contains { $0.id == deleted.id })
        await viewModel.loadMore()
        let ranking = try await fullRanking(stack)
        XCTAssertEqual(ranking.count, pageDepth + 20)
        XCTAssertTrue(viewModel.items.map(\.id) == ranking, "The next page continues where the refresh ended")
    }

    func testFailedEventDrivenSearchKeepsRowsButMarksCoverageIncomplete() async throws {
        let stack = try await makeStack { _ = try await $0.insert("needle original") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        await viewModel.load()
        try await search(viewModel, stack, "needle", mode: .exact)
        let original = try XCTUnwrap(viewModel.items.first)

        viewModel.selectedID = original.id
        viewModel.scrollDidStart()
        stack.client.onSearch = { _, _ in throw InterceptingClipboardService.InjectedFailure() }
        _ = try await stack.capture("new needle result")
        let coverageChanged = expectation(description: "Failed refresh becomes incomplete")
        withObservationTracking {
            _ = viewModel.searchCoverage
        } onChange: {
            coverageChanged.fulfill()
        }

        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await fulfillment(of: [coverageChanged], timeout: 2.0)

        XCTAssertEqual(viewModel.items.map(\.id), [original.id])
        XCTAssertEqual(viewModel.selectedID, original.id)
        XCTAssertTrue(viewModel.isScrolling)
        XCTAssertEqual(viewModel.searchCoverage, .incomplete)
        XCTAssertEqual(viewModel.primarySearchStatusLabel, "Partial")
    }

    func testFailedEventDrivenRefreshCannotLeaveStagedCoverageTerminal() async throws {
        let stack = try await makeStack {
            _ = try await self.insertHeavyFiller($0)
            _ = try await $0.insert("needle original")
        }
        let refine = Gate()
        stack.client.onSearch = { request, proceed in
            guard request.forceFullFuzzy else { return try await proceed() }
            await refine.wait()
            throw InterceptingClipboardService.InjectedFailure()
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        defer { refine.open() }

        viewModel.searchMode = .fuzzy
        viewModel.searchQuery = "needle"
        viewModel.search()
        await waitUntil(timeout: 5) { refine.entered == 1 }
        XCTAssertEqual(viewModel.searchCoverage, .stagedRefine)

        stack.client.onSearch = { _, _ in throw InterceptingClipboardService.InjectedFailure() }
        _ = try await stack.capture("another needle")
        let coverageChanged = expectation(description: "Staged refresh failure becomes incomplete")
        withObservationTracking {
            _ = viewModel.searchCoverage
        } onChange: {
            coverageChanged.fulfill()
        }

        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await fulfillment(of: [coverageChanged], timeout: 2.0)

        XCTAssertEqual(viewModel.searchCoverage, .incomplete)
        XCTAssertNotEqual(viewModel.primarySearchStatusLabel, "Calibrating")
    }

    func testFailedRefineBecomesIncompleteAndRetryRecovers() async throws {
        let stack = try await makeStack {
            _ = try await self.insertHeavyFiller($0)
            _ = try await $0.insertItems(60, prefix: "needle")
        }
        let refine = Gate()
        stack.client.onSearch = { request, proceed in
            guard request.forceFullFuzzy else { return try await proceed() }
            await refine.wait()
            throw InterceptingClipboardService.InjectedFailure()
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        defer { refine.open() }

        viewModel.searchMode = .fuzzy
        viewModel.searchQuery = "needle"
        viewModel.search()
        await waitUntil(timeout: 5) { refine.entered == 1 }
        XCTAssertTrue(viewModel.searchCoverage.isStagedRefine)
        let selected = try XCTUnwrap(viewModel.items.first).id
        viewModel.selectedID = selected
        viewModel.scrollDidStart()

        let coverageChanged = expectation(description: "Refine failure reached terminal coverage")
        withObservationTracking {
            _ = viewModel.searchCoverage
        } onChange: {
            coverageChanged.fulfill()
        }

        refine.open()
        await fulfillment(of: [coverageChanged], timeout: 2.0)

        XCTAssertEqual(viewModel.searchCoverage, .incomplete)
        XCTAssertEqual(viewModel.primarySearchStatusLabel, "Partial")
        XCTAssertEqual(
            viewModel.searchCoverageHint,
            "Results are incomplete; order and coverage may be partial."
        )
        XCTAssertTrue(viewModel.searchStatusSummary.contains("Coverage: Partial"))
        XCTAssertEqual(viewModel.selectedID, selected)
        XCTAssertTrue(viewModel.isScrolling)

        stack.client.onSearch = nil
        viewModel.search()
        // Loading ends with the staged page; the refine lands after it.
        await waitUntil(timeout: 5) { viewModel.searchCoverage == .complete }

        XCTAssertEqual(viewModel.searchCoverage, .complete)
        XCTAssertTrue(stack.client.searchRequests.last?.forceFullFuzzy == true)
        XCTAssertEqual(viewModel.selectedID, selected)
        XCTAssertTrue(viewModel.isScrolling)
    }

    // MARK: - Order changes between pages

    /// Each change moves a row across the end of the loaded page before the next page is read.
    func testPagingAfterRowsChangePlacesListsEveryRowOnceInOrder() async throws {
        enum Change: CaseIterable { case unpinOldest, copyOldest, pinOldest }
        for query in ["needle", ""] {
            for change in Change.allCases {
                let stack = try await makeStack {
                    _ = try await $0.insertItems(Self.initialPage + 1, prefix: "needle", pinned: change == .unpinOldest ? [Self.initialPage] : [])
                }
                let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
                viewModel.ftsSortMode = .recent
                if query.isEmpty { viewModel.typeFilter = .text }
                try await search(viewModel, stack, query)
                XCTAssertEqual(viewModel.loadedCount, Self.initialPage)
                let ranking = try await fullRanking(stack)
                let oldest = try XCTUnwrap(change == .unpinOldest ? ranking.first : ranking.last)

                switch change {
                case .unpinOldest: try await stack.client.unpin(itemID: oldest)
                case .copyOldest: try await stack.client.copyToClipboard(itemID: oldest)
                case .pinOldest: try await stack.client.pin(itemID: oldest)
                }
                await viewModel.handleEvent(try await stack.nextHistoryEvent())
                while viewModel.canLoadMore { await viewModel.loadMore() }

                let expected = try await fullRanking(stack)
                XCTAssertEqual(expected.count, Self.initialPage + 1)
                XCTAssertEqual(viewModel.items.map(\.id), expected, "\(change), query '\(query)'")
            }
        }
    }

    /// The commit is in the next page's snapshot, but its event has not arrived.
    func testAPageReadAfterAnUnseenCommitIsNotAppendedToOlderRows() async throws {
        let stack = try await makeStack {
            _ = try await $0.insertItems(Self.initialPage + 1, prefix: "needle", pinned: [Self.initialPage])
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        viewModel.ftsSortMode = .recent
        try await search(viewModel, stack, "needle")
        let pinned = try XCTUnwrap(viewModel.items.first?.id)
        try await stack.client.unpin(itemID: pinned)
        while viewModel.canLoadMore { await viewModel.loadMore() }

        let expected = try await fullRanking(stack)
        XCTAssertEqual(viewModel.items.map(\.id), expected)
    }

    func testAFilterResultReadBeforeANewCaptureDoesNotDropIt() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(3) }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        stack.client.onSearch = { _, proceed in
            let page = try await proceed()
            stack.client.onSearch = nil
            _ = try await stack.capture("captured meanwhile")
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            return page
        }
        viewModel.typeFilter = .text
        viewModel.search()
        await waitUntil(timeout: 5) { stack.client.searchRequests.count >= 2 && !viewModel.isLoading }

        XCTAssertEqual(viewModel.items.map(\.plainText), ["captured meanwhile", "item 0", "item 1", "item 2"])
    }

    func testACaptureDuringAFilteredReplacementSurvivesIt() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(Self.initialPage + 20) }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        viewModel.typeFilter = .text
        try await search(viewModel, stack)
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.loadedCount, Self.initialPage + 20)
        stack.client.onSearch = { _, proceed in
            let page = try await proceed()
            stack.client.onSearch = nil
            _ = try await stack.capture("captured meanwhile")
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            return page
        }
        let searches = stack.client.searchRequests.count

        // Deleting a row reads the loaded rows again.
        await viewModel.delete(try XCTUnwrap(viewModel.items.last))
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await waitUntil(timeout: 5) { stack.client.searchRequests.count >= searches + 2 && !viewModel.isLoading }
        await waitUntil(timeout: 5) { viewModel.items.first?.plainText == "captured meanwhile" }

        XCTAssertEqual(viewModel.items.first?.plainText, "captured meanwhile")
        XCTAssertEqual(viewModel.loadedCount, Self.initialPage + 20)
    }

    func testACaptureWhileAFilteredPageMountsSurvivesIt() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(Self.initialPage + 120) }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        viewModel.typeFilter = .text
        try await search(viewModel, stack)
        // A commit after the first page makes the next one read everything from the top.
        _ = try await stack.capture("first capture")
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        var secondCapture: ClipboardEvent?
        stack.client.onSearch = { _, proceed in
            let page = try await proceed()
            stack.client.onSearch = nil
            _ = try await stack.capture("second capture")
            secondCapture = try await stack.nextHistoryEvent()
            return page
        }

        let more = Task { await viewModel.loadMore() }
        await waitUntil(timeout: 5) { viewModel.loadedCount > Self.initialPage + 1 }
        await viewModel.handleEvent(try XCTUnwrap(secondCapture))
        await more.value
        await waitUntil(timeout: 5) { viewModel.loadedCount == Self.initialPage + 122 }

        XCTAssertEqual(viewModel.items.prefix(2).map(\.plainText), ["second capture", "first capture"])
        XCTAssertEqual(viewModel.loadedCount, Self.initialPage + 122)
    }

    func testUndoOfARowPastAFilteredPageLeavesItToItsPage() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(Self.initialPage + 2) }
        let viewModel = makeViewModel(stack)
        await viewModel.load()
        await viewModel.loadMore()
        let all = viewModel.items.map(\.id)
        XCTAssertEqual(all.count, Self.initialPage + 2)
        await viewModel.delete(try XCTUnwrap(viewModel.items.last))
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        viewModel.typeFilter = .text
        try await search(viewModel, stack)
        XCTAssertEqual(viewModel.loadedCount, Self.initialPage)

        await viewModel.undoPendingDeletion()
        XCTAssertEqual(viewModel.items.map(\.id), Array(all.prefix(Self.initialPage)))
        while viewModel.canLoadMore { await viewModel.loadMore() }
        XCTAssertEqual(viewModel.items.map(\.id), all)
    }

    /// A short exact search covers the 2,000 most recent rows.
    func testUsingARowOutsideTheRecentRangeRefreshesARecentOnlySearch() async throws {
        let stack = try await makeStack {
            try await $0.insertItems(1_999)
            try await $0.insert("zz A", lastUsedAt: Date().addingTimeInterval(-5_000))
            try await $0.insert("zz B", lastUsedAt: Date().addingTimeInterval(-6_000))
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "zz")
        XCTAssertEqual(viewModel.items.map(\.plainText), ["zz A"])
        let outside = try await stack.client.base.search(query: SearchRequest(query: "zz B", mode: .exact, limit: 5, offset: 0))

        try await stack.client.copyToClipboard(itemID: try XCTUnwrap(outside.hits.first?.item.id))
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await waitUntil(timeout: 5) { viewModel.items.map(\.plainText) == ["zz B"] }

        XCTAssertEqual(viewModel.items.map(\.plainText), ["zz B"])
    }

    private static let initialPage = HistoryViewModel.initialPageSize

    // MARK: - Search snapshots and evidence

    func testSearchSnapshotKeepsACommitReceivedDuringItsReadAtItsActualVersion() async throws {
        let stack = try await makeStack { _ = try await $0.insert("needle") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        let recent = try await stack.client.base.fetchRecent(limit: 1, offset: 0)
        let unpinned = try XCTUnwrap(recent.first)
        stack.client.onSearch = { _, proceed in
            let page = try await proceed()
            stack.client.onSearch = nil
            // Commits that land after the search's snapshot and before it reaches the view model.
            try await stack.client.pin(itemID: unpinned.id)
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            try await stack.client.copyToClipboard(itemID: unpinned.id)
            await viewModel.handleEvent(try await stack.nextHistoryEvent())
            return page
        }
        try await search(viewModel, stack, "needle", mode: .exact)

        XCTAssertEqual(viewModel.items.map(\.id), [unpinned.id])
        XCTAssertEqual(viewModel.items.first?.isPinned, true)
        XCTAssertEqual(viewModel.items.first?.useCount, unpinned.useCount + 1)
        XCTAssertEqual(stack.client.searchRequests.count, 1, "Pin and use metadata do not change search membership")
        XCTAssertNotNil(viewModel.searchMatchContext(for: unpinned.id), "Metadata changes leave searchable content and evidence intact")
        await viewModel.handleEvent(.history(CommittedHistoryChange(
            mutationSeq: 0, totalCount: 1, change: .itemsChanged([unpinned], kind: .pin)
        )))
        XCTAssertEqual(viewModel.items.first?.isPinned, true, "A commit older than the snapshot changes nothing")
    }

    /// The engine returns each row once; the interception repeats a hit to keep the view model's
    /// own de-duplication honest.
    func testSearchPageWithARepeatedHitShowsTheRowOnce() async throws {
        let stack = try await unstartedStack()
        _ = try await stack.insert("needle other", lastUsedAt: Date().addingTimeInterval(-2))
        let repeated = try await stack.insert("needle repeated", lastUsedAt: Date().addingTimeInterval(-1))
        try await stack.start()
        stack.client.onSearch = { _, proceed in
            let page = try await proceed()
            return SearchResultPage(
                hits: [page.hits[0]] + page.hits, total: page.total, hasMore: page.hasMore,
                coverage: page.coverage, mutationSeq: page.mutationSeq
            )
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .exact)

        XCTAssertEqual(viewModel.items.count, 2)
        XCTAssertEqual(Set(viewModel.items.map(\.id)).count, 2)
        XCTAssertTrue(viewModel.items.contains { $0.id == repeated.id })
        XCTAssertNotNil(viewModel.searchMatchContext(for: viewModel.items[0].id))
    }

    /// The rows are deleted for real; the single commit naming all ten is synthetic, as a cleanup
    /// publishes it.
    func testBulkRemovalDuringSearchAppliesTheEvidenceMapOnce() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(40, prefix: "needle") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .exact)
        XCTAssertEqual(viewModel.searchMatchContexts.count, 40)
        let removed = viewModel.items.prefix(10).map(\.id)
        let applied = viewModel.rowLiveState.evidenceReplacementCountForTesting
        for id in removed { _ = try await stack.client.base.delete(itemID: id) }

        await viewModel.handleEvent(try await stack.syntheticCommit(.itemsRemoved(removed)))

        XCTAssertEqual(viewModel.rowLiveState.evidenceReplacementCountForTesting, applied + 1)
        XCTAssertEqual(viewModel.searchMatchContexts.count, 30)
        XCTAssertTrue(removed.allSatisfy { viewModel.searchMatchContext(for: $0) == nil })
    }

    // MARK: - Search pagination

    func testSearchKeepsThumbnailCompletedBeforeItsBufferedRowAppears() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(125, prefix: "needle") }
        let model = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(model, stack, "needle", mode: .exact)
        let path = "/tmp/ready-during-search.png"
        var lastID: UUID?
        stack.client.onSearch = { request, proceed in
            let page = try await proceed()
            let item = try XCTUnwrap(page.hits.last?.item)
            lastID = item.id
            XCTAssertNil(model.itemForDisplay(id: item.id))
            await model.handleEvent(.thumbnailUpdated(
                itemID: item.id, expectedType: item.type,
                expectedContentHash: item.contentHash, thumbnailPath: path
            ))
            return page
        }
        defer { stack.client.onSearch = nil }

        await model.loadMore()
        let id = try XCTUnwrap(lastID)
        XCTAssertEqual(model.itemForDisplay(id: id)?.thumbnailPath, path)
        XCTAssertEqual(model.items.count, 125)
        XCTAssertNotNil(model.searchMatchContext(for: id))
    }

    func testSearchPaginationYieldsWithCompleteEvidenceAndPreservesOrderAndSelection() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(Self.firstTwoPages + 25, prefix: "needle") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .exact)
        let ranking = try await fullRanking(stack)
        XCTAssertEqual(ranking.count, Self.firstTwoPages + 25)
        viewModel.selectedID = ranking[12]
        viewModel.scrollDidStart()

        let pagination = Task { await viewModel.loadMore() }
        await waitForNextItemsRevision(in: viewModel)
        XCTAssertGreaterThan(viewModel.loadedCount, 50)
        XCTAssertLessThan(viewModel.loadedCount, Self.firstTwoPages)
        XCTAssertTrue(viewModel.isLoading)
        XCTAssertTrue(viewModel.canLoadMore)
        XCTAssertTrue(viewModel.items.allSatisfy { viewModel.searchMatchContext(for: $0.id) != nil })

        // Another caller must await the buffered page rather than fetch overlapping rows.
        await viewModel.loadMore()
        await pagination.value
        XCTAssertEqual(stack.client.searchRequests.map(\.offset), [0, 50])
        XCTAssertTrue(viewModel.items.map(\.id) == Array(ranking.prefix(Self.firstTwoPages)))
        XCTAssertEqual(viewModel.searchMatchContexts.count, Self.firstTwoPages)
        XCTAssertEqual(viewModel.selectedID, ranking[12])
        XCTAssertTrue(viewModel.isScrolling)

        await viewModel.loadMore()
        XCTAssertTrue(viewModel.items.map(\.id) == ranking)
        XCTAssertEqual(viewModel.searchMatchContexts.count, ranking.count)
        XCTAssertEqual(viewModel.totalCount, ranking.count)
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testCalibratedFuzzyPaginationNeverReturnsToPrefilterOrdering() async throws {
        for mode in [SearchMode.fuzzy, .fuzzyPlus] {
            let stack = try await makeStack {
                _ = try await self.insertHeavyFiller($0)
                _ = try await $0.insertItems(Self.firstTwoPages + 25, prefix: "needle")
            }
            let refine = Gate()
            stack.client.onSearch = { request, proceed in
                if request.forceFullFuzzy { await refine.wait() }
                return try await proceed()
            }
            let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
            viewModel.searchMode = mode
            viewModel.searchQuery = "needle"
            viewModel.search()
            await waitUntil(timeout: 5) { refine.entered == 1 }
            XCTAssertEqual(viewModel.searchCoverage, .stagedRefine, "\(mode)")
            let refined = expectation(description: "Full ranking published for \(mode)")
            withObservationTracking {
                _ = viewModel.searchCoverage
            } onChange: {
                refined.fulfill()
            }
            refine.open()
            await fulfillment(of: [refined], timeout: 5.0)
            await waitForSearchToFinish(in: viewModel)
            let ranking = try await fullRanking(stack)
            XCTAssertEqual(ranking.count, Self.firstTwoPages + 25)
            XCTAssertTrue(viewModel.items.map(\.id) == Array(ranking.prefix(50)), "\(mode)")

            await viewModel.loadMore()
            XCTAssertEqual(viewModel.searchCoverage, .complete)
            XCTAssertTrue(viewModel.items.map(\.id) == Array(ranking.prefix(Self.firstTwoPages)), "\(mode)")
            XCTAssertEqual(viewModel.searchMatchContexts.count, Self.firstTwoPages)
            await viewModel.loadMore()
            XCTAssertTrue(viewModel.items.map(\.id) == ranking, "\(mode)")
            XCTAssertEqual(stack.client.searchRequests.map(\.offset), [0, 0, HistoryViewModel.initialPageSize, Self.firstTwoPages])
            XCTAssertTrue(stack.client.searchRequests.dropFirst().allSatisfy(\.forceFullFuzzy))
            XCTAssertFalse(viewModel.canLoadMore)
        }
    }

    /// Recency sort gives the staged prefilter and the full ranking the same order; the
    /// interception then moves the selected row into the tail, as a relevance refine can.
    func testRefinedPaginationYieldsAndPreservesSelectionMovedIntoTail() async throws {
        let stack = try await unstartedStack()
        _ = try await insertHeavyFiller(stack)
        let results = try await stack.insertItems(Self.firstTwoPages, prefix: "needle").map(\.id)
        try await stack.start()
        var timing = HistoryViewModel.Timing.immediateRegressionTests
        timing.refineLongQueryDelayNs = 60_000_000_000
        let viewModel = makeViewModel(stack, timing: timing)
        viewModel.ftsSortMode = .recent
        try await search(viewModel, stack, "needle", mode: .fuzzy)
        XCTAssertEqual(viewModel.searchCoverage, .stagedRefine)
        XCTAssertTrue(viewModel.items.map(\.id) == Array(results.prefix(50)))
        let selected = results[12]
        viewModel.selectedID = selected
        viewModel.scrollDidStart()

        // The full search moves the selected row out of the first visible prefix.
        var reordered = results
        reordered.insert(reordered.remove(at: 12), at: 110)
        stack.client.onSearch = { request, proceed in
            let page = try await proceed()
            guard request.forceFullFuzzy else { return page }
            XCTAssertTrue(page.hits.map(\.item.id) == results, "The real ranking matches the staged order")
            var hits = page.hits
            hits.insert(hits.remove(at: 12), at: 110)
            return SearchResultPage(
                hits: hits, total: page.total, hasMore: page.hasMore,
                coverage: page.coverage, mutationSeq: page.mutationSeq
            )
        }
        let pagination = Task { await viewModel.loadMore() }
        await waitForNextItemsRevision(in: viewModel)
        XCTAssertGreaterThan(viewModel.loadedCount, 50)
        XCTAssertLessThan(viewModel.loadedCount, Self.firstTwoPages)
        XCTAssertTrue(viewModel.items.map(\.id) == Array(results.prefix(viewModel.loadedCount)))
        XCTAssertEqual(viewModel.searchMatchContexts.count, viewModel.loadedCount)
        XCTAssertTrue(Array(viewModel.items.prefix(50)).map(\.id) == Array(results.prefix(50)),
                      "Keep every staged row present so AppKit can preserve the visible scroll anchor")
        await viewModel.selectCurrent()
        XCTAssertEqual(stack.client.copiedItemIDs, [selected])
        XCTAssertEqual(viewModel.selectedID, selected)
        XCTAssertTrue(viewModel.isLoading)
        XCTAssertTrue(viewModel.canLoadMore, "Buffered rows must remain reachable even on the final page")

        await pagination.value
        XCTAssertEqual(stack.client.searchRequests.count, 2)
        XCTAssertEqual(stack.client.searchRequests.last?.offset, 0)
        XCTAssertEqual(stack.client.searchRequests.last?.limit, Self.firstTwoPages)
        XCTAssertTrue(stack.client.searchRequests.last?.forceFullFuzzy == true)
        XCTAssertTrue(viewModel.items.map(\.id) == reordered)
        XCTAssertEqual(Set(viewModel.searchMatchContexts.keys), Set(reordered))
        XCTAssertEqual(viewModel.selectedID, selected)
        XCTAssertEqual(viewModel.searchCoverage, .complete)
        XCTAssertTrue(viewModel.isScrolling)
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testIdenticalRefinedPrefixUpdatesTotalsWithoutRebuildingRows() async throws {
        let stack = try await makeStack {
            _ = try await self.insertHeavyFiller($0)
            _ = try await $0.insertItems(49, prefix: "needle")
            _ = try await $0.insert("needle " + String(repeating: "long ", count: 2500))
        }
        let refine = Gate()
        stack.client.onSearch = { request, proceed in
            if request.forceFullFuzzy { await refine.wait() }
            return try await proceed()
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        viewModel.ftsSortMode = .recent
        viewModel.searchMode = .fuzzy
        viewModel.searchQuery = "needle"
        viewModel.search()
        await waitUntil(timeout: 5) { refine.entered == 1 && !viewModel.isLoading }
        XCTAssertEqual(viewModel.searchCoverage, .stagedRefine)
        XCTAssertEqual(viewModel.items.count, 50)
        // Resolve the long, visible row before the full ranking arrives. Its evidence
        // may change on refine, but the unchanged projection must keep its identity.
        let long = try XCTUnwrap(viewModel.items.first { $0.plainText.hasPrefix("needle long") })
        let token = HistoryRowLiveStateFanout.RegistrationToken(itemID: long.id)
        viewModel.rowLiveState.register(token) { _ in }
        defer { viewModel.rowLiveState.unregister(token) }
        await waitUntil(timeout: 2) { viewModel.searchMatchContext(for: long.id) != nil }
        XCTAssertNotNil(viewModel.searchMatchContext(for: long.id))
        let revision = viewModel.projectionGeneration
        let refined = expectation(description: "Refine completes")
        withObservationTracking {
            _ = viewModel.searchCoverage
        } onChange: {
            refined.fulfill()
        }
        // What the List body reads: an identical refine that only settles the total must not
        // invalidate it.
        let listInputsInvalidated = expectation(description: "List inputs invalidated")
        listInputsInvalidated.isInverted = true
        withObservationTracking {
            _ = viewModel.pinnedItems
            _ = viewModel.unpinnedItems
            _ = viewModel.canLoadMore
        } onChange: {
            listInputsInvalidated.fulfill()
        }
        refine.open()
        await fulfillment(of: [refined], timeout: 5.0)
        await fulfillment(of: [listInputsInvalidated], timeout: 0.05)
        XCTAssertEqual(viewModel.projectionGeneration, revision)
        XCTAssertEqual(viewModel.totalCount, 50)
        XCTAssertEqual(viewModel.searchCoverage, .complete)
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertEqual(viewModel.searchMatchContexts.count, 50)
    }

    func testChangingSearchDuringPageApplicationDiscardsRemainingRowsAndEvidence() async throws {
        let stack = try await makeStack {
            _ = try await $0.insertItems(Self.firstTwoPages + 25, prefix: "needle")
            _ = try await $0.insertItems(3, prefix: "replacement")
        }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .exact)

        let pagination = Task { await viewModel.loadMore() }
        await waitForNextItemsRevision(in: viewModel)
        XCTAssertGreaterThan(viewModel.loadedCount, 50)
        XCTAssertLessThan(viewModel.loadedCount, Self.firstTwoPages)
        try await search(viewModel, stack, "replacement", mode: .exact)
        await pagination.value

        let replacements = try await fullRanking(stack)
        XCTAssertEqual(replacements.count, 3)
        XCTAssertEqual(viewModel.items.map(\.id), replacements)
        XCTAssertEqual(Set(viewModel.searchMatchContexts.keys), Set(replacements))
        XCTAssertEqual(viewModel.totalCount, 3)
        XCTAssertEqual(viewModel.searchCoverage, .complete)
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testChangingSearchDuringRefinedPaginationDiscardsThePendingRanking() async throws {
        let stack = try await makeStack {
            _ = try await self.insertHeavyFiller($0)
            _ = try await $0.insertItems(Self.firstTwoPages + 25, prefix: "needle")
            _ = try await $0.insertItems(3, prefix: "replacement")
        }
        var timing = HistoryViewModel.Timing.immediateRegressionTests
        timing.refineLongQueryDelayNs = 60_000_000_000
        let viewModel = makeViewModel(stack, timing: timing)
        try await search(viewModel, stack, "needle", mode: .fuzzy)
        XCTAssertEqual(viewModel.searchCoverage, .stagedRefine)

        let pagination = Task { await viewModel.loadMore() }
        await waitForNextItemsRevision(in: viewModel)
        XCTAssertGreaterThan(viewModel.loadedCount, 50)
        XCTAssertLessThan(viewModel.loadedCount, Self.firstTwoPages)
        try await search(viewModel, stack, "replacement", mode: .exact)
        await pagination.value

        let replacements = try await fullRanking(stack)
        XCTAssertEqual(replacements.count, 3)
        XCTAssertEqual(viewModel.items.map(\.id), replacements)
        XCTAssertEqual(Set(viewModel.searchMatchContexts.keys), Set(replacements))
        XCTAssertEqual(viewModel.searchCoverage, .complete)
        XCTAssertFalse(viewModel.canLoadMore)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testDeletingBufferedSearchResultCancelsThePageAndCannotResurrectIt() async throws {
        let stack = try await makeStack { _ = try await $0.insertItems(Self.firstTwoPages + 25, prefix: "needle") }
        let viewModel = makeViewModel(stack, timing: .immediateRegressionTests)
        try await search(viewModel, stack, "needle", mode: .exact)
        let deletedID = try await fullRanking(stack)[90]

        let pagination = Task { await viewModel.loadMore() }
        await waitForNextItemsRevision(in: viewModel)
        _ = try await stack.client.delete(itemID: deletedID)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        await pagination.value
        await viewModel.loadMore() // waits for the refresh that holds the paging slot
        await viewModel.loadMore()

        let ranking = try await fullRanking(stack)
        XCTAssertGreaterThan(viewModel.loadedCount, Self.firstTwoPages - 1, "The deletion kept the paged rows")
        XCTAssertTrue(viewModel.items.map(\.id) == Array(ranking.prefix(viewModel.loadedCount)))
        XCTAssertFalse(viewModel.items.contains { $0.id == deletedID })
        XCTAssertNil(viewModel.searchMatchContext(for: deletedID))
        XCTAssertEqual(viewModel.totalCount, Self.firstTwoPages + 24)
    }

    // MARK: - Helpers

    private func unstartedStack() async throws -> RealStack {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        return stack
    }

    private func makeStack(_ seed: (RealStack) async throws -> Void) async throws -> RealStack {
        let stack = try await unstartedStack()
        try await seed(stack)
        try await stack.start()
        return stack
    }

    private func makeViewModel(
        _ stack: RealStack,
        timing: HistoryViewModel.Timing = .longUndoWindowRegressionTests
    ) -> HistoryViewModel {
        let viewModel = stack.makeViewModel(timing: timing)
        addTeardownBlock { @MainActor in viewModel.stop() }
        return viewModel
    }

    /// One row of 100,000 characters, the oldest, makes the corpus heavy: the engine then answers
    /// a fuzzy query of three or more characters with an FTS prefilter page (`stagedRefine`) and
    /// the view model refines it with `forceFullFuzzy`.
    @discardableResult
    private func insertHeavyFiller(_ stack: RealStack) async throws -> ClipboardStoredItem {
        try await stack.insert(String(repeating: "z", count: 100_000), lastUsedAt: Date().addingTimeInterval(-10_000))
    }

    /// Runs `query` and waits until its first page is published.
    private func search(
        _ viewModel: HistoryViewModel,
        _ stack: RealStack,
        _ query: String = "",
        mode: SearchMode = .exact
    ) async throws {
        let requests = stack.client.searchRequests.count
        viewModel.searchMode = mode
        viewModel.searchQuery = query
        viewModel.search()
        await waitUntil(timeout: 5) { stack.client.searchRequests.count > requests && !viewModel.isLoading }
        XCTAssertFalse(viewModel.isLoading, "Search for \(query) finished")
    }

    /// Every hit of the view model's last query, in the order the engine ranks it completely.
    private func fullRanking(_ stack: RealStack) async throws -> [UUID] {
        let last = try XCTUnwrap(stack.client.searchRequests.last)
        let page = try await stack.client.base.search(query: SearchRequest(
            query: last.query, mode: last.mode, sortMode: last.sortMode, appFilter: last.appFilter,
            typeFilter: last.typeFilter, typeFilters: last.typeFilters, forceFullFuzzy: true,
            limit: 10_000, offset: 0
        ))
        return page.hits.map(\.item.id)
    }

    private func isLive(_ stack: RealStack, _ id: UUID) async throws -> Bool {
        try await stack.client.base.fetchHistoryItems(itemIDs: [id]).missingItemIDs.isEmpty
    }

    /// What the backend publishes when its bounded event queue dropped commits: resnapshot at the
    /// current version.
    private func gapEvent(_ stack: RealStack) async throws -> ClipboardEvent {
        .historyResnapshotRequired(mutationSeq: try await stack.client.base.fetchHistoryItems(itemIDs: []).mutationSeq)
    }

    /// Runs the stale-reopen reset and waits for its first page, its scroll-to-top request, and the
    /// end of its reload, which holds the paging slot until then.
    private func reopenAfterTheStaleInterval(_ viewModel: HistoryViewModel) async {
        let reloaded = expectation(description: "The first page replaced the list")
        withObservationTracking {
            _ = viewModel.projectionGeneration
        } onChange: {
            reloaded.fulfill()
        }
        let scrolled = expectation(description: "The list was asked to scroll to its top")
        viewModel.scrollListToTop = { scrolled.fulfill() }
        viewModel.resetForStalePanelReopen()
        await fulfillment(of: [reloaded, scrolled], timeout: 2.0)
        viewModel.scrollListToTop = nil
        await waitForSearchToFinish(in: viewModel)
    }

    private func waitForSearchToFinish(in viewModel: HistoryViewModel) async {
        await waitUntil(timeout: 5) { !viewModel.isLoading }
        XCTAssertFalse(viewModel.isLoading)
    }

    /// The rows loaded after the first page and one load-more page.
    private static let firstTwoPages = HistoryViewModel.initialPageSize + HistoryViewModel.loadMorePageSize

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitForNextItemsRevision(in viewModel: HistoryViewModel) async {
        let changed = expectation(description: "History projection changed")
        withObservationTracking {
            _ = viewModel.projectionGeneration
        } onChange: {
            changed.fulfill()
        }
        await fulfillment(of: [changed], timeout: 2.0)
    }
}

private extension HistoryViewModel.Timing {
    static let immediateRegressionTests = HistoryViewModel.Timing(
        searchDebounceNs: 0,
        refineShortQueryDelayNs: 0,
        refineLongQueryDelayNs: 0,
        recentAppsRefreshDelayNs: 0,

        undoDeletionWindowNs: 50_000_000
    )

    /// The undo window never elapses on its own; a test commits it explicitly.
    static let longUndoWindowRegressionTests = HistoryViewModel.Timing(
        searchDebounceNs: 0,
        refineShortQueryDelayNs: 0,
        refineLongQueryDelayNs: 0,
        recentAppsRefreshDelayNs: 0,

        undoDeletionWindowNs: 60_000_000_000
    )
}
