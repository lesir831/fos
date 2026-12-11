import AppKit
import Darwin
import Foundation
import ServiceManagement

/// Dependency container injected into `AppDelegate` so every subsystem is decoupled and testable.
@MainActor
public struct AppDependencies {
    public let settings: FOSSettings
    public let matcher: FuzzyMatcher
    public let dialogTracker: any DialogTracking
    public let dialogNavigator: any DialogNavigating
    public let folderAggregator: any FolderAggregating
    public let quickJumpBar: any QuickJumpBarControlling
    public let statusBar: any StatusBarControlling
    public let preferences: any PreferencesControlling

    public init(
        settings: FOSSettings,
        matcher: FuzzyMatcher,
        dialogTracker: any DialogTracking,
        dialogNavigator: any DialogNavigating,
        folderAggregator: any FolderAggregating,
        quickJumpBar: any QuickJumpBarControlling,
        statusBar: any StatusBarControlling,
        preferences: any PreferencesControlling
    ) {
        self.settings = settings
        self.matcher = matcher
        self.dialogTracker = dialogTracker
        self.dialogNavigator = dialogNavigator
        self.folderAggregator = folderAggregator
        self.quickJumpBar = quickJumpBar
        self.statusBar = statusBar
        self.preferences = preferences
    }
}

/// Main AppKit application delegate coordinating dialog tracking, file manager folder fetching,
/// fuzzy filtering, quick-jump navigation, menu bar status item, preferences, and global hotkey.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Default live background refresh cadence while the floating quick-jump bar is visible.
    public static let defaultLiveRefreshInterval: TimeInterval = 1.0

    private let dependencies: AppDependencies
    private let liveRefreshInterval: TimeInterval
    private let screenLockChecker: @Sendable () -> Bool
    private let hotkeyManager = GlobalHotkeyManager()
    private let fileManagerAXWatcher = FileManagerAXWatcher()

    private var currentDialog: OpenSaveDialogInfo?
    private var cachedEntries: [FolderEntry] = []
    private var lastProviderStatusSummaries: [ProviderStatusSummary] = []
    private var lastStatusDisplaySignature: StatusDisplaySignature?
    private var currentQuery: String = ""
    private var isDismissedForCurrentDialog: Bool = false
    private var isNavigating: Bool = false
    private var navigationGeneration: UInt64 = 0
    private var refreshGeneration: UInt64 = 0
    private var isRefreshInFlight: Bool = false
    private var pendingCoalescedRefresh: Bool = false
    private var pendingCoalescedForceRefresh: Bool = false
    private var pendingCoalescedMustUpdateUI: Bool = false
    private var isAppLifecycleActive: Bool = false
    private var lastKnownAccessibilityTrust: Bool = false
    private var hasCompletedInitialStartupRelief: Bool = false

    private var refreshTask: Task<Void, Never>?
    private var liveRefreshTask: Task<Void, Never>?
    private var navigationTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?

    private struct StatusDisplaySignature: Equatable {
        let isEnabled: Bool
        let isAccessibilityTrusted: Bool
        let activeDialogID: String?
        let summaries: [ProviderStatusSummary]
    }
    private var settingsObserver: NSObjectProtocol?
    private var automationPermissionObserver: NSObjectProtocol?
    private var workspaceLaunchObserver: NSObjectProtocol?
    private var workspaceTerminateObserver: NSObjectProtocol?
    private var workspaceActivateObserver: NSObjectProtocol?
    private var workspaceDeactivateObserver: NSObjectProtocol?
    private var workspaceSleepObserver: NSObjectProtocol?
    private var workspaceScreenSleepObserver: NSObjectProtocol?
    private var workspaceScreenWakeObserver: NSObjectProtocol?
    private var workspaceSessionActiveObserver: NSObjectProtocol?
    private var screenUnlockedObserver: NSObjectProtocol?
    private var permissionPollTimer: Timer?

    public init(
        dependencies: AppDependencies,
        liveRefreshInterval: TimeInterval = AppDelegate.defaultLiveRefreshInterval,
        screenLockChecker: @escaping @Sendable () -> Bool = { SystemAXFolderReader.isScreenLocked() }
    ) {
        self.dependencies = dependencies
        self.liveRefreshInterval = max(0, liveRefreshInterval)
        self.screenLockChecker = screenLockChecker
        super.init()
    }

    // MARK: - NSApplicationDelegate

    public func applicationDidFinishLaunching(_ notification: Notification) {
        FOSLogger.app.info("FOS (Fast Open Save) launching on arm64 (bundle: \(Bundle.main.bundleIdentifier ?? "unbundled"))")

        NSApp.setActivationPolicy(.accessory)
        // Skip constructing `NSApp.mainMenu` in production out-of-process-chrome daemon mode:
        // `NSMenuItem.separator()` eagerly maps CoreGlyphs (118 MB virtual / ~6.8 MB clean RSS) +
        // CoreSVG at launch. `FloatingBarPanel.handleStandardTextEditShortcut` handles ⌘A/C/V/X/Z/⇧⌘Z
        // natively in-process, while out-of-process Preferences / test dialogs build their own menu.
        let usesOutOfProcessChrome =
            (dependencies.statusBar is OutOfProcessStatusBarController) ||
            (dependencies.preferences is OutOfProcessPreferencesController) ||
            (dependencies.quickJumpBar is OutOfProcessQuickJumpBarController)
        if !usesOutOfProcessChrome {
            NSApp.mainMenu = Self.buildMainMenu(preferencesTarget: self, preferencesAction: #selector(handleOpenPreferencesMenuItem))
        }

        dependencies.dialogTracker.delegate = self
        dependencies.quickJumpBar.delegate = self
        dependencies.statusBar.delegate = self

        dependencies.statusBar.setup()
        dependencies.quickJumpBar.updateFavoritePaths(Set(dependencies.settings.favoritePaths))

        lastKnownAccessibilityTrust = dependencies.dialogTracker.isAccessibilityTrusted
        isAppLifecycleActive = true
        observeSettingsChanges()
        observeAutomationPermissionResolution()
        observeWorkspaceApplicationLifecycle()
        syncActivationHotkeyRegistration()
        syncProactiveFileManagerWatcher()
        startPermissionMonitoringIfNeeded()

        if dependencies.settings.isEnabled {
            dependencies.dialogTracker.start()
        }

        updateStatusDisplays()
        refreshFolders(showLoadingIndicator: false, forceRefresh: true)
        scheduleFloatingBarPrewarmIfNeeded()
    }

    private func scheduleFloatingBarPrewarmIfNeeded() {
        prewarmTask?.cancel()
        prewarmTask = nil
        guard let barController = dependencies.quickJumpBar as? QuickJumpBarController else { return }

        prewarmTask = Task { @MainActor [weak self, weak barController] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.isAppLifecycleActive,
                  let barController,
                  !barController.isPanelLoaded,
                  !barController.isVisible else {
                return
            }
            barController.prewarmOffscreen()
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        FOSLogger.app.info("FOS terminating")
        isAppLifecycleActive = false
        fileManagerAXWatcher.stop()
        stopLiveFolderRefreshLoop()
        prewarmTask?.cancel()
        prewarmTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshInFlight = false
        pendingCoalescedRefresh = false
        pendingCoalescedForceRefresh = false
        pendingCoalescedMustUpdateUI = false
        navigationTask?.cancel()
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        hotkeyManager.unregister()

        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let automationPermissionObserver {
            NotificationCenter.default.removeObserver(automationPermissionObserver)
            self.automationPermissionObserver = nil
        }
        if let workspaceLaunchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceLaunchObserver)
            self.workspaceLaunchObserver = nil
        }
        if let workspaceTerminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceTerminateObserver)
            self.workspaceTerminateObserver = nil
        }
        if let workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivateObserver)
            self.workspaceActivateObserver = nil
        }
        if let workspaceDeactivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceDeactivateObserver)
            self.workspaceDeactivateObserver = nil
        }
        if let workspaceSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceSleepObserver)
            self.workspaceSleepObserver = nil
        }
        if let workspaceScreenSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceScreenSleepObserver)
            self.workspaceScreenSleepObserver = nil
        }
        if let workspaceScreenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceScreenWakeObserver)
            self.workspaceScreenWakeObserver = nil
        }
        if let workspaceSessionActiveObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceSessionActiveObserver)
            self.workspaceSessionActiveObserver = nil
        }
        if let screenUnlockedObserver {
            DistributedNotificationCenter.default().removeObserver(screenUnlockedObserver)
            self.screenUnlockedObserver = nil
        }

        TestDialogHelper.shared.dismissActivePanels()
        dependencies.preferences.closePreferences()
        (dependencies.quickJumpBar as? OutOfProcessQuickJumpBarController)?.terminateHelperImmediately()
        dependencies.quickJumpBar.hide()
        dependencies.dialogTracker.stop()
        (dependencies.statusBar as? StatusBarController)?.teardown()
        (dependencies.statusBar as? OutOfProcessStatusBarController)?.teardown()
    }

    // MARK: - Programmatic Main Menu (Responder-Chain Edit / Window Shortcuts)

    /// Builds a minimal native `NSMenu` so standard macOS keyboard equivalents (`⌘A`, `⌘C`, `⌘V`,
    /// `⌘X`, `⌘Z`, `⇧⌘Z`, `⌘W`, `⌘Q`, `⌘,`) work across Preferences, the floating search field,
    /// and FOS's own in-process Test `NSOpenPanel` / `NSSavePanel` dialogs.
    public static func buildMainMenu(
        preferencesTarget: AnyObject? = nil,
        preferencesAction: Selector? = nil
    ) -> NSMenu {
        let mainMenu = NSMenu(title: "MainMenu")

        // 1. Application menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "FOS")
        if let preferencesAction {
            let prefsItem = NSMenuItem(title: "偏好设置…", action: preferencesAction, keyEquivalent: ",")
            prefsItem.target = preferencesTarget
            appMenu.addItem(prefsItem)
            appMenu.addItem(.separator())
        }
        appMenu.addItem(NSMenuItem(
            title: "退出 FOS",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. Edit menu (routes via responder chain to active NSText / field editor / GoTo PathTextField)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 3. Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        return mainMenu
    }

    @objc private func handleOpenPreferencesMenuItem() {
        dependencies.preferences.showPreferences()
        refreshFolders(showLoadingIndicator: false, forceRefresh: true)
    }

    // MARK: - Folder Refresh & Filtering

    /// Returns `true` when two folder snapshots have identical user-visible content and ordering
    /// (ignoring volatile `timestamp`), allowing silent live polls to skip redundant UI reloads.
    public static func entriesHaveSameContent(_ lhs: [FolderEntry], _ rhs: [FolderEntry]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id ||
                a.path != b.path ||
                a.displayName != b.displayName ||
                a.source != b.source ||
                a.sourceBundleID != b.sourceBundleID ||
                a.windowTitle != b.windowTitle ||
                a.isActive != b.isActive ||
                a.rank != b.rank ||
                a.secondarySources != b.secondarySources {
                return false
            }
        }
        return true
    }

    public func refreshFolders(showLoadingIndicator: Bool = true, forceRefresh: Bool = false) {
        startFolderRefresh(
            showLoadingIndicator: showLoadingIndicator,
            forceRefresh: forceRefresh,
            onlyUpdateUIOnChange: false,
            coalesceIfInFlight: false
        )
    }

    private func syncProactiveFileManagerWatcher() {
        guard isAppLifecycleActive,
              dependencies.settings.isEnabled,
              dependencies.folderAggregator is ProviderAggregator else {
            fileManagerAXWatcher.stop()
            return
        }

        fileManagerAXWatcher.syncWatchedApplications(
            enabledKinds: dependencies.settings.effectiveEnabledSources,
            isAccessibilityTrusted: dependencies.dialogTracker.isAccessibilityTrusted,
            shouldHandleEvent: { [weak self] eventPID in
                guard let self else { return false }
                // When a dialog is actively tracked, accept watcher events from any file manager.
                if self.currentDialog != nil {
                    return true
                }
                // While completely idle (no Open/Save dialog), ignore silent background AX churn
                // (e.g. FinderSync extensions updating non-frontmost Finder/QSpace windows).
                return NSWorkspace.shared.frontmostApplication?.processIdentifier == eventPID
            }
        ) { [weak self] in
            guard let self else { return }
            guard self.dependencies.settings.isEnabled,
                  !self.isNavigating,
                  !self.screenLockChecker() else {
                return
            }
            self.startFolderRefresh(
                showLoadingIndicator: false,
                forceRefresh: false,
                onlyUpdateUIOnChange: true,
                coalesceIfInFlight: true
            )
        }
    }

    /// Reclaims idle floating panel backing stores, transient icon caches, and malloc dirty pages
    /// when the system or display sleeps while no Open/Save dialog is visible.
    private func reclaimIdleUIAndCaches() {
        if !dependencies.quickJumpBar.isVisible {
            (dependencies.quickJumpBar as? QuickJumpBarController)?.reclaimIdleResources()
            (dependencies.quickJumpBar as? OutOfProcessQuickJumpBarController)?.reclaimIdleResources()
        }
        FolderIconCache.shared.clear()
        AppIconCache.shared.clear()
        FOSTheme.clearStatusDotCache()
        AppleScriptExecutor.shared.clearCompiledScriptCache()
        malloc_zone_pressure_relief(nil, 0)
    }

    private func applyRefreshedEntries(
        _ entries: [FolderEntry],
        onlyUpdateUIOnChange: Bool,
        isFinalCompletion: Bool
    ) {
        let entriesChanged = !Self.entriesHaveSameContent(cachedEntries, entries)
        if entriesChanged {
            cachedEntries = entries
        }

        if !onlyUpdateUIOnChange {
            if isFinalCompletion || !entries.isEmpty {
                dependencies.quickJumpBar.setLoading(false)
            }
            (dependencies.statusBar as? StatusBarController)?.updateOpenFolders(entries)
            (dependencies.statusBar as? OutOfProcessStatusBarController)?.updateOpenFolders(entries)
            applyFilterAndUpdateBar()
            updateStatusDisplays()
        } else if entriesChanged {
            dependencies.quickJumpBar.setLoading(false)
            (dependencies.statusBar as? StatusBarController)?.updateOpenFolders(entries)
            (dependencies.statusBar as? OutOfProcessStatusBarController)?.updateOpenFolders(entries)
            if currentDialog != nil, !isDismissedForCurrentDialog, dependencies.quickJumpBar.isVisible {
                applyFilterAndUpdateBar()
            }
            updateStatusDisplays()
        } else if isFinalCompletion {
            let summaries = makeProviderStatusSummaries()
            if summaries != lastProviderStatusSummaries {
                updateStatusDisplays()
            }
        }
    }

    private func startFolderRefresh(
        showLoadingIndicator: Bool,
        forceRefresh: Bool,
        onlyUpdateUIOnChange: Bool,
        coalesceIfInFlight: Bool = false
    ) {
        // Coalesce automatic background/activation refreshes when a refresh is already running so
        // rapid app-activation + dialog-appear notifications never cancel in-flight queries mid-IPC.
        if coalesceIfInFlight && isRefreshInFlight {
            pendingCoalescedRefresh = true
            if forceRefresh {
                pendingCoalescedForceRefresh = true
            }
            if !onlyUpdateUIOnChange {
                pendingCoalescedMustUpdateUI = true
            }
            if showLoadingIndicator {
                dependencies.quickJumpBar.setLoading(true)
            }
            return
        }

        pendingCoalescedRefresh = false
        pendingCoalescedForceRefresh = false
        pendingCoalescedMustUpdateUI = false

        refreshTask?.cancel()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isRefreshInFlight = true

        if showLoadingIndicator {
            dependencies.quickJumpBar.setLoading(true)
        }

        let enabledKinds = dependencies.settings.effectiveEnabledSources
        let favorites = dependencies.settings.showFavorites ? dependencies.settings.favoriteURLs : []
        let recents = enabledKinds.contains(.recent) ? dependencies.settings.recentURLs : []
        let aggregator = dependencies.folderAggregator

        refreshTask = Task { [weak self] in
            let entries: [FolderEntry]
            if let providerAggregator = aggregator as? ProviderAggregator {
                entries = await providerAggregator.refreshAllFoldersStreaming(
                    enabledKinds: enabledKinds,
                    favorites: favorites,
                    recents: recents,
                    forceRefresh: forceRefresh,
                    onPartialUpdate: { [weak self] partialEntries in
                        Task { @MainActor [weak self] in
                            guard let self, self.refreshGeneration == generation, self.isRefreshInFlight else { return }
                            self.applyRefreshedEntries(
                                partialEntries,
                                onlyUpdateUIOnChange: onlyUpdateUIOnChange,
                                isFinalCompletion: false
                            )
                        }
                    }
                )
            } else {
                entries = await aggregator.fetchAllFolders(
                    enabledKinds: enabledKinds,
                    favorites: favorites,
                    recents: recents
                )
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.refreshGeneration == generation else { return }
                self.isRefreshInFlight = false
                self.refreshTask = nil

                self.applyRefreshedEntries(
                    entries,
                    onlyUpdateUIOnChange: onlyUpdateUIOnChange,
                    isFinalCompletion: true
                )

                if !self.hasCompletedInitialStartupRelief {
                    self.hasCompletedInitialStartupRelief = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        malloc_zone_pressure_relief(nil, 0)
                    }
                }

                if self.pendingCoalescedRefresh {
                    let followUpForce = self.pendingCoalescedForceRefresh
                    let followUpMustUpdateUI = self.pendingCoalescedMustUpdateUI
                    self.pendingCoalescedRefresh = false
                    self.pendingCoalescedForceRefresh = false
                    self.pendingCoalescedMustUpdateUI = false
                    self.startFolderRefresh(
                        showLoadingIndicator: false,
                        forceRefresh: followUpForce,
                        onlyUpdateUIOnChange: !followUpMustUpdateUI,
                        coalesceIfInFlight: false
                    )
                }
            }
        }
    }

    /// Triggers a single silent live-poll refresh if the floating bar is visible, idle, and unlocked.
    /// Never cancels an already in-flight refresh or interrupts active Go-to-Folder navigation.
    func triggerLivePollRefreshIfEligible() {
        guard dependencies.settings.isEnabled,
              currentDialog != nil,
              !isDismissedForCurrentDialog,
              dependencies.quickJumpBar.isVisible,
              !isNavigating,
              !isRefreshInFlight,
              !screenLockChecker() else {
            return
        }

        startFolderRefresh(
            showLoadingIndicator: false,
            forceRefresh: true,
            onlyUpdateUIOnChange: true
        )
    }

    private func startLiveFolderRefreshLoopIfNeeded() {
        guard liveRefreshInterval > 0,
              dependencies.settings.isEnabled,
              currentDialog != nil,
              !isDismissedForCurrentDialog,
              dependencies.quickJumpBar.isVisible else {
            stopLiveFolderRefreshLoop()
            return
        }
        guard liveRefreshTask == nil else { return }

        let intervalNanoseconds = UInt64(max(0.05, liveRefreshInterval) * 1_000_000_000)
        liveRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled, let self else { break }
                guard self.dependencies.settings.isEnabled,
                      self.currentDialog != nil,
                      !self.isDismissedForCurrentDialog,
                      self.dependencies.quickJumpBar.isVisible else {
                    break
                }
                self.triggerLivePollRefreshIfEligible()
            }
            if let self, !Task.isCancelled {
                self.liveRefreshTask = nil
            }
        }
    }

    private func stopLiveFolderRefreshLoop() {
        liveRefreshTask?.cancel()
        liveRefreshTask = nil
    }

    /// Exposed for unit tests to verify live polling lifecycle cleanly.
    var isLiveFolderRefreshLoopActive: Bool {
        liveRefreshTask != nil
    }

    private func applyFilterAndUpdateBar() {
        let scored = dependencies.matcher.filter(cachedEntries, query: currentQuery)
        dependencies.quickJumpBar.updateEntries(scored)
    }

    // MARK: - Status & Permission Sync

    private func makeProviderStatusSummaries() -> [ProviderStatusSummary] {
        let enabled = dependencies.settings.effectiveEnabledSources

        if let providerAggregator = dependencies.folderAggregator as? ProviderAggregator {
            return providerAggregator.providerStatuses(enabledKinds: enabled)
        }

        let countsByKind = Dictionary(grouping: cachedEntries, by: \.source).mapValues(\.count)

        if !dependencies.folderAggregator.providers.isEmpty {
            return dependencies.folderAggregator.providers.map { provider in
                ProviderStatusSummary(
                    kind: provider.kind,
                    isInstalled: provider.isInstalled,
                    isRunning: provider.isRunning,
                    isEnabled: enabled.contains(provider.kind),
                    openFolderCount: countsByKind[provider.kind] ?? 0
                )
            }
        }

        return FileManagerKind.fileManagerApps.map { kind in
            ProviderStatusSummary(
                kind: kind,
                isInstalled: false,
                isRunning: false,
                isEnabled: enabled.contains(kind),
                openFolderCount: countsByKind[kind] ?? 0
            )
        }
    }

    private func updateStatusDisplays() {
        let trusted = dependencies.dialogTracker.isAccessibilityTrusted
        let summaries = makeProviderStatusSummaries()
        let signature = StatusDisplaySignature(
            isEnabled: dependencies.settings.isEnabled,
            isAccessibilityTrusted: trusted,
            activeDialogID: currentDialog?.dialogIdentifier,
            summaries: summaries
        )
        guard signature != lastStatusDisplaySignature else { return }
        lastStatusDisplaySignature = signature
        lastProviderStatusSummaries = summaries

        dependencies.statusBar.update(
            isEnabled: dependencies.settings.isEnabled,
            isAccessibilityTrusted: trusted,
            activeDialog: currentDialog,
            providerStatuses: summaries
        )
        dependencies.preferences.updateAccessibilityStatus(isTrusted: trusted)
        dependencies.preferences.updateProviderStatuses(summaries)
    }

    private func startPermissionMonitoringIfNeeded() {
        permissionPollTimer?.invalidate()
        guard !dependencies.dialogTracker.isAccessibilityTrusted else {
            permissionPollTimer = nil
            return
        }

        // Poll lightly while untrusted so granting Accessibility in System Settings takes effect automatically.
        let timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let trusted = self.dependencies.dialogTracker.isAccessibilityTrusted
                if trusted != self.lastKnownAccessibilityTrust {
                    self.lastKnownAccessibilityTrust = trusted
                    FOSLogger.app.info("Accessibility permission trust changed: \(trusted)")
                    self.updateStatusDisplays()
                    if trusted {
                        self.permissionPollTimer?.invalidate()
                        self.permissionPollTimer = nil
                        if self.dependencies.settings.isEnabled {
                            self.dependencies.dialogTracker.stop()
                            self.dependencies.dialogTracker.start()
                            self.dependencies.dialogTracker.refreshNow()
                        }
                        self.syncProactiveFileManagerWatcher()
                        self.refreshFolders(showLoadingIndicator: false, forceRefresh: true)
                        if let dialog = self.currentDialog, self.dependencies.quickJumpBar.isVisible {
                            let scored = self.dependencies.matcher.filter(self.cachedEntries, query: self.currentQuery)
                            self.dependencies.quickJumpBar.show(attachedTo: dialog, entries: scored, query: self.currentQuery)
                            self.startLiveFolderRefreshLoopIfNeeded()
                        }
                    }
                }
            }
        }
        timer.tolerance = 0.5
        permissionPollTimer = timer
    }

    private func logLaunchAtLoginStatusIfBundled() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let status = SMAppService.mainApp.status
        FOSLogger.settings.debug("SMAppService.mainApp.status=\(String(describing: status)), setting=\(dependencies.settings.launchAtLogin)")
    }

    // MARK: - Settings & Workspace Observation

    private func observeSettingsChanges() {
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .fosSettingsDidChange,
            object: dependencies.settings,
            queue: .main
        ) { [weak self] notification in
            let changedRawKey = notification.userInfo?[FOSSettings.changedKeyUserInfoKey] as? String
            Task { @MainActor [weak self] in
                self?.handleSettingsChanged(rawKey: changedRawKey)
            }
        }
    }

    private func observeAutomationPermissionResolution() {
        automationPermissionObserver = NotificationCenter.default.addObserver(
            forName: .fosAutomationPermissionDidResolve,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = notification.userInfo?[AppleScriptExecutor.consentBundleIdentifierUserInfoKey] as? String ?? "unknown"
            let status = notification.userInfo?[AppleScriptExecutor.consentStatusUserInfoKey] as? Int ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                FOSLogger.app.info("Automation permission resolved for \(bundleID) (status=\(status)); forcing folder refresh")
                (self.dependencies.folderAggregator as? ProviderAggregator)?.invalidateCache()
                self.refreshFolders(showLoadingIndicator: false, forceRefresh: true)
            }
        }
    }

    private func observeWorkspaceApplicationLifecycle() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let watchedBundleIDs = Set(FileManagerKind.fileManagerApps.flatMap(\.bundleIdentifiers))

        let lifecycleHandler: @Sendable (Notification) -> Void = { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            guard let bundleID, watchedBundleIDs.contains(bundleID) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                FOSLogger.providers.info("File manager lifecycle changed: \(bundleID)")
                self.syncProactiveFileManagerWatcher()
                if let kind = FileManagerKind.from(bundleIdentifier: bundleID) {
                    (self.dependencies.folderAggregator as? ProviderAggregator)?.markDirty(kind)
                } else {
                    (self.dependencies.folderAggregator as? ProviderAggregator)?.invalidateCache()
                }
                self.updateStatusDisplays()
                self.startFolderRefresh(
                    showLoadingIndicator: false,
                    forceRefresh: false,
                    onlyUpdateUIOnChange: true,
                    coalesceIfInFlight: true
                )
            }
        }

        workspaceLaunchObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main,
            using: lifecycleHandler
        )
        workspaceTerminateObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main,
            using: lifecycleHandler
        )

        workspaceActivateObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            let pid = app?.processIdentifier
            Task { @MainActor [weak self] in
                self?.handleWorkspaceApplicationActivated(bundleIdentifier: bundleID, processIdentifier: pid)
            }
        }

        workspaceDeactivateObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor [weak self] in
                self?.handleWorkspaceApplicationDeactivated(bundleIdentifier: bundleID)
            }
        }

        let sleepHandler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reclaimIdleUIAndCaches()
            }
        }
        workspaceSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main,
            using: sleepHandler
        )
        workspaceScreenSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main,
            using: sleepHandler
        )

        let wakeOrUnlockHandler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isAppLifecycleActive,
                      self.dependencies.settings.isEnabled,
                      !self.screenLockChecker() else {
                    return
                }
                self.syncProactiveFileManagerWatcher()
                (self.dependencies.folderAggregator as? ProviderAggregator)?.invalidateCache()
                self.startFolderRefresh(
                    showLoadingIndicator: false,
                    forceRefresh: true,
                    onlyUpdateUIOnChange: true,
                    coalesceIfInFlight: true
                )
            }
        }
        workspaceScreenWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main,
            using: wakeOrUnlockHandler
        )
        workspaceSessionActiveObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main,
            using: wakeOrUnlockHandler
        )
        screenUnlockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main,
            using: wakeOrUnlockHandler
        )
    }

    /// Handles foreground app switches so switching back to an active Open/Save dialog host app
    /// (or to FOS / a watched file manager while a dialog is tracked) triggers an immediate live refresh.
    func handleWorkspaceApplicationActivated(bundleIdentifier: String?, processIdentifier: pid_t?) {
        guard dependencies.settings.isEnabled, !isNavigating else { return }
        guard let dialog = currentDialog, !isDismissedForCurrentDialog else { return }

        let watchedBundleIDs = Set(FileManagerKind.fileManagerApps.flatMap(\.bundleIdentifiers))
        let ownPID = ProcessInfo.processInfo.processIdentifier

        let isDirectDialogHost = (processIdentifier != nil) && (
            processIdentifier == dialog.pid ||
            processIdentifier == dialog.hostAppPID
        )
        let isOwnFloatingBarActivation = (processIdentifier == ownPID) && !isDirectDialogHost
        let isWatchedFileManager = bundleIdentifier.map { watchedBundleIDs.contains($0) } ?? false

        guard isDirectDialogHost || isOwnFloatingBarActivation || isWatchedFileManager else { return }

        if isOwnFloatingBarActivation {
            // Clicking into the in-process floating bar while a foreign dialog is active should
            // respect ProviderAggregator's dirty/freshness tracking rather than forcing a full AE burst.
            startFolderRefresh(
                showLoadingIndicator: false,
                forceRefresh: false,
                onlyUpdateUIOnChange: true,
                coalesceIfInFlight: true
            )
            return
        }

        (dependencies.folderAggregator as? ProviderAggregator)?.invalidateCache()
        startFolderRefresh(
            showLoadingIndicator: false,
            forceRefresh: true,
            onlyUpdateUIOnChange: true,
            coalesceIfInFlight: true
        )
    }

    /// Handles switching away from Finder, QSpace, or Bloom: immediately marks that file manager
    /// dirty and refreshes open folders so the floating bar, menu bar, and pre-warmed cache reflect
    /// newly opened/navigated directories without waking clean, freshly-refreshed sibling providers.
    func handleWorkspaceApplicationDeactivated(bundleIdentifier: String?) {
        guard dependencies.settings.isEnabled, !isNavigating else { return }
        let watchedBundleIDs = Set(FileManagerKind.fileManagerApps.flatMap(\.bundleIdentifiers))
        guard let bundleIdentifier, watchedBundleIDs.contains(bundleIdentifier) else { return }

        if let kind = FileManagerKind.from(bundleIdentifier: bundleIdentifier) {
            (dependencies.folderAggregator as? ProviderAggregator)?.markDirty(kind)
        } else {
            (dependencies.folderAggregator as? ProviderAggregator)?.invalidateCache()
        }
        startFolderRefresh(
            showLoadingIndicator: false,
            forceRefresh: false,
            onlyUpdateUIOnChange: true,
            coalesceIfInFlight: true
        )
    }

    private func handleSettingsChanged(rawKey: String?) {
        let key = rawKey.flatMap(FOSSettings.SettingKey.init(rawValue:))

        switch key {
        case .isEnabled:
            if dependencies.settings.isEnabled {
                dependencies.dialogTracker.start()
                dependencies.dialogTracker.refreshNow()
            } else {
                dependencies.dialogTracker.stop()
                stopLiveFolderRefreshLoop()
                currentDialog = nil
                dependencies.quickJumpBar.hide()
            }
            syncProactiveFileManagerWatcher()
            syncActivationHotkeyRegistration()
            updateStatusDisplays()

        case .enabledFileManagers, .showFavorites, .favoritePaths, .recentPaths:
            dependencies.quickJumpBar.updateFavoritePaths(Set(dependencies.settings.favoritePaths))
            syncProactiveFileManagerWatcher()
            updateStatusDisplays()
            refreshFolders(showLoadingIndicator: false, forceRefresh: true)

        case .barWidthMode, .barVerticalOffset, .maxVisibleRows:
            if let currentDialog, dependencies.quickJumpBar.isVisible {
                dependencies.quickJumpBar.updatePosition(for: currentDialog)
            }

        case .activationHotkey:
            syncActivationHotkeyRegistration()

        case .launchAtLogin:
            // FOSSettings.launchAtLogin setter already synchronizes SMAppService.mainApp when bundled.
            logLaunchAtLoginStatusIfBundled()

        case nil:
            dependencies.quickJumpBar.updateFavoritePaths(Set(dependencies.settings.favoritePaths))
            if dependencies.settings.isEnabled {
                dependencies.dialogTracker.start()
            } else {
                dependencies.dialogTracker.stop()
                stopLiveFolderRefreshLoop()
                currentDialog = nil
                dependencies.quickJumpBar.hide()
            }
            syncProactiveFileManagerWatcher()
            syncActivationHotkeyRegistration()
            updateStatusDisplays()
            refreshFolders(showLoadingIndicator: false, forceRefresh: true)
        }
    }

    // MARK: - Activation Hotkey

    private func syncActivationHotkeyRegistration() {
        let hotkey = dependencies.settings.activationHotkey
        let shouldBeActive = dependencies.settings.isEnabled && hotkey.isEnabled && currentDialog != nil

        if shouldBeActive {
            hotkeyManager.register(hotkey: hotkey) { [weak self] in
                self?.activateQuickJumpBarFromHotkey()
            }
        } else {
            hotkeyManager.unregister()
        }
    }

    private func activateQuickJumpBarFromHotkey() {
        guard dependencies.settings.isEnabled, let dialog = currentDialog else { return }
        isDismissedForCurrentDialog = false

        if !dependencies.quickJumpBar.isVisible {
            let scored = dependencies.matcher.filter(cachedEntries, query: currentQuery)
            dependencies.quickJumpBar.show(attachedTo: dialog, entries: scored, query: currentQuery)
        }
        refreshFolders(showLoadingIndicator: false, forceRefresh: true)
        startLiveFolderRefreshLoopIfNeeded()
        dependencies.quickJumpBar.focusSearchField()
    }
}

// MARK: - DialogTrackingDelegate

extension AppDelegate: DialogTrackingDelegate {
    public func dialogTracker(_ tracker: any DialogTracking, dialogDidAppear info: OpenSaveDialogInfo) {
        guard dependencies.settings.isEnabled else { return }

        FOSLogger.app.info("Dialog appeared: \(info.dialogKind.displayName) in \(info.appName ?? info.appBundleID ?? "pid:\(info.pid)")")
        let isSameDialog = (currentDialog?.dialogIdentifier == info.dialogIdentifier)
        currentDialog = info
        syncActivationHotkeyRegistration()

        if !isSameDialog {
            currentQuery = ""
            isDismissedForCurrentDialog = false
        }

        guard !isDismissedForCurrentDialog else { return }

        let appearStart = CFAbsoluteTimeGetCurrent()
        // 0ms Instant Pre-Warmed Display: ALWAYS hydrate synchronously from
        // `ProviderAggregator.cachedEntriesSnapshot` (single source of truth merging live provider
        // entries + current favorites/recents in <0.15ms, zero IPC) so stale `cachedEntries` never
        // surface outdated favorites or closed file-manager tabs.
        if let providerAggregator = dependencies.folderAggregator as? ProviderAggregator {
            let enabledKinds = dependencies.settings.effectiveEnabledSources
            let favorites = dependencies.settings.showFavorites ? dependencies.settings.favoriteURLs : []
            let recents = enabledKinds.contains(.recent) ? dependencies.settings.recentURLs : []
            cachedEntries = providerAggregator.cachedEntriesSnapshot(
                enabledKinds: enabledKinds,
                favorites: favorites,
                recents: recents
            )
        }

        let hasPrewarmedEntries = !cachedEntries.isEmpty
        let initialScored = dependencies.matcher.filter(cachedEntries, query: currentQuery)
        dependencies.quickJumpBar.setStatusMessage(nil, isError: false)
        dependencies.quickJumpBar.setLoading(!hasPrewarmedEntries)
        dependencies.quickJumpBar.show(attachedTo: info, entries: initialScored, query: currentQuery)
        let appearElapsedMs = (CFAbsoluteTimeGetCurrent() - appearStart) * 1000
        FOSLogger.app.info(
            "Floating bar populated synchronously with \(initialScored.count) pre-warmed folder(s) in \(String(format: "%.2f", appearElapsedMs))ms"
        )

        // Non-blocking background verification refresh AFTER show():
        // Delegates freshness/dirtiness directly to `ProviderAggregator.refreshAllFoldersStreaming(..., forceRefresh: false)`
        // so clean providers refreshed within `< 1.0s` skip redundant live AE bursts completely while
        // dirty or stale providers refresh progressively with in-flight coalescing.
        startFolderRefresh(
            showLoadingIndicator: !hasPrewarmedEntries,
            forceRefresh: false,
            onlyUpdateUIOnChange: hasPrewarmedEntries,
            coalesceIfInFlight: true
        )
        startLiveFolderRefreshLoopIfNeeded()

        // Defer status-bar & Preferences metadata sync off the dialog-appear critical path.
        DispatchQueue.main.async { [weak self] in
            self?.updateStatusDisplays()
        }
    }

    public func dialogTracker(_ tracker: any DialogTracking, dialogDidMoveOrResize info: OpenSaveDialogInfo) {
        currentDialog = info
        guard dependencies.settings.isEnabled, !isDismissedForCurrentDialog else { return }
        if dependencies.quickJumpBar.isVisible {
            dependencies.quickJumpBar.updatePosition(for: info)
        }
    }

    public func dialogTracker(_ tracker: any DialogTracking, dialogDidDisappear info: OpenSaveDialogInfo) {
        if isNavigating {
            FOSLogger.app.debug("Ignoring transient dialog disappear during active Go-to-Folder navigation")
            return
        }

        FOSLogger.app.info("Dialog disappeared: \(info.dialogIdentifier)")
        stopLiveFolderRefreshLoop()
        currentDialog = nil
        currentQuery = ""
        isDismissedForCurrentDialog = false
        syncActivationHotkeyRegistration()
        dependencies.quickJumpBar.hide()
        updateStatusDisplays()
    }
}

// MARK: - QuickJumpBarDelegate

extension AppDelegate: QuickJumpBarDelegate {
    public func quickJumpBar(_ bar: any QuickJumpBarControlling, didChangeQuery query: String) {
        currentQuery = query
        applyFilterAndUpdateBar()
    }

    public func quickJumpBar(_ bar: any QuickJumpBarControlling, didSelectEntry entry: FolderEntry) {
        guard !isNavigating else {
            FOSLogger.navigation.debug("Ignoring re-entrant folder selection while navigation is already in progress")
            return
        }
        guard let dialog = currentDialog else {
            FOSLogger.navigation.warning("Folder selected with no active dialog")
            return
        }

        navigationGeneration &+= 1
        let generation = navigationGeneration
        isNavigating = true
        dependencies.quickJumpBar.setStatusMessage("正在跳转至 \(entry.displayName)…", isError: false)

        let navigator = dependencies.dialogNavigator
        navigationTask = Task { [weak self] in
            do {
                try await navigator.navigate(dialog: dialog, to: entry.url)
                await MainActor.run {
                    guard let self, self.navigationGeneration == generation else { return }
                    self.isNavigating = false
                    self.navigationTask = nil
                    self.dependencies.settings.recordRecent(entry.url)
                    self.dependencies.quickJumpBar.setStatusMessage(nil, isError: false)
                    self.reconcileActiveDialogAfterNavigation()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.navigationGeneration == generation else { return }
                    self.isNavigating = false
                    self.navigationTask = nil
                    self.dependencies.quickJumpBar.setStatusMessage(nil, isError: false)
                    self.reconcileActiveDialogAfterNavigation()
                }
            } catch {
                await MainActor.run {
                    guard let self, self.navigationGeneration == generation else { return }
                    self.isNavigating = false
                    self.navigationTask = nil
                    FOSLogger.navigation.error("Navigation to \(entry.path) failed: \(error.localizedDescription)")
                    self.reconcileActiveDialogAfterNavigation()
                    if self.currentDialog != nil, !self.isDismissedForCurrentDialog, self.dependencies.quickJumpBar.isVisible {
                        self.dependencies.quickJumpBar.setStatusMessage(error.localizedDescription, isError: true)
                    }
                }
            }
        }
    }

    /// Re-checks `dialogTracker.activeDialog` once navigation finishes so a dialog that closed while
    /// `isNavigating == true` (when `dialogDidDisappear` was suppressed) never leaves an orphan bar.
    private func reconcileActiveDialogAfterNavigation() {
        dependencies.dialogTracker.refreshNow()

        if let active = dependencies.dialogTracker.activeDialog {
            currentDialog = active
            syncActivationHotkeyRegistration()
            if dependencies.settings.isEnabled, !isDismissedForCurrentDialog, dependencies.quickJumpBar.isVisible {
                dependencies.quickJumpBar.updatePosition(for: active)
            }
        } else {
            FOSLogger.app.info("Dialog is no longer active after navigation; hiding floating bar")
            stopLiveFolderRefreshLoop()
            currentDialog = nil
            currentQuery = ""
            isDismissedForCurrentDialog = false
            syncActivationHotkeyRegistration()
            dependencies.quickJumpBar.setStatusMessage(nil, isError: false)
            dependencies.quickJumpBar.hide()
            updateStatusDisplays()
        }
    }

    public func quickJumpBarDidRequestDismiss(_ bar: any QuickJumpBarControlling) {
        isDismissedForCurrentDialog = true
        stopLiveFolderRefreshLoop()
        dependencies.quickJumpBar.hide()
    }

    public func quickJumpBarDidRequestRefresh(_ bar: any QuickJumpBarControlling) {
        refreshFolders(showLoadingIndicator: true, forceRefresh: true)
    }

    public func quickJumpBar(_ bar: any QuickJumpBarControlling, didToggleFavorite url: URL) {
        dependencies.settings.toggleFavorite(url)
        dependencies.quickJumpBar.updateFavoritePaths(Set(dependencies.settings.favoritePaths))
    }

    public func quickJumpBarDidRequestPreferences(_ bar: any QuickJumpBarControlling) {
        dependencies.preferences.showPreferences()
        refreshFolders(showLoadingIndicator: false, forceRefresh: true)
    }
}

// MARK: - StatusBarDelegate

extension AppDelegate: StatusBarDelegate {
    public func statusBarDidToggleEnabled(_ controller: any StatusBarControlling) {
        dependencies.settings.isEnabled.toggle()
    }

    public func statusBarDidRequestAccessibilityPermission(_ controller: any StatusBarControlling) {
        let wasTrusted = lastKnownAccessibilityTrust
        let trusted = dependencies.dialogTracker.requestAccessibilityPermission()
        lastKnownAccessibilityTrust = trusted
        if !trusted {
            if let monitor = dependencies.dialogTracker as? DialogMonitor {
                monitor.openAccessibilitySettings()
            } else {
                FOSTheme.openAccessibilitySettings()
            }
        } else if !wasTrusted {
            refreshFolders(showLoadingIndicator: false, forceRefresh: true)
        }
        updateStatusDisplays()
        startPermissionMonitoringIfNeeded()
    }

    public func statusBarDidRequestOpenPreferences(_ controller: any StatusBarControlling) {
        dependencies.preferences.showPreferences()
        refreshFolders(showLoadingIndicator: false, forceRefresh: true)
    }

    public func statusBarDidRequestRefreshFolders(_ controller: any StatusBarControlling) {
        refreshFolders(showLoadingIndicator: true, forceRefresh: true)
    }

    public func statusBarDidRequestQuit(_ controller: any StatusBarControlling) {
        NSApp.terminate(nil)
    }
}
