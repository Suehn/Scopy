import Foundation
import ScopyUISupport

/// Loads the thumbnails of rows that are about to scroll into view, behind every visible row's own
/// load. A row that the list no longer approaches gives up its place in the queue.
@MainActor
final class HistoryThumbnailPrefetcher {
    /// The thumbnail is in the cache now.
    var didLoad: ((UUID) -> Void)?
    private var loads: [UUID: (path: String, task: Task<Void, Never>)] = [:]

    /// - Parameter paths: The thumbnails of all rows the list is approaching. Replaces the previous ones.
    func prefetch(_ paths: [UUID: String]) {
        for (id, load) in loads where paths[id] != load.path {
            load.task.cancel()
            loads[id] = nil
        }
        for (id, path) in paths where loads[id] == nil && ThumbnailCache.shared.cachedImage(path: path) == nil {
            loads[id] = (path, Task { [weak self] in
                let image = await ThumbnailCache.shared.loadImage(path: path, priority: .background)
                // A cancelled task no longer owns the entry. A file that cannot be read keeps it,
                // so that it is not tried again on every step.
                guard !Task.isCancelled, let self, image != nil else { return }
                loads[id] = nil
                didLoad?(id)
            })
        }
    }

    func cancelAll() { prefetch([:]) }
}
