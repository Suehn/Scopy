import AppKit
import QuartzCore
import ScopyKit
import ScopyUISupport

/// Shows the passive rows behind the table's real views, one Core Animation layer each, scrolled
/// with them. The CPU draws a row once, in the background when possible; the window server
/// composites it. This process uses no GPU, whose first use alone would cost some 100 MB.
@MainActor
final class HistoryCanvas: NSView {
    private final class Shown {
        let layer: CALayer
        var frame: CGRect = .null
        /// The cell and the version of its content that the layer shows.
        var source: (cell: ObjectIdentifier, version: Int)?
        var update = 0

        init(layer: CALayer) { self.layer = layer }
    }

    private static let idleDelay: TimeInterval = 1
    /// How many rows past the viewport are drawn in advance: enough for a few refreshes at the
    /// current speed, and for the first step of a fast scroll.
    private static let rowsAhead = 8...24
    private static let maximumFreeLayers = 8

    /// The canvas cannot draw the rows; the owner should host them in SwiftUI instead.
    var didFail: (() -> Void)?
    /// The passive row at a table index, or nil for any other. Lets rows be drawn before they
    /// scroll into view; without it every row is drawn when it appears.
    var rowContent: ((Int) -> (id: UUID, content: HistoryRowContent)?)?
    var rowHeight: ((Int) -> CGFloat)?
    /// The rows the list is approaching, whenever they change. Their images can be loaded now.
    var willApproach: ((Range<Int>) -> Void)?

    private weak var table: NSTableView?
    private var visibility: NSKeyValueObservation?
    private let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
    private var painters: [CGFloat: HistoryRowPainter] = [:]
    private var shown: [UUID: Shown] = [:]
    private var free: [CALayer] = []
    private let selection = HistorySelectionLayers()
    /// The rows in view at the last update, drawn or mounted. Only their selection fades.
    private var seen: Set<UUID> = []
    private var ahead: [Int: UUID?] = [:]
    private var approached = 0..<0
    private var updateIndex = 0
    private var lastOffset: CGFloat = 0
    private var isScrollingUp = false
    private var hasDrawn = false

    init(table: NSTableView) {
        self.table = table
        super.init(frame: .zero)
        // AppKit asks this ordinary view to update the document's layers.
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        setAccessibilityElement(false)
        NotificationCenter.default.addObserver(
            self, selector: #selector(purgeRowCache), name: .scopyPurgeFrontendCaches, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(reset), name: NSColor.systemColorsDidChangeNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    // MARK: - Lifetime

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        visibility = window?.observe(\.isVisible) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.windowVisibilityDidChange() }
        }
        if window == nil { removeRows() }
        needsDisplay = true
    }

    /// A closed panel is only ordered out. It gives its surfaces back unless it opens again soon.
    private func windowVisibilityDidChange() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(removeRows), object: nil)
        if window?.isVisible == true { needsDisplay = true } else { removeRowsLater() }
    }

    private func removeRowsLater() { perform(#selector(removeRows), with: nil, afterDelay: Self.idleDelay) }

    @objc private func removeRows() {
        for id in shown.keys { hide(id) }
        selection.removeAll()
        seen.removeAll()
        free.forEach { $0.removeFromSuperlayer() }
        free.removeAll()
        painters.removeAll()
        ahead.removeAll()
        approached = 0..<0
        willApproach?(approached)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        reset()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reset()
    }

    /// Dynamic colors and glyphs are baked into the surfaces. The old ones stay up until replaced.
    @objc private func reset() {
        purgeRowCache()
        for row in shown.values { row.source = nil }
        selection.invalidate()
        needsDisplay = true
    }

    /// Layers keep the pixels they show; everything else can be drawn again.
    @objc private func purgeRowCache() {
        painters.removeAll()
        ahead.removeAll()
    }

    @objc private func releaseSpareRows() {
        for (height, painter) in painters { painter.trim { shows($0, at: height) } }
        painters = painters.filter { !$0.value.isEmpty }
        free.forEach { $0.removeFromSuperlayer() }
        free.removeAll()
        ahead.removeAll()
    }

    // MARK: - Update

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { update() }
    }

    private func update() {
        guard let table, let document = table.layer, let window, window.isVisible || !hasDrawn,
              let clip = table.enclosingScrollView?.contentView, bounds.width > 0, bounds.height > 0 else { return }
        // The very first rows load fonts and SwiftUI's text renderer, so they are drawn before the panel opens.
        let started = ScrollPerformanceProfile.isEnabled ? CACurrentMediaTime() : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let scale = window.backingScaleFactor
        // Unlike `visibleRect`, the clip view's bounds follow the elastic overscroll.
        let visible = clip.bounds
        let step = visible.minY - lastOffset
        if step != 0 { isScrollingUp = step < 0 }
        lastOffset = visible.minY
        updateIndex += 1

        let range = table.rows(in: visible)
        var drawn = 0, placeholders = 0, inView: Set<UUID> = []
        for index in range.location..<NSMaxRange(range) {
            guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? HistoryRowCell,
                  let isSelected = cell.selectionOnCanvas, let id = cell.item?.id else { continue }
            let frame = table.rect(ofRow: index)
            guard frame.intersects(visible) else { continue }
            guard let style = painter(for: frame.size, scale: scale)?.style else {
                didFail?()
                return
            }
            selection.update(id, frame: frame, isSelected: isSelected, animated: seen.contains(id), in: document, style: style)
            inView.insert(id)
            guard cell.isDrawn else { continue }
            guard show(id, cell: cell, frame: frame, style: style, in: document, scale: scale) else {
                didFail?()
                return
            }
            if isSelected { cell.canvasShowsSelection() }
            drawn += 1
            if cell.awaitsThumbnail { placeholders += 1 }
        }
        for (id, row) in shown where row.update != updateIndex { hide(id) }
        selection.removeOthers()
        seen = inView
        prepareRowsAhead(in: table, range: range, step: abs(step), scale: scale)
        for (height, painter) in painters {
            painter.keep { id in shows(id, at: height) || ahead.values.contains { $0 == id } }
        }
        while free.count > Self.maximumFreeLayers { free.removeLast().removeFromSuperlayer() }

        let release = #selector(releaseSpareRows)
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: release, object: nil)
        perform(release, with: nil, afterDelay: Self.idleDelay)
        if drawn > 0 { hasDrawn = true }
        if !window.isVisible { removeRowsLater() }
        if ScrollPerformanceProfile.isEnabled {
            ScrollPerformanceProfile.shared.incrementCounter(name: "canvas.visible_rows", by: drawn)
            ScrollPerformanceProfile.shared.incrementCounter(name: "canvas.placeholder_rows", by: placeholders)
            ScrollPerformanceProfile.shared.recordTiming(name: "canvas.scene_ms", elapsedMs: (CACurrentMediaTime() - started) * 1000)
        }
    }

    private func show(
        _ id: UUID, cell: HistoryRowCell, frame: CGRect, style: HistoryRowStyle, in document: CALayer, scale: CGFloat
    ) -> Bool {
        let row = shown[id] ?? Shown(layer: takeLayer(in: document))
        shown[id] = row
        row.update = updateIndex
        let source = (cell: ObjectIdentifier(cell), version: cell.contentVersion)
        let isUnchanged = row.source.map { $0 == source } ?? false
        if !isUnchanged || row.frame.size != frame.size {
            guard let content = cell.content, let painter = painter(for: frame.size, scale: scale),
                  let surface = painter.surface(for: id, content: content) else { return false }
            row.layer.show(surface, scale: scale)
            row.source = source
        }
        if row.frame != frame {
            row.frame = frame
            // Rows are drawn at device resolution, so they must sit on whole pixels.
            row.layer.position = CGPoint(x: style.snap(frame.minX + style.content.minX), y: style.snap(frame.minY))
        }
        return true
    }

    /// A row whose height changed is drawn by another painter.
    private func shows(_ id: UUID, at height: CGFloat) -> Bool { shown[id]?.frame.height == height }

    private func hide(_ id: UUID) {
        guard let row = shown.removeValue(forKey: id) else { return }
        row.layer.contents = nil
        row.layer.isHidden = true
        free.append(row.layer)
    }

    private func takeLayer(in document: CALayer) -> CALayer {
        if let layer = free.popLast() {
            if layer.superlayer !== document { document.insertSublayer(layer, at: 0) }
            layer.isHidden = false
            return layer
        }
        let layer = CALayer.historyLayer(z: -1)
        document.insertSublayer(layer, at: 0)
        return layer
    }

    // MARK: - Rows about to appear

    private func prepareRowsAhead(in table: NSTableView, range: NSRange, step: CGFloat, scale: CGFloat) {
        guard range.length > 0, let rowContent, let rowHeight else { return }
        let count = min(Self.rowsAhead.upperBound, max(Self.rowsAhead.lowerBound, Int(ceil(3 * step / table.rowHeight))))
        let next = isScrollingUp
            ? max(0, range.location - count)..<range.location
            : NSMaxRange(range)..<max(NSMaxRange(range), min(table.numberOfRows, NSMaxRange(range) + count))
        ahead = ahead.filter { next.contains($0.key) }
        if next != approached {
            approached = next
            willApproach?(next)
        }
        for index in next where ahead[index] == nil {
            let row = rowContent(index)
            if let row {
                let size = CGSize(width: table.bounds.width, height: rowHeight(index))
                painter(for: size, scale: scale)?.prepare(row.id, content: row.content)
            }
            ahead.updateValue(row?.id, forKey: index)
        }
        for painter in painters.values { painter.finishPrepared(atMost: 3) }
    }

    /// A row that may have been drawn in advance changed before it came into view.
    func rowDidChange(_ id: UUID) {
        let indexes = ahead.filter { $0.value == id }.keys
        guard !indexes.isEmpty else { return }
        for index in indexes { ahead[index] = nil }
        needsDisplay = true
    }

    private func painter(for rowSize: CGSize, scale: CGFloat) -> HistoryRowPainter? {
        if let style = painters.values.first?.style, style.rowSize.width != rowSize.width || style.scale != scale {
            painters.removeAll()
            ahead.removeAll()
        }
        if let painter = painters[rowSize.height] { return painter }
        guard let colorSpace else { return nil }
        let painter = HistoryRowPainter(style: .init(rowSize: rowSize, scale: scale, colorSpace: colorSpace))
        painters[rowSize.height] = painter
        return painter
    }
}
