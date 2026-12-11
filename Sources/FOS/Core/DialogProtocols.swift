import Foundation

/// Receives real-time lifecycle notifications for active macOS Open/Save dialogs.
@MainActor
public protocol DialogTrackingDelegate: AnyObject {
    /// Called when an Open/Save dialog becomes active and visible on screen.
    func dialogTracker(_ tracker: any DialogTracking, dialogDidAppear info: OpenSaveDialogInfo)

    /// Called when the currently tracked Open/Save dialog moves, resizes, or updates metadata.
    func dialogTracker(_ tracker: any DialogTracking, dialogDidMoveOrResize info: OpenSaveDialogInfo)

    /// Called when the previously tracked Open/Save dialog closes or loses focus.
    func dialogTracker(_ tracker: any DialogTracking, dialogDidDisappear info: OpenSaveDialogInfo)
}

/// Observes frontmost macOS applications and Accessibility trees to track Open/Save panels.
@MainActor
public protocol DialogTracking: AnyObject {
    var delegate: (any DialogTrackingDelegate)? { get set }

    /// Currently active Open/Save dialog, if any.
    var activeDialog: OpenSaveDialogInfo? { get }

    /// Whether observation is currently active.
    var isRunning: Bool { get }

    /// Returns true if the process is currently granted macOS Accessibility trust (`AXIsProcessTrusted`).
    var isAccessibilityTrusted: Bool { get }

    /// Prompts the user for Accessibility permission (via `AXIsProcessTrustedWithOptions`) and returns current trust state.
    @discardableResult
    func requestAccessibilityPermission() -> Bool

    /// Starts observing active applications and Open/Save dialogs.
    func start()

    /// Stops observing and tears down AX observers / polling timers.
    func stop()

    /// Triggers an immediate re-inspection of the active application/dialog.
    func refreshNow()
}

/// Errors thrown while programmatically navigating an Open/Save dialog to a folder URL.
public enum DialogNavigationError: Error, LocalizedError, Equatable, Sendable {
    case accessibilityPermissionDenied
    case dialogNotFound
    case dialogNoLongerActive
    case invalidDirectory(String)
    case directoryDoesNotExist(String)
    case goToSheetDidNotAppear
    case pathFieldNotFound
    case failedToSetPath(String)
    case confirmationFailed(String)
    case timeout
    case unsupportedEnvironment(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityPermissionDenied:
            return "Accessibility permission is required to navigate Open/Save dialogs."
        case .dialogNotFound:
            return "Could not locate the target Open/Save dialog window."
        case .dialogNoLongerActive:
            return "The Open/Save dialog is no longer active."
        case .invalidDirectory(let path):
            return "Target path is not a valid directory: \(path)"
        case .directoryDoesNotExist(let path):
            return "Target directory does not exist: \(path)"
        case .goToSheetDidNotAppear:
            return "The 'Go to Folder' input sheet did not appear."
        case .pathFieldNotFound:
            return "Could not find the path input field in the 'Go to Folder' sheet."
        case .failedToSetPath(let reason):
            return "Failed to enter target path into dialog: \(reason)"
        case .confirmationFailed(let reason):
            return "Failed to confirm folder navigation: \(reason)"
        case .timeout:
            return "Timed out waiting for the Open/Save dialog to navigate."
        case .unsupportedEnvironment(let reason):
            return "Dialog navigation is unavailable in this environment: \(reason)"
        }
    }
}

/// Navigates an active macOS Open/Save dialog to a chosen local directory URL.
public protocol DialogNavigating: Sendable {
    /// Drives the specified Open/Save dialog to display `url` (must be a local directory).
    func navigate(dialog: OpenSaveDialogInfo, to url: URL) async throws
}
