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

        let host = NSHostingView(
            rootView: ListHost()
                .environment(viewModel)
                .environment(appState.settingsViewModel)
        )
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        addTeardownBlock { window.close() }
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
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return HistoryItemView.initCountForTesting - before
    }
}

private struct ListHost: View {
    @FocusState private var searchFocused: Bool

    var body: some View {
        HistoryListView(searchFocused: $searchFocused, openSettings: nil)
    }
}
