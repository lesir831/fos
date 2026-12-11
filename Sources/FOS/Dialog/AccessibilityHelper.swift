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

    /// Default per-element AX IPC timeout (in seconds) so unresponsive apps never stall FOS.
    public static let defaultMessagingTimeout: Float = 0.25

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

    public static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    public static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        if let boolVal = raw as? Bool {
            return boolVal
        }
        if let numVal = raw as? NSNumber {
            return numVal.boolValue
        }
        return nil
    }

    public static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let child = unsafeDowncast(raw, to: AXUIElement.self)
        setMessagingTimeout(child)
        return child
    }

    public static func elementsAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let raw = copyAttribute(element, attribute), let array = raw as? [AnyObject] else {
            return []
        }
        let targetTypeID = AXUIElementGetTypeID()
        var results: [AXUIElement] = []
        results.reserveCapacity(array.count)
        for item in array {
            if CFGetTypeID(item) == targetTypeID {
                let child = unsafeDowncast(item, to: AXUIElement.self)
                setMessagingTimeout(child)
                results.append(child)
            }
        }
        return results
    }

    public static func pointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(raw, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(axValue, .cgPoint, &point) ? point : nil
    }

    public static func sizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(raw, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axValue, .cgSize, &size) ? size : nil
    }

    /// Reads the element's Quartz top-left bounding box (`AXPosition` + `AXSize`).
    public static func axFrame(of element: AXUIElement) -> CGRect? {
        guard
            let origin = pointAttribute(element, AXAttributeName.position),
            let size = sizeAttribute(element, AXAttributeName.size),
            size.width.isFinite, size.height.isFinite,
            origin.x.isFinite, origin.y.isFinite,
            size.width > 0, size.height > 0
        else {
            return nil
        }
        return CGRect(origin: origin, size: size)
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
