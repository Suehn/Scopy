import AppKit
import SwiftUI
import XCTest
import ScopyKit
import ScopyUISupport

@testable import Scopy

/// Drives the real list: idle text rows are drawn without a SwiftUI tree, and interaction
/// mounts the full row only for as long as it is needed.
@MainActor
final class HistoryRowInteractionTests: XCTestCase {
    func testPointerMountsOneRowAndLeavingReturnsItToDrawing() async throws {
        let list = try await makeList()
        let cells = try list.cells()
        XCTAssertTrue(cells.allSatisfy { $0.isDrawn && $0.subviews.isEmpty })

        for cell in cells.prefix(5) {
            cell.mouseEntered(with: try list.crossing(.mouseEntered))
            XCTAssertFalse(cell.isDrawn, "The hovered row is interactive at once")
            cell.mouseExited(with: try list.crossing(.mouseExited))
        }
        await waitUntil { cells.allSatisfy(\.isDrawn) }

        XCTAssertTrue(cells.allSatisfy { $0.isDrawn && $0.subviews.isEmpty }, "A sweep leaves no hosts behind")
        list.model.selectedID = cells[2].item?.id
        XCTAssertTrue(cells[2].live.isSelected, "A released row receives live state again")
    }

    /// The path may be on a volume that has stopped answering, and the menu is built with the row.
    func testMountingAFileRowNeverChecksItsFilesOnTheMainThread() async throws {
        let path = "/Volumes/stuck/\(UUID().uuidString).txt"
        let list = try await makeList(file: path)
        let cell = try XCTUnwrap(list.cells().first { $0.item?.type == .file })
        let selector = #selector(FileManager.fileExists(atPath:isDirectory:))
        let method = try XCTUnwrap(class_getInstanceMethod(FileManager.self, selector))
        let original = method_getImplementation(method)
        typealias Exists = @convention(c) (FileManager, Selector, NSString, UnsafeMutablePointer<ObjCBool>?) -> Bool
        let callOriginal = unsafeBitCast(original, to: Exists.self)
        nonisolated(unsafe) var mainThreadChecks = 0
        let recording: @convention(block) (FileManager, NSString, UnsafeMutablePointer<ObjCBool>?) -> Bool = { manager, checked, isDirectory in
            if Thread.isMainThread, checked as String == path { mainThreadChecks += 1 }
            return callOriginal(manager, selector, checked, isDirectory)
        }
        method_setImplementation(method, imp_implementationWithBlock(recording))
        defer { method_setImplementation(method, original) }

        cell.mouseEntered(with: try list.crossing(.mouseEntered))
        cell.layoutSubtreeIfNeeded()
        XCTAssertFalse(cell.isDrawn, "The row is mounted")
        XCTAssertEqual(mainThreadChecks, 0)
        cell.mouseExited(with: try list.crossing(.mouseExited))
    }

    func testScrollingDefersHoverAndRestoresOnlyTheRowStillUnderThePointer() async throws {
        let list = try await makeList()
        let cells = try list.cells()
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        cells[1].mouseEntered(with: try list.crossing(.mouseEntered))
        cells[1].mouseExited(with: try list.crossing(.mouseExited))
        cells[2].mouseEntered(with: try list.crossing(.mouseEntered))
        XCTAssertTrue(cells.allSatisfy(\.isDrawn), "Scrolling mounts nothing")

        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        XCTAssertTrue(cells[2].isDrawn, "The cooldown still applies")
        await waitUntil { !cells[2].isDrawn }

        XCTAssertFalse(cells[2].isDrawn)
        XCTAssertTrue(cells[1].isDrawn)
    }

    func testARecycledCellDropsItsPendingHover() async throws {
        let list = try await makeList()
        let cell = try XCTUnwrap(list.cells().first)
        let area = try XCTUnwrap(cell.trackingAreas.first)
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        cell.mouseEntered(with: try list.crossing(.mouseEntered))
        cell.unbind()
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await Task.sleep(for: .milliseconds(450))

        XCTAssertFalse(cell.trackingAreas.contains { $0 === area }, "Reuse under a resting pointer must report it entering")
        XCTAssertEqual(cell.trackingAreas.count, 1)
        XCTAssertNil(cell.item)
        XCTAssertTrue(cell.subviews.isEmpty)
    }

    func testDrawnRowExposesTheActivationButton() async throws {
        let list = try await makeList()
        let cell = try list.cells()[1]
        let item = try XCTUnwrap(cell.item)
        let button = try XCTUnwrap(cell.accessibilityChildren()?.first as? NSAccessibilityElement)
        XCTAssertEqual(button.accessibilityRole(), .button)
        XCTAssertEqual(button.accessibilityIdentifier(), "HistoryItem.MainAction")
        XCTAssertEqual(button.accessibilityHelp(), String(localized: "Activate this history item"))
        XCTAssertTrue(try XCTUnwrap(button.accessibilityLabel()).hasPrefix(item.plainText))
        XCTAssertFalse(button.isAccessibilitySelected())

        list.model.selectedID = item.id
        list.model.setQuickSlotHintsVisible(true)
        XCTAssertTrue(button.isAccessibilitySelected(), "A client holding the element sees the new state")
        XCTAssertTrue(try XCTUnwrap(button.accessibilityLabel()).hasSuffix("⌘2"))

        var closed = false
        list.model.closePanelHandler = { closed = true }
        XCTAssertTrue(button.accessibilityPerformPress())
        await waitUntil { closed }
        XCTAssertTrue(closed, "Pressing copies the item and closes the panel")
        XCTAssertTrue(cell.isDrawn, "Pressing needs no mounted row")
    }

    func testButtonKeptByAnAccessibilityClientCanActivateTheSameRowAfterHover() async throws {
        let list = try await makeList()
        let cell = try list.cells()[1]
        let button = try XCTUnwrap(cell.accessibilityChildren()?.first as? NSAccessibilityElement)
        cell.mouseEntered(with: try list.crossing(.mouseEntered))
        XCTAssertFalse(cell.isDrawn)

        var closed = false
        list.model.closePanelHandler = { closed = true }
        XCTAssertTrue(button.accessibilityPerformPress())
        await waitUntil { closed }
        XCTAssertTrue(closed)
    }

    /// A client may keep an element after the table reuses its cell for another item.
    func testAHeldAccessibilityButtonNeverActsOnTheItemThatReusedItsCell() async throws {
        let list = try await makeList()
        let held = try list.cells().map { cell in
            (cell, cell.item?.id, try XCTUnwrap(cell.accessibilityChildren()?.first as? NSAccessibilityElement))
        }
        var closed = false
        list.model.closePanelHandler = { closed = true }
        list.table.scrollRowToVisible(list.table.numberOfRows - 1)
        await waitUntil { held.contains { $0.0.item != nil && $0.0.item?.id != $0.1 } }
        let reused = held.filter { $0.0.item != nil && $0.0.item?.id != $0.1 }
        XCTAssertFalse(reused.isEmpty, "The table reuses cells for other items")

        for (cell, _, button) in reused {
            XCTAssertFalse(button.accessibilityPerformPress())
            XCTAssertFalse(button.accessibilityPerformShowMenu())
            XCTAssertTrue(cell.isDrawn, "The stale element mounts nothing")
            let current = try XCTUnwrap(cell.accessibilityChildren()?.first as? NSAccessibilityElement)
            XCTAssertFalse(current === button)
            XCTAssertTrue(try XCTUnwrap(current.accessibilityLabel()).hasPrefix(try XCTUnwrap(cell.item).plainText))
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(closed, "No other item was activated")
    }

    func testAHeldAccessibilityButtonFollowsTheRowWidth() async throws {
        let list = try await makeList()
        let cell = try list.cells()[1]
        let button = try XCTUnwrap(cell.accessibilityChildren()?.first as? NSAccessibilityElement)
        let width = cell.bounds.width
        let buttonWidth = button.accessibilityFrame().width
        list.window.setContentSize(NSSize(width: 700, height: 480))
        await waitUntil { cell.bounds.width > width }
        XCTAssertGreaterThan(cell.bounds.width, width)
        XCTAssertEqual(button.accessibilityFrame().width - buttonWidth, cell.bounds.width - width, accuracy: 0.5)
    }

    /// Popovers hang from the hosting view, so it must be in the tree while it is mounted.
    func testAMountedRowIsItsHostingViewToAccessibility() async throws {
        let list = try await makeList()
        let cell = try list.cells()[1]
        let corner = list.window.convertPoint(toScreen: cell.convert(NSPoint(x: 1, y: 1), to: nil))
        XCTAssertTrue(cell.isAccessibilityElement())
        XCTAssertTrue(cell.accessibilityHitTest(corner) as AnyObject === cell)

        cell.mouseEntered(with: try list.crossing(.mouseEntered))
        cell.layoutSubtreeIfNeeded()
        let host = try XCTUnwrap(cell.subviews.first)
        XCTAssertFalse(cell.isAccessibilityElement())
        XCTAssertEqual(host.accessibilityIdentifier(), "History.Cell")
        XCTAssertTrue(cell.accessibilityHitTest(corner) as AnyObject === host)
        XCTAssertTrue(NSAccessibility.unignoredAncestor(of: cell) as AnyObject !== cell)
        XCTAssertTrue(NSAccessibility.unignoredChildren(from: [cell]).contains { $0 as AnyObject === host })

        cell.mouseExited(with: try list.crossing(.mouseExited))
        await waitUntil { cell.isDrawn }
        XCTAssertTrue(cell.isAccessibilityElement())
    }

    // MARK: - Composited rows

    /// Every visible row has exactly one layer, on whole pixels where the table has the row.
    func testCompositedRowsFollowTheTableAndLeaveWithTheWindow() async throws {
        let list = try await makeList()
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        var sublayers: [CALayer] { list.table.layer?.sublayers ?? [] }
        func rowLayers() -> [CALayer] { sublayers.filter { $0.zPosition == -1 && !$0.isHidden && $0.contents != nil } }
        func expected() throws -> [CGFloat] {
            try list.cells().filter { list.table.convert($0.bounds, from: $0).intersects(scroll.contentView.bounds) }
                .map { list.table.convert($0.bounds, from: $0).minY }.sorted()
        }
        await waitUntil { !rowLayers().isEmpty }
        XCTAssertFalse(rowLayers().isEmpty, "The slow first drawing happens before the panel opens")
        await waitUntil { rowLayers().isEmpty }
        XCTAssertTrue(rowLayers().isEmpty, "A closed panel holds no rows")
        list.window.orderFront(nil)
        for offset in [0, 300, 31.5, 0, 700] as [CGFloat] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            scroll.displayIfNeeded()
            let wanted = try expected()
            await waitUntil { rowLayers().map(\.position.y).sorted() == wanted }
            XCTAssertEqual(rowLayers().map(\.position.y).sorted(), wanted, "At offset \(offset)")
            XCTAssertEqual(Set(rowLayers().compactMap { ($0.contents as AnyObject?).map(ObjectIdentifier.init) }).count, wanted.count, "No two rows share pixels")
        }

        list.window.orderOut(nil)
        await waitUntil { rowLayers().isEmpty }
        XCTAssertTrue(sublayers.allSatisfy { $0.zPosition >= 0 }, "Nothing of the canvas stays behind")
        list.window.orderFront(nil)
        scroll.displayIfNeeded()
        let reopened = try expected()
        await waitUntil { rowLayers().map(\.position.y).sorted() == reopened }
        XCTAssertEqual(rowLayers().map(\.position.y).sorted(), reopened, "Reopening shows the same rows")
    }

    func testCompositedSelectionIsALayerUnderTheRowAndEndsAfterItsFade() async throws {
        let list = try await makeList()
        list.window.orderFront(nil)
        list.table.enclosingScrollView?.displayIfNeeded()
        await waitUntil { list.table.layer?.sublayers?.contains { $0.zPosition == -1 } == true }
        // Showing the window may draw the rows once more, for its screen.
        try await Task.sleep(for: .milliseconds(100))
        let document = try XCTUnwrap(list.table.layer)
        func highlights() -> [CALayer] { (document.sublayers ?? []).filter { $0.zPosition == -2 } }
        let cells = try list.cells(), first = try XCTUnwrap(cells[1].item?.id), second = try XCTUnwrap(cells[2].item?.id)
        let before = document.sublayers?.first { $0.zPosition == -1 && $0.position.y == list.table.convert(cells[1].bounds, from: cells[1]).minY }?.contents as AnyObject?
        list.model.selectedID = first
        await waitUntil { highlights().count == 1 }
        XCTAssertEqual(highlights().map(\.opacity), [1])
        XCTAssertEqual(highlights().first?.position.y, list.table.convert(cells[1].bounds, from: cells[1]).minY)
        XCTAssertNotNil(before)
        XCTAssertTrue(document.sublayers?.contains { ($0.contents as AnyObject?) === before } == true, "Selecting a row does not draw it again")

        list.model.selectedID = second
        await waitUntil { highlights().count == 2 }
        XCTAssertEqual(highlights().map(\.opacity).sorted(), [0, 1], "The old highlight fades while the new one appears")
        await waitUntil { highlights().count == 1 }
        XCTAssertEqual(highlights().first?.position.y, list.table.convert(cells[2].bounds, from: cells[2]).minY)
    }

    /// The highlight does not wait for the interactive row that an image needs for its button.
    func testASelectedImageRowIsHighlightedBeforeItIsMounted() async throws {
        let list = try await makeList(images: 40)
        list.window.orderFront(nil)
        list.table.enclosingScrollView?.displayIfNeeded()
        await waitUntil { list.table.layer?.sublayers?.contains { $0.zPosition == -1 } == true }
        func highlights() -> [CGFloat] {
            (list.table.layer?.sublayers ?? []).filter { $0.zPosition == -2 && $0.opacity == 1 }.map(\.position.y)
        }
        func top(_ cell: HistoryRowCell) -> CGFloat { list.table.convert(cell.bounds, from: cell).minY }
        let cells = try list.cells().filter { $0.item?.type == .image }

        list.model.selectedID = cells[0].item?.id
        XCTAssertTrue(cells[0].isDrawn, "Selecting mounts nothing yet")
        list.table.enclosingScrollView?.displayIfNeeded()
        await waitUntil { !cells[0].isDrawn }
        XCTAssertFalse(cells[0].isDrawn)
        XCTAssertEqual(highlights(), [top(cells[0])], "The canvas keeps the highlight behind the mounted row")

        // Holding an arrow key passes several images in one turn.
        for cell in cells[1...3] { list.model.selectedID = cell.item?.id }
        await waitUntil { !cells[3].isDrawn && cells[0].isDrawn }
        XCTAssertTrue(cells[1].isDrawn && cells[2].isDrawn, "Passed rows are not mounted")
        XCTAssertEqual(highlights(), [top(cells[3])])

        list.model.selectedID = nil
        await waitUntil { cells[3].isDrawn && highlights().isEmpty }
        XCTAssertTrue(cells.allSatisfy(\.isDrawn))
        XCTAssertEqual(highlights(), [])
    }

    /// Only a selection that is made in view fades in.
    func testASelectedImageRowIsHighlightedAtOnceWhenItComesBackIntoView() async throws {
        let list = try await makeList(images: 40)
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        list.window.orderFront(nil)
        await waitUntil { list.table.layer?.sublayers?.contains { $0.zPosition == -1 } == true }
        func highlights() -> [CALayer] { (list.table.layer?.sublayers ?? []).filter { $0.zPosition == -2 } }
        /// On screen at this moment, in the middle of a fade or not.
        func opacity() -> Float? { highlights().first?.presentation()?.opacity }
        /// The canvas updates its layers when the frame is committed.
        func draw() {
            scroll.displayIfNeeded()
            CATransaction.flush()
        }
        func scrollTo(_ y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            draw()
        }
        let cell = try XCTUnwrap(list.cells().first { $0.item?.type == .image })
        let bottom = list.table.convert(cell.bounds, from: cell).maxY
        list.model.selectedID = cell.item?.id
        draw()
        XCTAssertLessThan(try XCTUnwrap(opacity()), 0.9, "Selecting a row in view fades")
        await waitUntil { !cell.isDrawn && opacity() == 1 }

        scrollTo(bottom + 4)
        XCTAssertEqual(highlights().count, 0)
        scrollTo(bottom - 20)
        XCTAssertEqual(opacity(), 1)
    }

    /// Without the canvas, a mounted row has to draw the selection that the canvas drew behind it.
    func testASelectedImageRowKeepsItsHighlightWhenTheCanvasFails() async throws {
        let list = try await makeList(images: 40)
        list.window.orderFront(nil)
        await waitUntil { list.table.layer?.sublayers?.contains { $0.zPosition == -1 } == true }
        let canvas = try XCTUnwrap(list.table.enclosingScrollView?.subviews.compactMap { $0 as? HistoryCanvas }.first)
        let cell = try XCTUnwrap(list.cells().first { $0.item?.type == .image })
        list.model.selectedID = cell.item?.id
        await waitUntil { !cell.isDrawn }
        /// The mounted row's own pixels, near the left edge of its card.
        func tint() -> CGFloat? {
            guard let host = cell.subviews.first, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap.colorAt(x: Int(20 * CGFloat(bitmap.pixelsWide) / host.bounds.width), y: bitmap.pixelsHigh / 2)?.alphaComponent
        }
        XCTAssertEqual(tint(), 0, "The canvas draws it")

        canvas.didFail?()
        await waitUntil { canvas.superview == nil && (tint() ?? 0) > 0.1 }
        XCTAssertGreaterThan(try XCTUnwrap(tint()), 0.1)
    }

    /// A row the pointer already mounted draws its own selection; two highlights would add up.
    func testARowMountedByThePointerHighlightsItself() async throws {
        let list = try await makeList(images: 40)
        list.window.orderFront(nil)
        list.table.enclosingScrollView?.displayIfNeeded()
        await waitUntil { list.table.layer?.sublayers?.contains { $0.zPosition == -1 } == true }
        let cell = try XCTUnwrap(list.cells().first { $0.item?.type == .image })
        cell.mouseEntered(with: try list.crossing(.mouseEntered))
        list.model.selectedID = cell.item?.id
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(cell.isDrawn)
        XCTAssertNil(cell.selectionOnCanvas)
        XCTAssertFalse(list.table.layer?.sublayers?.contains { $0.zPosition == -2 } == true)
    }

    /// Scrolling only touches rows that come and go; everything else must still reach the canvas.
    func testCompositedRowsFollowChangesBetweenScrollSteps() async throws {
        let list = try await makeList()
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        list.window.orderFront(nil)
        func shown() -> [CGFloat] {
            (list.table.layer?.sublayers ?? []).filter { $0.zPosition == -1 && !$0.isHidden && $0.contents != nil }
                .map(\.position.y).sorted()
        }
        func wanted() throws -> [CGFloat] {
            try list.cells().filter { list.table.convert($0.bounds, from: $0).intersects(scroll.contentView.bounds) }
                .map { list.table.convert($0.bounds, from: $0).minY }.sorted()
        }
        func settle(_ message: String) async throws {
            await waitUntil { (try? wanted()) == shown() }
            XCTAssertEqual(shown(), try wanted(), message)
        }
        try await settle("Opened")
        for step in 1...30 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 7))
            scroll.reflectScrolledClipView(scroll.contentView)
            if step == 10 { try await settle("After small steps") }
        }
        try await settle("After more small steps")

        let removed = try XCTUnwrap(list.cells()[3].item)
        await list.model.delete(removed)
        await waitUntil { (try? list.cells().contains { $0.item?.id == removed.id }) == false }
        try await settle("A row in the middle was deleted")

        list.window.setContentSize(NSSize(width: 520, height: 360))
        try await settle("The window was resized")
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        list.window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(shown(), [], "A closed panel holds no rows")
        list.window.orderFront(nil)
        try await settle("Reopened")
    }

    // MARK: - Thumbnails

    /// A page can hold more images than the backend queues. The rest is turned away, and must get
    /// its thumbnails once its rows are looked at.
    func testImagesTurnedAwayByAFullQueueGetTheirThumbnailsInView() async throws {
        let list = try await makeList(images: 240, imageData: try Self.picture())
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        list.window.orderFront(nil)
        await list.model.loadMore()
        await waitUntil { list.table.numberOfRows > 240 }
        XCTAssertGreaterThan(list.table.numberOfRows, 240)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: list.table.rect(ofRow: 220).minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.displayIfNeeded()
        func waiting() throws -> Int { try list.cells().filter { $0.item?.type == .image && $0.awaitsThumbnail }.count }
        XCTAssertGreaterThan(try waiting(), 0, "The last images of the page start without a thumbnail")
        await waitUntil { (try? waiting()) == 0 }
        let stuck: [String] = try list.cells().filter { $0.item?.type == .image && $0.awaitsThumbnail }.map { cell in
            cell.item?.thumbnailPath.map { "file exists: \(FileManager.default.fileExists(atPath: $0)), cached: \(ThumbnailCache.shared.cachedImage(path: $0) != nil)" } ?? "no path"
        }
        XCTAssertEqual(stuck, [], "Rows in view still show a placeholder")
    }

    /// The new thumbnails are written to the same files as the old ones.
    func testANewThumbnailHeightReachesTheRowsInView() async throws {
        let list = try await makeList(images: 45, imageData: try Self.picture())
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        list.window.orderFront(nil)
        func heights() -> Set<CGFloat?> {
            Set(((try? list.cells()) ?? []).filter { $0.item?.type == .image }.map { $0.thumbnail?.size.height })
        }
        await waitUntil { list.model.items.allSatisfy { $0.type != .image || $0.thumbnailPath != nil } && !heights().contains(nil) }
        for (height, offset) in [(60, 0), (52, 1500)] as [(Int, CGFloat)] {
            var draft = list.settings.settings
            draft.thumbnailHeight = height
            _ = try await list.settings.updateSettings(.from(baseline: list.settings.settings, draft: draft))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            await waitUntil { heights() == [CGFloat(height)] }
            XCTAssertEqual(heights(), [CGFloat(height)])
        }
    }

    /// The files of the old height are gone. A row that was out of view has to ask again.
    func testANewThumbnailHeightReachesFilteredRowsOutOfView() async throws {
        let list = try await makeList(images: 45, imageData: try Self.picture())
        let scroll = try XCTUnwrap(list.table.enclosingScrollView)
        list.window.orderFront(nil)
        list.model.typeFilter = .image
        list.model.search()
        await waitUntil { list.model.items.count == 45 && list.model.items.allSatisfy { $0.thumbnailPath != nil } }
        let paths = Set(list.model.items.compactMap(\.thumbnailPath))
        XCTAssertEqual(paths.count, 45)

        var draft = list.settings.settings
        draft.thumbnailHeight = 60
        _ = try await list.settings.updateSettings(.from(baseline: list.settings.settings, draft: draft))
        await waitUntil { ((try? list.cells()) ?? []).allSatisfy { $0.thumbnail?.size.height == 60 } }
        XCTAssertTrue(try list.cells().allSatisfy { $0.thumbnail?.size.height == 60 })

        scroll.contentView.scroll(to: NSPoint(x: 0, y: list.table.bounds.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        await waitUntil { ((try? list.cells()) ?? []).allSatisfy { $0.thumbnail?.size.height == 60 } }
        XCTAssertTrue(try list.cells().allSatisfy { $0.thumbnail?.size.height == 60 }, "The last rows were out of view")
    }

    func testANewAccentColorRedrawsTheRowsAndTheSelection() async throws {
        let list = try await makeList()
        list.window.orderFront(nil)
        list.model.selectedID = try list.cells()[1].item?.id
        func contents(_ z: CGFloat) -> [ObjectIdentifier] {
            (list.table.layer?.sublayers ?? []).filter { $0.zPosition == z && !$0.isHidden }
                .compactMap { ($0.contents as AnyObject?).map(ObjectIdentifier.init) }
        }
        await waitUntil { contents(-1).count > 5 && contents(-2).count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        let rows = Set(contents(-1)), highlight = contents(-2)

        NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        await waitUntil { rows.isDisjoint(with: contents(-1)) && contents(-2) != highlight }
        XCTAssertTrue(rows.isDisjoint(with: contents(-1)))
        XCTAssertNotEqual(contents(-2), highlight)
    }

    /// A list shorter than its viewport changes neither its size nor its offset.
    func testRowsOfAShortListMoveUpWhenTheCollapsedPinnedHeaderGoes() async throws {
        let list = try await makeList()
        list.window.orderFront(nil)
        let pinned = list.model.items[0], kept = list.model.items[1...5].map(\.id)
        await list.model.togglePin(pinned)
        await waitUntil { list.model.pinnedItems.count == 1 }
        list.model.isPinnedCollapsed = true
        list.model.searchMode = .regex
        list.model.searchQuery = "item [0-5]$"
        list.model.search()
        await waitUntil { list.model.items.map(\.id) == [pinned.id] + kept && list.table.numberOfRows == 7 }
        func shown() -> [CGFloat] {
            (list.table.layer?.sublayers ?? []).filter { $0.zPosition == -1 && !$0.isHidden && $0.contents != nil }.map(\.position.y).sorted()
        }
        func wanted() -> [CGFloat] {
            (0..<list.table.numberOfRows).compactMap { row in
                (list.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryRowCell).map { list.table.convert($0.bounds, from: $0).minY }
            }.sorted()
        }
        await waitUntil { shown().count == 5 && shown() == wanted() }
        XCTAssertEqual(shown(), wanted())
        let before = shown()

        await list.model.delete(pinned)
        await waitUntil { list.table.numberOfRows == 6 && shown() == wanted() }
        XCTAssertLessThan(wanted()[0], before[0])
        XCTAssertEqual(shown(), wanted())
    }

    /// Large enough that a page is read much faster than its thumbnails are made.
    private static func picture() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1600, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for index in 0..<200 {
            context.setFillColor(red: CGFloat(index % 7) / 7, green: CGFloat(index % 11) / 11, blue: CGFloat(index % 13) / 13, alpha: 1)
            context.fill(CGRect(x: index * 37 % 1500, y: index * 53 % 1100, width: 140, height: 140))
        }
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    // MARK: - Harness

    @MainActor
    private struct List {
        let model: HistoryViewModel
        let settings: SettingsViewModel
        let window: NSWindow
        let table: NSTableView

        func cells() throws -> [HistoryRowCell] {
            let rows = table.rows(in: table.visibleRect)
            let cells = (rows.location..<NSMaxRange(rows)).compactMap {
                table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? HistoryRowCell
            }
            return try XCTUnwrap(cells.count > 5 ? cells : nil, "The list shows drawn rows")
        }

        func crossing(_ type: NSEvent.EventType) throws -> NSEvent {
            let event = NSEvent.enterExitEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
            )
            return try XCTUnwrap(event)
        }
    }

    /// - Parameter images: Image items above the text items. Without `imageData` they keep their placeholder.
    private func makeList(images: Int = 0, imageData: Data? = nil, file: String? = nil) async throws -> List {
        let stack = try await RealStack.service(start: false)
        addTeardownBlock { await stack.tearDown() }
        try await stack.insertItems(40)
        for index in 0..<images {
            try await stack.insert("image \(index)", type: .image, lastUsedAt: Date().addingTimeInterval(Double(images - index)), data: imageData)
        }
        if let file {
            try await stack.insert(file, type: .file, lastUsedAt: Date().addingTimeInterval(1))
        }
        try await stack.start()
        let appState = AppState.forTesting(service: stack.client)
        addTeardownBlock { await appState.stop() }
        await appState.start()
        let host = NSHostingView(
            rootView: RowListHost()
                .environment(appState.historyViewModel)
                .environment(appState.settingsViewModel)
        )
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        addTeardownBlock { window.close() }
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            return (Self.table(in: host)?.numberOfRows ?? 0) > 5
        }
        return List(model: appState.historyViewModel, settings: appState.settingsViewModel, window: window, table: try XCTUnwrap(Self.table(in: host)))
    }

    private static func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { table(in: $0) }.first
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private struct RowListHost: View {
    @FocusState private var searchFocused: Bool

    var body: some View {
        HistoryListView(searchFocused: $searchFocused, openSettings: nil)
    }
}
