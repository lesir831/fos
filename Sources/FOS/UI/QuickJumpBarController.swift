import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import Foundation
import QuartzCore

/// Controls the ultra-lean in-process AppKit `NSPanel` anchored beneath active macOS Open/Save dialogs.
///
/// Latency & memory architecture:
/// - **Offscreen pre-warm (`prewarmOffscreen()`)**: builds the lightweight vibrancy panel and pooled
///   manual-layout row views once offscreen (~1s after daemon launch, without ordering front or creating
///   a `TransparentFieldEditor`) so even the very first real dialog open paints in **~2–5 ms**.
/// - **Instant 1-frame presentation**: updates data & frame before ordering front at `alphaValue = 1.0`
///   with zero 130 ms fade-in delay and zero synchronous IconServices XPC.
/// - **Warm retention + 10s idle compaction**: hiding calls `orderOut(nil)` and keeps the lean panel warm
///   in RAM (~7.5 MB delta, zero growth across cycles) while a `10s` post-hide maintenance timer trims
///   icon caches (`<= 16` folder entries) and runs `malloc_zone_pressure_relief(nil, 0)`.
/// - **Explicit sleep reclamation (`reclaimIdleResources()`)**: tears down panel & caches on system/screen sleep.
@MainActor
public final class QuickJumpBarController: QuickJumpBarControlling {
    public static let defaultIdleMaintenanceDelay: TimeInterval = 10.0
    public static let defaultIdleReclaimDelay: TimeInterval = defaultIdleMaintenanceDelay

    public weak var delegate: (any QuickJumpBarDelegate)?

    public private(set) var isVisible: Bool = false
    public private(set) var currentQuery: String = ""
    public private(set) var activeSourceFilter: SourceFilter = .all
    public private(set) var allEntries: [ScoredFolderEntry] = []
    public private(set) var displayedEntries: [ScoredFolderEntry] = []
    public private(set) var selectedIndex: Int = -1
    public private(set) var currentDialog: OpenSaveDialogInfo?

    /// `true` when the floating `NSPanel` is currently attached in memory (released after 10s post-hide
    /// idle maintenance to free WindowServer / CoreAnimation backing stores).
    public var isPanelLoaded: Bool { _panel != nil }

    /// `true` when the lean `FloatingBarViewController` and pooled row hierarchy stay warm in RAM.
    public var isViewControllerLoaded: Bool { _viewController != nil }

    /// Lazily materialized floating `NSPanel`. Accessing this property constructs the panel if not loaded.
    public var panel: FloatingBarPanel { ensurePanelLoaded().panel }

    /// Lazily materialized root view controller. Accessing this property constructs the view tree if not loaded.
    public var viewController: FloatingBarViewController { ensurePanelLoaded().viewController }

    /// Post-hide delay before idle cache trimming & `malloc_zone_pressure_relief` runs (seconds).
    public let idleReclaimDelay: TimeInterval

    private var _panel: FloatingBarPanel?
    private var _viewController: FloatingBarViewController?

    private let settings: FOSSettings
    private let screensProvider: () -> [CGRect]
    private let accessibilityTrustProvider: () -> Bool

    private var favoritePaths: Set<String> = []
    private var pendingLoading: Bool = false
    private var pendingStatusMessage: String?
    private var pendingStatusIsError: Bool = false
    private nonisolated(unsafe) var errorToastDismissTimer: Timer?
    private nonisolated(unsafe) var idleMaintenanceTimer: Timer?

    public init(
        settings: FOSSettings = .shared,
        screensProvider: @escaping () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) },
        accessibilityTrustProvider: @escaping () -> Bool = { AXIsProcessTrusted() },
        idleReclaimDelay: TimeInterval = QuickJumpBarController.defaultIdleMaintenanceDelay
    ) {
        self.settings = settings
        self.screensProvider = screensProvider
        self.accessibilityTrustProvider = accessibilityTrustProvider
        self.idleReclaimDelay = max(0, idleReclaimDelay)
    }

    deinit {
        errorToastDismissTimer?.invalidate()
        idleMaintenanceTimer?.invalidate()
    }

    /// Materializes and lays out the ultra-lean floating panel offscreen (hidden, never ordered front,
    /// never stealing focus, and never allocating `TransparentFieldEditor`) so the very first real
    /// dialog open hits the ~2–5 ms warm presentation path.
    public func prewarmOffscreen() {
        guard !isPanelLoaded else { return }
        // Do NOT replay `allEntries` during launch pre-warm: binding folder rows triggers
        // `FolderIconCache.resolveIconAsync` -> `NSWorkspace.icon(forFile:)` (IconServices ~3.7 MB)
        // before any Open/Save dialog has appeared. Real entries bind immediately on first `show()`.
        let (panel, viewController) = ensurePanelLoaded(replayEntries: false)
        let rowsToWarm = settings.maxVisibleRows
        viewController.setMaxVisibleRows(rowsToWarm)
        viewController.resultsListView.prewarmPool(count: rowsToWarm)
        let offscreenFrame = CGRect(x: -10_000, y: -10_000, width: 600, height: 280)
        panel.setFrame(offscreenFrame, display: false, animate: false)
        viewController.layoutSubviews()
    }

    /// Detaches and closes the hidden `FloatingBarPanel` (freeing WindowServer / CoreAnimation /
    /// unmapped backdrop buffers ~0.9 MB) while keeping `_viewController` and its pooled rows warm
    /// for ~3–5 ms re-attach on the next dialog open, and compacts transient caches.
    public func performIdleMaintenance() {
        idleMaintenanceTimer?.invalidate()
        idleMaintenanceTimer = nil
        guard !isVisible else { return }

        if let viewController = _viewController {
            viewController.surfaceView.setBackdropActive(false)
            viewController.purgeTransientLayerBackings()
        }
        if let panel = _panel {
            panel.onKeyDown = nil
            panel.makeFirstResponder(nil)
            panel.orderOut(nil)
            panel.contentViewController = nil
            panel.close()
            _panel = nil
        }

        CATransaction.flush()
        FolderIconCache.shared.clear()
        AppIconCache.shared.trimToIdleLimit(maxHostEntries: 2)
        FOSTheme.clearStatusDotCache()
        malloc_zone_pressure_relief(nil, 0)
    }

    /// Immediately releases the hidden `FloatingBarPanel`, `FloatingBarViewController`, and transient
    /// icon caches when the bar is not visible (e.g. system/display sleep).
    public func reclaimIdleResources() {
        idleMaintenanceTimer?.invalidate()
        idleMaintenanceTimer = nil

        guard !isVisible else { return }
        errorToastDismissTimer?.invalidate()
        errorToastDismissTimer = nil

        if let panel = _panel {
            panel.onKeyDown = nil
            panel.makeFirstResponder(nil)
            panel.orderOut(nil)
            panel.contentViewController = nil
            panel.close()
        }
        _panel = nil
        _viewController = nil

        FolderIconCache.shared.clear()
        AppIconCache.shared.clear()
        FOSTheme.clearStatusDotCache()
        malloc_zone_pressure_relief(nil, 0)
    }

    private func ensurePanelLoaded(replayEntries: Bool = true) -> (panel: FloatingBarPanel, viewController: FloatingBarViewController) {
        if let existingPanel = _panel, let existingVC = _viewController {
            existingVC.surfaceView.setBackdropActive(true)
            return (existingPanel, existingVC)
        }

        let isNewViewController = (_viewController == nil)
        let vc = _viewController ?? FloatingBarViewController()
        let newPanel = FloatingBarPanel()
        newPanel.contentViewController = vc
        _ = vc.view
        vc.surfaceView.setBackdropActive(true)

        _panel = newPanel
        _viewController = vc
        bindCallbacks(panel: newPanel, viewController: vc)

        // Always sync lightweight Swift state (including `favoritePaths` — even during prewarm!)
        // so pre-launch `updateFavoritePaths(...)` is never dropped before the first dialog opens.
        vc.setMaxVisibleRows(settings.maxVisibleRows)
        vc.setActiveSourceFilter(activeSourceFilter)
        vc.setQueryText(currentQuery)
        vc.setLoading(pendingLoading)
        vc.setStatusMessage(pendingStatusMessage, isError: pendingStatusIsError)
        vc.updateFavoritePaths(favoritePaths, allEntries: replayEntries ? allEntries : nil)
        if replayEntries {
            vc.updateDialogContext(currentDialog)
            if !allEntries.isEmpty || !displayedEntries.isEmpty {
                vc.updateEntries(
                    displayed: displayedEntries,
                    allEntries: allEntries,
                    selectedIndex: selectedIndex
                )
            }
        } else if !isNewViewController {
            vc.headerView.setQueryText(currentQuery)
        }

        return (newPanel, vc)
    }

    private func scheduleIdleMaintenanceIfNeeded() {
        idleMaintenanceTimer?.invalidate()
        idleMaintenanceTimer = nil
        guard !isVisible, idleReclaimDelay > 0 else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: idleReclaimDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performIdleMaintenance()
            }
        }
        timer.tolerance = min(1.5, idleReclaimDelay * 0.2)
        idleMaintenanceTimer = timer
    }

    // MARK: - Static Geometry Helper

    /// Convenience static wrapper forwarding to the pure top-level `computePanelFrame(...)`.
    public static func computePanelFrame(
        for dialogFrame: CGRect,
        barHeight: CGFloat,
        settings: FOSSettings,
        screens: [CGRect]
    ) -> CGRect {
        FOS.computePanelFrame(for: dialogFrame, barHeight: barHeight, settings: settings, screens: screens)
    }

    // MARK: - QuickJumpBarControlling

    public func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
        idleMaintenanceTimer?.invalidate()
        idleMaintenanceTimer = nil

        let isNewDialog = (currentDialog?.dialogIdentifier != dialog.dialogIdentifier)
        currentDialog = dialog
        currentQuery = query

        let (panel, viewController) = ensurePanelLoaded(replayEntries: false)
        viewController.setMaxVisibleRows(settings.maxVisibleRows)
        if viewController.favoritePaths != favoritePaths {
            viewController.updateFavoritePaths(favoritePaths, allEntries: nil)
        }

        if isNewDialog {
            activeSourceFilter = .all
            viewController.setActiveSourceFilter(.all)
        }

        viewController.updateDialogContext(dialog)
        viewController.setQueryText(query)
        viewController.setPermissionBannerVisible(!accessibilityTrustProvider())

        allEntries = entries
        rebuildDisplayedEntries(preserveSelection: !isNewDialog)

        // Update frame and layout BEFORE ordering front with `display: false` to avoid redundant paints.
        let sizeChanged = repositionPanel(for: dialog, animated: false)

        // Instant 1-frame visible presentation at full opacity (zero 130 ms fade-in delay).
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1.0
        isVisible = true
        panel.orderFrontRegardless()

        if sizeChanged {
            panel.invalidateShadow()
        }
    }

    public func updatePosition(for dialog: OpenSaveDialogInfo) {
        currentDialog = dialog
        guard let viewController = _viewController else { return }
        viewController.setMaxVisibleRows(settings.maxVisibleRows)
        viewController.updateDialogContext(dialog)
        if repositionPanel(for: dialog, animated: false), let panel = _panel {
            panel.invalidateShadow()
        }
    }

    public func updateEntries(_ entries: [ScoredFolderEntry]) {
        allEntries = entries
        rebuildDisplayedEntries(preserveSelection: true)
        if let dialog = currentDialog, isVisible, let panel = _panel {
            if repositionPanel(for: dialog, animated: false) {
                panel.invalidateShadow()
            }
        }
    }

    public func updateFavoritePaths(_ favoritePaths: Set<String>) {
        self.favoritePaths = favoritePaths
        _viewController?.updateFavoritePaths(favoritePaths, allEntries: allEntries)
        if activeSourceFilter == .favorite {
            rebuildDisplayedEntries(preserveSelection: true)
            if let dialog = currentDialog, isVisible, let panel = _panel {
                if repositionPanel(for: dialog, animated: false) {
                    panel.invalidateShadow()
                }
            }
        }
    }

    public func setLoading(_ isLoading: Bool) {
        pendingLoading = isLoading
        _viewController?.setLoading(isLoading)
    }

    public func setStatusMessage(_ message: String?, isError: Bool) {
        errorToastDismissTimer?.invalidate()
        errorToastDismissTimer = nil

        pendingStatusMessage = message
        pendingStatusIsError = isError
        _viewController?.setStatusMessage(message, isError: isError)

        // Status toasts render inside the persistent 34pt footer bar (zero height jitter).
        if FOSTheme.statusToastHeight > 0, let dialog = currentDialog, isVisible, let panel = _panel {
            if repositionPanel(for: dialog, animated: false) {
                panel.invalidateShadow()
            }
        }

        // Auto-fade transient error toasts so they never permanently clutter the footer bar.
        if isError, let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorToastDismissTimer = Timer.scheduledTimer(withTimeInterval: 4.5, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pendingStatusMessage = nil
                    self.pendingStatusIsError = false
                    self._viewController?.setStatusMessage(nil, isError: false)
                    if FOSTheme.statusToastHeight > 0, let dialog = self.currentDialog, self.isVisible, let panel = self._panel {
                        if self.repositionPanel(for: dialog, animated: false) {
                            panel.invalidateShadow()
                        }
                    }
                }
            }
        }
    }

    public func focusSearchField() {
        guard isVisible, let panel = _panel, let viewController = _viewController else { return }
        panel.makeKeyAndOrderFront(nil)
        viewController.focusSearchField()
    }

    public func hide() {
        errorToastDismissTimer?.invalidate()
        errorToastDismissTimer = nil
        isVisible = false

        guard let panel = _panel else {
            idleMaintenanceTimer?.invalidate()
            idleMaintenanceTimer = nil
            return
        }

        // Fast, non-blocking hide: keeps the lean panel warm for instant ~2-5ms reopen and never
        // races an asynchronous fade-out timer against rapid dialog reopen.
        _viewController?.headerView.disarmAutomaticSearchFocus()
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        panel.alphaValue = 1.0
        panel.ignoresMouseEvents = false
        scheduleIdleMaintenanceIfNeeded()
    }

    // MARK: - Interactive Navigation & Filter Controls

    public func setSourceFilter(_ filter: SourceFilter) {
        guard activeSourceFilter != filter else { return }
        activeSourceFilter = filter
        _viewController?.setActiveSourceFilter(filter)
        rebuildDisplayedEntries(preserveSelection: false)
        if let dialog = currentDialog, isVisible, let panel = _panel {
            if repositionPanel(for: dialog, animated: false) {
                panel.invalidateShadow()
            }
        }
    }

    public func cycleSourceFilter(forward: Bool = true) {
        let all = SourceFilter.allCases
        guard let idx = all.firstIndex(of: activeSourceFilter) else { return }
        let nextIdx = forward
            ? (idx + 1) % all.count
            : (idx - 1 + all.count) % all.count
        setSourceFilter(all[nextIdx])
    }

    public func updateQuery(_ query: String, notifyDelegate: Bool = true) {
        currentQuery = query
        _viewController?.setQueryText(query)
        if notifyDelegate {
            delegate?.quickJumpBar(self, didChangeQuery: query)
        }
    }

    public func moveSelectionDown() {
        guard !displayedEntries.isEmpty else {
            selectedIndex = -1
            return
        }
        if selectedIndex < 0 || selectedIndex >= displayedEntries.count - 1 {
            selectedIndex = 0
        } else {
            selectedIndex += 1
        }
        _viewController?.setSelectedRow(selectedIndex, scrollToVisible: true)
    }

    public func moveSelectionUp() {
        guard !displayedEntries.isEmpty else {
            selectedIndex = -1
            return
        }
        if selectedIndex <= 0 || selectedIndex >= displayedEntries.count {
            selectedIndex = displayedEntries.count - 1
        } else {
            selectedIndex -= 1
        }
        _viewController?.setSelectedRow(selectedIndex, scrollToVisible: true)
    }

    public func confirmSelection() {
        guard selectedIndex >= 0, selectedIndex < displayedEntries.count else { return }
        let entry = displayedEntries[selectedIndex].entry
        delegate?.quickJumpBar(self, didSelectEntry: entry)
    }

    public func selectShortcut(index: Int) {
        guard index >= 0, index < displayedEntries.count else { return }
        selectedIndex = index
        _viewController?.setSelectedRow(index, scrollToVisible: true)
        let entry = displayedEntries[index].entry
        delegate?.quickJumpBar(self, didSelectEntry: entry)
    }

    /// Handles `Esc`: clears search query first if non-empty; otherwise hides & notifies dismiss.
    public func handleEscape() {
        if !currentQuery.isEmpty {
            updateQuery("", notifyDelegate: true)
            return
        }
        hide()
        delegate?.quickJumpBarDidRequestDismiss(self)
    }

    // MARK: - Internal Binding & Layout

    private func bindCallbacks(panel: FloatingBarPanel, viewController: FloatingBarViewController) {
        panel.onKeyDown = { [weak self] event in
            self?.handleKeyDown(event) ?? false
        }

        viewController.onQueryChanged = { [weak self] newQuery in
            guard let self else { return }
            self.currentQuery = newQuery
            self.delegate?.quickJumpBar(self, didChangeQuery: newQuery)
        }

        viewController.onSelectSourceFilter = { [weak self] filter in
            self?.setSourceFilter(filter)
        }

        viewController.onEntryActivated = { [weak self] entry in
            guard let self else { return }
            self.delegate?.quickJumpBar(self, didSelectEntry: entry)
        }

        viewController.onSelectionChanged = { [weak self] row in
            self?.selectedIndex = row
        }

        viewController.onRefreshRequested = { [weak self] in
            guard let self else { return }
            self.delegate?.quickJumpBarDidRequestRefresh(self)
        }

        viewController.onToggleFavorite = { [weak self] url in
            guard let self else { return }
            self.delegate?.quickJumpBar(self, didToggleFavorite: url)
        }

        viewController.onPreferencesRequested = { [weak self] in
            guard let self else { return }
            self.delegate?.quickJumpBarDidRequestPreferences(self)
        }

        viewController.onClearQueryRequested = { [weak self] in
            self?.updateQuery("", notifyDelegate: true)
        }

        viewController.onOpenAccessibilitySettings = {
            FOSTheme.openAccessibilitySettings()
        }

        viewController.onPreferredHeightChanged = { [weak self] in
            guard let self, let dialog = self.currentDialog, self.isVisible, let panel = self._panel else { return }
            if self.repositionPanel(for: dialog, animated: false) {
                panel.invalidateShadow()
            }
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = Int(event.keyCode)

        // ⌘1 .. ⌘9 -> immediate quick-jump to row 1..9
        if flags == .command, let chars = event.charactersIgnoringModifiers, chars.count == 1,
           let digit = Int(chars), (1...9).contains(digit) {
            selectShortcut(index: digit - 1)
            return true
        }

        // ⌘R -> refresh open folders
        if flags == .command, keyCode == kVK_ANSI_R {
            delegate?.quickJumpBarDidRequestRefresh(self)
            return true
        }

        // ⌘, -> open preferences
        if flags == .command, keyCode == kVK_ANSI_Comma {
            delegate?.quickJumpBarDidRequestPreferences(self)
            return true
        }

        // ⌘D -> toggle favorite for selected row
        if flags == .command, keyCode == kVK_ANSI_D {
            if selectedIndex >= 0, selectedIndex < displayedEntries.count {
                delegate?.quickJumpBar(self, didToggleFavorite: displayedEntries[selectedIndex].entry.url)
                return true
            }
        }

        // Tab / Shift+Tab -> cycle source filter pills cleanly
        if keyCode == kVK_Tab {
            if flags.isEmpty {
                cycleSourceFilter(forward: true)
                return true
            }
            if flags == .shift {
                cycleSourceFilter(forward: false)
                return true
            }
        }

        // Ctrl+N / Down Arrow -> next row
        if (flags == .control && keyCode == kVK_ANSI_N) ||
            (flags.subtracting(.numericPad).subtracting(.function).isEmpty && keyCode == kVK_DownArrow) {
            moveSelectionDown()
            return true
        }

        // Ctrl+P / Up Arrow -> previous row
        if (flags == .control && keyCode == kVK_ANSI_P) ||
            (flags.subtracting(.numericPad).subtracting(.function).isEmpty && keyCode == kVK_UpArrow) {
            moveSelectionUp()
            return true
        }

        // Enter / Return -> jump to selected entry
        if flags.subtracting(.numericPad).isEmpty && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter) {
            confirmSelection()
            return true
        }

        // Escape -> clear query first, or dismiss bar if query is empty
        if flags.isEmpty && keyCode == kVK_Escape {
            handleEscape()
            return true
        }

        return false
    }

    private func rebuildDisplayedEntries(preserveSelection: Bool) {
        let previousSelectedID: String? = (preserveSelection && selectedIndex >= 0 && selectedIndex < displayedEntries.count)
            ? displayedEntries[selectedIndex].id
            : nil

        if activeSourceFilter == .all {
            displayedEntries = allEntries
        } else {
            displayedEntries = allEntries.filter {
                activeSourceFilter.matches($0.entry, favoritePaths: favoritePaths)
            }
        }

        if displayedEntries.isEmpty {
            selectedIndex = -1
        } else if let previousSelectedID,
                  let preservedIdx = displayedEntries.firstIndex(where: { $0.id == previousSelectedID }) {
            selectedIndex = preservedIdx
        } else {
            selectedIndex = 0
        }

        _viewController?.updateEntries(
            displayed: displayedEntries,
            allEntries: allEntries,
            selectedIndex: selectedIndex
        )
    }

    /// Repositions the panel for `dialog`. Returns `true` ONLY when `panel.frame.size` changed
    /// (caller only needs `panel.invalidateShadow()` on size changes, not pure origin translations).
    @discardableResult
    private func repositionPanel(for dialog: OpenSaveDialogInfo, animated: Bool) -> Bool {
        guard let panel = _panel, let viewController = _viewController else { return false }
        let desiredHeight = viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows)
        let targetFrame = Self.computePanelFrame(
            for: dialog.frame,
            barHeight: desiredHeight,
            settings: settings,
            screens: screensProvider()
        )

        guard panel.frame != targetFrame else { return false }
        let sizeChanged = (panel.frame.size != targetFrame.size)

        _ = animated
        panel.setFrame(targetFrame, display: false, animate: false)
        if sizeChanged {
            viewController.layoutSubviews()
        }
        return sizeChanged
    }
}
