import AppKit
import SwiftUI
import XCTest

@MainActor
final class FloatingPanelTests: XCTestCase {
    private final class RecordingPanel: FloatingPanel {
        var dragEvents: [NSEvent] = []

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
}
