import ApplicationServices
import Foundation

// MARK: - Composition Root

public extension AppDependencies {
    /// Production composition root wiring Core services with the live Dialog, Providers, and AppKit UI modules.
    ///
    /// When `useOutOfProcessUI` is `true` (production `.app` / binary launch), the Floating Quick-Jump Bar
    /// and Preferences Window run in ephemeral single-binary helper subprocesses (`--helper-floating-bar`,
    /// `--helper-preferences`) so the resident `FOS` daemon holds zero `NSGlassEffectView` / `NSToolbar` /
    /// `CoreUI Image Data` / `SwiftUI` / `AttributeGraph` footprint when idle.
    @MainActor
    static func makeDefault(
        settings: FOSSettings = .shared,
        useOutOfProcessUI: Bool = false
    ) -> AppDependencies {
        let folderAggregator = ProviderAggregator()

        let dialogMonitor: DialogMonitor
        let dialogNavigator: DialogNavigator
        let quickJumpBar: any QuickJumpBarControlling
        let statusBar: any StatusBarControlling
        let preferences: any PreferencesControlling

        if useOutOfProcessUI {
            final class MonitorBox {
                weak var monitor: DialogMonitor?
            }
            let monitorBox = MonitorBox()
            let outOfProcessBar = OutOfProcessQuickJumpBarController(
                settings: settings,
                accessibilityTrustProvider: {
                    monitorBox.monitor?.isAccessibilityTrusted ?? AccessibilityHelper.isProcessTrusted
                }
            )
            let outOfProcessStatusBar = OutOfProcessStatusBarController(
                settings: settings,
                testDialogHelper: .shared,
                folderSnapshotProvider: { [folderAggregator, settings] in
                    let enabledKinds = settings.effectiveEnabledSources
                    let favorites = settings.showFavorites ? settings.favoriteURLs : []
                    let recents = enabledKinds.contains(.recent) ? settings.recentURLs : []
                    let folders = await folderAggregator.refreshAllFolders(
                        enabledKinds: enabledKinds,
                        favorites: favorites,
                        recents: recents
                    )
                    let statuses = folderAggregator.providerStatuses(enabledKinds: enabledKinds)
                    return (folders: folders, statuses: statuses)
                }
            )
            let monitorEnv = LiveDialogMonitoringEnvironment(
                externalFloatingBarStateProvider: { [weak outOfProcessBar] in
                    (
                        helperPID: outOfProcessBar?.activeHelperPID,
                        isKeyWindow: outOfProcessBar?.isFloatingBarKeyWindow ?? false
                    )
                },
                statusMenuHelperPIDProvider: { [weak outOfProcessStatusBar] in
                    outOfProcessStatusBar?.activeHelperPID
                },
                testDialogHelper: .shared
            )
            dialogMonitor = DialogMonitor(environment: monitorEnv)
            monitorBox.monitor = dialogMonitor

            let hostActivator = LiveHostAppActivator(
                isExternalFloatingBarFocused: { [weak outOfProcessBar] in
                    outOfProcessBar?.isFloatingBarKeyWindow ?? false
                },
                relinquishExternalFloatingBarFocus: { [weak outOfProcessBar] hostPID in
                    outOfProcessBar?.relinquishKeyFocus(yieldingToHostPID: hostPID)
                }
            )
            dialogNavigator = DialogNavigator(hostActivator: hostActivator)
            quickJumpBar = outOfProcessBar
            statusBar = outOfProcessStatusBar
            preferences = OutOfProcessPreferencesController(settings: settings)
        } else {
            dialogMonitor = DialogMonitor()
            dialogNavigator = DialogNavigator()
            quickJumpBar = QuickJumpBarController(
                settings: settings,
                accessibilityTrustProvider: { [weak dialogMonitor] in
                    dialogMonitor?.isAccessibilityTrusted ?? AccessibilityHelper.isProcessTrusted
                }
            )
            statusBar = StatusBarController(
                settings: settings,
                folderProvider: { [folderAggregator, settings] in
                    let enabledKinds = settings.effectiveEnabledSources
                    let favorites = settings.showFavorites ? settings.favoriteURLs : []
                    let recents = enabledKinds.contains(.recent) ? settings.recentURLs : []
                    return await folderAggregator.fetchAllFolders(
                        enabledKinds: enabledKinds,
                        favorites: favorites,
                        recents: recents
                    )
                },
                testDialogHelper: .shared
            )
            preferences = PreferencesWindowController(settings: settings)
        }

        return AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: dialogMonitor,
            dialogNavigator: dialogNavigator,
            folderAggregator: folderAggregator,
            quickJumpBar: quickJumpBar,
            statusBar: statusBar,
            preferences: preferences
        )
    }
}

// MARK: - Lightweight Fallback / Test Placeholders

@MainActor
public final class PlaceholderDialogTracker: DialogTracking {
    public weak var delegate: (any DialogTrackingDelegate)?
    public private(set) var activeDialog: OpenSaveDialogInfo?
    public private(set) var isRunning: Bool = false

    public init() {}

    public var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public func requestAccessibilityPermission() -> Bool {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func start() {
        isRunning = true
    }

    public func stop() {
        isRunning = false
        activeDialog = nil
    }

    public func refreshNow() {}
}

public struct PlaceholderDialogNavigator: DialogNavigating {
    public init() {}

    public func navigate(dialog: OpenSaveDialogInfo, to url: URL) async throws {
        throw DialogNavigationError.unsupportedEnvironment("PlaceholderDialogNavigator cannot navigate live dialogs.")
    }
}

public struct PlaceholderFolderAggregator: FolderAggregating {
    public let providers: [any FileManagerProvider]

    public init(providers: [any FileManagerProvider] = []) {
        self.providers = providers
    }

    public func fetchAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL],
        recents: [URL]
    ) async -> [FolderEntry] {
        var entries: [FolderEntry] = []
        var seenPaths: Set<String> = []

        if enabledKinds.contains(.favorite) {
            for (index, url) in favorites.enumerated() {
                let entry = FolderEntry(url: url, source: .favorite, rank: index)
                if seenPaths.insert(entry.path).inserted {
                    entries.append(entry)
                }
            }
        }

        if enabledKinds.contains(.recent) {
            for (index, url) in recents.enumerated() {
                let entry = FolderEntry(url: url, source: .recent, rank: index)
                if seenPaths.insert(entry.path).inserted {
                    entries.append(entry)
                }
            }
        }

        return entries
    }
}

@MainActor
public final class PlaceholderQuickJumpBarController: QuickJumpBarControlling {
    public weak var delegate: (any QuickJumpBarDelegate)?
    public private(set) var isVisible: Bool = false
    public private(set) var currentQuery: String = ""

    public init() {}

    public func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
        isVisible = true
        currentQuery = query
    }

    public func updatePosition(for dialog: OpenSaveDialogInfo) {}

    public func updateEntries(_ entries: [ScoredFolderEntry]) {}

    public func updateFavoritePaths(_ favoritePaths: Set<String>) {}

    public func setLoading(_ isLoading: Bool) {}

    public func setStatusMessage(_ message: String?, isError: Bool) {}

    public func focusSearchField() {}

    public func hide() {
        isVisible = false
    }
}

@MainActor
public final class PlaceholderStatusBarController: StatusBarControlling {
    public weak var delegate: (any StatusBarDelegate)?

    public init() {}

    public func setup() {}

    public func update(
        isEnabled: Bool,
        isAccessibilityTrusted: Bool,
        activeDialog: OpenSaveDialogInfo?,
        providerStatuses: [ProviderStatusSummary]
    ) {}
}

@MainActor
public final class PlaceholderPreferencesController: PreferencesControlling {
    public init() {}

    public func showPreferences() {}

    public func closePreferences() {}

    public func updateAccessibilityStatus(isTrusted: Bool) {}

    public func updateProviderStatuses(_ statuses: [ProviderStatusSummary]) {}
}
