import AppKit
import SwiftUI

/// Where the panel opens.
enum PanelPositionMode {
    case statusBar
    case mousePosition
}

enum PanelReopenSearchResetPolicy {
    static let staleIntervalSeconds: TimeInterval = 180
}

/// What losing key focus does to the history panel.
///
/// "Focus left the panel" normally means the user is done with it. Focus that moved to a pinned
/// preview, or to a window attached to the panel (the note editor, a hover preview, a
/// confirmation), has not left it.
///
/// A click names the window that takes focus, so it decides at once: AppKit installs the new key
/// window only after `resignKey` returns, and waiting for it would reorder the close against the
/// status-item toggle, which reads `isPresented`. A window that takes focus without a click (the
/// note editor opening from a menu, a confirmation) is known only a turn later; that wait happens
/// only while such a window is attached.
enum FloatingPanelDismissPolicy {
    enum Decision {
        case close
        case keepOpen
        case awaitNewKeyWindow
    }

    static func decision(
        eventType: NSEvent.EventType?,
        eventWindow: NSWindow?,
        hasAttachedWindow: Bool,
        isOwnWindow: (NSWindow) -> Bool
    ) -> Decision {
        switch eventType {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if let eventWindow { return isOwnWindow(eventWindow) ? .keepOpen : .close }
        default:
            break
        }
        return hasAttachedWindow ? .awaitNewKeyWindow : .close
    }
}

/// The floating history panel (modelled on Maccy's FloatingPanel).
class FloatingPanel: NSPanel, NSWindowDelegate {
    var isPresented: Bool = false
    var statusBarButton: NSStatusBarButton?
    private(set) var lastClosedAt: Date?
    private weak var focusedAttachedWindow: NSWindow?
    var onOpen: (() -> Void)?
    /// Runs after every close, whatever triggered it (toggle, copy, focus loss).
    var onClose: (() -> Void)?

    init<Content: View>(
        contentRect: NSRect,
        statusBarButton: NSStatusBarButton? = nil,
        @ViewBuilder view: () -> Content
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .titled, .resizable, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.statusBarButton = statusBarButton
        delegate = self
        // Remembers the size the user resized to; the origin is recomputed on every open.
        setFrameAutosaveName("ScopyHistoryPanel")

        animationBehavior = .none
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.auxiliary, .stationary, .moveToActiveSpace, .fullScreenAuxiliary]
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        titlebarSeparatorStyle = .none

        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        contentView = NSHostingView(
            rootView: view()
                .ignoresSafeArea()
        )
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(attachedWindowDidBecomeKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(attachedWindowDidResignKey(_:)), name: NSWindow.didResignKeyNotification, object: nil)
    }

    /// While an input method is composing, every key belongs to it: Return, the arrows, Esc and Tab
    /// pick, cancel or commit candidates. SwiftUI's `onKeyPress` runs before the text view sees the
    /// event, so the editor gets it directly.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let editor = firstResponder as? NSTextView, editor.hasMarkedText() {
            editor.keyDown(with: event)
            return
        }
        super.sendEvent(event)
    }

    // Rebuilding the full-window drag region for every recycled row is expensive.
    // Let controls handle the click first, then hand unclaimed background clicks
    // to AppKit. Keep the native title bar, resize handles and multi-click behavior.
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1, isMovable, let content = contentView,
              let parent = content.superview,
              let hit = content.hitTest(parent.convert(event.locationInWindow, from: nil)) else {
            super.mouseDown(with: event)
            return
        }
        var candidate: NSView? = hit
        while let view = candidate {
            guard view.mouseDownCanMoveWindow else {
                super.mouseDown(with: event)
                return
            }
            candidate = view.superview
        }
        performDrag(with: event)
    }

    func toggle(positionMode: PanelPositionMode = .statusBar) {
        if isPresented {
            close()
        } else {
            open(positionMode: positionMode)
        }
    }

    func open(positionMode: PanelPositionMode = .statusBar) {
        // A size remembered on a larger display must still fit the display it opens on.
        if let visibleFrame = targetScreen()?.visibleFrame {
            let fitted = NSSize(
                width: min(frame.width, visibleFrame.width),
                height: min(frame.height, visibleFrame.height)
            )
            if fitted != frame.size {
                setFrame(NSRect(origin: frame.origin, size: fitted), display: false)
            }
        }

        var origin: NSPoint

        switch positionMode {
        case .statusBar:
            origin = calculateStatusBarPosition()
        case .mousePosition:
            origin = calculateMousePosition()
        }

        origin = constrainToScreen(origin: origin)

        setFrameOrigin(origin)
        orderFrontRegardless()
        makeKey()
        isPresented = true
        lastClosedAt = nil
        statusBarButton?.isHighlighted = true
        onOpen?()
    }

    func wasClosedLongerThan(_ interval: TimeInterval, now: Date = Date()) -> Bool {
        guard let lastClosedAt else { return false }
        return now.timeIntervalSince(lastClosedAt) > interval
    }

    // MARK: - Position Calculation

    /// Below the status-item button.
    private func calculateStatusBarPosition() -> NSPoint {
        guard let button = statusBarButton, let buttonWindow = button.window else {
            return calculateFallbackPosition()
        }

        let buttonRect = button.convert(button.bounds, to: nil)
        let screenRect = buttonWindow.convertToScreen(buttonRect)

        return NSPoint(
            x: screenRect.midX - frame.width / 2,
            y: screenRect.minY - frame.height - 4
        )
    }

    /// Next to the mouse pointer.
    private func calculateMousePosition() -> NSPoint {
        let mouseLocation = NSEvent.mouseLocation
        let offset: CGFloat = 8

        // The top-left corner sits below and right of the pointer so the panel does not cover it.
        return NSPoint(
            x: mouseLocation.x + offset,
            y: mouseLocation.y - frame.height - offset
        )
    }

    /// Keeps the panel inside the screen's visible frame.
    /// The screen under the pointer, where the panel opens.
    private func targetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func constrainToScreen(origin: NSPoint) -> NSPoint {
        guard let screen = targetScreen() else {
            return origin
        }

        let screenFrame = screen.visibleFrame
        var constrainedOrigin = origin

        if constrainedOrigin.x + frame.width > screenFrame.maxX {
            constrainedOrigin.x = screenFrame.maxX - frame.width
        }
        if constrainedOrigin.x < screenFrame.minX {
            constrainedOrigin.x = screenFrame.minX
        }

        if constrainedOrigin.y < screenFrame.minY {
            constrainedOrigin.y = screenFrame.minY
        }
        if constrainedOrigin.y + frame.height > screenFrame.maxY {
            constrainedOrigin.y = screenFrame.maxY - frame.height
        }

        return constrainedOrigin
    }

    /// Fallback: the center of the main screen.
    private func calculateFallbackPosition() -> NSPoint {
        guard let screen = NSScreen.main else {
            return NSPoint(x: 100, y: 100)
        }
        let screenFrame = screen.visibleFrame
        return NSPoint(
            x: screenFrame.midX - frame.width / 2,
            y: screenFrame.midY - frame.height / 2
        )
    }

    override func close() {
        super.close()
        isPresented = false
        lastClosedAt = Date()
        statusBarButton?.isHighlighted = false
        onClose?()
    }

    // MARK: - Focus Loss

    override func resignKey() {
        super.resignKey()
        focusDidLeave(self, event: NSApp.currentEvent)
    }

    // Once an attached window holds focus the panel no longer hears about it leaving Scopy. A
    // closing popover may already be detached when it reports the loss, so remember it.
    @objc private func attachedWindowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isAttached(window) else { return }
        focusedAttachedWindow = window
    }

    @objc private func attachedWindowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === focusedAttachedWindow else { return }
        focusedAttachedWindow = nil
        focusDidLeave(window, event: NSApp.currentEvent)
    }

    private func focusDidLeave(_ window: NSWindow, event: NSEvent?) {
        guard isPresented else { return }
        let decision = FloatingPanelDismissPolicy.decision(
            eventType: event?.type,
            eventWindow: event?.window,
            hasAttachedWindow: window !== self || attachedWindows.contains { $0.isVisible && $0.canBecomeKey },
            isOwnWindow: { $0 === self || $0 is PinnedPreviewPanel || self.isAttached($0) }
        )
        switch decision {
        case .keepOpen:
            break
        case .close:
            close()
        case .awaitNewKeyWindow:
            // Its own Cancel, Save or Esc closes an attached window: focus comes back to the panel.
            let endedByUser = window !== self && event?.window === window
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPresented, !self.isKeyWindow,
                      !self.attachedWindows.contains(where: { $0.isKeyWindow }) else { return }
                if endedByUser, !window.isVisible {
                    self.makeKey()
                } else {
                    self.close()
                }
            }
        }
    }

    /// Popovers and sheets on the panel, and on each other.
    private var attachedWindows: [NSWindow] {
        func attached(to window: NSWindow) -> [NSWindow] {
            ((window.childWindows ?? []) + window.sheets).flatMap { [$0] + attached(to: $0) }
        }
        return attached(to: self)
    }

    private func isAttached(_ window: NSWindow) -> Bool {
        attachedWindows.contains { $0 === window }
    }

    /// Whether a note is being edited in a popover, which must keep the keyboard.
    var isEditingTextInAttachedWindow: Bool {
        attachedWindows.contains { $0.isVisible && ($0.firstResponder as? NSTextView)?.isEditable == true }
    }

    override var canBecomeKey: Bool {
        return true
    }
}
