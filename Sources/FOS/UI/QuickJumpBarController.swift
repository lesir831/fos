import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import Foundation
import QuartzCore

/// Controls the floating Listary-style AppKit `NSPanel` anchored beneath active macOS Open/Save dialogs.
///
/// Memory optimization:
/// - **Lazy panel & view-tree allocation**: `FloatingBarPanel` and `FloatingBarViewController`
///   (including macOS Liquid Glass `NSGlassEffectView` / CoreAnimation layers) are NOT constructed
///   at app launch; they are created on demand when a dialog opens (or when `panel` / `viewController`
///   is explicitly accessed).
/// - **Idle backing-store reclamation**: after remaining hidden for `idleReclaimDelay` (default `15s`),
///   the panel, view hierarchy, and transient icon caches are released and `malloc_zone_pressure_relief`
///   returns dirty pages to macOS while pure-Swift pre-warmed folder strings stay resident (~2 KB).
@MainActor
public final class QuickJumpBarController: QuickJumpBarControlling {
    public static let defaultIdleReclaimDelay: TimeInterval = 15.0

    public weak var delegate: (any QuickJumpBarDelegate)?

    public private(set) var isVisible: Bool = false
    public private(set) var currentQuery: String = ""
    public private(set) var activeSourceFilter: SourceFilter = .all
    public private(set) var allEntries: [ScoredFolderEntry] = []
    public private(set) var displayedEntries: [ScoredFolderEntry] = []
    public private(set) var selectedIndex: Int = -1
    public private(set) var currentDialog: OpenSaveDialogInfo?

    /// `true` when the floating `NSPanel` and `FloatingBarViewController` are currently resident in memory.
    public var isPanelLoaded: Bool { _panel != nil }

    /// Lazily materialized floating `NSPanel`. Accessing this property constructs the panel if not loaded.
    public var panel: FloatingBarPanel { ensurePanelLoaded().panel }

    /// Lazily materialized root view controller. Accessing this property constructs the view tree if not loaded.
    public var viewController: FloatingBarViewController { ensurePanelLoaded().viewController }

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
    private nonisolated(unsafe) var idleReclaimTimer: Timer?
    private var visibilityAnimationToken: UInt64 = 0

    public init(
        settings: FOSSettings = .shared,
        screensProvider: @escaping () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) },
        accessibilityTrustProvider: @escaping () -> Bool = { AXIsProcessTrusted() },
        idleReclaimDelay: TimeInterval = QuickJumpBarController.defaultIdleReclaimDelay
    ) {
        self.settings = settings
        self.screensProvider = screensProvider
        self.accessibilityTrustProvider = accessibilityTrustProvider
        self.idleReclaimDelay = max(0, idleReclaimDelay)
    }

    deinit {
        errorToastDismissTimer?.invalidate()
        idleReclaimTimer?.invalidate()
    }

    /// Immediately releases the hidden `FloatingBarPanel`, `FloatingBarViewController`, and transient
    /// icon caches when the bar is not visible, returning CoreAnimation/AppKit pages to macOS.
    public func reclaimIdleResources() {
        idleReclaimTimer?.invalidate()
        idleReclaimTimer = nil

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
        malloc_zone_pressure_relief(nil, 0)
    }

    private func ensurePanelLoaded() -> (panel: FloatingBarPanel, viewController: FloatingBarViewController) {
        if let existingPanel = _panel, let existingVC = _viewController {
            return (existingPanel, existingVC)
        }

        let vc = FloatingBarViewController()
        let newPanel = FloatingBarPanel()
        newPanel.contentViewController = vc
        _ = vc.view

        _panel = newPanel
        _viewController = vc
        bindCallbacks(panel: newPanel, viewController: vc)

        // Replay persisted lightweight Swift state into the newly materialized view tree.
        vc.setActiveSourceFilter(activeSourceFilter)
        vc.setQueryText(currentQuery)
        vc.updateFavoritePaths(favoritePaths, allEntries: allEntries)
        vc.setLoading(pendingLoading)
        vc.setStatusMessage(pendingStatusMessage, isError: pendingStatusIsError)
        vc.updateDialogContext(currentDialog)
        if !allEntries.isEmpty || !displayedEntries.isEmpty {
            vc.updateEntries(
                displayed: displayedEntries,
                allEntries: allEntries,
                selectedIndex: selectedIndex
            )
        }

        return (newPanel, vc)
    }

    private func scheduleIdleReclamationIfNeeded() {
        idleReclaimTimer?.invalidate()
        idleReclaimTimer = nil
        guard !isVisible, _panel != nil, idleReclaimDelay > 0 else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: idleReclaimDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reclaimIdleResources()
            }
        }
        timer.tolerance = min(2.0, idleReclaimDelay * 0.25)
        idleReclaimTimer = timer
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
        idleReclaimTimer?.invalidate()
        idleReclaimTimer = nil

        let wasVisible = isVisible
        let isNewDialog = (currentDialog?.dialogIdentifier != dialog.dialogIdentifier)
        currentDialog = dialog
        currentQuery = query

        let (panel, viewController) = ensurePanelLoaded()

        if isNewDialog {
            activeSourceFilter = .all
            viewController.setActiveSourceFilter(.all)
        }

        viewController.updateDialogContext(dialog)
        viewController.setQueryText(query)
        viewController.setPermissionBannerVisible(!accessibilityTrustProvider())

        allEntries = entries
        rebuildDisplayedEntries(preserveSelection: !isNewDialog)

        repositionPanel(for: dialog, animated: false)

        visibilityAnimationToken &+= 1
        panel.ignoresMouseEvents = false
        isVisible = true

        if !wasVisible {
            presentWithEntranceAnimation()
        } else {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
        panel.invalidateShadow()
    }

    public func updatePosition(for dialog: OpenSaveDialogInfo) {
        currentDialog = dialog
        guard let viewController = _viewController else { return }
        viewController.updateDialogContext(dialog)
        repositionPanel(for: dialog, animated: false)
    }

    public func updateEntries(_ entries: [ScoredFolderEntry]) {
        allEntries = entries
        rebuildDisplayedEntries(preserveSelection: true)
        if let dialog = currentDialog, isVisible, _panel != nil {
            repositionPanel(for: dialog, animated: false)
        }
    }

    public func updateFavoritePaths(_ favoritePaths: Set<String>) {
        self.favoritePaths = favoritePaths
        _viewController?.updateFavoritePaths(favoritePaths, allEntries: allEntries)
        if activeSourceFilter == .favorite {
            rebuildDisplayedEntries(preserveSelection: true)
            if let dialog = currentDialog, isVisible, _panel != nil {
                repositionPanel(for: dialog, animated: false)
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

        // Status toasts render inside the persistent 30pt footer bar (zero height jitter).
        if FOSTheme.statusToastHeight > 0, let dialog = currentDialog, isVisible, _panel != nil {
            repositionPanel(for: dialog, animated: false)
        }

        // Auto-fade transient error toasts so they never permanently clutter the footer bar.
        if isError, let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorToastDismissTimer = Timer.scheduledTimer(withTimeInterval: 4.5, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pendingStatusMessage = nil
                    self.pendingStatusIsError = false
                    self._viewController?.setStatusMessage(nil, isError: false)
                    if FOSTheme.statusToastHeight > 0, let dialog = self.currentDialog, self.isVisible, self._panel != nil {
                        self.repositionPanel(for: dialog, animated: false)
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

        guard let panel = _panel, let viewController = _viewController else {
            idleReclaimTimer?.invalidate()
            idleReclaimTimer = nil
            return
        }

        panel.makeFirstResponder(nil)
        viewController.view.layer?.removeAnimation(forKey: "fosEntranceSettle")

        visibilityAnimationToken &+= 1
        let token = visibilityAnimationToken
        let fadeOutDuration = FOSTheme.Motion.duration(FOSTheme.Motion.hoverDuration)

        guard panel.isVisible, fadeOutDuration > 0 else {
            panel.orderOut(nil)
            panel.alphaValue = 1.0
            panel.ignoresMouseEvents = false
            scheduleIdleReclamationIfNeeded()
            return
        }

        panel.ignoresMouseEvents = true
        // Capture `targetPanel` strongly for the brief 100ms fade-out so AppKit never deallocates
        // an animated window mid-transition; the one-shot completion releases it after `orderOut`.
        let targetPanel = panel
        NSAnimationContext.runAnimationGroup { context in
            context.duration = fadeOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            targetPanel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard self == nil || self?.visibilityAnimationToken == token else { return }
                targetPanel.orderOut(nil)
                targetPanel.alphaValue = 1.0
                targetPanel.ignoresMouseEvents = false
                self?.scheduleIdleReclamationIfNeeded()
            }
        }
    }

    // MARK: - Interactive Navigation & Filter Controls

    public func setSourceFilter(_ filter: SourceFilter) {
        guard activeSourceFilter != filter else { return }
        activeSourceFilter = filter
        _viewController?.setActiveSourceFilter(filter)
        rebuildDisplayedEntries(preserveSelection: false)
        if let dialog = currentDialog, isVisible, _panel != nil {
            repositionPanel(for: dialog, animated: false)
        }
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

    // MARK: - Internal Binding, Motion & Layout

    private func presentWithEntranceAnimation() {
        guard let panel = _panel, let viewController = _viewController else { return }
        // Reduce Motion: keep a brief cross-fade (no spatial movement) instead of popping in.
        let reduceMotion = FOSTheme.prefersReducedMotion
        let fadeInDuration = reduceMotion
            ? FOSTheme.Motion.hoverDuration
            : FOSTheme.Motion.panelFadeInDuration

        // Start at 0.01 (not 0.0) so WindowServer immediately allows focusSearchField() on the same turn.
        panel.alphaValue = 0.01
        panel.orderFrontRegardless()

        if !reduceMotion, let rootLayer = viewController.view.layer {
            let settle = CABasicAnimation(keyPath: "transform.translation.y")
            settle.fromValue = -4.0
            settle.toValue = 0.0
            settle.duration = fadeInDuration
            settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
            rootLayer.removeAnimation(forKey: "fosEntranceSettle")
            rootLayer.add(settle, forKey: "fosEntranceSettle")
        }

        let targetPanel = panel
        NSAnimationContext.runAnimationGroup { context in
            context.duration = fadeInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            targetPanel.animator().alphaValue = 1.0
        } completionHandler: {
            // Keeps `targetPanel` alive until the 130ms fade-in completes cleanly.
            _ = targetPanel
        }
    }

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
            guard let self, let dialog = self.currentDialog, self.isVisible else { return }
            self.repositionPanel(for: dialog, animated: false)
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

    private func repositionPanel(for dialog: OpenSaveDialogInfo, animated: Bool) {
        guard let panel = _panel, let viewController = _viewController else { return }
        let desiredHeight = viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows)
        let targetFrame = Self.computePanelFrame(
            for: dialog.frame,
            barHeight: desiredHeight,
            settings: settings,
            screens: screensProvider()
        )

        guard panel.frame != targetFrame else { return }

        // Apply frame updates synchronously so height changes (filtering, permission banner)
        // stay lockstep with Auto Layout constraints without transient row clipping or jitter.
        _ = animated
        panel.setFrame(targetFrame, display: true, animate: false)
        panel.invalidateShadow()
    }
}
