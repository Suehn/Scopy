import XCTest
@testable import Scopy
import ScopyKit

@MainActor
final class HistoryListStateTests: XCTestCase {
    func testReplacePageMaintainsDerivedStateAndIndex() {
        let pinned = makeItem(text: "pinned", isPinned: true)
        let first = makeItem(text: "first")
        let secondPinned = makeItem(text: "second pinned", isPinned: true)
        var state = HistoryListState()

        state.replacePage(items: [pinned, first, secondPinned], total: 10, hasMore: true, mutationSeq: 0)

        XCTAssertEqual(state.items.map(\.id), [pinned.id, first.id, secondPinned.id])
        XCTAssertEqual(state.pinnedItems.map(\.id), [pinned.id, secondPinned.id])
        XCTAssertEqual(state.unpinnedItems.map(\.id), [first.id])
        XCTAssertEqual(state.indexOfItem(withID: secondPinned.id), 2)
        XCTAssertEqual(state.loadedCount, 3)
        XCTAssertEqual(state.totalCount, 10)
        XCTAssertTrue(state.canLoadMore)
    }

    func testAppendPageMaintainsIndexAcrossExistingAndNewItems() {
        let first = makeItem(text: "first")
        let second = makeItem(text: "second")
        var state = HistoryListState()
        state.replacePage(items: [first], total: 1, hasMore: false, mutationSeq: 0)

        state.appendPage(items: [second], total: 2, hasMore: false, mutationSeq: 0)

        XCTAssertEqual(state.items.map(\.id), [first.id, second.id])
        XCTAssertEqual(state.indexOfItem(withID: first.id), 0)
        XCTAssertEqual(state.indexOfItem(withID: second.id), 1)
        XCTAssertEqual(state.loadedCount, 2)
        XCTAssertEqual(state.totalCount, 2)
        XCTAssertFalse(state.canLoadMore)
    }

    func testAppendingSearchChunksPreservesPinnedGroupsAndUnknownTotalPaging() {
        let first = makeItem(text: "first")
        let pinned = makeItem(text: "pinned", isPinned: true)
        let second = makeItem(text: "second")
        let anotherPinned = makeItem(text: "another pinned", isPinned: true)
        var state = HistoryListState()
        state.replacePage(items: [first, pinned], total: -1, hasMore: true, mutationSeq: 0)
        let revision = state.projectionGeneration

        state.appendPage(items: [second, anotherPinned], total: -1, hasMore: true, mutationSeq: 0)
        XCTAssertEqual(state.items.map(\.id), [first.id, pinned.id, second.id, anotherPinned.id])
        XCTAssertEqual(state.pinnedItems.map(\.id), [pinned.id, anotherPinned.id])
        XCTAssertEqual(state.unpinnedItems.map(\.id), [first.id, second.id])
        XCTAssertEqual(state.indexOfItem(withID: anotherPinned.id), 3)
        XCTAssertEqual(state.projectionGeneration, revision + 1)
        XCTAssertTrue(state.canLoadMore)

        // An empty terminal page still updates authoritative paging metadata.
        state.appendPage(items: [], total: 4, hasMore: false, mutationSeq: 0)
        XCTAssertEqual(state.loadedCount, 4)
        XCTAssertEqual(state.totalCount, 4)
        XCTAssertFalse(state.canLoadMore)
    }

    func testSetItemIfChangedUpdatesInPlaceAndDerivedPinnedSplit() {
        let first = makeItem(text: "first")
        let second = makeItem(text: "second")
        var state = HistoryListState()
        state.replacePage(items: [first, second], total: 2, hasMore: false, mutationSeq: 0)

        let updatedSecond = second.withPinned(true)
        let didUpdate = state.setItemIfChanged(at: 1, to: updatedSecond)

        XCTAssertTrue(didUpdate)
        XCTAssertEqual(state.items.map(\.id), [first.id, second.id])
        XCTAssertEqual(state.pinnedItems.map(\.id), [second.id])
        XCTAssertEqual(state.unpinnedItems.map(\.id), [first.id])
        XCTAssertEqual(state.indexOfItem(withID: second.id), 1)
    }

    func testRemoveItemMaintainsContinuousIndexAndPaging() {
        let first = makeItem(text: "first")
        let second = makeItem(text: "second")
        let third = makeItem(text: "third")
        var state = HistoryListState()
        state.replacePage(items: [first, second, third], total: 4, hasMore: true, mutationSeq: 0)

        let removed = state.removeItem(withID: second.id)

        XCTAssertTrue(removed)
        XCTAssertEqual(state.items.map(\.id), [first.id, third.id])
        XCTAssertEqual(state.indexOfItem(withID: first.id), 0)
        XCTAssertNil(state.indexOfItem(withID: second.id))
        XCTAssertEqual(state.indexOfItem(withID: third.id), 1)
        XCTAssertEqual(state.loadedCount, 2)
        XCTAssertEqual(state.totalCount, 4)
        XCTAssertTrue(state.canLoadMore)
    }

    /// The new total already excludes a row whose removal has not reached the list.
    func testATotalThatMatchesTheLoadedCountKeepsTheRecentCursor() {
        let items = (0..<3).map { index in
            makeItem(text: "row \(index)")
        }
        var state = HistoryListState()
        state.replaceRecentPage(items: items, total: 4, continuingAfter: RecentHistoryCursor(items[2]), mutationSeq: 1)
        state.updateTotalCount(3, mutationSeq: 2)
        XCTAssertTrue(state.canLoadMore)
    }

    func testRemoveItemsFiltersOnceAndRebuildsDerivedStateForBulkCleanup() {
        let first = makeItem(text: "first", isPinned: true)
        let second = makeItem(text: "second")
        let third = makeItem(text: "third")
        let fourth = makeItem(text: "fourth")
        var state = HistoryListState()
        state.replacePage(items: [first, second, third, fourth], total: 7, hasMore: true, mutationSeq: 0)

        let removedCount = state.removeItems(withIDs: [second.id, fourth.id, UUID()])

        XCTAssertEqual(removedCount, 2)
        XCTAssertEqual(state.items.map(\.id), [first.id, third.id])
        XCTAssertEqual(state.pinnedItems.map(\.id), [first.id])
        XCTAssertEqual(state.unpinnedItems.map(\.id), [third.id])
        XCTAssertEqual(state.indexOfItem(withID: third.id), 1)
        XCTAssertEqual(state.loadedCount, 2)
        XCTAssertEqual(state.totalCount, 7)
        XCTAssertTrue(state.canLoadMore)
    }

    func testThumbnailUpdatesUseTheSectionIndexAndNeverReplaceTheProjection() {
        let first = makeItem(text: "first")
        let second = makeItem(text: "second")
        let pin = makeItem(text: "pin", isPinned: true)
        let last = makeItem(text: "last")
        var state = HistoryListState()
        state.replacePage(items: [first, pin, second], total: 4, hasMore: true, mutationSeq: 7)
        let generation = state.replacementGeneration
        state.appendPage(items: [second, last], total: 4, hasMore: false, mutationSeq: 8)
        XCTAssertEqual(state.sectionIndex(of: last.id), 2)
        XCTAssertEqual(state.sectionIndex(of: pin.id), 0)

        for item in [pin, last] {
            let event = HistoryReadChanges.Thumbnail(
                itemID: item.id, expectedType: item.type, expectedContentHash: item.contentHash, path: "/tmp/\(item.id)"
            )
            XCTAssertTrue(state.updateThumbnail(event))
            XCTAssertFalse(state.updateThumbnail(event))
            XCTAssertFalse(state.updateThumbnail(.init(
                itemID: item.id, expectedType: item.type, expectedContentHash: "old", path: "/tmp/stale"
            )))
            XCTAssertFalse(state.updateThumbnail(.init(
                itemID: item.id, expectedType: .file, expectedContentHash: item.contentHash, path: "/tmp/stale"
            )))
            XCTAssertEqual(state.item(withID: item.id)?.thumbnailPath, event.path)
        }
        XCTAssertEqual(state.replacementGeneration, generation)
        XCTAssertEqual(state.mutationSeq(for: last.id), 8)
        XCTAssertEqual(state.pinnedItems, [state.items[1]])
        XCTAssertEqual(state.unpinnedItems, [first, second, state.items[3]])

        XCTAssertTrue(state.removeItem(withID: first.id))
        XCTAssertNotEqual(state.replacementGeneration, generation)
        XCTAssertEqual(state.sectionIndex(of: last.id), 1)
        XCTAssertTrue(state.updateThumbnail(.init(
            itemID: last.id, expectedType: last.type, expectedContentHash: last.contentHash, path: "/tmp/new"
        )))
        XCTAssertEqual(state.unpinnedItems[1].thumbnailPath, "/tmp/new")
        XCTAssertEqual(state.unpinnedItems[0], second)
    }

    private func makeItem(text: String, isPinned: Bool = false) -> ClipboardItemDTO {
        ClipboardItemDTO(
            id: UUID(),
            type: .text,
            contentHash: UUID().uuidString,
            plainText: text,
            appBundleID: "com.scopy.tests",
            createdAt: Date(),
            lastUsedAt: Date(),
            isPinned: isPinned,
            sizeBytes: text.utf8.count,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
    }
}
