import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import Scopy
@testable import ScopyKit

@MainActor
final class FloatingPanelTests: XCTestCase {
    private final class RecordingPanel: FloatingPanel {
        var dragEvents: [NSEvent] = []
        var makeKeyCount = 0

        /// Tests never take the keyboard from the person using the machine.
        override func makeKey() { makeKeyCount += 1 }

        override func performDrag(with event: NSEvent) {
            dragEvents.append(event)
        }
    }

    func testBackgroundDragUsesTheOriginalClickAndRespectsControlAncestors() throws {
        let panel = RecordingPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 260)) { Color.clear }
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        let background = NSVisualEffectView(frame: content.bounds)
        content.addSubview(background)
        let point = NSPoint(x: 80, y: 80)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let parent = try XCTUnwrap(content.superview)
        let hit = try XCTUnwrap(content.hitTest(parent.convert(point, from: nil)))
        XCTAssertTrue(hit === background)
        hit.mouseDown(with: click)
        XCTAssertTrue(panel.dragEvents.first === click)

        // A non-opaque view inside a control must not turn it into a drag handle,
        // even if a mouse down goes unhandled all the way up to the panel.
        let control = NSButton(frame: content.bounds)
        content.addSubview(control)
        control.addSubview(background)
        XCTAssertTrue(content.hitTest(parent.convert(point, from: nil)) === background)
        panel.mouseDown(with: click)
        XCTAssertEqual(panel.dragEvents.count, 1)
    }

    // MARK: - Focus Loss

    /// Stands for a popover or sheet window; its key and visible state are set by the test.
    private final class AttachedWindow: NSPanel {
        var hasFocus = false
        var isShown = true
        override var isKeyWindow: Bool { hasFocus }
        override var isVisible: Bool { isShown }
        override var canBecomeKey: Bool { true }
    }

    private func makePresentedPanel(attached: AttachedWindow? = nil) -> RecordingPanel {
        let panel = RecordingPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 260)) { Color.clear }
        if let attached { panel.addChildWindow(attached, ordered: .above) }
        panel.isPresented = true
        addTeardownBlock { @MainActor in
            if let attached { panel.removeChildWindow(attached) }
            panel.close()
        }
        return panel
    }

    private func makeAttachedWindow() -> AttachedWindow {
        let window = AttachedWindow(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 60), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    /// Makes `type` in `window` the event being handled, as `NSApp.currentEvent` reports it.
    private func beginHandling(_ type: NSEvent.EventType, in window: NSWindow?) throws {
        let event = try XCTUnwrap(type == .keyDown
            ? NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
            )
            : NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
        NSApp.postEvent(event, atStart: true)
        _ = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true)
        XCTAssertEqual(NSApp.currentEvent?.type, type)
        XCTAssertTrue(NSApp.currentEvent?.window === window)
    }

    private func runOneTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testClickingAnAttachedOrPinnedPreviewKeepsThePanelOpen() async throws {
        let popover = makeAttachedWindow()
        let nested = makeAttachedWindow()
        popover.addChildWindow(nested, ordered: .above)
        let pinned = PinnedPreviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 60), styleMask: [.titled], backing: .buffered, defer: false
        )
        pinned.isReleasedWhenClosed = false
        let panel = makePresentedPanel(attached: popover)
        for window in [popover, nested, pinned] {
            for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown] {
                try beginHandling(type, in: window)
                panel.resignKey()
                await runOneTurn()
                XCTAssertTrue(panel.isPresented)
            }
        }
    }

    func testClickingAnotherWindowClosesThePanelAtOnceEvenWithAPreviewOpen() throws {
        let other = makeAttachedWindow()
        let panel = makePresentedPanel(attached: makeAttachedWindow())
        try beginHandling(.leftMouseDown, in: other)
        panel.resignKey()
        XCTAssertFalse(panel.isPresented, "The status item reads this state right after the click")
    }

    func testFocusLeavingScopyClosesThePanel() async throws {
        let plain = makePresentedPanel()
        try beginHandling(.mouseMoved, in: nil)
        plain.resignKey()
        XCTAssertFalse(plain.isPresented)

        let withPreview = makePresentedPanel(attached: makeAttachedWindow())
        withPreview.resignKey()
        await runOneTurn()
        XCTAssertFalse(withPreview.isPresented, "An open hover preview does not hold the panel open")
    }

    /// The note editor takes focus as it opens from the context menu, without a click in it.
    func testAnAttachedWindowTakingFocusKeepsThePanelUntilFocusLeavesThatWindow() async throws {
        let editor = makeAttachedWindow()
        let panel = makePresentedPanel(attached: editor)
        try beginHandling(.keyDown, in: panel)
        panel.resignKey()
        editor.hasFocus = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: editor)
        await runOneTurn()
        XCTAssertTrue(panel.isPresented)

        // Another app is clicked while the note is being edited.
        try beginHandling(.mouseMoved, in: nil)
        editor.hasFocus = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: editor)
        await runOneTurn()
        XCTAssertFalse(panel.isPresented)
    }

    func testClosingTheNoteEditorReturnsTheKeyboardToThePanel() async throws {
        let editor = makeAttachedWindow()
        let panel = makePresentedPanel(attached: editor)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: editor)
        try beginHandling(.keyDown, in: editor)
        editor.isShown = false
        panel.removeChildWindow(editor)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: editor)
        await runOneTurn()
        XCTAssertTrue(panel.isPresented)
        XCTAssertEqual(panel.makeKeyCount, 1)
    }

    // MARK: - Keyboard

    #if !SCOPY_TSAN_TESTS

    /// An input method that takes every key offered to it, as one does with its candidates open.
    private final class InputMethodStub {
        private(set) var received: [Int] = []
        private let method: Method
        private let original: IMP

        init() throws {
            method = try XCTUnwrap(class_getInstanceMethod(
                NSTextInputContext.self, #selector(NSTextInputContext.handleEvent(_:))
            ))
            original = method_getImplementation(method)
            let handle: @convention(block) (NSTextInputContext, NSEvent) -> Bool = { [weak self] _, event in
                self?.received.append(Int(event.keyCode))
                return true
            }
            method_setImplementation(method, imp_implementationWithBlock(handle))
        }

        func remove() { method_setImplementation(method, original) }
    }

    private struct Fixture {
        let stack: RealStack
        let state: AppState
        let delegate: AppDelegate
        let panel: FloatingPanel
    }

    /// The production panel and key handling over a started service, never on screen.
    private func makeFixture(items: Int = 5, started: Bool = true) async throws -> Fixture {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(items, pinned: [0])
        try await stack.start()
        let state = AppState.forTesting(service: stack.client)
        addTeardownBlock { await state.stop() }
        let delegate = AppDelegate.forTesting(settingsStore: stack.settingsStore, appState: state)
        let panel = AppDelegate.makeMainPanel(appState: state, statusBarButton: nil)
        delegate.panel = panel
        if started { await state.start() }
        return Fixture(stack: stack, state: state, delegate: delegate, panel: panel)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func searchEditor(in panel: FloatingPanel) async throws -> NSTextView {
        await waitUntil { panel.firstResponder is NSTextView }
        return try XCTUnwrap(panel.firstResponder as? NSTextView, "The search field has the keyboard")
    }

    private func key(
        _ code: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow,
        at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: timestamp,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)
        ))
    }

    func testKeysBelongToTheInputMethodWhileItComposes() async throws {
        let fixture = try await makeFixture()
        let model = fixture.state.historyViewModel
        var closeCount = 0
        fixture.state.closePanelHandler = { closeCount += 1 }
        _ = try await searchEditor(in: fixture.panel)
        let selected = model.items[2].id
        model.selectedID = selected
        let inputMethod = try InputMethodStub()
        defer { inputMethod.remove() }

        let keys = [
            (kVK_Return, "\r"), (kVK_ANSI_KeypadEnter, "\u{3}"), (kVK_DownArrow, "\u{F701}"),
            (kVK_UpArrow, "\u{F700}"), (kVK_Tab, "\t"), (kVK_Escape, "\u{1B}")
        ]
        for (code, characters) in keys {
            if !(fixture.panel.firstResponder is NSTextView) { fixture.state.requestSearchFocus() }
            let composing = try await searchEditor(in: fixture.panel)
            composing.setMarkedText(
                "item", selectedRange: NSRange(location: 4, length: 0),  // matches every row, so a search keeps the selection
                replacementRange: NSRange(location: 0, length: (composing.string as NSString).length)
            )
            XCTAssertTrue(composing.hasMarkedText())
            fixture.panel.sendEvent(try key(code, characters, in: fixture.panel))
            await runOneTurn()
            XCTAssertEqual(model.selectedID, selected, "Key \(code) moved the list selection")
            XCTAssertEqual(closeCount, 0, "Key \(code) closed the panel")
            XCTAssertEqual(fixture.stack.client.copiedItemIDs, [], "Key \(code) copied an item")
            XCTAssertEqual(composing.string, "item", "Key \(code) changed the query")
        }
        XCTAssertEqual(inputMethod.received, keys.map(\.0))
    }

    func testNoteEditorLeavesReturnAndEscapeToTheInputMethod() async throws {
        let controller = HistoryItemRowController()
        controller.presentNoteEditor(note: nil)
        var ended: [String] = []
        let host = NSHostingView(rootView: HistoryItemFileNoteEditorView(
            controller: controller, onSave: { ended.append("save") }, onCancel: { ended.append("cancel") }
        ))
        let window = makeAttachedWindow()
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func textView(in view: NSView) -> NSTextView? {
            (view as? NSTextView) ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
        }
        let editor = try XCTUnwrap(textView(in: host))
        let inputMethod = try InputMethodStub()
        defer { inputMethod.remove() }
        for (code, characters) in [(kVK_Return, "\r"), (kVK_Escape, "\u{1B}")] {
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setMarkedText(
                "nihao", selectedRange: NSRange(location: 5, length: 0),
                replacementRange: NSRange(location: 0, length: (editor.string as NSString).length)
            )
            window.sendEvent(try key(code, characters, in: window))
            await runOneTurn()
        }
        XCTAssertEqual(ended, [])
        XCTAssertEqual(inputMethod.received, [kVK_Return, kVK_Escape])
    }

    func testListKeysWorkWhenNothingIsBeingComposed() async throws {
        let fixture = try await makeFixture()
        let model = fixture.state.historyViewModel
        var closeCount = 0
        fixture.state.closePanelHandler = { closeCount += 1 }
        _ = try await searchEditor(in: fixture.panel)
        model.selectedID = model.items[1].id

        fixture.panel.sendEvent(try key(kVK_DownArrow, "\u{F701}", in: fixture.panel))
        XCTAssertEqual(model.selectedID, model.items[2].id)
        for (index, enter) in [(kVK_Return, "\r"), (kVK_ANSI_KeypadEnter, "\u{3}")].enumerated() {
            fixture.panel.sendEvent(try key(enter.0, enter.1, in: fixture.panel))
            await waitUntil { closeCount == index + 1 }
            XCTAssertEqual(fixture.stack.client.copiedItemIDs.count, index + 1, "One press copies once")
        }
        fixture.panel.sendEvent(try key(kVK_Escape, "\u{1B}", in: fixture.panel))
        XCTAssertEqual(closeCount, 3)
    }

    func testOpeningThePanelPutsTheKeyboardIntoTheSearchField() async throws {
        let fixture = try await makeFixture(started: false)
        fixture.panel.contentView?.layoutSubtreeIfNeeded()
        fixture.panel.onOpen?()
        XCTAssertFalse(fixture.panel.firstResponder is NSTextView, "Nothing to focus while starting")
        await fixture.state.start()
        _ = try await searchEditor(in: fixture.panel)

        func table(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        let list = try XCTUnwrap(fixture.panel.contentView.flatMap(table))
        XCTAssertTrue(fixture.panel.makeFirstResponder(list))
        await waitUntil { !(fixture.panel.firstResponder is NSTextView) }
        fixture.panel.close()
        fixture.panel.onOpen?()
        _ = try await searchEditor(in: fixture.panel)
    }

    func testOpeningThePanelLeavesTheKeyboardToANoteBeingEdited() async throws {
        let fixture = try await makeFixture()
        let editor = makeAttachedWindow()
        let note = NSTextView(frame: NSRect(x: 0, y: 0, width: 60, height: 40))
        editor.contentView?.addSubview(note)
        XCTAssertTrue(editor.makeFirstResponder(note))
        fixture.panel.addChildWindow(editor, ordered: .above)
        defer { fixture.panel.removeChildWindow(editor) }
        let requests = fixture.state.searchFocusRequest
        fixture.panel.onOpen?()
        XCTAssertEqual(fixture.state.searchFocusRequest, requests)
    }

    // MARK: - Clear All

    func testCommandDeleteAsksToClearUnlessThereIsTextToDelete() async throws {
        let fixture = try await makeFixture()
        let editor = try await searchEditor(in: fixture.panel)
        let commandDelete = { try self.key(kVK_Delete, "\u{7F}", .command, in: fixture.panel) }

        editor.string = "query"
        XCTAssertNotNil(fixture.delegate.handleLocalInput(try commandDelete()), "Text keeps the key")
        XCTAssertFalse(fixture.state.isClearConfirmationPresented)

        editor.string = ""
        XCTAssertNil(fixture.delegate.handleLocalInput(try commandDelete()))
        XCTAssertTrue(fixture.state.isClearConfirmationPresented)

        fixture.state.panelDidClose()
        XCTAssertTrue(fixture.panel.makeFirstResponder(nil))
        XCTAssertNil(fixture.delegate.handleLocalInput(try commandDelete()))
        XCTAssertTrue(fixture.state.isClearConfirmationPresented)
    }

    func testInputAimedAtClearedRowsIsDropped() async throws {
        let fixture = try await makeFixture()
        let model = fixture.state.historyViewModel
        let before = ProcessInfo.processInfo.systemUptime
        await model.clearAll()
        await waitUntil { model.items.count == 1 }
        XCTAssertEqual(model.items.count, 1, "The pinned item stays")

        let click = { (timestamp: TimeInterval) in
            try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: timestamp,
                windowNumber: fixture.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        let now = ProcessInfo.processInfo.systemUptime + 1
        XCTAssertNil(fixture.delegate.handleLocalInput(try click(before)))
        XCTAssertNotNil(fixture.delegate.handleLocalInput(try click(now)))
        XCTAssertNil(fixture.delegate.handleLocalInput(try key(kVK_Return, "\r", in: fixture.panel, at: before)))
        XCTAssertNil(fixture.delegate.handleLocalInput(try key(kVK_ANSI_1, "1", .command, in: fixture.panel, at: before)))
        XCTAssertNotNil(fixture.delegate.handleLocalInput(try key(kVK_ANSI_A, "a", in: fixture.panel, at: before)))
        XCTAssertEqual(fixture.stack.client.copiedItemIDs, [])
    }
    #endif
}
