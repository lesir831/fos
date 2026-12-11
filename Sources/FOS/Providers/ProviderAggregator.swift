import Foundation

/// Aggregates, ranks, deduplicates, and caches open folders across Finder, Bloom, QSpace,
/// user Favorites, and Recent folders.
///
/// Design guarantees:
/// - Queries all enabled and currently running providers concurrently via `withTaskGroup`,
///   never invoking providers that are disabled or not running.
/// - Deterministic active-first & source-priority ranking aligned with `FuzzyMatcher.defaultOrder`.
/// - Cross-manager path deduplication using `FolderEntry.merging(secondarySource:isActive:)`
///   so folders open in multiple managers appear once with secondary badge sources preserved.
/// - Appends `.favorite` and `.recent` folders with lower rank than live open windows (and merges
///   them into `secondarySources` if already present from a live manager or favorite).
/// - Short-TTL cache (default 400ms) keyed by `(enabledKinds, favorites, recents)` plus explicit
///   `refreshAllFolders(...)` / `invalidateCache()` and synchronous `providerStatuses(...)` for UI.
public final class ProviderAggregator: FolderAggregating, @unchecked Sendable {
    public static let defaultCacheTTL: TimeInterval = 0.4

    public let providers: [any FileManagerProvider]

    private let cacheTTL: TimeInterval
    private let now: @Sendable () -> Date
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var cachedSnapshot: CachedSnapshot?
    private var lastOpenCountsByKind: [FileManagerKind: Int] = [:]
    private var lastEntriesByProviderIndex: [Int: [FolderEntry]] = [:]
    private nonisolated(unsafe) var consentObserver: NSObjectProtocol?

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
        now: @escaping @Sendable () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default
    ) {
        self.providers = providers
        self.cacheTTL = max(0, cacheTTL)
        self.now = now
        self.notificationCenter = notificationCenter

        self.consentObserver = notificationCenter.addObserver(
            forName: .fosAutomationPermissionDidResolve,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateCache()
        }
    }

    deinit {
        if let consentObserver {
            notificationCenter.removeObserver(consentObserver)
        }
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
            bypassCache: false
        )
    }

    /// Forces a fresh live fetch across all enabled running providers, bypassing and refreshing the TTL cache.
    public func refreshAllFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL] = [],
        recents: [URL] = []
    ) async -> [FolderEntry] {
        await fetchFolders(
            enabledKinds: enabledKinds,
            favorites: favorites,
            recents: recents,
            bypassCache: true,
            onPartialUpdate: nil
        )
    }

    /// Forces a fresh live fetch across all enabled running providers while streaming progressive
    /// merged results as each individual provider finishes — ensuring fast providers (e.g. Finder ~12ms)
    /// are never blocked behind slower providers.
    public func refreshAllFoldersStreaming(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL] = [],
        recents: [URL] = [],
        onPartialUpdate: (@Sendable ([FolderEntry]) -> Void)? = nil
    ) async -> [FolderEntry] {
        await fetchFolders(
            enabledKinds: enabledKinds,
            favorites: favorites,
            recents: recents,
            bypassCache: true,
            onPartialUpdate: onPartialUpdate
        )
    }

    /// Synchronously builds a ranked `[FolderEntry]` snapshot (< 0.1ms, zero IPC) from the most recent
    /// per-provider live results for currently running enabled file managers, combined with current
    /// `favorites` and `recents`. Enables 0ms zero-spinner display the instant a dialog opens.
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

    /// Clears the short-TTL snapshot cache so the next fetch queries providers live.
    public func invalidateCache() {
        lock.withLock {
            cachedSnapshot = nil
        }
    }

    /// Returns a synchronous runtime status summary for every registered file manager provider,
    /// suitable for Menu Bar and Preferences UI updates.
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

    // MARK: - Aggregation Pipeline

    private func fetchFolders(
        enabledKinds: Set<FileManagerKind>,
        favorites: [URL],
        recents: [URL],
        bypassCache: Bool,
        onPartialUpdate: (@Sendable ([FolderEntry]) -> Void)? = nil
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

        if !bypassCache && cacheTTL > 0 {
            let currentTime = now()
            if let hit: [FolderEntry] = lock.withLock({
                guard let snapshot = cachedSnapshot,
                      snapshot.key == cacheKey,
                      currentTime.timeIntervalSince(snapshot.timestamp) < cacheTTL else {
                    return nil
                }
                return snapshot.entries
            }) {
                return hit
            }
        }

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

        let allProviderKinds = providers.map(\.kind)

        // Seed partial results with previously cached entries for active providers so progressive
        // updates never temporarily drop a sibling provider's folders while it is still querying.
        var progressiveResults: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = lock.withLock {
            var seeded: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = [:]
            for (idx, provider) in activeProviders {
                if let previous = lastEntriesByProviderIndex[idx] {
                    seeded[idx] = (provider.kind, previous)
                }
            }
            return seeded
        }

        // Fetch all enabled running providers concurrently, streaming partial updates as each completes.
        var resultsByProviderIndex: [Int: (kind: FileManagerKind, entries: [FolderEntry])] = [:]
        var completedCount = 0
        let totalActiveCount = activeProviders.count

        await withTaskGroup(of: (Int, FileManagerKind, [FolderEntry]).self) { group in
            for (idx, provider) in activeProviders {
                group.addTask {
                    let entries = await provider.fetchOpenFolders()
                    return (idx, provider.kind, entries)
                }
            }
            for await (idx, kind, entries) in group {
                completedCount += 1
                resultsByProviderIndex[idx] = (kind, entries)
                progressiveResults[idx] = (kind, entries)
                if !Task.isCancelled {
                    lock.withLock {
                        lastEntriesByProviderIndex[idx] = entries
                    }
                    if let onPartialUpdate, completedCount < totalActiveCount {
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
