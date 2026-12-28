import AppKit
import ScopyKit
import ScopyUISupport
import SwiftUI

/// Keep AppKit's recycling and native scrolling, but tell it exactly which ranges
/// changed. SwiftUI's List diff used to visit every loaded ID on each page.
@MainActor
struct HistoryTableView: NSViewRepresentable {
    enum Row: Equatable {
        case pinnedHeader
        case recentHeader
        case item(UUID)
        case more
    }

    let history: HistoryViewModel
    let structure: HistoryViewModel.ListStructure
    let collapsed: Bool
    let hasMore: Bool
    let rowContext: HistoryRowContext
    let scrollGate: ListProgrammaticScrollGate
    let interaction: HistoryListInteractionCoordinator
    let sessions: HistoryItemInteractionSessionStore
    let clock: HistoryRelativeTimeClock
    var timeBucket: Int64 { clock.bucket }
    let content: (Row) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = HistoryScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let table = HistoryTable()
        table.style = .plain
        table.headerView = nil
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.rowHeight = Metrics.text
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("History.Column"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        // Preserve the existing accessibility contract for the collapsible pinned
        // group followed by the recent group.
        table.setAccessibilityRole(.outline)
        table.setAccessibilityIdentifier("History.List")
        scroll.documentView = table
        let canvas = HistoryCanvas(table: table)
        scroll.canvas = canvas
        scroll.addSubview(canvas, positioned: .below, relativeTo: scroll.contentView)
        canvas.frame = scroll.contentView.frame
        context.coordinator.attach(table, to: history, canvas: canvas)
        clock.onBucketChange = { [weak coordinator = context.coordinator] in coordinator?.clockDidTick($0) }
        return scroll
    }

    // The list fills the space between the header and footer. Measuring its
    // current AppKit rows cannot change a fully specified viewport.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let height = proposal.height, height.isFinite, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    private final class HistoryScrollView: NSScrollView {
        weak var canvas: HistoryCanvas?

        override func reflectScrolledClipView(_ clipView: NSClipView) {
            super.reflectScrolledClipView(clipView)
            if let canvas {
                if canvas.frame != clipView.frame { canvas.frame = clipView.frame }
                canvas.needsDisplay = true
            }
        }

        override func tile() {
            super.tile()
            if let canvas, canvas.frame != contentView.frame {
                canvas.frame = contentView.frame
                canvas.needsDisplay = true
            }
        }
    }

    /// The list can take focus (e.g. for ⌘⌫), but keyboard selection stays with
    /// the panel's command handler instead of AppKit's separate row selection.
    private final class HistoryTable: NSTableView {
        override func keyDown(with event: NSEvent) {
            nextResponder?.keyDown(with: event)
        }
    }

    /// Headers and labels use fixed fonts and a single line per field. Placeholder
    /// and decoded images have identical vertical padding, so scrolling never needs
    /// to remeasure an earlier row after a thumbnail arrives.
    @MainActor private enum Metrics {
        static let header = ScopySpacing.md + ScopySpacing.xs + lineHeight(ScopyTypography.Size.caption)
        static let text = max(
            ScopySize.Height.listItem,
            lineHeight(ScopyTypography.Size.body) + lineHeight(ScopyTypography.Size.caption)
                + ScopySpacing.xxs + 2 * ScopySpacing.sm
        )

        static func lineHeight(_ size: CGFloat) -> CGFloat {
            let font = NSFont.systemFont(ofSize: size)
            return ceil(font.ascender) - floor(font.descender)
        }

        static func height(_ item: ClipboardItemDTO, settings: SettingsDTO) -> CGFloat {
            let thumbnail = CGFloat(settings.thumbnailHeight) + 2 * ScopySpacing.sm
            switch item.type {
            case .image where settings.showImageThumbnails:
                return thumbnail + 2 * ScopySpacing.xs
            case .file:
                let preview = settings.showImageThumbnails &&
                    HistoryItemPresentationCache.shared.filePreview(for: item)?.shouldGenerateThumbnail == true
                return max(text, thumbnail + (preview ? 2 * ScopySpacing.xs : 0))
            default:
                return text
            }
        }
    }

    /// Only IDs are retained across renders. Holding the model's DTO arrays here
    /// would make their next mutation copy every previously loaded item.
    struct Section {
        private(set) var rows: [Row] = []

        mutating func update(
            header: Row?, itemCount: Int, replacing: Bool,
            ids: (Int) -> [UUID]
        ) -> (removed: Range<Int>, inserted: Range<Int>) {
            if !replacing, header == rows.first {
                let oldCount = rows.count
                let start = max(0, oldCount - 1)
                if start < itemCount {
                    rows.append(contentsOf: ids(start).lazy.map(Row.item))
                }
                return (0..<0, oldCount..<rows.count)
            }

            // Replacements include captures, pin changes, deletion, and a new search.
            // Preserve unchanged leading/trailing cells and their interaction sessions.
            var next = header.map { [$0] } ?? []
            if itemCount > 0 { next.append(contentsOf: ids(0).lazy.map(Row.item)) }
            var prefix = 0
            let limit = min(rows.count, next.count)
            while prefix < limit, rows[prefix] == next[prefix] { prefix += 1 }
            var suffix = 0
            while prefix + suffix < limit,
                  rows[rows.count - 1 - suffix] == next[next.count - 1 - suffix] {
                suffix += 1
            }
            let removed = prefix..<(rows.count - suffix)
            rows = next
            return (removed, prefix..<(next.count - suffix))
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        #if DEBUG
        private(set) static var cellBindingsForTesting = 0
        #endif

        private static let cellID = NSUserInterfaceItemIdentifier("History.Cell")
        private static let rowID = NSUserInterfaceItemIdentifier("History.RowCell")
        private weak var canvas: HistoryCanvas?
        private weak var table: NSTableView?
        private var source: HistoryTableView?
        private var pinned = Section()
        private var recent = Section()
        /// Stay ahead of the canvas's 24-row preparation window, including on reversal.
        private static let labelLead = 32
        private var timeWindow = 0..<0
        private var timeTask: Task<Void, Never>?
        private let thumbnails = HistoryThumbnailPrefetcher()
        /// The rows the canvas draws in advance.
        private var approached = 0..<0
        private var thumbnailRequest: Task<Void, Never>?
        private var count: Int { pinned.rows.count + recent.rows.count + (source?.hasMore == true ? 1 : 0) }

        func attach(_ table: NSTableView, to history: HistoryViewModel, canvas: HistoryCanvas) {
            self.canvas = canvas
            canvas.rowContent = { [weak self] index in self?.drawnContent(at: index) }
            canvas.rowHeight = { [weak self] index in self?.rowHeight(at: index) ?? Metrics.text }
            canvas.willApproach = { [weak self] in self?.prefetchThumbnails($0) }
            thumbnails.didLoad = { [weak self] in self?.canvas?.rowDidChange($0) }
            canvas.didFail = { [weak self] in
                // A display callback must not mutate the view tree being committed.
                Task { @MainActor in self?.useHostedRows() }
            }
            self.table = table
            table.dataSource = self
            table.delegate = self
            history.thumbnailDidChange = { [weak self] id in self?.updateThumbnail(id) }
            history.rowLiveState.onSelectionChanged = { [weak self] id, follow in
                // A mounted row does not report to the canvas that may show its selection.
                self?.canvas?.needsDisplay = true
                if follow, let id { self?.scroll(to: id) }
            }
            history.scrollListToTop = { [weak self] in self?.scroll(to: nil) }
        }

        func detach() {
            canvas?.willApproach = nil
            thumbnails.cancelAll()
            thumbnailRequest?.cancel()
            canvas?.rowContent = nil
            canvas?.rowHeight = nil
            canvas?.didFail = nil
            resetTimeWindow()
            source?.clock.onBucketChange = nil
            source?.history.thumbnailDidChange = nil
            source?.history.rowLiveState.onSelectionChanged = nil
            source?.history.scrollListToTop = nil
            table?.enumerateAvailableRowViews { view, _ in
                (view.view(atColumn: 0) as? HistoryRowCell)?.unbind()
            }
            table?.delegate = nil
            table?.dataSource = nil
            table = nil
            source = nil
        }

        /// Keep the same table, offset, selection and interactive hosts. Once the canvas cannot
        /// get memory for a row, this table uses SwiftUI for its lifetime.
        private func useHostedRows() {
            guard let table, let canvas else { return }
            ScrollPerformanceProfile.shared.incrementCounter(name: "canvas.fallback")
            canvas.didFail = nil
            canvas.willApproach = nil
            thumbnails.cancelAll()
            canvas.rowContent = nil
            canvas.rowHeight = nil
            resetTimeWindow()
            source?.clock.onBucketChange = nil
            self.canvas = nil
            (table.enclosingScrollView as? HistoryScrollView)?.canvas = nil
            refreshMountedRows(in: table, changedContext: true)
            canvas.removeFromSuperview()
        }

        func update(_ next: HistoryTableView) {
            guard let table else { return }
            // A captured SwiftUI value can be superseded before AppKit applies it.
            // Never splice newer buffers using a stale set of section counts.
            guard next.structure == next.history.listStructure else { return }
            let previous = source
            let replace = previous?.structure.replacementGeneration != next.structure.replacementGeneration
            if replace || previous?.collapsed != next.collapsed { resetTimeWindow() }
            let changedContext = previous?.rowContext != next.rowContext
            let growing = !replace && next.structure.recentCount > (previous?.structure.recentCount ?? 0)
            let started = growing && ScrollPerformanceProfile.isEnabled ? CFAbsoluteTimeGetCurrent() : nil
            defer {
                if let started {
                    ScrollPerformanceProfile.shared.recordTiming(
                        name: "list.table_append_ms", elapsedMs: (CFAbsoluteTimeGetCurrent() - started) * 1_000
                    )
                }
            }
            let oldPinned = pinned.rows.count
            let oldEnd = oldPinned + recent.rows.count
            let hasPins = next.structure.pinnedCount > 0
            let pins = pinned.update(
                header: hasPins ? .pinnedHeader : nil,
                itemCount: next.collapsed ? 0 : next.structure.pinnedCount,
                replacing: replace || previous?.collapsed != next.collapsed
            ) { next.history.sectionIDs(pinned: true, startingAt: $0) }
            let items = recent.update(
                header: hasPins || next.structure.recentCount > 0 ? .recentHeader : nil,
                itemCount: next.structure.recentCount, replacing: replace
            ) { next.history.sectionIDs(pinned: false, startingAt: $0) }
            source = next
            // A short page may have cut off our lookahead. Let the next entering
            // row fill in the missing labels before the canvas asks for them.
            if growing, !timeWindow.isEmpty, timeWindow.upperBound + Self.labelLead > oldEnd {
                timeWindow = timeWindow.lowerBound..<max(timeWindow.lowerBound, oldEnd - Self.labelLead)
            }
            guard let previous else {
                table.reloadData()
                return
            }

            // Removal indices refer to the old table, insertions to the new one.
            var removals = IndexSet(integersIn: pins.removed)
            var insertions = IndexSet(integersIn: pins.inserted)
            let newPinned = pinned.rows.count
            removals.insert(integersIn: (oldPinned + items.removed.lowerBound)..<(oldPinned + items.removed.upperBound))
            insertions.insert(integersIn: (newPinned + items.inserted.lowerBound)..<(newPinned + items.inserted.upperBound))
            if previous.hasMore && !next.hasMore { removals.insert(oldEnd) }
            if !previous.hasMore && next.hasMore { insertions.insert(count - 1) }

            NSAnimationContext.runAnimationGroup { animation in
                animation.duration = 0
                if !removals.isEmpty || !insertions.isEmpty {
                    table.beginUpdates()
                    if !removals.isEmpty { table.removeRows(at: removals, withAnimation: []) }
                    if !insertions.isEmpty { table.insertRows(at: insertions, withAnimation: []) }
                    table.endUpdates()
                    if previous.collapsed != next.collapsed, let window = table.window {
                        let point = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                        if table.visibleRect.contains(point) {
                            let row = table.row(at: point)
                            if row >= 0, let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryRowCell {
                                cell.prepareForStationaryPointer()
                            }
                        }
                    }
                }
                if replace || changedContext {
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<count))
                    refreshMountedRows(in: table, changedContext: changedContext)
                    requestMissingThumbnails()
                }
                // A list shorter than its viewport moves its rows without scrolling or resizing.
                canvas?.needsDisplay = true
            }
        }

        private func row(at index: Int) -> Row? {
            guard index >= 0, index < count else { return nil }
            if index < pinned.rows.count { return pinned.rows[index] }
            let offset = index - pinned.rows.count
            return offset < recent.rows.count ? recent.rows[offset] : .more
        }

        /// The canvas may prepare a few upcoming rows. Do not attach an interaction
        /// session or start deferred search work until a row becomes visible.
        private func drawnContent(at index: Int) -> (id: UUID, content: HistoryRowContent)? {
            guard let source, case .item(let id) = row(at: index),
                  let item = source.history.itemForDisplay(id: id),
                  !source.sessions.hasRetainedWork(for: id) else { return nil }
            let live = source.history.rowLiveState.state(for: id)
            guard live.presentedPreview == nil else { return nil }
            let cache = HistoryItemPresentationCache.shared
            let descriptor = cache.rowDescriptor(for: item, settings: source.rowContext.settings)
            let thumbnail = item.thumbnailPath.flatMap { HistoryRowThumbnailLifecycleScheduler.productionCachedImage(for: $0) }
            guard HistoryRowContent.draws(item, descriptor: descriptor, thumbnail: thumbnail) else { return nil }
            let trailing = live.quickSlot.map { "⌘\($0)" } ?? cache.relativeTimeText(
                itemID: id, lastUsedAt: item.lastUsedAt, bucket: source.timeBucket
            )
            let content = HistoryRowContent(
                item: item, descriptor: descriptor, trailing: trailing, evidence: live.evidence,
                thumbnail: thumbnail
            )
            return (id, content)
        }

        private func prefetchThumbnails(_ rows: Range<Int>) {
            approached = rows
            var paths: [UUID: String] = [:]
            for index in rows {
                guard let item = thumbnailItem(at: index) else { continue }
                if let path = item.thumbnailPath { paths[item.id] = path } else { requestMissingThumbnails() }
            }
            thumbnails.prefetch(paths)
        }

        /// The item of a row that shows a thumbnail or its placeholder.
        private func thumbnailItem(at index: Int) -> ClipboardItemDTO? {
            guard let source, case .item(let id) = row(at: index), let item = source.history.itemForDisplay(id: id),
                  item.type == .image || item.type == .file,
                  HistoryItemPresentationCache.shared.rowDescriptor(for: item, settings: source.rowContext.settings)
                    .needsThumbnailHeight else { return nil }
            return item
        }

        /// Has the missing thumbnails around the viewport made first. Rows that pass within the
        /// same moment share one request, which then names the rows in view by that time.
        private func requestMissingThumbnails() {
            guard thumbnailRequest == nil else { return }
            thumbnailRequest = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self else { return }
                thumbnailRequest = nil
                guard let table, let source else { return }
                let visible = Range(table.rows(in: table.visibleRect)) ?? 0..<0
                let missing = (Array(visible) + approached.filter { !visible.contains($0) })
                    .compactMap(thumbnailItem).filter { $0.thumbnailPath == nil }.map(\.id)
                if !missing.isEmpty { await source.history.requestThumbnails(for: missing) }
            }
        }

        private func resetTimeWindow() {
            timeTask?.cancel()
            timeTask = nil
            timeWindow = 0..<0
        }

        func clockDidTick(_ bucket: Int64) {
            resetTimeWindow()
            table?.enumerateAvailableRowViews { view, _ in
                (view.view(atColumn: 0) as? HistoryRowCell)?.updateClock(bucket)
            }
        }

        /// Follow rows entering the viewport, not the canvas's own speculative requests.
        /// Refill before the canvas runs out of labels. Keep the previous screen warm
        /// for reversals, without mounting rows or triggering pagination.
        private func prewarmTimes(near index: Int) {
            guard !timeWindow.contains(index), let source else { return }
            let reverse = index < timeWindow.lowerBound
            let lead = Self.labelLead
            let start = max(0, index - (reverse ? lead : lead / 2))
            let end = min(count, index + 1 + (reverse ? lead / 2 : lead))
            timeWindow = start..<end
            let ahead = max(0, start - lead)..<min(count, end + lead)
            let rows = ahead.compactMap { index -> (id: UUID, date: Date)? in
                guard case .item(let id) = row(at: index),
                      let item = source.history.itemForDisplay(id: id) else { return nil }
                return (id, item.lastUsedAt)
            }
            timeTask?.cancel()
            timeTask = Task { [bucket = source.timeBucket] in
                await HistoryItemPresentationCache.shared.prewarmRelativeTimes(rows, bucket: bucket)
            }
        }

        private func rowIndex(for id: UUID) -> Int? {
            guard let source, let item = source.history.itemForDisplay(id: id),
                  let offset = source.history.sectionIndex(of: id) else { return nil }
            let index = (item.isPinned ? 0 : pinned.rows.count) + 1 + offset
            return row(at: index) == .item(id) ? index : nil
        }

        private func refreshMountedRows(in table: NSTableView, changedContext: Bool) {
            table.enumerateAvailableRowViews { _, index in
                self.refresh(index: index, in: table, always: changedContext)
            }
        }

        private func updateThumbnail(_ id: UUID) {
            ScrollPerformanceProfile.shared.incrementCounter(name: "list.thumbnail_updated")
            canvas?.rowDidChange(id)
            guard let table, let index = rowIndex(for: id) else { return }
            if approached.contains(index) { prefetchThumbnails(approached) }
            // The item is unchanged if its file was written again under the same path.
            if refresh(index: index, in: table, always: true) {
                ScrollPerformanceProfile.shared.incrementCounter(name: "list.thumbnail_mounted")
            }
        }

        @discardableResult
        private func refresh(index: Int, in table: NSTableView, always: Bool = false) -> Bool {
            guard let view = table.view(atColumn: 0, row: index, makeIfNecessary: false),
                  let row = row(at: index), let source else { return false }
            if let cell = view as? HistoryRowCell, case .item(let id) = row,
               let item = source.history.itemForDisplay(id: id) {
                // A capture or note change updates the projection generation for the entire
                // section. Existing rows retain their subscriptions and unchanged content.
                guard always || cell.item != item else { return true }
                bind(cell, to: item, in: source, canvas: canvas)
                return true
            }
            guard let host = view as? NSHostingView<AnyView> else { return false }
            host.rootView = source.content(row)
            return true
        }

        private func scroll(to id: UUID?) {
            guard let source, let table, let scroll = table.enclosingScrollView else { return }
            let clip = scroll.contentView
            var target = clip.bounds
            if let id {
                guard let index = rowIndex(for: id) else { return }
                target.origin.y = (table.rect(ofRow: index).midY - target.height / 2).rounded()
            } else {
                target.origin.y = 0
            }
            source.scrollGate.beginProgrammaticScroll()
            let origin = clip.constrainBoundsRect(target).origin
            if id == nil {
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            } else {
                NSAnimationContext.runAnimationGroup { animation in
                    animation.duration = 0.1
                    clip.animator().setBoundsOrigin(origin)
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { count }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, heightOfRow index: Int) -> CGFloat {
            ScrollPerformanceProfile.shared.incrementCounter(name: "list.height_query")
            return rowHeight(at: index)
        }

        private func rowHeight(at index: Int) -> CGFloat {
            guard let row = row(at: index), let source else { return Metrics.text }
            switch row {
            case .pinnedHeader, .recentHeader:
                return Metrics.header
            case .more:
                return ScopySize.Height.loadMore + 2 * ScopySpacing.xs
            case .item(let id):
                guard let item = source.history.itemForDisplay(id: id) else { return Metrics.text }
                return Metrics.height(item, settings: source.rowContext.settings)
            }
        }

        private func bind(_ cell: HistoryRowCell, to item: ClipboardItemDTO, in source: HistoryTableView, canvas: HistoryCanvas?) {
            #if DEBUG
            Self.cellBindingsForTesting += 1
            #endif
            cell.bind(item, in: source, canvas: canvas) { [weak self] id in
                self?.source?.content(.item(id))
            }
        }

        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            (rowView.view(atColumn: 0) as? HistoryRowCell)?.unbind()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
            guard let row = row(at: index), let source else { return nil }
            if let item = thumbnailItem(at: index), item.thumbnailPath == nil { requestMissingThumbnails() }
            if case .item(let id) = row, let canvas, let item = source.history.itemForDisplay(id: id) {
                prewarmTimes(near: index)
                let cell = tableView.makeView(withIdentifier: Self.rowID, owner: self) as? HistoryRowCell
                    ?? HistoryRowCell(frame: .zero)
                cell.identifier = Self.rowID
                bind(cell, to: item, in: source, canvas: canvas)
                return cell
            }
            let root = source.content(row)
            if let host = tableView.makeView(withIdentifier: Self.cellID, owner: self) as? NSHostingView<AnyView> {
                host.rootView = root
                return host
            }
            let host = NSHostingView(rootView: root)
            host.identifier = Self.cellID
            host.sizingOptions = []
            host.autoresizingMask = [.width, .height]
            return host
        }
    }
}
