import IOSurface
import ScopyUISupport
import SwiftUI

/// Exactly one thread at a time draws into the surface, and nobody does after `discard`.
final class HistoryRowJob: @unchecked Sendable {
    private enum State { case waiting, drawn(HistoryRowRasterizer.Undrawn), finished }

    private let lock = NSLock()
    private var state = State.waiting
    private let input: HistoryRowRasterizer.Input
    private let surface: IOSurface

    init(input: HistoryRowRasterizer.Input, surface: IOSurface) {
        self.input = input
        self.surface = surface
    }

    /// Draws everything but the lines that only SwiftUI can draw.
    func start(with rasterizer: HistoryRowRasterizer) {
        lock.withLock {
            guard case .waiting = state else { return }
            state = .drawn(rasterizer.draw(input, into: surface))
        }
    }

    /// Whether the background queue has done its part and the rest needs the main thread, or
    /// nil while that is not known.
    var needsSwiftUI: Bool? {
        // It is not worth waiting for a row that is being drawn.
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return switch state {
        case .waiting: nil
        case .drawn(let undrawn): undrawn.title != nil || undrawn.second != nil
        case .finished: false
        }
    }

    /// Waits out a draw already in progress, which is one row at most.
    @MainActor func finish(with rasterizer: HistoryRowRasterizer, style: HistoryRowStyle) {
        start(with: rasterizer)
        lock.withLock {
            guard case .drawn(let undrawn) = state else { return }
            if let box = undrawn.title {
                let label = HistoryRowTextLabel(text: AttributedString(input.content.title), size: ScopyTypography.Size.body,
                                              color: Color(cgColor: style.text))
                rasterizer.draw(label, in: box, into: surface)
            }
            if let box = undrawn.second {
                var text = input.evidence ?? input.content.secondLine
                // Off screen, SwiftUI would resolve a dynamic color for the wrong appearance.
                for run in text.runs where run.swiftUI.backgroundColor != nil {
                    text[run.range].swiftUI.backgroundColor = Color(cgColor: style.match)
                }
                let label = HistoryRowTextLabel(text: text, size: ScopyTypography.Size.caption, color: Color(cgColor: style.secondary))
                rasterizer.draw(label, in: box, into: surface)
            }
            state = .finished
        }
    }

    func discard() { lock.withLock { state = .finished } }
}

final class HistoryRowWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.scopy.history.rows", qos: .userInteractive)
    private let style: HistoryRowStyle
    private var rasterizer: HistoryRowRasterizer?

    init(style: HistoryRowStyle) { self.style = style }

    func enqueue(_ job: HistoryRowJob) {
        queue.async { [self] in
            rasterizer = rasterizer ?? HistoryRowRasterizer(style: style)
            if let rasterizer { job.start(with: rasterizer) }
        }
    }
}
