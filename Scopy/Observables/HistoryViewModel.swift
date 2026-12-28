import AppKit
import Foundation
import Observation
import ScopyKit
import ScopyUISupport

@Observable
@MainActor
final class HistoryViewModel {
    struct Timing: Sendable {
        var searchDebounceNs: UInt64
        var refineShortQueryDelayNs: UInt64
        var refineLongQueryDelayNs: UInt64
        var recentAppsRefreshDelayNs: UInt64
        /// How long the footer and ⌘Z offer Undo after a delete.
        var undoDeletionWindowNs: UInt64

        static let production = Timing(
            searchDebounceNs: 0,
            // Long queries refine at once; short ones keep a tiny delay so the page does not flicker.
            refineShortQueryDelayNs: 10_000_000,
            refineLongQueryDelayNs: 0,
            recentAppsRefreshDelayNs: 500_000_000,
            undoDeletionWindowNs: 5_000_000_000
        )

        static let tests = Timing(
            searchDebounceNs: 20_000_000,
            refineShortQueryDelayNs: 40_000_000,
            refineLongQueryDelayNs: 40_000_000,
            recentAppsRefreshDelayNs: 20_000_000,
            undoDeletionWindowNs: 50_000_000
        )
    }

    /// The last deletion while Undo is offered. The row is already soft-deleted in SQLite; the
    /// slot only remembers which row Undo restores and ends the offer when the window closes.
    private struct UndoSlot {
        let itemID: UUID
        let token: UUID
        let expiry: Task<Void, Never>
    }

    // MARK: - Properties

    @ObservationIgnored private let service: ClipboardServiceProtocol
    @ObservationIgnored private let settingsViewModel: SettingsViewModel
    @ObservationIgnored private var timing: Timing = .production

    @ObservationIgnored var closePanelHandler: (() -> Void)?
    /// Scrolls the list to its first row; set by the list while it is mounted.
    @ObservationIgnored var scrollListToTop: (() -> Void)?
    @ObservationIgnored var pasteAfterCopyHandler: (() -> Void)?
    /// Whether macOS lets Scopy type into other apps; without it the paste is dropped silently.
    @ObservationIgnored var canPasteIntoOtherApps: () -> Bool = { true }
    var isPastePermissionAlertPresented = false

    /// Message for an action that failed where the user expected it to work. A failed copy leaves
    /// the panel open, so it needs somewhere to say why instead of only reaching the log.
    private(set) var actionErrorMessage: String?
    @ObservationIgnored private var actionErrorClearTask: Task<Void, Never>?
    static let actionErrorVisibleSeconds: Double = 4

    /// The row removed by the last delete while Undo is offered. The footer offers Undo and ⌘Z
    /// restores the row only while this is set.
    var undoableDeletionID: UUID? { undoSlot?.itemID }
    private var undoSlot: UndoSlot?

    /// Set while Clear All runs. The rows stay on screen until it commits, so row actions are
    /// ignored rather than queued behind it.
    private(set) var isClearingHistory = false
    /// `systemUptime`, the clock of `NSEvent.timestamp`, at which the cleared rows left the list.
    @ObservationIgnored private(set) var rowsClearedAtUptime: TimeInterval = 0
    @ObservationIgnored private var quickSlotHintsVisible = false

    /// Why the last search, history load or page fetch failed. The rows on screen are kept; the
    /// footer shows this with a retry until the next search or load starts.
    private(set) var fetchFailureMessage: String?
    /// Why captured content is waiting to be saved; the footer shows it until the backend clears it.
    private(set) var captureBlock: CaptureBlock?

    static let initialPageSize = 50
    static let loadMorePageSize = 300
    static let knownContentRevisionCapacity = 4096

    /// Keep the ordered buffers private. A view retaining an array across a page
    /// append would force a copy of the entire prefix on the main thread.
    @ObservationIgnored private var listState = HistoryListState()
    private(set) var projectionGeneration: UInt64 = 0
    private(set) var listStructure = ListStructure()
    @ObservationIgnored var thumbnailDidChange: ((UUID) -> Void)?

    struct ListStructure: Equatable {
        var replacementGeneration: UInt64 = 0
        var pinnedCount = 0
        var recentCount = 0
    }

    func itemForDisplay(id: UUID) -> ClipboardItemDTO? { listState.item(withID: id) }

    func sectionIDs(pinned: Bool, startingAt index: Int) -> [UUID] {
        let items = pinned ? listState.pinnedItems : listState.unpinnedItems
        return items[index...].map(\.id)
    }

    func sectionIndex(of id: UUID) -> Int? { listState.sectionIndex(of: id) }

    private(set) var totalCount = 0
    private(set) var canLoadMore = false
    @ObservationIgnored private var contentRevisionRegistry =
        BoundedHistoryContentRevisionRegistry(capacity: knownContentRevisionCapacity)

    private(set) var contentRevisionReconciliationToken: UInt64 = 0

    var contentRevisionReconciliationSnapshot: HistoryContentRevisionReconciliationSnapshot {
        let snapshot = contentRevisionRegistry.snapshot
        return HistoryContentRevisionReconciliationSnapshot(
            knownRevisionsByItemID: snapshot.knownRevisionsByItemID,
            deletedItemIDs: snapshot.deletedItemIDs
        )
    }

    func isContentRevisionCurrent(
        itemID: UUID,
        revision: ClipboardItemContentRevision
    ) -> Bool {
        guard !contentRevisionRegistry.isDeleted(itemID: itemID) else { return false }
        if let knownRevision = contentRevisionRegistry.revision(for: itemID) {
            return knownRevision == revision
        }
        guard let projectedItem = listState.item(withID: itemID) else { return false }
        return ClipboardItemContentRevision.resolve(item: projectedItem) == revision
    }

    var pinnedItems: [ClipboardItemDTO] {
        _ = projectionGeneration
        return listState.pinnedItems
    }

    var unpinnedItems: [ClipboardItemDTO] {
        _ = projectionGeneration
        return listState.unpinnedItems
    }

    var items: [ClipboardItemDTO] {
        _ = projectionGeneration
        return listState.items
    }

    #if DEBUG
    func replaceItemsForTesting(_ newItems: [ClipboardItemDTO]) {
        let currentItems = excludingKnownDeletedItems(newItems)
        if isUnfilteredList { rowLiveState.replaceEvidence([:]) }
        mutateProjection { $0.replaceItemsForTesting(currentItems) }
    }
    #endif

    var loadedCount: Int {
        listStructure.pinnedCount + listStructure.recentCount
    }

    /// Evidence reaches rows through `rowLiveState`; the List body never reads this map.
    var searchMatchContexts: [UUID: SearchMatchContext] { rowLiveState.evidence }

    func searchMatchContext(for itemID: UUID) -> SearchMatchContext? {
        searchMatchContexts[itemID]
    }

    var searchQuery: String = ""
    var searchMode: SearchMode = SettingsDTO.default.defaultSearchMode {
        didSet {
            guard !isApplyingPersistedDefaultSearchMode else {
                isApplyingPersistedDefaultSearchMode = false
                return
            }
            followsPersistedDefaultSearchMode = false
        }
    }
    var isLoading: Bool { requests.isLoading }
    var selectedID: UUID? {
        didSet {
            guard selectedID != oldValue else { return }
            rowLiveState.update(selectedID: selectedID, follow: lastSelectionSource == .keyboard)
        }
    }

    /// Visible rows subscribe to their selection and evidence here; see `HistoryRowLiveStateFanout`.
    /// `lastSelectionSource` must be set before `selectedID` so the fan-out knows whether to follow.
    let rowLiveState = HistoryRowLiveStateFanout()

    var isPinnedCollapsed: Bool = false {
        didSet {
            if quickSlotHintsVisible { fanOutQuickSlots() }
            // A collapsed pinned row is off screen; ⏎ and ⌥⌫ must not act on it.
            guard isPinnedCollapsed, let selectedID,
                  pinnedItems.contains(where: { $0.id == selectedID }) else { return }
            lastSelectionSource = .programmatic
            self.selectedID = nil
        }
    }

    /// Rows in on-screen order: the pinned section (unless collapsed), then recent rows.
    /// Keyboard navigation, ⏎ and ⌥⌫ act only on these.
    var displayOrderItems: [ClipboardItemDTO] {
        isPinnedCollapsed ? unpinnedItems : pinnedItems + unpinnedItems
    }

    var appFilter: String?
    var typeFilter: ClipboardItemType?
    var typeFilters: Set<ClipboardItemType>?
    var recentApps: [String] = []

    private var hasSemanticSearchQuery: Bool {
        SearchRequest(query: searchQuery, mode: searchMode).hasSemanticQuery
    }

    var hasActiveFilters: Bool {
        hasSemanticSearchQuery || appFilter != nil || typeFilter != nil || typeFilters != nil
    }

    private var isUnfilteredList: Bool {
        !hasActiveFilters
    }

    var lastSelectionSource: SelectionSource = .programmatic

    /// Where the pointer was when the keyboard last moved the selection. Rows scrolling under a
    /// resting pointer report hover; that must not take the selection back until the pointer moves.
    @ObservationIgnored private var keyboardSelectionPointerAnchor: CGPoint?
    static let hoverSelectionPointerSlop: CGFloat = 3

    /// Hover still updates the selection (also while the search field is focused), but only once
    /// the pointer has really moved since the last keyboard navigation.
    func acceptHoverSelection(_ id: UUID) {
        if let anchor = keyboardSelectionPointerAnchor {
            let pointer = NSEvent.mouseLocation
            guard hypot(pointer.x - anchor.x, pointer.y - anchor.y) > Self.hoverSelectionPointerSlop else { return }
            keyboardSelectionPointerAnchor = nil
        }
        // Source first: the selection fan-out reads it when `selectedID` changes.
        lastSelectionSource = .mouse
        selectedID = id
    }

    var isScrolling: Bool = false

    private let requests = HistoryRequestLifecycle()
    @ObservationIgnored private var latestHistoryMutationSeq: Int64 = 0
    @ObservationIgnored private var activeHistoryReads: [UUID: HistoryReadChanges] = [:]
    /// Reads the IDs from their actual resource owners; this is not another mutable ID registry.
    @ObservationIgnored var retainedContentItemIDs: (() -> Set<UUID>)?
    @ObservationIgnored private var storageStatsRefreshTask: Task<Void, Never>?


    var searchCoverage: SearchCoverage = .complete

    var searchCoverageHint: String? {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasSemanticSearchQuery else { return nil }

        switch effectiveSearchCoverage(for: trimmed) {
        case .complete:
            return nil
        case .stagedRefine:
            return String(localized: "Showing prefiltered results while the full search finishes; order and missing items may still change.")
        case .incomplete:
            return String(localized: "Results are incomplete; order and coverage may be partial.")
        case .recentOnly(let limit):
            switch searchMode {
            case .exact:
                return String(localized: "Exact queries of 2 or fewer characters search only the most recent \(String(limit)) items. Type 3 or more characters, or switch to Fuzzy+ or Fuzzy.")
            case .regex:
                return String(localized: "Regex searches only the most recent \(String(limit)) items. For a full search, use Exact with 3 or more characters, or Fuzzy+.")
            case .fuzzy, .fuzzyPlus:
                return String(localized: "Searching only the most recent \(String(limit)) items.")
            }
        }
    }

    var primarySearchStatusLabel: String {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasSemanticSearchQuery else { return searchModeDisplayName(searchMode) }

        switch effectiveSearchCoverage(for: trimmed) {
        case .complete:
            return searchModeDisplayName(searchMode)
        case .stagedRefine:
            return String(localized: "Calibrating")
        case .incomplete:
            return String(localized: "Partial")
        case .recentOnly(let limit):
            return String(localized: "Recent \(String(limit))")
        }
    }

    var searchStatusSummary: String {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = searchModeDisplayName(searchMode)
        guard hasSemanticSearchQuery else { return String(localized: "Mode: \(mode)") }

        let coverage: String
        switch effectiveSearchCoverage(for: trimmed) {
        case .complete:
            coverage = String(localized: "Complete")
        case .stagedRefine:
            coverage = String(localized: "Staged")
        case .incomplete:
            coverage = String(localized: "Partial")
        case .recentOnly(let limit):
            coverage = String(localized: "Recent \(String(limit))")
        }

        return String(localized: "Mode: \(mode) · Coverage: \(coverage) · Sort: \(searchSortDisplayName(for: trimmed))")
    }

    @ObservationIgnored private var storageDetailsTask: Task<Void, Never>?
    @ObservationIgnored private var recentAppsRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var persistedDefaultSearchMode: SearchMode = SettingsDTO.default.defaultSearchMode
    @ObservationIgnored private var followsPersistedDefaultSearchMode: Bool = true
    @ObservationIgnored private var isApplyingPersistedDefaultSearchMode: Bool = false

    @ObservationIgnored private let ftsSortModeDefaultsKey = "Scopy.FTSSortMode"

    var ftsSortMode: SearchSortMode = .relevance

    // MARK: - Init

    init(service: ClipboardServiceProtocol, settingsViewModel: SettingsViewModel) {
        self.service = service
        self.settingsViewModel = settingsViewModel
        self.persistedDefaultSearchMode = SettingsDTO.default.defaultSearchMode

        if let raw = UserDefaults.standard.string(forKey: ftsSortModeDefaultsKey),
           let mode = SearchSortMode(rawValue: raw) {
            ftsSortMode = mode
        }
    }

    func configureTiming(_ timing: Timing) {
        self.timing = timing
    }

    func stop() {
        requests.cancel()
        rowLiveState.replaceEvidence([:])
        captureBlock = nil
        cancelTask(&storageDetailsTask)
        cancelTask(&recentAppsRefreshTask)
        cancelTask(&storageStatsRefreshTask)
    }

    // MARK: - Event Handling

    func handleEvent(_ event: ClipboardEvent) async {
        switch event {
        case .history(let commit):
            for read in activeHistoryReads.values { read.record(commit) }
            latestHistoryMutationSeq = max(latestHistoryMutationSeq, commit.mutationSeq)
            protectRetainedContent()
            // A recopy revived the row the slot would restore: there is nothing left to undo.
            if let slotID = undoSlot?.itemID, case .itemsChanged(let items, _) = commit.change,
               items.contains(where: { $0.id == slotID }) {
                dismissUndoDeletion()
            }

            switch commit.change {
            case .itemsChanged(let items, let kind):
                applyCommittedItems(items, kind: kind, mutationSeq: commit.mutationSeq)
            case .itemsRemoved(let ids):
                applyCommittedRemovals(Set(ids), mutationSeq: commit.mutationSeq)
            case .itemsCleared(let ids):
                applyCommittedRemovals(Set(ids), mutationSeq: commit.mutationSeq)
                rowsClearedAtUptime = ProcessInfo.processInfo.systemUptime
            }
            if isUnfilteredList {
                mutateProjection { $0.updateTotalCount(commit.totalCount, mutationSeq: commit.mutationSeq) }
                scheduleStorageStatsRefresh()
            }

        case .historyResnapshotRequired:
            await resnapshotHistory()

        case .thumbnailUpdated(let itemID, let expectedType, let expectedContentHash, let thumbnailPath):
            let thumbnail = HistoryReadChanges.Thumbnail(
                itemID: itemID, expectedType: expectedType,
                expectedContentHash: expectedContentHash, path: thumbnailPath
            )
            for read in activeHistoryReads.values { read.recordThumbnail(thumbnail) }
            ThumbnailCache.shared.fileDidChange(path: thumbnailPath)
            // A new thumbnail height writes the same files again.
            if listState.item(withID: itemID)?.thumbnailPath == thumbnailPath {
                thumbnailDidChange?(itemID)
            } else {
                applyThumbnail(thumbnail)
            }
        case .captureBlocked(let block):
            captureBlock = block
        case .settingsChanged:
            break
        }
    }

    private func applyCommittedItems(
        _ incoming: [ClipboardItemDTO],
        kind: HistoryItemChangeKind,
        mutationSeq: Int64
    ) {
        let changed = incoming.filter {
            mutationSeq > (listState.mutationSeq(for: $0.id) ?? -1) &&
                contentRevisionRegistry.acceptsHistoryChange(itemID: $0.id, mutationSeq: mutationSeq)
        }.map { listState.preservingThumbnail(in: $0) }
        guard !changed.isEmpty else { return }
        mergeKnownContentRevisions(changed, mutationSeq: mutationSeq)
        if kind == .inserted,
           changed.contains(where: { $0.appBundleID.map { !recentApps.contains($0) } ?? false }) {
            scheduleRecentAppsRefresh()
        }
        if kind == .content {
            for item in changed {
                if let previous = listState.item(withID: item.id),
                   previous.thumbnailPath != item.thumbnailPath, let oldPath = previous.thumbnailPath {
                    ThumbnailCache.shared.remove(path: oldPath)
                }
            }
        }
        if hasSemanticSearchQuery, kind == .inserted || kind == .content || changesRecentRange(changed, kind: kind) {
            refreshSearchAfterHistoryChange()
            return
        }

        for item in changed {
            guard listState.acceptsHistoryChange(itemID: item.id, mutationSeq: mutationSeq) else { continue }
            if hasSemanticSearchQuery {
                guard let index = indexOfItem(withID: item.id) else { continue }
                setItemIfChanged(at: index, to: item, mutationSeq: mutationSeq)
            } else if matchesCurrentFilters(item) {
                let wasLoaded = indexOfItem(withID: item.id) != nil
                if (kind == .content || kind == .metadata), !wasLoaded { continue }
                if kind == .pin, !wasLoaded, !item.isPinned { continue }
                _ = upsertRecentItem(item, mutationSeq: mutationSeq)
                if kind == .inserted, !isUnfilteredList, !wasLoaded, totalCount >= 0 {
                    mutateProjection { $0.updateTotalCount($0.totalCount + 1) }
                }
            } else {
                _ = removeItem(withID: item.id, mutationSeq: mutationSeq)
            }
        }
        prewarmDisplayText(for: changed)
    }

    /// A search over the most recent rows only: using or pinning a row outside its result can bring
    /// that row into the range and push another one out.
    private func changesRecentRange(_ changed: [ClipboardItemDTO], kind: HistoryItemChangeKind) -> Bool {
        guard case .recentOnly = searchCoverage else { return false }
        switch kind {
        case .usage: return changed.contains { indexOfItem(withID: $0.id) == nil }
        case .pin: return true
        case .inserted, .content, .metadata: return false
        }
    }

    @discardableResult
    private func applyCommittedRemovals(_ ids: Set<UUID>, mutationSeq: Int64) -> Bool {
        let accepted = Set(ids.filter {
            mutationSeq > (listState.mutationSeq(for: $0) ?? -1) &&
                contentRevisionRegistry.acceptsHistoryChange(itemID: $0, mutationSeq: mutationSeq)
        })
        guard !accepted.isEmpty else { return false }
        _ = invalidateKnownContentRevisions(itemIDs: accepted, mutationSeq: mutationSeq)
        // Only a complete, settled projection identifies every matching row. A partial page or
        // pending query cannot turn the global deletion set into an exact filtered total.
        let completeFilteredCount: Int? = hasActiveFilters && searchCoverage == .complete &&
            totalCount == loadedCount && !requests.replacementIsPending &&
            !requests.isLoading && !requests.hasPendingPage ? totalCount : nil
        invalidateInFlightProjectionWorkForDeletion()
        let projected = Set(accepted.filter { listState.acceptsHistoryChange(itemID: $0, mutationSeq: mutationSeq) })
        mutateProjection {
            let removedCount = $0.removeItems(withIDs: projected, mutationSeq: mutationSeq)
            if let completeFilteredCount {
                $0.updateTotalCount(completeFilteredCount - removedCount, mutationSeq: mutationSeq)
            }
        }
        rowLiveState.removeEvidence(for: projected)
        reconcileSelectionAfterProjectionReplacement()
        if hasActiveFilters { refreshSearchAfterHistoryChange() }
        return true
    }

    /// Old rows remain actionable while the gap snapshot is in flight. Cover every identity
    /// they can hand to a new resource owner, as well as existing off-list owners.
    private func resnapshotHistory() async {
        requests.cancel()
        let version = requests.version
        let retainedIDs = Set(listState.items.map(\.id))
            .union(retainedContentItemIDs?() ?? [])
        let readID = UUID()
        activeHistoryReads[readID] = HistoryReadChanges(protecting: retainedIDs)
        defer { activeHistoryReads.removeValue(forKey: readID) }
        protectRetainedContent()
        do {
            if !retainedIDs.isEmpty {
                let snapshot = try await service.fetchHistoryItems(itemIDs: retainedIDs)
                _ = invalidateKnownContentRevisions(
                    itemIDs: snapshot.missingItemIDs, mutationSeq: snapshot.mutationSeq
                )
                mergeKnownContentRevisions(snapshot.items, mutationSeq: snapshot.mutationSeq)
            }
            guard requests.isCurrent(version) else { return }
            if isUnfilteredList {
                let limit = max(Self.initialPageSize, listState.unpinnedItems.count)
                let task = requests.replace { [self] currentVersion in
                    await loadRecent(version: currentVersion, limit: limit)
                }
                await task.value
            } else {
                refreshSearchAfterHistoryChange()
            }
        } catch {
            reportFetchFailure(String(localized: "Loading history failed"), error)
        }
    }

    // MARK: - Settings Synchronization

    func applySettings(_ settings: SettingsDTO) {
        persistedDefaultSearchMode = settings.defaultSearchMode
        guard followsPersistedDefaultSearchMode else { return }
        let previousMode = searchMode
        isApplyingPersistedDefaultSearchMode = true
        searchMode = settings.defaultSearchMode
        followsPersistedDefaultSearchMode = true
        if previousMode != searchMode, hasSemanticSearchQuery {
            search()
        }
    }

    // MARK: - Apps / Filters

    func loadRecentApps() async {
        do {
            recentApps = try await service.getRecentApps(limit: 10)
            preloadAppIcons()
        } catch {
            ScopyLog.app.error("Failed to load recent apps: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func scheduleRecentAppsRefresh() {
        recentAppsRefreshTask?.cancel()
        recentAppsRefreshTask = Task {
            try? await Task.sleep(nanoseconds: timing.recentAppsRefreshDelayNs)
            guard !Task.isCancelled else { return }
            await loadRecentApps()
        }
    }

    private func scheduleStorageStatsRefresh() {
        storageStatsRefreshTask?.cancel()
        let mutationSeq = latestHistoryMutationSeq
        storageStatsRefreshTask = Task {
            try? await Task.sleep(nanoseconds: timing.recentAppsRefreshDelayNs)
            guard !Task.isCancelled, isUnfilteredList else { return }
            do {
                let stats = try await service.getStorageStats()
                guard !Task.isCancelled, isUnfilteredList, mutationSeq == latestHistoryMutationSeq else { return }
                settingsViewModel.storageStats = stats
            } catch {
                ScopyLog.app.warning("Failed to refresh storage statistics: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func preloadAppIcons() {
        let appsToPreload = recentApps
        Task { @MainActor in
            for bundleID in appsToPreload {
                IconService.shared.preloadIcon(bundleID: bundleID)
            }
        }
    }

    private func matchesCurrentFilters(_ item: ClipboardItemDTO) -> Bool {
        if let typeFilters = typeFilters, !typeFilters.contains(item.type) {
            return false
        }
        if typeFilters == nil, let typeFilter = typeFilter, item.type != typeFilter {
            return false
        }
        if let appFilter = appFilter, item.appBundleID != appFilter {
            return false
        }
        if hasSemanticSearchQuery {
            return false
        }
        return true
    }

    // MARK: - Loading

    func load() async {
        guard isUnfilteredList else { return }
        let task = requests.replace { [self] version in
            await loadRecent(version: version)
        }
        await withTaskCancellationHandler(operation: {
            await task.value
        }, onCancel: {
            task.cancel()
        })
    }

    private func loadRecent(version currentVersion: HistoryRequestLifecycle.Version, limit: Int = initialPageSize) async {
        cancelTask(&storageDetailsTask)
        guard shouldApplyLoadResult(version: currentVersion) else { return }

        fetchFailureMessage = nil

        do {
            let startTime = CFAbsoluteTimeGetCurrent()

            let readID = UUID()
            let read = HistoryReadChanges()
            activeHistoryReads[readID] = read
            defer { activeHistoryReads.removeValue(forKey: readID) }
            let snapshot = try await service.fetchHistoryPage(limit: limit, after: nil)
            guard shouldApplyLoadResult(version: currentVersion) else { return }
            let fetchedItems = acceptedSnapshotItems(snapshot.pinnedItems + snapshot.items, mutationSeq: snapshot.mutationSeq)
            mergeKnownContentRevisions(snapshot.pinnedItems + snapshot.items, mutationSeq: snapshot.mutationSeq)
            let acceptedIDs = Set(read.changedItemIDs.filter { contentRevisionRegistry.acceptsProjection(itemID: $0) })
            rowLiveState.replaceEvidence([:])
            mutateProjection {
                $0.replaceRecentPage(items: fetchedItems, total: snapshot.total,
                                     continuingAfter: snapshot.nextCursor, mutationSeq: snapshot.mutationSeq)
                read.merge(after: snapshot.mutationSeq, into: &$0, accepting: acceptedIDs.contains)
            }
            applyThumbnails(from: read)
            reconcileSelectionAfterProjectionReplacement()
            activeHistoryReads.removeValue(forKey: readID)
            prewarmDisplayText(for: listState.items)
            searchCoverage = .complete

            // Load latency should reflect "first screen ready" rather than unrelated background work.
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            Task { await PerformanceMetrics.shared.recordLoadLatency(elapsedMs) }

            let stats = try await service.getStorageStats()
            guard shouldApplyLoadResult(version: currentVersion) else { return }

            settingsViewModel.storageStats = stats
            scheduleStorageDetailsRefresh(version: currentVersion)
        } catch {
            guard shouldApplyLoadResult(version: currentVersion) else { return }
            reportFetchFailure(String(localized: "Loading history failed"), error)
            ScopyLog.app.error("Failed to load items: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func shouldApplyLoadResult(version: HistoryRequestLifecycle.Version) -> Bool {
        requests.isCurrent(version) && isUnfilteredList
    }

    private func applyThumbnails(from read: HistoryReadChanges) {
        for thumbnail in read.thumbnails.values { applyThumbnail(thumbnail) }
    }

    /// The settings replaced every thumbnail file.
    func removeThumbnailPaths() {
        mutateProjection { $0.removeThumbnailPaths() }
    }

    private func applyThumbnail(_ thumbnail: HistoryReadChanges.Thumbnail) {
        guard listState.updateThumbnail(thumbnail) else { return }
        projectionGeneration = listState.projectionGeneration
        thumbnailDidChange?(thumbnail.itemID)
    }

    private func scheduleStorageDetailsRefresh(version: HistoryRequestLifecycle.Version) {
        cancelTask(&storageDetailsTask)
        storageDetailsTask = Task {
            do {
                let details = try await service.getDetailedStorageStats()
                guard shouldApplyLoadResult(version: version) else { return }

                settingsViewModel.diskSizeBytes = details.totalSizeBytes
                settingsViewModel.syncExternalImageSizeBytesFromDiskIfNeeded()
            } catch {
                guard shouldApplyLoadResult(version: version) else { return }
                ScopyLog.app.error(
                    "Failed to get disk size: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    func scrollDidStart() {
        guard !isScrolling else { return }
        isScrolling = true
        ScrollPerformanceProfile.shared.scrollDidStart()
    }

    func scrollDidEnd() {
        guard isScrolling else { return }
        isScrolling = false
        ScrollPerformanceProfile.shared.scrollDidEnd()
    }

    /// Rows before the end of the loaded page start the next fetch, so the page is usually applied
    /// before the user reaches the end trigger.
    static let loadMorePrefetchRows = 40

    /// Rows on or near the screen that have no thumbnail, most urgent first.
    func requestThumbnails(for itemIDs: [UUID]) async {
        await service.requestThumbnails(itemIDs: itemIDs)
    }

    func rowDidAppear(itemID: UUID) {
        // Merely mounting the first panel can show 10+ of the first 50 rows. Keep the
        // runway for live scrolling and keyboard navigation, and the footer as a fallback.
        guard isScrolling else { return }
        prefetchIfNearEnd(itemID: itemID)
    }

    private func prefetchIfNearEnd(itemID: UUID) {
        guard canLoadMore, !isLoading, !requests.hasPendingPage else { return }
        guard let index = indexOfItem(withID: itemID), index >= loadedCount - Self.loadMorePrefetchRows else { return }
        let version = requests.version
        Task {
            guard requests.isCurrent(version) else { return }
            await loadMore()
        }
    }

    /// Search can replace a staged ranking. Keep intermediate results usable and
    /// cancellation points between batches, with matching evidence in each one.
    private static let searchPageChunkRows = 50

    func loadMore() async {
        ScrollPerformanceProfile.shared.incrementCounter(name: "list.load_more_attempt")
        // After a failure the rows may not belong to the current request; paging waits for a retry.
        await requests.paginate(when: canLoadMore && fetchFailureMessage == nil) { [self] currentVersion in
            do {
                if !isUnfilteredList {
                    // Changes received while the page is read or mounted.
                    let readID = UUID()
                    activeHistoryReads[readID] = HistoryReadChanges()
                    defer { activeHistoryReads.removeValue(forKey: readID) }
                    let isFuzzy = searchMode == .fuzzy || searchMode == .fuzzyPlus
                    // A prefilter result (total = -1) has another ranking than the pages after it.
                    let isStaged = isFuzzy && (searchCoverage == .stagedRefine || searchCoverage == .incomplete)
                    let snapshot = listState.searchSnapshot
                    if !isStaged, latestHistoryMutationSeq <= snapshot ?? .min {
                        // Continue the calibrated ranking. Returning to the interactive prefilter
                        // mixes two result orders and forces a large replacement on the next page.
                        let result = try await searchPage(limit: Self.loadMorePageSize, offset: loadedCount, forceFullFuzzy: isFuzzy)
                        guard requests.isCurrent(currentVersion) else { return }
                        if result.mutationSeq == snapshot {
                            await prepareContentRevisions(of: result.hits.map(\.item))
                            guard requests.isCurrent(currentVersion) else { return }
                            prewarmDisplayText(for: acceptedSearchHits(result.hits, mutationSeq: result.mutationSeq).map(\.item))
                            guard await appendSearchPage(with: result, version: currentVersion) else { return }
                            searchCoverage = result.coverage
                            return
                        }
                    }
                    // The loaded rows are not the head of the order the next page would be read
                    // from, so read both together.
                    let result = try await searchPage(limit: loadedCount + Self.loadMorePageSize, offset: 0, forceFullFuzzy: isFuzzy)
                    guard requests.isCurrent(currentVersion) else { return }
                    guard await applyRefinedSearchPage(with: result, version: currentVersion) else { return }
                    searchCoverage = result.coverage
                } else {
                    ScrollPerformanceProfile.shared.incrementCounter(
                        name: "list.pagination_request"
                    )
                    guard let cursor = listState.recentCursor else { return }
                    let readID = UUID()
                    let read = HistoryReadChanges()
                    activeHistoryReads[readID] = read
                    defer { activeHistoryReads.removeValue(forKey: readID) }
                    let page = try await service.fetchHistoryPage(limit: Self.loadMorePageSize, after: cursor)
                    await prepareContentRevisions(of: page.items)
                    guard requests.isCurrent(currentVersion) else { return }
                    let started = ScrollPerformanceProfile.isEnabled ? CFAbsoluteTimeGetCurrent() : nil
                    defer {
                        if let started {
                            ScrollPerformanceProfile.shared.recordTiming(
                                name: "list.recent_page_apply_ms", elapsedMs: (CFAbsoluteTimeGetCurrent() - started) * 1_000
                            )
                        }
                    }
                    prewarmDisplayText(for: excludingKnownDeletedItems(page.items))
                    // One bounded tail transaction. Reconcile writes received during the
                    // fetch once, then publish the new cursor and all rows together.
                    let accepted = acceptedSnapshotItems(page.items, mutationSeq: page.mutationSeq)
                    mergeKnownContentRevisions(page.items, mutationSeq: page.mutationSeq)
                    let acceptedIDs = Set(read.changedItemIDs.filter {
                        contentRevisionRegistry.acceptsProjection(itemID: $0)
                    })
                    mutateProjection {
                        $0.appendRecentPage(items: accepted, continuingAfter: page.nextCursor,
                                            mutationSeq: page.mutationSeq)
                        read.merge(after: page.mutationSeq, into: &$0, accepting: acceptedIDs.contains)
                        $0.updateTotalCount(page.total, mutationSeq: page.mutationSeq)
                    }
                    applyThumbnails(from: read)
                    reconcileSelectionAfterProjectionReplacement()
                    searchCoverage = .complete
                }
            } catch {
                guard requests.isCurrent(currentVersion) else { return }
                if searchCoverage.isStagedRefine {
                    searchCoverage = .incomplete
                }
                reportFetchFailure(String(localized: "Loading more failed"), error)
                ScopyLog.app.error("Failed to load more: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func searchPage(limit: Int, offset: Int, forceFullFuzzy: Bool) async throws -> SearchResultPage {
        ScrollPerformanceProfile.shared.incrementCounter(name: "list.pagination_request")
        return try await service.search(query: SearchRequest(
            query: searchQuery,
            mode: searchMode,
            sortMode: ftsSortMode,
            appFilter: appFilter,
            typeFilter: typeFilter,
            typeFilters: typeFilters,
            forceFullFuzzy: forceFullFuzzy,
            limit: limit,
            offset: offset,
            deferLargeMatchContexts: true
        ))
    }

    /// Fills the revision memo off the main thread. The digests of a 300-row page took half of a frame.
    private nonisolated func prepareContentRevisions(of items: [ClipboardItemDTO]) async {
        for item in items { _ = ClipboardItemContentRevision.resolve(item: item) }
    }

    // MARK: - Search

    /// The current rows stay on screen until the versioned replacement arrives: clearing them per
    /// keystroke emptied the List and rebuilt it twice more when the results landed. A failed search
    /// also keeps them, marks coverage incomplete and reports the failure in the footer, so a
    /// failure never reads as "No results". A valid candidate without renderable evidence is not a
    /// failed search and keeps the row with its ordinary metadata.
    func search() {
        startSearch()
    }

    /// Starts a first-page request without changing which query owns the displayed rows. Both
    /// user searches and event refreshes use this path; only the user search replaces identity.
    private func startSearch() {
        cancelTask(&storageDetailsTask)
        fetchFailureMessage = nil

        if isUnfilteredList {
            requests.replace { [self] version in
                await loadRecent(version: version)
            }
            return
        }

        let request = SearchRequest(
            query: searchQuery,
            mode: searchMode,
            sortMode: ftsSortMode,
            appFilter: appFilter,
            typeFilter: typeFilter,
            typeFilters: typeFilters,
            limit: Self.initialPageSize,
            offset: 0,
            deferLargeMatchContexts: true
        )
        requests.replace { [self] currentVersion in
            let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
            let debounceNs = effectiveSearchDebounceNs(for: query)
            try? await Task.sleep(nanoseconds: debounceNs)
            guard requests.isCurrent(currentVersion) else { return }

            do {
                let startTime = CFAbsoluteTimeGetCurrent()
                let readID = UUID()
                activeHistoryReads[readID] = HistoryReadChanges()
                defer { activeHistoryReads.removeValue(forKey: readID) }
                let result = try await service.search(query: request)
                guard requests.isCurrent(currentVersion) else { return }
                if missesNewerFilteredRow(result) {
                    startSearch()
                    return
                }
                let prefilterItems = acceptedSearchHits(result.hits, mutationSeq: result.mutationSeq).map(\.item)
                prewarmDisplayText(for: prefilterItems)
                let refineFollows = (request.mode == .fuzzy || request.mode == .fuzzyPlus)
                    && result.coverage.isStagedRefine
                // An empty prefilter page is not an answer while the full pass is still coming:
                // publishing it would flash "No results" until the refine brings rows back.
                let deferredEmptyPage = refineFollows && prefilterItems.isEmpty ? result : nil
                if deferredEmptyPage == nil {
                    replaceSearchPage(with: result)
                    searchCoverage = result.coverage
                }

                var pendingRefine: Task<Void, Never>?
                if refineFollows {
                    let refine = requests.refine(version: currentVersion) { [self] in
                        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
                        let delayNs: UInt64 = trimmed.count <= 2 ? timing.refineShortQueryDelayNs : timing.refineLongQueryDelayNs
                        try? await Task.sleep(nanoseconds: delayNs)
                        guard requests.isCurrent(currentVersion) else { return }

                        let refineRequest = SearchRequest(
                            query: request.query,
                            mode: request.mode,
                            sortMode: request.sortMode,
                            appFilter: request.appFilter,
                            typeFilter: request.typeFilter,
                            typeFilters: request.typeFilters,
                            forceFullFuzzy: true,
                            limit: Self.initialPageSize,
                            offset: 0,
                            deferLargeMatchContexts: true
                        )

                        do {
                            let readID = UUID()
                            activeHistoryReads[readID] = HistoryReadChanges()
                            defer { activeHistoryReads.removeValue(forKey: readID) }
                            let refined = try await service.search(query: refineRequest)
                            guard requests.isCurrent(currentVersion) else { return }

                            prewarmDisplayText(for: acceptedSearchHits(refined.hits, mutationSeq: refined.mutationSeq).map(\.item))
                            replaceSearchPage(with: refined, skippingIdenticalRefine: true)
                            searchCoverage = refined.coverage
                        } catch {
                            guard requests.isCurrent(currentVersion) else { return }
                            if deferredEmptyPage == nil, !searchCoverage.isStagedRefine {
                                return
                            }
                            searchCoverage = .incomplete
                            reportFetchFailure(String(localized: "Search failed"), error)
                            ScopyLog.app.warning("Refine search failed: \(error.localizedDescription, privacy: .private)")
                        }
                    }
                    if deferredEmptyPage != nil { pendingRefine = refine }
                }

                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                Task { await PerformanceMetrics.shared.recordSearchLatency(elapsedMs) }
                // With the prefilter page deferred, loading lasts until the refine lands: the empty
                // state shows only for a final empty result, and the previous query's rows on
                // screen cannot start paging for this one.
                await pendingRefine?.value
            } catch {
                guard requests.isCurrent(currentVersion) else { return }
                searchCoverage = .incomplete
                reportFetchFailure(String(localized: "Search failed"), error)
                ScopyLog.app.error("Search failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// Re-runs the current search after a capture, content change or deletion. Within the first
    /// page, or while a search for a new query is still running, it restarts the first page. Past
    /// it, one request at offset 0 covers every loaded row, so the change lands without collapsing
    /// the rows the user paged through back to the first page. The refresh holds the paging slot,
    /// so a `loadMore` waits for it instead of reading an offset the change just moved.
    private func refreshSearchAfterHistoryChange() {
        guard loadedCount > Self.initialPageSize, !requests.replacementIsPending else {
            startSearch()
            return
        }
        let request = SearchRequest(
            query: searchQuery,
            mode: searchMode,
            sortMode: ftsSortMode,
            appFilter: appFilter,
            typeFilter: typeFilter,
            typeFilters: typeFilters,
            // The loaded rows past the first page carry the calibrated ranking.
            forceFullFuzzy: searchMode == .fuzzy || searchMode == .fuzzyPlus,
            limit: loadedCount,
            offset: 0,
            deferLargeMatchContexts: true
        )
        let debounceNs = effectiveSearchDebounceNs(for: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        requests.refresh { [self] currentVersion in
            // A burst of events costs one request.
            try? await Task.sleep(nanoseconds: debounceNs)
            guard requests.isCurrent(currentVersion) else { return }
            do {
                let readID = UUID()
                activeHistoryReads[readID] = HistoryReadChanges()
                defer { activeHistoryReads.removeValue(forKey: readID) }
                let result = try await service.search(query: request)
                guard requests.isCurrent(currentVersion) else { return }
                if missesNewerFilteredRow(result) {
                    refreshSearchAfterHistoryChange()
                    return
                }
                prewarmDisplayText(for: acceptedSearchHits(result.hits, mutationSeq: result.mutationSeq).map(\.item))
                replaceSearchPage(with: result, skippingIdenticalRefine: true)
                searchCoverage = result.coverage
                fetchFailureMessage = nil
            } catch {
                guard requests.isCurrent(currentVersion) else { return }
                searchCoverage = .incomplete
                reportFetchFailure(String(localized: "Search failed"), error)
                ScopyLog.app.error("Search refresh failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func effectiveSearchCoverage(for trimmedQuery: String) -> SearchCoverage {
        switch searchMode {
        case .exact where trimmedQuery.count <= 2:
            return .recentOnly(limit: 2000)
        case .regex:
            return .recentOnly(limit: 2000)
        case .exact, .fuzzy, .fuzzyPlus:
            return searchCoverage
        }
    }

    private func searchModeDisplayName(_ mode: SearchMode) -> String {
        switch mode {
        case .exact:
            return "Exact"
        case .fuzzy:
            return "Fuzzy"
        case .fuzzyPlus:
            return "Fuzzy+"
        case .regex:
            return "Regex"
        }
    }

    private func searchSortDisplayName(for trimmedQuery: String) -> String {
        if isFTSSortApplicable(for: trimmedQuery) {
            switch ftsSortMode {
            case .relevance:
                return String(localized: "Relevance")
            case .recent:
                return String(localized: "Recent")
            }
        }
        return String(localized: "Recent")
    }

    private func isFTSSortApplicable(for trimmedQuery: String) -> Bool {
        switch searchMode {
        case .exact:
            return trimmedQuery.count >= 3
        case .fuzzy, .fuzzyPlus:
            return !trimmedQuery.isEmpty
        case .regex:
            return false
        }
    }

    func toggleFTSSortMode() {
        ftsSortMode = ftsSortMode.toggled
        UserDefaults.standard.set(ftsSortMode.rawValue, forKey: ftsSortModeDefaultsKey)
        search()
    }

    // MARK: - Actions

    func select(_ item: ClipboardItemDTO) async {
        guard !isClearingHistory else { return }
        do {
            try await service.copyToClipboard(itemID: item.id)
            closePanelHandler?()
        } catch {
            ScopyLog.app.error("Copy failed: \(error.localizedDescription, privacy: .private)")
            reportActionFailure(error)
        }
    }

    func selectOptimizedForCodex(_ item: ClipboardItemDTO) async {
        guard !isClearingHistory else { return }
        do {
            try await service.copyToClipboardOptimizedForCodex(itemID: item.id)
            guard canPasteIntoOtherApps() else {
                isPastePermissionAlertPresented = true
                return
            }
            closePanelHandler?()
            // Only paste once the pasteboard is known to hold this item. Pasting after a failed
            // write would deliver whatever the clipboard held before.
            pasteAfterCopyHandler?()
        } catch {
            ScopyLog.app.error("Codex-optimized copy failed: \(error.localizedDescription, privacy: .private)")
            reportActionFailure(error)
        }
    }

    func reportActionFailure(_ error: Error) {
        reportActionFailure(message: Self.failureReason(error))
    }

    func reportActionFailure(message: String) {
        actionErrorMessage = message
        actionErrorClearTask?.cancel()
        actionErrorClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.actionErrorVisibleSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.actionErrorMessage = nil
        }
    }

    func clearActionError() {
        actionErrorClearTask?.cancel()
        actionErrorClearTask = nil
        actionErrorMessage = nil
    }

    private func reportFetchFailure(_ operation: String, _ error: Error) {
        fetchFailureMessage = "\(operation): \(Self.failureReason(error))"
    }

    private static func failureReason(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    func sendViaAirDrop(_ item: ClipboardItemDTO) async {
        let urls = await resolvedFileURLs(for: item)
        guard !urls.isEmpty else {
            reportActionFailure(message: String(localized: "No files to send via AirDrop"))
            return
        }
        guard let service = NSSharingService(named: .sendViaAirDrop) else {
            ScopyLog.app.error("AirDrop sharing service is unavailable")
            reportActionFailure(message: String(localized: "AirDrop is unavailable"))
            return
        }
        service.perform(withItems: urls)
    }

    func openContainingFolder(_ item: ClipboardItemDTO) async {
        let urls = await Task.detached { Self.realFileURLs(for: item) }.value
        guard !urls.isEmpty else {
            reportActionFailure(message: String(localized: "No file to show in Finder"))
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// A hotkey reopen after the panel was closed longer than
    /// `PanelReopenSearchResetPolicy.staleIntervalSeconds` starts over, with or without a query: no
    /// selection or query, the list's first page (the rows paged in before are dropped), scrolled
    /// to the top.
    func resetForStalePanelReopen() {
        selectedID = nil
        lastSelectionSource = .programmatic
        searchQuery = ""
        search()
        // The caller opens the panel next; scroll once it is on screen.
        DispatchQueue.main.async { [weak self] in self?.scrollListToTop?() }
    }

    func togglePin(_ item: ClipboardItemDTO) async {
        guard !isClearingHistory else { return }
        do {
            if item.isPinned {
                try await service.unpin(itemID: item.id)
            } else {
                try await service.pin(itemID: item.id)
            }
        } catch {
            ScopyLog.app.error("Pin toggle failed: \(error.localizedDescription, privacy: .private)")
            reportActionFailure(error)
        }
    }

    /// Removes the row at once and commits the deletion in SQLite as a soft delete; the footer and
    /// ⌘Z offer Undo for `Timing.undoDeletionWindowNs`. One deletion is undoable at a time: the
    /// next delete, a clear, or closing the panel ends the previous offer, and the backend purges
    /// rows whose offer has ended. A failed delete puts the row back and reports the error.
    func delete(_ item: ClipboardItemDTO) async {
        guard !isClearingHistory else { return }
        let token = UUID()
        let window = timing.undoDeletionWindowNs
        // Take the slot over before any await, so a delete that resumes later cannot overwrite a
        // newer one.
        undoSlot?.expiry.cancel()
        undoSlot = UndoSlot(itemID: item.id, token: token, expiry: Task { [weak self] in
            try? await Task.sleep(nanoseconds: window)
            guard !Task.isCancelled, let self, self.undoSlot?.token == token else { return }
            self.undoSlot = nil
        })
        _ = removeItem(withID: item.id)
        contentRevisionReconciliationToken &+= 1
        do {
            let mutationSeq = try await service.delete(itemID: item.id)
            applyCommittedRemovals([item.id], mutationSeq: mutationSeq)
        } catch {
            if undoSlot?.token == token { dismissUndoDeletion() }
            ScopyLog.app.error("Delete failed: \(error.localizedDescription, privacy: .private)")
            reportActionFailure(error)
            if hasActiveFilters {
                refreshSearchAfterHistoryChange()
            } else if indexOfItem(withID: item.id) == nil, contentRevisionRegistry.acceptsProjection(itemID: item.id) {
                _ = upsertRecentItem(item)
            }
        }
    }

    /// Restores the row of the last deletion in SQLite. The restore is published like an insert,
    /// so the row returns wherever it belongs in the projection on screen now, even after the
    /// query or filters changed since the delete.
    func undoPendingDeletion() async {
        guard let slot = undoSlot else { return }
        dismissUndoDeletion()
        do {
            let snapshot = try await service.undoDelete(itemID: slot.itemID)
            // Missing: a recopy already brought the row back, or the purge removed it.
            guard let item = snapshot.items.first(where: { $0.id == slot.itemID }) else { return }
            applyCommittedItems([item], kind: .inserted, mutationSeq: snapshot.mutationSeq)
            if indexOfItem(withID: item.id) != nil {
                lastSelectionSource = .programmatic
                selectedID = item.id
            }
        } catch {
            ScopyLog.app.error("Undo delete failed: \(error.localizedDescription, privacy: .private)")
            reportActionFailure(error)
        }
    }

    /// Ends the Undo offer; the deletion itself is already committed.
    func dismissUndoDeletion() {
        undoSlot?.expiry.cancel()
        undoSlot = nil
    }

    func updateNote(_ item: ClipboardItemDTO, note: String?) async -> Bool {
        do {
            try await service.updateNote(itemID: item.id, note: note)
            return true
        } catch {
            ScopyLog.app.error("Update note failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    func clearAll() async {
        guard !isClearingHistory else { return }
        isClearingHistory = true
        defer { isClearingHistory = false }
        dismissUndoDeletion()
        do {
            try await service.clearAll()
            lastSelectionSource = .programmatic
            selectedID = nil
        } catch {
            ScopyLog.app.error("Clear failed: \(error.localizedDescription, privacy: .private)")
            reportActionFailure(error)
        }
    }

    func getImageData(itemID: UUID) async throws -> Data? {
        try await service.getImageData(itemID: itemID)
    }

    func optimizeImage(_ item: ClipboardItemDTO) async -> ImageOptimizationOutcomeDTO {
        do {
            return try await service.optimizeImage(itemID: item.id)
        } catch {
            return ImageOptimizationOutcomeDTO(
                result: .failed(message: error.localizedDescription),
                originalBytes: item.sizeBytes,
                optimizedBytes: item.sizeBytes
            )
        }
    }

    // MARK: - Keyboard Navigation

    func highlightNext() {
        let rows = displayOrderItems
        guard !rows.isEmpty else { return }
        lastSelectionSource = .keyboard
        keyboardSelectionPointerAnchor = NSEvent.mouseLocation
        if let selectedID,
           let index = rows.firstIndex(where: { $0.id == selectedID }),
           index < rows.count - 1 {
            self.selectedID = rows[index + 1].id
        } else {
            self.selectedID = rows.first?.id
        }
        if let selectedID { prefetchIfNearEnd(itemID: selectedID) }
    }

    func highlightPrevious() {
        let rows = displayOrderItems
        guard !rows.isEmpty else { return }
        lastSelectionSource = .keyboard
        keyboardSelectionPointerAnchor = NSEvent.mouseLocation
        if let selectedID,
           let index = rows.firstIndex(where: { $0.id == selectedID }),
           index > 0 {
            self.selectedID = rows[index - 1].id
        } else {
            self.selectedID = rows.last?.id
        }
        if let selectedID { prefetchIfNearEnd(itemID: selectedID) }
    }

    func deleteSelectedItem() async {
        guard !isClearingHistory else { return }
        let rows = displayOrderItems
        guard let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) else { return }

        let nextID: UUID?
        if index < rows.count - 1 {
            nextID = rows[index + 1].id
        } else if index > 0 {
            nextID = rows[index - 1].id
        } else {
            nextID = nil
        }

        // Move the selection before the delete suspends: a ⌥⌫ pressed meanwhile acts on the next
        // row, and nothing after the await may take back a newer selection.
        lastSelectionSource = .programmatic
        self.selectedID = nextID
        await delete(rows[index])
    }

    func selectCurrent() async {
        guard let selectedID, let item = displayOrderItems.first(where: { $0.id == selectedID }) else { return }
        await select(item)
    }

    /// ⌘1–9: the n-th displayed row with ⏎ semantics (copy and close; a failed copy keeps the
    /// panel open). Collapsed pinned rows are not displayed, so they take no slot.
    func selectQuickSlot(_ slot: Int) async {
        let rows = displayOrderItems
        guard slot >= 1, slot <= min(9, rows.count) else { return }
        await select(rows[slot - 1])
    }

    /// While ⌘ is held the first nine displayed rows show ⌘n instead of their time; the hints
    /// follow the displayed order for as long as they are up.
    func setQuickSlotHintsVisible(_ visible: Bool) {
        quickSlotHintsVisible = visible
        fanOutQuickSlots()
    }

    private func fanOutQuickSlots() {
        var slots: [UUID: Int] = [:]
        if quickSlotHintsVisible {
            let leading = isPinnedCollapsed ? [] : Array(pinnedItems.prefix(9))
            let rows = leading + unpinnedItems.prefix(9 - leading.count)
            for (index, item) in rows.enumerated() {
                slots[item.id] = index + 1
            }
        }
        rowLiveState.updateQuickSlots(slots)
    }

    // MARK: - Private

    // Each cache cancels superseded work. Schedule once for the whole fetched page.
    private func prewarmDisplayText(for items: [ClipboardItemDTO]) {
        guard !items.isEmpty else { return }
        ClipboardItemDisplayText.shared.prewarm(items: items)
        HistoryItemPresentationCache.shared.prewarm(items: items)
    }

    private func excludingKnownDeletedItems(
        _ items: [ClipboardItemDTO]
    ) -> [ClipboardItemDTO] {
        items.filter { contentRevisionRegistry.acceptsProjection(itemID: $0.id) }
    }

    private func mergeKnownContentRevisions(
        _ items: [ClipboardItemDTO],
        mutationSeq: Int64
    ) {
        protectRetainedContent()
        let accepted = items.filter { contentRevisionRegistry.acceptsSnapshot(itemID: $0.id, mutationSeq: mutationSeq) }
        for read in activeHistoryReads.values { read.record(items: accepted, mutationSeq: mutationSeq) }
        guard contentRevisionRegistry.merge(items: accepted, mutationSeq: mutationSeq) else { return }
        contentRevisionReconciliationToken &+= 1
    }

    @discardableResult
    private func invalidateKnownContentRevisions(itemIDs: Set<UUID>, mutationSeq: Int64) -> Int {
        protectRetainedContent()
        let accepted = Set(itemIDs.filter { contentRevisionRegistry.acceptsHistoryChange(itemID: $0, mutationSeq: mutationSeq) })
        for read in activeHistoryReads.values { read.recordMissing(itemIDs: accepted, mutationSeq: mutationSeq) }
        let newlyDeletedCount = contentRevisionRegistry.invalidate(itemIDs: accepted, mutationSeq: mutationSeq)
        guard newlyDeletedCount > 0 else { return 0 }
        contentRevisionReconciliationToken &+= 1
        return newlyDeletedCount
    }

    private func protectRetainedContent() {
        var protectedIDs = retainedContentItemIDs?() ?? []
        for read in activeHistoryReads.values { protectedIDs.formUnion(read.protectedItemIDs) }
        contentRevisionRegistry.protect(itemIDs: protectedIDs)
        for id in protectedIDs {
            guard let item = listState.item(withID: id), let version = listState.mutationSeq(for: id) else { continue }
            _ = contentRevisionRegistry.merge(items: [item], mutationSeq: version)
        }
    }

    /// A search page continues from an offset, which a deletion shifts. Recent pages continue from
    /// a key and merge committed versions without restarting the read.
    private func invalidateInFlightProjectionWorkForDeletion() {
        guard !isUnfilteredList else { return }
        requests.cancel()
        cancelTask(&storageDetailsTask)
    }

    private func resolvedFileURLs(for item: ClipboardItemDTO) async -> [URL] {
        if let urls = try? await service.fileURLs(itemID: item.id), !urls.isEmpty {
            return urls
        }
        return await Task.detached { FilePreviewSupport.fileURLs(from: item.plainText) }.value
    }

    /// Reads the disk, so never on the main thread: a path may be on a volume that has stopped answering.
    private nonisolated static func realFileURLs(for item: ClipboardItemDTO) -> [URL] {
        switch item.type {
        case .file:
            return FilePreviewSupport.fileURLs(from: item.plainText)
        case .image:
            if let storageRef = item.storageRef, !storageRef.isEmpty {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: storageRef, isDirectory: &isDirectory),
                   !isDirectory.boolValue {
                    return [URL(fileURLWithPath: storageRef)]
                }
            }
            return FilePreviewSupport.fileURLs(from: item.plainText)
        case .text, .rtf, .html, .other:
            return []
        }
    }

    private func indexOfItem(withID id: UUID) -> Int? {
        listState.indexOfItem(withID: id)
    }

    private func acceptedSnapshotItems(_ items: [ClipboardItemDTO], mutationSeq: Int64) -> [ClipboardItemDTO] {
        items.filter { contentRevisionRegistry.acceptsSnapshot(itemID: $0.id, mutationSeq: mutationSeq) }
    }

    private func acceptedSearchHits(_ hits: [SearchResultHit], mutationSeq: Int64) -> [SearchResultHit] {
        hits.compactMap { hit in
            let id = hit.item.id
            if contentRevisionRegistry.acceptsSnapshot(itemID: id, mutationSeq: mutationSeq) { return hit }
            guard !contentRevisionRegistry.isDeleted(itemID: id) else { return nil }
            let latestRead = activeHistoryReads.values.max {
                ($0.mutationSeq(for: id) ?? -1) < ($1.mutationSeq(for: id) ?? -1)
            }
            guard let current = latestRead?.item(withID: id, after: mutationSeq) ?? listState.item(withID: id) else {
                return nil
            }
            let sameSearchContent = current.plainText == hit.item.plainText && current.note == hit.item.note
            return SearchResultHit(
                item: current, matchContext: sameSearchContent ? hit.matchContext : nil,
                deferredMatch: sameSearchContent ? hit.deferredMatch : nil
            )
        }
    }

    private func recordSearchVersions(_ items: [ClipboardItemDTO], snapshotVersion: Int64) {
        mergeKnownContentRevisions(items, mutationSeq: snapshotVersion)
        mutateProjection { state in
            for item in items {
                guard let index = state.indexOfItem(withID: item.id),
                      let known = contentRevisionRegistry.mutationSeq(for: item.id), known > snapshotVersion else { continue }
                _ = state.setItemIfChanged(at: index, to: item, mutationSeq: known)
            }
        }
        // A thumbnail may finish while the backend is assembling the result or
        // while a later search batch is buffered. Replay only this batch's IDs.
        for read in activeHistoryReads.values where !read.thumbnails.isEmpty {
            for item in items {
                if let thumbnail = read.thumbnails[item.id] { applyThumbnail(thumbnail) }
            }
        }
    }

    private func replaceSearchPage(with result: SearchResultPage, skippingIdenticalRefine: Bool = false) {
        // A row appears once, as on the append path: two hits for one id would trap the evidence
        // map below and give the List two rows with one identity.
        var seenIDs = Set<UUID>()
        let hits = acceptedSearchHits(result.hits, mutationSeq: result.mutationSeq).filter { seenIDs.insert($0.item.id).inserted }
        let resultItems = hits.map(\.item)
        let contexts = Dictionary(
            uniqueKeysWithValues: hits.compactMap { hit in
                hit.matchContext.map { (hit.item.id, $0) }
            }
        )
        let deferred = Dictionary(uniqueKeysWithValues: hits.compactMap { hit in
            hit.deferredMatch.map { (hit.item.id, $0) }
        })
        // A refine pass that reproduces the prefilter page must not rebuild the List.
        if skippingIdenticalRefine, resultItems == listState.items {
            // A staged excerpt may already have arrived, or the full ranking can use
            // a different witness. Neither changes the row order or its scroll anchor.
            rowLiveState.replaceEvidence(contexts, deferred: deferred)
            mutateProjection { $0.updatePagination(total: result.total, hasMore: result.hasMore, mutationSeq: result.mutationSeq) }
            recordSearchVersions(resultItems, snapshotVersion: result.mutationSeq)
            return
        }
        // Evidence first: rows created for the new page read theirs when they are built.
        rowLiveState.replaceEvidence(contexts, deferred: deferred)
        mutateProjection {
            $0.replacePage(items: resultItems, total: result.total, hasMore: result.hasMore, mutationSeq: result.mutationSeq)
        }
        recordSearchVersions(resultItems, snapshotVersion: result.mutationSeq)
        reconcileSelectionAfterProjectionReplacement()
    }

    private func applyRefinedSearchPage(with result: SearchResultPage, version: HistoryRequestLifecycle.Version) async -> Bool {
        let hits = acceptedSearchHits(result.hits, mutationSeq: result.mutationSeq)
        let existingIDs = Set(items.map(\.id))
        let newHits = hits.filter { !existingIDs.contains($0.item.id) }
        prewarmDisplayText(for: hits.map(\.item))
        // Keep the staged rows, including the visible scroll anchor and selection, present
        // while mounting new rows. Once they exist, commit the full ranking atomically.
        // Replacing a truncated prefix first can temporarily remove the current scroll anchor.
        if !newHits.isEmpty {
            let newIDs = Set(newHits.map { $0.item.id })
            guard await appendSearchPage(with: result, version: version, including: newIDs) else { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard requests.isCurrent(version) else { return false }
        if missesNewerFilteredRow(result) {
            refreshSearchAfterHistoryChange()
            return false
        }
        replaceSearchPage(with: result, skippingIdenticalRefine: true)
        return true
    }

    /// Filters alone insert new rows without a query, so replacing the list with an older result
    /// would drop them.
    private func missesNewerFilteredRow(_ result: SearchResultPage) -> Bool {
        !hasSemanticSearchQuery && activeHistoryReads.values.contains {
            $0.hasRow(after: result.mutationSeq, where: matchesCurrentFilters)
        }
    }

    private func appendSearchPage(
        with result: SearchResultPage,
        version: HistoryRequestLifecycle.Version,
        including itemIDs: Set<UUID>? = nil
    ) async -> Bool {
        guard requests.isCurrent(version) else { return false }
        let sourceHits = itemIDs.map { ids in result.hits.filter { ids.contains($0.item.id) } } ?? result.hits
        if sourceHits.isEmpty {
            mutateProjection { $0.updatePagination(total: result.total, hasMore: result.hasMore, mutationSeq: result.mutationSeq) }
            return true
        }
        var start = 0
        while start < sourceHits.count {
            guard requests.isCurrent(version) else { return false }
            let end = min(start + Self.searchPageChunkRows, sourceHits.count)
            let hits = acceptedSearchHits(Array(sourceHits[start..<end]), mutationSeq: result.mutationSeq)
            let resultItems = hits.map(\.item)

            // Publish each chunk's evidence and rows in the same actor turn. Yield only after
            // both are ready, so a newly visible search result never loses its match evidence.
            rowLiveState.appendEvidence(hits)
            ScrollPerformanceProfile.shared.incrementCounter(name: "list.pagination_search_chunk")
            mutateProjection {
                $0.appendPage(
                    items: resultItems,
                    total: result.total,
                    hasMore: end < sourceHits.count || result.hasMore,
                    mutationSeq: result.mutationSeq
                )
            }
            recordSearchVersions(resultItems, snapshotVersion: result.mutationSeq)
            start = end
            if start < sourceHits.count {
                // A new query or deletion can supersede the buffered results here.
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        return true
    }

    private func reconcileSelectionAfterProjectionReplacement() {
        guard let selectedID, indexOfItem(withID: selectedID) == nil else { return }
        self.selectedID = nil
        lastSelectionSource = .programmatic
    }

    @discardableResult
    private func setItemIfChanged(at index: Int, to value: ClipboardItemDTO, mutationSeq: Int64? = nil) -> Bool {
        var changed = false
        mutateProjection { changed = $0.setItemIfChanged(at: index, to: value, mutationSeq: mutationSeq) }
        return changed
    }

    @discardableResult
    private func removeItem(withID id: UUID, mutationSeq: Int64? = nil) -> Bool {
        rowLiveState.removeEvidence(for: id)
        if selectedID == id {
            selectedID = nil
            lastSelectionSource = .programmatic
        }
        var removed = false
        mutateProjection { removed = $0.removeItem(withID: id, mutationSeq: mutationSeq) }
        return removed
    }

    @discardableResult
    private func upsertRecentItem(_ item: ClipboardItemDTO, mutationSeq: Int64? = nil) -> Bool {
        var changed = false
        mutateProjection { changed = $0.upsertRecentItem(item, mutationSeq: mutationSeq) }
        // A row that moved past the cursor left for a later page, and the selection with it.
        if changed, selectedID == item.id, indexOfItem(withID: item.id) == nil {
            reconcileSelectionAfterProjectionReplacement()
        }
        return changed
    }

    private func effectiveSearchDebounceNs(for query: String) -> UInt64 {
        if query.count <= 2 {
            return max(timing.searchDebounceNs, 16_000_000)
        }
        return timing.searchDebounceNs
    }

    /// Structural mutations publish counts and a replacement generation. Thumbnails
    /// use the separate per-ID path above and never change the table structure.
    private func mutateProjection(_ change: (inout HistoryListState) -> Void) {
        protectRetainedContent()
        change(&listState)
        let structure = ListStructure(
            replacementGeneration: listState.replacementGeneration,
            pinnedCount: listState.pinnedItems.count,
            recentCount: listState.unpinnedItems.count
        )
        if structure != listStructure { listStructure = structure }
        if projectionGeneration != listState.projectionGeneration {
            projectionGeneration = listState.projectionGeneration
            if quickSlotHintsVisible { fanOutQuickSlots() }
        }
        if totalCount != listState.totalCount { totalCount = listState.totalCount }
        if canLoadMore != listState.canLoadMore { canLoadMore = listState.canLoadMore }
    }

    private func cancelTask(_ task: inout Task<Void, Never>?) {
        task?.cancel()
        task = nil
    }
}
