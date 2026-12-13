import SwiftUI
import ScopyKit

struct SettingsView: View {
    @Environment(SettingsViewModel.self) private var settingsViewModel

    @State private var selection: SettingsPage? = .general
    @State private var sidebarSearchText = ""
    @State private var tempSettings: SettingsDTO?
    @State private var baselineSettings: SettingsDTO?
    @State private var isSaving = false
    @State private var saveErrorMessage: String?
    @State private var savedHint: String?
    @State private var launchAtLoginBaseline = false
    @State private var launchAtLogin = false
    @State private var launchAtLoginRequiresApproval = false

    @State private var storageStats: StorageStatsDTO?
    @State private var isLoadingStats = false
    @State private var statsTask: Task<Void, Never>?

    let beginHotKeyRecordingHandler: (@MainActor () -> HotKeyRecordingSession?)?
    let checkForUpdates: (() -> Void)?
    var onDismiss: (() -> Void)?

    init(
        beginHotKeyRecordingHandler: (@MainActor () -> HotKeyRecordingSession?)? = nil,
        checkForUpdates: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.beginHotKeyRecordingHandler = beginHotKeyRecordingHandler
        self.checkForUpdates = checkForUpdates
        self.onDismiss = onDismiss
    }

    var body: some View {
        Group {
            if let tempSettings {
                settingsContent(settings: Binding(get: { tempSettings }, set: { self.tempSettings = $0 }))
            } else {
                loadingView
            }
        }
        .onAppear {
            readLaunchAtLogin()
            Task { @MainActor in
                await settingsViewModel.loadSettings()
                let loaded = settingsViewModel.settings
                baselineSettings = loaded
                tempSettings = loaded
            }
            refreshStats()
        }
        .onDisappear {
            statsTask?.cancel()
            statsTask = nil
        }
        // Approval happens in System Settings; re-read the login item when the user comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLaunchAtLogin()
        }
        .alert(
            "Couldn’t Save Settings",
            isPresented: Binding(
                get: { saveErrorMessage != nil },
                set: { isPresented in
                    if !isPresented { saveErrorMessage = nil }
                }
            )
        ) {
            Button("OK") { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text("Loading settings…")
                .foregroundStyle(.secondary)
        }
        .frame(width: ScopySize.Window.settingsWidth, height: ScopySize.Window.settingsHeight)
    }

    private var filteredPages: [SettingsPage] {
        let query = sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return SettingsPage.allCases }

        return SettingsPage.allCases.filter { page in
            page.title.localizedCaseInsensitiveContains(query)
                || (page.subtitle?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func settingsContent(settings: Binding<SettingsDTO>) -> some View {
        let baseline = baselineSettings ?? settingsViewModel.settings
        let patch = SettingsPatch.from(baseline: baseline, draft: settings.wrappedValue)
            .droppingHotkey()
        let isDirty = !patch.isEmpty || launchAtLogin != launchAtLoginBaseline

        return NavigationSplitView {
            List(filteredPages, selection: $selection) { page in
                SettingsSidebarRow(page: page)
                    .tag(page)
            }
            .listStyle(.sidebar)
            .searchable(text: $sidebarSearchText, placement: .sidebar, prompt: "Search")
            .frame(minWidth: ScopySize.Width.sidebarMin)
        } detail: {
            Group {
                switch selection ?? .general {
                case .general:
                    GeneralSettingsPage(
                        tempSettings: settings,
                        launchAtLogin: $launchAtLogin,
                        launchAtLoginRequiresApproval: launchAtLoginRequiresApproval
                    )
                case .shortcuts:
                    ShortcutsSettingsPage(
                        tempSettings: settings,
                        beginHotKeyRecordingHandler: beginHotKeyRecordingHandler
                    )
                case .clipboard:
                    ClipboardSettingsPage(tempSettings: settings)
                case .appearance:
                    AppearanceSettingsPage(tempSettings: settings)
                case .storage:
                    StorageSettingsPage(
                        tempSettings: settings,
                        storageStats: storageStats,
                        isLoading: isLoadingStats,
                        onRefresh: refreshStats
                    )
                case .about:
                    AboutSettingsPage(checkForUpdates: checkForUpdates)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(ScopyColors.background)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SettingsActionBar(
                    isSaving: isSaving,
                    isDirty: isDirty,
                    savedHint: savedHint,
                    onReset: {
                        guard let current = tempSettings else {
                            tempSettings = .default
                            return
                        }
                        var reset = SettingsDTO.default
                        reset.hotkeyKeyCode = current.hotkeyKeyCode
                        reset.hotkeyModifiers = current.hotkeyModifiers
                        tempSettings = reset
                    },
                    onCancel: { onDismiss?() },
                    onSave: saveSettings
                )
            }
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
        .frame(minWidth: ScopySize.Window.settingsWidth, minHeight: ScopySize.Window.settingsHeight)
    }

    private func refreshStats() {
        statsTask?.cancel()
        isLoadingStats = true

        statsTask = Task {
            do {
                guard !Task.isCancelled else { return }
                let stats = try await settingsViewModel.getDetailedStorageStats()
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    storageStats = stats
                }
            } catch {
                if !Task.isCancelled {
                    ScopyLog.ui.error("Failed to load storage stats: \(error.localizedDescription, privacy: .private)")
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                isLoadingStats = false
            }
        }
    }

    private func readLaunchAtLogin() {
        launchAtLoginBaseline = LaunchAtLogin.isRegistered
        launchAtLogin = launchAtLoginBaseline
        launchAtLoginRequiresApproval = LaunchAtLogin.requiresApproval
    }

    /// Re-reads the system state without discarding a toggle the user changed but has not saved.
    private func refreshLaunchAtLogin() {
        let draftChanged = launchAtLogin != launchAtLoginBaseline
        launchAtLoginBaseline = LaunchAtLogin.isRegistered
        if !draftChanged { launchAtLogin = launchAtLoginBaseline }
        launchAtLoginRequiresApproval = LaunchAtLogin.requiresApproval
    }

    private func saveSettings() {
        guard let baselineSettings, let currentSettings = tempSettings else {
            ScopyLog.ui.warning("saveSettings: baselineSettings or tempSettings is nil, skipping save")
            return
        }

        // The login item is applied first and synchronously: a failure keeps the window open
        // with nothing else saved, and a settings failure afterwards restores the previous
        // registration. A registration that still needs approval keeps the window open so the
        // General page can show how to finish it.
        refreshLaunchAtLogin()
        let previousLaunchAtLogin = launchAtLoginBaseline
        let requestedLaunchAtLogin = launchAtLogin
        let changesLaunchAtLogin = launchAtLogin != launchAtLoginBaseline
        if changesLaunchAtLogin {
            do {
                try LaunchAtLogin.apply(launchAtLogin)
            } catch {
                saveErrorMessage = error.localizedDescription
                return
            }
            readLaunchAtLogin()
        }
        let dismissesOnSave = !launchAtLoginRequiresApproval

        isSaving = true

        Task { @MainActor in
            do {
                let patch = SettingsPatch.from(baseline: baselineSettings, draft: currentSettings)
                    .droppingHotkey()
                guard !patch.isEmpty else {
                    isSaving = false
                    if dismissesOnSave { onDismiss?() }
                    return
                }

                let committed = try await settingsViewModel.updateSettings(patch)
                isSaving = false
                let hint = String(localized: "Saved")
                savedHint = hint
                self.baselineSettings = committed
                // Edits made while the save was in flight stay in the draft (and keep the window open).
                let draftUnchangedDuringSave = tempSettings == currentSettings
                if draftUnchangedDuringSave { tempSettings = committed }
                if dismissesOnSave, draftUnchangedDuringSave { onDismiss?() }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if savedHint == hint {
                        savedHint = nil
                    }
                }
            } catch {
                if changesLaunchAtLogin {
                    try? LaunchAtLogin.apply(previousLaunchAtLogin)
                    readLaunchAtLogin()
                    // The toggle keeps the user's choice so Save can retry it.
                    launchAtLogin = requestedLaunchAtLogin
                }
                isSaving = false
                saveErrorMessage = error.localizedDescription
            }
        }
    }
}

private struct SettingsActionBar: View {
    let isSaving: Bool
    let isDirty: Bool
    let savedHint: String?
    let onReset: () -> Void
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button("Restore Defaults", action: onReset)
                .buttonStyle(.link)
                .controlSize(.small)
                .accessibilityIdentifier("Settings.ResetButton")

            Spacer()

            if let savedHint {
                Text(savedHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }

            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("Settings.CancelButton")

            Button("Save", action: onSave)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isDirty || isSaving)
                .accessibilityIdentifier("Settings.SaveButton")
        }
        .padding(EdgeInsets(top: 16, leading: 24, bottom: 16, trailing: 24))
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(Divider(), alignment: .top)
    }
}

#if canImport(AppKit)
private struct SettingsSidebarRow: View {
    let page: SettingsPage

    var body: some View {
        HStack(spacing: 8) {
            SettingsSymbolIcon(systemName: page.icon, tint: iconColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(page.title)
                    .font(.body)
                    .fontWeight(.regular)

                if let subtitle = page.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .padding(.vertical, 6) // Standard macOS Settings row height
    }

    private var iconColor: Color {
        switch page {
        case .general:
            return .gray // macOS standard for General is gray
        case .shortcuts:
            return .purple
        case .clipboard:
            return .green
        case .appearance:
            return .orange
        case .storage:
            return .blue
        case .about:
            return .gray
        }
    }
}
#endif

private struct SettingsSymbolIcon: View {
    let systemName: String
    let tint: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(tint)
                .frame(width: 26, height: 26) // Slightly larger, standard macOS size

            Image(systemName: systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
        }
    }
}

#Preview {
    SettingsView()
        .environment(AppState.shared)
        .environment(AppState.shared.historyViewModel)
        .environment(AppState.shared.settingsViewModel)
}
