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
    case activeSpaceDidChange
    case ownApplicationStateChanged
    case ownWindowFocusChanged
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
}

public extension DialogMonitoringEnvironment {
    var floatingBarHelperPID: pid_t? { nil }
    var statusMenuHelperPID: pid_t? { nil }
    var testDialogHelperPIDs: Set<pid_t> { [] }
}

// MARK: - Safe Per-PID AXObserver Wrapper

private final class AXObserverCallbackBox: @unchecked Sendable {
    var handler: (@MainActor () -> Void)?

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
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
    DispatchQueue.main.async {
        autoreleasepool {
            MainActor.assumeIsolated {
                box.handler?()
            }
        }
    }
}

/// Memory-safe RAII wrapper around a single PID's `AXObserver` attached to the main run loop.
///
/// Only observes low-frequency window/app lifecycle events on the application element; high-frequency
/// `AXMoved` / `AXResized` notifications are attached strictly to the active Open/Save dialog element
/// (and its parent window if it is an `AXSheet`) and removed immediately when the dialog disappears.
private final class PerPIDAXObserver {
    let pid: pid_t
    private let observer: AXObserver
    private let callbackBox: AXObserverCallbackBox
    private var appRegistrations: [(element: AXUIElement, notification: String)] = []
    private var dialogRegistrations: [(element: AXUIElement, notification: String)] = []
    private var isInvalidated = false

    /// Low-frequency app-level AX events (intentionally omits `AXMoved` / `AXResized` so dragging
    /// ordinary windows while idle produces zero AX callbacks).
    private static let appNotifications: [String] = [
        AXNotificationName.focusedWindowChanged,
        AXNotificationName.mainWindowChanged,
        AXNotificationName.windowCreated,
        AXNotificationName.sheetCreated,
        AXNotificationName.uiElementDestroyed,
        AXNotificationName.windowMiniaturized,
        AXNotificationName.windowDeminiaturized,
        AXNotificationName.applicationHidden,
        AXNotificationName.applicationShown,
        AXNotificationName.applicationDeactivated
    ]

    /// High-frequency geometry + lifecycle events attached ONLY to the currently active dialog.
    private static let dialogElementNotifications: [String] = [
        AXNotificationName.moved,
        AXNotificationName.resized,
        AXNotificationName.uiElementDestroyed,
        AXNotificationName.windowMiniaturized,
        AXNotificationName.windowDeminiaturized
    ]

    init?(pid: pid_t, onEvent: @escaping @MainActor () -> Void) {
        var created: AXObserver?
        let err = AXObserverCreate(pid, dialogMonitorAXCallback, &created)
        guard err == .success, let observer = created else {
            return nil
        }

        self.pid = pid
        self.observer = observer
        self.callbackBox = AXObserverCallbackBox(handler: onEvent)

        let appElement = AccessibilityHelper.applicationElement(pid: pid)
        let refcon = Unmanaged.passUnretained(callbackBox).toOpaque()

        for notification in Self.appNotifications {
            let addErr = AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
            if addErr == .success || addErr == .notificationAlreadyRegistered {
                appRegistrations.append((appElement, notification))
            }
        }

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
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
        callbackBox.handler = nil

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
        var foreignAXObserver: PerPIDAXObserver?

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
            }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }

        func stopAXObservers() {
            let work: @Sendable () -> Void = {
                self.foreignAXObserver?.invalidate()
                self.foreignAXObserver = nil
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
    private var lastInspectionWindowList: [[String: Any]]?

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
        AccessibilityHelper.isProcessTrusted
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
        return app.windows.contains {
            $0.identifier == FOSWindowIdentifiers.floatingBarPanel && $0.isVisible && $0.isKeyWindow
        }
    }

    public var isOwnNonDialogWindowFocused: Bool {
        guard let app = NSApp, let keyWindow = app.keyWindow else { return false }
        return !isEligibleKeyWindowForOwnPanel(keyWindow)
    }

    @discardableResult
    public func requestAccessibilityPermission() -> Bool {
        AccessibilityHelper.requestAccessibilityPermission(prompt: true)
    }

    @discardableResult
    public func openAccessibilitySettings() -> Bool {
        AccessibilityHelper.openAccessibilitySystemSettings()
    }

    public func isScreenLocked() -> Bool {
        AccessibilityHelper.isScreenLocked()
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
        lastInspectionWindowList = nil
    }

    public func detectDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool
    ) -> (info: OpenSaveDialogInfo, axElement: AXUIElement?)? {
        autoreleasepool {
            lastInspectionWindowList = nil

            guard !app.isHidden else {
                return nil
            }

            // CRITICAL: Never walk `ownPID`'s ViewBridge remote AX children (`NSVBOpenPanel` / `openAndSavePanelService`)
            // or our own floating-bar helper's AX tree from the main thread.
            if app.pid == ownPID {
                return detectOwnAppKitDialog().map { ($0, nil) }
            }
            if let helperPID = floatingBarHelperPID, app.pid == helperPID {
                return nil
            }
            if let menuPID = statusMenuHelperPID, app.pid == menuPID {
                return nil
            }

            let appElement = AccessibilityHelper.applicationElement(pid: app.pid)
            let focusedElement = AccessibilityHelper.elementAttribute(appElement, AXAttributeName.focusedWindow)

            // Ultra-cheap idle safety-net fast path (~2 AX attribute reads, 0 BFS, 0 CGWindowList calls):
            // if the exact same non-dialog focused window is still focused with no attached sheets, skip immediately.
            if isIdleSafetyTick && !allowBackgroundWindowFallback {
                let isKnownFileManager = app.bundleIdentifier.map {
                    Self.idleFileManagerBundleIDs.contains($0.lowercased())
                } ?? false

                if let focusedElement {
                    let sheets = AccessibilityHelper.elementsAttribute(focusedElement, AXAttributeName.sheets)
                    if sheets.isEmpty {
                        if let cache = idleNegativeCache,
                           cache.pid == app.pid,
                           CFEqual(cache.focusedWindow, focusedElement) {
                            return nil
                        }
                        if isKnownFileManager {
                            let focusedID = AccessibilityHelper.stringAttribute(focusedElement, AXAttributeName.identifier)
                            let isExplicitPanel = (focusedID == DialogDetector.openPanelIdentifier)
                                || (focusedID == DialogDetector.savePanelIdentifier)
                            if !isExplicitPanel {
                                idleNegativeCache = IdleNegativeCache(pid: app.pid, focusedWindow: focusedElement)
                                return nil
                            }
                        }
                    }
                } else if isKnownFileManager {
                    return nil
                }
            }

            let appNode = LiveAXNode(appElement)
            let prefetchedFocused: LiveAXNode? = focusedElement.map(LiveAXNode.init)

            // Lazily capture CGWindowList ONLY if an Open/Save dialog actually matches (0 calls when idle!).
            var lazyWindowList: [[String: Any]]?
            let detected = detector.detectDialog(
                inApp: appNode,
                appPID: app.pid,
                appBundleID: app.bundleIdentifier,
                appName: app.localizedName,
                windowNumberResolver: { pid, axFrame in
                    let list = lazyWindowList ?? {
                        let fresh = AccessibilityHelper.onScreenWindowList()
                        lazyWindowList = fresh
                        return fresh
                    }()
                    return AccessibilityHelper.matchWindowNumber(in: list, ownerPID: pid, axFrame: axFrame)
                },
                allowBackgroundWindowFallback: allowBackgroundWindowFallback,
                prefetchedFocusedWindow: .some(prefetchedFocused)
            )

            guard let detected else {
                if let focusedElement {
                    let focusedID = AccessibilityHelper.stringAttribute(focusedElement, AXAttributeName.identifier)
                    let isPassThrough = focusedID.map {
                        DialogDetector.passThroughFocusedWindowIdentifiers.contains($0)
                    } ?? false
                    if !isPassThrough {
                        idleNegativeCache = IdleNegativeCache(pid: app.pid, focusedWindow: focusedElement)
                    }
                } else {
                    idleNegativeCache = nil
                }
                return nil
            }

            idleNegativeCache = nil
            lastInspectionWindowList = lazyWindowList
            return (detected.info, detected.node.element)
        }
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
           frontmost.processIdentifier == helperDialog.pid || frontmost.processIdentifier == floatingBarHelperPID {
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

            let windowList = lastInspectionWindowList ?? AccessibilityHelper.onScreenWindowList()
            lastInspectionWindowList = nil

            var ignoredPIDs: Set<pid_t> = []
            if let helperPID = floatingBarHelperPID {
                ignoredPIDs.insert(helperPID)
            }
            if let menuPID = statusMenuHelperPID {
                ignoredPIDs.insert(menuPID)
            }

            // Identify inactive `.accessory`/`.prohibited` daemons (e.g., transparent full-screen cursor
            // overlays like Cua Driver) so they never falsely register as opaque occluders below modal layers.
            let pidKey = kCGWindowOwnerPID as String
            var inspectedPIDs: Set<pid_t> = [ownPID, dialog.pid]
            if let hostPID = dialog.hostAppPID {
                inspectedPIDs.insert(hostPID)
            }
            inspectedPIDs.formUnion(ignoredPIDs)

            var inactiveNonRegularPIDs: Set<pid_t> = []
            for entry in windowList {
                guard let entryPID = (entry[pidKey] as? NSNumber)?.int32Value,
                      entryPID > 0,
                      inspectedPIDs.insert(entryPID).inserted else {
                    continue
                }
                if let app = NSRunningApplication(processIdentifier: entryPID),
                   app.activationPolicy != .regular,
                   !app.isActive {
                    inactiveNonRegularPIDs.insert(entryPID)
                }
            }

            return AccessibilityHelper.isWindowVisibleOnScreen(
                in: windowList,
                windowNumber: dialog.windowNumber,
                ownerPID: dialog.pid,
                hostAppPID: dialog.hostAppPID,
                axFrame: dialog.axFrame(),
                ownPID: ownPID,
                ignoredPIDs: ignoredPIDs,
                inactiveNonRegularPIDs: inactiveNonRegularPIDs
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
    }

    public func updateAXObservers(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvent: @escaping @MainActor () -> Void
    ) {
        // Update foreign PID observer only when the target foreign PID changes.
        // We intentionally do NOT install an AXObserver on `ownPID` or `floatingBarHelperPID`.
        if let foreignPID, foreignPID != ownPID, foreignPID != floatingBarHelperPID, foreignPID != statusMenuHelperPID {
            if teardownBox.foreignAXObserver?.pid != foreignPID {
                teardownBox.foreignAXObserver?.invalidate()
                teardownBox.foreignAXObserver = PerPIDAXObserver(pid: foreignPID, onEvent: onEvent)
                observedDialogElement = nil
                observedDialogIsSheet = false
            }
        } else {
            teardownBox.foreignAXObserver?.invalidate()
            teardownBox.foreignAXObserver = nil
            observedDialogElement = nil
            observedDialogIsSheet = false
            return
        }

        guard let foreignObserver = teardownBox.foreignAXObserver else {
            observedDialogElement = nil
            observedDialogIsSheet = false
            return
        }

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
                   let parent = AccessibilityHelper.elementAttribute(dialogElement, AXAttributeName.parent),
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
    }

    public func stopAXObservers() {
        teardownBox.stopAXObservers()
        observedDialogElement = nil
        observedDialogIsSheet = false
        idleNegativeCache = nil
        lastInspectionWindowList = nil
    }
}

// MARK: - DialogMonitor

/// Real-time, event-driven macOS Open/Save dialog tracker conforming to `DialogTracking`.
///
/// Combines:
/// - `NSWorkspace` activation, deactivation, hide/unhide, and active Space change notifications
/// - In-process `NSApplication` & `NSWindow` focus notifications for FOS's own windows (0ms)
/// - Per-frontmost-app `AXObserver` (`AXFocusedWindowChanged`, `AXMainWindowChanged`, `AXWindowCreated`,
///   `AXSheetCreated`, `AXUIElementDestroyed`, `AXWindowMiniaturized`, `AXWindowDeminiaturized`,
///   `AXApplicationHidden`, `AXApplicationShown`, `AXApplicationDeactivated`), attaching `AXMoved`/
///   `AXResized` strictly while a dialog is active
/// - Low-frequency idle safety-net timer (default `2.0s`, checking only `kAXFocusedWindow` with
///   unchanged-window skipping) and active tracking timer (default `120ms`, enabled ONLY while a
///   dialog is visible)
/// - WindowServer on-screen & occlusion verification + screen-lock guard
@MainActor
public final class DialogMonitor: DialogTracking {
    /// Default low-frequency safety-net polling interval when completely idle (2.0s).
    public static let defaultIdlePollInterval: TimeInterval = 2.0

    /// Default active tracking interval while an Open/Save dialog is visible (120ms).
    public static let defaultActivePollInterval: TimeInterval = 0.12

    private final class ResourceBox: @unchecked Sendable {
        var pollTimer: Timer?
        var testDialogObserver: NSObjectProtocol?
        var externalFloatingBarObserver: NSObjectProtocol?
        weak var environment: (any DialogMonitoringEnvironment)?

        func invalidateAll() {
            let work: @Sendable () -> Void = {
                self.pollTimer?.invalidate()
                self.pollTimer = nil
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

    public convenience init() {
        self.init(environment: LiveDialogMonitoringEnvironment())
    }

    public init(
        environment: any DialogMonitoringEnvironment,
        idlePollInterval: TimeInterval = DialogMonitor.defaultIdlePollInterval,
        activePollInterval: TimeInterval = DialogMonitor.defaultActivePollInterval,
        frameChangeThreshold: CGFloat = 0.5
    ) {
        self.environment = environment
        self.resources.environment = environment
        self.idlePollInterval = max(0.02, idlePollInterval)
        self.activePollInterval = max(0.02, activePollInterval)
        self.frameChangeThreshold = max(0.0, frameChangeThreshold)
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
            if app.pid != environment.ownPID && app.pid != environment.floatingBarHelperPID && app.pid != environment.statusMenuHelperPID {
                lastForeignApp = app
                if environment.isAccessibilityTrusted {
                    syncAXObserversIfNeeded(force: false)
                }
            }
            // Immediate synchronous inspection so switching away from a dialog hides FOS in 0ms
            // and switching back re-attaches FOS in 0ms.
            performInspectionCycle(isIdleSafetyTick: false)

        case .applicationDeactivated(let app):
            // Only re-inspect if the deactivated app owns the currently active dialog or FOS itself.
            if activeDialog != nil || app.pid == environment.ownPID || app.pid == environment.floatingBarHelperPID || app.pid == environment.statusMenuHelperPID {
                performInspectionCycle(isIdleSafetyTick: false)
            }

        case .applicationHidden(let app):
            if let trackedHost = activeDialogHostPID(), trackedHost == app.pid || app.pid == environment.ownPID {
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

        case .activeSpaceDidChange:
            performInspectionCycle(isIdleSafetyTick: false)

        case .ownApplicationStateChanged, .ownWindowFocusChanged:
            performInspectionCycle(isIdleSafetyTick: false)
        }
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

        hasSyncedAXObservers = true
        lastSyncedForeignPID = desiredForeignPID
        lastSyncedDialogElement = desiredDialogElement
        lastSyncedDialogIsSheet = desiredDialogIsSheet

        environment.updateAXObservers(
            foreignPID: desiredForeignPID,
            dialogElement: desiredDialogElement,
            dialogIsSheet: desiredDialogIsSheet,
            onEvent: { [weak self] in
                guard let self else { return }
                self.environment.invalidateIdleInspectionCache()
                self.scheduleCoalescedRefresh()
            }
        )
    }

    private func activeDialogHostPID() -> pid_t? {
        guard let activeDialog else { return nil }
        return activeDialog.hostAppPID ?? activeDialog.pid
    }

    // MARK: - Core Inspection Pipeline

    private func performInspectionCycle(isIdleSafetyTick: Bool) {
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
                return
            }

            guard environment.isAccessibilityTrusted else {
                // Skip foreign AX queries and AX observers when untrusted, while STILL detecting FOS's own
                // active in-process Test Open/Save panels (ONLY when FOS is frontmost & active!).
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

            let detection = resolveCurrentDialog(isIdleSafetyTick: isIdleSafetyTick)
            applyDetectionResult(info: detection?.info, axElement: detection?.axElement)

            let desiredInterval = activeDialog == nil ? idlePollInterval : activePollInterval
            schedulePollTimer(interval: desiredInterval)
            syncAXObserversIfNeeded(force: false)
        }
    }

    /// Evaluates frontmost application and window focus state strictly so FOS's floating bar hides
    /// immediately whenever an Open/Save dialog loses focus, hides, minimizes, moves to another Space,
    /// or is buried behind another window.
    private func resolveCurrentDialog(
        isIdleSafetyTick: Bool
    ) -> (info: OpenSaveDialogInfo, axElement: AXUIElement?)? {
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
               let foreignMatch = environment.detectDialog(
                   in: liveForeign,
                   allowBackgroundWindowFallback: true,
                   isIdleSafetyTick: false
               ),
               environment.isDialogWindowOnScreen(foreignMatch.info) {
                return foreignMatch
            }
            return nil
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
                return (ownAppKitDialog, nil)
            }

            // 1b. If FOS or its floating-bar helper is frontmost WITHOUT an active own Test dialog:
            //     Keep tracking an already-active foreign host dialog ONLY while `FOSFloatingBarPanel`
            //     itself holds key focus (user clicked into FOS search box or used activation hotkey),
            //     AND the foreign host app is still running, NOT hidden, and its dialog is visibly on-screen!
            //     In ALL other cases (e.g. user opened `FOSPreferencesWindow`), return nil so FOS hides!
            if environment.isOwnFloatingBarFocused,
               let foreignPID = activeDialogHostPID(),
               foreignPID != ownPID,
               foreignPID != floatingHelperPID,
               let liveForeign = environment.applicationInfo(for: foreignPID),
               !liveForeign.isHidden,
               let foreignMatch = environment.detectDialog(
                   in: liveForeign,
                   allowBackgroundWindowFallback: true,
                   isIdleSafetyTick: false
               ),
               environment.isDialogWindowOnScreen(foreignMatch.info) {
                lastForeignApp = liveForeign
                return foreignMatch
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
               let ownMatch = environment.detectDialog(
                   in: ownSnapshot,
                   allowBackgroundWindowFallback: false,
                   isIdleSafetyTick: isIdleSafetyTick
               ) {
                return ownMatch
            }

            return nil
        }

        // Case 2: A foreign application is frontmost (`frontmost.pid != ownPID`).
        // Never fall back to FOS's own hidden/backgrounded Test panel when another app is frontmost!
        guard let frontmost, !frontmost.isHidden else {
            return nil
        }

        lastForeignApp = frontmost

        // Because `FOSFloatingBarPanel` is `.nonactivatingPanel`, clicking into its search field often
        // keeps `frontmost` as the foreign host app while `isOwnFloatingBarFocused == true`.
        // In that state, the host app's `kAXFocusedWindow` can briefly drop to nil while its standalone
        // `NSOpenPanel` remains topmost on-screen — permit topmost-window fallback ONLY for that host.
        let allowFloatingBarFallback = environment.isOwnFloatingBarFocused
            && activeDialogHostPID() == frontmost.pid

        guard let match = environment.detectDialog(
            in: frontmost,
            allowBackgroundWindowFallback: allowFloatingBarFallback,
            isIdleSafetyTick: isIdleSafetyTick && !allowFloatingBarFallback
        ) else {
            return nil
        }

        // Verify the dialog window is on the current active Space and not completely occluded.
        guard environment.isDialogWindowOnScreen(match.info) else {
            return nil
        }

        return match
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
