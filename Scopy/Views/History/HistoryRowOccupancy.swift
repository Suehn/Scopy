import SwiftUI

/// Tells a table cell whether its mounted row still owns an interaction session, so the cell
/// can return to the drawn representation once hover, preview, export and note work has ended.
@MainActor
final class HistoryRowOccupancy {
    /// Selection on the canvas immediately before the interactive row took over.
    let previousSelection: Bool?
    /// The canvas keeps drawing the selection behind this row, which leaves it out.
    let isSelectionOnCanvas: Bool

    init(previousSelection: Bool?, isSelectionOnCanvas: Bool = false) {
        self.previousSelection = previousSelection
        self.isSelectionOnCanvas = isSelectionOnCanvas
    }

    private(set) var hasSession = false
    /// Called when the session or a preview ends, or the row's selection changes.
    var onChange: (() -> Void)?

    func update(hasSession next: Bool) {
        guard hasSession != next else { return }
        hasSession = next
        if !next { onChange?() }
    }

    func rowDidChange() { onChange?() }
}

extension EnvironmentValues {
    @Entry var historyRowOccupancy: HistoryRowOccupancy?
}
