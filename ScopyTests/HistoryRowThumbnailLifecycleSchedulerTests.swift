import AppKit
import ScopyUISupport
import XCTest

@testable import Scopy

@MainActor
final class HistoryRowThumbnailLifecycleSchedulerTests: XCTestCase {
    func testProductionCachedImageReadsSharedThumbnailCache() async throws {
        let fixture = try TestFixture.url("history-replay-real-screenshot-paletted.png")
        let path = fixture.path
        ThumbnailCache.shared.clear()
        defer { ThumbnailCache.shared.clear() }

        XCTAssertNil(HistoryRowThumbnailLifecycleScheduler.productionCachedImage(for: path))
        let image = await ThumbnailCache.shared.loadImage(path: path)

        XCTAssertNotNil(image)
        XCTAssertTrue(HistoryRowThumbnailLifecycleScheduler.productionCachedImage(for: path) === image)
    }

    func testCacheHitReturnsImmediatelyWithoutLoad() async {
        let image = Self.makeImage()
        var loadCalls: [(String, TaskPriority)] = []

        let scheduler = makeScheduler(
            cachedImage: { path in path == "/tmp/cache.png" ? image : nil },
            loadImage: { path, priority in
                loadCalls.append((path, priority))
                return Self.makeImage()
            },
            isScrolling: { true }
        )

        let result = await scheduler.loadCommitResult(for: "/tmp/cache.png")

        XCTAssertEqual(result?.path, "/tmp/cache.png")
        XCTAssertTrue(result?.image === image)
        XCTAssertEqual(result?.source, .cacheHit)
        XCTAssertTrue(loadCalls.isEmpty)
    }

    func testCacheMissWhenNotScrollingUsesUserInitiatedAndCommitsLoaded() async {
        let image = Self.makeImage()
        var loadCalls: [(String, TaskPriority)] = []

        let scheduler = makeScheduler(
            loadImage: { path, priority in
                loadCalls.append((path, priority))
                return image
            },
            isScrolling: { false }
        )

        let result = await scheduler.loadCommitResult(for: "/tmp/load.png")

        XCTAssertEqual(loadCalls.map(\.0), ["/tmp/load.png"])
        XCTAssertEqual(loadCalls.map(\.1), [.userInitiated])
        XCTAssertEqual(result?.path, "/tmp/load.png")
        XCTAssertTrue(result?.image === image)
        XCTAssertEqual(result?.source, .loaded)
    }

    func testScrollingLoadCommitsImmediatelyAtUtilityPriorityEvenIfScrollingContinues() async {
        let image = Self.makeImage()
        var checks = 0
        var priorities: [TaskPriority] = []
        let scheduler = makeScheduler(
            loadImage: { _, priority in
                priorities.append(priority)
                return image
            },
            isScrolling: {
                checks += 1
                return true
            }
        )

        let result = await scheduler.loadCommitResult(for: "/tmp/scrolling.png")

        XCTAssertEqual(priorities, [.utility])
        XCTAssertEqual(checks, 1, "Use the scroll state for priority only, never poll for idle")
        XCTAssertEqual(result?.path, "/tmp/scrolling.png")
        XCTAssertTrue(result?.image === image)
        XCTAssertEqual(result?.source, .loaded)
    }

    func testCancellationBeforeLoadReturnsNil() async {
        var loadCalls: [(String, TaskPriority)] = []

        let scheduler = makeScheduler(
            loadImage: { path, priority in
                loadCalls.append((path, priority))
                return Self.makeImage()
            },
            isScrolling: { false },
            isCancelled: { true }
        )

        let result = await scheduler.loadCommitResult(for: "/tmp/cancel-before.png")

        XCTAssertNil(result)
        XCTAssertTrue(loadCalls.isEmpty)
    }

    func testCancellationAfterLoadReturnsNil() async {
        let image = Self.makeImage()
        var cancellationChecks = 0

        let scheduler = makeScheduler(
            loadImage: { _, _ in image },
            isScrolling: { false },
            isCancelled: {
                cancellationChecks += 1
                return cancellationChecks >= 2
            }
        )

        let result = await scheduler.loadCommitResult(for: "/tmp/cancel-after-load.png")

        XCTAssertNil(result)
    }

    func testNilLoadReturnsNil() async {

        let scheduler = makeScheduler(
            loadImage: { _, _ in nil },
            isScrolling: { false }
        )

        let result = await scheduler.loadCommitResult(for: "/tmp/missing.png")

        XCTAssertNil(result)
    }

    func testPathTaggingPreservesRequestedPath() async {
        let image = Self.makeImage()
        let scheduler = makeScheduler(loadImage: { _, _ in image })

        let result = await scheduler.loadCommitResult(for: "/tmp/requested-path.png")

        XCTAssertEqual(result?.path, "/tmp/requested-path.png")
        XCTAssertTrue(result?.image === image)
        XCTAssertEqual(result?.source, .loaded)
    }

    private func makeScheduler(
        cachedImage: @escaping (String) -> NSImage? = { _ in nil },
        loadImage: @escaping @MainActor (String, TaskPriority) async -> NSImage? = { _, _ in nil },
        isScrolling: @escaping () -> Bool = { false },
        isCancelled: @escaping () -> Bool = { false }
    ) -> HistoryRowThumbnailLifecycleScheduler {
        HistoryRowThumbnailLifecycleScheduler(
            dependencies: HistoryRowThumbnailLifecycleScheduler.Dependencies(
                cachedImage: cachedImage,
                loadImage: loadImage,
                isScrolling: isScrolling,
                isCancelled: isCancelled
            )
        )
    }

    private static func makeImage() -> NSImage {
        NSImage(size: NSSize(width: 8, height: 8))
    }
}
