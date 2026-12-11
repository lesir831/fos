import AppKit
import Carbon.HIToolbox
import Foundation
import ServiceManagement

/// Controls how the floating quick-jump bar determines its width relative to the attached Open/Save dialog.
public enum BarWidthMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// Matches the attached Open/Save dialog width (clamped to sensible minimum/maximum bounds).
    case matchDialog
    /// Uses a compact fixed width (~460pt).
    case compact
    /// Uses a wide fixed width (~640pt).
    case wide

    public var displayName: String {
        switch self {
        case .matchDialog: return "Match Dialog Width"
        case .compact: return "Compact (460 pt)"
        case .wide: return "Wide (640 pt)"
        }
    }

    /// Computes the desired bar width in points for a given Open/Save dialog width.
    public func resolvedWidth(forDialogWidth dialogWidth: CGFloat) -> CGFloat {
        switch self {
        case .matchDialog:
            return min(max(dialogWidth, 400), 860)
        case .compact:
            return 460
        case .wide:
            return 640
        }
    }
}

/// Global/contextual keyboard shortcut for focusing or toggling the FOS quick-jump bar.
public struct ActivationHotkey: Codable, Equatable, Hashable, Sendable {
    /// Carbon virtual key code (e.g. `kVK_ANSI_G` = 5).
    public let keyCode: UInt16

    /// `NSEvent.ModifierFlags.rawValue` masked to device-independent command/option/control/shift flags.
    public let modifierFlagsRawValue: UInt

    /// Whether hotkey activation is enabled.
    public let isEnabled: Bool

    /// Default shortcut: `⌃⌥G` (Control + Option + G), avoiding conflict with macOS `⇧⌘G`.
    public static let `default` = ActivationHotkey(
        keyCode: UInt16(kVK_ANSI_G),
        modifierFlags: [.control, .option],
        isEnabled: true
    )

    public init(keyCode: UInt16, modifierFlagsRawValue: UInt, isEnabled: Bool = true) {
        self.keyCode = keyCode
        self.modifierFlagsRawValue = modifierFlagsRawValue & Self.supportedModifierMask.rawValue
        self.isEnabled = isEnabled
    }

    public init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, isEnabled: Bool = true) {
        self.init(
            keyCode: keyCode,
            modifierFlagsRawValue: modifierFlags.intersection(Self.supportedModifierMask).rawValue,
            isEnabled: isEnabled
        )
    }

    public var modifierFlags: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifierFlagsRawValue).intersection(Self.supportedModifierMask)
    }

    /// Human-readable macOS shortcut label (e.g. `"⌃⌥G"`).
    public var displayString: String {
        var result = ""
        let flags = modifierFlags
        if flags.contains(.control) { result += "⌃" }
        if flags.contains(.option) { result += "⌥" }
        if flags.contains(.shift) { result += "⇧" }
        if flags.contains(.command) { result += "⌘" }
        result += Self.keyLabel(for: keyCode)
        return result
    }

    public static let supportedModifierMask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    private static func keyLabel(for keyCode: UInt16) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        default: return "Key(\(keyCode))"
        }
    }
}

public extension Notification.Name {
    /// Posted whenever any persisted setting in `FOSSettings` changes.
    /// `userInfo[FOSSettings.changedKeyUserInfoKey]` contains the `FOSSettings.SettingKey.rawValue`.
    static let fosSettingsDidChange = Notification.Name("net.lesir.fos.settingsDidChange")
}

/// UserDefaults-backed application settings store with `NotificationCenter` change broadcasting.
public final class FOSSettings: @unchecked Sendable {
    public static let shared = FOSSettings()
    public static let changedKeyUserInfoKey = "changedKey"
    public static let maxRecentPathsCount = 15

    public enum SettingKey: String, CaseIterable, Sendable {
        case enabledFileManagers = "net.lesir.fos.enabledFileManagers"
        case isEnabled = "net.lesir.fos.isEnabled"
        case barWidthMode = "net.lesir.fos.barWidthMode"
        case barVerticalOffset = "net.lesir.fos.barVerticalOffset"
        case maxVisibleRows = "net.lesir.fos.maxVisibleRows"
        case showFavorites = "net.lesir.fos.showFavorites"
        case favoritePaths = "net.lesir.fos.favoritePaths"
        case recentPaths = "net.lesir.fos.recentPaths"
        case launchAtLogin = "net.lesir.fos.launchAtLogin"
        case activationHotkey = "net.lesir.fos.activationHotkey"
    }

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private let syncLaunchAtLoginWithSystem: Bool

    public init(
        userDefaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        syncLaunchAtLoginWithSystem: Bool = true
    ) {
        self.defaults = userDefaults
        self.notificationCenter = notificationCenter
        self.syncLaunchAtLoginWithSystem = syncLaunchAtLoginWithSystem
    }

    // MARK: - Settings Properties

    /// Set of enabled folder sources (Finder, Bloom, QSpace, Favorite, Recent).
    public var enabledFileManagers: Set<FileManagerKind> {
        get {
            lock.withLock {
                guard let rawValues = defaults.stringArray(forKey: SettingKey.enabledFileManagers.rawValue) else {
                    return FileManagerKind.defaultEnabled
                }
                return Set(rawValues.compactMap(FileManagerKind.init(rawValue:)))
            }
        }
        set {
            lock.withLock {
                let rawValues = newValue.map(\.rawValue).sorted()
                defaults.set(rawValues, forKey: SettingKey.enabledFileManagers.rawValue)
            }
            broadcastChange(.enabledFileManagers)
        }
    }

    /// Master switch enabling or pausing automatic Open/Save dialog attachment.
    public var isEnabled: Bool {
        get {
            lock.withLock {
                if defaults.object(forKey: SettingKey.isEnabled.rawValue) == nil {
                    return true
                }
                return defaults.bool(forKey: SettingKey.isEnabled.rawValue)
            }
        }
        set {
            lock.withLock {
                defaults.set(newValue, forKey: SettingKey.isEnabled.rawValue)
            }
            broadcastChange(.isEnabled)
        }
    }

    /// How the quick-jump bar computes its horizontal width.
    public var barWidthMode: BarWidthMode {
        get {
            lock.withLock {
                guard let raw = defaults.string(forKey: SettingKey.barWidthMode.rawValue),
                      let mode = BarWidthMode(rawValue: raw) else {
                    return .matchDialog
                }
                return mode
            }
        }
        set {
            lock.withLock {
                defaults.set(newValue.rawValue, forKey: SettingKey.barWidthMode.rawValue)
            }
            broadcastChange(.barWidthMode)
        }
    }

    /// Vertical gap in points between the bottom edge of the Open/Save dialog and top edge of the FOS bar.
    public var barVerticalOffset: CGFloat {
        get {
            lock.withLock {
                if defaults.object(forKey: SettingKey.barVerticalOffset.rawValue) == nil {
                    return 6.0
                }
                let value = CGFloat(defaults.double(forKey: SettingKey.barVerticalOffset.rawValue))
                return min(max(value, 0.0), 40.0)
            }
        }
        set {
            let clamped = min(max(newValue, 0.0), 40.0)
            lock.withLock {
                defaults.set(Double(clamped), forKey: SettingKey.barVerticalOffset.rawValue)
            }
            broadcastChange(.barVerticalOffset)
        }
    }

    /// Maximum number of folder rows visible before scrolling (clamped to `3...20`).
    public var maxVisibleRows: Int {
        get {
            lock.withLock {
                if defaults.object(forKey: SettingKey.maxVisibleRows.rawValue) == nil {
                    return 8
                }
                let value = defaults.integer(forKey: SettingKey.maxVisibleRows.rawValue)
                return min(max(value, 3), 20)
            }
        }
        set {
            let clamped = min(max(newValue, 3), 20)
            lock.withLock {
                defaults.set(clamped, forKey: SettingKey.maxVisibleRows.rawValue)
            }
            broadcastChange(.maxVisibleRows)
        }
    }

    /// Whether user-pinned favorite folders are included in the quick-jump bar.
    public var showFavorites: Bool {
        get {
            lock.withLock {
                if defaults.object(forKey: SettingKey.showFavorites.rawValue) == nil {
                    return true
                }
                return defaults.bool(forKey: SettingKey.showFavorites.rawValue)
            }
        }
        set {
            lock.withLock {
                defaults.set(newValue, forKey: SettingKey.showFavorites.rawValue)
            }
            broadcastChange(.showFavorites)
        }
    }

    /// Normalized POSIX paths pinned by the user as favorite folders.
    public var favoritePaths: [String] {
        get {
            lock.withLock {
                defaults.stringArray(forKey: SettingKey.favoritePaths.rawValue) ?? []
            }
        }
        set {
            let normalized = Self.deduplicateNormalizedPaths(newValue)
            lock.withLock {
                defaults.set(normalized, forKey: SettingKey.favoritePaths.rawValue)
            }
            broadcastChange(.favoritePaths)
        }
    }

    /// Favorite paths converted into standardized file URLs.
    public var favoriteURLs: [URL] {
        favoritePaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Recently navigated folder POSIX paths, ordered most-recent-first.
    public var recentPaths: [String] {
        get {
            lock.withLock {
                defaults.stringArray(forKey: SettingKey.recentPaths.rawValue) ?? []
            }
        }
        set {
            let normalized = Array(Self.deduplicateNormalizedPaths(newValue).prefix(Self.maxRecentPathsCount))
            lock.withLock {
                defaults.set(normalized, forKey: SettingKey.recentPaths.rawValue)
            }
            broadcastChange(.recentPaths)
        }
    }

    /// Recent paths converted into standardized file URLs.
    public var recentURLs: [URL] {
        recentPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Whether FOS should launch automatically when the user logs in.
    public var launchAtLogin: Bool {
        get {
            lock.withLock {
                defaults.bool(forKey: SettingKey.launchAtLogin.rawValue)
            }
        }
        set {
            lock.withLock {
                defaults.set(newValue, forKey: SettingKey.launchAtLogin.rawValue)
            }
            if syncLaunchAtLoginWithSystem {
                applyLaunchAtLoginToSystem(enabled: newValue)
            }
            broadcastChange(.launchAtLogin)
        }
    }

    /// Keyboard shortcut to focus/toggle the quick-jump bar.
    public var activationHotkey: ActivationHotkey {
        get {
            lock.withLock {
                guard let data = defaults.data(forKey: SettingKey.activationHotkey.rawValue),
                      let decoded = try? JSONDecoder().decode(ActivationHotkey.self, from: data) else {
                    return .default
                }
                return decoded
            }
        }
        set {
            lock.withLock {
                if let data = try? JSONEncoder().encode(newValue) {
                    defaults.set(data, forKey: SettingKey.activationHotkey.rawValue)
                }
            }
            broadcastChange(.activationHotkey)
        }
    }

    /// Computed effective set of enabled sources factoring in `showFavorites`.
    public var effectiveEnabledSources: Set<FileManagerKind> {
        var kinds = enabledFileManagers
        if !showFavorites {
            kinds.remove(.favorite)
        }
        return kinds
    }

    // MARK: - Convenience Mutators

    public func setSource(_ kind: FileManagerKind, enabled: Bool) {
        var current = enabledFileManagers
        if enabled {
            current.insert(kind)
        } else {
            current.remove(kind)
        }
        enabledFileManagers = current
    }

    public func isFavorite(_ url: URL) -> Bool {
        let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
        return favoritePaths.contains(normalized)
    }

    public func addFavorite(_ url: URL) {
        let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
        var paths = favoritePaths
        if !paths.contains(normalized) {
            paths.append(normalized)
            favoritePaths = paths
        }
    }

    public func removeFavorite(_ url: URL) {
        let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
        let updated = favoritePaths.filter { $0 != normalized }
        if updated.count != favoritePaths.count {
            favoritePaths = updated
        }
    }

    @discardableResult
    public func toggleFavorite(_ url: URL) -> Bool {
        let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
        var paths = favoritePaths
        if let idx = paths.firstIndex(of: normalized) {
            paths.remove(at: idx)
            favoritePaths = paths
            return false
        } else {
            paths.append(normalized)
            favoritePaths = paths
            return true
        }
    }

    public func recordRecent(_ url: URL) {
        let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
        var paths = recentPaths.filter { $0 != normalized }
        paths.insert(normalized, at: 0)
        recentPaths = Array(paths.prefix(Self.maxRecentPathsCount))
    }

    public func resetToDefaults() {
        lock.withLock {
            for key in SettingKey.allCases {
                defaults.removeObject(forKey: key.rawValue)
            }
        }
        broadcastChange(nil)
    }

    // MARK: - Internal Helpers

    private func broadcastChange(_ key: SettingKey?) {
        var userInfo: [AnyHashable: Any] = [:]
        if let key {
            userInfo[Self.changedKeyUserInfoKey] = key.rawValue
        }
        notificationCenter.post(name: .fosSettingsDidChange, object: self, userInfo: userInfo)
    }

    private func applyLaunchAtLoginToSystem(enabled: Bool) {
        // SMAppService requires running inside a real .app bundle; skip silently under `swift test` or CLI runs.
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            FOSLogger.settings.debug("Skipping SMAppService registration outside .app bundle")
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
                FOSLogger.settings.info("Registered FOS for launch at login")
            } else {
                try SMAppService.mainApp.unregister()
                FOSLogger.settings.info("Unregistered FOS from launch at login")
            }
        } catch {
            FOSLogger.settings.warning("Failed to update SMAppService launchAtLogin=\(enabled): \(error.localizedDescription)")
        }
    }

    private static func deduplicateNormalizedPaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = FolderEntry.normalizePath(trimmed)
            if seen.insert(normalized).inserted {
                ordered.append(normalized)
            }
        }
        return ordered
    }
}
