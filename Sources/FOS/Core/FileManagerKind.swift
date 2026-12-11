import AppKit
import Foundation

/// Sendable sRGB color specification for source badges and accents.
public struct BadgeColor: Equatable, Hashable, Codable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// Converts to an AppKit `NSColor` in sRGB color space.
    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

/// Supported folder sources surfaced by FOS in Open/Save quick-jump lists.
public enum FileManagerKind: String, CaseIterable, Codable, Hashable, Sendable {
    case finder
    case bloom
    case qspace
    case favorite
    case recent

    /// File manager applications queried live for open windows, tabs, and panes.
    public static let fileManagerApps: [FileManagerKind] = [.finder, .bloom, .qspace]

    /// Default set of enabled sources for first launch.
    public static let defaultEnabled: Set<FileManagerKind> = [.finder, .bloom, .qspace, .favorite, .recent]

    /// Human-readable display name shown in preferences, menu bar, and badges.
    public var displayName: String {
        switch self {
        case .finder: return "Finder"
        case .bloom: return "Bloom"
        case .qspace: return "QSpace"
        case .favorite: return "Favorite"
        case .recent: return "Recent"
        }
    }

    /// Short compact text displayed inside row badges.
    public var shortBadgeText: String {
        switch self {
        case .finder: return "Finder"
        case .bloom: return "Bloom"
        case .qspace: return "QSpace"
        case .favorite: return "Fav"
        case .recent: return "Recent"
        }
    }

    /// Single-character badge monogram for compact layouts.
    public var badgeMonogram: String {
        switch self {
        case .finder: return "F"
        case .bloom: return "B"
        case .qspace: return "Q"
        case .favorite: return "★"
        case .recent: return "R"
        }
    }

    /// SF Symbol name representing this source in AppKit controls.
    public var sfSymbolName: String {
        switch self {
        case .finder: return "macwindow"
        case .bloom: return "sparkles"
        case .qspace: return "square.grid.2x2"
        case .favorite: return "star.fill"
        case .recent: return "clock.arrow.circlepath"
        }
    }

    /// Known macOS `CFBundleIdentifier` values for this source (verified against installed apps & vendor docs).
    /// Virtual sources (`.favorite`, `.recent`) return an empty array.
    public var bundleIdentifiers: [String] {
        switch self {
        case .finder:
            return ["com.apple.finder"]
        case .bloom:
            return ["com.asiafu.Bloom"]
        case .qspace:
            // com.jinghaoshe.qspace.pro covers both direct & Setapp; com.jinghaoshe.qspace is legacy/MAS.
            return [
                "com.jinghaoshe.qspace.pro",
                "com.jinghaoshe.qspace"
            ]
        case .favorite, .recent:
            return []
        }
    }

    /// True if this source represents an external macOS file manager application.
    public var isExternalFileManager: Bool {
        switch self {
        case .finder, .bloom, .qspace:
            return true
        case .favorite, .recent:
            return false
        }
    }

    /// Deterministic source priority (lower number ranks higher on score ties).
    public var sortPriority: Int {
        switch self {
        case .finder: return 0
        case .bloom: return 1
        case .qspace: return 2
        case .favorite: return 3
        case .recent: return 4
        }
    }

    /// Default accent RGB color for rendering this source's pill/badge.
    public var badgeAccentColor: BadgeColor {
        switch self {
        case .finder:
            // Classic macOS Finder blue
            return BadgeColor(red: 0.12, green: 0.52, blue: 0.98)
        case .bloom:
            // Vibrant coral-magenta bloom accent
            return BadgeColor(red: 0.90, green: 0.34, blue: 0.56)
        case .qspace:
            // Deep indigo-violet QSpace accent
            return BadgeColor(red: 0.44, green: 0.36, blue: 0.95)
        case .favorite:
            // Warm amber gold star accent
            return BadgeColor(red: 0.95, green: 0.68, blue: 0.12)
        case .recent:
            // Cool slate teal accent
            return BadgeColor(red: 0.32, green: 0.66, blue: 0.68)
        }
    }

    /// AppKit `NSColor` matching `badgeAccentColor`.
    public var badgeColor: NSColor {
        badgeAccentColor.nsColor
    }

    /// Resolves a `FileManagerKind` from a macOS application bundle identifier, if known.
    public static func from(bundleIdentifier: String) -> FileManagerKind? {
        for kind in fileManagerApps {
            if kind.bundleIdentifiers.contains(where: { $0.caseInsensitiveCompare(bundleIdentifier) == .orderedSame }) {
                return kind
            }
        }
        return nil
    }
}
