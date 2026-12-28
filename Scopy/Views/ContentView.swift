import AppKit
import SwiftUI
import ScopyKit

/// The panel content: header, history list and footer.
struct ContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(HistoryViewModel.self) private var historyViewModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var appState = appState
        @Bindable var historyViewModel = historyViewModel

        ZStack {
            VisualEffectView()
                .ignoresSafeArea()

            switch appState.startupPhase {
            case .idle, .starting:
                StartupLoadingView()
            case .running:
                mainContent
            case .startupFailed(let failure):
                StartupFailureView(
                    failure: failure,
                    onRetry: {
                        Task { await appState.start() }
                    },
                    onCopyDiagnostics: {
                        appState.copyStartupDiagnostics(to: .general)
                    },
                    openSettings: appState.openSettingsHandler
                )
            }
        }
        .onKeyPress { keyPress in
            handleKeyPress(keyPress)
        }
        .alert("Clear All History", isPresented: $appState.isClearConfirmationPresented) {
            Button("Cancel", role: .cancel) { }
            Button("Clear All", role: .destructive) {
                Task { await historyViewModel.clearAll() }
            }
        } message: {
            Text("This will permanently delete every item that is not pinned. Pinned items are kept. This action cannot be undone.")
        }
        .alert("Copied, but Not Pasted", isPresented: $historyViewModel.isPastePermissionAlertPresented) {
            Button("Open System Settings") {
                appState.closePanelHandler?()
                NSWorkspace.shared.open(Self.accessibilitySettingsURL)
            }
            Button("OK", role: .cancel) { appState.closePanelHandler?() }
        } message: {
            Text("The image is on the clipboard, so you can paste it yourself. To let Scopy paste for you, turn it on in System Settings > Privacy & Security > Accessibility. If it is already on, remove it from that list and add it again: macOS drops the permission when Scopy is updated.")
        }
    }

    private var mainContent: some View {
        @Bindable var bindableHistory = historyViewModel

        return VStack(alignment: .leading, spacing: 0) {
            HeaderView(
                searchQuery: $bindableHistory.searchQuery,
                searchFocused: $searchFocused
            )
            .padding(.horizontal, ScopySpacing.md)
            .padding(.top, ScopySpacing.md)
            .padding(.bottom, ScopySpacing.sm)

            HistoryListView(
                searchFocused: $searchFocused,
                openSettings: appState.openSettingsHandler
            )

            FooterView(openSettings: appState.openSettingsHandler)
        }
        // The panel can open before the content is ready, and keeps its views while closed.
        .onAppear { searchFocused = true }
        .onChange(of: appState.searchFocusRequest) { searchFocused = true }
    }

    private static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    private static let keypadEnter = KeyEquivalent("\u{3}")

    private func handleKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        // ⌥⌫ and ⌘⌫ are handled by AppDelegate's key monitor, which knows the first responder.
        switch keyPress.key {
        case .downArrow:
            historyViewModel.highlightNext()
            return .handled
        case .upArrow:
            historyViewModel.highlightPrevious()
            return .handled
        case .return, Self.keypadEnter:
            Task { await historyViewModel.selectCurrent() }
            return .handled
        case .escape:
            if !historyViewModel.searchQuery.isEmpty {
                historyViewModel.searchQuery = ""
            } else {
                appState.closePanelHandler?()
            }
            return .handled
        default:
            return .ignored
        }
    }
}

private struct StartupLoadingView: View {
    var body: some View {
        VStack(spacing: ScopySpacing.md) {
            ProgressView()
                .controlSize(.regular)
            Text("Starting Scopy…")
                .font(ScopyTypography.title)
            Text("Initializing clipboard service and loading recent history")
                .font(ScopyTypography.caption)
                .foregroundStyle(ScopyColors.mutedText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(ScopySpacing.xl)
    }
}

private struct StartupFailureView: View {
    let failure: StartupFailure
    let onRetry: () -> Void
    let onCopyDiagnostics: () -> Void
    let openSettings: (() -> Void)?

    var body: some View {
        VStack(spacing: ScopySpacing.md) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: ScopySize.Icon.empty))
                .foregroundStyle(.yellow)

            VStack(spacing: ScopySpacing.xs) {
                Text("Failed to start Scopy")
                    .font(ScopyTypography.title)
                Text("Clipboard history is unavailable until the startup issue is resolved.")
                    .font(ScopyTypography.caption)
                    .foregroundStyle(ScopyColors.mutedText)
                    .multilineTextAlignment(.center)
            }

            Text(failure.message)
                .font(ScopyTypography.caption)
                .foregroundStyle(ScopyColors.tertiaryText)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(.horizontal, ScopySpacing.xl)

            HStack(spacing: ScopySpacing.sm) {
                Button("Retry", action: onRetry)
                    .buttonStyle(.borderedProminent)

                Button("Copy Diagnostics", action: onCopyDiagnostics)
                    .buttonStyle(.bordered)

                if let openSettings {
                    Button("Open Settings", action: openSettings)
                        .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(ScopySpacing.xl)
    }
}

// MARK: - Visual Effect View

struct VisualEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

#Preview {
    ContentView()
        .environment(AppState.shared)
        .environment(AppState.shared.historyViewModel)
        .environment(AppState.shared.settingsViewModel)
        .frame(width: ScopySize.Window.mainWidth, height: ScopySize.Window.mainHeight)
}
