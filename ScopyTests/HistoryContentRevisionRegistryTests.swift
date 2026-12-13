import XCTest
import ScopyKit

@testable import Scopy

@MainActor
final class HistoryContentRevisionRegistryTests: XCTestCase {
    /// A started service stack seeded with `count` items, newest first; `pinned` indexes are pinned.
    private func makeStack(items count: Int, pinned: Set<Int> = []) async throws -> RealStack {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(count, pinned: pinned)
        try await stack.start()
        return stack
    }

    func testProjectionReplacementDoesNotInvalidateKnownRevision() async throws {
        let stack = try await makeStack(items: 3)
        let viewModel = stack.makeViewModel()
        defer { viewModel.stop() }
        await viewModel.load()

        let target = viewModel.items[0]
        let targetRevision = ClipboardItemContentRevision(item: target)
        XCTAssertTrue(viewModel.isContentRevisionCurrent(itemID: target.id, revision: targetRevision))

        viewModel.replaceItemsForTesting([viewModel.items[1]])

        XCTAssertFalse(viewModel.items.contains { $0.id == target.id })
        XCTAssertTrue(
            viewModel.isContentRevisionCurrent(itemID: target.id, revision: targetRevision),
            "Search/filter/page projections must not be interpreted as authoritative deletion"
        )
    }

    /// The backend changes a row's content hash only through image optimization, so the commit is synthetic.
    func testOffscreenContentUpdateAdvancesAuthoritativeRevision() async throws {
        let stack = try await makeStack(items: 2)
        let viewModel = stack.makeViewModel()
        defer { viewModel.stop() }
        await viewModel.load()

        let target = viewModel.items[0]
        let oldRevision = ClipboardItemContentRevision(item: target)
        viewModel.replaceItemsForTesting([viewModel.items[1]])
        let updated = replacingContent(of: target, hash: "updated-hash", text: "updated")
        let updatedRevision = ClipboardItemContentRevision(item: updated)
        let oldToken = viewModel.contentRevisionReconciliationToken

        await viewModel.handleEvent(try await stack.syntheticCommit(.itemsChanged([updated], kind: .content)))

        XCTAssertFalse(viewModel.items.contains { $0.id == target.id })
        XCTAssertFalse(viewModel.isContentRevisionCurrent(itemID: target.id, revision: oldRevision))
        XCTAssertTrue(viewModel.isContentRevisionCurrent(itemID: target.id, revision: updatedRevision))
        XCTAssertGreaterThan(viewModel.contentRevisionReconciliationToken, oldToken)
    }

    /// Undo publishes the restored row as a committed insert, which lifts the tombstone.
    func testDeleteTombstoneRejectsStaleProjectionUntilExplicitNewItem() async throws {
        let stack = try await makeStack(items: 1)
        let viewModel = stack.makeViewModel()
        defer { viewModel.stop() }
        await viewModel.load()

        let target = try XCTUnwrap(viewModel.items.first)
        let revision = ClipboardItemContentRevision(item: target)

        _ = try await stack.client.delete(itemID: target.id)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        viewModel.replaceItemsForTesting([target])

        XCTAssertTrue(viewModel.items.isEmpty, "A stale search/load projection must not revive a deleted row")
        XCTAssertFalse(viewModel.isContentRevisionCurrent(itemID: target.id, revision: revision))
        XCTAssertTrue(viewModel.contentRevisionReconciliationSnapshot.wasDeleted(target.id))

        _ = try await stack.client.undoDelete(itemID: target.id)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())

        XCTAssertEqual(viewModel.items.map(\.id), [target.id])
        XCTAssertTrue(viewModel.isContentRevisionCurrent(itemID: target.id, revision: revision))
        XCTAssertFalse(viewModel.contentRevisionReconciliationSnapshot.wasDeleted(target.id))
    }

    func testDeleteInvalidatesInFlightSearchAndRefreshesActiveProjection() async throws {
        let stack = try await makeStack(items: 3)
        let viewModel = stack.makeViewModel()
        defer { viewModel.stop() }
        await viewModel.load()

        let target = try XCTUnwrap(viewModel.items.first)
        // The first search stalls past its cancellation, like a backend that cannot stop promptly.
        let stale = InterceptingClipboardService.Gate()
        var startedSearches = 0
        var finishedSearches = 0
        stack.client.onSearch = { _, proceed in
            startedSearches += 1
            defer { finishedSearches += 1 }
            if startedSearches == 1 { await stale.wait() }
            return try await proceed()
        }
        viewModel.searchQuery = "item"
        viewModel.search()
        await assertEventually(timeout: 1.0, pollInterval: 0.01, { stale.entered == 1 })

        _ = try await stack.client.delete(itemID: target.id)
        await viewModel.handleEvent(try await stack.nextHistoryEvent())

        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            startedSearches == 2 && finishedSearches == 1 && !viewModel.isLoading
        }, message: "An authoritative delete should replace the in-flight filtered projection")
        XCTAssertFalse(viewModel.items.contains { $0.id == target.id })
        XCTAssertEqual(viewModel.items.count, 2)

        stale.open()
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            finishedSearches == 2
        }, message: "The stale request should finish without overwriting the refresh")
        XCTAssertFalse(viewModel.items.contains { $0.id == target.id })
        XCTAssertEqual(viewModel.items.count, 2)
    }

    func testItemsClearedDuringActiveSearchEmptiesProjectionAndInvalidatesOldRevision() async throws {
        let stack = try await makeStack(items: 10)
        let viewModel = stack.makeViewModel(timing: .production)
        defer { viewModel.stop() }
        await viewModel.load()

        let target = try XCTUnwrap(viewModel.items.first)
        let revision = ClipboardItemContentRevision(item: target)
        viewModel.searchQuery = "item"
        viewModel.search()
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            !stack.client.searchRequests.isEmpty && !viewModel.isLoading && viewModel.items.count == 10
        })

        try await stack.client.clearAll()
        await viewModel.handleEvent(try await stack.nextHistoryEvent())

        XCTAssertTrue(viewModel.items.isEmpty)
        XCTAssertEqual(viewModel.totalCount, 0)
        XCTAssertFalse(viewModel.isContentRevisionCurrent(itemID: target.id, revision: revision))
        XCTAssertTrue(viewModel.contentRevisionReconciliationSnapshot.wasDeleted(target.id))
    }

    func testClearAllKeepsPinnedDraftButInvalidatesUnpinnedDraft() async throws {
        let stack = try await makeStack(items: 2, pinned: [0])
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()

        let pinnedItem = try XCTUnwrap(appState.historyViewModel.pinnedItems.first)
        let unpinnedItem = try XCTUnwrap(appState.historyViewModel.unpinnedItems.first)
        let pinnedState = HistoryItemInteractionState(revision: ClipboardItemContentRevision(item: pinnedItem))
        let unpinnedState = HistoryItemInteractionState(revision: ClipboardItemContentRevision(item: unpinnedItem))
        pinnedState.rowController.presentNoteEditor(note: "pinned draft")
        unpinnedState.rowController.presentNoteEditor(note: "unpinned draft")
        let store = HistoryItemInteractionSessionStore()
        let pinnedAttachment = store.makeAttachmentToken()
        let unpinnedAttachment = store.makeAttachmentToken()
        pinnedState.activateViewAttachment(pinnedAttachment)
        unpinnedState.activateViewAttachment(unpinnedAttachment)
        XCTAssertTrue(store.registerExplicitWork(pinnedState, attachmentToken: pinnedAttachment))
        XCTAssertTrue(store.registerExplicitWork(unpinnedState, attachmentToken: unpinnedAttachment))
        store.reconcile(snapshot: appState.historyViewModel.contentRevisionReconciliationSnapshot)

        let clearHandled = expectation(description: "Clear event handled before the settings sentinel")
        appState.applyHotKeyHandler = { _, _ in
            clearHandled.fulfill()
            return true
        }
        await appState.historyViewModel.clearAll()
        try await stack.publishSettingsSentinel()
        await fulfillment(of: [clearHandled], timeout: 2.0)
        store.reconcile(snapshot: appState.historyViewModel.contentRevisionReconciliationSnapshot)

        XCTAssertTrue(store.contains(pinnedState))
        XCTAssertFalse(pinnedState.isTornDown)
        XCTAssertEqual(pinnedState.rowController.noteDraft, "pinned draft")
        XCTAssertFalse(store.contains(unpinnedState))
        XCTAssertTrue(unpinnedState.isTornDown)
        XCTAssertEqual(appState.historyViewModel.items.map(\.id), [pinnedItem.id])
    }

    func testClearPreservesPinnedDraftWithoutReadingSurvivors() async throws {
        let stack = try await makeStack(items: 2, pinned: [0])
        let viewModel = stack.makeViewModel()
        defer { viewModel.stop() }
        await viewModel.load()

        let pinnedItem = try XCTUnwrap(viewModel.pinnedItems.first)
        let unpinnedItem = try XCTUnwrap(viewModel.unpinnedItems.first)
        let pinnedState = HistoryItemInteractionState(revision: ClipboardItemContentRevision(item: pinnedItem))
        let unpinnedState = HistoryItemInteractionState(revision: ClipboardItemContentRevision(item: unpinnedItem))
        pinnedState.rowController.presentNoteEditor(note: "pinned draft survives exact clear")
        unpinnedState.rowController.presentNoteEditor(note: "deleted unpinned draft")
        let store = HistoryItemInteractionSessionStore()
        let pinnedAttachment = store.makeAttachmentToken()
        let unpinnedAttachment = store.makeAttachmentToken()
        pinnedState.activateViewAttachment(pinnedAttachment)
        unpinnedState.activateViewAttachment(unpinnedAttachment)
        XCTAssertTrue(store.registerExplicitWork(pinnedState, attachmentToken: pinnedAttachment))
        XCTAssertTrue(store.registerExplicitWork(unpinnedState, attachmentToken: unpinnedAttachment))
        store.reconcile(snapshot: viewModel.contentRevisionReconciliationSnapshot)
        let pageReadsBeforeClear = stack.client.historyPageCursors.count

        try await stack.client.clearAll()
        await viewModel.handleEvent(try await stack.nextHistoryEvent())
        store.reconcile(snapshot: viewModel.contentRevisionReconciliationSnapshot)

        XCTAssertEqual(stack.client.historyPageCursors.count, pageReadsBeforeClear, "The cleared IDs need no survivor read")
        XCTAssertTrue(store.contains(pinnedState))
        XCTAssertFalse(pinnedState.isTornDown)
        XCTAssertEqual(pinnedState.rowController.noteDraft, "pinned draft survives exact clear")
        XCTAssertFalse(store.contains(unpinnedState))
        XCTAssertTrue(unpinnedState.isTornDown)
        XCTAssertEqual(viewModel.items.map(\.id), [pinnedItem.id])
    }

    func testUnversionedProjectionDoesNotClaimRegistryAuthority() async throws {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        let viewModel = stack.makeViewModel()
        defer { viewModel.stop() }
        let itemCount = HistoryViewModel.knownContentRevisionCapacity + 4
        let items = (0..<itemCount).map { index in makeItem(index: index) }
        let evictedItem = items[0]
        let evictedRevision = ClipboardItemContentRevision(item: evictedItem)

        viewModel.replaceItemsForTesting(items)

        let snapshot = viewModel.contentRevisionReconciliationSnapshot
        XCTAssertTrue(snapshot.knownRevisionsByItemID.isEmpty)
        XCTAssertNil(snapshot.revision(for: evictedItem.id))
        XCTAssertFalse(snapshot.wasDeleted(evictedItem.id))
        XCTAssertTrue(
            viewModel.isContentRevisionCurrent(itemID: evictedItem.id, revision: evictedRevision),
            "The O(1) loaded projection remains authoritative after bounded registry eviction"
        )

        let interactionState = HistoryItemInteractionState(revision: evictedRevision)
        interactionState.rowController.presentNoteEditor(note: "retained")
        let store = HistoryItemInteractionSessionStore()
        let attachment = store.makeAttachmentToken()
        interactionState.activateViewAttachment(attachment)
        XCTAssertTrue(store.registerExplicitWork(interactionState, attachmentToken: attachment))

        store.reconcile(snapshot: snapshot)

        XCTAssertTrue(store.contains(interactionState))
        XCTAssertFalse(interactionState.isTornDown)
    }

    func testProtectedHolderKeepsItsDeletionThroughTombstoneEviction() {
        let items = (0..<3).map { index in makeItem(index: index) }
        var registry = BoundedHistoryContentRevisionRegistry(capacity: 2)
        _ = registry.merge(items: items, mutationSeq: 0)
        let state = HistoryItemInteractionState(
            revision: ClipboardItemContentRevision(item: items[0])
        )
        state.rowController.presentNoteEditor(note: "must not survive a lost tombstone")
        let store = HistoryItemInteractionSessionStore()
        let attachment = store.makeAttachmentToken()
        state.activateViewAttachment(attachment)
        XCTAssertTrue(store.registerExplicitWork(state, attachmentToken: attachment))
        store.reconcile(snapshot: registry.snapshot)

        registry.protect(itemIDs: [state.itemID])
        for item in items {
            _ = registry.invalidate(itemID: item.id, mutationSeq: 1)
        }
        _ = registry.invalidate(itemID: UUID(), mutationSeq: 2)
        let overflowedSnapshot = registry.snapshot

        XCTAssertLessThanOrEqual(overflowedSnapshot.deletedItemIDs.count, 3)
        XCTAssertTrue(overflowedSnapshot.wasDeleted(state.itemID))
        store.reconcile(snapshot: overflowedSnapshot)
        XCTAssertTrue(state.isTornDown)
        XCTAssertFalse(store.contains(state))
    }

    func testTombstoneOverflowStillAcceptsLegitimateUnknownProjection() {
        let deletedItems = (0..<2).map { index in makeItem(index: index) }
        let legitimateProjectionItem = makeItem(index: 3)
        var registry = BoundedHistoryContentRevisionRegistry(capacity: 1)

        for item in deletedItems {
            _ = registry.invalidate(itemID: item.id, mutationSeq: 1)
        }

        _ = registry.merge(
            items: [legitimateProjectionItem],
            mutationSeq: 3
        )

        XCTAssertEqual(
            registry.snapshot.revision(for: legitimateProjectionItem.id),
            ClipboardItemContentRevision(item: legitimateProjectionItem)
        )
    }

    func testRegistryQueuesStayBoundedUnderSameIDRevisionAndDeleteReviveChurn() {
        var registry = BoundedHistoryContentRevisionRegistry(capacity: 2)
        var item = makeItem(index: 9)

        for revisionIndex in 0..<100 {
            item = replacingContent(
                of: item,
                hash: "churn-\(revisionIndex)",
                text: "churn-\(revisionIndex)"
            )
            _ = registry.merge(items: [item], mutationSeq: Int64(revisionIndex))
        }

        for index in 0..<100 {
            _ = registry.invalidate(itemID: item.id, mutationSeq: Int64(100 + index * 2))
            _ = registry.merge(items: [item], mutationSeq: Int64(101 + index * 2))
        }

        let queueCounts = registry.queueCountsForTesting
        XCTAssertLessThanOrEqual(queueCounts.revision, 8)
        XCTAssertLessThanOrEqual(queueCounts.deletion, 8)
    }

    private func replacingContent(
        of item: ClipboardItemDTO,
        hash: String,
        text: String
    ) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: item.id,
            type: item.type,
            contentHash: hash,
            plainText: text,
            note: item.note,
            appBundleID: item.appBundleID,
            createdAt: item.createdAt,
            lastUsedAt: item.lastUsedAt,
            isPinned: item.isPinned,
            sizeBytes: item.sizeBytes + 1,
            fileSizeBytes: item.fileSizeBytes,
            thumbnailPath: item.thumbnailPath,
            storageRef: item.storageRef,
            useCount: item.useCount
        )
    }

    private func makeItem(index: Int) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: UUID(),
            type: .text,
            contentHash: "hash-\(index)",
            plainText: "item-\(index)",
            note: nil,
            appBundleID: "com.scopy.tests",
            createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
            lastUsedAt: Date(timeIntervalSince1970: TimeInterval(index)),
            isPinned: false,
            sizeBytes: index + 1,
            fileSizeBytes: nil,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
    }
}
