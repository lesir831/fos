import AppKit
import Foundation

/// Detailed result of a single file manager provider fetch, distinguishing definitive
/// non-error completions (including confirmed 0-window states) from transient failures
/// (e.g. pending/denied TCC, timeout, cancellation) so `ProviderAggregator` only marks a
/// provider clean on non-cancelled, non-error completions.
public struct ProviderFetchOutcome: Sendable {
    public let entries: [FolderEntry]
    public let isDefinitive: Bool

    public init(entries: [FolderEntry], isDefinitive: Bool) {
        self.entries = entries
        self.isDefinitive = isDefinitive
    }
}

/// Optional refinement adopted by concrete providers (`FinderProvider`, `QSpaceProvider`,
/// `BloomProvider`) to surface definitive vs transient-error completion status without
/// altering `FileManagerProvider`'s public protocol contract.
public protocol DetailedFileManagerProvider: FileManagerProvider {
    func fetchOpenFoldersDetailed() async -> ProviderFetchOutcome
}

/// Aggregates, ranks, deduplicates, coalesces, and caches open folders across Finder, Bloom, QSpace,
/// user Favorites, and Recent folders.
///
/// Design guarantees:
/// - Queries all enabled and currently running providers concurrently via `withTaskGroup`,
///   never invoking providers that are disabled or not running.
/// - Per-provider in-flight fetch coalescing: concurrent callers (`AppDelegate` + `OutOfProcessStatusBarController`)
///   share an active live fetch rather than firing colliding AppleEvents against the same target app.
/// - Smart per-provider dirty + freshness tracking (`lastRefreshedAtByKind`, `dirtyProviders`): automatically
///   marks providers dirty on `FileManagerAXWatcher` events, `NSWorkspace` deactivate/launch/terminate,
///   system wake, screen unlock, and TCC resolution. When `forceRefresh: false` and all running providers
///   are clean and refreshed within `< 1.0s`, skips the redundant live AE burst in `< 0.1ms`.
/// - Zero-IPC `< 0.15ms` synchronous `cachedEntriesSnapshot(...)` backed by `RunningAppStateCache`.
/// - Deterministic active-first & source-priority ranking aligned with `FuzzyMatcher.defaultOrder`.
/// - Cross-manager path deduplication using `FolderEntry.merging(secondarySource:isActive:)`
///   so folders open in multiple managers appear once with secondary badge sources preserved.
public final class ProviderAggregator: FolderAggregating, @unchecked Sendable {
    public static let defaultCacheTTL: TimeInterval = 1.0
    public static let defaultFreshRefreshWindow: TimeInterval = 1.0

    public let providers: [any FileManagerProvider]

    private let cacheTTL: TimeInterval
    private let freshRefreshWindow: TimeInterval
    private let now: @Sendable () -> Date
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter?
    private let distributedNotificationCenter: NotificationCenter?
    private let lock = NSLock()

    private var cachedSnapshot: CachedSnapshot?
    private var lastOpenCountsByKind: [FileManagerKind: Int] = [:]
    private var lastEntriesByProviderIndex: [Int: [FolderEntry]] = [:]
    private var lastRefreshedAtByKind: [FileManagerKind: Date] = [:]
    private var dirtyProviders: Set<FileManagerKind> = Set(FileManagerKind.fileManagerApps)
    private var dirtyGenerationByKind: [FileManagerKind: UInt64] = [:]
    private var inFlightFetchesByProviderIndex: [Int: SharedProviderFetch] = [:]

    private nonisolated(unsafe) var defaultCenterObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []

    private struct CacheKey: Equatable {
        let enabledKinds: Set<FileManagerKind>
        let favoritePaths: [String]
        let recentPaths: [String]
    }

    private struct CachedSnapshot {
        let key: CacheKey
        let timestamp: Date
        let entries: [FolderEntry]
    }

    public init(
        providers: [any FileManagerProvider] = [
            FinderProvider(),
            BloomProvider(),
            QSpaceProvider()
        ],
        cacheTTL: TimeInterval = ProviderAggregator.defaultCacheTTL,
        freshRefreshWindow: TimeInterval = ProviderAggregator.defaultFreshRefreshWindow,
        now: @escaping @Sendable () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        distributedNotificationCenter: NotificationCenter? = DistributedNotificationCenter.default()
    ) {
        self.providers = providers
        self.cacheTTL = max(0, cacheTTL)
        self.freshRefreshWindow = max(0, freshRefreshWindow)
        self.now = now
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.distributedNotificationCenter = distributedNotificationCenter

        installObservers()
    }

    deinit {
        for token in defaultCenterObservers {
            notificationCenter.removeObserver(token)
        }
        if let wsCenter = workspaceNotificationCenter {
            for token in workspaceObservers {
                wsCenter.removeObserver(token)
            }
        }
        if let dnc = distributedNotificationCenter {
            for token in distributedObservers {
                dnc.removeObserver(token)
            }
        }
    }

    // MARK: - Dirty State & Freshness Inspection

    /// Marks a specific file manager kind dirty and clears the short-TTL snapshot so the next
    /// refresh queries that provider live.
    public func markDirty(_ kind: FileManagerKind) {
        guard kind.isExternalFileManager else { return }
        lock.withLock {
            dirtyProviders.insert(kind)
            dirtyGenerationByKind[kind, default: 0] &+= 1
            cachedSnapshot = nil
        }
    }

    /// Marks every external file manager provider dirty and clears the short-TTL snapshot.
    public func markAllDirty() {
        lock.withLock {
            for kind in FileManagerKind.fileManagerApps {
                dirtyProviders.insert(kind)
                dirtyGenerationByKind[kind, default: 0] &+= 1
            }
            cachedSnapshot = nil
        }
    }

    /// Read-only snapshot of file manager kinds currently marked dirty.
    public var dirtyProviderKinds: Set<FileManagerKind> {
        lock.withLock { dirtyProviders }
    }

    /// Most recent successful refresh timestamp for `kind`, if any.
    public func lastRefreshedTimestamp(for kind: FileManagerKind) -> Date? {
        lock.withLock { lastRefreshedAtByKind[kind] }
    }

    // MARK: - FolderAggregating

    public func fetchAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL],
        recents: [URL]
    ) async -> [FolderEntry] {
        await fetchFolders(
            enabledKinds: enabledKinds,
            favorites: favorites,
            recents: recents,
            mode: .ttlCached,
            onPartialUpdate: nil
        )
    }

    /// Fetches live folders across enabled running providers (coalescing concurrent calls).
    /// When `forceRefresh` is `false` and all active running providers are clean and refreshed
    /// within `freshRefreshWindow` (`< 1.0s`), returns the warm snapshot immediately with zero AEs.
    public func refreshAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL] = [],
        recents: [URL] = [],
        forceRefresh: Bool = true
    ) async -> [FolderEntry] {
        await fetchFolders(
            enabledKinds: enabledKinds,
            favorites: favorites,
            recents: recents,
            mode: forceRefresh ? .forcedLive : .smartFreshness,
            onPartialUpdate: nil
        )
    }

    /// Fetches live folders across enabled running providers while streaming progressive merged
    /// results as each provider completes (coalescing concurrent calls).
    /// When `forceRefresh` is `false` and all active running providers are clean and refreshed
    /// within `freshRefreshWindow` (`< 1.0s`), skips the redundant AE burst and returns immediately.
    public func refreshAllFoldersStreaming(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL] = [],
        recents: [URL] = [],
        forceRefresh: Bool = true,
        onPartialUpdate: (@Sendable ([FolderEntry]) -> Void)? = nil
    ) async -> [FolderEntry] {
        await fetchFolders(
            enabledKinds: enabledKinds,
            favorites: favorites,
            recents: recents,
            mode: forceRefresh ? .forcedLive : .smartFreshness,
            onPartialUpdate: onPartialUpdate
        )
    }

    /// Synchronously builds a ranked `[FolderEntry]` snapshot (`< 0.15ms`, zero IPC via `RunningAppStateCache`)
    /// from the most recent per-provider live results for currently running enabled file managers,
    /// combined with current `favorites` and `recents`.
    public func cachedEntriesSnapshot(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL] = [],
        recents: [URL] = []
    ) -> [FolderEntry] {
        let normalizedFavoriteURLs = enabledKinds.contains(.favorite)
            ? Self.normalizeStaticURLs(favorites)
            : []
        let normalizedRecentURLs = enabledKinds.contains(.recent)
            ? Self.normalizeStaticURLs(recents)
            : []

        let activeRunningIndices: [(index: Int, kind: FileManagerKind)] = providers.enumerated().compactMap { idx, provider in
            guard enabledKinds.contains(provider.kind), provider.isRunning else { return nil }
            return (idx, provider.kind)
        }

        let perProviderSnapshot: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = lock.withLock {
            var map: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = [:]
            for (idx, kind) in activeRunningIndices {
                if let entries = lastEntriesByProviderIndex[idx], !entries.isEmpty {
                    map[idx] = (kind, entries)
                }
            }
            return map
        }

        let (merged, _, _) = Self.mergeAndRank(
            allProviderKinds: providers.map(\.kind),
            resultsByProviderIndex: perProviderSnapshot,
            normalizedFavoriteURLs: normalizedFavoriteURLs,
            normalizedRecentURLs: normalizedRecentURLs
        )
        return merged
    }

    /// Clears the short-TTL snapshot cache and marks all providers dirty so the next fetch queries live.
    public func invalidateCache() {
        markAllDirty()
    }

    /// Returns a synchronous runtime status summary for every registered file manager provider,
    /// suitable for Menu Bar and Preferences UI updates (zero-IPC hot path via `RunningAppStateCache`).
    public func providerStatuses(
        enabledKinds: Set<FileManagerKind> = FileManagerKind.defaultEnabled
    ) -> [ProviderStatusSummary] {
        let countsSnapshot = lock.withLock { lastOpenCountsByKind }

        return providers.map { provider in
            let running = provider.isRunning
            let enabled = enabledKinds.contains(provider.kind)
            let count = (running && enabled) ? (countsSnapshot[provider.kind] ?? 0) : 0
            return ProviderStatusSummary(
                kind: provider.kind,
                isInstalled: provider.isInstalled,
                isRunning: running,
                isEnabled: enabled,
                openFolderCount: count
            )
        }
    }

    // MARK: - System Lifecycle Observers

    private func installObservers() {
        let consentToken = notificationCenter.addObserver(
            forName: .fosAutomationPermissionDidResolve,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateCache()
        }
        let axActivityToken = notificationCenter.addObserver(
            forName: .fosFileManagerActivityDidOccur,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            if let rawKind = notification.userInfo?[FileManagerAXWatcher.activityKindUserInfoKey] as? String,
               let kind = FileManagerKind(rawValue: rawKind) {
                self?.markDirty(kind)
            } else {
                self?.markAllDirty()
            }
        }
        defaultCenterObservers = [consentToken, axActivityToken]

        if let wsCenter = workspaceNotificationCenter {
            let appEventHandler: @Sendable (Notification) -> Void = { [weak self] notification in
                let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                    ?? (notification.userInfo?["bundleIdentifier"] as? String)
                guard let bundleID, let kind = FileManagerKind.from(bundleIdentifier: bundleID) else {
                    return
                }
                self?.markDirty(kind)
            }
            let wakeHandler: @Sendable (Notification) -> Void = { [weak self] _ in
                self?.markAllDirty()
            }
            workspaceObservers = [
                wsCenter.addObserver(
                    forName: NSWorkspace.didDeactivateApplicationNotification,
                    object: nil,
                    queue: nil,
                    using: appEventHandler
                ),
                wsCenter.addObserver(
                    forName: NSWorkspace.didLaunchApplicationNotification,
                    object: nil,
                    queue: nil,
                    using: appEventHandler
                ),
                wsCenter.addObserver(
                    forName: NSWorkspace.didTerminateApplicationNotification,
                    object: nil,
                    queue: nil,
                    using: appEventHandler
                ),
                wsCenter.addObserver(
                    forName: NSWorkspace.didWakeNotification,
                    object: nil,
                    queue: nil,
                    using: wakeHandler
                ),
                wsCenter.addObserver(
                    forName: NSWorkspace.screensDidWakeNotification,
                    object: nil,
                    queue: nil,
                    using: wakeHandler
                )
            ]
        }

        if let dnc = distributedNotificationCenter {
            distributedObservers = [
                dnc.addObserver(
                    forName: Notification.Name("com.apple.screenIsUnlocked"),
                    object: nil,
                    queue: nil
                ) { [weak self] _ in
                    self?.markAllDirty()
                }
            ]
        }
    }

    // MARK: - Aggregation Pipeline

    private enum FetchMode {
        /// Honors `cacheTTL` + `cacheKey` + clean dirty state (`fetchAllFolders`).
        case ttlCached
        /// Skips querying providers that are clean & refreshed within `freshRefreshWindow` (`forceRefresh: false`).
        case smartFreshness
        /// Queries all active running providers live (coalesced with any in-flight fetch) (`forceRefresh: true`).
        case forcedLive
    }

    private func fetchFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL],
        recents: [URL],
        mode: FetchMode,
        onPartialUpdate: (@Sendable ([FolderEntry]) -> Void)?
    ) async -> [FolderEntry] {
        let normalizedFavoriteURLs = enabledKinds.contains(.favorite)
            ? Self.normalizeStaticURLs(favorites)
            : []
        let normalizedRecentURLs = enabledKinds.contains(.recent)
            ? Self.normalizeStaticURLs(recents)
            : []

        let cacheKey = CacheKey(
            enabledKinds: enabledKinds,
            favoritePaths: normalizedFavoriteURLs.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) },
            recentPaths: normalizedRecentURLs.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }
        )

        // Select enabled, currently running external file manager providers and purge closed providers' cached entries.
        var nonRunningIndices: [Int] = []
        let activeProviders: [(index: Int, provider: any FileManagerProvider)] = providers.enumerated().compactMap { idx, provider in
            if !provider.isRunning {
                nonRunningIndices.append(idx)
                return nil
            }
            guard enabledKinds.contains(provider.kind) else { return nil }
            return (idx, provider)
        }
        if !nonRunningIndices.isEmpty {
            lock.withLock {
                for idx in nonRunningIndices {
                    lastEntriesByProviderIndex.removeValue(forKey: idx)
                }
            }
        }

        let currentTime = now()

        if mode == .ttlCached && cacheTTL > 0 {
            let activeKinds = Set(activeProviders.map { $0.provider.kind })
            if let hit: [FolderEntry] = lock.withLock({
                guard let snapshot = cachedSnapshot,
                      snapshot.key == cacheKey,
                      currentTime.timeIntervalSince(snapshot.timestamp) < cacheTTL else {
                    return nil
                }
                if activeKinds.contains(where: { dirtyProviders.contains($0) }) {
                    return nil
                }
                return snapshot.entries
            }) {
                return hit
            }
        }

        let allProviderKinds = providers.map(\.kind)

        // Determine which active providers need a live query vs can reuse clean fresh cached entries.
        var resultsByProviderIndex: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = [:]
        var progressiveResults: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = [:]
        var providersToQuery: [(index: Int, provider: any FileManagerProvider)] = []

        lock.withLock {
            for (idx, provider) in activeProviders {
                let cached = lastEntriesByProviderIndex[idx]
                if let cached {
                    progressiveResults[idx] = (provider.kind, cached)
                }

                if mode == .smartFreshness && freshRefreshWindow > 0 {
                    let isDirty = dirtyProviders.contains(provider.kind)
                    let lastRefreshed = lastRefreshedAtByKind[provider.kind]
                    let isFresh = lastRefreshed.map { currentTime.timeIntervalSince($0) < freshRefreshWindow } ?? false
                    if !isDirty && isFresh, let cached {
                        resultsByProviderIndex[idx] = (provider.kind, cached)
                        continue
                    }
                }
                providersToQuery.append((idx, provider))
            }
        }

        // Fast zero-AE exit when `forceRefresh == false` and every running provider is clean & fresh.
        if providersToQuery.isEmpty {
            let (mergedEntries, freshCounts, hasLiveEntries) = Self.mergeAndRank(
                allProviderKinds: allProviderKinds,
                resultsByProviderIndex: resultsByProviderIndex,
                normalizedFavoriteURLs: normalizedFavoriteURLs,
                normalizedRecentURLs: normalizedRecentURLs
            )
            let shouldCacheSnapshot = cacheTTL > 0 && (activeProviders.isEmpty || hasLiveEntries)
            if !Task.isCancelled {
                lock.withLock {
                    for (kind, count) in freshCounts {
                        lastOpenCountsByKind[kind] = count
                    }
                    if shouldCacheSnapshot {
                        cachedSnapshot = CachedSnapshot(
                            key: cacheKey,
                            timestamp: currentTime,
                            entries: mergedEntries
                        )
                    }
                }
            }
            return mergedEntries
        }

        // Fetch all needed providers concurrently, coalescing with any already in-flight fetch per provider index.
        var completedCount = 0
        let totalQueryCount = providersToQuery.count

        await withTaskGroup(of: (Int, FileManagerKind, [FolderEntry]).self) { group in
            for (idx, provider) in providersToQuery {
                group.addTask { [weak self] in
                    guard let self else {
                        return (idx, provider.kind, [])
                    }
                    let entries = await self.coalescedFetch(providerIndex: idx, provider: provider)
                    return (idx, provider.kind, entries)
                }
            }
            for await (idx, kind, entries) in group {
                completedCount += 1
                resultsByProviderIndex[idx] = (kind, entries)
                progressiveResults[idx] = (kind, entries)
                if !Task.isCancelled {
                    if let onPartialUpdate, completedCount < totalQueryCount {
                        let (partialMerged, partialCounts, _) = Self.mergeAndRank(
                            allProviderKinds: allProviderKinds,
                            resultsByProviderIndex: progressiveResults,
                            normalizedFavoriteURLs: normalizedFavoriteURLs,
                            normalizedRecentURLs: normalizedRecentURLs
                        )
                        lock.withLock {
                            for (k, c) in partialCounts {
                                lastOpenCountsByKind[k] = c
                            }
                        }
                        onPartialUpdate(partialMerged)
                    }
                }
            }
        }

        let (mergedEntries, freshCounts, hasLiveEntries) = Self.mergeAndRank(
            allProviderKinds: allProviderKinds,
            resultsByProviderIndex: resultsByProviderIndex,
            normalizedFavoriteURLs: normalizedFavoriteURLs,
            normalizedRecentURLs: normalizedRecentURLs
        )

        let finishedAt = now()
        // Never cache transient empty live results when enabled file managers are running
        // (e.g., while Automation TCC consent is pending or recovering).
        let shouldCacheSnapshot = cacheTTL > 0 && (activeProviders.isEmpty || hasLiveEntries)
        if !Task.isCancelled {
            lock.withLock {
                for (kind, count) in freshCounts {
                    lastOpenCountsByKind[kind] = count
                }
                if shouldCacheSnapshot {
                    cachedSnapshot = CachedSnapshot(
                        key: cacheKey,
                        timestamp: finishedAt,
                        entries: mergedEntries
                    )
                } else {
                    cachedSnapshot = nil
                }
            }
        }

        return mergedEntries
    }

    // MARK: - Per-Provider In-Flight Fetch Coalescing

    private func coalescedFetch(
        providerIndex: Int,
        provider: any FileManagerProvider
    ) async -> [FolderEntry] {
        if Task.isCancelled {
            return []
        }

        let waiterID = UUID()
        let shared: SharedProviderFetch = lock.withLock {
            if let existing = inFlightFetchesByProviderIndex[providerIndex],
               existing.reserveWaiter(id: waiterID) {
                return existing
            }
            let startGen = dirtyGenerationByKind[provider.kind, default: 0]
            let created = SharedProviderFetch(startGeneration: startGen, initialWaiterID: waiterID)
            inFlightFetchesByProviderIndex[providerIndex] = created
            let task = Task.detached(priority: .userInitiated) { [weak self, provider, created] in
                let outcome: ProviderFetchOutcome
                if let detailed = provider as? any DetailedFileManagerProvider {
                    outcome = await detailed.fetchOpenFoldersDetailed()
                } else {
                    let entries = await provider.fetchOpenFolders()
                    outcome = ProviderFetchOutcome(entries: entries, isDefinitive: true)
                }
                self?.completeSharedFetch(
                    providerIndex: providerIndex,
                    kind: provider.kind,
                    shared: created,
                    outcome: outcome,
                    wasCancelled: Task.isCancelled
                )
            }
            created.attachTask(task)
            return created
        }

        return await shared.waitForResult(waiterID: waiterID) { [weak self, shared] in
            self?.removeSharedFetchIfMatching(providerIndex: providerIndex, token: shared.token)
        }
    }

    private func completeSharedFetch(
        providerIndex: Int,
        kind: FileManagerKind,
        shared: SharedProviderFetch,
        outcome: ProviderFetchOutcome,
        wasCancelled: Bool
    ) {
        let finishedAt = now()
        lock.withLock {
            if inFlightFetchesByProviderIndex[providerIndex]?.token == shared.token {
                inFlightFetchesByProviderIndex.removeValue(forKey: providerIndex)
            }
            if !wasCancelled && outcome.isDefinitive {
                lastEntriesByProviderIndex[providerIndex] = outcome.entries
                lastRefreshedAtByKind[kind] = finishedAt
                // Only clear dirty flag if no new dirty event arrived while this fetch was in flight.
                let currentGen = dirtyGenerationByKind[kind, default: 0]
                if currentGen == shared.startGeneration {
                    dirtyProviders.remove(kind)
                }
            }
        }
        shared.complete(with: outcome.entries)
    }

    private func removeSharedFetchIfMatching(providerIndex: Int, token: UUID) {
        lock.withLock {
            if inFlightFetchesByProviderIndex[providerIndex]?.token == token {
                inFlightFetchesByProviderIndex.removeValue(forKey: providerIndex)
            }
        }
    }

    // MARK: - Merge & Rank

    private static func mergeAndRank(
        allProviderKinds: [FileManagerKind],
        resultsByProviderIndex: [Int: (kind: FileManagerKind, entries: [FolderEntry])],
        normalizedFavoriteURLs: [URL],
        normalizedRecentURLs: [URL]
    ) -> (entries: [FolderEntry], countsByKind: [FileManagerKind: Int], hasLiveEntries: Bool) {
        var freshCounts: [FileManagerKind: Int] = [:]
        for kind in allProviderKinds {
            freshCounts[kind] = 0
        }

        var rawLiveEntries: [(entry: FolderEntry, discoveryOrder: Int)] = []
        var discoveryOrder = 0

        for idx in resultsByProviderIndex.keys.sorted() {
            guard let (kind, entries) = resultsByProviderIndex[idx] else { continue }
            let uniquePathsForKind = Set(entries.map(\.path))
            freshCounts[kind] = (freshCounts[kind] ?? 0) + uniquePathsForKind.count
            for entry in entries {
                rawLiveEntries.append((entry, discoveryOrder))
                discoveryOrder += 1
            }
        }

        // Deterministic live ordering BEFORE deduplication:
        // active entries first -> source.sortPriority (Finder < Bloom < QSpace) -> per-provider rank -> discovery order.
        rawLiveEntries.sort { lhs, rhs in
            let l = lhs.entry
            let r = rhs.entry
            if l.isActive != r.isActive {
                return l.isActive
            }
            if l.source.sortPriority != r.source.sortPriority {
                return l.source.sortPriority < r.source.sortPriority
            }
            if l.rank != r.rank {
                return l.rank < r.rank
            }
            return lhs.discoveryOrder < rhs.discoveryOrder
        }

        var mergedEntries: [FolderEntry] = []
        mergedEntries.reserveCapacity(rawLiveEntries.count + normalizedFavoriteURLs.count + normalizedRecentURLs.count)
        var indexByPath: [String: Int] = [:]

        // 1. Deduplicate live open folders, preserving secondary source badges.
        for (entry, _) in rawLiveEntries {
            if let existingIdx = indexByPath[entry.path] {
                var updated = mergedEntries[existingIdx].merging(
                    secondarySource: entry.source,
                    isActive: entry.isActive
                )
                for extra in entry.secondarySources {
                    updated = updated.merging(secondarySource: extra)
                }
                mergedEntries[existingIdx] = updated
            } else {
                let normalizedRank = mergedEntries.count
                indexByPath[entry.path] = normalizedRank
                mergedEntries.append(
                    FolderEntry(
                        url: entry.url,
                        displayName: entry.displayName,
                        source: entry.source,
                        sourceBundleID: entry.sourceBundleID,
                        windowTitle: entry.windowTitle,
                        isActive: entry.isActive,
                        rank: normalizedRank,
                        secondarySources: entry.secondarySources,
                        timestamp: entry.timestamp
                    )
                )
            }
        }

        // 2. Append user favorites with strictly lower rank than live open windows.
        let favoriteBaseRank = max(mergedEntries.count, 10_000)
        for (favIdx, url) in normalizedFavoriteURLs.enumerated() {
            let candidate = FolderEntry(
                url: url,
                source: .favorite,
                isActive: false,
                rank: favoriteBaseRank + favIdx
            )
            if let existingIdx = indexByPath[candidate.path] {
                mergedEntries[existingIdx] = mergedEntries[existingIdx].merging(secondarySource: .favorite)
            } else {
                indexByPath[candidate.path] = mergedEntries.count
                mergedEntries.append(candidate)
            }
        }

        // 3. Append recent folders with strictly lower rank than live open windows and favorites.
        let recentBaseRank = max(mergedEntries.count + 10_000, 20_000)
        for (recentIdx, url) in normalizedRecentURLs.enumerated() {
            let candidate = FolderEntry(
                url: url,
                source: .recent,
                isActive: false,
                rank: recentBaseRank + recentIdx
            )
            if let existingIdx = indexByPath[candidate.path] {
                mergedEntries[existingIdx] = mergedEntries[existingIdx].merging(secondarySource: .recent)
            } else {
                indexByPath[candidate.path] = mergedEntries.count
                mergedEntries.append(candidate)
            }
        }

        return (mergedEntries, freshCounts, !rawLiveEntries.isEmpty)
    }

    private static func normalizeStaticURLs(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        var seen: Set<String> = []
        for url in urls {
            guard url.isFileURL else { continue }
            let standardized = url.standardizedFileURL
            let normalizedPath = FolderEntry.normalizePath(standardized.path(percentEncoded: false))
            if seen.insert(normalizedPath).inserted {
                result.append(URL(fileURLWithPath: normalizedPath, isDirectory: true))
            }
        }
        return result
    }
}

// MARK: - Lock-Protected Coalesced Provider Fetch State

private final class SharedProviderFetch: @unchecked Sendable {
    let token = UUID()
    let startGeneration: UInt64

    private let lock = NSLock()
    private var activeWaiterIDs: Set<UUID>
    private var cancelledWaiterIDs: Set<UUID> = []
    private var continuations: [UUID: CheckedContinuation<[FolderEntry], Never>] = [:]
    private var completedResult: [FolderEntry]?
    private var task: Task<Void, Never>?
    private var isClosed = false

    init(startGeneration: UInt64, initialWaiterID: UUID) {
        self.startGeneration = startGeneration
        self.activeWaiterIDs = [initialWaiterID]
    }

    func attachTask(_ task: Task<Void, Never>) {
        let shouldCancel: Bool = lock.withLock {
            self.task = task
            return isClosed && completedResult == nil
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func reserveWaiter(id: UUID) -> Bool {
        lock.withLock {
            guard !isClosed else { return false }
            activeWaiterIDs.insert(id)
            return true
        }
    }

    func waitForResult(
        waiterID: UUID,
        onAllWaitersCancelled: @escaping @Sendable () -> Void
    ) async -> [FolderEntry] {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: [FolderEntry]? = lock.withLock {
                    if let result = completedResult {
                        activeWaiterIDs.remove(waiterID)
                        return result
                    }
                    if cancelledWaiterIDs.remove(waiterID) != nil {
                        return []
                    }
                    continuations[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let (contToResume, taskToCancel, shouldEvict): (CheckedContinuation<[FolderEntry], Never>?, Task<Void, Never>?, Bool) = lock.withLock {
                guard completedResult == nil else {
                    return (nil, nil, false)
                }
                activeWaiterIDs.remove(waiterID)
                let cont = continuations.removeValue(forKey: waiterID)
                if cont == nil {
                    cancelledWaiterIDs.insert(waiterID)
                }
                if activeWaiterIDs.isEmpty && !isClosed {
                    isClosed = true
                    return (cont, task, true)
                }
                return (cont, nil, false)
            }
            contToResume?.resume(returning: [])
            if let taskToCancel {
                taskToCancel.cancel()
            }
            if shouldEvict {
                onAllWaitersCancelled()
            }
        }
    }

    func complete(with entries: [FolderEntry]) {
        let pendingContinuations: [CheckedContinuation<[FolderEntry], Never>] = lock.withLock {
            guard completedResult == nil else { return [] }
            completedResult = entries
            isClosed = true
            let all = Array(continuations.values)
            continuations.removeAll()
            activeWaiterIDs.removeAll()
            cancelledWaiterIDs.removeAll()
            task = nil
            return all
        }
        for cont in pendingContinuations {
            cont.resume(returning: entries)
        }
    }
}
