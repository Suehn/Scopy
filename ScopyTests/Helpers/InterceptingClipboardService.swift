import Foundation
@testable import ScopyKit

/// The tests' only `ClipboardServiceProtocol` besides the production `RealClipboardService`. Every
/// call goes to the real service from `RealStack`, over real SQLite, search, and event delivery; a
/// test can only wrap a call, to suspend it, run code before or after it, or throw instead of
/// calling it, and inject events that the backend cannot produce on demand.
///
///     client.onSearch = { request, proceed in
///         await gate.wait()       // suspend until the test opens the gate
///         return try await proceed()
///     }
@MainActor
final class InterceptingClipboardService: ClipboardServiceProtocol {
    /// Wraps one call: `proceed` performs it against the real service.
    typealias Around<Input, Output> = @MainActor (Input, _ proceed: @MainActor () async throws -> Output) async throws -> Output

    struct InjectedFailure: LocalizedError {
        var errorDescription: String? { "Injected test failure" }
    }

    /// Holds suspended calls until the test opens it; `entered` counts the calls that reached it.
    @MainActor
    final class Gate {
        private(set) var entered = 0
        private var isOpen = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            entered += 1
            guard !isOpen else { return }
            await withCheckedContinuation { continuations.append($0) }
        }

        func open() {
            isOpen = true
            let waiting = continuations
            continuations.removeAll()
            waiting.forEach { $0.resume() }
        }
    }

    let base: ClipboardServiceProtocol

    var onStart: Around<Void, Void>?
    var onStop: Around<Void, Void>?
    var onFetchHistoryPage: Around<RecentHistoryCursor?, RecentHistoryPage>?
    var onFetchHistoryItems: Around<Set<UUID>, HistoryItemsSnapshot>?
    var onSearch: Around<SearchRequest, SearchResultPage>?
    var onPin: Around<UUID, Void>?
    var onUnpin: Around<UUID, Void>?
    var onUpdateNote: Around<UUID, Void>?
    var onDelete: Around<UUID, Int64>?
    var onUndoDelete: Around<UUID, HistoryItemsSnapshot>?
    var onClearAll: Around<Void, Void>?
    var onCopyToClipboard: Around<UUID, Void>?
    var onDetailedStorageStats: Around<Void, StorageStatsDTO>?

    /// Every request, in call order, before its interception runs.
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var historyPageCursors: [RecentHistoryCursor?] = []
    private(set) var searchRequests: [SearchRequest] = []
    private(set) var copiedItemIDs: [UUID] = []

    private var injected: AsyncStream<ClipboardEvent>.Continuation?

    init(base: ClipboardServiceProtocol) {
        self.base = base
    }

    /// The real event stream with `inject(_:)` merged in, in the order the test produces them.
    var eventStream: AsyncStream<ClipboardEvent> {
        let (stream, continuation) = AsyncStream<ClipboardEvent>.makeStream()
        injected = continuation
        let source = base.eventStream
        let forwarding = Task { @MainActor in
            for await event in source {
                continuation.yield(event)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        return stream
    }

    /// Delivers `event` to the current event stream subscriber after every event already forwarded.
    func inject(_ event: ClipboardEvent) {
        injected?.yield(event)
    }

    private func intercept<Input, Output>(
        _ hook: Around<Input, Output>?,
        _ input: Input,
        _ proceed: @escaping @MainActor () async throws -> Output
    ) async throws -> Output {
        guard let hook else { return try await proceed() }
        return try await hook(input, proceed)
    }

    // MARK: - Lifecycle

    func start() async throws {
        startCount += 1
        try await intercept(onStart, ()) { try await self.base.start() }
    }

    func stopAndWait() async {
        stopCount += 1
        try? await intercept(onStop, ()) { await self.base.stopAndWait() }
    }

    // MARK: - Reads

    func fetchRecent(limit: Int, offset: Int) async throws -> [ClipboardItemDTO] {
        try await base.fetchRecent(limit: limit, offset: offset)
    }

    func fetchPinned() async throws -> [ClipboardItemDTO] {
        try await base.fetchPinned()
    }

    func fetchHistoryPage(limit: Int, after cursor: RecentHistoryCursor?) async throws -> RecentHistoryPage {
        historyPageCursors.append(cursor)
        return try await intercept(onFetchHistoryPage, cursor) {
            try await self.base.fetchHistoryPage(limit: limit, after: cursor)
        }
    }

    func fetchHistoryItems(itemIDs: Set<UUID>) async throws -> HistoryItemsSnapshot {
        try await intercept(onFetchHistoryItems, itemIDs) { try await self.base.fetchHistoryItems(itemIDs: itemIDs) }
    }

    func requestThumbnails(itemIDs: [UUID]) async {
        await base.requestThumbnails(itemIDs: itemIDs)
    }

    func prepareSearchSession() async {
        await base.prepareSearchSession()
    }

    func search(query: SearchRequest) async throws -> SearchResultPage {
        searchRequests.append(query)
        return try await intercept(onSearch, query) { try await self.base.search(query: query) }
    }

    // MARK: - Commands

    func pin(itemID: UUID) async throws {
        try await intercept(onPin, itemID) { try await self.base.pin(itemID: itemID) }
    }

    func unpin(itemID: UUID) async throws {
        try await intercept(onUnpin, itemID) { try await self.base.unpin(itemID: itemID) }
    }

    func updateNote(itemID: UUID, note: String?) async throws {
        try await intercept(onUpdateNote, itemID) { try await self.base.updateNote(itemID: itemID, note: note) }
    }

    func delete(itemID: UUID) async throws -> Int64 {
        try await intercept(onDelete, itemID) { try await self.base.delete(itemID: itemID) }
    }

    func undoDelete(itemID: UUID) async throws -> HistoryItemsSnapshot {
        try await intercept(onUndoDelete, itemID) { try await self.base.undoDelete(itemID: itemID) }
    }

    func clearAll() async throws {
        try await intercept(onClearAll, ()) { try await self.base.clearAll() }
    }

    func copyToClipboard(itemID: UUID) async throws {
        copiedItemIDs.append(itemID)
        try await intercept(onCopyToClipboard, itemID) { try await self.base.copyToClipboard(itemID: itemID) }
    }

    func copyToClipboardOptimizedForCodex(itemID: UUID) async throws {
        copiedItemIDs.append(itemID)
        try await intercept(onCopyToClipboard, itemID) {
            try await self.base.copyToClipboardOptimizedForCodex(itemID: itemID)
        }
    }

    func fileURLs(itemID: UUID) async throws -> [URL] {
        try await base.fileURLs(itemID: itemID)
    }

    // MARK: - Settings and storage

    func updateSettings(_ patch: SettingsPatch) async throws -> SettingsDTO {
        try await base.updateSettings(patch)
    }

    func getSettings() async throws -> SettingsDTO {
        try await base.getSettings()
    }

    func getStorageStats() async throws -> (itemCount: Int, sizeBytes: Int) {
        try await base.getStorageStats()
    }

    func getDetailedStorageStats() async throws -> StorageStatsDTO {
        try await intercept(onDetailedStorageStats, ()) { try await self.base.getDetailedStorageStats() }
    }

    func getImageData(itemID: UUID) async throws -> Data? {
        try await base.getImageData(itemID: itemID)
    }

    func optimizeImage(itemID: UUID) async throws -> ImageOptimizationOutcomeDTO {
        try await base.optimizeImage(itemID: itemID)
    }

    func syncExternalImageSizeBytesFromDisk() async throws -> Int {
        try await base.syncExternalImageSizeBytesFromDisk()
    }

    func getRecentApps(limit: Int) async throws -> [String] {
        try await base.getRecentApps(limit: limit)
    }
}
