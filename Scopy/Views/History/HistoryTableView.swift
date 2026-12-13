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
    let content: (Row, ClipboardItemDTO?) -> AnyView

    /// Only mounted cells retain a snapshot. SwiftUI may evaluate the body when a
    /// hosting view's root is replaced, even for an unchanged EquatableView.
    private struct ItemInputs: Equatable {
        let item: ClipboardItemDTO
        let context: HistoryRowContext
        let fanout: ObjectIdentifier
    }

    private final class RowHost: NSHostingView<AnyView> {
        var inputs: ItemInputs?
    }

    private func inputs(for row: Row) -> ItemInputs? {
        guard case .item(let id) = row, let item = history.itemForDisplay(id: id) else { return nil }
        return ItemInputs(item: item, context: rowContext, fanout: ObjectIdentifier(history.rowLiveState))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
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
        context.coordinator.attach(table, to: history)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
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
        private static let cellID = NSUserInterfaceItemIdentifier("History.Cell")
        private weak var table: NSTableView?
        private var source: HistoryTableView?
        private var pinned = Section()
        private var recent = Section()
        private var count: Int { pinned.rows.count + recent.rows.count + (source?.hasMore == true ? 1 : 0) }

        func attach(_ table: NSTableView, to history: HistoryViewModel) {
            self.table = table
            table.dataSource = self
            table.delegate = self
            history.thumbnailDidChange = { [weak self] id in self?.updateThumbnail(id) }
            history.rowLiveState.onSelectionChanged = { [weak self] id, follow in
                if follow, let id { self?.scroll(to: id) }
            }
            history.scrollListToTop = { [weak self] in self?.scroll(to: nil) }
        }

        func detach() {
            source?.history.thumbnailDidChange = nil
            source?.history.rowLiveState.onSelectionChanged = nil
            source?.history.scrollListToTop = nil
            table?.delegate = nil
            table?.dataSource = nil
            table = nil
            source = nil
        }

        func update(_ next: HistoryTableView) {
            guard let table else { return }
            // A captured SwiftUI value can be superseded before AppKit applies it.
            // Never splice newer buffers using a stale set of section counts.
            guard next.structure == next.history.listStructure else { return }
            let previous = source
            let replace = previous?.structure.replacementGeneration != next.structure.replacementGeneration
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
                }
                if replace || changedContext {
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<count))
                    refreshMountedRows(in: table)
                }
            }
        }

        private func row(at index: Int) -> Row? {
            guard index >= 0, index < count else { return nil }
            if index < pinned.rows.count { return pinned.rows[index] }
            let offset = index - pinned.rows.count
            return offset < recent.rows.count ? recent.rows[offset] : .more
        }

        private func rowIndex(for id: UUID) -> Int? {
            guard let source, let item = source.history.itemForDisplay(id: id),
                  let offset = source.history.sectionIndex(of: id) else { return nil }
            let index = (item.isPinned ? 0 : pinned.rows.count) + 1 + offset
            return row(at: index) == .item(id) ? index : nil
        }

        private func refreshMountedRows(in table: NSTableView) {
            table.enumerateAvailableRowViews { _, index in
                self.refresh(index: index, in: table)
            }
        }

        private func updateThumbnail(_ id: UUID) {
            ScrollPerformanceProfile.shared.incrementCounter(name: "list.thumbnail_updated")
            guard let table, let index = rowIndex(for: id) else { return }
            if refresh(index: index, in: table) {
                ScrollPerformanceProfile.shared.incrementCounter(name: "list.thumbnail_mounted")
            }
        }

        @discardableResult
        private func refresh(index: Int, in table: NSTableView) -> Bool {
            guard let host = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? RowHost,
                  let row = row(at: index), let source else { return false }
            let inputs = source.inputs(for: row)
            if let inputs, inputs == host.inputs { return false }
            host.inputs = inputs
            host.rootView = source.content(row, inputs?.item)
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

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
            guard let row = row(at: index), let source else { return nil }
            let inputs = source.inputs(for: row)
            let root = source.content(row, inputs?.item)
            let host: RowHost
            if let recycled = tableView.makeView(withIdentifier: Self.cellID, owner: self) as? RowHost {
                host = recycled
                host.rootView = root
            } else {
                host = RowHost(rootView: root)
                host.identifier = Self.cellID
                host.sizingOptions = []
                host.autoresizingMask = [.width, .height]
            }
            host.inputs = inputs
            return host
        }
    }
}
