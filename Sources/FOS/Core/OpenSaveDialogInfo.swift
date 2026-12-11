import CoreGraphics
import Foundation

/// Distinguishes Open dialogs from Save dialogs when detected via Accessibility/Window metadata.
public enum DialogKind: String, Codable, Equatable, Hashable, Sendable {
    case open
    case save
    case unknown

    public var displayName: String {
        switch self {
        case .open: return "Open"
        case .save: return "Save"
        case .unknown: return "File Dialog"
        }
    }
}

/// Converts between macOS Accessibility / CoreGraphics global coordinates and AppKit global coordinates.
///
/// Coordinate Conventions on macOS:
/// - **AX / CoreGraphics (`AXPosition` + `AXSize`, `CGWindowBounds`, `CGDisplayBounds`)**:
///   Origin `(0, 0)` is the **top-left corner of the primary display** (the display hosting the menu bar).
///   `+X` points right, `+Y` points **downward**. Units are logical points.
/// - **AppKit (`NSWindow.frame`, `NSScreen.frame`)**:
///   Origin `(0, 0)` is the **bottom-left corner of the primary display**.
///   `+X` points right, `+Y` points **upward**. Units are logical points.
///
/// Conversion formula (valid across single- and multi-monitor arrangements):
/// `flippedY = primaryScreenHeight - (rect.origin.y + rect.size.height)`
/// where `primaryScreenHeight = CGDisplayBounds(CGMainDisplayID()).height`.
public enum ScreenCoordinateConverter {
    /// Current primary display height in logical points from CoreGraphics (thread-safe).
    public static var primaryScreenHeight: CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    /// Converts a rectangle from AX / CoreGraphics top-left coordinates into AppKit bottom-left coordinates.
    public static func axToAppKit(_ axRect: CGRect, primaryScreenHeight height: CGFloat? = nil) -> CGRect {
        let h = height ?? self.primaryScreenHeight
        let appKitY = h - (axRect.origin.y + axRect.size.height)
        return CGRect(x: axRect.origin.x, y: appKitY, width: axRect.size.width, height: axRect.size.height)
    }

    /// Converts a rectangle from AppKit bottom-left coordinates into AX / CoreGraphics top-left coordinates.
    public static func appKitToAX(_ appKitRect: CGRect, primaryScreenHeight height: CGFloat? = nil) -> CGRect {
        let h = height ?? self.primaryScreenHeight
        let axY = h - (appKitRect.origin.y + appKitRect.size.height)
        return CGRect(x: appKitRect.origin.x, y: axY, width: appKitRect.size.width, height: appKitRect.size.height)
    }
}

/// Immutable snapshot describing an active macOS Open or Save dialog window.
///
/// **Coordinate System Contract**:
/// `frame` is ALWAYS stored in **AppKit global screen coordinates** (origin at bottom-left of primary
/// display, `+Y` upward, logical points), ready to pass directly to `NSWindow.setFrame(_:display:)`
/// and compare against `NSScreen.visibleFrame`.
///
/// If constructing from Accessibility (`AXPosition` / `AXSize`) or `CGWindowListCopyWindowInfo`
/// top-left rectangles, use `OpenSaveDialogInfo.fromAXFrame(...)` or `ScreenCoordinateConverter.axToAppKit(_:)`.
public struct OpenSaveDialogInfo: Equatable, Hashable, Sendable {
    /// Process identifier owning the dialog UI (may be the host app PID or the Powerbox XPC service PID).
    public let pid: pid_t

    /// Process identifier of the frontmost host application when the dialog is presented out-of-process
    /// via Powerbox (`com.apple.appkit.xpc.openAndSavePanelService`). Nil for in-process dialogs.
    public let hostAppPID: pid_t?

    /// Bundle identifier of the host application (e.g. `"com.apple.TextEdit"`), if resolvable.
    public let appBundleID: String?

    /// Localized name of the host application (e.g. `"TextEdit"`), if resolvable.
    public let appName: String?

    /// Whether this dialog is an Open panel, Save panel, or unknown file panel.
    public let dialogKind: DialogKind

    /// Dialog window frame in **AppKit global screen coordinates**
    /// (bottom-left origin on primary display, `+Y` upward, logical points).
    public let frame: CGRect

    /// Quartz `CGWindowID` of the dialog window, if available.
    public let windowNumber: CGWindowID?

    /// Dialog window title, if available (e.g., `"Open"`, `"Save"`, `"Export"`).
    public let title: String?

    /// True when the dialog is presented as a window-attached sheet (`AXSheet`).
    public let isSheet: Bool

    /// True when hosted out-of-process by `com.apple.appkit.xpc.openAndSavePanelService`.
    public let isPowerboxPanel: Bool

    public init(
        pid: pid_t,
        hostAppPID: pid_t? = nil,
        appBundleID: String? = nil,
        appName: String? = nil,
        dialogKind: DialogKind = .unknown,
        frame: CGRect,
        windowNumber: CGWindowID? = nil,
        title: String? = nil,
        isSheet: Bool = false,
        isPowerboxPanel: Bool = false
    ) {
        self.pid = pid
        self.hostAppPID = hostAppPID
        self.appBundleID = appBundleID
        self.appName = appName
        self.dialogKind = dialogKind
        self.frame = frame
        self.windowNumber = windowNumber
        self.title = title
        self.isSheet = isSheet
        self.isPowerboxPanel = isPowerboxPanel
    }

    /// Convenience factory that converts an AX / CoreGraphics top-left rectangle into AppKit screen coordinates.
    public static func fromAXFrame(
        pid: pid_t,
        hostAppPID: pid_t? = nil,
        appBundleID: String? = nil,
        appName: String? = nil,
        dialogKind: DialogKind = .unknown,
        axFrame: CGRect,
        primaryScreenHeight: CGFloat? = nil,
        windowNumber: CGWindowID? = nil,
        title: String? = nil,
        isSheet: Bool = false,
        isPowerboxPanel: Bool = false
    ) -> OpenSaveDialogInfo {
        let appKitFrame = ScreenCoordinateConverter.axToAppKit(axFrame, primaryScreenHeight: primaryScreenHeight)
        return OpenSaveDialogInfo(
            pid: pid,
            hostAppPID: hostAppPID,
            appBundleID: appBundleID,
            appName: appName,
            dialogKind: dialogKind,
            frame: appKitFrame,
            windowNumber: windowNumber,
            title: title,
            isSheet: isSheet,
            isPowerboxPanel: isPowerboxPanel
        )
    }

    /// Returns this dialog's frame converted back to AX / CoreGraphics top-left coordinates.
    public func axFrame(primaryScreenHeight: CGFloat? = nil) -> CGRect {
        ScreenCoordinateConverter.appKitToAX(frame, primaryScreenHeight: primaryScreenHeight)
    }

    /// Stable identity key for recognizing the same dialog across move/resize events.
    public var dialogIdentifier: String {
        if let windowNumber {
            return "pid:\(pid):win:\(windowNumber)"
        }
        return "pid:\(pid):host:\(hostAppPID ?? pid):sheet:\(isSheet):kind:\(dialogKind.rawValue)"
    }
}
