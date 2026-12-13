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
        try await stack.insertItems(400)
        try await stack.start()
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()
        let viewModel = appState.historyViewModel
        await viewModel.loadMore()
        let loadedCount = viewModel.loadedCount
        XCTAssertEqual(loadedCount, HistoryViewModel.initialPageSize + HistoryViewModel.loadMorePageSize)

        let host = makeHost(appState)
        let shown = await rowsBuilt(in: host) {}
        XCTAssertGreaterThan(shown, 0)

        var captured: ClipboardItemDTO?
        let afterCapture = await rowsBuilt(in: host) {
            captured = try? await stack.capture("Captured")
            await waitUntil { viewModel.items.first?.plainText == "Captured" }
        }
        XCTAssertEqual(viewModel.items.first?.id, try XCTUnwrap(captured).id)
        XCTAssertGreaterThanOrEqual(afterCapture, 1, "The captured row is built")
        XCTAssertLessThanOrEqual(afterCapture, 2, "A capture rebuilt \(afterCapture) of \(loadedCount + 1) rows")

        let target = viewModel.items[10]
        let afterNote = await rowsBuilt(in: host) {
            try? await stack.client.updateNote(itemID: target.id, note: "noted")
            await waitUntil { viewModel.items[10].note == "noted" }
        }
        XCTAssertEqual(viewModel.items[10].note, "noted")
        XCTAssertGreaterThanOrEqual(afterNote, 1, "The row whose note changed is rebuilt")
        XCTAssertLessThanOrEqual(afterNote, 2, "A note change rebuilt \(afterNote) rows")

        let afterSettings = await rowsBuilt(in: host) {
            appState.settingsViewModel.settings.thumbnailHeight += 8
        }
        XCTAssertGreaterThanOrEqual(afterSettings, shown / 2, "A settings change rebuilds every shown row")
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
        _ = await rowsBuilt(in: host) {}
        let table = try XCTUnwrap(findTable(in: host))
        table.scrollRowToVisible(190)
        await settle(host)
        let viewport = table.visibleRect
        let index = table.rows(in: viewport).location + 2
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: false))
        let item = model.unpinnedItems[index - 1]
        let other = try XCTUnwrap(model.items.last)
        let generation = model.listStructure.replacementGeneration
        let before = HistoryItemView.initCountForTesting

        await model.loadMore()
        await settle(host)
        XCTAssertEqual(model.loadedCount, 650)
        XCTAssertEqual(table.numberOfRows, 652, "Recent header plus the load-more row")
        XCTAssertEqual(model.listStructure.replacementGeneration, generation)
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)
        XCTAssertEqual(HistoryItemView.initCountForTesting, before, "A tail page rebuilt existing rows")

        func update(_ item: ClipboardItemDTO) async {
            await model.handleEvent(.thumbnailUpdated(
                itemID: item.id, expectedType: item.type, expectedContentHash: item.contentHash,
                thumbnailPath: "/tmp/\(item.id).png"
            ))
        }
        await update(other)
        await settle(host)
        XCTAssertEqual(HistoryItemView.initCountForTesting, before, "An offscreen derivative rebuilt a row")
        XCTAssertNotNil(model.itemForDisplay(id: other.id)?.thumbnailPath)

        await update(item)
        await settle(host)
        XCTAssertEqual(HistoryItemView.initCountForTesting, before + 1)
        XCTAssertEqual(model.unpinnedItems[index - 1].thumbnailPath, "/tmp/\(item.id).png")
        XCTAssertEqual(model.listStructure.replacementGeneration, generation)
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)

        await model.loadMore()
        await settle(host)
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(table.numberOfRows, 676, "The terminal page retires the trigger")
        XCTAssertEqual(table.visibleRect, viewport)
        XCTAssertTrue(table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell)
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

    /// Rows built while `change` runs and the list renders the result.
    private func rowsBuilt(in host: NSView, after change: () async -> Void) async -> Int {
        let before = HistoryItemView.initCountForTesting
        await change()
        let deadline = Date().addingTimeInterval(2)
        repeat {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 10_000_000)
        } while HistoryItemView.initCountForTesting == before && Date() < deadline
        // Let any further pass of the same update land before counting.
        await settle(host)
        return HistoryItemView.initCountForTesting - before
    }
}

private struct ListHost: View {
    @FocusState private var searchFocused: Bool

    var body: some View {
        HistoryListView(searchFocused: $searchFocused, openSettings: nil)
    }
}
