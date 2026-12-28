import AppKit
import Foundation
import Observation

@Observable
@MainActor
final class HistoryItemPreviewCoordinator {
    var isHovering = false
    var isPopoverHovering = false
    var isResizing = false
    private(set) var imagePopoverToken = UUID()
    private(set) var textPopoverToken = UUID()
    private(set) var filePopoverToken = UUID()

    @ObservationIgnored var hoverDebounceTask: Task<Void, Never>?
    @ObservationIgnored var hoverPreviewTask: Task<Void, Never>?
    @ObservationIgnored var hoverMarkdownTask: Task<Void, Never>?
    @ObservationIgnored var hoverExitTask: Task<Void, Never>?
    @ObservationIgnored private let hoverIntentController: HoverPreviewIntentController
    @ObservationIgnored private var popoverScreenFrame: CGRect?
    /// Whether this row's popover was asked for and has not been dismissed since.
    @ObservationIgnored private(set) var isPopoverOpen = false

    init(hoverIntentController: HoverPreviewIntentController? = nil) {
        self.hoverIntentController = hoverIntentController ?? HoverPreviewIntentController()
    }

    var hasActiveHoverWork: Bool {
        hoverPreviewTask != nil || hoverMarkdownTask != nil || hoverDebounceTask != nil ||
            hoverExitTask != nil || hoverIntentController.isActive
    }

    /// Whether a result that arrives now still has a preview to land in. Before the popover opens
    /// that takes the pointer on the row; an open popover keeps receiving while the pointer is
    /// inside it or on its way there, until it is dismissed.
    var acceptsPreviewResults: Bool { isHovering || isPopoverOpen }

    func popoverDidOpen() {
        isPopoverOpen = true
    }

    func popoverDidClose() {
        isPopoverOpen = false
    }

    func presentPreview(_ kind: HoverPreviewPopoverKind) {
        cancelHoverExitTask()
        popoverScreenFrame = nil
        isPopoverOpen = false
        refreshPopoverToken(for: kind)
        cancelPreviewTasks()
    }

    func dismissPreview(
        hidePopovers: Bool,
        requestPopover: (HoverPreviewPopoverKind?) -> Void,
        resetPreviewModel: () -> Void
    ) {
        cancelHoverExitTask()
        cancelPreviewTasks()
        if hidePopovers {
            requestPopover(nil)
        }
        invalidatePreviewTokens()
        resetPreviewModel()
    }

    func containsPopoverPointer() -> Bool {
        popoverScreenFrame?.contains(NSEvent.mouseLocation) ?? false
    }

    func handlePopoverHover(
        _ hovering: Bool,
        isRowHovering: Bool,
        cancelHoverExit: () -> Void,
        scheduleHoverExit: () -> Void
    ) {
        guard !isResizing || hovering else { return }
        isPopoverHovering = hovering
        if hovering {
            cancelHoverExit()
        } else if !isRowHovering {
            scheduleHoverExit()
        }
    }

    func handleSystemDismiss(
        for kind: HoverPreviewPopoverKind,
        token: UUID,
        isRowHovering: @escaping @MainActor () -> Bool,
        resetPreviewState: @escaping @MainActor () -> Void
    ) {
        guard popoverToken(for: kind) == token else { return }
        cancelHoverExitTask()
        popoverScreenFrame = nil
        isPopoverOpen = false
        isPopoverHovering = false
        isResizing = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.popoverToken(for: kind) == token else { return }
            if !isRowHovering() {
                resetPreviewState()
            }
        }
    }

    func isCurrentPopoverToken(_ token: UUID, for kind: HoverPreviewPopoverKind) -> Bool {
        popoverToken(for: kind) == token
    }

    func refreshPopoverToken(for kind: HoverPreviewPopoverKind) {
        switch kind {
        case .image:
            imagePopoverToken = UUID()
        case .text:
            textPopoverToken = UUID()
        case .file:
            filePopoverToken = UUID()
        }
    }

    func updatePopoverScreenFrame(
        _ frame: CGRect?,
        for kind: HoverPreviewPopoverKind,
        token: UUID
    ) {
        guard popoverToken(for: kind) == token else { return }
        popoverScreenFrame = frame
    }

    func startRowExitIntent(
        from exitPoint: CGPoint,
        onDismiss: @escaping @MainActor () -> Void,
        onFinish: @escaping @MainActor () -> Void
    ) {
        hoverIntentController.start(
            exitPoint: exitPoint,
            targetFrame: { [weak self] in self?.popoverScreenFrame },
            shouldKeepAlive: { [weak self] in
                guard let self else { return false }
                return self.isHovering || self.isPopoverHovering
            },
            onDismiss: onDismiss,
            onFinish: onFinish
        )
    }

    var isHoverIntentActive: Bool {
        hoverIntentController.isActive
    }

    var currentPopoverScreenFrame: CGRect? {
        popoverScreenFrame
    }

    func cancelPreviewTasks() {
        hoverPreviewTask?.cancel()
        hoverPreviewTask = nil
        hoverMarkdownTask?.cancel()
        hoverMarkdownTask = nil
    }

    func cancelHoverDebounceTask() {
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
    }

    func cancelHoverExitTask() {
        hoverExitTask?.cancel()
        hoverExitTask = nil
        hoverIntentController.cancel()
    }

    func cancelHoverTasks() {
        cancelHoverDebounceTask()
        cancelHoverExitTask()
    }

    func invalidatePreviewTokens() {
        cancelHoverExitTask()
        imagePopoverToken = UUID()
        textPopoverToken = UUID()
        filePopoverToken = UUID()
        popoverScreenFrame = nil
        isPopoverOpen = false
        isPopoverHovering = false
        isResizing = false
    }

    private func popoverToken(for kind: HoverPreviewPopoverKind) -> UUID {
        switch kind {
        case .image:
            imagePopoverToken
        case .text:
            textPopoverToken
        case .file:
            filePopoverToken
        }
    }
}
