import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// MARK: - Accessibility Constants

/// Strongly-typed Accessibility attribute name constants (locale-independent).
public enum AXAttributeName {
    public static let role = "AXRole"
    public static let subrole = "AXSubrole"
    public static let identifier = "AXIdentifier"
    public static let title = "AXTitle"
    public static let position = "AXPosition"
    public static let size = "AXSize"
    public static let windows = "AXWindows"
    public static let focusedWindow = "AXFocusedWindow"
    public static let mainWindow = "AXMainWindow"
    public static let focusedUIElement = "AXFocusedUIElement"
    public static let children = "AXChildren"
    public static let sheets = "AXSheets"
    public static let minimized = "AXMinimized"
    public static let focused = "AXFocused"
    public static let main = "AXMain"
    public static let modal = "AXModal"
    public static let value = "AXValue"
    public static let parent = "AXParent"
    public static let document = "AXDocument"
}

/// Strongly-typed Accessibility notification name constants.
public enum AXNotificationName {
    public static let focusedWindowChanged = "AXFocusedWindowChanged"
    public static let mainWindowChanged = "AXMainWindowChanged"
    public static let windowCreated = "AXWindowCreated"
    public static let sheetCreated = "AXSheetCreated"
    public static let moved = "AXMoved"
    public static let resized = "AXResized"
    public static let uiElementDestroyed = "AXUIElementDestroyed"
    public static let windowMiniaturized = "AXWindowMiniaturized"
    public static let windowDeminiaturized = "AXWindowDeminiaturized"
    public static let applicationActivated = "AXApplicationActivated"
    public static let applicationDeactivated = "AXApplicationDeactivated"
    public static let applicationHidden = "AXApplicationHidden"
    public static let applicationShown = "AXApplicationShown"
}

/// Strongly-typed Accessibility action name constants.
public enum AXActionName {
    public static let raise = "AXRaise"
    public static let press = "AXPress"
    public static let cancel = "AXCancel"
}

// MARK: - Synthetic Key Events

/// A synthetic macOS keyboard shortcut posted via `CGEvent`.
public struct SyntheticKeyChord: Equatable, Hashable, Sendable {
    public let keyCode: CGKeyCode
    public let flags: CGEventFlags

    public init(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        self.keyCode = keyCode
        self.flags = flags
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCode)
        hasher.combine(flags.rawValue)
    }

    /// `Cmd+Shift+G` — opens FinderKit's "Go to Folder" (`FI_TGoToWindow`) sheet.
    public static let goToFolder = SyntheticKeyChord(
        keyCode: CGKeyCode(kVK_ANSI_G),
        flags: [.maskCommand, .maskShift]
    )

    /// `Cmd+A` — selects all text in `PathTextField`.
    public static let selectAll = SyntheticKeyChord(
        keyCode: CGKeyCode(kVK_ANSI_A),
        flags: [.maskCommand]
    )

    /// `Cmd+V` — pastes the normalized POSIX path into `PathTextField`.
    public static let paste = SyntheticKeyChord(
        keyCode: CGKeyCode(kVK_ANSI_V),
        flags: [.maskCommand]
    )

    /// `Return` — confirms folder navigation.
    public static let confirmReturn = SyntheticKeyChord(
        keyCode: CGKeyCode(kVK_Return),
        flags: []
    )

    /// `Escape` — dismisses a stuck `GoToWindow` sheet.
    public static let escape = SyntheticKeyChord(
        keyCode: CGKeyCode(kVK_Escape),
        flags: []
    )
}

/// Abstracts synthetic key-chord posting so navigation logic can be tested without firing global HID events.
public protocol KeyEventPosting: Sendable {
    func postKeyChord(_ chord: SyntheticKeyChord) throws
}

/// Live `CGEvent` key-chord poster targeting `.cghidEventTap`.
///
/// Always posts to `.cghidEventTap` (not `postToPid`) because Powerbox XPC
/// (`com.apple.appkit.xpc.openAndSavePanelService`) owns keyboard focus for modern Open/Save panels.
public struct CGEventKeyPoster: KeyEventPosting, Sendable {
    public init() {}

    public func postKeyChord(_ chord: SyntheticKeyChord) throws {
        // Use `.privateState` so lingering physical modifiers (e.g. Cmd held after Cmd+1 quick-jump)
        // do not bleed into synthetic Return/Escape keystrokes.
        let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        guard
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false)
        else {
            throw DialogNavigationError.failedToSetPath("Unable to construct CGEvent for keyCode \(chord.keyCode)")
        }

        keyDown.flags = chord.flags
        keyUp.flags = chord.flags

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

// MARK: - Accessibility Helper

/// Low-level safe wrappers around macOS Accessibility (`AXUIElement`), session lock state,
/// and `CGWindowListCopyWindowInfo` queries.
public enum AccessibilityHelper {
    /// Deep-link URL to macOS System Settings -> Privacy & Security -> Accessibility.
    public static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    /// Default per-element AX IPC timeout (in seconds) so unresponsive apps never stall FOS
    /// (retained at 0.25s for active `DialogNavigator` workflows).
    public static let defaultMessagingTimeout: Float = 0.25

    /// Shorter AX IPC timeout (in seconds) for passive background dialog detection so a busy
    /// or initializing target app fails fast instead of blocking the main run loop.
    public static let passiveDetectionMessagingTimeout: Float = 0.08

    /// Returns true if the current process holds macOS Accessibility trust.
    public static var isProcessTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Queries Accessibility trust, optionally triggering the system prompt dialog.
    @discardableResult
    public static func requestAccessibilityPermission(prompt: Bool = true) -> Bool {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Accessibility.
    @MainActor
    @discardableResult
    public static func openAccessibilitySystemSettings() -> Bool {
        NSWorkspace.shared.open(accessibilitySettingsURL)
    }

    /// Returns true if the macOS graphical login session is currently locked.
    ///
    /// On macOS 27.x, foreign `AXWindow` elements are redacted into `AXApplication` stubs while locked;
    /// callers should skip AX polling when this returns `true`.
    public static func isScreenLocked() -> Bool {
        autoreleasepool {
            guard let rawDict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
                return false
            }
            return isScreenLocked(sessionDictionary: rawDict)
        }
    }

    /// Pure parser for `CGSessionCopyCurrentDictionary()` lock state (unit-testable).
    public static func isScreenLocked(sessionDictionary: [String: Any]?) -> Bool {
        guard let value = sessionDictionary?["CGSSessionScreenIsLocked"] else {
            return false
        }
        if let boolValue = value as? Bool {
            return boolValue
        }
        if let numberValue = value as? NSNumber {
            return numberValue.boolValue
        }
        if let intValue = value as? Int {
            return intValue != 0
        }
        return false
    }

    // MARK: - AXUIElement Construction & Timeouts

    public static func applicationElement(
        pid: pid_t,
        timeout: Float = defaultMessagingTimeout
    ) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        setMessagingTimeout(element, seconds: timeout)
        return element
    }

    public static func systemWideElement(timeout: Float = defaultMessagingTimeout) -> AXUIElement {
        let element = AXUIElementCreateSystemWide()
        setMessagingTimeout(element, seconds: timeout)
        return element
    }

    public static func setMessagingTimeout(_ element: AXUIElement, seconds: Float = defaultMessagingTimeout) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    public static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        let err = AXUIElementGetPid(element, &pid)
        return err == .success ? pid : nil
    }

    private static let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    /// Returns `true` when `element` belongs to FOS's own process (`ownPID`) and the caller is NOT
    /// on the main thread. HIServices executes same-PID `AXUIElement*` queries in-process while holding
    /// its global `_os_nospin_lock`, which can invoke AppKit main-thread-only methods and cause an
    /// AB-BA lock inversion against `@MainActor`. All `ownPID` AX calls MUST run on the main thread.
    private static func isUnsafeOffMainThreadSelfAXCall(_ element: AXUIElement) -> Bool {
        guard !Thread.isMainThread else { return false }
        var elementPID: pid_t = 0
        if AXUIElementGetPid(element, &elementPID) == .success, elementPID == ownPID {
            return true
        }
        return false
    }

    // MARK: - Batched Multi-Attribute AX Snapshot

    /// Immutable `CFArray` cache holder safe to share across threads (CoreFoundation immutable arrays are thread-safe).
    private struct ImmutableCFArrayBox: @unchecked Sendable {
        let array: CFArray
        init(_ strings: [String]) {
            self.array = strings as CFArray
        }
    }

    private struct ImmutableCFStringBox: @unchecked Sendable {
        let string: CFString
        init(_ value: String) {
            self.string = value as CFString
        }
    }

    private static let frameAttributeNames = ImmutableCFArrayBox([
        AXAttributeName.position,
        AXAttributeName.size
    ])

    private static let windowSummaryAttributeNames = ImmutableCFArrayBox([
        AXAttributeName.role,
        AXAttributeName.subrole,
        AXAttributeName.identifier,
        AXAttributeName.title,
        AXAttributeName.minimized,
        AXAttributeName.modal,
        AXAttributeName.position,
        AXAttributeName.size,
        AXAttributeName.sheets
    ])

    private static let idleFastCheckAttributeNames = ImmutableCFArrayBox([
        AXAttributeName.identifier,
        AXAttributeName.sheets
    ])

    private static let powerboxOwnerNeedle = ImmutableCFStringBox("openAndSavePanelService")

    /// All common window/sheet classification attributes fetched in a single `AXUIElementCopyMultipleAttributeValues` IPC.
    public struct AXBatchedWindowAttributes {
        public let role: String?
        public let subrole: String?
        public let identifier: String?
        public let title: String?
        public let isMinimized: Bool
        public let isModal: Bool
        public let axFrame: CGRect?
        public let sheets: [AXUIElement]
        public let pid: pid_t?
        public let axError: AXError

        public init(
            role: String? = nil,
            subrole: String? = nil,
            identifier: String? = nil,
            title: String? = nil,
            isMinimized: Bool = false,
            isModal: Bool = false,
            axFrame: CGRect? = nil,
            sheets: [AXUIElement] = [],
            pid: pid_t? = nil,
            axError: AXError = .success
        ) {
            self.role = role
            self.subrole = subrole
            self.identifier = identifier
            self.title = title
            self.isMinimized = isMinimized
            self.isModal = isModal
            self.axFrame = axFrame
            self.sheets = sheets
            self.pid = pid
            self.axError = axError
        }
    }

    /// Lightweight opaque wrapper around the raw `CFArray` returned by `CGWindowListCopyWindowInfo`.
    /// Eliminates Swift `[[String: Any]]` bridging and associated per-tick malloc churn.
    public struct RawWindowListSnapshot {
        public let array: CFArray

        public var count: Int {
            CFArrayGetCount(array)
        }

        public var isEmpty: Bool {
            count == 0
        }

        public init(array: CFArray) {
            self.array = array
        }
    }

    private static func unwrapMultiAttributeValue(_ raw: AnyObject) -> CFTypeRef? {
        if CFGetTypeID(raw) == AXValueGetTypeID() {
            let axValue = unsafeDowncast(raw, to: AXValue.self)
            if AXValueGetType(axValue) == .axError {
                return nil
            }
        }
        return raw
    }

    private static func decodeCGPoint(_ raw: CFTypeRef?) -> CGPoint? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(raw, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(axValue, .cgPoint, &point) ? point : nil
    }

    private static func decodeCGSize(_ raw: CFTypeRef?) -> CGSize? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(raw, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axValue, .cgSize, &size) ? size : nil
    }

    private static func decodeBool(_ raw: CFTypeRef?) -> Bool? {
        guard let raw else { return nil }
        if let boolVal = raw as? Bool {
            return boolVal
        }
        if let numVal = raw as? NSNumber {
            return numVal.boolValue
        }
        return nil
    }

    private static func decodeElements(_ raw: CFTypeRef?, timeout: Float) -> [AXUIElement] {
        guard let raw, let array = raw as? [AnyObject] else {
            return []
        }
        let targetTypeID = AXUIElementGetTypeID()
        var results: [AXUIElement] = []
        results.reserveCapacity(array.count)
        for item in array {
            if CFGetTypeID(item) == targetTypeID {
                let child = unsafeDowncast(item, to: AXUIElement.self)
                setMessagingTimeout(child, seconds: timeout)
                results.append(child)
            }
        }
        return results
    }

    private static func validatedAXFrame(origin: CGPoint?, size: CGSize?) -> CGRect? {
        guard
            let origin,
            let size,
            size.width.isFinite, size.height.isFinite,
            origin.x.isFinite, origin.y.isFinite,
            size.width > 0, size.height > 0
        else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    // MARK: - Typed Attribute Readers

    public static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return nil
        }
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    public static func copyAttributeWithError(
        _ element: AXUIElement,
        _ attribute: String
    ) -> (value: CFTypeRef?, error: AXError) {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return (nil, .cannotComplete)
        }
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (err == .success ? value : nil, err)
    }

    public static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    public static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        decodeBool(copyAttribute(element, attribute))
    }

    public static func elementAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        timeout: Float = defaultMessagingTimeout
    ) -> AXUIElement? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let child = unsafeDowncast(raw, to: AXUIElement.self)
        setMessagingTimeout(child, seconds: timeout)
        return child
    }

    public static func elementAttributeWithError(
        _ element: AXUIElement,
        _ attribute: String,
        timeout: Float = defaultMessagingTimeout
    ) -> (element: AXUIElement?, error: AXError) {
        let (raw, err) = copyAttributeWithError(element, attribute)
        guard err == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return (nil, err)
        }
        let child = unsafeDowncast(raw, to: AXUIElement.self)
        setMessagingTimeout(child, seconds: timeout)
        return (child, .success)
    }

    public static func elementsAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        timeout: Float = defaultMessagingTimeout
    ) -> [AXUIElement] {
        decodeElements(copyAttribute(element, attribute), timeout: timeout)
    }

    public static func pointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        decodeCGPoint(copyAttribute(element, attribute))
    }

    public static func sizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        decodeCGSize(copyAttribute(element, attribute))
    }

    /// Reads the element's Quartz top-left bounding box (`AXPosition` + `AXSize`) in a single batched AX IPC.
    public static func axFrame(of element: AXUIElement) -> CGRect? {
        axFrameWithError(of: element).frame
    }

    /// Reads `AXPosition` and `AXSize` in a single `AXUIElementCopyMultipleAttributeValues` IPC,
    /// returning both the validated Quartz frame and the underlying `AXError`.
    public static func axFrameWithError(of element: AXUIElement) -> (frame: CGRect?, error: AXError) {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return (nil, .cannotComplete)
        }
        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, frameAttributeNames.array, [], &rawValues)
        if err == .success, let values = rawValues as? [AnyObject], values.count == 2 {
            let origin = decodeCGPoint(unwrapMultiAttributeValue(values[0]))
            let size = decodeCGSize(unwrapMultiAttributeValue(values[1]))
            return (validatedAXFrame(origin: origin, size: size), .success)
        }
        if err == .apiDisabled || err == .invalidUIElement || err == .cannotComplete {
            return (nil, err)
        }
        // Fallback to sequential reads only if target element rejects multi-attribute queries.
        let origin = pointAttribute(element, AXAttributeName.position)
        let size = sizeAttribute(element, AXAttributeName.size)
        return (validatedAXFrame(origin: origin, size: size), err)
    }

    /// Reads all core window/sheet classification attributes in ONE `AXUIElementCopyMultipleAttributeValues` IPC.
    public static func copyWindowAttributes(
        _ element: AXUIElement,
        timeout: Float = passiveDetectionMessagingTimeout
    ) -> AXBatchedWindowAttributes {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return AXBatchedWindowAttributes(pid: pid(of: element), axError: .cannotComplete)
        }
        setMessagingTimeout(element, seconds: timeout)
        let elementPID = pid(of: element)

        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, windowSummaryAttributeNames.array, [], &rawValues)
        guard err == .success, let values = rawValues as? [AnyObject], values.count == 9 else {
            return AXBatchedWindowAttributes(pid: elementPID, axError: err == .success ? .failure : err)
        }

        let role = unwrapMultiAttributeValue(values[0]) as? String
        let subrole = unwrapMultiAttributeValue(values[1]) as? String
        let identifier = unwrapMultiAttributeValue(values[2]) as? String
        let title = unwrapMultiAttributeValue(values[3]) as? String
        let isMinimized = decodeBool(unwrapMultiAttributeValue(values[4])) ?? false
        let isModal = decodeBool(unwrapMultiAttributeValue(values[5])) ?? false
        let origin = decodeCGPoint(unwrapMultiAttributeValue(values[6]))
        let size = decodeCGSize(unwrapMultiAttributeValue(values[7]))
        let sheets = decodeElements(unwrapMultiAttributeValue(values[8]), timeout: timeout)

        return AXBatchedWindowAttributes(
            role: role,
            subrole: subrole,
            identifier: identifier,
            title: title,
            isMinimized: isMinimized,
            isModal: isModal,
            axFrame: validatedAXFrame(origin: origin, size: size),
            sheets: sheets,
            pid: elementPID,
            axError: .success
        )
    }

    /// Ultra-lightweight single-IPC check of `[AXIdentifier, AXSheets]` used on idle safety-net ticks.
    public static func copyIdentifierAndSheets(
        _ element: AXUIElement,
        timeout: Float = passiveDetectionMessagingTimeout
    ) -> (identifier: String?, sheets: [AXUIElement], error: AXError) {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return (nil, [], .cannotComplete)
        }
        setMessagingTimeout(element, seconds: timeout)
        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(element, idleFastCheckAttributeNames.array, [], &rawValues)
        guard err == .success, let values = rawValues as? [AnyObject], values.count == 2 else {
            return (nil, [], err == .success ? .failure : err)
        }
        let identifier = unwrapMultiAttributeValue(values[0]) as? String
        let sheets = decodeElements(unwrapMultiAttributeValue(values[1]), timeout: timeout)
        return (identifier, sheets, .success)
    }

    // MARK: - Actions & Mutations

    @discardableResult
    public static func setBoolAttribute(_ element: AXUIElement, _ attribute: String, value: Bool) -> AXError {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return .cannotComplete
        }
        return AXUIElementSetAttributeValue(
            element,
            attribute as CFString,
            value ? kCFBooleanTrue : kCFBooleanFalse
        )
    }

    @discardableResult
    public static func setStringAttribute(_ element: AXUIElement, _ attribute: String, value: String) -> AXError {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return .cannotComplete
        }
        return AXUIElementSetAttributeValue(
            element,
            attribute as CFString,
            value as CFString
        )
    }

    @discardableResult
    public static func performAction(_ element: AXUIElement, _ action: String) -> AXError {
        if isUnsafeOffMainThreadSelfAXCall(element) {
            return .cannotComplete
        }
        return AXUIElementPerformAction(element, action as CFString)
    }

    @discardableResult
    public static func focusElement(_ element: AXUIElement) -> Bool {
        setBoolAttribute(element, AXAttributeName.focused, value: true) == .success
    }

    @discardableResult
    public static func raiseWindow(_ element: AXUIElement) -> Bool {
        performAction(element, AXActionName.raise) == .success
    }

    // MARK: - CGWindowList Correlation & Visibility Verification

    /// Captures a raw `CFArray` front-to-back snapshot of on-screen windows on the active Space
    /// without Swift `[[String: Any]]` bridging (3x faster and zero dictionary malloc churn).
    public static func onScreenWindowListRaw() -> RawWindowListSnapshot? {
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) else {
            return nil
        }
        return RawWindowListSnapshot(array: raw)
    }

    @inline(__always)
    private static func cfDictInt32(_ dict: CFDictionary, key: UnsafeRawPointer) -> Int32? {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return nil }
        let cfNum = Unmanaged<CFNumber>.fromOpaque(ptr).takeUnretainedValue()
        var value: Int32 = 0
        return CFNumberGetValue(cfNum, .sInt32Type, &value) ? value : nil
    }

    @inline(__always)
    private static func cfDictUInt32(_ dict: CFDictionary, key: UnsafeRawPointer) -> UInt32? {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return nil }
        let cfNum = Unmanaged<CFNumber>.fromOpaque(ptr).takeUnretainedValue()
        var value: Int64 = 0
        guard CFNumberGetValue(cfNum, .sInt64Type, &value), value >= 0 else { return nil }
        return UInt32(truncatingIfNeeded: value)
    }

    @inline(__always)
    private static func cfDictInt(_ dict: CFDictionary, key: UnsafeRawPointer) -> Int? {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return nil }
        let cfNum = Unmanaged<CFNumber>.fromOpaque(ptr).takeUnretainedValue()
        var value: Int64 = 0
        return CFNumberGetValue(cfNum, .sInt64Type, &value) ? Int(value) : nil
    }

    @inline(__always)
    private static func cfDictDouble(_ dict: CFDictionary, key: UnsafeRawPointer) -> Double? {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return nil }
        let cfNum = Unmanaged<CFNumber>.fromOpaque(ptr).takeUnretainedValue()
        var value: Double = 0
        return CFNumberGetValue(cfNum, .doubleType, &value) ? value : nil
    }

    @inline(__always)
    private static func cfDictBounds(_ dict: CFDictionary, key: UnsafeRawPointer) -> CGRect? {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return nil }
        let boundsDict = Unmanaged<CFDictionary>.fromOpaque(ptr).takeUnretainedValue()
        return CGRect(dictionaryRepresentation: boundsDict)
    }

    @inline(__always)
    private static func cfDictOwnerIsPowerbox(_ dict: CFDictionary, key: UnsafeRawPointer) -> Bool {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return false }
        let ownerCFStr = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue()
        return CFStringFind(
            ownerCFStr,
            powerboxOwnerNeedle.string,
            .compareCaseInsensitive
        ).location != kCFNotFound
    }

    /// Zero-bridging `CGWindowID` matcher over a raw `RawWindowListSnapshot`.
    public static func matchWindowNumber(
        in snapshot: RawWindowListSnapshot,
        ownerPID: pid_t,
        axFrame: CGRect,
        tolerance: CGFloat = 6.0
    ) -> CGWindowID? {
        let count = snapshot.count
        guard count > 0 else { return nil }

        let pidKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let numberKey = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()

        var bestWindowID: CGWindowID?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for i in 0..<count {
            guard let entryPtr = CFArrayGetValueAtIndex(snapshot.array, i) else { continue }
            let entry = Unmanaged<CFDictionary>.fromOpaque(entryPtr).takeUnretainedValue()
            guard let entryPID = cfDictInt32(entry, key: pidKey), entryPID == ownerPID else {
                continue
            }
            guard
                let cgBounds = cfDictBounds(entry, key: boundsKey),
                let winNumber = cfDictUInt32(entry, key: numberKey)
            else {
                continue
            }

            let dx = abs(cgBounds.origin.x - axFrame.origin.x)
            let dy = abs(cgBounds.origin.y - axFrame.origin.y)
            let dw = abs(cgBounds.size.width - axFrame.size.width)
            let dh = abs(cgBounds.size.height - axFrame.size.height)

            guard max(max(dx, dy), max(dw, dh)) <= tolerance else {
                continue
            }

            let totalDistance = dx + dy + dw + dh
            if totalDistance < bestDistance {
                bestDistance = totalDistance
                bestWindowID = CGWindowID(winNumber)
            }
        }

        return bestWindowID
    }

    /// Zero-AX-IPC check for whether a Powerbox (`openAndSavePanelService`) remote surface
    /// overlaps `axFrame` in an already-captured `RawWindowListSnapshot`.
    public static func hasOverlappingPowerboxWindow(
        in snapshot: RawWindowListSnapshot,
        axFrame: CGRect
    ) -> Bool {
        let count = snapshot.count
        guard count > 0, axFrame.width > 0, axFrame.height > 0 else { return false }

        let ownerNameKey = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()
        let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let axArea = axFrame.width * axFrame.height

        for i in 0..<count {
            guard let entryPtr = CFArrayGetValueAtIndex(snapshot.array, i) else { continue }
            let entry = Unmanaged<CFDictionary>.fromOpaque(entryPtr).takeUnretainedValue()
            guard cfDictOwnerIsPowerbox(entry, key: ownerNameKey) else { continue }
            guard let cgBounds = cfDictBounds(entry, key: boundsKey),
                  cgBounds.width > 0, cgBounds.height > 0 else {
                continue
            }
            let intersection = axFrame.intersection(cgBounds)
            guard !intersection.isNull else { continue }
            let minArea = min(axArea, cgBounds.width * cgBounds.height)
            if minArea > 0 && (intersection.width * intersection.height) / minArea >= 0.35 {
                return true
            }
        }
        return false
    }

    /// Zero-bridging on-screen & occlusion verification over a raw `RawWindowListSnapshot`.
    /// Only invokes `isInactiveNonRegularPID` lazily for opaque front entries that actually intersect
    /// the dialog below `modalPanelWindow`, avoiding per-PID `NSRunningApplication` allocation loops.
    public static func isWindowVisibleOnScreen(
        in snapshot: RawWindowListSnapshot,
        windowNumber: CGWindowID?,
        ownerPID: pid_t,
        hostAppPID: pid_t?,
        axFrame: CGRect,
        ownPID: pid_t,
        ignoredPIDs: Set<pid_t> = [],
        isInactiveNonRegularPID: (pid_t) -> Bool = { _ in false },
        occlusionCoverageThreshold: CGFloat = 0.90
    ) -> Bool {
        let count = snapshot.count
        guard count > 0 else {
            return true
        }

        let pidKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
        let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let numberKey = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
        let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
        let alphaKey = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
        let ownerNameKey = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()

        // 1. Locate the dialog window in the on-screen (active Space) list.
        var matchedIndex: Int?
        var matchedWindowNumber: CGWindowID?
        var matchedBounds: CGRect = axFrame
        var matchedLayer: Int = 0

        if let windowNumber {
            for index in 0..<count {
                guard let entryPtr = CFArrayGetValueAtIndex(snapshot.array, index) else { continue }
                let entry = Unmanaged<CFDictionary>.fromOpaque(entryPtr).takeUnretainedValue()
                guard let winNum = cfDictUInt32(entry, key: numberKey),
                      CGWindowID(winNum) == windowNumber else {
                    continue
                }
                matchedIndex = index
                matchedWindowNumber = windowNumber
                if let cgBounds = cfDictBounds(entry, key: boundsKey),
                   cgBounds.width > 0, cgBounds.height > 0 {
                    matchedBounds = cgBounds
                }
                matchedLayer = cfDictInt(entry, key: layerKey) ?? 0
                break
            }
        } else {
            let axArea = axFrame.width * axFrame.height
            for index in 0..<count {
                guard let entryPtr = CFArrayGetValueAtIndex(snapshot.array, index) else { continue }
                let entry = Unmanaged<CFDictionary>.fromOpaque(entryPtr).takeUnretainedValue()
                let entryPID = cfDictInt32(entry, key: pidKey) ?? 0
                let pidMatches = (entryPID == ownerPID)
                    || (hostAppPID != nil && entryPID == hostAppPID)
                    || cfDictOwnerIsPowerbox(entry, key: ownerNameKey)
                guard pidMatches else { continue }

                guard let cgBounds = cfDictBounds(entry, key: boundsKey),
                      cgBounds.width > 0, cgBounds.height > 0 else {
                    continue
                }

                let dx = abs(cgBounds.origin.x - axFrame.origin.x)
                let dy = abs(cgBounds.origin.y - axFrame.origin.y)
                let dw = abs(cgBounds.size.width - axFrame.size.width)
                let dh = abs(cgBounds.size.height - axFrame.size.height)
                let closeBounds = max(max(dx, dy), max(dw, dh)) <= 24.0

                let overlapRatio: CGFloat = {
                    let intersection = axFrame.intersection(cgBounds)
                    guard !intersection.isNull else { return 0 }
                    let minArea = min(axArea, cgBounds.width * cgBounds.height)
                    guard minArea > 0 else { return 0 }
                    return (intersection.width * intersection.height) / minArea
                }()

                guard closeBounds || overlapRatio >= 0.5 else { continue }

                matchedIndex = index
                if let winNum = cfDictUInt32(entry, key: numberKey) {
                    matchedWindowNumber = CGWindowID(winNum)
                }
                matchedBounds = cgBounds
                matchedLayer = cfDictInt(entry, key: layerKey) ?? 0
                break
            }
        }

        // Not present in `.optionOnScreenOnly` -> off-screen, hidden, minimized, or on another Space.
        guard let targetIndex = matchedIndex else {
            return false
        }

        let dialogArea = matchedBounds.width * matchedBounds.height
        guard dialogArea > 0 else {
            return false
        }

        // 2. Check whether any opaque normal/modal window IN FRONT of the dialog completely occludes it.
        let modalLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
        let maxOccludingLayer = max(matchedLayer, modalLayer)

        for index in 0..<targetIndex {
            guard let entryPtr = CFArrayGetValueAtIndex(snapshot.array, index) else { continue }
            let frontEntry = Unmanaged<CFDictionary>.fromOpaque(entryPtr).takeUnretainedValue()

            if let targetWin = matchedWindowNumber,
               let frontWin = cfDictUInt32(frontEntry, key: numberKey),
               CGWindowID(frontWin) == targetWin {
                continue
            }

            let frontPID = cfDictInt32(frontEntry, key: pidKey) ?? 0
            if frontPID == ownPID || ignoredPIDs.contains(frontPID) {
                continue
            }

            let frontLayer = cfDictInt(frontEntry, key: layerKey) ?? 0
            guard frontLayer >= 0 && frontLayer <= maxOccludingLayer else {
                continue
            }

            let frontAlpha = cfDictDouble(frontEntry, key: alphaKey) ?? 1.0
            if frontAlpha <= 0.05 {
                continue
            }

            guard let frontBounds = cfDictBounds(frontEntry, key: boundsKey),
                  frontBounds.width > 0, frontBounds.height > 0 else {
                continue
            }

            let intersection = matchedBounds.intersection(frontBounds)
            guard !intersection.isNull else { continue }
            let coveredFraction = (intersection.width * intersection.height) / dialogArea
            guard coveredFraction >= occlusionCoverageThreshold else {
                continue
            }

            // Defer owner-name & activation-policy checks until an entry actually covers >= threshold.
            if cfDictOwnerIsPowerbox(frontEntry, key: ownerNameKey) {
                continue
            }
            if frontLayer < modalLayer && frontPID > 0 && isInactiveNonRegularPID(frontPID) {
                continue
            }

            return false
        }

        return true
    }

    /// Captures a front-to-back snapshot of currently on-screen windows on the active Space.
    public static func onScreenWindowList() -> [[String: Any]] {
        autoreleasepool {
            (CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[String: Any]]) ?? []
        }
    }

    /// Resolves the Quartz `CGWindowID` matching `ownerPID` and Quartz top-left `axFrame`.
    public static func matchingWindowNumber(
        ownerPID: pid_t,
        axFrame: CGRect,
        tolerance: CGFloat = 6.0
    ) -> CGWindowID? {
        let windowList = onScreenWindowList()
        guard !windowList.isEmpty else { return nil }
        return matchWindowNumber(
            in: windowList,
            ownerPID: ownerPID,
            axFrame: axFrame,
            tolerance: tolerance
        )
    }

    /// Pure window-ID matcher over a `CGWindowListCopyWindowInfo` dictionary array (unit-testable).
    public static func matchWindowNumber(
        in windowList: [[String: Any]],
        ownerPID: pid_t,
        axFrame: CGRect,
        tolerance: CGFloat = 6.0
    ) -> CGWindowID? {
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let numberKey = kCGWindowNumber as String

        var bestWindowID: CGWindowID?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for entry in windowList {
            guard let entryPID = (entry[pidKey] as? NSNumber)?.int32Value, entryPID == ownerPID else {
                continue
            }
            guard
                let boundsDict = entry[boundsKey] as? NSDictionary,
                let cgBounds = CGRect(dictionaryRepresentation: boundsDict),
                let winNumber = (entry[numberKey] as? NSNumber)?.uint32Value
            else {
                continue
            }

            let dx = abs(cgBounds.origin.x - axFrame.origin.x)
            let dy = abs(cgBounds.origin.y - axFrame.origin.y)
            let dw = abs(cgBounds.size.width - axFrame.size.width)
            let dh = abs(cgBounds.size.height - axFrame.size.height)

            guard max(max(dx, dy), max(dw, dh)) <= tolerance else {
                continue
            }

            let totalDistance = dx + dy + dw + dh
            if totalDistance < bestDistance {
                bestDistance = totalDistance
                bestWindowID = CGWindowID(winNumber)
            }
        }

        return bestWindowID
    }

    /// Verifies using a front-to-back `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements])`
    /// snapshot whether a dialog window is currently present on the active Space and NOT completely
    /// occluded behind another normal/modal opaque window.
    ///
    /// Pure and deterministic for unit tests when given synthetic `windowList` dictionaries.
    public static func isWindowVisibleOnScreen(
        in windowList: [[String: Any]],
        windowNumber: CGWindowID?,
        ownerPID: pid_t,
        hostAppPID: pid_t?,
        axFrame: CGRect,
        ownPID: pid_t,
        ignoredPIDs: Set<pid_t> = [],
        inactiveNonRegularPIDs: Set<pid_t> = [],
        occlusionCoverageThreshold: CGFloat = 0.90
    ) -> Bool {
        guard !windowList.isEmpty else {
            return true
        }

        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let numberKey = kCGWindowNumber as String
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let ownerNameKey = kCGWindowOwnerName as String

        // 1. Locate the dialog window in the on-screen (active Space) list.
        var matchedIndex: Int?
        var matchedWindowNumber: CGWindowID?
        var matchedBounds: CGRect = axFrame
        var matchedLayer: Int = 0

        if let windowNumber {
            for (index, entry) in windowList.enumerated() {
                guard let winNum = (entry[numberKey] as? NSNumber)?.uint32Value,
                      CGWindowID(winNum) == windowNumber else {
                    continue
                }
                matchedIndex = index
                matchedWindowNumber = windowNumber
                if let boundsDict = entry[boundsKey] as? NSDictionary,
                   let cgBounds = CGRect(dictionaryRepresentation: boundsDict),
                   cgBounds.width > 0, cgBounds.height > 0 {
                    matchedBounds = cgBounds
                }
                matchedLayer = (entry[layerKey] as? NSNumber)?.intValue ?? 0
                break
            }
        } else {
            let axArea = axFrame.width * axFrame.height
            for (index, entry) in windowList.enumerated() {
                let entryPID = (entry[pidKey] as? NSNumber)?.int32Value ?? 0
                let entryOwnerName = (entry[ownerNameKey] as? String) ?? ""
                let pidMatches = (entryPID == ownerPID)
                    || (hostAppPID != nil && entryPID == hostAppPID)
                    || entryOwnerName.localizedCaseInsensitiveContains("openAndSavePanelService")
                guard pidMatches else { continue }

                guard
                    let boundsDict = entry[boundsKey] as? NSDictionary,
                    let cgBounds = CGRect(dictionaryRepresentation: boundsDict),
                    cgBounds.width > 0, cgBounds.height > 0
                else {
                    continue
                }

                let dx = abs(cgBounds.origin.x - axFrame.origin.x)
                let dy = abs(cgBounds.origin.y - axFrame.origin.y)
                let dw = abs(cgBounds.size.width - axFrame.size.width)
                let dh = abs(cgBounds.size.height - axFrame.size.height)
                let closeBounds = max(max(dx, dy), max(dw, dh)) <= 24.0

                let overlapRatio: CGFloat = {
                    let intersection = axFrame.intersection(cgBounds)
                    guard !intersection.isNull else { return 0 }
                    let minArea = min(axArea, cgBounds.width * cgBounds.height)
                    guard minArea > 0 else { return 0 }
                    return (intersection.width * intersection.height) / minArea
                }()

                guard closeBounds || overlapRatio >= 0.5 else { continue }

                matchedIndex = index
                if let winNum = (entry[numberKey] as? NSNumber)?.uint32Value {
                    matchedWindowNumber = CGWindowID(winNum)
                }
                matchedBounds = cgBounds
                matchedLayer = (entry[layerKey] as? NSNumber)?.intValue ?? 0
                break
            }
        }

        // Not present in `.optionOnScreenOnly` -> off-screen, hidden, minimized, or on another Space!
        guard let targetIndex = matchedIndex else {
            return false
        }

        let dialogArea = matchedBounds.width * matchedBounds.height
        guard dialogArea > 0 else {
            return false
        }

        // 2. Check whether any opaque normal/modal window IN FRONT of the dialog completely occludes it.
        let modalLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
        let maxOccludingLayer = max(matchedLayer, modalLayer)
        for index in 0..<targetIndex {
            let frontEntry = windowList[index]

            if let targetWin = matchedWindowNumber,
               let frontWin = (frontEntry[numberKey] as? NSNumber)?.uint32Value,
               CGWindowID(frontWin) == targetWin {
                continue
            }

            let frontPID = (frontEntry[pidKey] as? NSNumber)?.int32Value ?? 0
            if frontPID == ownPID || ignoredPIDs.contains(frontPID) {
                continue
            }

            let frontOwnerName = (frontEntry[ownerNameKey] as? String) ?? ""
            if frontOwnerName.localizedCaseInsensitiveContains("openAndSavePanelService") {
                continue
            }

            let frontAlpha = (frontEntry[alphaKey] as? NSNumber)?.doubleValue ?? 1.0
            if frontAlpha <= 0.05 {
                continue
            }

            let frontLayer = (frontEntry[layerKey] as? NSNumber)?.intValue ?? 0
            guard frontLayer >= 0 && frontLayer <= maxOccludingLayer else {
                continue
            }

            // Inactive `.accessory`/`.prohibited` background daemons (e.g., click-through cursor or HUD
            // overlays such as Cua Driver) often keep full-screen transparent `alpha=1.0` windows ahead of
            // normal apps below `.modalPanelWindow`; they never genuinely occlude a frontmost Open/Save dialog.
            if inactiveNonRegularPIDs.contains(frontPID) && frontLayer < modalLayer {
                continue
            }

            guard
                let boundsDict = frontEntry[boundsKey] as? NSDictionary,
                let frontBounds = CGRect(dictionaryRepresentation: boundsDict),
                frontBounds.width > 0, frontBounds.height > 0
            else {
                continue
            }

            let intersection = matchedBounds.intersection(frontBounds)
            guard !intersection.isNull else { continue }
            let coveredFraction = (intersection.width * intersection.height) / dialogArea
            if coveredFraction >= occlusionCoverageThreshold {
                return false
            }
        }

        return true
    }
}
