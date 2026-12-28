import AppKit
import IOSurface
import ScopyUISupport

/// Draws rows of one size into IOSurfaces. Rows about to scroll into view are drawn on a
/// background queue; one that is needed first is finished on the caller's thread.
@MainActor
final class HistoryRowPainter {
    private struct Row {
        let content: HistoryRowContent
        let surface: IOSurface
        let job: HistoryRowJob
    }

    /// Surfaces kept for the next rows. A long scroll step retires half a dozen at once, and the
    /// window server needs up to two refreshes to let go of them.
    private static let maximumSpare = 12

    let style: HistoryRowStyle
    private let rasterizer: HistoryRowRasterizer
    private let worker: HistoryRowWorker
    private let art: HistoryRowArt
    private var rows: [UUID: Row] = [:]
    /// Rows drawn in advance that may still need SwiftUI.
    private var unfinished: [HistoryRowJob] = []
    private var spare: [IOSurface] = []

    init?(style: HistoryRowStyle) {
        guard let rasterizer = HistoryRowRasterizer(style: style) else { return nil }
        self.style = style
        self.rasterizer = rasterizer
        worker = .init(style: style)
        art = HistoryRowArt(style: style)
    }

    var isEmpty: Bool { rows.isEmpty }

    /// The row's finished pixels.
    func surface(for id: UUID, content: HistoryRowContent) -> IOSurface? {
        guard let row = row(for: id, content: content) else { return nil }
        row.job.finish(with: rasterizer, style: style)
        return row.surface
    }

    /// Starts drawing a row in the background.
    func prepare(_ id: UUID, content: HistoryRowContent) {
        guard rows[id]?.content != content, let row = row(for: id, content: content) else { return }
        unfinished.append(row.job)
        worker.enqueue(row.job)
    }

    /// Completes a few of the prepared rows, so that none of this is left for the frame they appear in.
    func finishPrepared(atMost limit: Int) {
        var remaining = limit
        unfinished.removeAll { job in
            guard let needsSwiftUI = job.needsSwiftUI else { return false }
            guard needsSwiftUI else { return true }
            guard remaining > 0 else { return false }
            remaining -= 1
            job.finish(with: rasterizer, style: style)
            return true
        }
    }

    /// Retires the rows that are neither shown nor expected.
    func keep(where isWanted: (UUID) -> Bool) {
        for id in rows.keys where !isWanted(id) { retire(id) }
        if spare.count > Self.maximumSpare { spare.removeFirst(spare.count - Self.maximumSpare) }
    }

    /// Lets go of everything but the given rows.
    func trim(keeping isShown: (UUID) -> Bool) {
        keep(where: isShown)
        unfinished.removeAll()
        spare.removeAll()
    }

    private func row(for id: UUID, content: HistoryRowContent) -> Row? {
        if let row = rows[id] {
            if row.content == content { return row }
            retire(id)
        }
        guard let surface = takeSurface() else { return nil }
        let row = Row(content: content, surface: surface, job: .init(input: art.input(for: content), surface: surface))
        rows[id] = row
        return row
    }

    private func retire(_ id: UUID) {
        guard let row = rows.removeValue(forKey: id) else { return }
        row.job.discard()
        spare.append(row.surface)
    }

    private func takeSurface() -> IOSurface? {
        // Core Animation marks a committed surface as used until the window server has replaced it.
        if let index = spare.firstIndex(where: { !$0.isInUse }) { return spare.remove(at: index) }
        let size = style.content.size
        return .history(width: Int((size.width * style.scale).rounded()), height: Int((size.height * style.scale).rounded()),
                        colorSpace: style.colorSpace)
    }
}
