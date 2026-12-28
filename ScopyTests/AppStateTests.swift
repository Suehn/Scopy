import AppKit
import SwiftUI
import XCTest
import ScopyKit

@testable import Scopy

/// Startup, shutdown, event delivery and application callback wiring, over the real service.
@MainActor
final class AppStateTests: XCTestCase {
    /// A started service stack seeded with `count` items, newest first; `pinned` indexes are pinned.
    private func makeStack(items count: Int = 0, pinned: Set<Int> = []) async throws -> RealStack {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(count, pinned: pinned)
        try await stack.start()
        return stack
    }

    private func makeAppState(_ stack: RealStack) -> AppState {
        let state = AppState.forTesting(service: stack.client)
        addTeardownBlock { await state.stop() }
        return state
    }

    func testSelectOptimizedForCodexCopiesAndRequestsPaste() async throws {
        let stack = try await makeStack(items: 10)
        let appState = makeAppState(stack)
        await appState.start()

        let item = appState.historyViewModel.items[0]
        var pasteRequestCount = 0
        appState.pasteAfterCopyHandler = {
            pasteRequestCount += 1
        }

        await appState.historyViewModel.selectOptimizedForCodex(item)

        XCTAssertEqual(stack.client.copiedItemIDs, [item.id])
        XCTAssertEqual(stack.pasteboard.string(forType: .string), item.plainText)
        XCTAssertEqual(pasteRequestCount, 1)
    }

    func testCodexCopyWithoutAccessibilityPermissionSaysThatNothingWasPasted() async throws {
        let stack = try await makeStack(items: 2)
        let appState = makeAppState(stack)
        await appState.start()
        let model = appState.historyViewModel
        var closeCount = 0
        var pasteCount = 0
        appState.closePanelHandler = { closeCount += 1 }
        appState.pasteAfterCopyHandler = { pasteCount += 1 }
        model.canPasteIntoOtherApps = { false }

        await model.selectOptimizedForCodex(model.items[0])
        XCTAssertEqual(stack.pasteboard.string(forType: .string), model.items[0].plainText)
        XCTAssertTrue(model.isPastePermissionAlertPresented)
        XCTAssertEqual(closeCount, 0, "The panel stays to show the message")
        XCTAssertEqual(pasteCount, 0)

        appState.panelDidClose()
        await model.select(model.items[1])
        XCTAssertEqual(closeCount, 1)
        XCTAssertFalse(model.isPastePermissionAlertPresented, "A plain copy needs no permission")
    }

    func testRowActionsAreIgnoredWhileHistoryIsBeingCleared() async throws {
        let stack = try await makeStack(items: 4, pinned: [0])
        let appState = makeAppState(stack)
        await appState.start()
        let model = appState.historyViewModel
        let gate = InterceptingClipboardService.Gate()
        var clearCount = 0
        stack.client.onClearAll = { _, proceed in
            clearCount += 1
            if clearCount == 1 { await gate.wait() }
            try await proceed()
        }
        let item = try XCTUnwrap(model.unpinnedItems.first)
        let pinned = try XCTUnwrap(model.pinnedItems.first)
        model.selectedID = item.id
        let clearing = Task { await model.clearAll() }
        while gate.entered == 0 { await Task.yield() }
        XCTAssertTrue(model.isClearingHistory)

        await model.clearAll()
        await model.select(pinned)
        await model.selectCurrent()
        await model.delete(pinned)
        await model.deleteSelectedItem()
        await model.togglePin(pinned)
        XCTAssertEqual(clearCount, 1)
        XCTAssertEqual(stack.client.copiedItemIDs, [])
        XCTAssertNil(model.undoableDeletionID)

        gate.open()
        await clearing.value
        XCTAssertFalse(model.isClearingHistory)
        let remaining = try await stack.client.fetchHistoryPage(limit: 10, after: nil)
        XCTAssertEqual(remaining.pinnedItems.map(\.id), [pinned.id])
        XCTAssertEqual(remaining.items.map(\.id), [])
    }

    func testClearAllAppliesPublishedDeletionSetWithoutReloading() async throws {
        let stack = try await makeStack(items: 3, pinned: [0])
        let appState = makeAppState(stack)
        await appState.start()
        let pinnedID = try XCTUnwrap(appState.historyViewModel.pinnedItems.first?.id)
        let pageReadsBeforeClear = stack.client.historyPageCursors.count
        let clearHandled = expectation(description: "Clear event handled before the settings sentinel")
        appState.applyHotKeyHandler = { _, _ in
            clearHandled.fulfill()
            return true
        }

        await appState.historyViewModel.clearAll()
        try await stack.publishSettingsSentinel()
        await fulfillment(of: [clearHandled], timeout: 2.0)

        XCTAssertEqual(
            stack.client.historyPageCursors.count, pageReadsBeforeClear,
            "Exact committed IDs need no survivor reload"
        )
        XCTAssertEqual(appState.historyViewModel.items.map(\.id), [pinnedID])
        let stats = try await stack.client.getStorageStats()
        XCTAssertEqual(stats.itemCount, 1)
    }

    func testPanelReopenPolicyClearsOnlyAfterThreshold() throws {
        let panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200)) { EmptyView() }
        let threshold = PanelReopenSearchResetPolicy.staleIntervalSeconds

        XCTAssertFalse(panel.wasClosedLongerThan(threshold))
        panel.close()
        let closedAt = try XCTUnwrap(panel.lastClosedAt)
        XCTAssertFalse(panel.wasClosedLongerThan(threshold, now: closedAt.addingTimeInterval(threshold)))
        XCTAssertTrue(panel.wasClosedLongerThan(threshold, now: closedAt.addingTimeInterval(threshold + 1)))
    }

    // MARK: - Lifecycle

    func testConcurrentStartsWaitForTheSameStartup() async throws {
        let stack = try await makeStack()
        let state = makeAppState(stack)
        let startupEntered = expectation(description: "Backend startup entered")
        var startupContinuation: CheckedContinuation<Void, Never>?
        stack.client.onStart = { _, proceed in
            await withCheckedContinuation { continuation in
                startupContinuation = continuation
                startupEntered.fulfill()
            }
            try await proceed()
        }

        let first = Task { await state.start() }
        await fulfillment(of: [startupEntered], timeout: 1)
        let secondEntered = expectation(description: "Second caller starts")
        var secondReturned = false
        let second = Task {
            secondEntered.fulfill()
            await state.start()
            secondReturned = true
        }
        await fulfillment(of: [secondEntered], timeout: 1)

        XCTAssertEqual(stack.client.startCount, 1)
        XCTAssertFalse(secondReturned, "Every start caller waits until startup has actually settled")
        startupContinuation?.resume()
        await first.value
        await second.value
        XCTAssertEqual(state.startupPhase, .running)
    }

    func testStopJoinsStartupAndKeepsEventsAliveUntilBackendShutdownFinishes() async throws {
        let stack = try await makeStack()
        let state = makeAppState(stack)
        let startupEntered = expectation(description: "Backend startup entered")
        let shutdownEntered = expectation(description: "Backend shutdown entered")
        var startupContinuation: CheckedContinuation<Void, Never>?
        var shutdownContinuations: [CheckedContinuation<Void, Never>] = []
        stack.client.onStart = { _, proceed in
            await withCheckedContinuation { continuation in
                startupContinuation = continuation
                startupEntered.fulfill()
            }
            try await proceed()
        }
        var stopCalls = 0
        stack.client.onStop = { _, proceed in
            stopCalls += 1
            // Only the first shutdown is held; the teardown's stop must not wait on the test.
            if stopCalls == 1 {
                await withCheckedContinuation { continuation in
                    shutdownContinuations.append(continuation)
                    shutdownEntered.fulfill()
                }
            }
            try await proceed()
        }
        let startup = Task { await state.start() }
        await fulfillment(of: [startupEntered], timeout: 1)

        let stopRequested = expectation(description: "Stop requested during startup")
        let shutdown = Task {
            stopRequested.fulfill()
            await state.stop()
        }
        await fulfillment(of: [stopRequested], timeout: 1)
        XCTAssertEqual(stack.client.stopCount, 0)
        XCTAssertTrue(shutdownContinuations.isEmpty, "Backend shutdown must not overlap its startup")

        startupContinuation?.resume()
        await startup.value
        await fulfillment(of: [shutdownEntered], timeout: 1)
        let eventHandled = expectation(description: "Event handled during backend shutdown")
        state.applyHotKeyHandler = { _, _ in
            eventHandled.fulfill()
            return true
        }
        try await stack.publishSettingsSentinel()
        await fulfillment(of: [eventHandled], timeout: 2)

        let secondStopRequested = expectation(description: "Second stop requested")
        var secondStopReturned = false
        let secondShutdown = Task {
            secondStopRequested.fulfill()
            await state.stop()
            secondStopReturned = true
        }
        await fulfillment(of: [secondStopRequested], timeout: 1)
        XCTAssertFalse(secondStopReturned, "Concurrent stop callers join backend shutdown")
        XCTAssertEqual(shutdownContinuations.count, 1)
        shutdownContinuations.forEach { $0.resume() }
        await shutdown.value
        await secondShutdown.value

        XCTAssertEqual(stack.client.startCount, 1)
        XCTAssertEqual(stack.client.stopCount, 1)
        XCTAssertTrue(stack.client.historyPageCursors.isEmpty, "Stopping startup skips initial history loads")
        XCTAssertEqual(state.startupPhase, .idle, "A late startup must not publish running after stop")
    }

    func testStartRecordsStartupFailureWithoutFallback() async throws {
        let stack = try await makeStack(items: 2)
        stack.client.onStart = { _, _ in throw InterceptingClipboardService.InjectedFailure() }
        let state = makeAppState(stack)

        await state.start()

        guard case .startupFailed(let failure) = state.startupPhase else {
            return XCTFail("Expected startup failure state")
        }
        XCTAssertTrue(state.service === stack.client, "A failing service is never replaced")
        XCTAssertEqual(state.historyViewModel.items, [])
        XCTAssertEqual(state.historyViewModel.totalCount, 0)
        XCTAssertTrue(failure.diagnostics.contains("Scopy startup failed"))
        XCTAssertTrue(failure.diagnostics.contains("InterceptingClipboardService"))
        XCTAssertTrue(failure.diagnostics.contains("Injected test failure"))
    }

    func testRetryStartRecoversAfterTransientFailure() async throws {
        let stack = try await makeStack(items: 3)
        var failuresRemaining = 1
        stack.client.onStart = { _, proceed in
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                throw InterceptingClipboardService.InjectedFailure()
            }
            try await proceed()
        }
        let state = makeAppState(stack)

        await state.start()
        guard case .startupFailed = state.startupPhase else {
            return XCTFail("Expected first start to fail")
        }
        XCTAssertEqual(stack.client.startCount, 1)
        XCTAssertTrue(state.historyViewModel.items.isEmpty)

        await state.start()

        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            state.startupPhase == .running && state.historyViewModel.items.count == 3
        }, message: "Retry should recover startup and load history")

        XCTAssertEqual(stack.client.startCount, 2)

        await state.start()
        XCTAssertEqual(stack.client.startCount, 2, "Starting a running service must not subscribe twice")
        let stopCount = stack.client.stopCount
        await state.stop()
        XCTAssertEqual(stack.client.stopCount, stopCount + 1)
        XCTAssertEqual(state.startupPhase, .idle)
    }

    func testCopyStartupDiagnosticsWritesFailureDetailsToPasteboard() async throws {
        let stack = try await makeStack()
        stack.client.onStart = { _, _ in throw InterceptingClipboardService.InjectedFailure() }
        let state = makeAppState(stack)

        await state.start()
        state.copyStartupDiagnostics(to: stack.pasteboard)

        let copied = stack.pasteboard.string(forType: .string) ?? ""
        XCTAssertTrue(copied.contains("Scopy startup failed"))
        XCTAssertTrue(copied.contains("InterceptingClipboardService"))
    }

    // MARK: - Events

    /// A committed settings change applies the hotkey with the new settings and reloads nothing.
    func testSettingsChangedAppliesHotkey() async throws {
        let stack = try await makeStack(items: 3)
        let state = makeAppState(stack)

        var hotkeyApplied = false
        var appliedKeyCode: UInt32 = 0
        var appliedModifiers: UInt32 = 0
        state.applyHotKeyHandler = { keyCode, modifiers in
            hotkeyApplied = true
            appliedKeyCode = keyCode
            appliedModifiers = modifiers
            return true
        }

        await state.start()
        let pageReadsAfterStart = stack.client.historyPageCursors.count

        let current = try await stack.client.getSettings()
        var settings = current
        settings.hotkeyKeyCode += 1
        settings.hotkeyModifiers += 1
        _ = try await stack.client.updateSettings(SettingsPatch.from(baseline: current, draft: settings))

        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            hotkeyApplied
        }, message: "Hotkey handler should be called on settingsChanged")

        XCTAssertEqual(appliedKeyCode, settings.hotkeyKeyCode)
        XCTAssertEqual(appliedModifiers, settings.hotkeyModifiers)
        XCTAssertEqual(stack.client.historyPageCursors.count, pageReadsAfterStart)
    }

    func testSettingsChangedReloadsHistoryForThumbnailSettingsChange() async throws {
        let stack = try await makeStack(items: 3)
        let state = makeAppState(stack)

        await state.start()
        let pageReadsAfterStart = stack.client.historyPageCursors.count

        let current = try await stack.client.getSettings()
        var settings = current
        settings.thumbnailHeight = current.thumbnailHeight + 8
        _ = try await stack.client.updateSettings(SettingsPatch.from(baseline: current, draft: settings))

        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            stack.client.historyPageCursors.count > pageReadsAfterStart
        }, message: "thumbnail settings changes should reload history so thumbnail paths are refreshed")
        XCTAssertEqual(state.historyViewModel.items.count, 3)
    }

    /// The backend generates thumbnails only for images, so these thumbnail events are injected.
    func testThumbnailUpdatedUpdatesItemWithoutReordering() async throws {
        let stack = try await makeStack(items: 5)
        let state = makeAppState(stack)

        await state.start()

        let originalOrder = state.historyViewModel.items.map(\.id)
        let target = state.historyViewModel.items[2]
        let thumbnailPath = "/tmp/scopy-test-thumbnail-\(UUID().uuidString).png"

        stack.client.inject(.thumbnailUpdated(
            itemID: target.id,
            expectedType: target.type,
            expectedContentHash: target.contentHash,
            thumbnailPath: thumbnailPath
        ))
        await assertEventually(timeout: 1.0, pollInterval: 0.01, {
            state.historyViewModel.items.first(where: { $0.id == target.id })?.thumbnailPath == thumbnailPath
        }, message: "Thumbnail path should be updated in place")

        XCTAssertEqual(state.historyViewModel.items.map(\.id), originalOrder, "Thumbnail updates should not reorder items")
    }

    func testThumbnailUpdatedRejectsAStaleContentRevision() async throws {
        let stack = try await makeStack(items: 5)
        let state = makeAppState(stack)

        await state.start()

        let target = try XCTUnwrap(state.historyViewModel.items.first(where: { !$0.isPinned }))
        let validPath = "/tmp/scopy-current-thumbnail-\(UUID().uuidString).png"
        stack.client.inject(.thumbnailUpdated(
            itemID: target.id,
            expectedType: target.type,
            expectedContentHash: target.contentHash,
            thumbnailPath: validPath
        ))
        await assertEventually(timeout: 1.0, pollInterval: 0.01, {
            state.historyViewModel.items.first(where: { $0.id == target.id })?.thumbnailPath == validPath
        }, message: "Current thumbnail should be applied")

        stack.client.inject(.thumbnailUpdated(
            itemID: target.id,
            expectedType: target.type,
            expectedContentHash: "superseded-\(target.contentHash)",
            thumbnailPath: "/tmp/scopy-stale-thumbnail.png"
        ))
        // The real pin commit follows the injected event in the stream: once pinning is visible,
        // the stale thumbnail event ahead of it has also been handled.
        try await stack.client.pin(itemID: target.id)
        await assertEventually(timeout: 2.0, pollInterval: 0.01, {
            state.historyViewModel.items.first(where: { $0.id == target.id })?.isPinned == true
        }, message: "Sentinel event should be processed")

        XCTAssertEqual(
            state.historyViewModel.items.first(where: { $0.id == target.id })?.thumbnailPath,
            validPath,
            "A thumbnail generated for an older content hash must not attach to the replacement"
        )

        // Only image optimization replaces a row's content hash, so the replacement is synthetic.
        let replacement = ClipboardItemDTO(
            id: target.id, type: target.type, contentHash: "replacement-\(target.contentHash)",
            plainText: "replacement payload", note: target.note, appBundleID: target.appBundleID,
            createdAt: target.createdAt, lastUsedAt: target.lastUsedAt, isPinned: true,
            sizeBytes: 19, fileSizeBytes: target.fileSizeBytes, thumbnailPath: nil,
            storageRef: target.storageRef, useCount: target.useCount
        )
        stack.client.inject(try await stack.syntheticCommit(.itemsChanged([replacement], kind: .content)))
        await assertEventually(timeout: 1.0, pollInterval: 0.01, {
            state.historyViewModel.items.first(where: { $0.id == target.id })?.contentHash == replacement.contentHash
        }, message: "Replacement content should be applied")
        XCTAssertNil(
            state.historyViewModel.items.first(where: { $0.id == target.id })?.thumbnailPath,
            "A changed content identity must not inherit the old thumbnail"
        )
    }
}
