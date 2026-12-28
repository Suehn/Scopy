import AppKit
import SwiftUI
import XCTest
import ScopyKit

@testable import Scopy

@MainActor
final class HistoryListRowUpdateTests: XCTestCase {
    /// A List update must not rebuild the rows whose inputs did not change (it used to rebuild every
    /// loaded row), and a change to what one row draws must still rebuild that row, a settings
    /// change every shown row.
    func testAListUpdateRebuildsOnlyTheRowsWhoseInputsChanged() async throws {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(399)
        // Only files show the note in their secondary line.
        let file = try await stack.insert("/tmp/Scopy-list-note.txt", type: .file)
        try await stack.start()
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()
        let model = appState.historyViewModel
        await model.loadMore()
        let loadedCount = model.loadedCount
        XCTAssertEqual(loadedCount, HistoryViewModel.initialPageSize + HistoryViewModel.loadMorePageSize)

        let host = makeHost(appState)
        await settle(host)
        let table = try XCTUnwrap(findTable(in: host))
        let shown = try verifyVisibleRows(in: table, appState: appState)
        XCTAssertGreaterThan(shown, 0)
        let fileIndex = try XCTUnwrap(model.sectionIndex(of: file.id)) + 1
        let fileView = try XCTUnwrap(table.view(atColumn: 0, row: fileIndex, makeIfNecessary: false))

        var before = rowBuildCount
        let captured = try await stack.capture("Captured")
        await waitUntil { model.unpinnedItems.first?.id == captured.id }
        await settle(host)
        XCTAssertEqual(model.unpinnedItems.first?.id, captured.id)
        let afterCapture = rowBuildCount - before
        XCTAssertGreaterThanOrEqual(afterCapture, 1, "The captured row is built")
        XCTAssertLessThanOrEqual(afterCapture, 2, "A capture rebuilt \(afterCapture) of \(loadedCount + 1) rows")
        try verifyVisibleRows(in: table, appState: appState)
        XCTAssertTrue(table.view(atColumn: 0, row: fileIndex + 1, makeIfNecessary: false) === fileView)

        before = rowBuildCount
        try await stack.client.updateNote(itemID: file.id, note: "noted")
        await waitUntil { model.itemForDisplay(id: file.id)?.note == "noted" }
        await settle(host)
        let updated = try XCTUnwrap(model.itemForDisplay(id: file.id))
        XCTAssertEqual(updated.note, "noted")
        let afterNote = rowBuildCount - before
        XCTAssertGreaterThanOrEqual(afterNote, 1, "The row whose note changed is rebuilt")
        XCTAssertLessThanOrEqual(afterNote, 2, "A note change rebuilt \(afterNote) rows")
        try verifyVisibleRows(in: table, appState: appState)
        let label = try descriptor(for: updated, in: fileView, settings: appState.settingsViewModel.settings)
        XCTAssertTrue(label.metadataText.hasSuffix(" · noted"))

        before = rowBuildCount
        appState.settingsViewModel.settings.thumbnailHeight += 8
        await settle(host)
        XCTAssertGreaterThanOrEqual(rowBuildCount - before, shown / 2, "A settings change rebuilds every shown row")
        try verifyVisibleRows(in: table, appState: appState)
    }

    func testPagingRequestsOnlyTheNewIDsRegardlessOfDepth() {
        var section = HistoryTableView.Section()
        let pageSize = HistoryViewModel.loadMorePageSize
        let history = (0..<(pageSize * 40)).map { _ in UUID() }
        for page in 0..<40 {
            let start = page * pageSize
            let end = start + pageSize
            var requested = 0
            let changes = section.update(header: .recentHeader, itemCount: end, replacing: page == 0) { offset in
                XCTAssertEqual(offset, start, "Requested earlier IDs on page \(page)")
                requested += end - offset
                return Array(history[offset..<end])
            }
            XCTAssertEqual(requested, pageSize)
            XCTAssertTrue(changes.removed.isEmpty)
            XCTAssertEqual(changes.inserted, (page == 0 ? 0 : start + 1)..<(end + 1))
            XCTAssertEqual(section.rows.last, .item(history[end - 1]))
        }

        // Coalesced replacement and append must never assume the old prefix survived.
        var changed = history
        changed.swapAt(1, 2)
        changed.append(UUID())
        let delta = section.update(header: .recentHeader, itemCount: changed.count, replacing: true) { offset in
            Array(changed[offset...])
        }
        XCTAssertEqual(delta.removed.lowerBound, 2)
        XCTAssertEqual(section.rows, [.recentHeader] + changed.map(HistoryTableView.Row.item))
    }

    func testAppendAndThumbnailKeepMountedRowsAndViewport() async throws {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(675)
        try await stack.start()
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()
        let model = appState.historyViewModel
        await model.loadMore()
        let host = makeHost(appState)
        await settle(host)
        let table = try XCTUnwrap(findTable(in: host))
        table.scrollRowToVisible(190)
        await settle(host)
        let viewport = table.visibleRect
        let index = table.rows(in: viewport).location + 2
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: false))
        let item = model.unpinnedItems[index - 1]
        let other = try XCTUnwrap(model.items.last)
        let generation = model.listStructure.replacementGeneration
        try verifyVisibleRows(in: table, appState: appState)
        let before = rowBuildCount

        await model.loadMore()
        await settle(host)
        XCTAssertEqual(model.loadedCount, 650)
        XCTAssertEqual(table.numberOfRows, 652, "Recent header plus the load-more row")
        XCTAssertEqual(model.listStructure.replacementGeneration, generation)
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)
        XCTAssertEqual(rowBuildCount, before, "A tail page rebuilt existing rows")

        func update(_ item: ClipboardItemDTO) async {
            await model.handleEvent(.thumbnailUpdated(
                itemID: item.id, expectedType: item.type, expectedContentHash: item.contentHash,
                thumbnailPath: "/tmp/\(item.id).png"
            ))
        }
        await update(other)
        await settle(host)
        XCTAssertEqual(rowBuildCount, before, "An offscreen derivative rebuilt a row")
        XCTAssertNotNil(model.itemForDisplay(id: other.id)?.thumbnailPath)

        await update(item)
        await settle(host)
        XCTAssertEqual(rowBuildCount, before + 1)
        try verifyVisibleRows(in: table, appState: appState)
        XCTAssertEqual(model.unpinnedItems[index - 1].thumbnailPath, "/tmp/\(item.id).png")
        XCTAssertEqual(model.listStructure.replacementGeneration, generation)
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)

        await model.loadMore()
        await settle(host)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(table.numberOfRows, 676, "The terminal page retires the trigger")
        try verifyVisibleRows(in: table, appState: appState)
        XCTAssertEqual(rowBuildCount, before + 1, "Removing the footer rebuilt existing rows")
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)
    }

    func testReversingAndJumpingRebindsVisibleContentAndSelection() async throws {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(400)
        try await stack.start()
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()
        let model = appState.historyViewModel
        let host = makeHost(appState)
        await settle(host)
        let table = try XCTUnwrap(findTable(in: host))
        XCTAssertEqual(model.loadedCount, HistoryViewModel.initialPageSize)
        await model.loadMore()
        await settle(host)
        model.setQuickSlotHintsVisible(true)
        for index in [1, 17, 31, 26, 220, 203, 3] {
            let item = model.unpinnedItems[index - 1]
            model.acceptHoverSelection(item.id)
            table.scrollRowToVisible(index)
            await settle(host)
            XCTAssertEqual(model.selectedID, item.id)
            XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: index)))
            try verifyVisibleRows(in: table, appState: appState)
        }
        model.setQuickSlotHintsVisible(false)
        await settle(host)
        try verifyVisibleRows(in: table, appState: appState)
        XCTAssertEqual(model.loadedCount, HistoryViewModel.initialPageSize + HistoryViewModel.loadMorePageSize)
    }

    func testPermanentCanvasFailureKeepsViewportSelectionAndHostedContent() async throws {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(80)
        try await stack.start()
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()
        let model = appState.historyViewModel
        let host = makeHost(appState)
        await settle(host)
        let table = try XCTUnwrap(findTable(in: host))
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let canvas = try XCTUnwrap(scroll.subviews.compactMap { $0 as? HistoryCanvas }.first)
        table.scrollRowToVisible(25)
        await settle(host)
        let viewport = table.visibleRect
        let index = table.rows(in: viewport).location + 2
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: false) as? HistoryRowCell)
        let item = model.unpinnedItems[index - 1]
        model.acceptHoverSelection(item.id)
        XCTAssertTrue(cell.isDrawn)
        let before = HistoryItemView.initCountForTesting
        let failure = try XCTUnwrap(canvas.didFail)
        failure()
        failure()
        await settle(host)

        XCTAssertNil(canvas.superview)
        XCTAssertNil(canvas.didFail)
        XCTAssertNil(canvas.rowContent)
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertEqual(model.selectedID, item.id)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)
        XCTAssertFalse(cell.isDrawn)
        XCTAssertEqual(cell.subviews.count, 1)
        XCTAssertGreaterThan(HistoryItemView.initCountForTesting, before)
        try verifyVisibleRows(in: table, appState: appState)

        appState.settingsViewModel.settings.thumbnailHeight += 8
        await settle(host)
        try verifyVisibleRows(in: table, appState: appState)
        table.scrollRowToVisible(1)
        await settle(host)
        let first = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: false))
        XCTAssertTrue(first is NSHostingView<AnyView>)
        try verifyVisibleRows(in: table, appState: appState)
    }

    func testPrewarmedTimeLabelMatchesTheVisiblePathAndCannotReplaceNewerTime() async {
        let cache = HistoryItemPresentationCache.shared
        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let prior = now.addingTimeInterval(-7_200)
        let bucket = HistoryRelativeTimeClock.bucket(for: now)
        let expected = cache.relativeTimeText(itemID: UUID(), lastUsedAt: prior, bucket: bucket)
        await cache.prewarmRelativeTimes([(id, prior)], bucket: bucket)
        XCTAssertEqual(cache.relativeTimeBucketForTesting(itemID: id), bucket)
        XCTAssertEqual(cache.relativeTimeText(itemID: id, lastUsedAt: prior, bucket: bucket), expected)

        let current = cache.relativeTimeText(itemID: id, lastUsedAt: now, bucket: bucket + 1)
        XCTAssertNotEqual(current, expected)
        await cache.prewarmRelativeTimes([(id, prior)], bucket: bucket)
        XCTAssertEqual(cache.relativeTimeBucketForTesting(itemID: id), bucket + 1)
        XCTAssertEqual(cache.relativeTimeText(itemID: id, lastUsedAt: now, bucket: bucket + 1), current)
    }

    private func findTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = findTable(in: child) { return table }
        }
        return nil
    }

    private func makeHost(_ appState: AppState) -> NSView {
        let host = NSHostingView(
            rootView: ListHost()
                .environment(appState.historyViewModel)
                .environment(appState.settingsViewModel)
        )
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        addTeardownBlock { window.close() }
        return host
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Count both binding work and actual SwiftUI construction. A hosted media row can do both.
    private var rowBuildCount: Int {
        HistoryTableView.Coordinator.cellBindingsForTesting + HistoryItemView.initCountForTesting
    }

    /// These fixtures have a recent header and no pins. Check what is mounted at each visible
    /// index after reuse. Looking up the expected model alone cannot detect a stale cell.
    @discardableResult
    private func verifyVisibleRows(in table: NSTableView, appState: AppState) throws -> Int {
        let model = appState.historyViewModel
        XCTAssertTrue(model.pinnedItems.isEmpty)
        let visible = table.rows(in: table.visibleRect)
        var checked = 0
        for index in visible.location..<NSMaxRange(visible) where index > 0 && index <= model.unpinnedItems.count {
            let view = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: false))
            XCTAssertEqual(view.convert(view.bounds, to: table), table.frameOfCell(atColumn: 0, row: index))
            let item = model.unpinnedItems[index - 1]
            let settings = appState.settingsViewModel.settings
            let label = try descriptor(for: item, in: view, settings: settings)
            if item.type == .text { XCTAssertEqual(label.titleText, String(item.plainText.prefix(100))) }
            XCTAssertEqual(label.thumbnailHeight, CGFloat(settings.thumbnailHeight))
            if let cell = view as? HistoryRowCell {
                XCTAssertEqual(cell.item, item, "Wrong content at row \(index)")
                if cell.isDrawn {
                    XCTAssertEqual(cell.live, model.rowLiveState.state(for: item.id))
                    XCTAssertFalse(cell.timestamp.isEmpty)
                }
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0)
        return checked
    }

    private func descriptor(
        for item: ClipboardItemDTO, in view: NSView, settings: SettingsDTO
    ) throws -> HistoryItemRowDescriptor {
        if let cell = view as? HistoryRowCell, cell.isDrawn {
            return try XCTUnwrap(cell.descriptor)
        }
        // Mounted rows resolve this key from the label's body. Do not
        // manufacture missing values in the test by calling the computing lookup.
        return try XCTUnwrap(HistoryItemPresentationCache.shared.cachedRowDescriptor(for: item, settings: settings))
    }
}

private struct ListHost: View {
    @FocusState private var searchFocused: Bool

    var body: some View {
        HistoryListView(searchFocused: $searchFocused, openSettings: nil)
    }
}
