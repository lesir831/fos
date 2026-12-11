import Foundation

/// A single navigable folder discovered from a file manager, favorite list, or recent history.
public struct FolderEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let url: URL
    public let path: String
    public let displayName: String
    public let source: FileManagerKind
    public let sourceBundleID: String?
    public let windowTitle: String?
    public let isActive: Bool
    public let rank: Int
    public let secondarySources: [FileManagerKind]
    public let timestamp: Date?

    /// Creates a normalized `FolderEntry` from a file URL.
    public init(
        id: String? = nil,
        url: URL,
        displayName: String? = nil,
        source: FileManagerKind,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        isActive: Bool = false,
        rank: Int = 0,
        secondarySources: [FileManagerKind] = [],
        timestamp: Date? = nil
    ) {
        let standardizedURL = url.standardizedFileURL
        let normalizedPath = Self.normalizePath(standardizedURL.path(percentEncoded: false))
        let resolvedDisplayName = Self.resolveDisplayName(explicit: displayName, path: normalizedPath, url: standardizedURL)

        self.url = URL(fileURLWithPath: normalizedPath, isDirectory: true)
        self.path = normalizedPath
        self.displayName = resolvedDisplayName
        self.source = source
        self.sourceBundleID = sourceBundleID ?? source.bundleIdentifiers.first
        self.windowTitle = windowTitle
        self.isActive = isActive
        self.rank = rank
        self.secondarySources = secondarySources
        self.timestamp = timestamp
        self.id = id ?? "\(source.rawValue)::\(normalizedPath)"
    }

    /// Path with the current user's home directory replaced by `~` for concise UI display.
    public var abbreviatedPath: String {
        Self.abbreviatePath(path)
    }

    /// Parent directory path (abbreviated with `~`) for subtitle display under `displayName`.
    public var abbreviatedParentPath: String {
        let parent = (path as NSString).deletingLastPathComponent
        if parent.isEmpty {
            return path
        }
        return Self.abbreviatePath(parent)
    }

    /// All sources referencing this folder (primary source first, followed by deduplicated secondary sources).
    public var allSources: [FileManagerKind] {
        var result: [FileManagerKind] = [source]
        for extra in secondarySources where !result.contains(extra) {
            result.append(extra)
        }
        return result
    }

    /// Returns a copy with additional merged sources or updated active/rank state.
    public func merging(secondarySource: FileManagerKind, isActive additionalActive: Bool = false) -> FolderEntry {
        var merged = secondarySources
        if secondarySource != source && !merged.contains(secondarySource) {
            merged.append(secondarySource)
        }
        return FolderEntry(
            id: id,
            url: url,
            displayName: displayName,
            source: source,
            sourceBundleID: sourceBundleID,
            windowTitle: windowTitle,
            isActive: isActive || additionalActive,
            rank: rank,
            secondarySources: merged,
            timestamp: timestamp
        )
    }

    /// Normalizes trailing slashes while preserving root `"/"`.
    public static func normalizePath(_ rawPath: String) -> String {
        guard !rawPath.isEmpty else { return "/" }
        if rawPath == "/" { return "/" }
        var trimmed = rawPath
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Abbreviates a POSIX path with `~` when inside the user's home directory.
    public static func abbreviatePath(_ posixPath: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let normalizedHome = normalizePath(homeDirectory)
        if posixPath == normalizedHome {
            return "~"
        }
        if posixPath.hasPrefix(normalizedHome + "/") {
            return "~" + String(posixPath.dropFirst(normalizedHome.count))
        }
        return posixPath
    }

    private static func resolveDisplayName(explicit: String?, path: String, url: URL) -> String {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        if path == "/" {
            return "/"
        }
        let last = url.lastPathComponent
        return last.isEmpty ? path : last
    }
}

/// A `FolderEntry` paired with fuzzy-match score and highlight ranges for UI rendering.
///
/// Range index contracts:
/// - `displayNameMatchedRanges`: valid `Range<String.Index>` indices into `entry.displayName`.
/// - `pathMatchedRanges`: valid `Range<String.Index>` indices into `entry.path`.
/// - `abbreviatedPathMatchedRanges`: valid `Range<String.Index>` indices into `entry.abbreviatedPath`.
public struct ScoredFolderEntry: Identifiable, Hashable, Sendable {
    public var id: String { entry.id }

    public let entry: FolderEntry
    public let score: Int
    public let displayNameMatchedRanges: [Range<String.Index>]
    public let pathMatchedRanges: [Range<String.Index>]
    public let abbreviatedPathMatchedRanges: [Range<String.Index>]

    public init(
        entry: FolderEntry,
        score: Int,
        displayNameMatchedRanges: [Range<String.Index>] = [],
        pathMatchedRanges: [Range<String.Index>] = [],
        abbreviatedPathMatchedRanges: [Range<String.Index>] = []
    ) {
        self.entry = entry
        self.score = score
        self.displayNameMatchedRanges = displayNameMatchedRanges
        self.pathMatchedRanges = pathMatchedRanges
        self.abbreviatedPathMatchedRanges = abbreviatedPathMatchedRanges
    }
}
