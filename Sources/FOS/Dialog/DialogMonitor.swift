import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - Monitoring Environment Abstraction

/// Lightweight snapshot describing a running macOS application.
public struct RunningAppSnapshot: Equatable, Hashable, Sendable {
    public let pid: pid_t
    public let bundleIdentifier: String?
    public let localizedName: String?
    public let isHidden: Bool

    public init(
        pid: pid_t,
        bundleIdentifier: String?,
        localizedName: String?,
        isHidden: Bool = false
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.isHidden = isHidden
    }

    @MainActor
    public init(runningApplication app: NSRunningApplication) {
        self.pid = app.processIdentifier
        self.bundleIdentifier = app.bundleIdentifier
        self.localizedName = app.localizedName
        self.isHidden = app.isHidden
    }
}

/// Workspace and in-process focus lifecycle events observed by `DialogMonitor`.
public enum DialogEnvironmentEvent: Equatable, Sendable {
    case applicationActivated(RunningAppSnapshot)
    case applicationDeactivated(RunningAppSnapshot)
    case applicationHidden(RunningAppSnapshot)
    case applicationUnhidden(RunningAppSnapshot)
    case applicationTerminated(pid_t)
    case activeSpaceDidChange
    case ownApplicationStateChanged
    case ownWindowFocusChanged
}

/// Structured Accessibility notification delivered by `PerPIDAXObserver`, preserving both the
/// notification name and originating `AXUIElement` through a single coalesced main-queue hop.
public struct DialogAXNotificationEvent: @unchecked Sendable {
    public let pid: pid_t
    public let notification: String
    public let element: AXUIElement?

    public init(pid: pid_t, notification: String, element: AXUIElement? = nil) {
        self.pid = pid
        self.notification = notification
        self.element = element
    }
}

/// Rich dialog inspection result distinguishing a matched dialog, a transient emerging/animating
/// candidate (eligible for fast exponential retry without poisoning `idleNegativeCache`), and a
/// definitive non-dialog window.
public enum DialogDetectionOutcome {
    case matched(info: OpenSaveDialogInfo, axElement: AXUIElement?)
    case transientCandidate
    case none
}

/// Platform environment injected into `DialogMonitor` so live Accessibility/Workspace hooks
/// can be exercised cleanly in unit tests.
@MainActor
public protocol DialogMonitoringEnvironment: AnyObject {
    var ownPID: pid_t { get }
    var isAccessibilityTrusted: Bool { get }

    /// Whether FOS's own application (`ownPID`) is currently active and not hidden.
    var isOwnApplicationActive: Bool { get }

    /// Whether FOS's floating quick-jump bar (`FOSFloatingBarPanel`) currently holds key window focus.
    var isOwnFloatingBarFocused: Bool { get }

    /// Whether a non-dialog FOS window (such as `FOSPreferencesWindow`) currently holds key window focus.
    var isOwnNonDialogWindowFocused: Bool { get }

    /// Process identifier of an out-of-process `FOS --helper-floating-bar` UI helper, if running.
    var floatingBarHelperPID: pid_t? { get }

    /// Process identifier of an out-of-process `FOS --helper-status-menu` dropdown helper, if open.
    var statusMenuHelperPID: pid_t? { get }

    /// Process identifiers of any currently active out-of-process Test Open/Save dialog helpers.
    var testDialogHelperPIDs: Set<pid_t> { get }

    @discardableResult
    func requestAccessibilityPermission() -> Bool

    @discardableResult
    func openAccessibilitySettings() -> Bool

    func isScreenLocked() -> Bool
    func frontmostApplication() -> RunningAppSnapshot?
    func applicationInfo(for pid: pid_t) -> RunningAppSnapshot?

    /// Inspects `app` for an active, focused Open/Save dialog.
    ///
    /// - Parameters:
    ///   - app: Target application snapshot.
    ///   - allowBackgroundWindowFallback: `true` when `FOSFloatingBarPanel` holds key focus (so the host
    ///     app's `kAXFocusedWindow` may briefly be nil while its standalone `NSOpenPanel` stays topmost).
    ///   - isIdleSafetyTick: `true` when invoked from the low-frequency idle safety-net timer (allows
    ///     skipping unchanged non-dialog focused windows to keep idle CPU near 0.0%).
    func detectDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool
    ) -> (info: OpenSaveDialogInfo, axElement: AXUIElement?)?

    /// Detects FOS's own in-process `NSOpenPanel`/`NSSavePanel` ("Test Open/Save Dialog")
    /// when FOS is active, unhidden, and no non-dialog FOS window (e.g. Preferences) is key.
    func detectOwnAppKitDialog() -> OpenSaveDialogInfo?

    /// Verifies via WindowServer (`CGWindowListCopyWindowInfo(.optionOnScreenOnly)`) that `dialog`
    /// is currently on the active Space and not completely occluded behind another normal window.
    func isDialogWindowOnScreen(_ dialog: OpenSaveDialogInfo) -> Bool

    /// Invalidates any cached unchanged-focused-window negative inspection result.
    func invalidateIdleInspectionCache()

    func startWorkspaceObserver(onEvent: @escaping @MainActor (DialogEnvironmentEvent) -> Void)
    func stopWorkspaceObserver()

    func updateAXObservers(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvent: @escaping @MainActor () -> Void
    )
    func stopAXObservers()

    /// Rich dialog probe supporting direct-element inspection on `AXWindowCreated` / `AXSheetCreated`
    /// and distinguishing transient emerging candidates from definitive non-dialog windows.
    func probeDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool,
        triggerNotification: String?,
        candidateElement: AXUIElement?
    ) -> DialogDetectionOutcome

    /// Event-preserving AXObserver synchronization returning `true` when registration succeeded
    /// (or when no foreign PID is required) and `false` when registration failed transiently and
    /// should be retried with bounded exponential backoff.
    @discardableResult
    func updateAXObserversWithEvents(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvents: @escaping @MainActor ([DialogAXNotificationEvent]) -> Void
    ) -> Bool

    /// Single-IPC geometry-only frame read for active dialog `AXMoved` / `AXResized` callbacks,
    /// returning the dialog's updated AppKit global frame (or `nil` to fall back to full inspection).
    func readActiveDialogFrame(for dialog: OpenSaveDialogInfo, axElement: AXUIElement?) -> CGRect?
}

public extension DialogMonitoringEnvironment {
    var floatingBarHelperPID: pid_t? { nil }
    var statusMenuHelperPID: pid_t? { nil }
    var testDialogHelperPIDs: Set<pid_t> { [] }

    func probeDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool,
        triggerNotification: String?,
        candidateElement: AXUIElement?
    ) -> DialogDetectionOutcome {
        if let result = detectDialog(
            in: app,
            allowBackgroundWindowFallback: allowBackgroundWindowFallback,
            isIdleSafetyTick: isIdleSafetyTick
        ) {
            return .matched(info: result.info, axElement: result.axElement)
        }
        return .none
    }

    @discardableResult
    func updateAXObserversWithEvents(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvents: @escaping @MainActor ([DialogAXNotificationEvent]) -> Void
    ) -> Bool {
        updateAXObservers(
            foreignPID: foreignPID,
            dialogElement: dialogElement,
            dialogIsSheet: dialogIsSheet,
            onEvent: {
                onEvents([DialogAXNotificationEvent(
                    pid: foreignPID ?? 0,
                    notification: AXNotificationName.focusedWindowChanged,
                    element: nil
                )])
            }
        )
        return true
    }

    func readActiveDialogFrame(for dialog: OpenSaveDialogInfo, axElement: AXUIElement?) -> CGRect? {
        nil
    }
}

// MARK: - Safe Per-PID AXObserver Wrapper

private final class AXObserverCallbackBox: @unchecked Sendable {
    let pid: pid_t
    var isActive: Bool = true
    var handler: (@MainActor ([DialogAXNotificationEvent]) -> Void)?
    private var pendingEvents: [DialogAXNotificationEvent] = []
    private var isFlushScheduled: Bool = false

    init(pid: pid_t, handler: @escaping @MainActor ([DialogAXNotificationEvent]) -> Void) {
        self.pid = pid
        self.handler = handler
    }

    /// Coalesces AX notifications delivered on the Main RunLoop into ONE `DispatchQueue.main.async`
    /// flush preserving `(notification, element)` so callers never suffer a double async hop.
    func enqueueFromMainRunLoop(notification: String, element: AXUIElement) {
        guard isActive, handler != nil else { return }

        if notification == AXNotificationName.moved || notification == AXNotificationName.resized {
            if let existingIndex = pendingEvents.lastIndex(where: { $0.notification == notification }) {
                pendingEvents[existingIndex] = DialogAXNotificationEvent(
                    pid: pid,
                    notification: notification,
                    element: element
                )
            } else {
                pendingEvents.append(DialogAXNotificationEvent(
                    pid: pid,
                    notification: notification,
                    element: element
                ))
            }
        } else {
            pendingEvents.append(DialogAXNotificationEvent(
                pid: pid,
                notification: notification,
                element: element
            ))
        }

        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            autoreleasepool {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isFlushScheduled = false
                    let batch = self.pendingEvents
                    self.pendingEvents.removeAll(keepingCapacity: true)
                    guard self.isActive, !batch.isEmpty else { return }
                    self.handler?(batch)
                }
            }
        }
    }

    func clearPending() {
        pendingEvents.removeAll(keepingCapacity: false)
        isFlushScheduled = false
    }
}

private func dialogMonitorAXCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let box = Unmanaged<AXObserverCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
    guard box.isActive else { return }
    box.enqueueFromMainRunLoop(notification: notification as String, element: element)
}

/// Memory-safe RAII wrapper around a single PID's `AXObserver` attached to the main run loop.
///
/// Only observes the 5 low-frequency window/sheet lifecycle events on the application element
/// (omitting `AXUIElementDestroyed`, hide/deactivate duplicates already covered by `NSWorkspace`,
/// and `AXMoved`/`AXResized`). High-frequency geometry and destroy notifications are attached
/// strictly to the active Open/Save dialog element (and its parent window if it is an `AXSheet`)
/// and removed immediately when the dialog disappears or focus leaves the app.
private final class PerPIDAXObserver {
    let pid: pid_t
    private let observer: AXObserver
    private let appElement: AXUIElement
    private let callbackBox: AXObserverCallbackBox
    private var appRegistrations: [(element: AXUIElement, notification: String)] = []
    private var dialogRegistrations: [(element: AXUIElement, notification: String)] = []
    private var isInvalidated = false
    private(set) var isFullyRegistered = false

    /// Narrowed low-frequency app-level AX events: omits `AXUIElementDestroyed` (menu/popover/tooltip
    /// destruction storms), `AXMoved`/`AXResized`, and app hide/show/deactivate events already handled
    /// synchronously by `NSWorkspace`.
    private static let appNotifications: [String] = [
        AXNotificationName.focusedWindowChanged,
        AXNotificationName.mainWindowChanged,
        AXNotificationName.windowCreated,
        AXNotificationName.sheetCreated,
        AXNotificationName.windowDeminiaturized
    ]

    /// High-frequency geometry + lifecycle events attached ONLY to the currently active dialog.
    private static let dialogElementNotifications: [String] = [
        AXNotificationName.moved,
        AXNotificationName.resized,
        AXNotificationName.uiElementDestroyed,
        AXNotificationName.windowMiniaturized,
        AXNotificationName.windowDeminiaturized
    ]

    init?(pid: pid_t, onEvents: @escaping @MainActor ([DialogAXNotificationEvent]) -> Void) {
        var created: AXObserver?
        let err = AXObserverCreate(pid, dialogMonitorAXCallback, &created)
        guard err == .success, let observer = created else {
            return nil
        }

        self.pid = pid
        self.observer = observer
        self.appElement = AccessibilityHelper.applicationElement(
            pid: pid,
            timeout: AccessibilityHelper.passiveDetectionMessagingTimeout
        )
        self.callbackBox = AXObserverCallbackBox(pid: pid, handler: onEvents)

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        registerMissingAppNotifications()
        if appRegistrations.isEmpty {
            invalidate()
            return nil
        }
    }

    /// Re-attempts any app-level notifications that transiently failed during app launch.
    @discardableResult
    func registerMissingAppNotifications() -> Bool {
        guard !isInvalidated else { return false }
        let refcon = Unmanaged.passUnretained(callbackBox).toOpaque()
        var transientFailureCount = 0

        for notification in Self.appNotifications {
            if appRegistrations.contains(where: { $0.notification == notification }) {
                continue
            }
            let addErr = AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
            if addErr == .success || addErr == .notificationAlreadyRegistered {
                appRegistrations.append((appElement, notification))
            } else if addErr != .notificationUnsupported {
                transientFailureCount += 1
            }
        }

        isFullyRegistered = (transientFailureCount == 0 && !appRegistrations.isEmpty)
        return isFullyRegistered
    }

    func setActive(_ active: Bool, onEvents: (@MainActor ([DialogAXNotificationEvent]) -> Void)? = nil) {
        guard !isInvalidated else { return }
        if let onEvents {
            callbackBox.handler = onEvents
        }
        callbackBox.isActive = active
        if !active {
            callbackBox.clearPending()
        }
    }

    /// Replaces the currently observed dialog elements (removing previous registrations cleanly).
    func setObservedDialogElements(_ elements: [AXUIElement]) {
        guard !isInvalidated else { return }

        clearDialogRegistrations()
        guard !elements.isEmpty else { return }

        let refcon = Unmanaged.passUnretained(callbackBox).toOpaque()
        for element in elements {
            for notification in Self.dialogElementNotifications {
                let alreadyRegistered = dialogRegistrations.contains {
                    $0.notification == notification && CFEqual($0.element, element)
                }
                if alreadyRegistered { continue }

                let addErr = AXObserverAddNotification(observer, element, notification as CFString, refcon)
                if addErr == .success || addErr == .notificationAlreadyRegistered {
                    dialogRegistrations.append((element, notification))
                }
            }
        }
    }

    func clearDialogRegistrations() {
        for (element, notification) in dialogRegistrations {
            AXObserverRemoveNotification(observer, element, notification as CFString)
        }
        dialogRegistrations.removeAll()
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        callbackBox.isActive = false
        callbackBox.handler = nil
        callbackBox.clearPending()

        clearDialogRegistrations()
        for (element, notification) in appRegistrations {
            AXObserverRemoveNotification(observer, element, notification as CFString)
        }
        appRegistrations.removeAll()

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        invalidate()
    }
}

// MARK: - Live macOS Environment Implementation

@MainActor
public final class LiveDialogMonitoringEnvironment: DialogMonitoringEnvironment {
    /// Maximum number of warm per-PID `AXObserver`s retained in the LRU pool (~1–2 KB each).
    private static let maxCachedAXObservers = 8

    /// TTL for cached positive `AXIsProcessTrusted()` checks before periodic re-verification.
    private static let accessibilityTrustCacheTTL: TimeInterval = 10.0

    /// File manager / desktop bundle IDs whose normal browser windows never need structural BFS
    /// during idle safety-net ticks (explicit `open-panel`/`save-panel` and attached sheets are
    /// still detected immediately via AX events and identifier checks).
    private static let idleFileManagerBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.jinghaoshe.qspace.pro",
        "com.jinghaoshe.qspace",
        "com.bloomapp.bloom"
    ]

    private struct IdleNegativeCache {
        let pid: pid_t
        let focusedWindow: AXUIElement
    }

    private final class ObserverTeardownBox: @unchecked Sendable {
        var workspaceObservers: [NSObjectProtocol] = []
        var defaultCenterObservers: [NSObjectProtocol] = []
        var distributedObservers: [NSObjectProtocol] = []
        var axObserverPool: [pid_t: PerPIDAXObserver] = [:]
        var axObserverLRUOrder: [pid_t] = []
        var activeForeignPID: pid_t?

        func stopWorkspaceAndAppObservers() {
            let work: @Sendable () -> Void = {
                for token in self.workspaceObservers {
                    NSWorkspace.shared.notificationCenter.removeObserver(token)
                }
                self.workspaceObservers.removeAll()

                for token in self.defaultCenterObservers {
                    NotificationCenter.default.removeObserver(token)
                }
                self.defaultCenterObservers.removeAll()

                for token in self.distributedObservers {
                    DistributedNotificationCenter.default().removeObserver(token)
                }
                self.distributedObservers.removeAll()
            }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }

        func removeAXObserver(for pid: pid_t) {
            if let removed = axObserverPool.removeValue(forKey: pid) {
                removed.invalidate()
            }
            axObserverLRUOrder.removeAll { $0 == pid }
            if activeForeignPID == pid {
                activeForeignPID = nil
            }
        }

        func touchLRU(_ pid: pid_t) {
            axObserverLRUOrder.removeAll { $0 == pid }
            axObserverLRUOrder.append(pid)
        }

        func evictExcessLRUObservers(maxCount: Int, preserving preservedPID: pid_t?) {
            while axObserverPool.count > maxCount {
                guard let victimPID = axObserverLRUOrder.first(where: { $0 != preservedPID }) else {
                    break
                }
                removeAXObserver(for: victimPID)
            }
        }

        func stopAXObservers() {
            let work: @Sendable () -> Void = {
                for (_, observer) in self.axObserverPool {
                    observer.invalidate()
                }
                self.axObserverPool.removeAll()
                self.axObserverLRUOrder.removeAll()
                self.activeForeignPID = nil
            }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }
    }

    public let detector: DialogDetector
    public let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    private let externalFloatingBarStateProvider: (@MainActor () -> (helperPID: pid_t?, isKeyWindow: Bool))?
    private let statusMenuHelperPIDProvider: (@MainActor () -> pid_t?)?
    private let testDialogHelper: TestDialogHelper
    private let teardownBox = ObserverTeardownBox()
    private var observedDialogElement: AXUIElement?
    private var observedDialogIsSheet: Bool = false
    private var idleNegativeCache: IdleNegativeCache?
    private var lastInspectionWindowListRaw: AccessibilityHelper.RawWindowListSnapshot?
    private var pidActivationPolicyCache: [pid_t: NSApplication.ActivationPolicy] = [:]
    private var cachedScreenLocked: Bool?
    private var cachedAccessibilityTrusted: Bool?
    private var lastAccessibilityTrustCheckUptime: TimeInterval = -.infinity

    public init(
        detector: DialogDetector = DialogDetector(),
        externalFloatingBarStateProvider: (@MainActor () -> (helperPID: pid_t?, isKeyWindow: Bool))? = nil,
        statusMenuHelperPIDProvider: (@MainActor () -> pid_t?)? = nil,
        testDialogHelper: TestDialogHelper = .shared
    ) {
        self.detector = detector
        self.externalFloatingBarStateProvider = externalFloatingBarStateProvider
        self.statusMenuHelperPIDProvider = statusMenuHelperPIDProvider
        self.testDialogHelper = testDialogHelper
    }

    deinit {
        teardownBox.stopWorkspaceAndAppObservers()
        teardownBox.stopAXObservers()
    }

    public var isAccessibilityTrusted: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if cachedAccessibilityTrusted == true,
           (now - lastAccessibilityTrustCheckUptime) < Self.accessibilityTrustCacheTTL {
            return true
        }
        let trusted = AccessibilityHelper.isProcessTrusted
        cachedAccessibilityTrusted = trusted
        lastAccessibilityTrustCheckUptime = now
        return trusted
    }

    private func invalidateAccessibilityTrustCache() {
        cachedAccessibilityTrusted = nil
        lastAccessibilityTrustCheckUptime = -.infinity
    }

    public var isOwnApplicationActive: Bool {
        guard let app = NSApp else { return false }
        return app.isActive && !app.isHidden
    }

    public var floatingBarHelperPID: pid_t? {
        externalFloatingBarStateProvider?().helperPID
    }

    public var statusMenuHelperPID: pid_t? {
        statusMenuHelperPIDProvider?()
    }

    public var testDialogHelperPIDs: Set<pid_t> {
        testDialogHelper.activeHelperPIDs
    }

    public var isOwnFloatingBarFocused: Bool {
        if let state = externalFloatingBarStateProvider?() {
            if state.isKeyWindow {
                return true
            }
            if let helperPID = state.helperPID,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == helperPID {
                return true
            }
        }
        guard let app = NSApp, !app.isHidden else { return false }
        if let keyWindow = app.keyWindow,
           keyWindow.identifier == FOSWindowIdentifiers.floatingBarPanel,
           keyWindow.isVisible {
            return true
        }
        if app.windows.contains(where: {
            $0.identifier == FOSWindowIdentifiers.floatingBarPanel && $0.isVisible && $0.isKeyWindow
        }) {
            return true
        }
        // In-process floating bar focus guard: when FOS itself (`ownPID`) becomes frontmost with
        // no non-dialog FOS window focused (e.g., user clicked a filter pill/control inside the
        // non-activating panel, `didActivateApplication` fired before `FloatingBarPanel.didBecomeKey`,
        // or `DialogNavigator` just relinquished key focus while handing activation back to the host),
        // keep tracking the foreign dialog while `FOSFloatingBarPanel` is visible on screen.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
           !isOwnNonDialogWindowFocused,
           app.windows.contains(where: {
               $0.identifier == FOSWindowIdentifiers.floatingBarPanel && $0.isVisible
           }) {
            return true
        }
        return false
    }

    public var isOwnNonDialogWindowFocused: Bool {
        guard let app = NSApp, let keyWindow = app.keyWindow else { return false }
        return !isEligibleKeyWindowForOwnPanel(keyWindow)
    }

    @discardableResult
    public func requestAccessibilityPermission() -> Bool {
        let trusted = AccessibilityHelper.requestAccessibilityPermission(prompt: true)
        cachedAccessibilityTrusted = trusted
        lastAccessibilityTrustCheckUptime = ProcessInfo.processInfo.systemUptime
        return trusted
    }

    @discardableResult
    public func openAccessibilitySettings() -> Bool {
        AccessibilityHelper.openAccessibilitySystemSettings()
    }

    public func isScreenLocked() -> Bool {
        if let cachedScreenLocked {
            return cachedScreenLocked
        }
        return AccessibilityHelper.isScreenLocked()
    }

    public func frontmostApplication() -> RunningAppSnapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return RunningAppSnapshot(runningApplication: app)
    }

    public func applicationInfo(for pid: pid_t) -> RunningAppSnapshot? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return nil
        }
        return RunningAppSnapshot(runningApplication: app)
    }

    public func invalidateIdleInspectionCache() {
        idleNegativeCache = nil
        lastInspectionWindowListRaw = nil
    }

    public func detectDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool
    ) -> (info: OpenSaveDialogInfo, axElement: AXUIElement?)? {
        switch probeDialog(
            in: app,
            allowBackgroundWindowFallback: allowBackgroundWindowFallback,
            isIdleSafetyTick: isIdleSafetyTick,
            triggerNotification: nil,
            candidateElement: nil
        ) {
        case .matched(let info, let axElement):
            return (info, axElement)
        case .transientCandidate, .none:
            return nil
        }
    }

    public func probeDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool,
        triggerNotification: String?,
        candidateElement: AXUIElement?
    ) -> DialogDetectionOutcome {
        autoreleasepool {
            lastInspectionWindowListRaw = nil

            guard !app.isHidden else {
                return .none
            }

            // CRITICAL: Never walk `ownPID`'s ViewBridge remote AX children (`NSVBOpenPanel` / `openAndSavePanelService`)
            // or our own floating-bar helper's AX tree from the main thread.
            if app.pid == ownPID {
                if let own = detectOwnAppKitDialog() {
                    return .matched(info: own, axElement: nil)
                }
                return .none
            }
            if let helperPID = floatingBarHelperPID, app.pid == helperPID {
                return .none
            }
            if let menuPID = statusMenuHelperPID, app.pid == menuPID {
                return .none
            }

            let passiveTimeout = AccessibilityHelper.passiveDetectionMessagingTimeout
            var lazyRawWindowList: AccessibilityHelper.RawWindowListSnapshot?

            func ensureRawWindowList() -> AccessibilityHelper.RawWindowListSnapshot? {
                if let existing = lazyRawWindowList {
                    return existing
                }
                let fresh = AccessibilityHelper.onScreenWindowListRaw()
                lazyRawWindowList = fresh
                return fresh
            }

            let rawWindowNumberResolver: (pid_t, CGRect) -> CGWindowID? = { pid, axFrame in
                guard let snapshot = ensureRawWindowList() else { return nil }
                return AccessibilityHelper.matchWindowNumber(in: snapshot, ownerPID: pid, axFrame: axFrame)
            }

            let rawPowerboxResolver: (pid_t, CGRect) -> Bool = { _, axFrame in
                guard let snapshot = ensureRawWindowList() else { return false }
                return AccessibilityHelper.hasOverlappingPowerboxWindow(in: snapshot, axFrame: axFrame)
            }

            let isCreationTrigger = (triggerNotification == AXNotificationName.windowCreated)
                || (triggerNotification == AXNotificationName.sheetCreated)
            let isSheetTrigger = (triggerNotification == AXNotificationName.sheetCreated)
            let appElement = AccessibilityHelper.applicationElement(pid: app.pid, timeout: passiveTimeout)

            // Ultra-cheap idle safety-net fast path (~2 batched AX IPCs, 0 BFS, 0 CGWindowList calls):
            // if the exact same settled non-dialog focused window is still focused with no attached sheets, skip immediately.
            var prefetchedFocusedElement: AXUIElement?
            var hasPrefetchedFocusedElement = false

            if isIdleSafetyTick && !allowBackgroundWindowFallback && !isCreationTrigger {
                let (focusedElement, focusedErr) = AccessibilityHelper.elementAttributeWithError(
                    appElement,
                    AXAttributeName.focusedWindow,
                    timeout: passiveTimeout
                )
                if focusedErr == .apiDisabled {
                    invalidateAccessibilityTrustCache()
                    idleNegativeCache = nil
                    return .none
                }
                if focusedErr == .cannotComplete {
                    idleNegativeCache = nil
                    return .none
                }
                prefetchedFocusedElement = focusedElement
                hasPrefetchedFocusedElement = true

                let isKnownFileManager = app.bundleIdentifier.map {
                    Self.idleFileManagerBundleIDs.contains($0.lowercased())
                } ?? false

                if let focusedElement {
                    let fastCheck = AccessibilityHelper.copyIdentifierAndSheets(
                        focusedElement,
                        timeout: passiveTimeout
                    )
                    if fastCheck.error == .apiDisabled {
                        invalidateAccessibilityTrustCache()
                        idleNegativeCache = nil
                        return .none
                    }
                    if fastCheck.error == .success && fastCheck.sheets.isEmpty {
                        if let cache = idleNegativeCache,
                           cache.pid == app.pid,
                           CFEqual(cache.focusedWindow, focusedElement) {
                            return .none
                        }
                        if isKnownFileManager {
                            let isExplicitPanel = (fastCheck.identifier == DialogDetector.openPanelIdentifier)
                                || (fastCheck.identifier == DialogDetector.savePanelIdentifier)
                            if !isExplicitPanel {
                                return .none
                            }
                        }
                    }
                } else if isKnownFileManager {
                    return .none
                }
            }

            let directCandidateFetcher: (() -> (node: LiveAXNode?, error: AXError))? =
                (isCreationTrigger && candidateElement != nil) ? {
                    let element = candidateElement!
                    let (candNode, candErr) = LiveAXNode.withBatchedWindowAttributes(
                        element,
                        timeout: passiveTimeout
                    )
                    return (candErr == .success ? candNode : nil, candErr)
                } : nil

            var resolvedFocusedElement: AXUIElement?
            let focusedWindowFetcher: () -> (node: LiveAXNode?, error: AXError) = {
                let focusedElement: AXUIElement?
                if hasPrefetchedFocusedElement {
                    focusedElement = prefetchedFocusedElement
                } else {
                    let (fetched, focusedErr) = AccessibilityHelper.elementAttributeWithError(
                        appElement,
                        AXAttributeName.focusedWindow,
                        timeout: passiveTimeout
                    )
                    if focusedErr == .apiDisabled || focusedErr == .cannotComplete {
                        return (nil, focusedErr)
                    }
                    focusedElement = fetched
                }
                resolvedFocusedElement = focusedElement
                guard let focusedElement else {
                    return (nil, .success)
                }
                let batched = LiveAXNode.withBatchedWindowAttributes(
                    focusedElement,
                    timeout: passiveTimeout
                )
                if batched.error == .apiDisabled || batched.error == .cannotComplete {
                    return (nil, batched.error)
                }
                return (batched.node, batched.error)
            }

            let appNode = LiveAXNode(appElement, timeout: passiveTimeout)
            let evaluation = Self.evaluateCreationAndFocusedProbe(
                detector: detector,
                appPID: app.pid,
                appBundleID: app.bundleIdentifier,
                appName: app.localizedName,
                hasTriggerNotification: triggerNotification != nil,
                isCreationTrigger: isCreationTrigger,
                isSheetTrigger: isSheetTrigger,
                fetchDirectCandidate: directCandidateFetcher,
                fetchFocusedWindow: focusedWindowFetcher,
                appNode: appNode,
                allowBackgroundWindowFallback: allowBackgroundWindowFallback,
                windowNumberResolver: rawWindowNumberResolver,
                powerboxResolver: rawPowerboxResolver
            )

            if evaluation.sawAPIDisabled {
                invalidateAccessibilityTrustCache()
                idleNegativeCache = nil
                return .none
            }

            switch evaluation.outcome {
            case .matched(let info, _):
                idleNegativeCache = nil
                lastInspectionWindowListRaw = lazyRawWindowList
                return .matched(info: info, axElement: evaluation.detectedNode?.element)

            case .transientCandidate:
                idleNegativeCache = nil
                return .transientCandidate

            case .none:
                if evaluation.shouldCacheNegative, let focusedElement = resolvedFocusedElement {
                    idleNegativeCache = IdleNegativeCache(pid: app.pid, focusedWindow: focusedElement)
                } else {
                    idleNegativeCache = nil
                }
                return .none
            }
        }
    }

    /// Pure probe coordinator shared between live `LiveAXNode` detection and deterministic `AXNodeSnapshot`
    /// unit tests. When `AXWindowCreated` or `AXSheetCreated` delivers a transient/errored child sheet
    /// (e.g. "New Folder" or "Replace?" inside an already-active Save panel), records
    /// `sawTransientCandidate = true` and falls through to inspect `focusedWindow` instead of early-returning
    /// `.transientCandidate` and falsely dismissing the active dialog.
    internal static func evaluateCreationAndFocusedProbe<Node: AXInspectableNode>(
        detector: DialogDetector,
        appPID: pid_t,
        appBundleID: String?,
        appName: String?,
        hasTriggerNotification: Bool,
        isCreationTrigger: Bool,
        isSheetTrigger: Bool,
        fetchDirectCandidate: (() -> (node: Node?, error: AXError))?,
        fetchFocusedWindow: () -> (node: Node?, error: AXError),
        appNode: Node,
        allowBackgroundWindowFallback: Bool,
        primaryScreenHeight: CGFloat? = nil,
        windowNumberResolver: ((pid_t, CGRect) -> CGWindowID?)? = nil,
        powerboxResolver: ((pid_t, CGRect) -> Bool)? = nil
    ) -> (outcome: DialogDetectionOutcome, detectedNode: Node?, shouldCacheNegative: Bool, sawAPIDisabled: Bool) {
        var sawTransientCandidate = false

        // 1. Direct-candidate fast path on `AXWindowCreated` / `AXSheetCreated`:
        //    Inspect the newly created window/sheet in ONE batched AX IPC before `kAXFocusedWindow` updates.
        //    If the new element is transiently small or errors with `.cannotComplete`, do NOT early-return:
        //    fall through to `focusedWindow` so an already-active parent Open/Save dialog is never dismissed!
        if isCreationTrigger, let fetchDirectCandidate {
            let direct = fetchDirectCandidate()
            if direct.error == .apiDisabled {
                return (.none, nil, false, true)
            }
            if direct.error == .cannotComplete {
                sawTransientCandidate = true
            } else if direct.error == .success, let candNode = direct.node {
                if let detected = detector.classifyDirectCandidate(
                    candNode,
                    appPID: appPID,
                    appBundleID: appBundleID,
                    appName: appName,
                    primaryScreenHeight: primaryScreenHeight,
                    windowNumberResolver: windowNumberResolver,
                    powerboxResolver: powerboxResolver,
                    probePowerbox: false,
                    scanChildrenForSheets: isSheetTrigger
                ) {
                    return (.matched(info: detected.info, axElement: nil), detected.node, false, false)
                }
                if detector.isTransientDialogCandidate(candNode) {
                    sawTransientCandidate = true
                }
            }
        }

        // 2. Inspect `kAXFocusedWindow` (and app fallback if needed).
        let focused = fetchFocusedWindow()
        if focused.error == .apiDisabled {
            return (.none, nil, false, true)
        }
        if focused.error == .cannotComplete {
            let outcome: DialogDetectionOutcome = (sawTransientCandidate || hasTriggerNotification)
                ? .transientCandidate
                : .none
            return (outcome, nil, false, false)
        }

        let detected = detector.detectDialog(
            inApp: appNode,
            appPID: appPID,
            appBundleID: appBundleID,
            appName: appName,
            primaryScreenHeight: primaryScreenHeight,
            windowNumberResolver: windowNumberResolver,
            powerboxResolver: powerboxResolver,
            allowBackgroundWindowFallback: allowBackgroundWindowFallback,
            prefetchedFocusedWindow: .some(focused.node),
            probePowerbox: false,
            scanChildrenForSheets: isSheetTrigger
        )

        guard let detected else {
            if sawTransientCandidate {
                return (.transientCandidate, nil, false, false)
            }
            if let focusedNode = focused.node {
                if detector.isTransientDialogCandidate(focusedNode) {
                    return (.transientCandidate, nil, false, false)
                }
                // Strictly non-poisoning cache rule: NEVER store explicit panel IDs, sheets,
                // dialogs, nil/small frames, or AX errors into `idleNegativeCache`.
                let safeToCache = detector.isSafeForIdleNegativeCache(focusedNode, axError: focused.error)
                return (.none, nil, safeToCache, false)
            }
            return (isCreationTrigger ? .transientCandidate : .none, nil, false, false)
        }

        return (.matched(info: detected.info, axElement: nil), detected.node, false, false)
    }

    public func readActiveDialogFrame(for dialog: OpenSaveDialogInfo, axElement: AXUIElement?) -> CGRect? {
        guard let axElement else { return nil }
        let (axRect, err) = AccessibilityHelper.axFrameWithError(of: axElement)
        if err == .apiDisabled {
            invalidateAccessibilityTrustCache()
            return nil
        }
        guard err == .success, let axRect else { return nil }
        return ScreenCoordinateConverter.axToAppKit(axRect)
    }

    /// Detects FOS's own in-process `NSOpenPanel` / `NSSavePanel` ("Test Open/Save Dialog")
    /// ONLY when FOS is active, unhidden, on the active Space, and no non-dialog FOS window
    /// (such as `FOSPreferencesWindow`) holds key focus.
    public func detectOwnAppKitDialog() -> OpenSaveDialogInfo? {
        if let app = NSApp, app.isActive, !app.isHidden {
            let keyWindow = app.keyWindow
            if keyWindow == nil || isEligibleKeyWindowForOwnPanel(keyWindow!) {
                let candidatePanels: [NSWindow] = {
                    if let keyWindow, keyWindow is NSSavePanel {
                        return [keyWindow] + app.windows.filter { $0 !== keyWindow && ($0 is NSSavePanel) }
                    }
                    return app.windows.filter { $0 is NSSavePanel }
                }()

                for window in candidatePanels {
                    guard window.isVisible, !window.isMiniaturized else { continue }
                    if window.windowNumber > 0, !window.isOnActiveSpace {
                        continue
                    }
                    if let identifier = window.identifier?.rawValue,
                       DialogDetector.ignoredWindowIdentifiers.contains(identifier) {
                        continue
                    }

                    let frame = window.frame
                    guard frame.width >= DialogDetector.minimumDialogSize.width,
                          frame.height >= DialogDetector.minimumDialogSize.height else {
                        continue
                    }

                    let kind: DialogKind = (window is NSOpenPanel) ? .open : .save
                    let winNum: CGWindowID? = window.windowNumber > 0 ? CGWindowID(window.windowNumber) : nil
                    let isViewBridgePanel = window.className.contains("VB")
                    return OpenSaveDialogInfo(
                        pid: ownPID,
                        hostAppPID: nil,
                        appBundleID: Bundle.main.bundleIdentifier ?? "net.lesir.fos",
                        appName: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "FOS",
                        dialogKind: kind,
                        frame: frame,
                        windowNumber: winNum,
                        title: window.title.isEmpty ? nil : window.title,
                        isSheet: window.isSheet,
                        isPowerboxPanel: isViewBridgePanel
                    )
                }
            }
        }

        // Untrusted-Accessibility fallback for out-of-process Test Open/Save dialogs.
        if let helperDialog = testDialogHelper.activeOutOfProcessDialog,
           let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier == helperDialog.pid
            || frontmost.processIdentifier == floatingBarHelperPID
            || (!isAccessibilityTrusted && frontmost.processIdentifier == ownPID && isOwnFloatingBarFocused) {
            return helperDialog
        }
        return nil
    }

    public func isDialogWindowOnScreen(_ dialog: OpenSaveDialogInfo) -> Bool {
        autoreleasepool {
            // Own in-process AppKit panels are already verified via `isActive`, `!isHidden`,
            // `isVisible`, `!isMiniaturized`, and `isOnActiveSpace`.
            if dialog.pid == ownPID && dialog.hostAppPID == nil {
                return true
            }

            let rawSnapshot = lastInspectionWindowListRaw ?? AccessibilityHelper.onScreenWindowListRaw()
            lastInspectionWindowListRaw = nil
            guard let rawSnapshot else {
                return true
            }

            var ignoredPIDs: Set<pid_t> = []
            if let helperPID = floatingBarHelperPID {
                ignoredPIDs.insert(helperPID)
            }
            if let menuPID = statusMenuHelperPID {
                ignoredPIDs.insert(menuPID)
            }

            let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

            return AccessibilityHelper.isWindowVisibleOnScreen(
                in: rawSnapshot,
                windowNumber: dialog.windowNumber,
                ownerPID: dialog.pid,
                hostAppPID: dialog.hostAppPID,
                axFrame: dialog.axFrame(),
                ownPID: ownPID,
                ignoredPIDs: ignoredPIDs,
                isInactiveNonRegularPID: { [weak self] entryPID in
                    guard let self else { return false }
                    let policy: NSApplication.ActivationPolicy
                    if let cached = self.pidActivationPolicyCache[entryPID] {
                        policy = cached
                    } else if let app = NSRunningApplication(processIdentifier: entryPID) {
                        policy = app.activationPolicy
                        if self.pidActivationPolicyCache.count >= 256 {
                            self.pidActivationPolicyCache.removeAll(keepingCapacity: true)
                        }
                        self.pidActivationPolicyCache[entryPID] = policy
                    } else {
                        return false
                    }
                    guard policy != .regular else { return false }
                    return frontmostPID != entryPID
                }
            )
        }
    }

    private func isEligibleKeyWindowForOwnPanel(_ keyWindow: NSWindow) -> Bool {
        if keyWindow is NSSavePanel {
            return true
        }
        if let id = keyWindow.identifier?.rawValue,
           DialogDetector.passThroughFocusedWindowIdentifiers.contains(id) {
            return true
        }
        if keyWindow.sheetParent is NSSavePanel || keyWindow.parent is NSSavePanel {
            return true
        }
        return false
    }

    public func startWorkspaceObserver(onEvent: @escaping @MainActor (DialogEnvironmentEvent) -> Void) {
        stopWorkspaceObserver()

        cachedScreenLocked = AccessibilityHelper.isScreenLocked()
        let wsCenter = NSWorkspace.shared.notificationCenter

        let appEventSpecs: [(Notification.Name, @Sendable (RunningAppSnapshot) -> DialogEnvironmentEvent)] = [
            (NSWorkspace.didActivateApplicationNotification, { .applicationActivated($0) }),
            (NSWorkspace.didDeactivateApplicationNotification, { .applicationDeactivated($0) }),
            (NSWorkspace.didHideApplicationNotification, { .applicationHidden($0) }),
            (NSWorkspace.didUnhideApplicationNotification, { .applicationUnhidden($0) })
        ]

        for (name, makeEvent) in appEventSpecs {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    return
                }
                MainActor.assumeIsolated {
                    onEvent(makeEvent(RunningAppSnapshot(runningApplication: app)))
                }
            }
            teardownBox.workspaceObservers.append(token)
        }

        let terminateToken = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                self?.teardownBox.removeAXObserver(for: pid)
                self?.pidActivationPolicyCache.removeValue(forKey: pid)
                onEvent(.applicationTerminated(pid))
            }
        }
        teardownBox.workspaceObservers.append(terminateToken)

        let spaceToken = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                onEvent(.activeSpaceDidChange)
            }
        }
        teardownBox.workspaceObservers.append(spaceToken)

        let sessionResignToken = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedScreenLocked = true
            }
        }
        teardownBox.workspaceObservers.append(sessionResignToken)

        let sessionActiveToken = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedScreenLocked = AccessibilityHelper.isScreenLocked()
                onEvent(.activeSpaceDidChange)
            }
        }
        teardownBox.workspaceObservers.append(sessionActiveToken)

        let distributedCenter = DistributedNotificationCenter.default()
        let screenLockedToken = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedScreenLocked = true
            }
        }
        teardownBox.distributedObservers.append(screenLockedToken)

        let screenUnlockedToken = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cachedScreenLocked = false
                onEvent(.activeSpaceDidChange)
            }
        }
        teardownBox.distributedObservers.append(screenUnlockedToken)

        let defaultCenter = NotificationCenter.default
        let ownAppNotifications: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification
        ]
        for name in ownAppNotifications {
            let token = defaultCenter.addObserver(forName: name, object: NSApp, queue: .main) { _ in
                MainActor.assumeIsolated {
                    onEvent(.ownApplicationStateChanged)
                }
            }
            teardownBox.defaultCenterObservers.append(token)
        }

        let ownWindowNotifications: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification
        ]
        for name in ownWindowNotifications {
            let token = defaultCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    onEvent(.ownWindowFocusChanged)
                }
            }
            teardownBox.defaultCenterObservers.append(token)
        }
    }

    public func stopWorkspaceObserver() {
        teardownBox.stopWorkspaceAndAppObservers()
        cachedScreenLocked = nil
        pidActivationPolicyCache.removeAll()
    }

    public func updateAXObservers(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvent: @escaping @MainActor () -> Void
    ) {
        _ = updateAXObserversWithEvents(
            foreignPID: foreignPID,
            dialogElement: dialogElement,
            dialogIsSheet: dialogIsSheet,
            onEvents: { _ in onEvent() }
        )
    }

    @discardableResult
    public func updateAXObserversWithEvents(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvents: @escaping @MainActor ([DialogAXNotificationEvent]) -> Void
    ) -> Bool {
        // Deactivate previous active foreign observer (clearing its per-dialog move/resize
        // registrations while keeping its 5 low-frequency app notifications warm in the LRU pool).
        if let previousPID = teardownBox.activeForeignPID, previousPID != foreignPID {
            if let previousObserver = teardownBox.axObserverPool[previousPID] {
                previousObserver.clearDialogRegistrations()
                previousObserver.setActive(false)
            }
            teardownBox.activeForeignPID = nil
            observedDialogElement = nil
            observedDialogIsSheet = false
        }

        // Never install an AXObserver on `ownPID`, `floatingBarHelperPID`, or `statusMenuHelperPID`.
        guard let foreignPID,
              foreignPID != ownPID,
              foreignPID != floatingBarHelperPID,
              foreignPID != statusMenuHelperPID else {
            observedDialogElement = nil
            observedDialogIsSheet = false
            return true
        }

        let foreignObserver: PerPIDAXObserver
        let registrationSucceeded: Bool

        if let cached = teardownBox.axObserverPool[foreignPID] {
            foreignObserver = cached
            cached.setActive(true, onEvents: onEvents)
            teardownBox.touchLRU(foreignPID)
            registrationSucceeded = cached.isFullyRegistered || cached.registerMissingAppNotifications()
        } else {
            guard let created = PerPIDAXObserver(pid: foreignPID, onEvents: onEvents) else {
                observedDialogElement = nil
                observedDialogIsSheet = false
                return false
            }
            foreignObserver = created
            teardownBox.axObserverPool[foreignPID] = created
            teardownBox.touchLRU(foreignPID)
            teardownBox.evictExcessLRUObservers(
                maxCount: Self.maxCachedAXObservers,
                preserving: foreignPID
            )
            registrationSucceeded = created.isFullyRegistered
        }

        teardownBox.activeForeignPID = foreignPID

        // Attach move/resize/destroy notifications directly to the active dialog element
        // (and its parent document window when it is an attached AXSheet), or clear them when idle.
        if let dialogElement {
            let isDifferentElement = observedDialogElement.map { !CFEqual($0, dialogElement) } ?? true
            if isDifferentElement || observedDialogIsSheet != dialogIsSheet {
                observedDialogElement = dialogElement
                observedDialogIsSheet = dialogIsSheet

                var targets: [AXUIElement] = []
                if let elementPID = AccessibilityHelper.pid(of: dialogElement), elementPID == foreignObserver.pid {
                    targets.append(dialogElement)
                }
                if dialogIsSheet,
                   let parent = AccessibilityHelper.elementAttribute(
                       dialogElement,
                       AXAttributeName.parent,
                       timeout: AccessibilityHelper.passiveDetectionMessagingTimeout
                   ),
                   AccessibilityHelper.pid(of: parent) == foreignObserver.pid,
                   !targets.contains(where: { CFEqual($0, parent) }) {
                    targets.append(parent)
                }
                foreignObserver.setObservedDialogElements(targets)
            }
        } else if observedDialogElement != nil {
            observedDialogElement = nil
            observedDialogIsSheet = false
            foreignObserver.clearDialogRegistrations()
        }

        return registrationSucceeded
    }

    public func stopAXObservers() {
        teardownBox.stopAXObservers()
        observedDialogElement = nil
        observedDialogIsSheet = false
        idleNegativeCache = nil
        lastInspectionWindowListRaw = nil
    }
}

// MARK: - DialogMonitor

/// Real-time, event-driven macOS Open/Save dialog tracker conforming to `DialogTracking`.
///
/// Combines:
/// - `NSWorkspace` activation, deactivation, hide/unhide, termination, and active Space change notifications
/// - In-process `NSApplication` & `NSWindow` focus notifications for FOS's own windows (0ms)
/// - LRU-pooled per-PID `AXObserver` (`AXFocusedWindowChanged`, `AXMainWindowChanged`, `AXWindowCreated`,
///   `AXSheetCreated`, `AXWindowDeminiaturized`), preserving `(notification, element)` through ONE
///   coalesced main-queue hop and attaching `AXMoved`/`AXResized`/`AXUIElementDestroyed` strictly to the
///   active dialog element (+ parent window if an `AXSheet`)
/// - Bounded exponential fast-retry burst (`8ms -> 16ms -> 32ms -> 64ms -> 128ms`) for early/transient
///   dialog appearance misses, plus bounded AXObserver registration retry (`50ms -> 150ms -> 400ms`)
/// - 1-IPC geometry-only fast path for active dialog `AXMoved`/`AXResized` updates
/// - Low-frequency idle safety-net timer (default `2.0s`, checking only `kAXFocusedWindow` with
///   non-poisoning unchanged-window skipping) and active tracking timer (default `120ms`, enabled ONLY
///   while a dialog is visible)
/// - Zero-bridging WindowServer on-screen & occlusion verification + cached screen-lock guard
@MainActor
public final class DialogMonitor: DialogTracking {
    /// Default low-frequency safety-net polling interval when completely idle (2.0s).
    public static let defaultIdlePollInterval: TimeInterval = 2.0

    /// Default active tracking interval while an Open/Save dialog is visible (120ms).
    public static let defaultActivePollInterval: TimeInterval = 0.12

    /// Bounded exponential retry delays for transient dialog appearance misses
    /// (e.g. early `AXWindowCreated`/`AXSheetCreated` before `axFrame >= 180x120` or `CGWindowList` mapping).
    public static let defaultTransientRetryDelays: [TimeInterval] = [0.008, 0.016, 0.032, 0.064, 0.128]

    /// Bounded exponential retry delays when `PerPIDAXObserver` registration fails transiently on a launching/busy app.
    public static let defaultObserverRetryDelays: [TimeInterval] = [0.050, 0.150, 0.400]

    private final class ResourceBox: @unchecked Sendable {
        var pollTimer: Timer?
        var transientRetryWorkItem: DispatchWorkItem?
        var observerRetryWorkItem: DispatchWorkItem?
        var testDialogObserver: NSObjectProtocol?
        var externalFloatingBarObserver: NSObjectProtocol?
        weak var environment: (any DialogMonitoringEnvironment)?

        func invalidateAll() {
            let work: @Sendable () -> Void = {
                self.pollTimer?.invalidate()
                self.pollTimer = nil
                self.transientRetryWorkItem?.cancel()
                self.transientRetryWorkItem = nil
                self.observerRetryWorkItem?.cancel()
                self.observerRetryWorkItem = nil
                if let observer = self.testDialogObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.testDialogObserver = nil
                }
                if let observer = self.externalFloatingBarObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self.externalFloatingBarObserver = nil
                }
                if let env = self.environment {
                    MainActor.assumeIsolated {
                        env.stopWorkspaceObserver()
                        env.stopAXObservers()
                    }
                }
            }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }
    }

    public weak var delegate: (any DialogTrackingDelegate)?
    public private(set) var activeDialog: OpenSaveDialogInfo?
    public private(set) var isRunning: Bool = false

    /// Low-frequency safety-net polling interval when no dialog is active (default: 2.0s).
    public let idlePollInterval: TimeInterval

    /// Polling interval while an Open/Save dialog is active (default: 120ms).
    public let activePollInterval: TimeInterval

    /// Minimum coordinate/dimension delta (in points) required to emit `dialogDidMoveOrResize`.
    public let frameChangeThreshold: CGFloat

    /// Bounded exponential retry schedule for transient dialog appearance misses.
    public let transientRetryDelays: [TimeInterval]

    /// Bounded exponential retry schedule for failed AXObserver registrations.
    public let observerRetryDelays: [TimeInterval]

    /// Current polling interval scheduled on the timer (exposed for diagnostics and unit tests).
    public private(set) var currentPollInterval: TimeInterval?

    private let environment: any DialogMonitoringEnvironment
    private let resources = ResourceBox()
    private var lastForeignApp: RunningAppSnapshot?
    private var activeDialogAXElement: AXUIElement?
    private var lastSyncedForeignPID: pid_t?
    private var lastSyncedDialogElement: AXUIElement?
    private var lastSyncedDialogIsSheet: Bool = false
    private var hasSyncedAXObservers: Bool = false
    private var isCoalescedRefreshScheduled: Bool = false
    private var isInspecting: Bool = false

    // Bounded fast-retry burst state for transient dialog appearance misses.
    private var transientRetryAttempt: Int = 0
    private var transientRetryTargetPID: pid_t?
    private var transientRetryCandidateElement: AXUIElement?
    private var transientRetryTriggerNotification: String?

    // Bounded retry state for transient AXObserver registration failures.
    private var observerRetryAttempt: Int = 0
    private var observerRetryTargetPID: pid_t?

    public convenience init() {
        self.init(environment: LiveDialogMonitoringEnvironment())
    }

    public init(
        environment: any DialogMonitoringEnvironment,
        idlePollInterval: TimeInterval = DialogMonitor.defaultIdlePollInterval,
        activePollInterval: TimeInterval = DialogMonitor.defaultActivePollInterval,
        frameChangeThreshold: CGFloat = 0.5,
        transientRetryDelays: [TimeInterval] = DialogMonitor.defaultTransientRetryDelays,
        observerRetryDelays: [TimeInterval] = DialogMonitor.defaultObserverRetryDelays
    ) {
        self.environment = environment
        self.resources.environment = environment
        self.idlePollInterval = max(0.02, idlePollInterval)
        self.activePollInterval = max(0.02, activePollInterval)
        self.frameChangeThreshold = max(0.0, frameChangeThreshold)
        self.transientRetryDelays = transientRetryDelays
        self.observerRetryDelays = observerRetryDelays
    }

    deinit {
        resources.invalidateAll()
    }

    // MARK: - DialogTracking Conformance

    public var isAccessibilityTrusted: Bool {
        environment.isAccessibilityTrusted
    }

    @discardableResult
    public func requestAccessibilityPermission() -> Bool {
        environment.requestAccessibilityPermission()
    }

    /// Opens macOS System Settings -> Privacy & Security -> Accessibility directly.
    @discardableResult
    public func openAccessibilitySettings() -> Bool {
        environment.openAccessibilitySettings()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        FOSLogger.dialog.info(
            "DialogMonitor starting (idle=\(Int(idlePollInterval * 1000))ms, active=\(Int(activePollInterval * 1000))ms)"
        )

        environment.startWorkspaceObserver { [weak self] event in
            self?.handleEnvironmentEvent(event)
        }

        if let existingObserver = resources.testDialogObserver {
            NotificationCenter.default.removeObserver(existingObserver)
        }
        resources.testDialogObserver = NotificationCenter.default.addObserver(
            forName: .fosTestDialogVisibilityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshNow()
            }
        }

        if let existingObserver = resources.externalFloatingBarObserver {
            NotificationCenter.default.removeObserver(existingObserver)
        }
        resources.externalFloatingBarObserver = NotificationCenter.default.addObserver(
            forName: .fosExternalFloatingBarFocusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshNow()
            }
        }

        if let frontmost = environment.frontmostApplication(),
           frontmost.pid != environment.ownPID,
           frontmost.pid != environment.floatingBarHelperPID,
           frontmost.pid != environment.statusMenuHelperPID {
            lastForeignApp = frontmost
        }

        hasSyncedAXObservers = false
        if environment.isAccessibilityTrusted {
            syncAXObserversIfNeeded(force: true)
        }

        schedulePollTimer(interval: activeDialog == nil ? idlePollInterval : activePollInterval)
        performInspectionCycle(isIdleSafetyTick: false)
    }

    public func stop() {
        guard isRunning || resources.pollTimer != nil || activeDialog != nil else { return }

        FOSLogger.dialog.info("DialogMonitor stopping")
        isRunning = false
        isCoalescedRefreshScheduled = false
        cancelTransientRetry()
        cancelObserverRetry()

        resources.pollTimer?.invalidate()
        resources.pollTimer = nil
        currentPollInterval = nil

        if let observer = resources.testDialogObserver {
            NotificationCenter.default.removeObserver(observer)
            resources.testDialogObserver = nil
        }
        if let observer = resources.externalFloatingBarObserver {
            NotificationCenter.default.removeObserver(observer)
            resources.externalFloatingBarObserver = nil
        }

        environment.stopWorkspaceObserver()
        environment.stopAXObservers()
        environment.invalidateIdleInspectionCache()

        activeDialogAXElement = nil
        lastForeignApp = nil
        lastSyncedForeignPID = nil
        lastSyncedDialogElement = nil
        lastSyncedDialogIsSheet = false
        hasSyncedAXObservers = false

        if let previous = activeDialog {
            activeDialog = nil
            delegate?.dialogTracker(self, dialogDidDisappear: previous)
        }
    }

    public func refreshNow() {
        guard isRunning else { return }
        environment.invalidateIdleInspectionCache()
        performInspectionCycle(isIdleSafetyTick: false)
    }

    // MARK: - Event Handling

    private func handleEnvironmentEvent(_ event: DialogEnvironmentEvent) {
        guard isRunning else { return }
        environment.invalidateIdleInspectionCache()

        switch event {
        case .applicationActivated(let app):
            if transientRetryTargetPID != app.pid {
                cancelTransientRetry()
            }
            if app.pid != environment.ownPID && app.pid != environment.floatingBarHelperPID && app.pid != environment.statusMenuHelperPID {
                if lastForeignApp?.pid != app.pid {
                    cancelObserverRetry()
                }
                lastForeignApp = app
                if environment.isAccessibilityTrusted {
                    syncAXObserversIfNeeded(force: false)
                }
            }
            // Immediate synchronous inspection so switching away from a dialog hides FOS in 0ms
            // and switching back re-attaches FOS in 0ms.
            performInspectionCycle(isIdleSafetyTick: false)

        case .applicationDeactivated(let app):
            // Avoid redundant full inspection of the incoming foreign app (which `.applicationActivated`
            // handles immediately afterward): if the deactivated app owned our active dialog and another
            // foreign app is now frontmost, dismiss in 0ms without scanning the incoming app twice.
            if let current = activeDialog,
               (activeDialogHostPID() == app.pid || current.pid == app.pid) {
                let frontmostPID = environment.frontmostApplication()?.pid
                let isOwnOrHelperFrontmost = frontmostPID == environment.ownPID
                    || (environment.floatingBarHelperPID != nil && frontmostPID == environment.floatingBarHelperPID)
                    || (environment.statusMenuHelperPID != nil && frontmostPID == environment.statusMenuHelperPID)
                if isOwnOrHelperFrontmost {
                    performInspectionCycle(isIdleSafetyTick: false)
                } else if frontmostPID != app.pid {
                    cancelTransientRetry()
                    applyDetectionResult(info: nil, axElement: nil)
                    schedulePollTimer(interval: idlePollInterval)
                    if environment.isAccessibilityTrusted {
                        syncAXObserversIfNeeded(force: false)
                    }
                }
            } else if activeDialog != nil,
                      (app.pid == environment.ownPID || app.pid == environment.floatingBarHelperPID || app.pid == environment.statusMenuHelperPID) {
                performInspectionCycle(isIdleSafetyTick: false)
            }

        case .applicationHidden(let app):
            if let trackedHost = activeDialogHostPID(), trackedHost == app.pid || app.pid == environment.ownPID {
                cancelTransientRetry()
                performInspectionCycle(isIdleSafetyTick: false)
            }

        case .applicationUnhidden(let app):
            if app.pid != environment.ownPID && app.pid != environment.floatingBarHelperPID && app.pid != environment.statusMenuHelperPID {
                if environment.frontmostApplication()?.pid == app.pid {
                    lastForeignApp = app
                    if environment.isAccessibilityTrusted {
                        syncAXObserversIfNeeded(force: false)
                    }
                }
            }
            performInspectionCycle(isIdleSafetyTick: false)

        case .applicationTerminated(let pid):
            if transientRetryTargetPID == pid {
                cancelTransientRetry()
            }
            if observerRetryTargetPID == pid {
                cancelObserverRetry()
            }
            if lastForeignApp?.pid == pid {
                lastForeignApp = nil
                lastSyncedForeignPID = nil
                hasSyncedAXObservers = false
            }
            if activeDialogHostPID() == pid || activeDialog?.pid == pid {
                performInspectionCycle(isIdleSafetyTick: false)
            }

        case .activeSpaceDidChange:
            performInspectionCycle(isIdleSafetyTick: false)

        case .ownApplicationStateChanged, .ownWindowFocusChanged:
            performInspectionCycle(isIdleSafetyTick: false)
        }
    }

    private func handleAXNotificationEvents(_ events: [DialogAXNotificationEvent]) {
        guard isRunning, !events.isEmpty else { return }

        // 1. Active dialog 1-IPC geometry-only fast path (`AXMoved` / `AXResized` ONLY):
        //    Updates the floating bar frame in ~0.15ms without re-running detection, `CGWindowList`,
        //    `isScreenLocked`, or `AXIsProcessTrusted`.
        let isGeometryOnly = events.allSatisfy {
            $0.notification == AXNotificationName.moved || $0.notification == AXNotificationName.resized
        }
        if isGeometryOnly, let current = activeDialog {
            if let updatedFrame = environment.readActiveDialogFrame(for: current, axElement: activeDialogAXElement),
               updatedFrame.width >= DialogDetector.minimumDialogSize.width,
               updatedFrame.height >= DialogDetector.minimumDialogSize.height {
                if Self.framesSignificantlyDiffer(current.frame, updatedFrame, threshold: frameChangeThreshold) {
                    let updated = OpenSaveDialogInfo(
                        pid: current.pid,
                        hostAppPID: current.hostAppPID,
                        appBundleID: current.appBundleID,
                        appName: current.appName,
                        dialogKind: current.dialogKind,
                        frame: updatedFrame,
                        windowNumber: current.windowNumber,
                        title: current.title,
                        isSheet: current.isSheet,
                        isPowerboxPanel: current.isPowerboxPanel
                    )
                    activeDialog = updated
                    delegate?.dialogTracker(self, dialogDidMoveOrResize: updated)
                }
                return
            }
            // Element invalid or environment has no fast geometry reader -> fall back to full cycle.
        }

        // 2. Prioritize `AXSheetCreated` / `AXWindowCreated` element when present in the coalesced batch
        //    so newly appearing panels/sheets are inspected directly before `kAXFocusedWindow` updates.
        let preferredCreationEvent = events.last(where: {
            $0.notification == AXNotificationName.sheetCreated || $0.notification == AXNotificationName.windowCreated
        })
        let triggerEvent = preferredCreationEvent ?? events.last!

        environment.invalidateIdleInspectionCache()
        performInspectionCycle(
            isIdleSafetyTick: false,
            triggerNotification: triggerEvent.notification,
            candidateElement: preferredCreationEvent?.element ?? triggerEvent.element
        )
    }

    private func scheduleCoalescedRefresh() {
        guard isRunning, !isCoalescedRefreshScheduled else { return }
        isCoalescedRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isCoalescedRefreshScheduled = false
                guard self.isRunning else { return }
                self.environment.invalidateIdleInspectionCache()
                self.performInspectionCycle(isIdleSafetyTick: false)
            }
        }
    }

    // MARK: - Bounded Exponential Retry Bursts

    private func scheduleTransientRetry(
        pid: pid_t,
        candidateElement: AXUIElement?,
        triggerNotification: String?
    ) {
        guard isRunning, activeDialog == nil, !transientRetryDelays.isEmpty else { return }

        if transientRetryTargetPID != pid {
            cancelTransientRetry()
            transientRetryTargetPID = pid
        }
        if let candidateElement {
            transientRetryCandidateElement = candidateElement
        }
        if let triggerNotification {
            transientRetryTriggerNotification = triggerNotification
        }

        // Keep an already-scheduled earlier retry firing instead of pushing it out.
        guard resources.transientRetryWorkItem == nil else { return }

        guard transientRetryAttempt < transientRetryDelays.count else {
            cancelTransientRetry()
            return
        }

        let delay = transientRetryDelays[transientRetryAttempt]
        transientRetryAttempt += 1

        let workItem = DispatchWorkItem { [weak self] in
            autoreleasepool {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.resources.transientRetryWorkItem = nil
                    guard self.isRunning,
                          self.activeDialog == nil,
                          self.transientRetryTargetPID == pid else {
                        self.cancelTransientRetry()
                        return
                    }
                    guard self.environment.frontmostApplication()?.pid == pid else {
                        self.cancelTransientRetry()
                        return
                    }
                    let retryTrigger = self.transientRetryTriggerNotification
                    let retryCandidate = self.transientRetryCandidateElement
                    self.environment.invalidateIdleInspectionCache()
                    self.performInspectionCycle(
                        isIdleSafetyTick: false,
                        triggerNotification: retryTrigger,
                        candidateElement: retryCandidate
                    )
                }
            }
        }
        resources.transientRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelTransientRetry() {
        resources.transientRetryWorkItem?.cancel()
        resources.transientRetryWorkItem = nil
        transientRetryAttempt = 0
        transientRetryTargetPID = nil
        transientRetryCandidateElement = nil
        transientRetryTriggerNotification = nil
    }

    private func scheduleObserverRetry(for pid: pid_t) {
        guard isRunning, !observerRetryDelays.isEmpty else { return }

        if observerRetryTargetPID != pid {
            cancelObserverRetry()
            observerRetryTargetPID = pid
        }
        guard resources.observerRetryWorkItem == nil else { return }
        guard observerRetryAttempt < observerRetryDelays.count else { return }

        let delay = observerRetryDelays[observerRetryAttempt]
        observerRetryAttempt += 1

        let workItem = DispatchWorkItem { [weak self] in
            autoreleasepool {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.resources.observerRetryWorkItem = nil
                    guard self.isRunning,
                          self.environment.isAccessibilityTrusted,
                          self.lastForeignApp?.pid == pid else {
                        self.cancelObserverRetry()
                        return
                    }
                    self.syncAXObserversIfNeeded(force: true)
                    if self.hasSyncedAXObservers && self.lastSyncedForeignPID == pid {
                        self.environment.invalidateIdleInspectionCache()
                        self.performInspectionCycle(isIdleSafetyTick: false)
                    }
                }
            }
        }
        resources.observerRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelObserverRetry() {
        resources.observerRetryWorkItem?.cancel()
        resources.observerRetryWorkItem = nil
        observerRetryAttempt = 0
        observerRetryTargetPID = nil
    }

    private func schedulePollTimer(interval: TimeInterval) {
        if let currentPollInterval, abs(currentPollInterval - interval) < 0.001, resources.pollTimer != nil {
            return
        }

        resources.pollTimer?.invalidate()
        currentPollInterval = interval

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.performInspectionCycle(isIdleSafetyTick: self.activeDialog == nil)
            }
        }
        timer.tolerance = min(0.2, interval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        resources.pollTimer = timer
    }

    private func syncAXObserversIfNeeded(force: Bool) {
        let desiredForeignPID = lastForeignApp?.pid
        let desiredDialogElement = activeDialogAXElement
        let desiredDialogIsSheet = activeDialog?.isSheet ?? false

        if desiredForeignPID != observerRetryTargetPID {
            cancelObserverRetry()
        }

        // If a bounded observer retry is already in-flight for this PID, wait for its scheduled backoff
        // unless `force == true` (which is how the retry timer itself triggers re-registration).
        if !force,
           resources.observerRetryWorkItem != nil,
           observerRetryTargetPID == desiredForeignPID {
            return
        }

        let sameElement: Bool = {
            switch (lastSyncedDialogElement, desiredDialogElement) {
            case (nil, nil):
                return true
            case (let lhs?, let rhs?):
                return CFEqual(lhs, rhs)
            default:
                return false
            }
        }()

        if !force,
           hasSyncedAXObservers,
           lastSyncedForeignPID == desiredForeignPID,
           sameElement,
           lastSyncedDialogIsSheet == desiredDialogIsSheet {
            return
        }

        let succeeded = environment.updateAXObserversWithEvents(
            foreignPID: desiredForeignPID,
            dialogElement: desiredDialogElement,
            dialogIsSheet: desiredDialogIsSheet,
            onEvents: { [weak self] events in
                self?.handleAXNotificationEvents(events)
            }
        )

        if desiredForeignPID == nil || succeeded {
            cancelObserverRetry()
            hasSyncedAXObservers = true
            lastSyncedForeignPID = desiredForeignPID
            lastSyncedDialogElement = desiredDialogElement
            lastSyncedDialogIsSheet = desiredDialogIsSheet
        } else {
            hasSyncedAXObservers = false
            lastSyncedForeignPID = nil
            lastSyncedDialogElement = nil
            lastSyncedDialogIsSheet = false
            if let desiredForeignPID {
                scheduleObserverRetry(for: desiredForeignPID)
            }
        }
    }

    private func activeDialogHostPID() -> pid_t? {
        guard let activeDialog else { return nil }
        return activeDialog.hostAppPID ?? activeDialog.pid
    }

    // MARK: - Core Inspection Pipeline

    private enum ResolutionOutcome {
        case matched(info: OpenSaveDialogInfo, axElement: AXUIElement?)
        case transientCandidate(pid: pid_t)
        case none
    }

    private func performInspectionCycle(
        isIdleSafetyTick: Bool,
        triggerNotification: String? = nil,
        candidateElement: AXUIElement? = nil
    ) {
        guard isRunning else { return }

        // Prevent synchronous re-entry if `dialogDidAppear` / `dialogDidDisappear` triggers
        // AppKit key-window notifications while hiding or showing `FOSFloatingBarPanel`.
        if isInspecting {
            scheduleCoalescedRefresh()
            return
        }
        isInspecting = true
        defer { isInspecting = false }

        autoreleasepool {
            // Screen-lock guard (verified on macOS 27.2.1: foreign AXWindows redact to AXApplication stubs while locked).
            if environment.isScreenLocked() {
                cancelTransientRetry()
                return
            }

            guard environment.isAccessibilityTrusted else {
                // Skip foreign AX queries and AX observers when untrusted, while STILL detecting FOS's own
                // active in-process Test Open/Save panels (ONLY when FOS is frontmost & active!).
                cancelTransientRetry()
                cancelObserverRetry()
                if hasSyncedAXObservers {
                    environment.stopAXObservers()
                    hasSyncedAXObservers = false
                    lastSyncedForeignPID = nil
                    lastSyncedDialogElement = nil
                    lastSyncedDialogIsSheet = false
                }
                let frontmost = environment.frontmostApplication()
                let isOwnOrHelperFrontmost: Bool = {
                    guard let pid = frontmost?.pid else { return false }
                    if pid == environment.ownPID {
                        return environment.isOwnApplicationActive && !environment.isOwnNonDialogWindowFocused
                    }
                    if pid == environment.floatingBarHelperPID {
                        return true
                    }
                    return environment.testDialogHelperPIDs.contains(pid)
                }()
                let ownAppKitDialog: OpenSaveDialogInfo? = isOwnOrHelperFrontmost
                    ? environment.detectOwnAppKitDialog()
                    : nil
                applyDetectionResult(info: ownAppKitDialog, axElement: nil)
                let desiredInterval = activeDialog == nil ? idlePollInterval : activePollInterval
                schedulePollTimer(interval: desiredInterval)
                return
            }

            let resolution = resolveCurrentDialog(
                isIdleSafetyTick: isIdleSafetyTick,
                triggerNotification: triggerNotification,
                candidateElement: candidateElement
            )

            switch resolution {
            case .matched(let info, let axElement):
                cancelTransientRetry()
                applyDetectionResult(info: info, axElement: axElement)

            case .transientCandidate(let pid):
                applyDetectionResult(info: nil, axElement: nil)
                scheduleTransientRetry(
                    pid: pid,
                    candidateElement: candidateElement,
                    triggerNotification: triggerNotification
                )

            case .none:
                cancelTransientRetry()
                applyDetectionResult(info: nil, axElement: nil)
            }

            let desiredInterval = activeDialog == nil ? idlePollInterval : activePollInterval
            schedulePollTimer(interval: desiredInterval)
            syncAXObserversIfNeeded(force: false)
        }
    }

    /// Evaluates frontmost application and window focus state strictly so FOS's floating bar hides
    /// immediately whenever an Open/Save dialog loses focus, hides, minimizes, moves to another Space,
    /// or is buried behind another window.
    private func resolveCurrentDialog(
        isIdleSafetyTick: Bool,
        triggerNotification: String?,
        candidateElement: AXUIElement?
    ) -> ResolutionOutcome {
        let ownPID = environment.ownPID
        let floatingHelperPID = environment.floatingBarHelperPID
        let statusMenuPID = environment.statusMenuHelperPID
        let frontmost = environment.frontmostApplication()

        // If our ephemeral status-menu dropdown is transiently open, preserve the active dialog
        // (do not flash/hide or treat the menu helper as a foreign app).
        if let statusMenuPID, frontmost?.pid == statusMenuPID {
            if let hostPID = activeDialogHostPID(),
               hostPID != ownPID,
               hostPID != floatingHelperPID,
               let liveForeign = environment.applicationInfo(for: hostPID),
               !liveForeign.isHidden,
               case .matched(let info, let axElement) = environment.probeDialog(
                   in: liveForeign,
                   allowBackgroundWindowFallback: true,
                   isIdleSafetyTick: false,
                   triggerNotification: nil,
                   candidateElement: nil
               ),
               environment.isDialogWindowOnScreen(info) {
                return .matched(info: info, axElement: axElement)
            }
            return .none
        }

        // Case 1: FOS itself (`ownPID`) or its floating-bar UI helper (`floatingHelperPID`) is frontmost.
        if frontmost?.pid == ownPID || (floatingHelperPID != nil && frontmost?.pid == floatingHelperPID) {
            let isOwnDaemonFrontmost = (frontmost?.pid == ownPID)

            // 1a. Check FOS's own in-process Test Open/Save panel FIRST (0.01ms pure `NSApp.windows` check,
            //     zero ViewBridge AX IPC on the main thread) — ONLY when FOS daemon itself is active & unhidden
            //     and no non-dialog FOS window (e.g. `FOSPreferencesWindow`) holds key focus.
            if isOwnDaemonFrontmost,
               environment.isOwnApplicationActive,
               !environment.isOwnNonDialogWindowFocused,
               let ownAppKitDialog = environment.detectOwnAppKitDialog() {
                return .matched(info: ownAppKitDialog, axElement: nil)
            }

            // 1b. If FOS or its floating-bar helper is frontmost WITHOUT an active own Test dialog:
            //     Keep tracking an already-active foreign host dialog ONLY while `FOSFloatingBarPanel`
            //     itself holds key focus (user clicked into FOS search box or used activation hotkey),
            //     AND the foreign host app is still running, NOT hidden, and its dialog is visibly on-screen!
            //     In ALL other cases (e.g. user opened `FOSPreferencesWindow`), return `.none` so FOS hides!
            if environment.isOwnFloatingBarFocused,
               let foreignPID = activeDialogHostPID(),
               foreignPID != ownPID,
               foreignPID != floatingHelperPID,
               let liveForeign = environment.applicationInfo(for: foreignPID),
               !liveForeign.isHidden,
               case .matched(let info, let axElement) = environment.probeDialog(
                   in: liveForeign,
                   allowBackgroundWindowFallback: true,
                   isIdleSafetyTick: false,
                   triggerNotification: nil,
                   candidateElement: nil
               ),
               environment.isDialogWindowOnScreen(info) {
                lastForeignApp = liveForeign
                return .matched(info: info, axElement: axElement)
            }

            // 1c. Fallback for own-process dialogs when `detectOwnAppKitDialog()` returned nil
            //     (used by synthetic mock environments; in `LiveDialogMonitoringEnvironment` this
            //     only delegates to `detectOwnAppKitDialog()` and never walks `ownPID`'s AX tree).
            if isOwnDaemonFrontmost,
               environment.isOwnApplicationActive,
               !environment.isOwnNonDialogWindowFocused,
               !(environment.isOwnFloatingBarFocused && activeDialogHostPID().map { $0 != ownPID } == true),
               let ownSnapshot = frontmost ?? environment.applicationInfo(for: ownPID),
               !ownSnapshot.isHidden,
               case .matched(let info, let axElement) = environment.probeDialog(
                   in: ownSnapshot,
                   allowBackgroundWindowFallback: false,
                   isIdleSafetyTick: isIdleSafetyTick,
                   triggerNotification: nil,
                   candidateElement: nil
               ) {
                return .matched(info: info, axElement: axElement)
            }

            return .none
        }

        // Case 2: A foreign application is frontmost (`frontmost.pid != ownPID`).
        // Never fall back to FOS's own hidden/backgrounded Test panel when another app is frontmost!
        guard let frontmost, !frontmost.isHidden else {
            return .none
        }

        lastForeignApp = frontmost

        // Because `FOSFloatingBarPanel` is `.nonactivatingPanel`, clicking into its search field often
        // keeps `frontmost` as the foreign host app while `isOwnFloatingBarFocused == true`.
        // In that state, the host app's `kAXFocusedWindow` can briefly drop to nil while its standalone
        // `NSOpenPanel` remains topmost on-screen — permit topmost-window fallback ONLY for that host.
        let allowFloatingBarFallback = environment.isOwnFloatingBarFocused
            && activeDialogHostPID() == frontmost.pid

        let probeOutcome = environment.probeDialog(
            in: frontmost,
            allowBackgroundWindowFallback: allowFloatingBarFallback,
            isIdleSafetyTick: isIdleSafetyTick && !allowFloatingBarFallback,
            triggerNotification: triggerNotification,
            candidateElement: candidateElement
        )

        switch probeOutcome {
        case .matched(let info, let axElement):
            // Verify the dialog window is on the current active Space and not completely occluded.
            if environment.isDialogWindowOnScreen(info) {
                return .matched(info: info, axElement: axElement)
            }
            // If no dialog is active yet and a fresh non-idle probe just found a valid dialog that
            // WindowServer hasn't mapped onto `.optionOnScreenOnly` yet, trigger the bounded fast-retry
            // burst (`8->16->32->64->128ms`) instead of waiting for the 2.0s idle safety-net timer!
            if activeDialog == nil && !isIdleSafetyTick {
                return .transientCandidate(pid: frontmost.pid)
            }
            return .none

        case .transientCandidate:
            // If a dialog owned by this frontmost host is ALREADY active and still visibly on-screen
            // (e.g. momentary `.cannotComplete` while a child "New Folder"/"Replace?" sheet opens),
            // preserve it rather than falsely firing `dialogDidDisappear`.
            if let current = activeDialog,
               activeDialogHostPID() == frontmost.pid,
               !isIdleSafetyTick,
               environment.isDialogWindowOnScreen(current) {
                return .matched(info: current, axElement: activeDialogAXElement)
            }
            if activeDialog == nil && !isIdleSafetyTick {
                return .transientCandidate(pid: frontmost.pid)
            }
            return .none

        case .none:
            return .none
        }
    }

    private func applyDetectionResult(info newInfo: OpenSaveDialogInfo?, axElement: AXUIElement?) {
        switch (activeDialog, newInfo) {
        case (nil, nil):
            activeDialogAXElement = nil

        case (nil, let appeared?):
            activeDialog = appeared
            activeDialogAXElement = axElement
            FOSLogger.dialog.info(
                "Dialog appeared: \(appeared.dialogKind.displayName) app=\(appeared.appBundleID ?? "pid:\(appeared.pid)") frame=\(NSStringFromRect(appeared.frame))"
            )
            delegate?.dialogTracker(self, dialogDidAppear: appeared)

        case (let disappeared?, nil):
            activeDialog = nil
            activeDialogAXElement = nil
            FOSLogger.dialog.info("Dialog disappeared: \(disappeared.dialogIdentifier)")
            delegate?.dialogTracker(self, dialogDidDisappear: disappeared)

        case (let previous?, let current?):
            if Self.isSameLogicalDialog(previous, current) {
                activeDialogAXElement = axElement
                let frameChanged = Self.framesSignificantlyDiffer(
                    previous.frame,
                    current.frame,
                    threshold: frameChangeThreshold
                )
                let metadataChanged = previous.dialogKind != current.dialogKind
                    || previous.title != current.title
                    || previous.isSheet != current.isSheet
                    || previous.windowNumber != current.windowNumber

                if frameChanged || metadataChanged {
                    activeDialog = current
                    if frameChanged || previous.dialogKind != current.dialogKind || previous.title != current.title {
                        delegate?.dialogTracker(self, dialogDidMoveOrResize: current)
                    }
                }
            } else {
                // Replaced by a different Open/Save dialog window.
                activeDialog = current
                activeDialogAXElement = axElement
                FOSLogger.dialog.info("Dialog switched: \(previous.dialogIdentifier) -> \(current.dialogIdentifier)")
                delegate?.dialogTracker(self, dialogDidDisappear: previous)
                delegate?.dialogTracker(self, dialogDidAppear: current)
            }
        }
    }

    // MARK: - Pure Comparison Helpers

    /// Returns true if two `CGRect` frames differ by more than `threshold` points on any edge/dimension.
    public static func framesSignificantlyDiffer(
        _ lhs: CGRect,
        _ rhs: CGRect,
        threshold: CGFloat = 0.5
    ) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) > threshold
            || abs(lhs.origin.y - rhs.origin.y) > threshold
            || abs(lhs.size.width - rhs.size.width) > threshold
            || abs(lhs.size.height - rhs.size.height) > threshold
    }

    /// Determines whether two snapshots represent the same logical dialog window
    /// (avoiding flicker if `windowNumber` resolves one tick after initial appearance).
    public static func isSameLogicalDialog(_ lhs: OpenSaveDialogInfo, _ rhs: OpenSaveDialogInfo) -> Bool {
        if lhs.dialogIdentifier == rhs.dialogIdentifier {
            return true
        }
        // If both have explicit windowNumbers and they differ, they are distinct windows.
        if let lWin = lhs.windowNumber, let rWin = rhs.windowNumber {
            return lhs.pid == rhs.pid && lWin == rWin
        }
        // One snapshot may lack windowNumber momentarily while CGWindowList catches up.
        return lhs.pid == rhs.pid
            && lhs.hostAppPID == rhs.hostAppPID
            && lhs.isSheet == rhs.isSheet
            && lhs.dialogKind == rhs.dialogKind
    }
}
