import Foundation

/// Snapshot of a file manager provider's current runtime status for UI menus and preferences.
public struct ProviderStatusSummary: Equatable, Hashable, Sendable {
    public let kind: FileManagerKind
    public let isInstalled: Bool
    public let isRunning: Bool
    public let isEnabled: Bool
    public let openFolderCount: Int

    public init(
        kind: FileManagerKind,
        isInstalled: Bool,
        isRunning: Bool,
        isEnabled: Bool,
        openFolderCount: Int = 0
    ) {
        self.kind = kind
        self.isInstalled = isInstalled
        self.isRunning = isRunning
        self.isEnabled = isEnabled
        self.openFolderCount = openFolderCount
    }
}

/// Events emitted by the floating Listary-style quick-jump bar below Open/Save dialogs.
@MainActor
public protocol QuickJumpBarDelegate: AnyObject {
    func quickJumpBar(_ bar: any QuickJumpBarControlling, didChangeQuery query: String)
    func quickJumpBar(_ bar: any QuickJumpBarControlling, didSelectEntry entry: FolderEntry)
    func quickJumpBarDidRequestDismiss(_ bar: any QuickJumpBarControlling)
    func quickJumpBarDidRequestRefresh(_ bar: any QuickJumpBarControlling)
    func quickJumpBar(_ bar: any QuickJumpBarControlling, didToggleFavorite url: URL)
    func quickJumpBarDidRequestPreferences(_ bar: any QuickJumpBarControlling)
}

/// Controls the floating AppKit `NSPanel` quick-jump bar anchored below an Open/Save dialog.
@MainActor
public protocol QuickJumpBarControlling: AnyObject {
    var delegate: (any QuickJumpBarDelegate)? { get set }
    var isVisible: Bool { get }
    var currentQuery: String { get }

    /// Shows and attaches the quick-jump bar below `dialog`, displaying the initial scored entries.
    func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String)

    /// Repositions and/or resizes the bar to stay aligned beneath `dialog`.
    func updatePosition(for dialog: OpenSaveDialogInfo)

    /// Updates the displayed list of scored folder entries.
    func updateEntries(_ entries: [ScoredFolderEntry])

    /// Updates favorite path highlighting (star state) in the list.
    func updateFavoritePaths(_ favoritePaths: Set<String>)

    /// Shows or hides a subtle loading indicator while refreshing providers.
    func setLoading(_ isLoading: Bool)

    /// Displays or clears a non-modal inline status/error hint (e.g. permission needed or navigation failure).
    func setStatusMessage(_ message: String?, isError: Bool)

    /// Brings keyboard focus to the quick-jump bar's search field.
    func focusSearchField()

    /// Hides the quick-jump bar.
    func hide()
}

/// Events emitted by the macOS menu bar status item (`NSStatusItem`).
@MainActor
public protocol StatusBarDelegate: AnyObject {
    func statusBarDidToggleEnabled(_ controller: any StatusBarControlling)
    func statusBarDidRequestAccessibilityPermission(_ controller: any StatusBarControlling)
    func statusBarDidRequestOpenPreferences(_ controller: any StatusBarControlling)
    func statusBarDidRequestRefreshFolders(_ controller: any StatusBarControlling)
    func statusBarDidRequestQuit(_ controller: any StatusBarControlling)
}

/// Controls the macOS menu bar item (`NSStatusItem`) and its popover/menu.
@MainActor
public protocol StatusBarControlling: AnyObject {
    var delegate: (any StatusBarDelegate)? { get set }

    func setup()
    func update(
        isEnabled: Bool,
        isAccessibilityTrusted: Bool,
        activeDialog: OpenSaveDialogInfo?,
        providerStatuses: [ProviderStatusSummary]
    )
}

/// Controls the AppKit Preferences window.
@MainActor
public protocol PreferencesControlling: AnyObject {
    func showPreferences()
    func closePreferences()
    func updateAccessibilityStatus(isTrusted: Bool)
    func updateProviderStatuses(_ statuses: [ProviderStatusSummary])
}
