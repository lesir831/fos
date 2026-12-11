import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

public extension Notification.Name {
    /// Posted immediately when `FileManagerAXWatcher` observes a window/navigation AX event
    /// from an enabled file manager (prior to debounce completion) so `ProviderAggregator`
    /// can mark that provider dirty with zero delay.
    static let fosFileManagerActivityDidOccur = Notification.Name("net.lesir.fos.fileManagerActivityDidOccur")
}

// MARK: - Wire Format

/// Control-character delimiters used between AppleScript provider scripts and Swift parsers.
/// Using ASCII Record Separator (0x1E) and Unit Separator (0x1F) avoids collisions with tabs,
/// spaces, commas, or newlines inside macOS folder names.
public enum ProviderWireFormat {
    public static let recordSeparator = "\u{1E}"
    public static let fieldSeparator = "\u{1F}"
}

// MARK: - Application Discovery & Running Guard

/// Snapshot of a currently running application instance.
public struct RunningAppInstance: Equatable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let processIdentifier: pid_t

    public init(bundleIdentifier: String, processIdentifier: pid_t) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
    }
}

/// Abstracts `NSWorkspace` / `NSRunningApplication` lookups so providers can enforce
/// the non-running guard and be unit-tested without launching real applications.
public protocol ApplicationQuerying: Sendable {
    func isInstalled(bundleIdentifier: String) -> Bool
    func runningInstances(bundleIdentifier: String) -> [RunningAppInstance]
}

public extension ApplicationQuerying {
    func isRunning(bundleIdentifier: String) -> Bool {
        !runningInstances(bundleIdentifier: bundleIdentifier).isEmpty
    }

    func isAnyInstalled(bundleIdentifiers: [String]) -> Bool {
        bundleIdentifiers.contains(where: isInstalled(bundleIdentifier:))
    }

    func isAnyRunning(bundleIdentifiers: [String]) -> Bool {
        bundleIdentifiers.contains(where: isRunning(bundleIdentifier:))
    }
}

/// Event-driven, lock-protected cache (< 1 KB resident) of running and installed macOS applications.
///
/// Maintained via `NSWorkspace.didLaunchApplicationNotification`, `didTerminateApplicationNotification`,
/// and wake notifications so hot paths (`ProviderAggregator.cachedEntriesSnapshot`, `isRunning`,
/// `providerStatuses`) execute in < 0.01ms with zero `NSRunningApplication` / LaunchServices IPCs.
public final class RunningAppStateCache: @unchecked Sendable {
    public static let shared = RunningAppStateCache()
    public static let defaultInstalledCacheTTL: TimeInterval = 60.0

    public typealias InstalledLookup = @Sendable (String) -> Bool
    public typealias RunningLookup = @Sendable (String) -> [RunningAppInstance]
    public typealias PIDAliveChecker = @Sendable (pid_t) -> Bool

    private struct InstalledEntry {
        let isInstalled: Bool
        let cachedAtUptime: TimeInterval
    }

    private let lock = NSLock()
    private let installedLookup: InstalledLookup
    private let runningLookup: RunningLookup
    private let pidAliveCheck: PIDAliveChecker
    private let installedCacheTTL: TimeInterval
    private let uptimeProvider: @Sendable () -> TimeInterval
    private let workspaceNotificationCenter: NotificationCenter?

    private var installedByBundleKey: [String: InstalledEntry] = [:]
    private var runningByBundleKey: [String: [RunningAppInstance]] = [:]
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    public static func systemInstalledLookup(_ bundleIdentifier: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    public static func systemRunningLookup(_ bundleIdentifier: String) -> [RunningAppInstance] {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated }
            .map {
                RunningAppInstance(
                    bundleIdentifier: $0.bundleIdentifier ?? bundleIdentifier,
                    processIdentifier: $0.processIdentifier
                )
            }
    }

    public static func systemPIDAliveCheck(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        // EPERM means the process exists (owned by another user/sandbox); only ESRCH confirms exit.
        return errno != ESRCH
    }

    public init(
        installedLookup: @escaping InstalledLookup = RunningAppStateCache.systemInstalledLookup,
        runningLookup: @escaping RunningLookup = RunningAppStateCache.systemRunningLookup,
        pidAliveCheck: @escaping PIDAliveChecker = RunningAppStateCache.systemPIDAliveCheck,
        installedCacheTTL: TimeInterval = RunningAppStateCache.defaultInstalledCacheTTL,
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        workspaceNotificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter
    ) {
        self.installedLookup = installedLookup
        self.runningLookup = runningLookup
        self.pidAliveCheck = pidAliveCheck
        self.installedCacheTTL = max(0, installedCacheTTL)
        self.uptimeProvider = uptimeProvider
        self.workspaceNotificationCenter = workspaceNotificationCenter

        if let workspaceCenter = workspaceNotificationCenter {
            let launchToken = workspaceCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
                    return
                }
                self?.recordApplicationLaunched(bundleIdentifier: bundleID, processIdentifier: app.processIdentifier)
            }
            let terminateToken = workspaceCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
                    return
                }
                self?.recordApplicationTerminated(bundleIdentifier: bundleID, processIdentifier: app.processIdentifier)
            }
            let wakeToken = workspaceCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateAll()
            }
            let screenWakeToken = workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateAll()
            }
            self.observers = [launchToken, terminateToken, wakeToken, screenWakeToken]
        }
    }

    deinit {
        if let workspaceCenter = workspaceNotificationCenter {
            for token in observers {
                workspaceCenter.removeObserver(token)
            }
        }
    }

    public func isInstalled(bundleIdentifier: String) -> Bool {
        let key = bundleIdentifier.lowercased()
        let now = uptimeProvider()

        if installedCacheTTL > 0,
           let cached: Bool = lock.withLock({
               guard let entry = installedByBundleKey[key],
                     (now - entry.cachedAtUptime) < installedCacheTTL else {
                   return nil
               }
               return entry.isInstalled
           }) {
            return cached
        }

        let resolved = installedLookup(bundleIdentifier)
        lock.withLock {
            installedByBundleKey[key] = InstalledEntry(isInstalled: resolved, cachedAtUptime: now)
        }
        return resolved
    }

    public func runningInstances(bundleIdentifier: String) -> [RunningAppInstance] {
        let key = bundleIdentifier.lowercased()

        if let cached: [RunningAppInstance] = lock.withLock({ runningByBundleKey[key] }) {
            if cached.isEmpty {
                return []
            }
            var alive: [RunningAppInstance] = []
            alive.reserveCapacity(cached.count)
            var pruned = false
            for instance in cached {
                if pidAliveCheck(instance.processIdentifier) {
                    alive.append(instance)
                } else {
                    pruned = true
                }
            }
            if pruned {
                lock.withLock {
                    if let current = runningByBundleKey[key] {
                        runningByBundleKey[key] = current.filter { inst in
                            alive.contains(where: { $0.processIdentifier == inst.processIdentifier }) ||
                                !cached.contains(where: { $0.processIdentifier == inst.processIdentifier })
                        }
                    }
                }
            }
            return alive
        }

        let seeded = runningLookup(bundleIdentifier)
        lock.withLock {
            // Merge rather than blindly overwrite in case a launch notification raced during seeding.
            if var existing = runningByBundleKey[key] {
                for inst in seeded where !existing.contains(where: { $0.processIdentifier == inst.processIdentifier }) {
                    existing.append(inst)
                }
                runningByBundleKey[key] = existing
            } else {
                runningByBundleKey[key] = seeded
            }
        }
        return seeded
    }

    public func recordApplicationLaunched(bundleIdentifier: String, processIdentifier: pid_t) {
        let key = bundleIdentifier.lowercased()
        let now = uptimeProvider()
        let instance = RunningAppInstance(bundleIdentifier: bundleIdentifier, processIdentifier: processIdentifier)

        lock.withLock {
            installedByBundleKey[key] = InstalledEntry(isInstalled: true, cachedAtUptime: now)
            if var list = runningByBundleKey[key] {
                if !list.contains(where: { $0.processIdentifier == processIdentifier }) {
                    list.append(instance)
                    runningByBundleKey[key] = list
                }
            }
        }
    }

    public func recordApplicationTerminated(bundleIdentifier: String, processIdentifier: pid_t) {
        let key = bundleIdentifier.lowercased()
        lock.withLock {
            guard var list = runningByBundleKey[key] else { return }
            if processIdentifier > 0 {
                list.removeAll { $0.processIdentifier == processIdentifier }
            } else {
                list.removeAll()
            }
            runningByBundleKey[key] = list
        }
    }

    public func invalidate(bundleIdentifier: String) {
        let key = bundleIdentifier.lowercased()
        lock.withLock {
            runningByBundleKey.removeValue(forKey: key)
            installedByBundleKey.removeValue(forKey: key)
        }
    }

    public func invalidateAll() {
        lock.withLock {
            runningByBundleKey.removeAll(keepingCapacity: true)
            installedByBundleKey.removeAll(keepingCapacity: true)
        }
    }
}

/// Production `ApplicationQuerying` backed by `RunningAppStateCache` (zero-IPC hot path).
public struct SystemApplicationQuery: ApplicationQuerying {
    public static let shared = SystemApplicationQuery()

    private let stateCache: RunningAppStateCache

    public init(stateCache: RunningAppStateCache = .shared) {
        self.stateCache = stateCache
    }

    public func isInstalled(bundleIdentifier: String) -> Bool {
        stateCache.isInstalled(bundleIdentifier: bundleIdentifier)
    }

    public func runningInstances(bundleIdentifier: String) -> [RunningAppInstance] {
        stateCache.runningInstances(bundleIdentifier: bundleIdentifier)
    }
}

// MARK: - File System Directory Verification

/// Abstracts directory existence checks for deterministic unit testing.
public protocol FileSystemChecking: Sendable {
    func isExistingDirectory(atPath path: String) -> Bool
}

/// Production `FileSystemChecking` backed by `FileManager.default`.
public struct SystemFileSystemChecker: FileSystemChecking {
    public static let shared = SystemFileSystemChecker()

    public init() {}

    public func isExistingDirectory(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
}

// MARK: - Local Folder Path & URL Normalization

/// Normalizes raw `file://` URL strings and POSIX/tilde paths emitted by AppleScript or AX
/// into validated local directory `URL`s, strictly rejecting remote/virtual schemes and non-directories.
public enum FolderPathNormalizer {
    /// Controls which raw input syntaxes are accepted.
    public enum SyntaxMode: Sendable {
        /// Accepts only local `file://` URLs (rejects raw POSIX paths and all non-`file` schemes).
        case fileURLOnly
        /// Accepts local `file://` URLs as well as absolute POSIX paths (`/...`) and tilde paths (`~`, `~/...`).
        case fileURLOrPOSIX
    }

    /// Parses and normalizes a raw path or URL string into a standardized local directory `URL`.
    /// Returns `nil` for remote schemes (`ftp://`, `sftp://`, `smb://`, `qs://`, etc.),
    /// non-local `file://remote-host/...` URLs, malformed values, or non-directory/missing paths.
    public static func resolveLocalDirectoryURL(
        from raw: String,
        mode: SyntaxMode = .fileURLOrPOSIX,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory(),
        excludeVirtualFinderLocations: Bool = false
    ) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        if lowered == "missing value" || lowered == "null" || lowered == "(null)" {
            return nil
        }

        let posixPath: String
        if let schemeRange = trimmed.range(of: "://") {
            let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
            guard scheme == "file" else {
                // Strictly reject ftp://, sftp://, smb://, afp://, qs://, http://, https://, etc.
                return nil
            }
            guard let extracted = extractLocalPath(fromFileURLString: trimmed) else {
                return nil
            }
            posixPath = extracted
        } else {
            guard mode == .fileURLOrPOSIX else {
                return nil
            }
            if trimmed.hasPrefix("/") {
                posixPath = trimmed
            } else if trimmed == "~" {
                posixPath = FolderEntry.normalizePath(homeDirectory)
            } else if trimmed.hasPrefix("~/") {
                let normalizedHome = FolderEntry.normalizePath(homeDirectory)
                let suffix = String(trimmed.dropFirst(1)) // keeps leading "/"
                posixPath = normalizedHome == "/" ? suffix : normalizedHome + suffix
            } else {
                return nil
            }
        }

        guard posixPath.hasPrefix("/") else { return nil }

        let standardized = URL(fileURLWithPath: posixPath, isDirectory: true).standardizedFileURL
        let normalizedPath = FolderEntry.normalizePath(standardized.path(percentEncoded: false))

        if excludeVirtualFinderLocations && isVirtualOrExcludedFinderPath(normalizedPath, homeDirectory: homeDirectory) {
            return nil
        }

        guard fileSystem.isExistingDirectory(atPath: normalizedPath) else {
            return nil
        }

        return URL(fileURLWithPath: normalizedPath, isDirectory: true)
    }

    /// Returns `true` for Finder smart-folder/Recents bundles and Trash directories that should be skipped.
    public static func isVirtualOrExcludedFinderPath(
        _ normalizedPath: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        let lower = normalizedPath.lowercased()
        if lower.hasSuffix(".cannedsearch") || lower.hasSuffix(".savedsearch") {
            return true
        }
        let homeTrash = FolderEntry.normalizePath(homeDirectory) + "/.Trash"
        if normalizedPath == homeTrash || normalizedPath.hasPrefix(homeTrash + "/") {
            return true
        }
        if normalizedPath == "/.Trashes" || normalizedPath.hasPrefix("/.Trashes/") {
            return true
        }
        return false
    }

    private static func extractLocalPath(fromFileURLString raw: String) -> String? {
        if let url = URL(string: raw) {
            guard url.isFileURL else { return nil }
            if let host = url.host(), !host.isEmpty, host.caseInsensitiveCompare("localhost") != .orderedSame {
                // Reject remote host file URLs such as file://nas.local/share
                return nil
            }
            let decoded = url.path(percentEncoded: false)
            if decoded.hasPrefix("/.file/id="),
               let resolvedFilePathURL = (url as NSURL).filePathURL {
                let resolved = resolvedFilePathURL.path(percentEncoded: false)
                if !resolved.isEmpty && !resolved.hasPrefix("/.file/id=") {
                    return resolved
                }
            }
            return decoded.isEmpty ? nil : decoded
        }

        // Fallback for malformed unencoded file:// strings (e.g. raw spaces or symbols)
        let prefixRemoved: String
        if raw.lowercased().hasPrefix("file://localhost/") {
            prefixRemoved = String(raw.dropFirst("file://localhost".count))
        } else if raw.lowercased().hasPrefix("file:///") {
            prefixRemoved = String(raw.dropFirst("file://".count))
        } else {
            return nil
        }

        let decoded = prefixRemoved.removingPercentEncoding ?? prefixRemoved
        return decoded.hasPrefix("/") ? decoded : nil
    }
}

// MARK: - Shared AXUIElement Fallback Reader

/// Raw folder candidate discovered via Accessibility (`AXUIElement`) inspection.
public struct AXWindowFolderCandidate: Equatable, Hashable, Sendable {
    public let rawLocation: String
    public let windowTitle: String?
    public let windowIndex: Int
    public let isActive: Bool

    public init(
        rawLocation: String,
        windowTitle: String? = nil,
        windowIndex: Int,
        isActive: Bool
    ) {
        self.rawLocation = rawLocation
        self.windowTitle = windowTitle
        self.windowIndex = windowIndex
        self.isActive = isActive
    }
}

/// Strategy controlling how `AXFolderReading` inspects an application's windows.
public enum AXWindowInspectionMode: Sendable {
    /// Strict Finder window inspection: `AXRole == "AXWindow"` and `AXSubrole == "AXStandardWindow"`,
    /// checking `AXDocument`, `AXURL`, `AXProxy -> AXURL`, `AXTitleUIElement`, path-like `AXTitle`,
    /// bounded toolbar/path-bar leaf inspection, and tab URLs (never descending into file listings
    /// or emitting Desktop `AXScrollArea` / ancestor breadcrumbs).
    case finderStandardWindows
    /// General file manager window inspection (QSpace, Bloom): `AXRole == "AXWindow"`,
    /// checking `AXDocument`, `AXURL`, `AXProxy -> AXURL`, path-like `AXTitle`, and a bounded scan
    /// of descendant path-bar / text elements.
    case documentAndPathElements
}

/// Abstracts Accessibility (`AXUIElement`) window path inspection for fallback and unit testing.
public protocol AXFolderReading: Sendable {
    func readWindowFolders(
        processIdentifier: pid_t,
        mode: AXWindowInspectionMode
    ) -> [AXWindowFolderCandidate]
}

/// Production `AXFolderReading` backed by macOS Accessibility (`AXUIElement`) APIs.
public struct SystemAXFolderReader: AXFolderReading {
    public static let shared = SystemAXFolderReader()
    public static let messagingTimeoutSeconds: Float = 0.25

    private static let maxScanDepth = 12
    private static let maxScanNodesPerWindow = 220
    private static let maxFinderToolbarScanNodes = 40
    private static let maxFinderLayoutScanDepth = 5
    private static let maxFinderLayoutScanNodes = 60

    public init() {}

    /// Pure helper selecting the most reliable folder location for a Finder window from
    /// ordered AX metadata sources (window `AXDocument`, `AXURL`, `AXProxy -> AXURL`,
    /// `AXTitleUIElement`, path-like `AXTitle`, toolbar proxy URL, or path-bar leaf item).
    public static func selectPrimaryFinderLocation(
        document: String?,
        windowURL: String?,
        proxyLocation: String?,
        titleElementLocation: String?,
        windowTitle: String?,
        toolbarLocations: [String] = [],
        pathBarItems: [String] = []
    ) -> String? {
        let directCandidates: [String?] = [
            document,
            windowURL,
            proxyLocation,
            titleElementLocation,
            windowTitle
        ]
        for candidate in directCandidates {
            if let value = normalizedPathOrURLCandidate(candidate) {
                return value
            }
        }
        for candidate in toolbarLocations {
            if let value = normalizedPathOrURLCandidate(candidate) {
                return value
            }
        }
        return selectPathBarLeafLocation(from: pathBarItems)
    }

    /// Selects ONLY the leaf (deepest/last) folder path from a path-bar breadcrumb list so
    /// ancestor segments (`/`, `/Users`, `/Users/lesir`) are never emitted as separate open folders.
    public static func selectPathBarLeafLocation(from items: [String]) -> String? {
        for raw in items.reversed() {
            if let value = normalizedPathOrURLCandidate(raw) {
                return value
            }
        }
        return nil
    }

    /// Returns a trimmed location string if it looks like a `file://` URL or absolute/tilde POSIX path.
    public static func normalizedPathOrURLCandidate(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1024 else { return nil }
        let lowered = trimmed.lowercased()
        if lowered == "missing value" || lowered == "null" || lowered == "(null)" {
            return nil
        }
        if lowered.hasPrefix("file://") {
            return trimmed
        }
        if trimmed == "~" || trimmed.hasPrefix("~/") {
            return trimmed
        }
        if trimmed.hasPrefix("/") && !trimmed.hasPrefix("//") {
            return trimmed
        }
        return nil
    }

    /// Event-driven + short-TTL cache for macOS screen lock state so hot paths never spam
    /// `CGSessionCopyCurrentDictionary()` -> SkyLight `bootstrap_look_up2` XPC round-trips.
    private final class ScreenLockStateCache: @unchecked Sendable {
        static let shared = ScreenLockStateCache()

        private let lock = NSLock()
        private var cachedLocked: Bool?
        private var lastQueryUptime: TimeInterval = 0
        private let ttlSeconds: TimeInterval = 5.0
        private nonisolated(unsafe) var lockObserver: NSObjectProtocol?
        private nonisolated(unsafe) var unlockObserver: NSObjectProtocol?
        private nonisolated(unsafe) var wakeObserver: NSObjectProtocol?
        private nonisolated(unsafe) var screenWakeObserver: NSObjectProtocol?
        private nonisolated(unsafe) var sessionActiveObserver: NSObjectProtocol?

        private init() {
            let dnc = DistributedNotificationCenter.default()
            lockObserver = dnc.addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setLocked(true)
            }
            unlockObserver = dnc.addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setLocked(false)
            }
            let wsCenter = NSWorkspace.shared.notificationCenter
            let clearCache: @Sendable (Notification) -> Void = { [weak self] _ in
                self?.invalidate()
            }
            wakeObserver = wsCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil,
                using: clearCache
            )
            screenWakeObserver = wsCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: nil,
                using: clearCache
            )
            sessionActiveObserver = wsCenter.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: nil,
                using: clearCache
            )
        }

        private func setLocked(_ locked: Bool) {
            let now = ProcessInfo.processInfo.systemUptime
            lock.withLock {
                cachedLocked = locked
                lastQueryUptime = now
            }
        }

        func invalidate() {
            lock.withLock {
                cachedLocked = nil
                lastQueryUptime = 0
            }
        }

        func isLocked() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            if let value: Bool = lock.withLock({
                guard let cached = cachedLocked, (now - lastQueryUptime) < ttlSeconds else {
                    return nil
                }
                return cached
            }) {
                return value
            }

            let fresh = autoreleasepool { () -> Bool in
                guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
                    return false
                }
                if let lockedBool = session["CGSSessionScreenIsLocked"] as? Bool {
                    return lockedBool
                }
                if let lockedNum = session["CGSSessionScreenIsLocked"] as? NSNumber {
                    return lockedNum.boolValue
                }
                return false
            }

            lock.withLock {
                cachedLocked = fresh
                lastQueryUptime = now
            }
            return fresh
        }
    }

    /// Returns `true` when the macOS user session screen is currently locked.
    /// Per verified macOS 27.2.1 behavior, AX window hierarchies are redacted while locked.
    public static func isScreenLocked() -> Bool {
        ScreenLockStateCache.shared.isLocked()
    }

    public func readWindowFolders(
        processIdentifier: pid_t,
        mode: AXWindowInspectionMode
    ) -> [AXWindowFolderCandidate] {
        autoreleasepool {
            readWindowFoldersImpl(processIdentifier: processIdentifier, mode: mode)
        }
    }

    private func readWindowFoldersImpl(
        processIdentifier: pid_t,
        mode: AXWindowInspectionMode
    ) -> [AXWindowFolderCandidate] {
        guard AXIsProcessTrusted() else {
            FOSLogger.providers.debug("Skipping AX fallback for pid=\(processIdentifier): Accessibility permission not granted")
            return []
        }

        guard !Self.isScreenLocked() else {
            FOSLogger.providers.debug("Skipping AX fallback for pid=\(processIdentifier): screen is locked")
            return []
        }

        let appElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeoutSeconds)
        var windowsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard status == .success, let windows = windowsRef as? [AXUIElement] else {
            return []
        }

        let activeWindow = copyAXElementAttribute(kAXFocusedWindowAttribute, from: appElement)
            ?? copyAXElementAttribute(kAXMainWindowAttribute, from: appElement)

        struct CollectedWindow {
            let order: Int
            let isActiveWindow: Bool
            let title: String?
            let locations: [(rawLocation: String, isPrimaryForWindow: Bool)]
        }

        var collected: [CollectedWindow] = []
        var standardWindowOrder = 0
        var matchedActiveWindow = false

        for window in windows {
            AXUIElementSetMessagingTimeout(window, Self.messagingTimeoutSeconds)
            guard let role = copyStringAttribute(kAXRoleAttribute, from: window),
                  role == kAXWindowRole else {
                // Explicitly skips Finder's desktop AXScrollArea and screen-lock AXApplication stubs
                continue
            }

            let subrole = copyStringAttribute(kAXSubroleAttribute, from: window)
            switch mode {
            case .finderStandardWindows:
                guard subrole == kAXStandardWindowSubrole else {
                    continue
                }
            case .documentAndPathElements:
                if let subrole,
                   subrole != kAXStandardWindowSubrole,
                   subrole != kAXDialogSubrole {
                    continue
                }
            }

            standardWindowOrder += 1
            let title = copyStringAttribute(kAXTitleAttribute, from: window)
            let isMatchedActive = activeWindow.map { CFEqual(window, $0) } ?? false
            if isMatchedActive {
                matchedActiveWindow = true
            }

            let locations = extractWindowLocations(from: window, title: title, mode: mode)
            if !locations.isEmpty {
                collected.append(
                    CollectedWindow(
                        order: standardWindowOrder,
                        isActiveWindow: isMatchedActive,
                        title: title,
                        locations: locations
                    )
                )
            }
        }

        // If AXFocusedWindow/AXMainWindow identified a standard window not first in AXWindows,
        // promote it to the front while preserving relative order of all other windows.
        let orderedWindows: [CollectedWindow]
        if matchedActiveWindow {
            orderedWindows = collected.sorted { lhs, rhs in
                if lhs.isActiveWindow != rhs.isActiveWindow {
                    return lhs.isActiveWindow
                }
                return lhs.order < rhs.order
            }
        } else {
            orderedWindows = collected
        }

        var candidates: [AXWindowFolderCandidate] = []
        for (idx, win) in orderedWindows.enumerated() {
            let isFrontWindow = matchedActiveWindow ? win.isActiveWindow : (idx == 0)
            var emittedPrimary = false
            for entry in win.locations {
                let isActiveEntry = isFrontWindow && entry.isPrimaryForWindow && !emittedPrimary
                if entry.isPrimaryForWindow {
                    emittedPrimary = true
                }
                candidates.append(
                    AXWindowFolderCandidate(
                        rawLocation: entry.rawLocation,
                        windowTitle: win.title,
                        windowIndex: idx + 1,
                        isActive: isActiveEntry
                    )
                )
            }
        }

        return candidates
    }

    // MARK: - Window Location Extraction

    private func extractWindowLocations(
        from window: AXUIElement,
        title: String?,
        mode: AXWindowInspectionMode
    ) -> [(rawLocation: String, isPrimaryForWindow: Bool)] {
        let directDoc = copyStringAttribute(kAXDocumentAttribute, from: window)
        let directURL = copyURLStringAttribute(kAXURLAttribute, from: window)
        let proxyLocation = copyAXElementAttribute(kAXProxyAttribute, from: window)
            .flatMap { extractLocationFromProxyOrTitleElement($0) }
        let titleElementLocation = copyAXElementAttribute(kAXTitleUIElementAttribute, from: window)
            .flatMap { extractLocationFromProxyOrTitleElement($0) }

        switch mode {
        case .finderStandardWindows:
            var results: [(rawLocation: String, isPrimaryForWindow: Bool)] = []
            var seen: Set<String> = []

            var primary = Self.selectPrimaryFinderLocation(
                document: directDoc,
                windowURL: directURL,
                proxyLocation: proxyLocation,
                titleElementLocation: titleElementLocation,
                windowTitle: title
            )

            if primary == nil {
                let toolbarLocations = scanFinderToolbarLocations(in: window)
                primary = Self.selectPrimaryFinderLocation(
                    document: nil,
                    windowURL: nil,
                    proxyLocation: nil,
                    titleElementLocation: nil,
                    windowTitle: nil,
                    toolbarLocations: toolbarLocations
                )
            }

            if primary == nil {
                let pathBarItems = scanFinderPathBarItems(in: window)
                primary = Self.selectPathBarLeafLocation(from: pathBarItems)
            }

            if let primary, seen.insert(primary).inserted {
                results.append((primary, true))
            }

            // Also capture any Finder tab bar elements that expose a direct file:// URL or path.
            for tabLoc in scanFinderTabBarLocations(in: window) {
                if seen.insert(tabLoc).inserted {
                    results.append((tabLoc, results.isEmpty))
                }
            }

            return results

        case .documentAndPathElements:
            var results: [(rawLocation: String, isPrimaryForWindow: Bool)] = []
            var seen: Set<String> = []

            let directCandidates: [String?] = [
                directDoc,
                directURL,
                proxyLocation,
                titleElementLocation,
                title
            ]
            for raw in directCandidates {
                if let candidate = Self.normalizedPathOrURLCandidate(raw), seen.insert(candidate).inserted {
                    results.append((candidate, results.isEmpty))
                }
            }

            // Fast targeted extraction for QSpace / split-pane breadcrumb button bars
            // (e.g. ["Macintosh HD", "用户", "lesir", "下载"] -> "/Users/lesir/Downloads").
            let breadcrumbPaths = scanBreadcrumbBarPaths(in: window)
            for breadcrumbPath in breadcrumbPaths {
                if seen.insert(breadcrumbPath).inserted {
                    results.append((breadcrumbPath, results.isEmpty))
                }
            }

            // Guard: skip the expensive 220-node descendant BFS (`scanPathCandidates`) whenever
            // targeted breadcrumb bar extraction already discovered valid pane paths.
            if breadcrumbPaths.isEmpty {
                for location in scanPathCandidates(in: window) {
                    if seen.insert(location).inserted {
                        results.append((location, results.isEmpty))
                    }
                }
            }

            return results
        }
    }

    private func extractLocationFromProxyOrTitleElement(_ element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeoutSeconds)
        let directAttrs = [
            copyURLStringAttribute(kAXURLAttribute, from: element),
            copyStringAttribute(kAXDocumentAttribute, from: element),
            copyStringAttribute(kAXFilenameAttribute, from: element),
            copyStringAttribute(kAXValueAttribute, from: element),
            copyStringAttribute(kAXTitleAttribute, from: element)
        ]
        for attr in directAttrs {
            if let valid = Self.normalizedPathOrURLCandidate(attr) {
                return valid
            }
        }
        if let nestedProxy = copyAXElementAttribute(kAXProxyAttribute, from: element) {
            AXUIElementSetMessagingTimeout(nestedProxy, Self.messagingTimeoutSeconds)
            if let urlStr = Self.normalizedPathOrURLCandidate(copyURLStringAttribute(kAXURLAttribute, from: nestedProxy)) {
                return urlStr
            }
            if let docStr = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXDocumentAttribute, from: nestedProxy)) {
                return docStr
            }
        }
        return nil
    }

    private func scanFinderToolbarLocations(in window: AXUIElement) -> [String] {
        // In macOS AppKit / Finder, AXToolbar is a direct child of AXWindow with role == kAXToolbarRole.
        let toolbars = copyChildren(from: window).filter { child in
            AXUIElementSetMessagingTimeout(child, Self.messagingTimeoutSeconds)
            return copyStringAttribute(kAXRoleAttribute, from: child) == kAXToolbarRole
        }
        guard !toolbars.isEmpty else {
            return []
        }

        var found: [String] = []
        var seen: Set<String> = []
        var queue: [(element: AXUIElement, depth: Int)] = toolbars.map { ($0, 0) }
        var head = 0
        var visited = 0

        while head < queue.count && visited < Self.maxFinderToolbarScanNodes {
            let current = queue[head]
            head += 1
            visited += 1

            AXUIElementSetMessagingTimeout(current.element, Self.messagingTimeoutSeconds)
            let role = copyStringAttribute(kAXRoleAttribute, from: current.element) ?? ""
            let subrole = copyStringAttribute(kAXSubroleAttribute, from: current.element) ?? ""
            // Skip search inputs in the Finder toolbar.
            if role == kAXTextFieldRole || subrole == "AXSearchField" {
                continue
            }

            if current.depth > 0 {
                if let loc = extractStrictURLOrProxyLocation(from: current.element),
                   seen.insert(loc).inserted {
                    found.append(loc)
                }
            }

            guard current.depth < 4 else { continue }
            for child in copyChildren(from: current.element) {
                if queue.count >= Self.maxFinderToolbarScanNodes * 2 {
                    break
                }
                queue.append((child, current.depth + 1))
            }
        }

        return found
    }

    private func scanFinderPathBarItems(in window: AXUIElement) -> [String] {
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < Self.maxFinderLayoutScanNodes {
            let current = queue[head]
            head += 1
            visited += 1

            AXUIElementSetMessagingTimeout(current.element, Self.messagingTimeoutSeconds)
            let role = copyStringAttribute(kAXRoleAttribute, from: current.element) ?? ""

            if current.depth > 0 {
                if isPathBarContainer(current.element, role: role) {
                    let items = extractOrderedPathBarURLs(from: current.element)
                    if !items.isEmpty {
                        return items
                    }
                    continue
                }
                if isFinderContentListRole(role) {
                    continue
                }
            }

            guard current.depth < Self.maxFinderLayoutScanDepth else { continue }
            for child in copyChildren(from: current.element) {
                if queue.count >= Self.maxFinderLayoutScanNodes * 2 {
                    break
                }
                queue.append((child, current.depth + 1))
            }
        }

        return []
    }

    private func scanFinderTabBarLocations(in window: AXUIElement) -> [String] {
        var found: [String] = []
        var seen: Set<String> = []
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < 40 {
            let current = queue[head]
            head += 1
            visited += 1

            AXUIElementSetMessagingTimeout(current.element, Self.messagingTimeoutSeconds)
            let role = copyStringAttribute(kAXRoleAttribute, from: current.element) ?? ""

            if current.depth > 0 {
                if isFinderContentListRole(role) {
                    continue
                }
                if role == kAXTabGroupRole {
                    for tabChild in copyChildren(from: current.element) {
                        if let loc = extractStrictURLOrProxyLocation(from: tabChild),
                           seen.insert(loc).inserted {
                            found.append(loc)
                        }
                    }
                    continue
                }
            }

            guard current.depth < 3 else { continue }
            for child in copyChildren(from: current.element) {
                if queue.count >= 80 {
                    break
                }
                queue.append((child, current.depth + 1))
            }
        }

        return found
    }

    private func isFinderContentListRole(_ role: String) -> Bool {
        switch role {
        case kAXOutlineRole,
             kAXTableRole,
             kAXBrowserRole,
             kAXListRole,
             kAXScrollAreaRole,
             kAXSheetRole,
             kAXDrawerRole,
             kAXMenuRole,
             kAXMenuBarRole:
            return true
        default:
            return false
        }
    }

    private func isPathBarContainer(_ element: AXUIElement, role: String) -> Bool {
        if role == "AXPathControl" {
            return true
        }
        guard role == kAXGroupRole || role == kAXListRole else { return false }
        let identifier = copyStringAttribute(kAXIdentifierAttribute, from: element)?.lowercased() ?? ""
        if identifier.contains("pathbar") || identifier.contains("path_bar") || identifier.contains("pathcontrol") {
            return true
        }
        let desc = copyStringAttribute(kAXDescriptionAttribute, from: element)?.lowercased() ?? ""
        if desc == "path" || desc.contains("path bar") || desc.contains("路径") {
            return true
        }
        return false
    }

    private func extractOrderedPathBarURLs(from container: AXUIElement) -> [String] {
        var items: [String] = []
        var breadcrumbSegments: [String] = []
        for child in copyChildren(from: container) {
            AXUIElementSetMessagingTimeout(child, Self.messagingTimeoutSeconds)
            if let loc = extractStrictURLOrProxyLocation(from: child) {
                items.append(loc)
            } else {
                let label = copyStringAttribute(kAXValueAttribute, from: child)
                    ?? copyStringAttribute(kAXTitleAttribute, from: child)
                if let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    breadcrumbSegments.append(trimmed)
                }
            }
        }
        if !items.isEmpty {
            return items
        }
        if let resolved = Self.resolveBreadcrumbSegments(breadcrumbSegments) {
            return [resolved]
        }
        return []
    }

    // MARK: - Localized Breadcrumb Path Bar Extraction (QSpace / QSpace Pro & Split-Pane File Managers)

    private static let navigationButtonLabels: Set<String> = [
        "返回", "前进", "向上", "back", "forward", "up", "go back", "go forward",
        "返回上一页", "前进下一页", "後退", "前進", "戻る", "進む"
    ]

    /// Preloaded reverse dictionary mapping localized macOS system folder names (e.g. `"用户"` -> `"Users"`,
    /// `"下载"` -> `"Downloads"`, `"文稿"` -> `"Documents"`, `"桌面"` -> `"Desktop"`) from macOS's
    /// `/System/Library/CoreServices/SystemFolderLocalizations/*.lproj/SystemFolderLocalizations.strings`
    /// plus built-in fallbacks so unlocalized processes still resolve localized breadcrumb buttons in < 0.2ms.
    private static let localizedSystemFolderReverseMap: [String: [String]] = buildLocalizedSystemFolderReverseMap()

    private static func buildLocalizedSystemFolderReverseMap() -> [String: [String]] {
        var map: [String: [String]] = [:]

        func insert(localized: String, canonical: String) {
            let key = localized.trimmingCharacters(in: .whitespacesAndNewlines)
            let val = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty, key != val else { return }
            var bucket = map[key] ?? []
            if !bucket.contains(val) {
                bucket.append(val)
                map[key] = bucket
            }
        }

        // Built-in core zh-Hans / zh-Hant / common localizations as zero-IO guarantee
        let builtinPairs: [(String, String)] = [
            ("用户", "Users"), ("使用者", "Users"),
            ("应用程序", "Applications"), ("應用程式", "Applications"),
            ("资源库", "Library"), ("資源庫", "Library"),
            ("系统", "System"), ("系統", "System"),
            ("桌面", "Desktop"),
            ("文稿", "Documents"), ("文件", "Documents"),
            ("下载", "Downloads"), ("下載", "Downloads"),
            ("图片", "Pictures"), ("圖片", "Pictures"),
            ("影片", "Movies"), ("電影", "Movies"),
            ("音乐", "Music"), ("音樂", "Music"),
            ("公共", "Public"), ("公用", "Public"),
            ("共享", "Shared"),
            ("站点", "Sites"), ("網站", "Sites"),
            ("实用工具", "Utilities"), ("工具程式", "Utilities")
        ]
        for (loc, canon) in builtinPairs {
            insert(localized: loc, canonical: canon)
        }

        // Only load the user's active preferred locales + English/Chinese fallbacks rather than
        // parsing all ~40 macOS `.lproj` plists into heap memory.
        let baseDir = URL(fileURLWithPath: "/System/Library/CoreServices/SystemFolderLocalizations", isDirectory: true)
        var candidateLocaleFolders: [String] = ["en", "zh_CN", "zh_TW", "zh_HK"]
        for lang in Locale.preferredLanguages.prefix(4) {
            let normalized = lang.replacingOccurrences(of: "-", with: "_")
            if !candidateLocaleFolders.contains(normalized) {
                candidateLocaleFolders.append(normalized)
            }
            if let primary = normalized.split(separator: "_").first.map(String.init),
               !candidateLocaleFolders.contains(primary) {
                candidateLocaleFolders.append(primary)
            }
        }
        autoreleasepool {
            for localeName in candidateLocaleFolders {
                let stringsURL = baseDir
                    .appendingPathComponent("\(localeName).lproj", isDirectory: true)
                    .appendingPathComponent("SystemFolderLocalizations.strings")
                if let dict = NSDictionary(contentsOf: stringsURL) as? [String: String] {
                    for (canonical, localized) in dict {
                        insert(localized: localized, canonical: canonical)
                    }
                }
            }
        }

        return map
    }

    /// Resolves an ordered array of breadcrumb button titles (such as QSpace Pro's
    /// `["Macintosh HD", "用户", "lesir", "下载"]` or `["Macintosh HD", "Users", "lesir", "code", "fos"]`)
    /// into a verified local POSIX directory path (`"/Users/lesir/Downloads"`).
    public static func resolveBreadcrumbSegments(
        _ rawSegments: [String],
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory(),
        rootVolumeName: String? = nil
    ) -> String? {
        let segments = rawSegments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != ">" && $0 != "›" && $0 != "/" }
        guard !segments.isEmpty else { return nil }

        // If a single segment is already an explicit POSIX/tilde/file:// path, resolve directly.
        if segments.count == 1, let direct = normalizedPathOrURLCandidate(segments[0]) {
            return FolderPathNormalizer.resolveLocalDirectoryURL(
                from: direct,
                mode: .fileURLOrPOSIX,
                fileSystem: fileSystem,
                homeDirectory: homeDirectory
            )?.path(percentEncoded: false)
        }

        let resolvedRootName = rootVolumeName ?? FileManager.default.displayName(atPath: "/")
        let normalizedHome = FolderEntry.normalizePath(homeDirectory)
        let homeLastComponent = (normalizedHome as NSString).lastPathComponent

        var currentPath: String
        var startIndex = 0

        let first = segments[0]
        if first == resolvedRootName || first == "Macintosh HD" {
            currentPath = "/"
            startIndex = 1
        } else if first == "~" || (!homeLastComponent.isEmpty && first == homeLastComponent && fileSystem.isExistingDirectory(atPath: normalizedHome)) {
            currentPath = normalizedHome
            startIndex = 1
        } else if fileSystem.isExistingDirectory(atPath: "/Volumes/\(first)") {
            currentPath = "/Volumes/\(first)"
            startIndex = 1
        } else if fileSystem.isExistingDirectory(atPath: "/\(first)") {
            currentPath = "/\(first)"
            startIndex = 1
        } else if let canonicalMatches = localizedSystemFolderReverseMap[first],
                  let matchedRootChild = canonicalMatches.first(where: { fileSystem.isExistingDirectory(atPath: "/\($0)") }) {
            currentPath = "/\(matchedRootChild)"
            startIndex = 1
        } else {
            return nil
        }

        for idx in startIndex..<segments.count {
            let segment = segments[idx]
            let directChild = currentPath == "/" ? "/\(segment)" : "\(currentPath)/\(segment)"
            if fileSystem.isExistingDirectory(atPath: directChild) {
                currentPath = FolderEntry.normalizePath(directChild)
                continue
            }

            if let canonicalCandidates = localizedSystemFolderReverseMap[segment],
               let matchedCanonical = canonicalCandidates.first(where: { candidate in
                   let candidatePath = currentPath == "/" ? "/\(candidate)" : "\(currentPath)/\(candidate)"
                   return fileSystem.isExistingDirectory(atPath: candidatePath)
               }) {
                let candidatePath = currentPath == "/" ? "/\(matchedCanonical)" : "\(currentPath)/\(matchedCanonical)"
                currentPath = FolderEntry.normalizePath(candidatePath)
                continue
            }

            // Fallback for custom `.localized` folders on disk: check immediate child directories' displayName.
            if let children = try? FileManager.default.contentsOfDirectory(atPath: currentPath) {
                var matchedCustomLocalized: String?
                for childName in children where !childName.hasPrefix(".") {
                    let fullChild = currentPath == "/" ? "/\(childName)" : "\(currentPath)/\(childName)"
                    if fileSystem.isExistingDirectory(atPath: fullChild),
                       FileManager.default.displayName(atPath: fullChild) == segment {
                        matchedCustomLocalized = FolderEntry.normalizePath(fullChild)
                        break
                    }
                }
                if let matchedCustomLocalized {
                    currentPath = matchedCustomLocalized
                    continue
                }
            }

            return nil
        }

        guard fileSystem.isExistingDirectory(atPath: currentPath) else {
            return nil
        }
        return FolderEntry.normalizePath(currentPath)
    }

    /// Performs a fast, shallow scan (depth <= 5, skipping `AXScrollArea` / `AXOutline` / `AXToolbar`)
    /// across split-pane groups in QSpace / QSpace Pro to extract each pane's breadcrumb button trail.
    private func scanBreadcrumbBarPaths(in window: AXUIElement) -> [String] {
        var resolvedPaths: [String] = []
        var seen: Set<String> = []
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < 48 {
            let current = queue[head]
            head += 1
            visited += 1

            let children = copyChildren(from: current.element)
            guard !children.isEmpty else { continue }

            var buttonTitles: [String] = []
            var sawNavigationButton = false

            for child in children {
                AXUIElementSetMessagingTimeout(child, Self.messagingTimeoutSeconds)
                let role = copyStringAttribute(kAXRoleAttribute, from: child) ?? ""
                if role == kAXButtonRole {
                    let desc = (copyStringAttribute(kAXDescriptionAttribute, from: child) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if Self.navigationButtonLabels.contains(desc) {
                        sawNavigationButton = true
                        continue
                    }
                    let title = (copyStringAttribute(kAXTitleAttribute, from: child)
                        ?? copyStringAttribute(kAXHelpAttribute, from: child)
                        ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty && !Self.navigationButtonLabels.contains(title.lowercased()) {
                        buttonTitles.append(title)
                    }
                } else if current.depth < 5 && (role == kAXSplitGroupRole || role == kAXGroupRole) {
                    queue.append((child, current.depth + 1))
                }
            }

            if (sawNavigationButton || buttonTitles.count >= 2),
               let resolved = Self.resolveBreadcrumbSegments(buttonTitles),
               seen.insert(resolved).inserted {
                resolvedPaths.append(resolved)
            }
        }

        return resolvedPaths
    }

    private func extractStrictURLOrProxyLocation(from element: AXUIElement) -> String? {
        if let urlStr = Self.normalizedPathOrURLCandidate(copyURLStringAttribute(kAXURLAttribute, from: element)) {
            return urlStr
        }
        if let docStr = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXDocumentAttribute, from: element)) {
            return docStr
        }
        if let proxy = copyAXElementAttribute(kAXProxyAttribute, from: element) {
            return extractLocationFromProxyOrTitleElement(proxy)
        }
        return nil
    }

    private func copyChildren(from element: AXUIElement) -> [AXUIElement] {
        var childrenRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef)
        guard err == .success, let children = childrenRef as? [AXUIElement] else {
            return []
        }
        return children
    }

    private func copyAXElementAttribute(_ attribute: String, from element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    // MARK: - Bounded Descendant Scan

    /// Returns `true` for container roles (file lists, sidebars, menus, scroll bars, images)
    /// whose descendants should never be traversed when searching a file manager window for
    /// address bars, path controls, or tab bars (prevents burning the node budget on file rows).
    public static func shouldSkipSubtreeInPathScan(role: String) -> Bool {
        switch role {
        case kAXOutlineRole,
             kAXTableRole,
             kAXBrowserRole,
             kAXListRole,
             kAXSheetRole,
             kAXDrawerRole,
             kAXMenuRole,
             kAXMenuBarRole,
             kAXScrollBarRole,
             kAXImageRole:
            return true
        default:
            return false
        }
    }

    /// Returns `true` for AX roles that commonly expose folder paths or URLs in file manager chrome
    /// (address combo boxes, path controls, text fields, path buttons, tab groups, toolbars).
    public static func isPathBearingRole(_ role: String) -> Bool {
        switch role {
        case kAXComboBoxRole,
             kAXTextFieldRole,
             kAXStaticTextRole,
             kAXPopUpButtonRole,
             kAXMenuButtonRole,
             kAXButtonRole,
             kAXRadioButtonRole,
             kAXTabGroupRole,
             kAXGroupRole,
             kAXToolbarRole,
             "AXPathControl":
            return true
        default:
            return false
        }
    }

    private func scanPathCandidates(in root: AXUIElement) -> [String] {
        var found: [String] = []
        var seenStrings: Set<String> = []
        var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < Self.maxScanNodesPerWindow {
            let current = queue[head]
            head += 1
            visited += 1

            if current.depth > 0 {
                AXUIElementSetMessagingTimeout(current.element, Self.messagingTimeoutSeconds)
                let role = copyStringAttribute(kAXRoleAttribute, from: current.element) ?? ""
                if Self.shouldSkipSubtreeInPathScan(role: role) {
                    continue
                }
                if role == "AXPathControl" {
                    let pathItems = extractOrderedPathBarURLs(from: current.element)
                    if let leaf = Self.selectPathBarLeafLocation(from: pathItems),
                       seenStrings.insert(leaf).inserted {
                        found.append(leaf)
                    }
                    continue
                }
                if Self.isPathBearingRole(role) {
                    for candidate in extractPathStrings(from: current.element) {
                        if seenStrings.insert(candidate).inserted {
                            found.append(candidate)
                        }
                    }
                }
            }

            guard current.depth < Self.maxScanDepth else { continue }
            var childrenRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(current.element, kAXChildrenAttribute as CFString, &childrenRef)
            if err == .success, let children = childrenRef as? [AXUIElement] {
                for child in children {
                    if queue.count >= Self.maxScanNodesPerWindow * 2 {
                        break
                    }
                    queue.append((child, current.depth + 1))
                }
            }
        }

        return found
    }

    private func extractPathStrings(from element: AXUIElement) -> [String] {
        var results: [String] = []

        if let urlStr = Self.normalizedPathOrURLCandidate(copyURLStringAttribute(kAXURLAttribute, from: element)) {
            results.append(urlStr)
        }
        if let doc = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXDocumentAttribute, from: element)) {
            results.append(doc)
        }
        if let proxy = copyAXElementAttribute(kAXProxyAttribute, from: element),
           let proxyLoc = extractLocationFromProxyOrTitleElement(proxy) {
            results.append(proxyLoc)
        }
        if let value = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXValueAttribute, from: element)) {
            results.append(value)
        }
        if let desc = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXDescriptionAttribute, from: element)) {
            results.append(desc)
        }
        if let title = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXTitleAttribute, from: element)) {
            results.append(title)
        }
        if let help = Self.normalizedPathOrURLCandidate(copyStringAttribute(kAXHelpAttribute, from: element)) {
            results.append(help)
        }

        return results
    }

    private func copyStringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let value else { return nil }
        if let str = value as? String {
            return str
        }
        if let url = value as? URL {
            return url.absoluteString
        }
        return nil
    }

    private func copyURLStringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let value else { return nil }
        if let url = value as? URL {
            return url.absoluteString
        }
        if let str = value as? String {
            return str
        }
        return nil
    }
}

// MARK: - Event-Driven Proactive File Manager AX Watcher

private final class FileManagerAXCallbackBox: @unchecked Sendable {
    let pid: pid_t
    var handler: (@MainActor (pid_t) -> Void)?

    init(pid: pid_t, handler: @escaping @MainActor (pid_t) -> Void) {
        self.pid = pid
        self.handler = handler
    }
}

private func fileManagerWatcherAXCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let box = Unmanaged<FileManagerAXCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
    let pid = box.pid
    DispatchQueue.main.async {
        autoreleasepool {
            MainActor.assumeIsolated {
                box.handler?(pid)
            }
        }
    }
}

/// Lightweight per-PID `AXObserver` registration for a running file manager process.
private final class WatchedFileManagerObserver {
    let pid: pid_t
    private let observer: AXObserver
    private let appElement: AXUIElement
    private let callbackBox: FileManagerAXCallbackBox
    private var registeredNotifications: [String] = []
    private var isInvalidated = false

    init?(pid: pid_t, notifications: [String], onEvent: @escaping @MainActor (pid_t) -> Void) {
        var created: AXObserver?
        let err = AXObserverCreate(pid, fileManagerWatcherAXCallback, &created)
        guard err == .success, let observer = created else {
            return nil
        }

        self.pid = pid
        self.observer = observer
        self.appElement = AXUIElementCreateApplication(pid)
        self.callbackBox = FileManagerAXCallbackBox(pid: pid, handler: onEvent)

        let refcon = Unmanaged.passUnretained(callbackBox).toOpaque()
        for notification in notifications {
            let addErr = AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
            if addErr == .success || addErr == .notificationAlreadyRegistered {
                registeredNotifications.append(notification)
            }
        }

        guard !registeredNotifications.isEmpty else {
            return nil
        }

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        callbackBox.handler = nil

        for notification in registeredNotifications {
            AXObserverRemoveNotification(observer, appElement, notification as CFString)
        }
        registeredNotifications.removeAll()

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        invalidate()
    }
}

/// Event-driven background watcher that attaches `AXObserver`s to running Finder, QSpace, and Bloom
/// processes so FOS keeps its in-memory `[FolderEntry]` cache warm *before* any Open/Save dialog opens.
///
/// Performance guarantees:
/// - Subscribes ONLY to low-frequency window/navigation notifications (`AXFocusedWindowChanged`,
///   `AXMainWindowChanged`, `AXWindowCreated`, `AXTitleChanged`). NEVER subscribes to noisy high-frequency
///   notifications (`AXValueChanged`, `AXFocusedUIElementChanged`, `AXUIElementDestroyed`) that fire
///   continuously on scrollbars, selections, progress bars, or FinderSync extensions.
/// - Debounces bursts (`defaultDebounceInterval = 0.35s`) and rate-limits refreshes
///   (`defaultMinimumRefreshInterval = 1.0s`) with optional per-PID event gating so non-frontmost
///   background file-manager activity consumes 0.0% idle CPU.
@MainActor
public final class FileManagerAXWatcher {
    public static let defaultDebounceInterval: TimeInterval = 0.35
    public static let defaultMinimumRefreshInterval: TimeInterval = 1.0
    public nonisolated static let activityKindUserInfoKey = "fileManagerKind"

    /// Low-frequency window/navigation AX notifications observed on watched file managers.
    public static let watchedNotifications: [String] = [
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
        kAXWindowCreatedNotification as String,
        kAXTitleChangedNotification as String
    ]

    public let debounceInterval: TimeInterval
    public let minimumRefreshInterval: TimeInterval

    private let appQuery: any ApplicationQuerying
    private let uptimeProvider: () -> TimeInterval
    private let screenLockChecker: () -> Bool
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter?
    private let distributedNotificationCenter: NotificationCenter?
    private var observersByPID: [pid_t: WatchedFileManagerObserver] = [:]
    private var kindByPID: [pid_t: FileManagerKind] = [:]
    private var lastSyncedEnabledKinds: Set<FileManagerKind>?
    private var lastSyncedAccessibilityTrusted: Bool = false
    private var debounceWorkItem: DispatchWorkItem?
    private var lastFiredUptime: TimeInterval = -.infinity
    private var onChangeHandler: (@MainActor () -> Void)?
    private var shouldHandleEventHandler: (@MainActor (pid_t) -> Bool)?
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []

    public init(
        appQuery: any ApplicationQuerying = SystemApplicationQuery.shared,
        debounceInterval: TimeInterval = FileManagerAXWatcher.defaultDebounceInterval,
        minimumRefreshInterval: TimeInterval = FileManagerAXWatcher.defaultMinimumRefreshInterval,
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        screenLockChecker: @escaping () -> Bool = { SystemAXFolderReader.isScreenLocked() },
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        distributedNotificationCenter: NotificationCenter? = DistributedNotificationCenter.default()
    ) {
        self.appQuery = appQuery
        self.debounceInterval = max(0.05, debounceInterval)
        self.minimumRefreshInterval = max(0, minimumRefreshInterval)
        self.uptimeProvider = uptimeProvider
        self.screenLockChecker = screenLockChecker
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.distributedNotificationCenter = distributedNotificationCenter

        installUnlockResyncObservers()
    }

    deinit {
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

    public var watchedPIDs: Set<pid_t> {
        Set(observersByPID.keys)
    }

    /// Synchronizes `AXObserver` registrations with the currently running enabled file managers.
    /// Automatically re-attaches observers cleanly once the screen unlocks after a lock-time teardown.
    public func syncWatchedApplications(
        enabledKinds: Set<FileManagerKind>,
        isAccessibilityTrusted: Bool,
        shouldHandleEvent: (@MainActor (pid_t) -> Bool)? = nil,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.onChangeHandler = onChange
        self.shouldHandleEventHandler = shouldHandleEvent
        self.lastSyncedEnabledKinds = enabledKinds
        self.lastSyncedAccessibilityTrusted = isAccessibilityTrusted

        guard isAccessibilityTrusted, !screenLockChecker() else {
            removeAllObservers()
            return
        }

        var desiredPIDs: Set<pid_t> = []
        var desiredKindsByPID: [pid_t: FileManagerKind] = [:]
        for kind in FileManagerKind.fileManagerApps where enabledKinds.contains(kind) {
            for bundleID in kind.bundleIdentifiers {
                for instance in appQuery.runningInstances(bundleIdentifier: bundleID) {
                    desiredPIDs.insert(instance.processIdentifier)
                    desiredKindsByPID[instance.processIdentifier] = kind
                }
            }
        }
        kindByPID = desiredKindsByPID

        // Remove observers for terminated or disabled apps
        for existingPID in Array(observersByPID.keys) where !desiredPIDs.contains(existingPID) {
            observersByPID[existingPID]?.invalidate()
            observersByPID.removeValue(forKey: existingPID)
        }

        // Attach observers for newly discovered PIDs (or PIDs detached while screen was locked)
        for pid in desiredPIDs where observersByPID[pid] == nil {
            if let observer = WatchedFileManagerObserver(
                pid: pid,
                notifications: Self.watchedNotifications,
                onEvent: { [weak self] eventPID in
                    self?.handleObservedEvent(from: eventPID)
                }
            ) {
                observersByPID[pid] = observer
            }
        }
    }

    public func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        onChangeHandler = nil
        shouldHandleEventHandler = nil
        lastSyncedEnabledKinds = nil
        lastSyncedAccessibilityTrusted = false
        kindByPID.removeAll()
        removeAllObservers()
    }

    /// Internal hook exposed for deterministic unit testing of debounce, rate-limiting, and PID gating.
    internal func handleObservedEvent(from pid: pid_t) {
        if let filter = shouldHandleEventHandler, !filter(pid) {
            return
        }
        var userInfo: [AnyHashable: Any] = ["pid": pid]
        if let kind = kindByPID[pid] {
            userInfo[Self.activityKindUserInfoKey] = kind.rawValue
        }
        notificationCenter.post(
            name: .fosFileManagerActivityDidOccur,
            object: nil,
            userInfo: userInfo
        )
        scheduleDebouncedChange()
    }

    private func installUnlockResyncObservers() {
        let resyncHandler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let enabledKinds = self.lastSyncedEnabledKinds,
                      let onChange = self.onChangeHandler else {
                    return
                }
                self.syncWatchedApplications(
                    enabledKinds: enabledKinds,
                    isAccessibilityTrusted: self.lastSyncedAccessibilityTrusted,
                    shouldHandleEvent: self.shouldHandleEventHandler,
                    onChange: onChange
                )
            }
        }

        if let wsCenter = workspaceNotificationCenter {
            workspaceObservers = [
                wsCenter.addObserver(
                    forName: NSWorkspace.didWakeNotification,
                    object: nil,
                    queue: .main,
                    using: resyncHandler
                ),
                wsCenter.addObserver(
                    forName: NSWorkspace.screensDidWakeNotification,
                    object: nil,
                    queue: .main,
                    using: resyncHandler
                )
            ]
        }

        if let dnc = distributedNotificationCenter {
            distributedObservers = [
                dnc.addObserver(
                    forName: Notification.Name("com.apple.screenIsUnlocked"),
                    object: nil,
                    queue: .main,
                    using: resyncHandler
                )
            ]
        }
    }

    private func removeAllObservers() {
        for (_, observer) in observersByPID {
            observer.invalidate()
        }
        observersByPID.removeAll()
    }

    private func scheduleDebouncedChange() {
        debounceWorkItem?.cancel()
        let now = uptimeProvider()
        let elapsedSinceLast = now - lastFiredUptime
        let rateLimitRemaining = max(0, minimumRefreshInterval - elapsedSinceLast)
        let delay = max(debounceInterval, rateLimitRemaining)

        let item = DispatchWorkItem { [weak self] in
            autoreleasepool {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.debounceWorkItem = nil
                    self.lastFiredUptime = self.uptimeProvider()
                    self.onChangeHandler?()
                }
            }
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
