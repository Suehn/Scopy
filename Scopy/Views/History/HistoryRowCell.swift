import AppKit
import ScopyKit
import ScopyUISupport
import SwiftUI

/// A table cell whose idle row is drawn by the shared canvas and owns no SwiftUI tree.
///
/// The pointer, a click, a context menu or retained work mounts the interactive row in place;
/// the cell returns to drawing once that row has nothing left to do. Rows the canvas cannot
/// draw stay mounted for as long as they are on screen.
@MainActor
final class HistoryRowCell: NSView {
    /// Lets the mounted row finish its 150 ms highlight fade before the drawn row replaces it.
    private static let releaseDelay = Duration.milliseconds(250)
    /// SwiftUI can miss the pointer leaving a row that moved under a held button, and the row then
    /// keeps its hover session. Without a preview or retained work that session protects nothing.
    private static let staleSessionDelay = Duration.seconds(2)

    private weak var canvas: HistoryCanvas?
    private weak var history: HistoryViewModel?
    private weak var interaction: HistoryListInteractionCoordinator?
    private weak var sessions: HistoryItemInteractionSessionStore?
    private var settings: SettingsDTO?
    private var timeBucket: Int64 = 0
    private var makeHost: ((UUID) -> AnyView?)?

    private var registration: HistoryRowLiveStateFanout.RegistrationToken?
    private var hoverToken: HistoryListInteractionCoordinator.PassiveRowToken?
    private var isPointerInside = false
    private var host: HistoryRowCellHost?
    /// The row was selected while it was drawn. It is mounted after the canvas has shown that.
    private var mountsAfterSelection = false
    private var releaseTask: Task<Void, Never>?
    /// Exists only once an accessibility client has asked for this cell.
    private var button: HistoryRowAccessibilityButton?
    // A client may keep the main button while hover or selection adds the optimize action.
    // Keep that image row's native elements together until the cell is rebound.
    private var nativeImageActions = false

    private(set) var item: ClipboardItemDTO?
    private(set) var descriptor: HistoryItemRowDescriptor?
    private(set) var live = HistoryRowLiveState()
    private(set) var timestamp = ""
    /// Kept as long as the cell shows this path, so a purged cache never blanks a visible row.
    private(set) var thumbnail: NSImage?
    private var thumbnailPath: String?
    /// Shows a placeholder where the thumbnail belongs.
    var awaitsThumbnail: Bool { thumbnail == nil && descriptor?.needsThumbnailHeight == true }
    private var thumbnailTask: Task<Void, Never>?
    var isDrawn: Bool { host == nil && registration != nil }
    /// Whether the canvas shows this row as selected, or nil if that is up to the mounted row.
    var selectionOnCanvas: Bool? {
        if isDrawn { return live.isSelected }
        return host?.isSelectionOnCanvas == true ? history?.rowLiveState.selectedID == item?.id : nil
    }
    /// What the canvas shows for this row. Kept until the row changes, so that scrolling
    /// does not describe and compare every visible row again.
    private var drawnContent: HistoryRowContent? { didSet { if drawnContent == nil { contentVersion += 1 } } }
    /// Changes whenever `content` may have.
    private(set) var contentVersion = 0
    var content: HistoryRowContent? {
        guard isDrawn, let item, let descriptor else { return nil }
        if let drawnContent { return drawnContent }
        let content = HistoryRowContent(
            item: item, descriptor: descriptor, trailing: live.quickSlot.map { "⌘\($0)" } ?? timestamp,
            evidence: live.evidence, thumbnail: thumbnail
        )
        drawnContent = content
        return content
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
        trackPointer()
    }

    required init?(coder: NSCoder) { nil }

    // MARK: - Binding

    func bind(
        _ next: ClipboardItemDTO, in source: HistoryTableView, canvas: HistoryCanvas?,
        makeHost: @escaping (UUID) -> AnyView?
    ) {
        if item?.id != next.id { clearRow() }
        self.canvas = canvas
        self.makeHost = makeHost
        history = source.history
        interaction = source.interaction
        sessions = source.sessions
        settings = source.rowContext.settings
        timeBucket = source.timeBucket
        item = next
        if host != nil || needsHost {
            mountHost()
        } else {
            showDrawnRow()
            if isPointerInside, hoverToken == nil { beginHover() }
        }
    }

    func unbind() {
        clearRow()
        if isPointerInside {
            isPointerInside = false
            // The table may reuse this cell for the row now under a resting pointer. The old
            // area still counts the pointer as inside and would never report it entering.
            trackPointer()
        }
        makeHost = nil
        canvas = nil
    }

    func updateClock(_ bucket: Int64) {
        timeBucket = bucket
        guard isDrawn, let item else { return }
        timestamp = relativeTime(of: item)
        redraw()
    }

    /// An accessibility client that kept the button sees the row change size.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateButton()
    }

    private func clearRow() {
        unregister()
        mountsAfterSelection = false
        // A client may keep the element; it must not stand for the next item in this cell.
        button = nil
        nativeImageActions = false
        removeHost()
        thumbnail = nil
        thumbnailPath = nil
        item = nil
        descriptor = nil
        live = .init()
        drawnContent = nil
        canvas?.needsDisplay = true
    }

    // MARK: - Drawn row

    private func showDrawnRow() {
        guard let item, let settings, let history else { return }
        descriptor = HistoryItemPresentationCache.shared.rowDescriptor(for: item, settings: settings)
        timestamp = relativeTime(of: item)
        showThumbnail()
        if registration == nil {
            let token = HistoryRowLiveStateFanout.RegistrationToken(itemID: item.id)
            registration = token
            live = history.rowLiveState.register(token) { [weak self] state in
                guard let self, registration == token else { return }
                let previous = live.isSelected
                live = state
                if needsHost {
                    if canvas != nil, state.isSelected, !previous {
                        mountsAfterSelection = true
                        redraw()
                    } else {
                        mountHost(previousSelection: previous)
                    }
                } else { redraw() }
            }
            history.rowDidAppear(itemID: item.id)
        }
        redraw()
    }

    /// Loads through the same cache and scheduler as a mounted row.
    private func showThumbnail() {
        let path = descriptor?.needsThumbnailHeight == true ? item?.thumbnailPath : nil
        if path != thumbnailPath {
            cancelThumbnailLoad()
            thumbnail = nil
            thumbnailPath = path
        }
        guard let path, let interaction else { return }
        // The cache comes first: a regenerated file replaces the image under the same path.
        if let cached = HistoryRowThumbnailLifecycleScheduler.productionCachedImage(for: path) {
            cancelThumbnailLoad()
            thumbnail = cached
            return
        }
        guard thumbnailTask == nil else { return }
        let scheduler = HistoryRowThumbnailLifecycleScheduler(interactionCoordinator: interaction)
        thumbnailTask = Task { [weak self] in
            let result = await scheduler.loadCommitResult(for: path)
            guard !Task.isCancelled, let self else { return }
            thumbnailTask = nil
            guard let result else { return }
            thumbnail = result.image
            if needsHost { mountHost() } else { redraw() }
        }
    }

    private func cancelThumbnailLoad() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
    }

    private func relativeTime(of item: ClipboardItemDTO) -> String {
        HistoryItemPresentationCache.shared.relativeTimeText(
            itemID: item.id, lastUsedAt: item.lastUsedAt, bucket: timeBucket
        )
    }

    private func redraw() {
        drawnContent = nil
        canvas?.needsDisplay = true
        updateButton()
    }

    private func unregister() {
        if let registration { history?.rowLiveState.unregister(registration) }
        registration = nil
        cancelPendingHover()
        cancelThumbnailLoad()
    }

    // MARK: - Mounted row

    /// Content the canvas does not draw, or work that only the interactive row can show.
    private var needsHost: Bool {
        guard let item, let history else { return false }
        guard canvas != nil, !nativeImageActions else { return true }
        if item.type == .image || item.type == .file {
            // A selected image row offers its optimize button even without the pointer.
            if item.type == .image, history.rowLiveState.selectedID == item.id { return true }
            guard let settings else { return true }
            let descriptor = HistoryItemPresentationCache.shared.rowDescriptor(for: item, settings: settings)
            let image = item.thumbnailPath.flatMap {
                HistoryRowThumbnailLifecycleScheduler.productionCachedImage(for: $0) ?? ($0 == thumbnailPath ? thumbnail : nil)
            }
            if !HistoryRowContent.draws(item, descriptor: descriptor, thumbnail: image) { return true }
        }
        return history.rowLiveState.presentedPreview?.itemID == item.id ||
            sessions?.hasRetainedWork(for: item.id) == true
    }

    /// The frame being committed highlights this row. Mounting it now would delay that frame.
    func canvasShowsSelection() {
        guard mountsAfterSelection else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, mountsAfterSelection else { return }
            mountsAfterSelection = false
            guard needsHost else { return }
            mountHost(previousSelection: false, isSelectionOnCanvas: true)
        }
    }

    private func mountHost(previousSelection: Bool? = nil, isSelectionOnCanvas: Bool = false) {
        mountsAfterSelection = false
        guard let id = item?.id, let content = makeHost?(id) else { return }
        defer { releaseHostWhenIdle() }
        if let host {
            if canvas != nil || !host.isSelectionOnCanvas {
                host.setRow(content)
                return
            }
            // Nobody else draws this row's selection any more.
            removeHost()
        }
        unregister()
        let view = HistoryRowCellHost(
            row: content, occupancy: .init(previousSelection: previousSelection, isSelectionOnCanvas: isSelectionOnCanvas)
        )
        view.onIdle = { [weak self] in self?.releaseHostWhenIdle() }
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        view.setAccessibilityIdentifier(accessibilityIdentifier())
        host = view
        addSubview(view)
        canvas?.needsDisplay = true
    }

    private var canReleaseHost: Bool {
        guard let host else { return false }
        return !isPointerInside && !host.isMenuOpen && !needsHost
    }

    private func releaseHostWhenIdle() {
        releaseTask?.cancel()
        releaseTask = nil
        guard canReleaseHost else { return }
        releaseTask = Task { [weak self] in
            var hadSession: Bool
            repeat {
                hadSession = self?.host?.hasSession == true
                try? await Task.sleep(for: hadSession ? Self.staleSessionDelay : Self.releaseDelay)
                guard !Task.isCancelled, let self, canReleaseHost else { return }
                // A press that began on this row still needs it for the matching release.
            } while NSEvent.pressedMouseButtons != 0 || (!hadSession && self?.host?.hasSession == true)
            guard let self else { return }
            removeHost()
            showDrawnRow()
        }
    }

    private func removeHost() {
        releaseTask?.cancel()
        releaseTask = nil
        host?.onIdle = nil
        host?.removeFromSuperview()
        host = nil
    }

    // MARK: - Pointer

    /// AppKit may move an existing row under a stationary pointer without an entry event.
    /// Let the original SwiftUI row decide whether its interactive content is hovered.
    func prepareForStationaryPointer() {
        guard isDrawn, interaction?.isHoverPreviewSuppressed == false else { return }
        mountHost()
    }

    private func trackPointer() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        beginHover()
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        cancelPendingHover()
        releaseHostWhenIdle()
    }

    /// While scrolling, the row only registers as the list's single restoration candidate.
    private func beginHover() {
        guard isDrawn, let interaction else { return }
        cancelPendingHover()
        guard interaction.isHoverPreviewSuppressed else {
            mountHost()
            return
        }
        let token = interaction.makePassiveRowToken()
        hoverToken = token
        interaction.setSuppressedHoverCandidate(token: token) { [weak self] in
            guard let self, hoverToken == token, isPointerInside else { return }
            hoverToken = nil
            mountHost()
        }
    }

    private func cancelPendingHover() {
        if let hoverToken { interaction?.releasePassiveRow(token: hoverToken) }
        hoverToken = nil
    }

    /// A press can arrive without a hover, for example right after a scroll. Mounting during
    /// hit testing lets the interactive row receive that same press.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard isDrawn, let event = NSApp.currentEvent, event.window === window,
              event.type == .rightMouseDown || event.type == .leftMouseDown else { return hit }
        mountHost()
        host?.layoutSubtreeIfNeeded()
        return super.hitTest(point)
    }

    // MARK: - Accessibility

    // A drawn row stands in for the hosting view it replaces. A mounted row leaves the tree to
    // the hosting view itself, which also carries the row's popovers.
    override func isAccessibilityElement() -> Bool { host == nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .init(rawValue: "AXHostingView") }
    override func accessibilityIdentifier() -> String { "History.Cell" }

    override func accessibilityChildren() -> [Any]? {
        guard host == nil else { return super.accessibilityChildren() }
        if isDrawn, item?.type == .image, HistoryRowAccessibility.current != .hidden {
            nativeImageActions = true
            mountHost()
            if let host {
                host.layoutSubtreeIfNeeded()
                return host.accessibilityChildren()
            }
        }
        return accessibleButton().map { [$0] } ?? []
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        nonisolated(unsafe) var hit: Any?
        MainActor.assumeIsolated {
            if let host {
                hit = host.accessibilityHitTest(point) ?? host
            } else if let button = accessibleButton(), button.accessibilityFrame().contains(point) {
                hit = button
            } else {
                hit = self
            }
        }
        return hit
    }

    private func accessibleButton() -> HistoryRowAccessibilityButton? {
        guard isDrawn, HistoryRowAccessibility.current != .hidden, let id = item?.id else { return nil }
        if button == nil {
            button = HistoryRowAccessibilityButton(
                parent: self,
                press: { [weak self] in self?.performPress(on: id) ?? false },
                showMenu: { [weak self] in self?.performShowMenu(on: id) ?? false }
            )
        }
        updateButton()
        return button
    }

    private func updateButton() {
        guard let button, let item, let descriptor else { return }
        let trailing = live.quickSlot.map { "⌘\($0)" } ?? timestamp
        let secondary = live.evidence.map {
            SearchMatchPresentation.accessibilityDescription(context: $0, itemType: item.type)
        } ?? descriptor.metadataText
        // An image row with a thumbnail shows its metadata only, not an "Image" title.
        let title = item.type == .image ? [] : [descriptor.titleText]
        button.setAccessibilityLabel(HistoryRowAccessibility.label(title + [secondary, trailing]))
        button.setAccessibilitySelected(live.isSelected)
        let isAutomated = HistoryRowAccessibility.current == .automation
        button.setAccessibilityIdentifier(
            isAutomated ? HistoryRowAccessibility.itemIdentifier(item.id) : "HistoryItem.MainAction"
        )
        button.setAccessibilityValue(isAutomated ? (live.isSelected ? "selected" : "unselected") : nil)
        var frame = bounds
        frame.size.width -= ScopySize.Stroke.normal
        // The selection border is stroked across the edge of the floating row.
        button.setAccessibilityFrameInParentSpace(live.isSelected
            ? frame.insetBy(dx: 2 * ScopySpacing.md - 1, dy: -1)
            : frame.insetBy(dx: 3 * ScopySpacing.md, dy: ScopySpacing.sm))
    }

    private func performPress(on id: UUID) -> Bool {
        guard button != nil, let history, let item, item.id == id else { return false }
        Task { await history.select(item) }
        return true
    }

    private func performShowMenu(on id: UUID) -> Bool {
        guard button != nil, item?.id == id, let window else { return false }
        if host == nil { mountHost() }
        guard let host else { return false }
        host.layoutSubtreeIfNeeded()
        let center = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
        guard let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: center, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ) else { return false }
        host.rightMouseDown(with: event)
        return true
    }
}

/// Hosts one interactive row and reports when its session or menu ends.
@MainActor
private final class HistoryRowCellHost: NSHostingView<AnyView> {
    private let occupancy: HistoryRowOccupancy
    private(set) var isMenuOpen = false
    var onIdle: (() -> Void)?
    var hasSession: Bool { occupancy.hasSession }
    var isSelectionOnCanvas: Bool { occupancy.isSelectionOnCanvas }

    init(row: AnyView, occupancy: HistoryRowOccupancy) {
        self.occupancy = occupancy
        super.init(rootView: Self.root(row, occupancy))
        sizingOptions = []
        occupancy.onChange = { [weak self] in self?.onIdle?() }
    }

    required init(rootView: AnyView) { fatalError("Use init(row:)") }
    required init?(coder: NSCoder) { nil }

    func setRow(_ row: AnyView) { rootView = Self.root(row, occupancy) }

    private static func root(_ row: AnyView, _ occupancy: HistoryRowOccupancy) -> AnyView {
        AnyView(row.environment(\.historyRowOccupancy, occupancy))
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        isMenuOpen = true
        super.willOpenMenu(menu, with: event)
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        isMenuOpen = false
        onIdle?()
    }
}
