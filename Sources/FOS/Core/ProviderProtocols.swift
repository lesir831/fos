import Foundation

/// Reads currently open folder paths from a single macOS file manager (Finder, Bloom, or QSpace).
public protocol FileManagerProvider: Sendable {
    /// The file manager source handled by this provider.
    var kind: FileManagerKind { get }

    /// Whether any known bundle variant of this file manager is installed on the Mac.
    var isInstalled: Bool { get }

    /// Whether this file manager application is currently running.
    var isRunning: Bool { get }

    /// Fetches currently open folder entries in front-to-back / active-first order.
    /// Implementations should fail soft (log via `FOSLogger.providers` and return `[]`) rather than crashing or hanging.
    func fetchOpenFolders() async -> [FolderEntry]
}

/// Aggregates, deduplicates, and orders folders across enabled file managers, favorites, and recents.
public protocol FolderAggregating: Sendable {
    /// All registered file manager providers.
    var providers: [any FileManagerProvider] { get }

    /// Fetches folders across enabled file managers and favorites.
    func fetchAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL]
    ) async -> [FolderEntry]

    /// Fetches folders across enabled file managers, favorites, and recently jumped folders.
    func fetchAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL],
        recents: [URL]
    ) async -> [FolderEntry]
}

public extension FolderAggregating {
    func fetchAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL]
    ) async -> [FolderEntry] {
        await fetchAllFolders(enabledKinds: enabledKinds, favorites: favorites, recents: [])
    }
}
