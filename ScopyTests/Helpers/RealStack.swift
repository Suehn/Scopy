import AppKit
import Foundation
@testable import ScopyKit

/// Production persistence, search and service objects on an isolated temporary root, with no
/// hand-written doubles. Each stack owns its directory, its settings domain
/// (`SettingsStore(suiteName: <root>/settings)`, per the development guide) and, for the service
/// level, a private pasteboard; `tearDown()` stops everything it started and deletes the root.
///
///     stack = try await RealStack.engine()    // StorageService + SearchEngineImpl on one database
///     stack = try await RealStack.service()   // RealClipboardService over ClipboardBackend
///
/// The two levels are exclusive: `ClipboardBackend` takes the storage-root writer lock and opens
/// its own storage and search, exactly as the app does. A service stack made with `start: false`
/// is seeded with `insert` through a storage that `start()` closes before the backend opens;
/// view models and app state talk to it through `client`, the only test service.
@MainActor
final class RealStack {
    let root: URL
    let databasePath: String
    let settingsStore: SettingsStore
    let pasteboard: NSPasteboard

    /// Engine level only.
    private(set) var storage: StorageService?
    private var engines: [SearchEngineImpl] = []

    /// Service level only.
    private(set) var service: RealClipboardService?
    private var seedStorage: StorageService?
    private var isServiceStarted = false
    private var eventPump: Task<Void, Never>?
    private var historyEvents: [ClipboardEvent] = []
    private var eventStreamEnded = false

    /// Service level only: the real service behind call interception and event injection.
    private(set) lazy var client: InterceptingClipboardService = {
        guard let service else { preconditionFailure("RealStack.client needs RealStack.service()") }
        return InterceptingClipboardService(base: service)
    }()

    private var isTornDown = false

    private init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scopy-real-stack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        databasePath = root.appendingPathComponent("clipboard.db").path
        settingsStore = SettingsStore(suiteName: root.appendingPathComponent("settings").path)
        pasteboard = NSPasteboard.withUniqueName()
    }

    // MARK: - Factories

    /// An open `StorageService` and one open `SearchEngineImpl` that reads its commit journal,
    /// wired as `ClipboardBackend` wires them.
    static func engine() async throws -> RealStack {
        let stack = try RealStack()
        let storage = StorageService(databasePath: stack.databasePath)
        stack.storage = storage
        try await storage.open()
        _ = try await stack.makeSearchEngine()
        return stack
    }

    /// A `RealClipboardService` monitoring this stack's private pasteboard. Pass `start: false`
    /// for a consumer that only needs a service reference, such as a settings view model.
    static func service(
        start: Bool = true,
        pollingInterval: TimeInterval? = 0.05
    ) async throws -> RealStack {
        let stack = try RealStack()
        let service = RealClipboardService(
            databasePath: stack.databasePath,
            settingsStore: stack.settingsStore,
            monitorPasteboardName: stack.pasteboard.name.rawValue,
            monitorPollingInterval: pollingInterval
        )
        stack.service = service
        if start {
            try await stack.start()
        }
        return stack
    }

    /// Starts the service after seeding, as the app starts over an existing database.
    func start() async throws {
        guard let service else { preconditionFailure("RealStack.start needs RealStack.service()") }
        await closeSeedStorage()
        try await service.start()
        isServiceStarted = true
    }

    // MARK: - Engine level

    /// The first engine, opened by `engine()`.
    var search: SearchEngineImpl {
        guard let first = engines.first else { preconditionFailure("RealStack.search needs RealStack.engine()") }
        return first
    }

    /// A further engine over the same database and journal, as a relaunch would open one: it
    /// starts with no in-memory index and may load the disk caches the previous engine saved.
    func makeSearchEngine() async throws -> SearchEngineImpl {
        guard let storage else { preconditionFailure("RealStack.makeSearchEngine needs RealStack.engine()") }
        let engine = SearchEngineImpl(dbPath: storage.databaseFilePath, commitJournal: storage.commitJournal)
        try await engine.open()
        engines.append(engine)
        return engine
    }

    /// Closes an engine early, which persists its disk caches as shutdown does.
    func close(_ engine: SearchEngineImpl) async {
        await engine.close()
        engines.removeAll { $0 === engine }
    }

    /// Stores one item through the production ingest path: on the engine's storage, or on a stopped
    /// service stack's database before `start()`. `lastUsedAt` pins recency so that orderings are
    /// deterministic as the capture time; `pinned` and `note` go through their production writes.
    @discardableResult
    func insert(
        _ text: String,
        type: ClipboardItemType = .text,
        payload: Data? = nil,
        sizeBytes: Int? = nil,
        appBundleID: String? = "com.test.app",
        note: String? = nil,
        pinned: Bool = false,
        lastUsedAt: Date? = nil
    ) async throws -> ClipboardStoredItem {
        let storage = try await writableStorage()
        var item = try await storage.upsertItem(ClipboardMonitor.ClipboardContent(
            type: type,
            plainText: text,
            payload: payload.map { .data($0) } ?? .none,
            appBundleID: appBundleID,
            contentHash: "real-stack-\(UUID().uuidString)",
            sizeBytes: sizeBytes ?? payload?.count ?? text.utf8.count,
            capturedAt: lastUsedAt
        ))
        if let note {
            item = try await storage.updateNote(id: item.id, note: note) ?? item
        }
        if pinned {
            try await storage.setPin(item.id, pinned: true)
            guard let saved = try await storage.findByID(item.id) else {
                throw StorageService.StorageError.queryFailed("Pinned fixture row disappeared")
            }
            return saved
        }
        return item
    }

    /// Pre-existing service history, newest first. A live engine needs journaled writes via insert.
    @discardableResult
    func seedHistory(_ count: Int, prefix: String = "item", pinned: Set<Int> = []) async throws -> [UUID] {
        precondition(service != nil && !isServiceStarted, "Seed only before a service starts")
        await closeSeedStorage()
        let now = Date().timeIntervalSince1970
        let rows = (0..<count).map { index in
            TestFixture.HistoryRow(
                id: UUID(), text: "\(prefix) \(index)", app: "com.test.app",
                t: now - Double(index), pinned: pinned.contains(index)
            )
        }
        try TestFixture.seedHistory(rows, at: databasePath)
        return rows.map(\.id)
    }

    private func closeSeedStorage() async {
        await seedStorage?.close()
        seedStorage = nil
    }

    private func writableStorage() async throws -> StorageService {
        if let storage { return storage }
        guard service != nil, !isServiceStarted else {
            preconditionFailure("RealStack.insert needs RealStack.engine() or a service stack before start()")
        }
        if let seedStorage { return seedStorage }
        let seeding = StorageService(databasePath: databasePath)
        try await seeding.open()
        seedStorage = seeding
        return seeding
    }

    /// Writes `text` to the stack's pasteboard and waits until the running service has ingested
    /// it as a new row, through the production capture path.
    @discardableResult
    func capture(_ text: String, timeout: TimeInterval = 5) async throws -> ClipboardItemDTO {
        guard let service, isServiceStarted else { preconditionFailure("RealStack.capture needs a started service") }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = try await service.fetchRecent(limit: 20, offset: 0).first(where: { $0.plainText == text }) {
                return item
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw CaptureTimeout()
    }

    struct CaptureTimeout: Error {}

    /// A view model over `client`, as `AppState` builds it, without an event subscription.
    func makeViewModel(timing: HistoryViewModel.Timing = .tests) -> HistoryViewModel {
        let viewModel = HistoryViewModel(service: client, settingsViewModel: SettingsViewModel(service: client))
        viewModel.configureTiming(timing)
        return viewModel
    }

    /// The next history commit or resnapshot request on `client.eventStream`, for a view model the
    /// test feeds itself. A running `AppState` consumes the same stream, so never combine the two.
    func nextHistoryEvent(timeout: TimeInterval = 5) async throws -> ClipboardEvent {
        if eventPump == nil {
            let stream = client.eventStream
            eventPump = Task { @MainActor [weak self] in
                for await event in stream {
                    switch event {
                    case .history, .historyResnapshotRequired:
                        self?.historyEvents.append(event)
                    case .thumbnailUpdated, .settingsChanged, .captureReadBlocked:
                        continue
                    }
                }
                self?.eventStreamEnded = true
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while historyEvents.isEmpty {
            guard !eventStreamEnded, Date() < deadline else { throw NoHistoryEvent() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return historyEvents.removeFirst()
    }

    struct NoHistoryEvent: Error {}

    private var lastSyntheticMutationSeq: Int64 = 0

    /// A history commit the backend cannot produce on demand, such as a content-hash replacement,
    /// numbered after every real commit so far. The database does not change; deliver it with
    /// `client.inject(_:)` or `HistoryViewModel.handleEvent(_:)`.
    func syntheticCommit(_ change: HistoryChange) async throws -> ClipboardEvent {
        let snapshot = try await client.base.fetchHistoryItems(itemIDs: [])
        let total = try await client.base.getStorageStats().itemCount
        lastSyntheticMutationSeq = max(snapshot.mutationSeq, lastSyntheticMutationSeq) + 1
        return .history(CommittedHistoryChange(mutationSeq: lastSyntheticMutationSeq, totalCount: total, change: change))
    }

    /// Commits a settings change that leaves history alone. Its `.settingsChanged` event follows
    /// every event the backend published before, so a subscriber that has handled it has handled them.
    func publishSettingsSentinel() async throws {
        let current = try await client.base.getSettings()
        var draft = current
        draft.hotkeyKeyCode += 1
        _ = try await client.base.updateSettings(SettingsPatch.from(baseline: current, draft: draft))
    }

    // MARK: - Teardown

    /// Stops every started object, releases the pasteboard and deletes the root. Safe to call twice.
    func tearDown() async {
        guard !isTornDown else { return }
        isTornDown = true
        eventPump?.cancel()
        eventPump = nil
        for engine in engines {
            await engine.close()
        }
        engines.removeAll()
        if let storage {
            await storage.close()
        }
        storage = nil
        await closeSeedStorage()
        if let service {
            await service.stopAndWait()
        }
        service = nil
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: root)
    }
}
