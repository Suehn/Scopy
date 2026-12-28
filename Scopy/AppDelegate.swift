import AppKit
import Carbon.HIToolbox
import CoreGraphics
import ScopyKit
import ScopyUISupport
import Sparkle
import SwiftUI

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    struct CodexPasteShortcut {
        static let virtualKey: CGKeyCode = 9
        static let flags: CGEventFlags = .maskControl
    }

    enum QuickSlotShortcut {
        /// ⌘1–9 by layout-independent key code (kVK_ANSI_1…9), not by character: on AZERTY the
        /// unshifted "1" key types "&".
        private static let slotsByKeyCode: [UInt16: Int] = [
            UInt16(kVK_ANSI_1): 1, UInt16(kVK_ANSI_2): 2, UInt16(kVK_ANSI_3): 3,
            UInt16(kVK_ANSI_4): 4, UInt16(kVK_ANSI_5): 5, UInt16(kVK_ANSI_6): 6,
            UInt16(kVK_ANSI_7): 7, UInt16(kVK_ANSI_8): 8, UInt16(kVK_ANSI_9): 9
        ]

        static func slot(forKeyCode keyCode: UInt16) -> Int? {
            slotsByKeyCode[keyCode]
        }
    }

    enum OptionDeleteShortcut {
        /// ⌥⌫ deletes the selected history item only when pressed in the history window and no
        /// text is being edited there: the search field and note editors keep word deletion.
        @MainActor
        static func deletesItem(eventWindow: NSWindow?, historyWindow: NSWindow?) -> Bool {
            guard let eventWindow, eventWindow === historyWindow else { return false }
            let responder = eventWindow.firstResponder
            return !(responder is NSText || responder is NSTextField)
        }
    }

    var panel: FloatingPanel?
    private var uiTestWindow: NSWindow?
    private(set) var hotKeyService: HotKeyService?
    private lazy var settingsWindowCoordinator = SettingsWindowCoordinator()
    private lazy var appState = AppState.shared
    private var appliedHotKey: (keyCode: UInt32, modifiers: UInt32)?
    private var hotKeyApplicationTask: Task<Bool, Never>?
    private var hotKeyRecordingSessionID: UUID?
    private let settingsStore: SettingsStore
    #if DEBUG
    private var registerHotKeyForTesting: ((UInt32, UInt32) -> Bool)?
    #endif
    /// Sparkle auto-update: checks the appcast daily, reminds the user when a new version
    /// exists, and installs + relaunches on confirmation. Disabled under `--uitesting`.
    private(set) var updaterController: SPUStandardUpdaterController?
    private var localEventMonitors: [Any] = []
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var pendingTerminationAttempt: UUID?
    /// Quit waits for a clean backend shutdown, but never longer than this: storage is
    /// crash-consistent, so a hung shutdown must not keep Scopy (or a logout or update relaunch) alive.
    private static let terminationDeadline: Duration = .seconds(5)

    private lazy var statusItem: NSStatusItem = {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Scopy")
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.target = self
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        return statusItem
    }()

    override init() {
        settingsStore = .shared
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ScrollPerformanceProfile.isEnabled {
            ScrollPerformanceProfile.shared.prepareForLaunch()
        }
        let isUITesting = ProcessInfo.processInfo.arguments.contains("--uitesting")

        if !isUITesting {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
        }

        let rootView = makeRootView(appState: appState)

        if isUITesting {
            uiTestWindow = makeUITestWindow(rootView: rootView)
        } else {
            panel = makeMainPanel(rootView: rootView)
        }

        _ = statusItem

        configureAppHandlers(appState: appState, isUITesting: isUITesting)

        ScrollCursorSetCoalescer.install()

        // Profiling harnesses drive the real panel with synthetic input; open it without a hotkey or status-item click.
        if !isUITesting, ProcessInfo.processInfo.environment["SCOPY_PROFILE_OPEN_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.panel?.toggle(positionMode: .statusBar)
            }
        }

        Task {
            await appState.start()
        }

        if isUITesting, ProcessInfo.processInfo.environment["SCOPY_UITEST_AUTO_EXPORT_MARKDOWN"] == "1" {
            Task { @MainActor in
                await self.runUITestAutoExportMarkdown()
            }
        }

        setupHotKeyRegistration()
        installLocalEventMonitors()
        installMemoryPressureHandler()
    }

    private func makeRootView(appState: AppState) -> some View {
        ContentView()
            .environment(appState)
            .environment(appState.historyViewModel)
            .environment(appState.settingsViewModel)
    }

    private func makeUITestWindow<V: View>(rootView: V) -> NSWindow {
        let window = makeHostingWindow(
            rootView: rootView,
            size: NSSize(width: ScopySize.Window.mainWidth, height: ScopySize.Window.mainHeight),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            title: "Scopy",
            level: .floating
        )
        return window
    }

    private func makeMainPanel<V: View>(rootView: V) -> FloatingPanel {
        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Int(ScopySize.Window.mainWidth), height: Int(ScopySize.Window.mainHeight)),
            statusBarButton: statusItem.button
        ) {
            rootView
        }
        panel.onOpen = { [weak self] in
            guard let self else { return }
            let mode = self.appState.historyViewModel.searchMode
            guard mode == .fuzzy || mode == .fuzzyPlus else { return }
            Task { [service = self.appState.service] in await service.prepareSearchSession() }
        }
        panel.onClose = { [weak self] in
            // Hover bitmaps are only useful while the panel is open; pinned windows keep their own.
            HoverPreviewImageCache.shared.removeAll()
            // The deletion is already committed; once the panel is gone there is no Undo to offer.
            guard let self else { return }
            Task { @MainActor in
                self.appState.historyViewModel.setQuickSlotHintsVisible(false)
                self.appState.historyViewModel.dismissUndoDeletion()
            }
        }
        return panel
    }

    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { Self.purgeFrontendCaches() }
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Frontend caches that rebuild on demand; dropped when the system reports memory pressure.
    static func purgeFrontendCaches() {
        HoverPreviewImageCache.shared.removeAll()
        MarkdownPreviewCache.shared.removeDocuments()
        ClipboardItemDisplayText.shared.clearCaches()
        HistoryItemPresentationCache.shared.clearCaches()
        ThumbnailCache.shared.removeImages()
        NotificationCenter.default.post(name: .scopyPurgeFrontendCaches, object: nil)
    }

    private func makeHostingWindow<V: View>(
        rootView: V,
        size: NSSize,
        styleMask: NSWindow.StyleMask,
        title: String,
        level: NSWindow.Level? = nil
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Int(size.width), height: Int(size.height)),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        if let level {
            window.level = level
        }
        window.center()
        window.contentView = NSHostingView(rootView: rootView)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return window
    }

    private func configureAppHandlers(appState: AppState, isUITesting: Bool) {
        appState.closePanelHandler = { [weak self] in
            if isUITesting {
                self?.uiTestWindow?.close()
            } else {
                self?.panel?.close()
            }
        }
        appState.pasteAfterCopyHandler = { [weak self] in
            self?.pasteIntoFrontmostAppAfterPanelCloses()
        }
        appState.openSettingsHandler = { [weak self] in
            self?.openSettings()
        }

        // Hotkey callbacks let SettingsView apply a recorded hotkey without knowing AppDelegate.
        appState.applyHotKeyHandler = { [weak self] keyCode, modifiers in
            await self?.applyHotKey(keyCode: keyCode, modifiers: modifiers) ?? false
        }
        appState.beginHotKeyRecordingHandler = { [weak self] in
            self?.beginHotKeyRecording()
        }
    }

    private func setupHotKeyRegistration() {
        // Registers the persisted global hotkey (default ⇧⌘C).
        hotKeyService = HotKeyService()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let settings = await settingsStore.load()
            _ = await applyHotKey(keyCode: settings.hotkeyKeyCode, modifiers: settings.hotkeyModifiers)
        }
    }

    /// ⌘ alone; ⇧⌘, ⌥⌘ and ⌃⌘ chords stay with the responder chain.
    private static func isPlainCommand(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.command) && flags.isDisjoint(with: [.shift, .option, .control])
    }

    /// Panel shortcuts live here rather than in SwiftUI so the first responder decides and the
    /// search field cannot consume them first.
    private func installLocalEventMonitors() {
        let keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let historyWindow = self.panel ?? self.uiTestWindow

            // ⌥⌫ deletes the selected item unless text is being edited, where it stays word deletion.
            if flags.contains(.option),
               !flags.contains(.command),
               !flags.contains(.control),
               !flags.contains(.shift),
               (event.keyCode == 51 || event.keyCode == 117),
               OptionDeleteShortcut.deletesItem(eventWindow: event.window, historyWindow: historyWindow),
               self.appState.historyViewModel.selectedID != nil {
                Task { @MainActor in
                    await self.appState.historyViewModel.deleteSelectedItem()
                }
                return nil
            }

            let isPlainCommand = Self.isPlainCommand(flags)

            // ⌘Z undoes the last deletion only while its undo window is open; the rest of the
            // time the key stays text undo for the search field and note editors.
            if isPlainCommand,
               event.keyCode == UInt16(kVK_ANSI_Z),
               event.window === historyWindow,
               self.appState.historyViewModel.undoableDeletionID != nil {
                Task { @MainActor in
                    await self.appState.historyViewModel.undoPendingDeletion()
                }
                return nil
            }

            // ⌘1–9 copies the n-th displayed row and closes the panel, like ⏎ on that row.
            if isPlainCommand,
               event.window === historyWindow,
               let slot = QuickSlotShortcut.slot(forKeyCode: event.keyCode) {
                Task { @MainActor in
                    await self.appState.historyViewModel.selectQuickSlot(slot)
                }
                return nil
            }

            if isPlainCommand, event.charactersIgnoringModifiers == "," {
                self.openSettings()
                return nil
            }
            return event
        }

        // The ⌘n row hints follow the modifier state itself, not a key press.
        let flagsChangedMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            self.appState.historyViewModel.setQuickSlotHintsVisible(
                Self.isPlainCommand(flags) && self.panel?.isPresented == true
            )
            return event
        }

        localEventMonitors = [keyDownMonitor, flagsChangedMonitor].compactMap { $0 }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Deletions are committed in SQLite when they happen, so Quit has nothing to flush and never
    /// vetoes: it stops the backend cleanly, bounded by `terminationDeadline`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard pendingTerminationAttempt == nil else { return .terminateLater }
        let attempt = UUID()
        pendingTerminationAttempt = attempt
        Task { @MainActor in
            await appState.stop()
            replyToTermination(sender, attempt: attempt)
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.terminationDeadline)
            replyToTermination(sender, attempt: attempt)
        }
        return .terminateLater
    }

    /// Answers one termination attempt exactly once, whichever of shutdown or the deadline comes first.
    private func replyToTermination(_ sender: NSApplication, attempt: UUID) {
        guard pendingTerminationAttempt == attempt else { return }
        pendingTerminationAttempt = nil
        sender.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyService?.unregister()
        localEventMonitors.forEach(NSEvent.removeMonitor)
        localEventMonitors.removeAll()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
    }

    @objc func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showStatusMenu()
            return
        }
        // A status-item click opens the panel below the menu bar.
        if let panel {
            panel.toggle(positionMode: .statusBar)
        } else if let uiTestWindow {
            if uiTestWindow.isVisible {
                uiTestWindow.close()
            } else {
                uiTestWindow.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    /// Right-click menu of the status item. Assigning the menu only for this click keeps the
    /// left click toggling the panel.
    private func showStatusMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Open Scopy"), action: #selector(openPanelFromStatusMenu), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettingsFromStatusMenu), keyEquivalent: ",")
            .target = self
        if let updaterController {
            menu.addItem(
                withTitle: String(localized: "Check for Updates…"),
                action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                keyEquivalent: ""
            ).target = updaterController
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Quit Scopy"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openPanelFromStatusMenu() {
        if let panel {
            if !panel.isPresented {
                panel.open(positionMode: .statusBar)
            }
        } else {
            togglePanel()
        }
    }

    @objc private func openSettingsFromStatusMenu() {
        openSettings()
    }

    func togglePanelAtMousePosition() {
        // A hotkey press opens the panel at the mouse pointer.
        if let panel {
            if !panel.isPresented,
               panel.wasClosedLongerThan(PanelReopenSearchResetPolicy.staleIntervalSeconds) {
                appState.historyViewModel.resetForStalePanelReopen()
            }
            panel.toggle(positionMode: .mousePosition)
        } else {
            togglePanel()
        }
    }

    private func pasteIntoFrontmostAppAfterPanelCloses() {
        let targetApplication = NSWorkspace.shared.frontmostApplication

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if let targetApplication, targetApplication.bundleIdentifier != Bundle.main.bundleIdentifier {
                targetApplication.activate(options: [])
            }

            let source = CGEventSource(stateID: .hidSystemState)
            let keyDown = CGEvent(
                keyboardEventSource: source,
                virtualKey: CodexPasteShortcut.virtualKey,
                keyDown: true
            )
            let keyUp = CGEvent(
                keyboardEventSource: source,
                virtualKey: CodexPasteShortcut.virtualKey,
                keyDown: false
            )
            keyDown?.flags = CodexPasteShortcut.flags
            keyUp?.flags = CodexPasteShortcut.flags
            keyDown?.post(tap: .cghidEventTap)
            keyUp?.post(tap: .cghidEventTap)
        }
    }

    // MARK: - UI Testing

    @MainActor
    private func runUITestAutoExportMarkdown() async {
        let errorPath = ProcessInfo.processInfo.environment["SCOPY_EXPORT_ERROR_DUMP_PATH"] ?? ""

        guard let markdownPath = ProcessInfo.processInfo.environment["SCOPY_UITEST_AUTO_EXPORT_MARKDOWN_PATH"],
              !markdownPath.isEmpty,
              let markdown = try? String(contentsOfFile: markdownPath, encoding: .utf8),
              !markdown.isEmpty else { return }
        let settings = await uiTestMarkdownExportSettings()
        let result = await HistoryItemMarkdownExportController.exportMarkdownToClipboard(
            markdownSource: markdown,
            settings: settings
        )
        if case .failure(let error) = result, !errorPath.isEmpty {
            try? Data(String(describing: error).utf8).write(to: URL(fileURLWithPath: errorPath), options: [.atomic])
        }
    }

    private func uiTestMarkdownExportSettings() async -> SettingsDTO {
        var settings = await settingsStore.load()
        let env = ProcessInfo.processInfo.environment
        if env["SCOPY_UITEST_FORCE_PNGQUANT_MARKDOWN_EXPORT"] == "0" {
            settings.pngquantMarkdownExportEnabled = false
        } else if env["SCOPY_UITEST_FORCE_PNGQUANT_MARKDOWN_EXPORT"] != nil {
            settings.pngquantMarkdownExportEnabled = true
        }
        return settings
    }

    // MARK: - Hotkey Settings

    /// Each application finishes registration and persistence before the next begins. Recording
    /// and settings events share this path; callers receive the registration result directly.
    func applyHotKey(keyCode: UInt32, modifiers: UInt32, recordingSessionID: UUID? = nil) async -> Bool {
        let previous = hotKeyApplicationTask
        let task = Task { @MainActor in
            _ = await previous?.value
            if let recordingSessionID {
                guard hotKeyRecordingSessionID == recordingSessionID else { return false }
                hotKeyRecordingSessionID = nil
            } else if hotKeyRecordingSessionID != nil {
                // Settings can change during recording, but the global key must remain suspended.
                // Cancellation reads the latest committed settings before restoring registration.
                return false
            }
            return await registerAndPersistHotKey(keyCode: keyCode, modifiers: modifiers)
        }
        hotKeyApplicationTask = task
        return await task.value
    }

    private func beginHotKeyRecording() -> HotKeyRecordingSession {
        let sessionID = UUID()
        hotKeyRecordingSessionID = sessionID
        hotKeyService?.unregister()
        return HotKeyRecordingSession(id: sessionID) { [weak self] completion in
            guard let self else { return false }
            switch completion {
            case .cancel:
                let settings = await settingsStore.load()
                return await applyHotKey(
                    keyCode: settings.hotkeyKeyCode,
                    modifiers: settings.hotkeyModifiers,
                    recordingSessionID: sessionID
                )
            case .shortcut(let keyCode, let modifiers):
                return await applyHotKey(keyCode: keyCode, modifiers: modifiers, recordingSessionID: sessionID)
            }
        }
    }

    private func registerAndPersistHotKey(keyCode: UInt32, modifiers: UInt32) async -> Bool {
        let requested = (keyCode: keyCode, modifiers: modifiers)

        if hotKeyService?.isRegistered == true,
           let applied = appliedHotKey,
           applied.keyCode == requested.keyCode,
           applied.modifiers == requested.modifiers {
            return true
        }

        let previousHotKey = appliedHotKey
        guard registerHotKey(keyCode: keyCode, modifiers: modifiers) else {
            ScopyLog.hotkey.error(
                "Failed to register global hotkey, reverting. keyCode=\(keyCode, privacy: .public), modifiers=0x\(String(modifiers, radix: 16), privacy: .public)"
            )

            let fallback = previousHotKey ?? (SettingsDTO.default.hotkeyKeyCode, SettingsDTO.default.hotkeyModifiers)
            if registerHotKey(keyCode: fallback.0, modifiers: fallback.1) {
                appliedHotKey = (fallback.0, fallback.1)
                await settingsStore.updateHotkey(keyCode: fallback.0, modifiers: fallback.1)
            } else {
                appliedHotKey = nil
            }
            return false
        }

        appliedHotKey = requested
        await settingsStore.updateHotkey(keyCode: requested.keyCode, modifiers: requested.modifiers)
        return true
    }

    private func registerHotKey(keyCode: UInt32, modifiers: UInt32) -> Bool {
        #if DEBUG
        if let registerHotKeyForTesting {
            return registerHotKeyForTesting(keyCode, modifiers)
        }
        #endif
        let service = hotKeyService ?? HotKeyService()
        hotKeyService = service
        return service.updateHotKey(keyCode: keyCode, modifiers: modifiers) { [weak self] in
            self?.togglePanelAtMousePosition()
        }
    }

    #if DEBUG
    private init(settingsStore: SettingsStore, registerHotKey: @escaping (UInt32, UInt32) -> Bool) {
        self.settingsStore = settingsStore
        registerHotKeyForTesting = registerHotKey
        super.init()
    }

    static func forTesting(
        settingsStore: SettingsStore,
        registerHotKey: @escaping (UInt32, UInt32) -> Bool
    ) -> AppDelegate {
        AppDelegate(settingsStore: settingsStore, registerHotKey: registerHotKey)
    }

    func beginHotKeyRecordingForTesting() -> HotKeyRecordingSession {
        beginHotKeyRecording()
    }
    #endif

    // MARK: - Settings Window

    /// Opens the settings window, or brings the existing one to the front.
    @MainActor
    func openSettings() {
        settingsWindowCoordinator.show(
            appState: appState,
            checkForUpdates: updaterController.map { updaterController in
                { updaterController.checkForUpdates(nil) }
            }
        )
    }
}
