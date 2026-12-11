import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - Inspectable AX Node Abstraction

/// Minimal lazy Accessibility node interface shared between live `AXUIElement` traversal
/// and deterministic unit-test snapshots (`AXNodeSnapshot`).
public protocol AXInspectableNode {
    var role: String? { get }
    var subrole: String? { get }
    var identifier: String? { get }
    var title: String? { get }
    var isMinimized: Bool { get }
    var isModal: Bool { get }
    var axFrame: CGRect? { get }
    var pid: pid_t? { get }

    func parent() -> Self?
    func focusedWindow() -> Self?
    func mainWindow() -> Self?
    func windows() -> [Self]
    func sheets() -> [Self]
    func children() -> [Self]
    func isSameNode(as other: Self) -> Bool
}

/// Live `AXUIElement`-backed implementation of `AXInspectableNode` that queries attributes lazily
/// or serves them in O(1) from a single batched `AXUIElementCopyMultipleAttributeValues` snapshot.
public struct LiveAXNode: AXInspectableNode {
    public let element: AXUIElement
    public let messagingTimeout: Float
    private let prefetched: AccessibilityHelper.AXBatchedWindowAttributes?

    public init(_ element: AXUIElement) {
        self.messagingTimeout = AccessibilityHelper.defaultMessagingTimeout
        self.prefetched = nil
        AccessibilityHelper.setMessagingTimeout(element, seconds: self.messagingTimeout)
        self.element = element
    }

    public init(
        _ element: AXUIElement,
        timeout: Float,
        prefetched: AccessibilityHelper.AXBatchedWindowAttributes? = nil
    ) {
        self.messagingTimeout = timeout
        self.prefetched = prefetched
        if prefetched == nil {
            AccessibilityHelper.setMessagingTimeout(element, seconds: timeout)
        }
        self.element = element
    }

    /// Creates a `LiveAXNode` pre-populated with all core window/sheet attributes via ONE
    /// `AXUIElementCopyMultipleAttributeValues` IPC, eliminating per-property round-trips.
    public static func withBatchedWindowAttributes(
        _ element: AXUIElement,
        timeout: Float = AccessibilityHelper.passiveDetectionMessagingTimeout
    ) -> (node: LiveAXNode, error: AXError) {
        let attrs = AccessibilityHelper.copyWindowAttributes(element, timeout: timeout)
        let node = LiveAXNode(element, timeout: timeout, prefetched: attrs.axError == .success ? attrs : nil)
        return (node, attrs.axError)
    }

    public var role: String? {
        if let prefetched { return prefetched.role }
        return AccessibilityHelper.stringAttribute(element, AXAttributeName.role)
    }

    public var subrole: String? {
        if let prefetched { return prefetched.subrole }
        return AccessibilityHelper.stringAttribute(element, AXAttributeName.subrole)
    }

    public var identifier: String? {
        if let prefetched { return prefetched.identifier }
        return AccessibilityHelper.stringAttribute(element, AXAttributeName.identifier)
    }

    public var title: String? {
        if let prefetched { return prefetched.title }
        return AccessibilityHelper.stringAttribute(element, AXAttributeName.title)
    }

    public var isMinimized: Bool {
        if let prefetched { return prefetched.isMinimized }
        return AccessibilityHelper.boolAttribute(element, AXAttributeName.minimized) ?? false
    }

    public var isModal: Bool {
        if let prefetched { return prefetched.isModal }
        return AccessibilityHelper.boolAttribute(element, AXAttributeName.modal) ?? false
    }

    public var axFrame: CGRect? {
        if let prefetched { return prefetched.axFrame }
        return AccessibilityHelper.axFrame(of: element)
    }

    public var pid: pid_t? {
        if let prefetched { return prefetched.pid }
        return AccessibilityHelper.pid(of: element)
    }

    public func parent() -> LiveAXNode? {
        AccessibilityHelper
            .elementAttribute(element, AXAttributeName.parent, timeout: messagingTimeout)
            .map { LiveAXNode($0, timeout: messagingTimeout) }
    }

    public func focusedWindow() -> LiveAXNode? {
        AccessibilityHelper
            .elementAttribute(element, AXAttributeName.focusedWindow, timeout: messagingTimeout)
            .map { LiveAXNode.withBatchedWindowAttributes($0, timeout: messagingTimeout).node }
    }

    public func mainWindow() -> LiveAXNode? {
        AccessibilityHelper
            .elementAttribute(element, AXAttributeName.mainWindow, timeout: messagingTimeout)
            .map { LiveAXNode.withBatchedWindowAttributes($0, timeout: messagingTimeout).node }
    }

    public func windows() -> [LiveAXNode] {
        AccessibilityHelper
            .elementsAttribute(element, AXAttributeName.windows, timeout: messagingTimeout)
            .map { LiveAXNode.withBatchedWindowAttributes($0, timeout: messagingTimeout).node }
    }

    public func sheets() -> [LiveAXNode] {
        if let prefetched {
            guard !prefetched.sheets.isEmpty else { return [] }
            return prefetched.sheets.map {
                LiveAXNode.withBatchedWindowAttributes($0, timeout: messagingTimeout).node
            }
        }
        return AccessibilityHelper
            .elementsAttribute(element, AXAttributeName.sheets, timeout: messagingTimeout)
            .map { LiveAXNode.withBatchedWindowAttributes($0, timeout: messagingTimeout).node }
    }

    public func children() -> [LiveAXNode] {
        AccessibilityHelper
            .elementsAttribute(element, AXAttributeName.children, timeout: messagingTimeout)
            .map { LiveAXNode($0, timeout: messagingTimeout) }
    }

    public func isSameNode(as other: LiveAXNode) -> Bool {
        CFEqual(element, other.element)
    }
}

/// Pure in-memory Accessibility tree node used for deterministic unit tests without AX IPC.
public final class AXNodeSnapshot: AXInspectableNode, @unchecked Sendable {
    public let nodeID: String
    public let role: String?
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    public let isMinimized: Bool
    public let isModal: Bool
    public let axFrame: CGRect?
    public let pid: pid_t?

    public weak var parentNode: AXNodeSnapshot?
    public let focusedWindowNode: AXNodeSnapshot?
    public let mainWindowNode: AXNodeSnapshot?
    public let windowNodes: [AXNodeSnapshot]
    public let sheetNodes: [AXNodeSnapshot]
    public let childNodes: [AXNodeSnapshot]

    public init(
        nodeID: String = UUID().uuidString,
        role: String? = nil,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        isMinimized: Bool = false,
        isModal: Bool = false,
        axFrame: CGRect? = nil,
        pid: pid_t? = nil,
        focusedWindow: AXNodeSnapshot? = nil,
        mainWindow: AXNodeSnapshot? = nil,
        windows: [AXNodeSnapshot] = [],
        sheets: [AXNodeSnapshot] = [],
        children: [AXNodeSnapshot] = []
    ) {
        self.nodeID = nodeID
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.isMinimized = isMinimized
        self.isModal = isModal
        self.axFrame = axFrame
        self.pid = pid
        self.focusedWindowNode = focusedWindow
        self.mainWindowNode = mainWindow
        self.windowNodes = windows
        self.sheetNodes = sheets
        self.childNodes = children

        for node in sheets {
            node.parentNode = self
        }
        for node in children {
            node.parentNode = self
        }
        for node in windows {
            node.parentNode = self
        }
        focusedWindow?.parentNode = self
        mainWindow?.parentNode = self
    }

    public func parent() -> AXNodeSnapshot? { parentNode }
    public func focusedWindow() -> AXNodeSnapshot? { focusedWindowNode }
    public func mainWindow() -> AXNodeSnapshot? { mainWindowNode }
    public func windows() -> [AXNodeSnapshot] { windowNodes }
    public func sheets() -> [AXNodeSnapshot] { sheetNodes }
    public func children() -> [AXNodeSnapshot] { childNodes }

    public func isSameNode(as other: AXNodeSnapshot) -> Bool {
        self === other || self.nodeID == other.nodeID
    }
}

// MARK: - Detection Result Types

/// Low-level match returned by `DialogDetector.classifyWindow`.
public struct DialogWindowMatch<Node: AXInspectableNode> {
    public let node: Node
    public let dialogKind: DialogKind
    public let axFrame: CGRect
    public let title: String?
    public let isSheet: Bool
    public let isPowerboxPanel: Bool
    public let ownerPID: pid_t?
    public let matchedByIdentifier: Bool
    public let visitedNodeCount: Int

    public init(
        node: Node,
        dialogKind: DialogKind,
        axFrame: CGRect,
        title: String?,
        isSheet: Bool,
        isPowerboxPanel: Bool,
        ownerPID: pid_t?,
        matchedByIdentifier: Bool,
        visitedNodeCount: Int
    ) {
        self.node = node
        self.dialogKind = dialogKind
        self.axFrame = axFrame
        self.title = title
        self.isSheet = isSheet
        self.isPowerboxPanel = isPowerboxPanel
        self.ownerPID = ownerPID
        self.matchedByIdentifier = matchedByIdentifier
        self.visitedNodeCount = visitedNodeCount
    }
}

/// Complete detection output combining converted `OpenSaveDialogInfo` (AppKit coordinates) and matched AX node.
public struct DetectedDialog<Node: AXInspectableNode> {
    public let info: OpenSaveDialogInfo
    public let node: Node
    public let matchedByIdentifier: Bool
    public let visitedNodeCount: Int

    public init(
        info: OpenSaveDialogInfo,
        node: Node,
        matchedByIdentifier: Bool,
        visitedNodeCount: Int
    ) {
        self.info = info
        self.node = node
        self.matchedByIdentifier = matchedByIdentifier
        self.visitedNodeCount = visitedNodeCount
    }
}

/// Detection result for FinderKit's `GoToWindow` / `PathTextField` UI.
public struct GoToUIMatch<Node: AXInspectableNode> {
    public let container: Node
    public let pathTextField: Node?
    public let isExactGoToWindow: Bool

    public init(container: Node, pathTextField: Node?, isExactGoToWindow: Bool) {
        self.container = container
        self.pathTextField = pathTextField
        self.isExactGoToWindow = isExactGoToWindow
    }
}

// MARK: - DialogDetector

/// Locale-independent macOS Open/Save dialog classifier supporting Powerbox XPC panels,
/// attached sheets, Electron/Chromium structural fallback, and FOS's own test panels.
public struct DialogDetector: Sendable {
    public static let openPanelIdentifier = "open-panel"
    public static let savePanelIdentifier = "save-panel"
    public static let fosTestOpenPanelIdentifier = "FOSTestOpenPanel"
    public static let fosTestSavePanelIdentifier = "FOSTestSavePanel"
    public static let goToWindowIdentifier = "GoToWindow"
    public static let pathTextFieldIdentifier = "PathTextField"
    public static let finderBundleIdentifier = "com.apple.finder"
    public static let powerboxBundleIdentifier = "com.apple.appkit.xpc.openAndSavePanelService"

    /// Window identifiers that transparently overlay an active Open/Save dialog without stealing
    /// logical dialog focus (FOS's floating bar and FinderKit's transient GoTo sheet).
    public static let passThroughFocusedWindowIdentifiers: Set<String> = [
        "FOSFloatingBarPanel",
        goToWindowIdentifier
    ]

    /// Window identifiers owned by FOS UI chrome or transient GoTo sheets that must never be
    /// misidentified as Open/Save dialogs.
    public static let ignoredWindowIdentifiers: Set<String> = [
        "FOSFloatingBarPanel",
        "FOSPreferencesWindow",
        goToWindowIdentifier
    ]

    /// Minimum dimensions (in points) for a valid Open/Save dialog window.
    public static let minimumDialogSize = CGSize(width: 180, height: 120)

    /// Bounded BFS depth cap for structural fallback (never stalls on deep DOMs/trees).
    public let maxSearchDepth: Int

    /// Bounded BFS node visit budget for structural fallback.
    public let maxVisitedNodes: Int

    /// Maximum top-level application windows inspected per scan.
    public let maxCandidateWindows: Int

    public init(
        maxSearchDepth: Int = 8,
        maxVisitedNodes: Int = 120,
        maxCandidateWindows: Int = 16
    ) {
        self.maxSearchDepth = max(1, maxSearchDepth)
        self.maxVisitedNodes = max(10, maxVisitedNodes)
        self.maxCandidateWindows = max(1, maxCandidateWindows)
    }

    // MARK: - Application-Level Dialog Detection

    /// Inspects an application's **focused / active** window to locate an active Open/Save dialog.
    ///
    /// Focus-strict behavior:
    /// - Inspects `kAXFocusedWindow` first (including any attached `AXSheet`).
    /// - If `focusedWindow` is a normal non-dialog window (e.g., another document/browser window of
    ///   the same app, or `FOSPreferencesWindow`), immediately returns `nil` instead of scanning
    ///   background windows in `kAXWindows` — ensuring buried dialogs auto-hide FOS immediately.
    /// - Falls back to `kAXMainWindow` and the topmost substantive window in `kAXWindows` ONLY when
    ///   `focusedWindow` is a pass-through overlay (`GoToWindow`, `FOSFloatingBarPanel`, popover)
    ///   or when `focusedWindow` is absent (e.g., while `FOSFloatingBarPanel` holds key focus).
    ///
    /// Converts Quartz/AX top-left frames into AppKit bottom-left coordinates via `OpenSaveDialogInfo.fromAXFrame`.
    public func detectDialog<Node: AXInspectableNode>(
        inApp appNode: Node,
        appPID: pid_t,
        appBundleID: String?,
        appName: String?,
        primaryScreenHeight: CGFloat? = nil,
        windowNumberResolver: ((pid_t, CGRect) -> CGWindowID?)? = nil,
        powerboxResolver: ((pid_t, CGRect) -> Bool)? = nil,
        allowBackgroundWindowFallback: Bool = false,
        prefetchedFocusedWindow: Node?? = nil,
        probePowerbox: Bool = true,
        scanChildrenForSheets: Bool = true
    ) -> DetectedDialog<Node>? {
        func buildDetected(_ match: DialogWindowMatch<Node>) -> DetectedDialog<Node> {
            buildDetectedDialog(
                match,
                appPID: appPID,
                appBundleID: appBundleID,
                appName: appName,
                primaryScreenHeight: primaryScreenHeight,
                windowNumberResolver: windowNumberResolver,
                powerboxResolver: powerboxResolver
            )
        }

        func inspectTopmostSubstantiveWindow(excluding alreadyChecked: [Node]) -> DetectedDialog<Node>? {
            for window in appNode.windows().prefix(maxCandidateWindows) {
                guard isSubstantiveTopLevelWindow(window) else { continue }
                if alreadyChecked.contains(where: { $0.isSameNode(as: window) }) {
                    // Topmost substantive window was already inspected and did not match;
                    // any remaining windows behind it are buried.
                    return nil
                }
                if let match = classifyWindow(
                    window,
                    appBundleID: appBundleID,
                    probePowerbox: probePowerbox,
                    scanChildrenForSheets: scanChildrenForSheets
                ) {
                    return buildDetected(match)
                }
                // Stop at the first substantive top-level window — never reach behind it.
                return nil
            }
            return nil
        }

        let focused: Node? = {
            if let prefetchedFocusedWindow {
                return prefetchedFocusedWindow
            }
            return appNode.focusedWindow()
        }()

        // 1. Primary path: `kAXFocusedWindow` is present.
        if let focused {
            if isPassThroughFocusedWindow(focused) {
                var checked: [Node] = [focused]

                // If GoToWindow is a child/sheet of the Open/Save panel, inspect its parent first.
                if focused.identifier == Self.goToWindowIdentifier,
                   let parent = focused.parent(),
                   !checked.contains(where: { $0.isSameNode(as: parent) }) {
                    checked.append(parent)
                    if let match = classifyWindow(
                        parent,
                        appBundleID: appBundleID,
                        probePowerbox: probePowerbox,
                        scanChildrenForSheets: scanChildrenForSheets
                    ) {
                        return buildDetected(match)
                    }
                }

                if let main = appNode.mainWindow(),
                   !checked.contains(where: { $0.isSameNode(as: main) }) {
                    checked.append(main)
                    if let match = classifyWindow(
                        main,
                        appBundleID: appBundleID,
                        probePowerbox: probePowerbox,
                        scanChildrenForSheets: scanChildrenForSheets
                    ) {
                        return buildDetected(match)
                    }
                }

                return inspectTopmostSubstantiveWindow(excluding: checked)
            }

            // Focused window is a real application window (Open/Save dialog, document window,
            // browser window, or FOSPreferencesWindow). Never scan buried windows behind it.
            if let match = classifyWindow(
                focused,
                appBundleID: appBundleID,
                probePowerbox: probePowerbox,
                scanChildrenForSheets: scanChildrenForSheets
            ) {
                return buildDetected(match)
            }
            return nil
        }

        // 2. Fallback when `kAXFocusedWindow` is absent (e.g., transient focus loss while
        //    `FOSFloatingBarPanel` holds WindowServer key focus, or an app with only a panel open).
        var checked: [Node] = []
        let main = appNode.mainWindow()
        if let main {
            checked.append(main)
            if let match = classifyWindow(
                main,
                appBundleID: appBundleID,
                probePowerbox: probePowerbox,
                scanChildrenForSheets: scanChildrenForSheets
            ) {
                return buildDetected(match)
            }
            // If `main` is a real non-dialog window and we are NOT in floating-bar focus fallback
            // mode, do not reach behind it.
            if !allowBackgroundWindowFallback && isSubstantiveTopLevelWindow(main) {
                return nil
            }
        }

        return inspectTopmostSubstantiveWindow(excluding: checked)
    }

    /// Directly classifies an `AXWindow` or `AXSheet` element delivered by `AXWindowCreated` or
    /// `AXSheetCreated` (without waiting for `kAXFocusedWindow` to catch up).
    public func classifyDirectCandidate<Node: AXInspectableNode>(
        _ candidate: Node,
        appPID: pid_t,
        appBundleID: String?,
        appName: String?,
        primaryScreenHeight: CGFloat? = nil,
        windowNumberResolver: ((pid_t, CGRect) -> CGWindowID?)? = nil,
        powerboxResolver: ((pid_t, CGRect) -> Bool)? = nil,
        probePowerbox: Bool = false,
        scanChildrenForSheets: Bool = false
    ) -> DetectedDialog<Node>? {
        guard let match = classifyWindow(
            candidate,
            appBundleID: appBundleID,
            probePowerbox: probePowerbox,
            scanChildrenForSheets: scanChildrenForSheets
        ) else {
            return nil
        }
        return buildDetectedDialog(
            match,
            appPID: appPID,
            appBundleID: appBundleID,
            appName: appName,
            primaryScreenHeight: primaryScreenHeight,
            windowNumberResolver: windowNumberResolver,
            powerboxResolver: powerboxResolver
        )
    }

    private func buildDetectedDialog<Node: AXInspectableNode>(
        _ match: DialogWindowMatch<Node>,
        appPID: pid_t,
        appBundleID: String?,
        appName: String?,
        primaryScreenHeight: CGFloat?,
        windowNumberResolver: ((pid_t, CGRect) -> CGWindowID?)?,
        powerboxResolver: ((pid_t, CGRect) -> Bool)?
    ) -> DetectedDialog<Node> {
        let ownerPID = match.ownerPID ?? appPID
        let resolvedWindowNumber = windowNumberResolver?(ownerPID, match.axFrame)
            ?? (ownerPID != appPID ? windowNumberResolver?(appPID, match.axFrame) : nil)
        let isPowerbox = match.isPowerboxPanel
            || (ownerPID != appPID)
            || (appBundleID?.caseInsensitiveCompare(Self.powerboxBundleIdentifier) == .orderedSame)
            || (powerboxResolver?(ownerPID, match.axFrame) ?? false)
        let hostAppPID: pid_t? = isPowerbox ? appPID : nil

        let info = OpenSaveDialogInfo.fromAXFrame(
            pid: ownerPID,
            hostAppPID: hostAppPID,
            appBundleID: appBundleID,
            appName: appName,
            dialogKind: match.dialogKind,
            axFrame: match.axFrame,
            primaryScreenHeight: primaryScreenHeight,
            windowNumber: resolvedWindowNumber,
            title: match.title,
            isSheet: match.isSheet,
            isPowerboxPanel: isPowerbox
        )
        return DetectedDialog(
            info: info,
            node: match.node,
            matchedByIdentifier: match.matchedByIdentifier,
            visitedNodeCount: match.visitedNodeCount
        )
    }

    /// Returns `true` if `candidate` (or an attached sheet) looks like a newly created or animating
    /// dialog whose geometry is not yet ready (`axFrame == nil` or `< minimumDialogSize`), indicating
    /// `DialogMonitor` should run a short exponential retry burst rather than waiting for the idle poll.
    public func isTransientDialogCandidate<Node: AXInspectableNode>(_ candidate: Node) -> Bool {
        if candidate.isMinimized {
            return false
        }
        let id = candidate.identifier
        if let id, Self.ignoredWindowIdentifiers.contains(id) {
            return false
        }
        let role = candidate.role
        let subrole = candidate.subrole
        let isPanelOrDialogSurface = exactPanelKind(forIdentifier: id) != nil
            || role == "AXSheet"
            || subrole == "AXSheet"
            || subrole == "AXDialog"
            || subrole == "AXSystemDialog"
            || candidate.isModal

        if isPanelOrDialogSurface {
            guard let frame = candidate.axFrame else {
                return true
            }
            if frame.width < Self.minimumDialogSize.width || frame.height < Self.minimumDialogSize.height {
                return true
            }
            return false
        }

        // A normal document window may have an attached sheet that is mid-animation (< 180x120).
        if role == "AXWindow" {
            for sheet in candidate.sheets() {
                if isTransientDialogCandidate(sheet) {
                    return true
                }
            }
        }
        return false
    }

    /// Returns `true` ONLY when `candidate` is a definitively settled non-dialog window safe to record
    /// in `idleNegativeCache`. Never returns `true` for explicit panel IDs, sheets, dialogs, modal windows,
    /// pass-through overlays, nil/small frames, windows with attached sheets, or AX errors.
    public func isSafeForIdleNegativeCache<Node: AXInspectableNode>(
        _ candidate: Node,
        axError: AXError = .success
    ) -> Bool {
        guard axError == .success else { return false }
        guard candidate.role == "AXWindow" else { return false }
        if let id = candidate.identifier {
            if exactPanelKind(forIdentifier: id) != nil { return false }
            if Self.passThroughFocusedWindowIdentifiers.contains(id) { return false }
        }
        if let subrole = candidate.subrole {
            if subrole == "AXSheet"
                || subrole == "AXDialog"
                || subrole == "AXSystemDialog"
                || subrole == "AXPopover"
                || subrole == "AXHelpTag" {
                return false
            }
        }
        if candidate.isModal {
            return false
        }
        guard let frame = candidate.axFrame,
              frame.width >= Self.minimumDialogSize.width,
              frame.height >= Self.minimumDialogSize.height else {
            return false
        }
        guard candidate.sheets().isEmpty else {
            return false
        }
        return true
    }

    private func isPassThroughFocusedWindow<Node: AXInspectableNode>(_ window: Node) -> Bool {
        if let id = window.identifier, Self.passThroughFocusedWindowIdentifiers.contains(id) {
            return true
        }
        if let subrole = window.subrole, subrole == "AXPopover" || subrole == "AXHelpTag" {
            return true
        }
        return false
    }

    private func isSubstantiveTopLevelWindow<Node: AXInspectableNode>(_ window: Node) -> Bool {
        guard let role = window.role, role == "AXWindow" || role == "AXSheet" else {
            return false
        }
        if window.isMinimized {
            return false
        }
        if let id = window.identifier, Self.ignoredWindowIdentifiers.contains(id) {
            return false
        }
        if let subrole = window.subrole, Self.excludedSubroles.contains(subrole) {
            return false
        }
        if let frame = window.axFrame {
            guard frame.size.width >= Self.minimumDialogSize.width,
                  frame.size.height >= Self.minimumDialogSize.height else {
                return false
            }
        }
        return true
    }

    // MARK: - Window / Sheet Classification

    /// Classifies a single `AXWindow` or `AXSheet` (and any sheets attached to it) as an Open/Save dialog.
    public func classifyWindow<Node: AXInspectableNode>(
        _ window: Node,
        appBundleID: String?,
        probePowerbox: Bool = true,
        scanChildrenForSheets: Bool = true
    ) -> DialogWindowMatch<Node>? {
        classifyCandidate(
            window,
            appBundleID: appBundleID,
            forcedSheet: false,
            inspectAttachedSheets: true,
            probePowerbox: probePowerbox,
            scanChildrenForSheets: scanChildrenForSheets
        )
    }

    private func classifyCandidate<Node: AXInspectableNode>(
        _ candidate: Node,
        appBundleID: String?,
        forcedSheet: Bool,
        inspectAttachedSheets: Bool,
        probePowerbox: Bool,
        scanChildrenForSheets: Bool
    ) -> DialogWindowMatch<Node>? {
        // Guard against screen-lock redacted AXApplication stubs or non-window elements.
        guard let role = candidate.role, role == "AXWindow" || role == "AXSheet" else {
            return nil
        }

        if candidate.isMinimized {
            return nil
        }

        let candidateID = candidate.identifier
        if let candidateID, Self.ignoredWindowIdentifiers.contains(candidateID) {
            return nil
        }

        let candidateSubrole = candidate.subrole
        let isSheet = forcedSheet || role == "AXSheet" || candidateSubrole == "AXSheet"

        // 1. Primary O(1) fast path: explicit locale-independent AXIdentifier match
        //    (`open-panel` / `save-panel` / FOS test panels) checked BEFORE scanning sheets or children!
        //    Avoids touching ViewBridge/Powerbox `AXChildren` on freshly opened dialogs.
        if let exactKind = exactPanelKind(forIdentifier: candidateID) {
            guard
                let frame = candidate.axFrame,
                frame.size.width >= Self.minimumDialogSize.width,
                frame.size.height >= Self.minimumDialogSize.height
            else {
                return nil
            }
            let ownerPID = candidate.pid
            let isPowerbox = probePowerbox
                ? detectShallowPowerboxSignal(in: candidate, rootPID: ownerPID)
                : false
            return DialogWindowMatch(
                node: candidate,
                dialogKind: exactKind,
                axFrame: frame,
                title: candidate.title,
                isSheet: isSheet,
                isPowerboxPanel: isPowerbox,
                ownerPID: ownerPID,
                matchedByIdentifier: true,
                visitedNodeCount: 1
            )
        }

        // 2. Check attached sheets (e.g. document window presenting an Open/Save AXSheet).
        if inspectAttachedSheets {
            let attachedSheets = collectAttachedSheets(
                of: candidate,
                scanChildrenFallback: scanChildrenForSheets
            )
            for sheet in attachedSheets {
                if let sheetMatch = classifyCandidate(
                    sheet,
                    appBundleID: appBundleID,
                    forcedSheet: true,
                    inspectAttachedSheets: false,
                    probePowerbox: probePowerbox,
                    scanChildrenForSheets: false
                ) {
                    return sheetMatch
                }
            }
        }

        // 3. Exclude Finder's normal browser windows completely (only explicit open-panel/save-panel allowed above).
        if let appBundleID,
           appBundleID.caseInsensitiveCompare(Self.finderBundleIdentifier) == .orderedSame {
            return nil
        }

        // 4. Reject non-dialog utility subroles AND ordinary `AXStandardWindow` windows BEFORE structural BFS.
        //    Prevents 120–773ms main-thread 480-IPC BFS freezes on normal document/browser/IDE windows.
        if let candidateSubrole, Self.excludedSubroles.contains(candidateSubrole) {
            return nil
        }
        if candidateSubrole == "AXStandardWindow" {
            return nil
        }

        let isDialogLikeSurface = isSheet
            || candidateSubrole == "AXDialog"
            || candidateSubrole == "AXSystemDialog"
            || candidate.isModal
        guard isDialogLikeSurface else {
            return nil
        }

        // Validate visible geometry before running structural BFS.
        guard
            let frame = candidate.axFrame,
            frame.size.width >= Self.minimumDialogSize.width,
            frame.size.height >= Self.minimumDialogSize.height
        else {
            return nil
        }

        let ownerPID = candidate.pid

        // 5. Structural fallback (bounded BFS: depth <= maxSearchDepth, nodes <= maxVisitedNodes),
        //    restricted strictly to dialog/sheet/modal surfaces lacking explicit panel identifiers.
        let structural = runStructuralBFS(
            root: candidate,
            rootPID: ownerPID,
            isDialogSurface: true
        )
        guard let inferredKind = structural.dialogKind else {
            return nil
        }

        return DialogWindowMatch(
            node: candidate,
            dialogKind: inferredKind,
            axFrame: frame,
            title: candidate.title,
            isSheet: isSheet,
            isPowerboxPanel: structural.isPowerbox,
            ownerPID: ownerPID,
            matchedByIdentifier: structural.matchedByDescendantPanelIdentifier,
            visitedNodeCount: structural.visitedCount
        )
    }

    private func exactPanelKind(forIdentifier identifier: String?) -> DialogKind? {
        switch identifier {
        case Self.openPanelIdentifier, Self.fosTestOpenPanelIdentifier:
            return .open
        case Self.savePanelIdentifier, Self.fosTestSavePanelIdentifier:
            return .save
        default:
            return nil
        }
    }

    private func collectAttachedSheets<Node: AXInspectableNode>(
        of window: Node,
        scanChildrenFallback: Bool
    ) -> [Node] {
        var result: [Node] = []

        func appendSheet(_ node: Node) {
            if let id = node.identifier, Self.ignoredWindowIdentifiers.contains(id) {
                return
            }
            if !result.contains(where: { $0.isSameNode(as: node) }) {
                result.append(node)
            }
        }

        for sheet in window.sheets() {
            appendSheet(sheet)
        }

        // If `kAXSheets` already yielded sheets, or child scanning is disabled on the fast path,
        // avoid up to 48 extra AX IPCs walking `AXChildren.prefix(24)`.
        guard result.isEmpty && scanChildrenFallback else {
            return result
        }

        // Some apps expose sheets as direct children with AXRole/AXSubrole == "AXSheet".
        for child in window.children().prefix(24) {
            let childRole = child.role
            if childRole == "AXSheet" {
                appendSheet(child)
            } else if (childRole == nil || childRole == "AXWindow" || childRole == "AXGroup"),
                      child.subrole == "AXSheet" {
                appendSheet(child)
            }
        }

        return result
    }

    /// Lightweight shallow probe (depth <= 2, up to 12 children) to detect Powerbox remote views
    /// without running a full BFS when `open-panel`/`save-panel` already matched by identifier.
    private func detectShallowPowerboxSignal<Node: AXInspectableNode>(
        in root: Node,
        rootPID: pid_t?
    ) -> Bool {
        var queue: [(Node, Int)] = [(root, 0)]
        var index = 0
        var checked = 0

        while index < queue.count && checked < 16 {
            let (node, depth) = queue[index]
            index += 1
            checked += 1

            if depth > 0 {
                if let rootPID, let nodePID = node.pid, nodePID != rootPID {
                    return true
                }
                if node.role == "AXRemoteView" || node.subrole == "AXRemoteView" {
                    return true
                }
            }

            guard depth < 2 else { continue }
            for child in node.children().prefix(8) {
                queue.append((child, depth + 1))
            }
        }
        return false
    }

    // MARK: - Bounded Structural Fallback BFS

    private static let excludedSubroles: Set<String> = [
        "AXFloatingWindow",
        "AXSystemFloatingWindow",
        "AXPopover",
        "AXHelpTag",
        "AXMenu",
        "AXNotificationCenterBanner",
        "AXNotificationCenterAlert"
    ]

    private static let saveSpecificIdentifiers: Set<String> = [
        "saveAsNameTextField",
        "NewFolderButton",
        "ContentTypesPopup",
        "FormatPopup"
    ]

    private static let sidebarIdentifiers: Set<String> = [
        "sidebar",
        "SidebarItem",
        "Sidebar"
    ]

    private static let browserViewIdentifiers: Set<String> = [
        "ListView",
        "Browser Content View",
        "IconView",
        "ColumnView"
    ]

    private struct StructuralBFSResult {
        let dialogKind: DialogKind?
        let isPowerbox: Bool
        let matchedByDescendantPanelIdentifier: Bool
        let visitedCount: Int
    }

    private func runStructuralBFS<Node: AXInspectableNode>(
        root: Node,
        rootPID: pid_t?,
        isDialogSurface: Bool
    ) -> StructuralBFSResult {
        var queue: [(node: Node, depth: Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        var foundOpenPanelID = false
        var foundSavePanelID = false
        var hasSaveAsNameField = false
        var hasSaveControl = false
        var hasOKButton = false
        var hasCancelButton = false
        var hasOptionsButton = false
        var hasNavViewContainer = false
        var hasSidebar = false
        var hasBrowserView = false
        var hasSplitGroup = false
        var hasOutline = false
        var hasTableOrBrowser = false
        var isPowerbox = false

        while head < queue.count && visited < maxVisitedNodes {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            let id = node.identifier
            let role = node.role
            let subrole = node.subrole

            // Skip descending into transient GoToWindow or FOS UI subtrees if encountered.
            if depth > 0, let id, Self.ignoredWindowIdentifiers.contains(id) {
                continue
            }

            if depth > 0 {
                if let rootPID, let nodePID = node.pid, nodePID != rootPID {
                    isPowerbox = true
                }
                if role == "AXRemoteView" || subrole == "AXRemoteView" {
                    isPowerbox = true
                }
            }

            if let id {
                if id == Self.savePanelIdentifier {
                    foundSavePanelID = true
                    break
                }
                if id == Self.openPanelIdentifier {
                    foundOpenPanelID = true
                    break
                }
                if id == "saveAsNameTextField" {
                    hasSaveAsNameField = true
                    hasSaveControl = true
                } else if Self.saveSpecificIdentifiers.contains(id) {
                    hasSaveControl = true
                } else if id == "OKButton" {
                    hasOKButton = true
                } else if id == "CancelButton" {
                    hasCancelButton = true
                } else if id == "OptionsButton" {
                    hasOptionsButton = true
                } else if id == "navViewContainer" {
                    hasNavViewContainer = true
                } else if Self.sidebarIdentifiers.contains(id) {
                    hasSidebar = true
                } else if Self.browserViewIdentifiers.contains(id) {
                    hasBrowserView = true
                }
            }

            if let role {
                if role == "AXSplitGroup" {
                    hasSplitGroup = true
                } else if role == "AXOutline" {
                    hasOutline = true
                } else if role == "AXBrowser" || role == "AXTable" {
                    hasTableOrBrowser = true
                }
            }

            guard depth < maxSearchDepth else { continue }
            for child in node.children() {
                if queue.count >= maxVisitedNodes * 2 {
                    break
                }
                queue.append((child, depth + 1))
            }
        }

        if foundSavePanelID {
            return StructuralBFSResult(
                dialogKind: .save,
                isPowerbox: isPowerbox,
                matchedByDescendantPanelIdentifier: true,
                visitedCount: visited
            )
        }
        if foundOpenPanelID {
            return StructuralBFSResult(
                dialogKind: .open,
                isPowerbox: isPowerbox,
                matchedByDescendantPanelIdentifier: true,
                visitedCount: visited
            )
        }

        let hasAnyBrowserEvidence = hasNavViewContainer
            || hasBrowserView
            || hasSidebar
            || (hasSplitGroup && (hasOutline || hasTableOrBrowser))

        let hasDialogActionButtons = hasOKButton && hasCancelButton
        let hasSingleDialogButton = hasOKButton || hasCancelButton || hasOptionsButton

        // Rule 1: `saveAsNameTextField` is unique to NSSavePanel / Save sheets.
        if hasSaveAsNameField {
            return StructuralBFSResult(
                dialogKind: .save,
                isPowerbox: isPowerbox,
                matchedByDescendantPanelIdentifier: false,
                visitedCount: visited
            )
        }

        // Rule 2: Explicit Save-panel controls paired with dialog buttons or browser structure.
        if hasSaveControl && (hasSingleDialogButton || hasAnyBrowserEvidence) {
            return StructuralBFSResult(
                dialogKind: .save,
                isPowerbox: isPowerbox,
                matchedByDescendantPanelIdentifier: false,
                visitedCount: visited
            )
        }

        // Rule 3: FinderKit `navViewContainer` paired with dialog buttons or file browser views.
        if hasNavViewContainer && (hasSingleDialogButton || hasBrowserView || hasSidebar) {
            return StructuralBFSResult(
                dialogKind: hasSaveControl ? .save : .open,
                isPowerbox: isPowerbox,
                matchedByDescendantPanelIdentifier: false,
                visitedCount: visited
            )
        }

        // Rule 4: Dialog action buttons (`OKButton` + `CancelButton`) paired with file browser views
        // (rules out simple confirmation alerts which lack file browser views, and normal windows which lack OK+Cancel).
        if hasDialogActionButtons && (hasAnyBrowserEvidence || hasOptionsButton) {
            return StructuralBFSResult(
                dialogKind: hasSaveControl ? .save : .open,
                isPowerbox: isPowerbox,
                matchedByDescendantPanelIdentifier: false,
                visitedCount: visited
            )
        }

        // Rule 5: Sheet/modal dialog fallback for Electron/Chromium when OK/Cancel identifiers are omitted.
        if isDialogSurface {
            if (hasBrowserView && hasSidebar)
                || (hasSplitGroup && hasOutline && (hasSingleDialogButton || hasSidebar || hasBrowserView))
            {
                return StructuralBFSResult(
                    dialogKind: hasSaveControl ? .save : .open,
                    isPowerbox: isPowerbox,
                    matchedByDescendantPanelIdentifier: false,
                    visitedCount: visited
                )
            }
        }

        return StructuralBFSResult(
            dialogKind: nil,
            isPowerbox: isPowerbox,
            matchedByDescendantPanelIdentifier: false,
            visitedCount: visited
        )
    }

    // MARK: - FinderKit GoToWindow / PathTextField Detection

    /// Identifiers that belong to the Save/Open panel itself rather than the Go-to-Folder input field.
    private static let nonGoToTextFieldIdentifiers: Set<String> = [
        "saveAsNameTextField",
        "SearchField",
        "FOSQuickJumpSearchField"
    ]

    /// Detects whether FinderKit's "Go to Folder" (`GoToWindow` / `PathTextField` or legacy `AXSheet`)
    /// is currently open, checking both the system-wide focused element (works across Powerbox XPC!)
    /// and the host application's windows/sheets.
    public func detectGoToUI<Node: AXInspectableNode>(
        focusedElement: Node?,
        appNode: Node?
    ) -> GoToUIMatch<Node>? {
        // 1. Fast path: system-wide focused element (reaches into Powerbox XPC directly).
        if let focusedElement {
            if focusedElement.identifier == Self.pathTextFieldIdentifier {
                let container = findAncestorGoToWindow(from: focusedElement) ?? focusedElement
                return GoToUIMatch(container: container, pathTextField: focusedElement, isExactGoToWindow: true)
            }
            if let goToAncestor = findAncestorGoToWindow(from: focusedElement) {
                let pathField = findPathTextField(in: goToAncestor, allowLegacyFallback: true)
                    ?? (isValidGoToInputElement(focusedElement) ? focusedElement : nil)
                return GoToUIMatch(container: goToAncestor, pathTextField: pathField, isExactGoToWindow: true)
            }
        }

        // 2. Host app window & sheet inspection.
        guard let appNode else { return nil }

        var windowsToInspect: [Node] = []
        func appendUnique(_ node: Node?) {
            guard let node else { return }
            if !windowsToInspect.contains(where: { $0.isSameNode(as: node) }) {
                windowsToInspect.append(node)
            }
        }

        appendUnique(appNode.focusedWindow())
        appendUnique(appNode.mainWindow())
        for window in appNode.windows().prefix(maxCandidateWindows) {
            appendUnique(window)
        }

        // Pass A: Look for explicit `AXIdentifier == "GoToWindow"` on windows or attached sheets.
        for window in windowsToInspect {
            if window.identifier == Self.goToWindowIdentifier && !window.isMinimized {
                let field = findPathTextField(in: window, allowLegacyFallback: true)
                return GoToUIMatch(container: window, pathTextField: field, isExactGoToWindow: true)
            }

            for sheet in collectRawSheets(of: window) {
                if sheet.identifier == Self.goToWindowIdentifier && !sheet.isMinimized {
                    let field = findPathTextField(in: sheet, allowLegacyFallback: true)
                    return GoToUIMatch(container: sheet, pathTextField: field, isExactGoToWindow: true)
                }
            }
        }

        // Pass B: Legacy/fallback sheet attached to an Open/Save panel containing `PathTextField`,
        // `AXTextField`, or `AXComboBox` (explicitly excluding `saveAsNameTextField` & search fields).
        for window in windowsToInspect {
            for sheet in collectRawSheets(of: window) {
                if sheet.isMinimized { continue }
                let sheetID = sheet.identifier
                // A top-level sheet that IS the Open/Save panel itself may have a nested GoTo sheet inside it.
                if exactPanelKind(forIdentifier: sheetID) != nil {
                    for nestedSheet in collectRawSheets(of: sheet) {
                        if let match = matchGoToSheet(nestedSheet) {
                            return match
                        }
                    }
                    continue
                }
                if let match = matchGoToSheet(sheet) {
                    return match
                }
            }
        }

        return nil
    }

    private func matchGoToSheet<Node: AXInspectableNode>(_ sheet: Node) -> GoToUIMatch<Node>? {
        if sheet.identifier == Self.goToWindowIdentifier {
            let field = findPathTextField(in: sheet, allowLegacyFallback: true)
            return GoToUIMatch(container: sheet, pathTextField: field, isExactGoToWindow: true)
        }
        if let field = findPathTextField(in: sheet, allowLegacyFallback: true) {
            return GoToUIMatch(
                container: sheet,
                pathTextField: field,
                isExactGoToWindow: field.identifier == Self.pathTextFieldIdentifier
            )
        }
        return nil
    }

    private func collectRawSheets<Node: AXInspectableNode>(of window: Node) -> [Node] {
        var result: [Node] = []
        func appendUnique(_ node: Node) {
            if !result.contains(where: { $0.isSameNode(as: node) }) {
                result.append(node)
            }
        }
        for sheet in window.sheets() {
            appendUnique(sheet)
        }
        for child in window.children().prefix(24) {
            if child.role == "AXSheet" || child.subrole == "AXSheet" || child.identifier == Self.goToWindowIdentifier {
                appendUnique(child)
            }
        }
        return result
    }

    private func findAncestorGoToWindow<Node: AXInspectableNode>(from node: Node, maxLevels: Int = 6) -> Node? {
        var current: Node? = node
        var steps = 0
        while let element = current, steps < maxLevels {
            if element.identifier == Self.goToWindowIdentifier {
                return element
            }
            current = element.parent()
            steps += 1
        }
        return nil
    }

    private func findPathTextField<Node: AXInspectableNode>(
        in root: Node,
        allowLegacyFallback: Bool
    ) -> Node? {
        var queue: [(Node, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        var fallbackField: Node?

        while head < queue.count && visited < 64 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1

            if node.identifier == Self.pathTextFieldIdentifier {
                return node
            }

            if allowLegacyFallback && fallbackField == nil && isValidGoToInputElement(node) {
                fallbackField = node
            }

            guard depth < 6 else { continue }
            for child in node.children() {
                queue.append((child, depth + 1))
            }
        }

        return fallbackField
    }

    private func isValidGoToInputElement<Node: AXInspectableNode>(_ node: Node) -> Bool {
        if let id = node.identifier, Self.nonGoToTextFieldIdentifiers.contains(id) {
            return false
        }
        guard let role = node.role else { return false }
        // Modern FinderKit uses AXTextField (PathTextField); legacy macOS used AXComboBox.
        // Never treat AXSearchField as the GoTo input field.
        if node.subrole == "AXSearchField" {
            return false
        }
        return role == "AXTextField" || role == "AXComboBox"
    }
}
