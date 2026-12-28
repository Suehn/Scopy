import Foundation
import Carbon.HIToolbox
import AppKit

@MainActor
final class HotKeyRecorder: ObservableObject {
    @Published private var session: HotKeyRecordingSession?
    @Published private(set) var isApplying = false

    var isRecording: Bool { session != nil }
    var beginRecording: (@MainActor () -> HotKeyRecordingSession?)?
    var onApplied: (@MainActor (Bool) async -> Void)?

    private var eventMonitor: Any?
    private var focusObserver: NSObjectProtocol?

    func startRecording() {
        guard !isRecording, !isApplying, let session = beginRecording?() else { return }
        self.session = session
        let sessionID = session.id

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            handleKeyEvent(event, sessionID: sessionID)
            return nil
        }

        // Keys pressed in another window or app are not meant for the recorder, and the current
        // shortcut stays unregistered while it records.
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
    }

    func stopRecording() {
        guard let session = endRecording() else { return }
        Task { @MainActor in
            _ = await session.finish(.cancel)
        }
    }

    private func endRecording() -> HotKeyRecordingSession? {
        guard let session else { return nil }
        self.session = nil
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        if let focusObserver {
            NotificationCenter.default.removeObserver(focusObserver)
        }
        eventMonitor = nil
        focusObserver = nil

        return session
    }

    private func handleKeyEvent(_ event: NSEvent, sessionID: UUID) {
        guard session?.id == sessionID else { return }

        if event.type == .keyDown, event.keyCode == 53 { // Esc
            stopRecording()
            return
        }

        if event.type == .keyDown {
            let keyCode = UInt32(event.keyCode)
            let modifiers = carbonModifiers(from: event.modifierFlags)

            guard Self.isAcceptableShortcut(keyCode: keyCode, modifiers: modifiers) else {
                return
            }

            guard let session = endRecording() else { return }
            isApplying = true
            Task { @MainActor [weak self] in
                let applied = await session.finish(.shortcut(keyCode: keyCode, modifiers: modifiers))
                guard let self else { return }
                await onApplied?(applied)
                isApplying = false
            }
        }
    }

    nonisolated private static let functionKeyCodes: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    /// A global shortcut needs a modifier. Shift alone would capture ordinary typing (⇧A is just "A"), so it must
    /// be combined with ⌘, ⌃ or ⌥, except on function keys, which produce no text.
    nonisolated static func isAcceptableShortcut(keyCode: UInt32, modifiers: UInt32) -> Bool {
        guard modifiers != 0 else { return false }
        let commandControlOption = UInt32(cmdKey) | UInt32(controlKey) | UInt32(optionKey)
        return modifiers & commandControlOption != 0 || functionKeyCodes.contains(Int(keyCode))
    }

    private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        return modifiers
    }
}
