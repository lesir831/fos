import AppKit
import ApplicationServices
import Darwin
import Foundation

public extension Notification.Name {
    /// Posted on `NotificationCenter.default` when an interactive macOS Automation TCC
    /// consent prompt finishes with a definitive user decision (`noErr` or `-1743`).
    /// `userInfo` contains `AppleScriptExecutor.consentBundleIdentifierUserInfoKey` (`String`)
    /// and `AppleScriptExecutor.consentStatusUserInfoKey` (`Int` raw `OSStatus`).
    static let fosAutomationPermissionDidResolve = Notification.Name("net.lesir.fos.automationPermissionDidResolve")
}

// MARK: - Automation Permission & Error Types

/// Result of a non-interactive macOS TCC Automation permission check
/// (`AEDeterminePermissionToAutomateTarget(..., askUserIfNeeded: false)`).
public enum AutomationPermissionStatus: Equatable, Hashable, Sendable {
    /// `noErr` (0) — FOS is authorized to send AppleEvents to this target app.
    case authorized
    /// `-1743` (`errAEEventNotPermitted`) — user denied Automation permission.
    case denied
    /// `-1744` (`errAEEventWouldRequireUserConsent`) — user has not yet consented.
    case requiresUserConsent
    /// `-600` (`procNotFound`) — target application is not running.
    case applicationNotRunning
    /// Any other `OSStatus` returned by AppleEvent Manager.
    case unknown(OSStatus)

    public init(osStatus: OSStatus) {
        switch osStatus {
        case noErr:
            self = .authorized
        case OSStatus(errAEEventNotPermitted): // -1743
            self = .denied
        case OSStatus(errAEEventWouldRequireUserConsent): // -1744
            self = .requiresUserConsent
        case OSStatus(procNotFound): // -600
            self = .applicationNotRunning
        default:
            self = .unknown(osStatus)
        }
    }
}

/// Controls how `AppleScriptExecutor` behaves when Automation permission returns `-1744` (needs consent).
public enum AutomationConsentPolicy: Equatable, Sendable {
    /// Never trigger a system Automation consent dialog; immediately throw `.requiresUserConsent`
    /// so providers fall back to `AXUIElement` silently.
    case neverPrompt
    /// When running inside a real `.app` bundle (and while the screen is unlocked), asynchronously
    /// trigger macOS's native consent dialog once per bundle identifier per `cooldownSeconds` on a
    /// dedicated background queue (attributed directly to `net.lesir.fos` via in-process
    /// `AEDeterminePermissionToAutomateTarget`). Outside a `.app` bundle (e.g., `swift test`),
    /// behaves like `.neverPrompt`.
    case promptOnceInAppBundle(cooldownSeconds: TimeInterval = 60)
}

/// Structured errors returned by `AppleScriptExecutor`, mapping macOS AppleEvent error codes.
public enum AppleScriptError: Error, LocalizedError, Equatable, Sendable {
    /// `-600` (`procNotFound`) or rejected by the pre-execution `NSRunningApplication` guard.
    case applicationNotRunning(bundleIdentifier: String)
    /// `-1743` (`errAEEventNotPermitted`) — Automation TCC denied by user/system.
    case permissionDenied(bundleIdentifier: String?)
    /// `-1744` (`errAEEventWouldRequireUserConsent`) — Automation TCC requires user consent.
    case requiresUserConsent(bundleIdentifier: String?)
    /// `-1712` (`errAETimeout`) or executor deadline exceeded.
    case timedOut(bundleIdentifier: String?, timeout: TimeInterval)
    /// AppleScript failed to compile (e.g. SDEF terminology mismatch `-2740`/`-2741`).
    case compilationFailed(code: Int, message: String)
    /// AppleScript failed during execution with another error code.
    case executionFailed(code: Int, message: String)
    /// The caller's Swift `Task` was cancelled before execution finished.
    case cancelled

    /// `true` when providers should fall back to `AXUIElement` inspection rather than aborting.
    public var shouldFallbackToAccessibility: Bool {
        switch self {
        case .permissionDenied, .requiresUserConsent, .timedOut, .compilationFailed, .executionFailed:
            return true
        case .applicationNotRunning, .cancelled:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .applicationNotRunning(bundleID):
            return "Target application '\(bundleID)' is not running."
        case let .permissionDenied(bundleID):
            return "Automation permission denied (-1743) for \(bundleID ?? "target app")."
        case let .requiresUserConsent(bundleID):
            return "Automation permission requires user consent (-1744) for \(bundleID ?? "target app")."
        case let .timedOut(bundleID, timeout):
            return "AppleScript timed out (-1712) after \(String(format: "%.1f", timeout))s for \(bundleID ?? "script")."
        case let .compilationFailed(code, message):
            return "AppleScript compilation failed (\(code)): \(message)"
        case let .executionFailed(code, message):
            return "AppleScript execution failed (\(code)): \(message)"
        case .cancelled:
            return "AppleScript execution was cancelled."
        }
    }

    /// Classifies an AppleScript / AppleEvent numeric error code into a structured `AppleScriptError`.
    public static func from(
        errorNumber: Int,
        message: String?,
        bundleIdentifier: String?,
        timeout: TimeInterval,
        isSyntaxError: Bool = false
    ) -> AppleScriptError {
        let resolvedMessage = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown AppleScript error"
        switch errorNumber {
        case -1743:
            return .permissionDenied(bundleIdentifier: bundleIdentifier)
        case -1744:
            return .requiresUserConsent(bundleIdentifier: bundleIdentifier)
        case -1712:
            return .timedOut(bundleIdentifier: bundleIdentifier, timeout: timeout)
        case -600:
            return .applicationNotRunning(bundleIdentifier: bundleIdentifier ?? "unknown")
        case -2740, -2741, -2752:
            return .compilationFailed(code: errorNumber, message: resolvedMessage)
        default:
            if isSyntaxError {
                return .compilationFailed(code: errorNumber, message: resolvedMessage)
            }
            return .executionFailed(code: errorNumber, message: resolvedMessage)
        }
    }
}

// MARK: - Protocol

/// Executes AppleScript off the main thread with strict timeout, cancellation,
/// running-application safety guard, and structured TCC error mapping.
public protocol AppleScriptExecuting: Sendable {
    func execute(
        source: String,
        targetBundleIdentifier: String?,
        timeout: TimeInterval
    ) async throws -> String

    func automationPermissionStatus(for bundleIdentifier: String) -> AutomationPermissionStatus
}

public extension AppleScriptExecuting {
    func execute(
        source: String,
        targetBundleIdentifier: String?
    ) async throws -> String {
        try await execute(
            source: source,
            targetBundleIdentifier: targetBundleIdentifier,
            timeout: AppleScriptExecutor.defaultTimeout
        )
    }
}

// MARK: - Hybrid In-Process TCC + Isolated /usr/bin/osascript Executor

/// Thread-safe, non-blocking AppleScript executor combining:
/// 1. **Bounded off-pool TCC Automation preflight & consent** (`AEDeterminePermissionToAutomateTarget`),
///    guaranteeing direct TCC attribution to FOS's own bundle identity (`net.lesir.fos`) and
///    `Info.plist`'s `NSAppleEventsUsageDescription`. Runs off the Swift concurrency cooperative
///    pool with a strict timeout (`defaultPermissionCheckTimeout = 0.6s`), skips consent prompts
///    while the screen is locked, and short-circuits non-interactive probes ONLY while an active
///    consent alert is currently in flight — so granting permission in System Settings takes effect
///    immediately without waiting for prompt cooldown.
/// 2. **Process-isolated `/usr/bin/osascript` execution** with strict deadline (`1.8s`) and
///    Swift `Task` cancellation (`SIGTERM` + fallback `SIGKILL`), plus an automatic **in-process
///    `NSAppleScript` fallback** on a dedicated serial background queue if `/usr/bin/osascript` ever
///    reports `-1743`/`-1744` despite in-process `AEDeterminePermissionToAutomateTarget` returning
///    `.authorized` (`noErr`) under Hardened Runtime.
/// 3. **Critical Running Guard**: verifies via `NSRunningApplication` that any targeted application
///    is currently running before touching AppleEvents or spawning `osascript`, preventing macOS from
///    auto-launching closed file managers.
public final class AppleScriptExecutor: AppleScriptExecuting, @unchecked Sendable {
    public static let shared = AppleScriptExecutor()
    public static let defaultTimeout: TimeInterval = 1.8
    public static let defaultPermissionCheckTimeout: TimeInterval = 0.6
    public static let defaultAuthorizedCacheTTL: TimeInterval = 300.0
    public static let consentBundleIdentifierUserInfoKey = "bundleIdentifier"
    public static let consentStatusUserInfoKey = "status"

    public typealias ScriptRunner = @Sendable (String, String?, TimeInterval) async throws -> String

    private static let osascriptExecutableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    private static let maxCachedCompiledScripts = 4

    private let appQuery: any ApplicationQuerying
    private let consentPolicy: AutomationConsentPolicy
    private let permissionCheckTimeout: TimeInterval
    private let authorizedCacheTTL: TimeInterval
    private let screenLockChecker: @Sendable () -> Bool
    private let isAppBundleChecker: @Sendable () -> Bool
    private let permissionProbe: @Sendable (String, Bool) -> OSStatus
    private let now: @Sendable () -> Date
    private let customSubprocessRunner: ScriptRunner?
    private let customInProcessRunner: ScriptRunner?
    private let workspaceNotificationCenter: NotificationCenter?
    private let distributedNotificationCenter: NotificationCenter?

    private let ioQueue: DispatchQueue
    private let permissionQueue: DispatchQueue
    private let timerQueue: DispatchQueue
    private let consentQueue: DispatchQueue
    private let inProcessScriptQueue: DispatchQueue

    private let stateLock = NSLock()
    private var consentAttemptsByBundleID: [String: Date] = [:]
    private var consentInFlightBundleIDs: Set<String> = []
    private var pendingConsentQueue: [String] = []
    private var inProcessPreferredBundleIDs: Set<String> = []
    private var authorizedUntilByBundleID: [String: Date] = [:]
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []

    // Accessed exclusively on serial `inProcessScriptQueue` (NSAppleScript is thread-affine).
    private nonisolated(unsafe) var compiledScriptsBySource: [String: NSAppleScript] = [:]
    private nonisolated(unsafe) var compiledScriptOrder: [String] = []

    public static func systemPermissionProbe(
        bundleIdentifier: String,
        askUserIfNeeded: Bool
    ) -> OSStatus {
        let targetDescriptor = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
        return AEDeterminePermissionToAutomateTarget(
            targetDescriptor.aeDesc,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )
    }

    public init(
        appQuery: any ApplicationQuerying = SystemApplicationQuery.shared,
        consentPolicy: AutomationConsentPolicy = .promptOnceInAppBundle(cooldownSeconds: 60),
        permissionCheckTimeout: TimeInterval = AppleScriptExecutor.defaultPermissionCheckTimeout,
        authorizedCacheTTL: TimeInterval = AppleScriptExecutor.defaultAuthorizedCacheTTL,
        screenLockChecker: @escaping @Sendable () -> Bool = { SystemAXFolderReader.isScreenLocked() },
        isAppBundleChecker: @escaping @Sendable () -> Bool = { Bundle.main.bundleURL.pathExtension == "app" },
        permissionProbe: @escaping @Sendable (String, Bool) -> OSStatus = AppleScriptExecutor.systemPermissionProbe,
        now: @escaping @Sendable () -> Date = Date.init,
        subprocessRunner: ScriptRunner? = nil,
        inProcessRunner: ScriptRunner? = nil,
        workspaceNotificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        distributedNotificationCenter: NotificationCenter? = DistributedNotificationCenter.default()
    ) {
        self.appQuery = appQuery
        self.consentPolicy = consentPolicy
        self.permissionCheckTimeout = max(0.05, permissionCheckTimeout)
        self.authorizedCacheTTL = max(0, authorizedCacheTTL)
        self.screenLockChecker = screenLockChecker
        self.isAppBundleChecker = isAppBundleChecker
        self.permissionProbe = permissionProbe
        self.now = now
        self.customSubprocessRunner = subprocessRunner
        self.customInProcessRunner = inProcessRunner
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.distributedNotificationCenter = distributedNotificationCenter
        self.ioQueue = DispatchQueue(
            label: "net.lesir.fos.applescript.io",
            qos: .userInitiated,
            attributes: .concurrent
        )
        self.permissionQueue = DispatchQueue(
            label: "net.lesir.fos.applescript.permission",
            qos: .userInitiated,
            attributes: .concurrent
        )
        self.timerQueue = DispatchQueue(label: "net.lesir.fos.applescript.timer", qos: .userInitiated)
        self.consentQueue = DispatchQueue(
            label: "net.lesir.fos.applescript.consent",
            qos: .utility
        )
        self.inProcessScriptQueue = DispatchQueue(
            label: "net.lesir.fos.applescript.inprocess",
            qos: .userInitiated
        )

        if let wsCenter = workspaceNotificationCenter {
            let termToken = wsCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                    ?? (notification.userInfo?[Self.consentBundleIdentifierUserInfoKey] as? String)
                if let bundleID, !bundleID.isEmpty {
                    self?.invalidateAuthorizationCache(for: bundleID)
                }
            }
            let wakeToken = wsCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateAllAuthorizationCaches()
            }
            let screenWakeToken = wsCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateAllAuthorizationCaches()
            }
            self.workspaceObservers = [termToken, wakeToken, screenWakeToken]
        }

        if let dnc = distributedNotificationCenter {
            let unlockToken = dnc.addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateAllAuthorizationCaches()
            }
            self.distributedObservers = [unlockToken]
        }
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

    public func automationPermissionStatus(for bundleIdentifier: String) -> AutomationPermissionStatus {
        guard appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
            return .applicationNotRunning
        }
        if isConsentPromptInFlight() {
            return .requiresUserConsent
        }
        let rawStatus = permissionProbe(bundleIdentifier, false)
        let resolved = AutomationPermissionStatus(osStatus: rawStatus)
        let currentTime = now()
        stateLock.withLock {
            if resolved == .authorized {
                _ = consentAttemptsByBundleID.removeValue(forKey: bundleIdentifier)
                if authorizedCacheTTL > 0 {
                    authorizedUntilByBundleID[bundleIdentifier] = currentTime.addingTimeInterval(authorizedCacheTTL)
                }
            } else {
                authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier)
                if resolved == .denied {
                    _ = consentAttemptsByBundleID.removeValue(forKey: bundleIdentifier)
                }
            }
        }
        return resolved
    }

    /// Intentionally a no-op in production: eagerly compiling `NSAppleScript` loads
    /// `AppleScript.component` -> `XprotectFramework` -> `yara.framework` (~45 MB of permanent
    /// dirty RAM). Finder & QSpace queries now execute via pure CoreServices AppleEvents
    /// (`DirectAppleEventClient`) with zero OpenScripting overhead.
    public func prewarmScripts(_ scripts: [(source: String, bundleIdentifier: String)]) {
        _ = scripts
    }

    /// Evicts any cached compiled `NSAppleScript` instances from the serial fallback queue.
    public func clearCompiledScriptCache() {
        inProcessScriptQueue.async { [weak self] in
            autoreleasepool {
                self?.compiledScriptsBySource.removeAll()
                self?.compiledScriptOrder.removeAll()
            }
        }
    }

    /// Invalidates the cached TCC authorization TTL for `bundleIdentifier` (e.g. if a live
    /// AppleEvent subsequently returns `-1743`, `-1744`, or `-600`, or the target app terminates).
    public func invalidateAuthorizationCache(for bundleIdentifier: String) {
        stateLock.withLock {
            _ = authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier)
        }
    }

    /// Invalidates all cached TCC authorization TTLs (e.g. on system wake or screen unlock).
    public func invalidateAllAuthorizationCaches() {
        stateLock.withLock {
            authorizedUntilByBundleID.removeAll(keepingCapacity: true)
        }
    }

    /// Verifies that `bundleIdentifier` is currently running and authorized for Automation TCC,
    /// reusing the short-TTL authorized cache, bounded off-pool probe, and serialized consent queue.
    /// Used by `DirectAppleEventClient` so pure-CoreServices AE queries share identical TCC semantics.
    public func verifyAutomationAuthorized(
        for bundleIdentifier: String,
        timeout: TimeInterval = AppleScriptExecutor.defaultTimeout
    ) async throws {
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        guard appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
            throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleIdentifier)
        }

        let effectiveTimeout = max(0.05, timeout)
        let preflightTimeout = min(effectiveTimeout, permissionCheckTimeout)
        let preflight = await checkAutomationPermissionAsync(
            for: bundleIdentifier,
            timeout: preflightTimeout
        )

        switch preflight {
        case .status(.authorized):
            let currentTime = now()
            stateLock.withLock {
                _ = consentAttemptsByBundleID.removeValue(forKey: bundleIdentifier)
                if authorizedCacheTTL > 0 {
                    authorizedUntilByBundleID[bundleIdentifier] = currentTime.addingTimeInterval(authorizedCacheTTL)
                }
            }
        case .status(.unknown):
            break
        case .status(.applicationNotRunning):
            stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier) }
            throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleIdentifier)
        case .status(.denied):
            stateLock.withLock {
                consentAttemptsByBundleID.removeValue(forKey: bundleIdentifier)
                inProcessPreferredBundleIDs.remove(bundleIdentifier)
                authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier)
            }
            throw AppleScriptError.permissionDenied(bundleIdentifier: bundleIdentifier)
        case .status(.requiresUserConsent):
            stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier) }
            maybeRequestConsentInBackground(for: bundleIdentifier)
            throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleIdentifier)
        case .shortCircuitedPendingConsent:
            maybeRequestConsentInBackground(for: bundleIdentifier)
            throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleIdentifier)
        case .timedOut:
            FOSLogger.providers.warning(
                "Automation permission preflight timed out after \(String(format: "%.2f", preflightTimeout))s for \(bundleIdentifier); falling back to AX"
            )
            throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleIdentifier)
        case .cancelled:
            throw AppleScriptError.cancelled
        }
    }

    /// Explicitly triggers macOS Automation consent for a running target app off the main thread.
    /// Serializes multiple requests on `consentQueue` so concurrent calls never stack TCC alerts
    /// or drop targets. Returns `.applicationNotRunning` without launching closed apps, and skips
    /// prompting while screen is locked.
    public func requestAutomationPermission(for bundleIdentifier: String) async -> AutomationPermissionStatus {
        guard appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
            return .applicationNotRunning
        }
        guard !screenLockChecker() else {
            FOSLogger.providers.debug("Skipping explicit Automation consent prompt while screen is locked for \(bundleIdentifier)")
            return .requiresUserConsent
        }

        return await withCheckedContinuation { continuation in
            consentQueue.async { [weak self] in
                autoreleasepool {
                    guard let self else {
                        continuation.resume(returning: .requiresUserConsent)
                        return
                    }
                    guard self.appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
                        continuation.resume(returning: .applicationNotRunning)
                        return
                    }
                    guard !self.screenLockChecker() else {
                        continuation.resume(returning: .requiresUserConsent)
                        return
                    }

                    let currentTime = self.now()
                    self.stateLock.withLock {
                        self.pendingConsentQueue.removeAll { $0 == bundleIdentifier }
                        self.consentInFlightBundleIDs.insert(bundleIdentifier)
                        self.consentAttemptsByBundleID[bundleIdentifier] = currentTime
                    }

                    let status = self.permissionProbe(bundleIdentifier, true)
                    self.finishConsentAttempt(for: bundleIdentifier, status: status)
                    continuation.resume(returning: AutomationPermissionStatus(osStatus: status))
                    self.consentQueue.async { [weak self] in
                        autoreleasepool {
                            self?.drainPendingConsentQueueOnConsentQueue()
                        }
                    }
                }
            }
        }
    }

    public func execute(
        source: String,
        targetBundleIdentifier: String?,
        timeout: TimeInterval = AppleScriptExecutor.defaultTimeout
    ) async throws -> String {
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }

        let effectiveTimeout = max(0.05, timeout)
        var confirmedInProcessAuthorized = false

        if let bundleID = targetBundleIdentifier {
            // CRITICAL GUARD: Never send AppleEvents to an app that is not running (would auto-launch it).
            guard appQuery.isRunning(bundleIdentifier: bundleID) else {
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)
            }

            let preflightTimeout = min(effectiveTimeout, permissionCheckTimeout)
            let preflight = await checkAutomationPermissionAsync(
                for: bundleID,
                timeout: preflightTimeout
            )

            switch preflight {
            case .status(.authorized):
                confirmedInProcessAuthorized = true
                let currentTime = now()
                stateLock.withLock {
                    _ = consentAttemptsByBundleID.removeValue(forKey: bundleID)
                    if authorizedCacheTTL > 0 {
                        authorizedUntilByBundleID[bundleID] = currentTime.addingTimeInterval(authorizedCacheTTL)
                    }
                }
            case .status(.unknown):
                break
            case .status(.applicationNotRunning):
                stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleID) }
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)
            case .status(.denied):
                stateLock.withLock {
                    consentAttemptsByBundleID.removeValue(forKey: bundleID)
                    inProcessPreferredBundleIDs.remove(bundleID)
                    authorizedUntilByBundleID.removeValue(forKey: bundleID)
                }
                throw AppleScriptError.permissionDenied(bundleIdentifier: bundleID)
            case .status(.requiresUserConsent):
                stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleID) }
                maybeRequestConsentInBackground(for: bundleID)
                throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleID)
            case .shortCircuitedPendingConsent:
                // Another consent alert is actively open on screen; queue this bundle ID for
                // serialized follow-up consent checking and fall back to AX immediately.
                maybeRequestConsentInBackground(for: bundleID)
                throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleID)
            case .timedOut:
                // `tccd` blocked on an external/pending TCC alert; fall back to AX immediately without stacking alerts.
                FOSLogger.providers.warning(
                    "Automation permission preflight timed out after \(String(format: "%.2f", preflightTimeout))s for \(bundleID); falling back to AX"
                )
                throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleID)
            case .cancelled:
                throw AppleScriptError.cancelled
            }
        }

        // Prefer out-of-process `/usr/bin/osascript` by default so rare AppleScript fallbacks
        // (e.g. Bloom) never load `AppleScript.component` / `yara.framework` (~45 MB) into FOS's
        // address space. Only use in-process execution when explicitly injected (tests) or after
        // a target previously hit Hardened Runtime child-process TCC failure (`inProcessPreferredBundleIDs`).
        if let bundleID = targetBundleIdentifier,
           confirmedInProcessAuthorized,
           (customInProcessRunner != nil || stateLock.withLock({ inProcessPreferredBundleIDs.contains(bundleID) })) {
            do {
                return try await executeInProcess(
                    source: source,
                    targetBundleIdentifier: bundleID,
                    timeout: effectiveTimeout
                )
            } catch let error as AppleScriptError {
                if Self.shouldInvalidateAuthorizationCache(for: error) {
                    stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleID) }
                }
                throw error
            }
        }

        do {
            return try await executeSubprocess(
                source: source,
                targetBundleIdentifier: targetBundleIdentifier,
                timeout: effectiveTimeout
            )
        } catch let error as AppleScriptError {
            // If in-process AEDeterminePermissionToAutomateTarget confirmed `.authorized` (`noErr`)
            // for our own bundle identity, but `/usr/bin/osascript` failed with `-1743`/`-1744` due
            // to child-process TCC attribution under Hardened Runtime, seamlessly retry in-process.
            if let bundleID = targetBundleIdentifier,
               confirmedInProcessAuthorized,
               Self.isTCCPermissionError(error) {
                FOSLogger.providers.info(
                    "osascript returned \(error.localizedDescription) despite in-process Automation authorization for \(bundleID); retrying in-process via NSAppleScript"
                )
                do {
                    let output = try await executeInProcess(
                        source: source,
                        targetBundleIdentifier: bundleID,
                        timeout: effectiveTimeout
                    )
                    stateLock.withLock {
                        _ = inProcessPreferredBundleIDs.insert(bundleID)
                    }
                    return output
                } catch let innerError as AppleScriptError {
                    if Self.shouldInvalidateAuthorizationCache(for: innerError) {
                        stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleID) }
                    }
                    throw innerError
                }
            }
            if let bundleID = targetBundleIdentifier,
               Self.shouldInvalidateAuthorizationCache(for: error) {
                stateLock.withLock { _ = authorizedUntilByBundleID.removeValue(forKey: bundleID) }
            }
            throw error
        }
    }

    private static func isTCCPermissionError(_ error: AppleScriptError) -> Bool {
        switch error {
        case .permissionDenied, .requiresUserConsent:
            return true
        default:
            return false
        }
    }

    private static func shouldInvalidateAuthorizationCache(for error: AppleScriptError) -> Bool {
        switch error {
        case .permissionDenied, .requiresUserConsent, .applicationNotRunning:
            return true
        default:
            return false
        }
    }

    private func executeSubprocess(
        source: String,
        targetBundleIdentifier: String?,
        timeout: TimeInterval
    ) async throws -> String {
        if let customSubprocessRunner {
            return try await customSubprocessRunner(source, targetBundleIdentifier, timeout)
        }
        return try await runOsascriptSubprocess(
            source: source,
            targetBundleIdentifier: targetBundleIdentifier,
            timeout: timeout
        )
    }

    private func executeInProcess(
        source: String,
        targetBundleIdentifier: String?,
        timeout: TimeInterval
    ) async throws -> String {
        if let customInProcessRunner {
            return try await customInProcessRunner(source, targetBundleIdentifier, timeout)
        }
        return try await runInProcessNSAppleScript(
            source: source,
            targetBundleIdentifier: targetBundleIdentifier,
            timeout: timeout
        )
    }

    // MARK: - Bounded Off-Pool TCC Permission Preflight

    private enum PermissionPreflightOutcome: Sendable {
        case status(AutomationPermissionStatus)
        case shortCircuitedPendingConsent
        case timedOut
        case cancelled
    }

    /// Returns `true` ONLY while an interactive Automation consent prompt is actively open on screen
    /// (since `tccd` serializes subsequent probes behind the open modal). Never blocks non-interactive
    /// `askUserIfNeeded: false` probes during post-prompt cooldown so manual grants in System Settings
    /// take effect immediately.
    private func isConsentPromptInFlight() -> Bool {
        stateLock.withLock { !consentInFlightBundleIDs.isEmpty }
    }

    private func checkAutomationPermissionAsync(
        for bundleIdentifier: String,
        timeout: TimeInterval
    ) async -> PermissionPreflightOutcome {
        if Task.isCancelled {
            return .cancelled
        }

        if isConsentPromptInFlight() {
            return .shortCircuitedPendingConsent
        }

        if authorizedCacheTTL > 0 {
            let currentTime = now()
            let hasValidCachedAuthorization = stateLock.withLock {
                guard let expiration = authorizedUntilByBundleID[bundleIdentifier] else {
                    return false
                }
                if currentTime < expiration {
                    return true
                }
                authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier)
                return false
            }
            if hasValidCachedAuthorization {
                return .status(.authorized)
            }
        }

        let box = OneShotValueBox<PermissionPreflightOutcome>()
        let probe = permissionProbe

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    box.resume(with: .timedOut)
                }

                guard box.install(continuation: continuation, timer: timer) else {
                    timer.cancel()
                    return
                }
                timer.resume()

                permissionQueue.async {
                    autoreleasepool {
                        if box.isFinished {
                            return
                        }
                        let status = probe(bundleIdentifier, false)
                        box.resume(with: .status(AutomationPermissionStatus(osStatus: status)))
                    }
                }
            }
        } onCancel: {
            box.resume(with: .cancelled)
        }
    }

    // MARK: - Subprocess Execution

    private func runOsascriptSubprocess(
        source: String,
        targetBundleIdentifier: String?,
        timeout: TimeInterval
    ) async throws -> String {
        let controller = SubprocessExecutionBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = Self.osascriptExecutableURL
                process.arguments = ["-"]

                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    controller.terminateAndResume(
                        with: .failure(
                            AppleScriptError.timedOut(
                                bundleIdentifier: targetBundleIdentifier,
                                timeout: timeout
                            )
                        )
                    )
                }

                guard controller.install(continuation: continuation, process: process, timer: timer) else {
                    timer.cancel()
                    return
                }

                let stdoutCollector = PipeDataCollector()
                let stderrCollector = PipeDataCollector()
                let readGroup = DispatchGroup()

                readGroup.enter()
                ioQueue.async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    stdoutCollector.set(data)
                    readGroup.leave()
                }

                readGroup.enter()
                ioQueue.async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    stderrCollector.set(data)
                    readGroup.leave()
                }

                process.terminationHandler = { [ioQueue] terminatedProcess in
                    readGroup.notify(queue: ioQueue) {
                        let stdoutData = stdoutCollector.snapshot()
                        let stderrData = stderrCollector.snapshot()

                        let exitStatus = terminatedProcess.terminationStatus
                        if exitStatus == 0 && terminatedProcess.terminationReason == .exit {
                            var output = String(data: stdoutData, encoding: .utf8) ?? ""
                            // `/usr/bin/osascript` appends a single trailing newline to printed results.
                            if output.hasSuffix("\r\n") {
                                output.removeLast(2)
                            } else if output.hasSuffix("\n") {
                                output.removeLast()
                            }
                            controller.resume(with: .success(output))
                        } else {
                            let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
                            let parsedError = Self.parseStderrError(
                                stderrText,
                                exitStatus: exitStatus,
                                bundleIdentifier: targetBundleIdentifier,
                                timeout: timeout
                            )
                            controller.resume(with: .failure(parsedError))
                        }
                    }
                }

                timer.resume()

                ioQueue.async {
                    guard !controller.isFinished else {
                        try? stdinPipe.fileHandleForWriting.close()
                        return
                    }

                    // Final running-app check immediately prior to spawning osascript.
                    if let bundleID = targetBundleIdentifier, !self.appQuery.isRunning(bundleIdentifier: bundleID) {
                        try? stdinPipe.fileHandleForWriting.close()
                        controller.resume(with: .failure(AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)))
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        try? stdinPipe.fileHandleForWriting.close()
                        controller.resume(
                            with: .failure(
                                AppleScriptError.executionFailed(
                                    code: -1,
                                    message: "Failed to launch /usr/bin/osascript: \(error.localizedDescription)"
                                )
                            )
                        )
                        return
                    }

                    // Write script source via stdin and close immediately so osascript executes.
                    do {
                        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(source.utf8))
                    } catch {
                        // Ignore broken pipe if process exited/terminated early.
                    }
                    try? stdinPipe.fileHandleForWriting.close()
                }
            }
        } onCancel: {
            controller.terminateAndResume(with: .failure(AppleScriptError.cancelled))
        }
    }

    // MARK: - Pre-Compiled In-Process NSAppleScript Execution (Direct Process TCC Attribution)

    private func cacheCompiledScriptOnInProcessQueue(_ script: NSAppleScript, for source: String) {
        if compiledScriptsBySource[source] == nil {
            if compiledScriptOrder.count >= Self.maxCachedCompiledScripts,
               let evictedKey = compiledScriptOrder.first {
                compiledScriptOrder.removeFirst()
                compiledScriptsBySource.removeValue(forKey: evictedKey)
            }
            compiledScriptOrder.append(source)
        }
        compiledScriptsBySource[source] = script
    }

    private func runInProcessNSAppleScript(
        source: String,
        targetBundleIdentifier: String?,
        timeout: TimeInterval
    ) async throws -> String {
        let box = OneShotValueBox<Result<String, Error>>()

        let outcome: Result<String, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    box.resume(
                        with: .failure(
                            AppleScriptError.timedOut(
                                bundleIdentifier: targetBundleIdentifier,
                                timeout: timeout
                            )
                        )
                    )
                }

                guard box.install(continuation: continuation, timer: timer) else {
                    timer.cancel()
                    return
                }
                timer.resume()

                inProcessScriptQueue.async { [weak self] in
                    autoreleasepool {
                        guard !box.isFinished else { return }
                        guard let self else {
                            box.resume(with: .failure(AppleScriptError.cancelled))
                            return
                        }

                        if let bundleID = targetBundleIdentifier, !self.appQuery.isRunning(bundleIdentifier: bundleID) {
                            box.resume(with: .failure(AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)))
                            return
                        }

                        let script: NSAppleScript
                        if let cached = self.compiledScriptsBySource[source] {
                            script = cached
                        } else {
                            guard let created = NSAppleScript(source: source) else {
                                box.resume(
                                    with: .failure(
                                        AppleScriptError.compilationFailed(
                                            code: -2740,
                                            message: "Failed to initialize NSAppleScript"
                                        )
                                    )
                                )
                                return
                            }
                            var compileError: NSDictionary?
                            if !created.compileAndReturnError(&compileError) {
                                let parsed = Self.parseNSAppleScriptError(
                                    compileError,
                                    bundleIdentifier: targetBundleIdentifier,
                                    timeout: timeout,
                                    isSyntaxError: true
                                )
                                box.resume(with: .failure(parsed))
                                return
                            }
                            self.cacheCompiledScriptOnInProcessQueue(created, for: source)
                            script = created
                        }

                        var execError: NSDictionary?
                        let descriptor = script.executeAndReturnError(&execError)
                        if let execError {
                            let parsed = Self.parseNSAppleScriptError(
                                execError,
                                bundleIdentifier: targetBundleIdentifier,
                                timeout: timeout,
                                isSyntaxError: false
                            )
                            box.resume(with: .failure(parsed))
                            return
                        }

                        let output = descriptor.stringValue ?? ""
                        box.resume(with: .success(output))
                    }
                }
            }
        } onCancel: {
            box.resume(with: .failure(AppleScriptError.cancelled))
        }

        return try outcome.get()
    }

    private static func parseNSAppleScriptError(
        _ errorInfo: NSDictionary?,
        bundleIdentifier: String?,
        timeout: TimeInterval,
        isSyntaxError: Bool
    ) -> AppleScriptError {
        let errorNumber = (errorInfo?[NSAppleScript.errorNumber] as? NSNumber)?.intValue
            ?? (isSyntaxError ? -2740 : -1)
        let message = (errorInfo?[NSAppleScript.errorMessage] as? String)
            ?? (errorInfo?[NSAppleScript.errorBriefMessage] as? String)
        return AppleScriptError.from(
            errorNumber: errorNumber,
            message: message,
            bundleIdentifier: bundleIdentifier,
            timeout: timeout,
            isSyntaxError: isSyntaxError
        )
    }

    // MARK: - Stderr Parsing (Locale-Independent)

    /// Parses `/usr/bin/osascript` stderr lines (e.g. `6:43: execution error: ... (-1743)` or
    /// `33:33: syntax error: ... (-2741)`) into a structured `AppleScriptError`.
    public static func parseStderrError(
        _ stderr: String,
        exitStatus: Int32 = 1,
        bundleIdentifier: String?,
        timeout: TimeInterval = AppleScriptExecutor.defaultTimeout
    ) -> AppleScriptError {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSyntaxError = trimmed.localizedCaseInsensitiveContains("syntax error:")

        if let numericCode = extractTrailingErrorCode(from: trimmed) {
            return AppleScriptError.from(
                errorNumber: numericCode,
                message: trimmed,
                bundleIdentifier: bundleIdentifier,
                timeout: timeout,
                isSyntaxError: isSyntaxError
            )
        }

        if isSyntaxError {
            return .compilationFailed(code: -2740, message: trimmed.isEmpty ? "AppleScript syntax error" : trimmed)
        }

        return .executionFailed(
            code: Int(exitStatus),
            message: trimmed.isEmpty ? "osascript exited with status \(exitStatus)" : trimmed
        )
    }

    /// Extracts the last parenthesized negative/positive integer error code such as `(-1743)` or `(-2741)`.
    private static func extractTrailingErrorCode(from text: String) -> Int? {
        guard let openIdx = text.lastIndex(of: "("),
              let closeIdx = text[openIdx...].firstIndex(of: ")"),
              openIdx < closeIdx else {
            return nil
        }
        let innerStart = text.index(after: openIdx)
        let candidate = text[innerStart..<closeIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(candidate)
    }

    // MARK: - Background TCC Consent Trigger (Serialized Multi-App Queue)

    private func maybeRequestConsentInBackground(for bundleIdentifier: String) {
        guard case let .promptOnceInAppBundle(cooldownSeconds) = consentPolicy else {
            return
        }
        guard isAppBundleChecker() else {
            FOSLogger.providers.debug("Skipping Automation consent prompt outside .app bundle for \(bundleIdentifier)")
            return
        }
        guard !screenLockChecker() else {
            FOSLogger.providers.debug("Skipping Automation consent prompt while screen is locked for \(bundleIdentifier)")
            return
        }
        guard appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
            return
        }

        let currentTime = now()
        let shouldStartImmediately: Bool = stateLock.withLock {
            if consentInFlightBundleIDs.contains(bundleIdentifier) {
                return false
            }
            if let lastAttempt = consentAttemptsByBundleID[bundleIdentifier],
               currentTime.timeIntervalSince(lastAttempt) < cooldownSeconds {
                return false
            }
            if !consentInFlightBundleIDs.isEmpty {
                // Another bundle's consent prompt is actively open on screen. Queue this bundle ID
                // in FIFO order so Finder, QSpace, and Bloom never starve or drop each other.
                if !pendingConsentQueue.contains(bundleIdentifier) {
                    pendingConsentQueue.append(bundleIdentifier)
                }
                return false
            }
            consentInFlightBundleIDs.insert(bundleIdentifier)
            consentAttemptsByBundleID[bundleIdentifier] = currentTime
            return true
        }

        guard shouldStartImmediately else { return }

        consentQueue.async { [weak self] in
            autoreleasepool {
                self?.runInFlightConsentPromptOnConsentQueue(for: bundleIdentifier)
            }
        }
    }

    private func runInFlightConsentPromptOnConsentQueue(for bundleIdentifier: String) {
        guard appQuery.isRunning(bundleIdentifier: bundleIdentifier), !screenLockChecker() else {
            stateLock.withLock {
                _ = consentInFlightBundleIDs.remove(bundleIdentifier)
                consentAttemptsByBundleID.removeValue(forKey: bundleIdentifier)
            }
            drainPendingConsentQueueOnConsentQueue()
            return
        }

        FOSLogger.providers.info("Requesting macOS Automation consent for \(bundleIdentifier)")
        let status = permissionProbe(bundleIdentifier, true)
        FOSLogger.providers.info("Automation consent result for \(bundleIdentifier): status=\(status)")
        finishConsentAttempt(for: bundleIdentifier, status: status)
        drainPendingConsentQueueOnConsentQueue()
    }

    /// Runs sequentially on the serial `consentQueue` after an active consent prompt finishes,
    /// checking each queued bundle ID non-interactively first and prompting only those that
    /// still require user consent (`-1744`).
    private func drainPendingConsentQueueOnConsentQueue() {
        guard case let .promptOnceInAppBundle(cooldownSeconds) = consentPolicy else {
            stateLock.withLock { pendingConsentQueue.removeAll() }
            return
        }

        while true {
            guard !screenLockChecker() else {
                stateLock.withLock { pendingConsentQueue.removeAll() }
                return
            }

            let nextBundleID: String? = stateLock.withLock {
                guard consentInFlightBundleIDs.isEmpty, !pendingConsentQueue.isEmpty else {
                    return nil
                }
                return pendingConsentQueue.removeFirst()
            }
            guard let bundleID = nextBundleID else {
                return
            }

            guard appQuery.isRunning(bundleIdentifier: bundleID) else {
                continue
            }

            let currentTime = now()
            let withinCooldown: Bool = stateLock.withLock {
                if let lastAttempt = consentAttemptsByBundleID[bundleID],
                   currentTime.timeIntervalSince(lastAttempt) < cooldownSeconds {
                    return true
                }
                return false
            }
            if withinCooldown {
                continue
            }

            // Probe non-interactively first so already-authorized or denied targets never pop an alert.
            let preStatus = permissionProbe(bundleID, false)
            let resolvedPre = AutomationPermissionStatus(osStatus: preStatus)
            switch resolvedPre {
            case .requiresUserConsent:
                guard appQuery.isRunning(bundleIdentifier: bundleID), !screenLockChecker() else {
                    continue
                }
                let promptTime = now()
                stateLock.withLock {
                    consentInFlightBundleIDs.insert(bundleID)
                    consentAttemptsByBundleID[bundleID] = promptTime
                }
                FOSLogger.providers.info("Requesting queued macOS Automation consent for \(bundleID)")
                let status = permissionProbe(bundleID, true)
                FOSLogger.providers.info("Queued Automation consent result for \(bundleID): status=\(status)")
                finishConsentAttempt(for: bundleID, status: status)
            case .authorized, .denied:
                stateLock.withLock {
                    _ = consentAttemptsByBundleID.removeValue(forKey: bundleID)
                }
            case .applicationNotRunning, .unknown:
                break
            }
        }
    }

    private func finishConsentAttempt(for bundleIdentifier: String, status: OSStatus) {
        let isDefinitive = (status == noErr || status == OSStatus(errAEEventNotPermitted))
        let currentTime = now()
        stateLock.withLock {
            _ = consentInFlightBundleIDs.remove(bundleIdentifier)
            pendingConsentQueue.removeAll { $0 == bundleIdentifier }
            if status == noErr && authorizedCacheTTL > 0 {
                authorizedUntilByBundleID[bundleIdentifier] = currentTime.addingTimeInterval(authorizedCacheTTL)
            } else {
                authorizedUntilByBundleID.removeValue(forKey: bundleIdentifier)
            }
            if isDefinitive {
                // User made a definitive decision (Allow or Don't Allow); clear unresolved cooldown
                // so the very next refresh observes the live TCC state immediately.
                consentAttemptsByBundleID.removeValue(forKey: bundleIdentifier)
                inProcessPreferredBundleIDs.remove(bundleIdentifier)
            }
        }
        if isDefinitive {
            NotificationCenter.default.post(
                name: .fosAutomationPermissionDidResolve,
                object: nil,
                userInfo: [
                    Self.consentBundleIdentifierUserInfoKey: bundleIdentifier,
                    Self.consentStatusUserInfoKey: Int(status)
                ]
            )
        }
    }
}

// MARK: - Thread-Safe Continuation Helpers

private final class PipeDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.withLock { data = newData }
    }

    func snapshot() -> Data {
        lock.withLock { data }
    }
}

/// Lock-protected one-shot continuation bridge for non-throwing async timeouts/cancellations.
private final class OneShotValueBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var timer: DispatchSourceTimer?
    private var completed = false
    private var pendingValue: Value?

    var isFinished: Bool {
        lock.withLock { completed }
    }

    func install(
        continuation: CheckedContinuation<Value, Never>,
        timer: DispatchSourceTimer
    ) -> Bool {
        let immediateValue: Value? = lock.withLock {
            if let pending = pendingValue {
                completed = true
                return pending
            }
            self.continuation = continuation
            self.timer = timer
            return nil
        }

        if let immediateValue {
            continuation.resume(returning: immediateValue)
            return false
        }
        return true
    }

    func resume(with value: Value) {
        let (cont, activeTimer): (CheckedContinuation<Value, Never>?, DispatchSourceTimer?) = lock.withLock {
            guard !completed else { return (nil, nil) }
            completed = true
            guard let cont = continuation else {
                pendingValue = value
                return (nil, nil)
            }
            continuation = nil
            let t = timer
            timer = nil
            return (cont, t)
        }

        activeTimer?.cancel()
        cont?.resume(returning: value)
    }
}

/// Lock-protected one-shot continuation and process lifecycle controller guaranteeing
/// exactly-once resumption and deterministic subprocess termination on timeout or cancellation.
private final class SubprocessExecutionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var process: Process?
    private var timer: DispatchSourceTimer?
    private var completed = false
    private var pendingResult: Result<String, Error>?

    var isFinished: Bool {
        lock.withLock { completed }
    }

    func install(
        continuation: CheckedContinuation<String, Error>,
        process: Process,
        timer: DispatchSourceTimer
    ) -> Bool {
        let immediateResult: Result<String, Error>? = lock.withLock {
            if let pending = pendingResult {
                completed = true
                return pending
            }
            self.continuation = continuation
            self.process = process
            self.timer = timer
            return nil
        }

        if let immediateResult {
            continuation.resume(with: immediateResult)
            return false
        }
        return true
    }

    func resume(with result: Result<String, Error>) {
        let (cont, activeTimer): (CheckedContinuation<String, Error>?, DispatchSourceTimer?) = lock.withLock {
            guard !completed else { return (nil, nil) }
            completed = true
            guard let cont = continuation else {
                pendingResult = result
                return (nil, nil)
            }
            continuation = nil
            process = nil
            let t = timer
            timer = nil
            return (cont, t)
        }

        activeTimer?.cancel()
        cont?.resume(with: result)
    }

    func terminateAndResume(with result: Result<String, Error>) {
        let (cont, activeProcess, activeTimer): (CheckedContinuation<String, Error>?, Process?, DispatchSourceTimer?) = lock.withLock {
            guard !completed else { return (nil, nil, nil) }
            completed = true
            guard let cont = continuation else {
                pendingResult = result
                return (nil, nil, nil)
            }
            continuation = nil
            let p = process
            process = nil
            let t = timer
            timer = nil
            return (cont, p, t)
        }

        activeTimer?.cancel()
        if let activeProcess, activeProcess.isRunning {
            let pid = activeProcess.processIdentifier
            activeProcess.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.1) {
                if activeProcess.isRunning && pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
        cont?.resume(with: result)
    }
}
