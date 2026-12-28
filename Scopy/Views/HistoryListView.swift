import AppKit
import Foundation
import SwiftUI
import ScopyKit
import ScopyUISupport

/// Hover preview popover kind used to coordinate a single active preview across the list.
enum HoverPreviewPopoverKind: Equatable {
    case image
    case text
    case file
}

/// The currently active hover preview popover (at most one at a time).
struct HoverPreviewPopoverState: Equatable {
    let itemID: UUID
    let kind: HoverPreviewPopoverKind
}

/// The history list: pinned rows, recent rows and automatic paging.
@MainActor
struct HistoryListView: View {
    @FocusState.Binding var searchFocused: Bool
    @Environment(HistoryViewModel.self) private var historyViewModel
    @Environment(SettingsViewModel.self) private var settingsViewModel

    let openSettings: (() -> Void)?

    // One hover WebView for the whole list. With the `@State` property wrapper (Xcode 16, CI) a
    // default value is evaluated on every `HistoryListView` init, which built and discarded a
    // WKWebView each time; Xcode 27's `@State` macro defers it, older toolchains do not.
    // `@StateObject` evaluates its autoclosure once per list on every toolchain.
    @StateObject private var sharedMarkdownPreview = SharedMarkdownPreviewSlot()
    @State private var interactionCoordinator = HistoryListInteractionCoordinator()
    @State private var interactionSessionStore = HistoryItemInteractionSessionStore()
    @State private var relativeTimeClock = HistoryRelativeTimeClock()

    // Enforce that at most one hover preview popover is presented at a time.
    @State private var pinnedPreviewController = PinnedPreviewController()
    @State private var presentation = HoverPreviewPresentation()
    @State private var programmaticScrollGate = ListProgrammaticScrollGate()

    var body: some View {
        let _ = ScrollPerformanceProfile.incrementCounter(name: "list.body")
        let rowContext = HistoryRowContext(
            settings: settingsViewModel.settings,
            markdownWebViewController: sharedMarkdownPreview.controller
        )
        // Use the fixed viewport to size the list. Invalidating an individual
        // AppKit row must not cause the parent to remeasure the header and footer.
        ListLiveScrollObserverView(
            interactionCoordinator: interactionCoordinator,
            onScrollStart: {
                interactionCoordinator.beginScrolling()
                relativeTimeClock.scrollDidStart()
                historyViewModel.scrollDidStart()
            },
            onScrollEnd: {
                interactionCoordinator.endScrolling()
                relativeTimeClock.scrollDidEnd()
                historyViewModel.scrollDidEnd()
            },
            onScrollViewAttach: scrollViewAttachHandler,
            programmaticScrollGate: programmaticScrollGate
        )
        .overlay {
            HistoryTableView(
                history: historyViewModel,
                structure: historyViewModel.listStructure,
                collapsed: historyViewModel.isPinnedCollapsed,
                hasMore: historyViewModel.canLoadMore,
                rowContext: rowContext,
                scrollGate: programmaticScrollGate,
                interaction: interactionCoordinator,
                sessions: interactionSessionStore,
                clock: relativeTimeClock
            ) { row in
                AnyView(
                    tableContent(row, context: rowContext)
                        // Match the previous plain list's outer insets and trailing gutter.
                        .padding(.horizontal, ScopySpacing.md)
                        .padding(.trailing, ScopySize.Stroke.normal)
                        .environment(historyViewModel)
                        .environment(settingsViewModel)
                        .environment(\.historyRelativeTimeClock, relativeTimeClock)
                )
            }
        }
        .background(ScrollFrameSamplerView())
        .overlay { HistoryListEmptyOverlay(openSettings: openSettings) }
        .background(
            HistoryWindowVisibilityObserver(clock: relativeTimeClock)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
        .onAppear {
            // The fixed driver scrolls NSClipView directly, so AppKit does not publish the live-
            // scroll notifications that normally pause this clock. Freeze its launch bucket for
            // the controlled workload to keep a 30-second boundary out of the measurement window.
            relativeTimeClock.start(
                pausedForScrolling: ScrollPerformanceProfile.shared.usesFixedDriverAnimationSampler
            )
            historyViewModel.retainedContentItemIDs = { [weak interactionSessionStore, weak pinnedPreviewController] in
                (interactionSessionStore?.retainedItemIDs ?? [])
                    .union(pinnedPreviewController?.retainedItemIDs ?? [])
            }
            reconcileRetainedPreviewState()
            updateProfileWorkloadMetadata()
        }
        .background(
            // Observed from a leaf view: an `onChange(of:)` here would make this body, and with it
            // every row, depend on `isLoading` and the other per-search flags.
            HistoryListStateObservers(
                onWorkloadChange: updateProfileWorkloadMetadata,
                onContentRevisionReconciliation: reconcileRetainedPreviewState
            )
        )
        .onDisappear {
            relativeTimeClock.stop()
            interactionCoordinator.tearDownPassivePath()
        }
        .task {
            updateProfileWorkloadMetadata()
        }
    }

    // MARK: - Preview Popover Coordination

    /// The presented popover lives in the row fan-out, so changing it re-renders the two rows
    /// involved instead of this body.
    private var activePopover: HoverPreviewPopoverState? {
        get { historyViewModel.rowLiveState.presentedPreview }
        nonmutating set { historyViewModel.rowLiveState.updatePresentedPreview(newValue) }
    }

    private var pendingPopover: HoverPreviewPopoverState? {
        get { presentation.pending }
        nonmutating set { presentation.pending = newValue }
    }

    private func updateProfileWorkloadMetadata() {
        guard ScrollPerformanceProfile.isEnabled else { return }
        let profile = ScrollPerformanceProfile.shared
        profile.setListWorkloadMetadata(
            loadedCount: historyViewModel.loadedCount,
            totalCount: historyViewModel.totalCount,
            canLoadMore: historyViewModel.canLoadMore
        )
        let snapshot = interactionCoordinator.passivePathSnapshot
        profile.recordPassivePathSnapshot(
            activeSlotCount: snapshot.activeRowCount,
            suppressedCandidateCount: snapshot.suppressedHoverCandidateCount
        )
    }

    private var scrollViewAttachHandler: ((NSScrollView) -> Void)? {
        guard ScrollPerformanceProfile.isEnabled else { return nil }
        return { scrollView in
            ScrollPerformanceProfile.shared.attachScrollView(scrollView)
        }
    }

    /// Both off-list holders of preview state apply the same snapshot: a retained row session and
    /// the pinned window must not disagree about whether an item is still there.
    @MainActor
    private func reconcileRetainedPreviewState() {
        guard !interactionSessionStore.retainedItemIDs.isEmpty || !pinnedPreviewController.retainedItemIDs.isEmpty else { return }
        let snapshot = historyViewModel.contentRevisionReconciliationSnapshot
        interactionSessionStore.reconcile(snapshot: snapshot)
        pinnedPreviewController.reconcile(snapshot: snapshot)
    }

    @MainActor
    private func detachSharedMarkdownWebViewIfAttached() {
        guard sharedMarkdownPreview.controller.webView.superview != nil else { return }
        sharedMarkdownPreview.controller.detachWebView()
        sharedMarkdownPreview.controller.webView.removeFromSuperview()
    }

    @MainActor
    private func dismissAnyPopover(except itemID: UUID) {
        if activePopover?.itemID == itemID {
            return
        }

        // AppKit normally delivers the source row's exit before the adjacent row's enter, but
        // defer one turn so the source can claim hover-transfer ownership even if that ordering
        // flips at a window/screen edge.
        let expectedActive = activePopover
        let expectedPending = pendingPopover
        DispatchQueue.main.async {
            guard activePopover == expectedActive, pendingPopover == expectedPending else { return }
            if let existing = activePopover,
               interactionCoordinator.hoverPreviewTransferOwnerID == existing.itemID {
                return
            }
            if let existing = activePopover {
                recordPopoverDismiss(itemID: existing.itemID)
            }
            pendingPopover = nil
            activePopover = nil
            detachSharedMarkdownWebViewIfAttached()
        }
    }

    @MainActor
    private func recordPopoverDismiss(itemID: UUID) {
        presentation.recordDismiss(itemID: itemID)
    }

    @MainActor
    private func schedulePopoverPresentation(_ next: HoverPreviewPopoverState, delaySeconds: CFTimeInterval) {
        pendingPopover = next
        if delaySeconds <= 0 {
            DispatchQueue.main.async {
                guard pendingPopover == next else { return }
                activePopover = next
                pendingPopover = nil
            }
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) {
            guard pendingPopover == next else { return }
            activePopover = next
            pendingPopover = nil
        }
    }

    @MainActor
    private func reopenDelaySeconds(for itemID: UUID) -> CFTimeInterval {
        presentation.reopenDelaySeconds(for: itemID)
    }

    /// Transfer only the current hover WebView. Other windows and the next hover have
    /// independent ownership, so delayed dismantling cannot steal another window's content.
    @MainActor
    private func pinPreview(
        item: ClipboardItemDTO,
        kind: HoverPreviewPopoverKind,
        model: HoverPreviewModel,
        revision: ClipboardItemContentRevision
    ) {
        if pinnedPreviewController.isPinned(itemID: item.id) {
            detachSharedMarkdownWebViewIfAttached()
            pendingPopover = nil
            activePopover = nil
            historyViewModel.closePanelHandler?()
            pinnedPreviewController.focus(itemID: item.id)
            return
        }
        let filePreview = kind == .file
            ? FilePreviewSupport.previewSummary(from: item.plainText, requireExists: false) : nil
        let controller = model.isMarkdown ? sharedMarkdownPreview.controller : nil
        guard let preview = PinnedPreview(
            item: item,
            revision: revision,
            kind: kind,
            filePreviewKind: filePreview?.kind,
            filePreviewPath: filePreview?.path,
            source: model,
            markdownWebViewController: controller
        ) else { return }
        detachSharedMarkdownWebViewIfAttached()
        if controller != nil { sharedMarkdownPreview.controller = MarkdownPreviewWebViewController() }
        pendingPopover = nil
        activePopover = nil
        pinnedPreviewController.pin(preview, settingsViewModel: settingsViewModel) {
            historyViewModel.closePanelHandler?()
        }
    }

    @MainActor
    private func presentPopover(itemID: UUID, kind: HoverPreviewPopoverKind) {
        let next = HoverPreviewPopoverState(itemID: itemID, kind: kind)
        if let existing = activePopover,
           existing.itemID != itemID,
           interactionCoordinator.hoverPreviewTransferOwnerID == existing.itemID {
            return
        }
        if activePopover == next {
            // SwiftUI's popover binding can occasionally get out-of-sync on macOS (popover dismissed by the system
            // without driving the `isPresented` binding back to `false`). In that case, re-hovering the same row
            // would be blocked by this equality check. Force a toggle to allow re-presenting the same popover.
            recordPopoverDismiss(itemID: itemID)
            detachSharedMarkdownWebViewIfAttached()
            activePopover = nil
            schedulePopoverPresentation(next, delaySeconds: reopenDelaySeconds(for: itemID))
            return
        }

        if activePopover != nil {
            // Close current popover first, then present the next one on the next run loop tick.
            // This avoids attempting to attach the same WKWebView to two view hierarchies in one update cycle.
            if let existing = activePopover {
                recordPopoverDismiss(itemID: existing.itemID)
            }
            detachSharedMarkdownWebViewIfAttached()
            activePopover = nil
            schedulePopoverPresentation(next, delaySeconds: reopenDelaySeconds(for: itemID))
            return
        }

        // If the shared web view is still attached (e.g. pre-measure view), detach it before presenting the popover.
        // Present on the next run loop tick to avoid transient "already has a superview" issues.
        if sharedMarkdownPreview.controller.webView.superview != nil {
            detachSharedMarkdownWebViewIfAttached()
            schedulePopoverPresentation(next, delaySeconds: reopenDelaySeconds(for: itemID))
            return
        }

        pendingPopover = nil
        let delay = reopenDelaySeconds(for: itemID)
        if delay > 0 {
            schedulePopoverPresentation(next, delaySeconds: delay)
            return
        }
        activePopover = next
    }

    @MainActor
    private func dismissPopoverIfActive(itemID: UUID) {
        if pendingPopover?.itemID == itemID {
            pendingPopover = nil
        }
        if activePopover?.itemID == itemID {
            recordPopoverDismiss(itemID: itemID)
            detachSharedMarkdownWebViewIfAttached()
            activePopover = nil
        }
    }

    @ViewBuilder
    private func tableContent(_ row: HistoryTableView.Row, context: HistoryRowContext) -> some View {
        switch row {
        case .pinnedHeader:
            PinnedSectionHeader()
        case .recentHeader:
            RecentSectionHeader()
        case .more:
            LoadMoreTriggerView()
                .onAppear { Task { await historyViewModel.loadMore() } }
        case .item(let id):
            if let item = historyViewModel.itemForDisplay(id: id) {
                HistoryLiveRow(item: item, context: context, fanout: historyViewModel.rowLiveState) { item, context, live in
                    historyRowContent(item: item, context: context, live: live)
                }
                .equatable()
                // A recycled host must never hand its task, selection or preview state to another ID.
                .id(id)
            }
        }
    }

    @ViewBuilder
    private func historyRowContent(
        item: ClipboardItemDTO,
        context: HistoryRowContext,
        live: HistoryRowLiveState
    ) -> some View {
        let isSelected = live.isSelected
        let isImagePreviewPresented = live.presentedPreview == .image
        let isTextPreviewPresented = live.presentedPreview == .text
        let isFilePreviewPresented = live.presentedPreview == .file
        let row = HistoryItemView(
            item: item,
            isSelected: isSelected,
            quickSlot: live.quickSlot,
            settings: context.settings,
            searchMatchContext: live.evidence,
            onSelect: { Task { await historyViewModel.select(item) } },
            onSelectOptimizedForCodex: { Task { await historyViewModel.selectOptimizedForCodex(item) } },
            onSendViaAirDrop: { Task { await historyViewModel.sendViaAirDrop(item) } },
            onOpenContainingFolder: { Task { await historyViewModel.openContainingFolder(item) } },
            onHoverSelect: { id in historyViewModel.acceptHoverSelection(id) },
            onTogglePin: { Task { await historyViewModel.togglePin(item) } },
            onDelete: { Task { await historyViewModel.delete(item) } },
            onUpdateNote: { note in
                await historyViewModel.updateNote(item, note: note)
            },
            onOptimizeImage: { await historyViewModel.optimizeImage(item) },
            getImageData: { try? await historyViewModel.getImageData(itemID: item.id) },
            markdownWebViewController: context.markdownWebViewController,
            interactionCoordinator: interactionCoordinator,
            interactionSessionStore: interactionSessionStore,
            isContentRevisionCurrent: { itemID, revision in
                historyViewModel.isContentRevisionCurrent(itemID: itemID, revision: revision)
            },
            isImagePreviewPresented: isImagePreviewPresented,
            isTextPreviewPresented: isTextPreviewPresented,
            isFilePreviewPresented: isFilePreviewPresented,
            requestPopover: { kind in
                guard let kind else {
                    dismissPopoverIfActive(itemID: item.id)
                    return
                }
                presentPopover(itemID: item.id, kind: kind)
            },
            requestPinPreview: { kind, model, revision in
                pinPreview(item: item, kind: kind, model: model, revision: revision)
            },
            dismissOtherPopovers: {
                dismissAnyPopover(except: item.id)
            }
        )
        .equatable()

        switch HistoryRowAccessibility.current {
        case .hidden:
            row.accessibilityHidden(true)
        case .automation:
            row.accessibilityIdentifier(HistoryRowAccessibility.itemIdentifier(item.id))
                .accessibilityValue(isSelected ? "selected" : "unselected")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
        case .standard:
            row.accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}

/// Holds the list's hover Markdown controller. Pinning a Markdown preview hands the current
/// controller (and its WebView) to the pinned window and installs a fresh one here; publishing
/// the replacement rebuilds the rows with it.
@MainActor
private final class SharedMarkdownPreviewSlot: ObservableObject {
    @Published var controller = MarkdownPreviewWebViewController()
}

/// The empty and first-load states over the always-mounted List. Only this leaf observes
/// `isLoading` and `hasActiveFilters`; it renders nothing while there are rows.
private struct HistoryListEmptyOverlay: View {
    @Environment(HistoryViewModel.self) private var historyViewModel

    let openSettings: (() -> Void)?

    var body: some View {
        if historyViewModel.loadedCount == 0 {
            if historyViewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .padding(.vertical, ScopySpacing.md)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                EmptyStateView(
                    hasFilters: historyViewModel.hasActiveFilters,
                    openSettings: openSettings
                )
            }
        }
    }
}

/// Header counts and the scroll flag update independently of the table's row hosts.
private struct PinnedSectionHeader: View {
    @Environment(HistoryViewModel.self) private var historyViewModel

    var body: some View {
        SectionHeader(
            title: String(localized: "Pinned"),
            count: historyViewModel.listStructure.pinnedCount,
            isCollapsible: true,
            isCollapsed: historyViewModel.isPinnedCollapsed,
            onToggle: { historyViewModel.isPinnedCollapsed.toggle() }
        )
    }
}

private struct RecentSectionHeader: View {
    @Environment(HistoryViewModel.self) private var historyViewModel

    var body: some View {
        SectionHeader(
            title: String(localized: "Recent"),
            count: historyViewModel.listStructure.recentCount,
            isScrolling: historyViewModel.isScrolling
        )
    }
}

private struct ScrollFrameSamplerView: View {
    var body: some View {
        if ScrollPerformanceProfile.isEnabled,
           !ScrollPerformanceProfile.shared.usesFixedDriverAnimationSampler {
            TimelineView(.animation) { context in
                Color.clear
                    .onChange(of: context.date) { _, newValue in
                        ScrollPerformanceProfile.shared.recordAnimationCallback(newValue)
                    }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Shared list state a row needs, captured once per list update instead of read per row.
struct HistoryRowContext: Equatable {
    let settings: SettingsDTO
    let markdownWebViewController: MarkdownPreviewWebViewController

    nonisolated static func == (lhs: HistoryRowContext, rhs: HistoryRowContext) -> Bool {
        lhs.settings == rhs.settings && lhs.markdownWebViewController === rhs.markdownWebViewController
    }
}

/// Selection, evidence and hover presentation remain local to this row. Compare the
/// inputs to the content closure so a replacement need not rebuild unchanged hosts.
private struct HistoryLiveRow<Content: View>: View, Equatable {
    @Environment(HistoryViewModel.self) private var historyViewModel

    let item: ClipboardItemDTO
    let context: HistoryRowContext
    let fanout: HistoryRowLiveStateFanout
    let content: (ClipboardItemDTO, HistoryRowContext, HistoryRowLiveState) -> Content
    @Environment(\.historyRowOccupancy) private var occupancy
    @State private var live: HistoryRowLiveState
    @State private var registrationToken: HistoryRowLiveStateFanout.RegistrationToken?

    init(
        item: ClipboardItemDTO,
        context: HistoryRowContext,
        fanout: HistoryRowLiveStateFanout,
        @ViewBuilder content: @escaping (ClipboardItemDTO, HistoryRowContext, HistoryRowLiveState) -> Content
    ) {
        self.item = item
        self.context = context
        self.fanout = fanout
        self.content = content
        _live = State(initialValue: fanout.state(for: item.id))
    }

    nonisolated static func == (lhs: HistoryLiveRow, rhs: HistoryLiveRow) -> Bool {
        lhs.item == rhs.item && lhs.context == rhs.context && lhs.fanout === rhs.fanout
    }

    var body: some View {
        // On appearance the fanout publishes the new selection. Start with
        // the last visible value so the same SwiftUI highlight animation runs.
        var displayed = live
        if registrationToken == nil, let previous = occupancy?.previousSelection {
            displayed.isSelected = previous
        }
        return content(item, context, displayed)
            .onAppear {
                let token: HistoryRowLiveStateFanout.RegistrationToken
                if let registrationToken {
                    token = registrationToken
                } else {
                    token = .init(itemID: item.id)
                    registrationToken = token
                }
                live = fanout.register(token) { state in
                    live = state
                }
                historyViewModel.rowDidAppear(itemID: item.id)
            }
            .onDisappear {
                if let registrationToken {
                    fanout.unregister(registrationToken)
                }
            }
    }
}

/// Hosts the list-level `onChange` observers so their observed properties belong to this leaf's
/// body instead of `HistoryListView.body`.
private struct HistoryListStateObservers: View {
    @Environment(HistoryViewModel.self) private var historyViewModel

    let onWorkloadChange: () -> Void
    let onContentRevisionReconciliation: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: historyViewModel.loadedCount) { _, _ in onWorkloadChange() }
            .onChange(of: historyViewModel.totalCount) { _, _ in onWorkloadChange() }
            .onChange(of: historyViewModel.canLoadMore) { _, _ in onWorkloadChange() }
            .onChange(of: historyViewModel.isLoading) { _, _ in onWorkloadChange() }
            .onChange(of: historyViewModel.contentRevisionReconciliationToken) { _, _ in
                onContentRevisionReconciliation()
            }
    }
}
