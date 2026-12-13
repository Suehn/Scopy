import AppKit
import ScopyUISupport

@MainActor
struct HistoryRowThumbnailLifecycleScheduler {
    enum CommitSource: Equatable {
        case cacheHit
        case loaded
    }

    struct CommitResult {
        let path: String
        let image: NSImage
        let source: CommitSource
    }

    struct Dependencies {
        var cachedImage: (String) -> NSImage?
        /// Main-actor, like `ThumbnailCache`: the non-Sendable image never crosses an actor boundary.
        var loadImage: @MainActor (String, TaskPriority) async -> NSImage?
        var isScrolling: () -> Bool
        var isCancelled: () -> Bool
    }

    private let dependencies: Dependencies

    init(interactionCoordinator: HistoryListInteractionCoordinator) {
        self.init(
            dependencies: Dependencies(
                cachedImage: { ThumbnailCache.shared.cachedImage(path: $0) },
                loadImage: { path, priority in
                    await ThumbnailCache.shared.loadImage(path: path, priority: priority)
                },
                isScrolling: { interactionCoordinator.isScrolling },
                isCancelled: { Task.isCancelled }
            )
        )
    }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    static func productionCachedImage(for path: String) -> NSImage? {
        ThumbnailCache.shared.cachedImage(path: path)
    }

    func cachedImage(for path: String) -> NSImage? {
        dependencies.cachedImage(path)
    }

    func loadCommitResult(for path: String) async -> CommitResult? {
        if let cached = dependencies.cachedImage(path) {
            return CommitResult(path: path, image: cached, source: .cacheHit)
        }

        guard !dependencies.isCancelled() else { return nil }

        let priority: TaskPriority = dependencies.isScrolling() ? .utility : .userInitiated
        guard let image = await dependencies.loadImage(path, priority) else { return nil }
        guard !dependencies.isCancelled() else { return nil }

        // The row checks both path and task identity before displaying this image. Waiting
        // for scroll-end here would outlive a visible row during continuous scrolling.
        return CommitResult(path: path, image: image, source: .loaded)
    }
}
