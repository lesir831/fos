import AppKit
import ApplicationServices
import Darwin
import Foundation
import QuartzCore
import ServiceManagement

/// Pure AppKit Preferences window styled after a first-party macOS Tahoe System Settings pane:
/// native `.preference` `NSToolbar` (plain image + label items, system-drawn selection), grouped-form
/// boxes on a 44pt row rhythm, and per-tab auto-sizing height (top-anchored, no empty voids).
///
/// Memory optimization:
/// - **Zero launch overhead**: neither the `NSWindow`, `NSToolbar`, nor any tab view / `NSControl`
///   is allocated at initialization. While Preferences is closed, this controller holds only pure
///   Swift state (~1 KB).
/// - **Per-tab lazy construction**: each tab pane (`general`, `fileManagers`, `favorites`, `about`)
///   is constructed on first visit.
/// - **Full reclamation on close**: closing the window releases the `NSWindow`, toolbar, view subtrees,
///   `AppIcon` bitmap, and settings observer, returning dirty pages via `malloc_zone_pressure_relief`.
@MainActor
public final class PreferencesWindowController: NSWindowController, PreferencesControlling, NSWindowDelegate {
    public let settings: FOSSettings
    public private(set) var selectedTab: PreferencesTab = .general
    public private(set) var isAccessibilityTrusted: Bool = AXIsProcessTrusted()
    public private(set) var providerStatuses: [ProviderStatusSummary] = []

    /// Invoked after the Preferences window closes and tears down (used by `--helper-preferences` to exit cleanly).
    public var onWindowDidClose: (() -> Void)?

    /// `true` while the Preferences `NSWindow` and view hierarchy are materialized in memory.
    public var isWindowMaterialized: Bool { ui != nil }

    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var settingsObserver: NSObjectProtocol?
    private var hasCenteredWindow = false
    private var isTearingDown = false

    /// Container holding all AppKit UI controls & tab subviews ONLY while Preferences is open.
    @MainActor
    private final class WindowUI {
        let contentContainer = NSView()
        var tabViews: [PreferencesTab: NSView] = [:]
        weak var activeTabView: NSView?

        // General Controls
        let isEnabledSwitch = NSSwitch()
        let launchAtLoginSwitch = NSSwitch()
        let launchAtLoginStatusBadge = PrefsStatusBadgeView(text: "需系统允许", tone: .warning)
        let hotkeyEnabledSwitch = NSSwitch()
        let hotkeyRecorderButton = HotkeyRecorderButton()
        let resetHotkeyButton = PrefsInlineIconButton(
            symbolName: "arrow.counterclockwise",
            pointSize: 11,
            accessibilityLabel: "恢复默认快捷键"
        )
        let barWidthModePopUp = NSPopUpButton()
        let verticalOffsetSlider = NSSlider()
        let verticalOffsetValueLabel = NSTextField(labelWithString: "")
        let maxRowsStepper = NSStepper()
        let maxRowsValueLabel = NSTextField(labelWithString: "")
        let showFavoritesSwitch = NSSwitch()

        // File Managers & Permissions Controls
        var fileManagerRows: [FileManagerKind: FileManagerPreferenceRowView] = [:]
        let accessibilityStatusBadge = PrefsStatusBadgeView(text: "未授权", tone: .warning)
        let requestAXButton = NSButton(title: "请求授权…", target: nil, action: nil)
        let openAXSettingsButton = NSButton(title: "打开系统设置", target: nil, action: nil)

        // Favorites Controls
        let favoritesScrollView = NSScrollView()
        let favoritesTableView = NSTableView()
        let favoritesEmptyStateView = NSView()
        let favoritesAddRemoveControl = NSSegmentedControl()
        let favoritesReorderControl = NSSegmentedControl()
        let favoritesCountLabel = NSTextField(labelWithString: "")
    }

    private var ui: WindowUI?

    private enum AddRemoveSegment: Int { case add = 0, remove = 1 }
    private enum ReorderSegment: Int { case up = 0, down = 1 }

    // Lazily materializes the Preferences window when explicitly accessed (e.g. `showPreferences()` or tests).
    public override var window: NSWindow? {
        get {
            if !isTearingDown && super.window == nil {
                materializeWindow()
            }
            return super.window
        }
        set {
            super.window = newValue
        }
    }

    // Internal test inspection accessors
    var isFavoritesEmptyStateVisible: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .favorites, in: ui)
        return !ui.favoritesEmptyStateView.isHidden
    }
    var isRequestAccessibilityButtonHidden: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .fileManagers, in: ui)
        return ui.requestAXButton.isHidden
    }
    var hotkeyRecorderControl: HotkeyRecorderButton {
        let ui = ensureUI()
        _ = ensureTabView(for: .general, in: ui)
        return ui.hotkeyRecorderButton
    }
    var activePaneView: NSView? { ui?.activeTabView }
    var favoritesTable: NSTableView {
        let ui = ensureUI()
        _ = ensureTabView(for: .favorites, in: ui)
        return ui.favoritesTableView
    }
    var isRemoveFavoriteEnabled: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .favorites, in: ui)
        return ui.favoritesAddRemoveControl.isEnabled(forSegment: AddRemoveSegment.remove.rawValue)
    }
    var isMoveFavoriteUpEnabled: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .favorites, in: ui)
        return ui.favoritesReorderControl.isEnabled(forSegment: ReorderSegment.up.rawValue)
    }
    var isMoveFavoriteDownEnabled: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .favorites, in: ui)
        return ui.favoritesReorderControl.isEnabled(forSegment: ReorderSegment.down.rawValue)
    }
    var isResetHotkeyButtonHidden: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .general, in: ui)
        return ui.resetHotkeyButton.isHidden
    }
    var isLaunchAtLoginBadgeHidden: Bool {
        let ui = ensureUI()
        _ = ensureTabView(for: .general, in: ui)
        return ui.launchAtLoginStatusBadge.isHidden
    }

    /// Fitting height of a tab's pane (used by tests to keep `preferredContentHeight` honest).
    func fittingContentHeight(for tab: PreferencesTab) -> CGFloat {
        let ui = ensureUI()
        let pane = ensureTabView(for: tab, in: ui)
        pane.translatesAutoresizingMaskIntoConstraints = false
        let width = pane.widthAnchor.constraint(equalToConstant: PreferencesTab.windowWidth)
        width.isActive = true
        defer { width.isActive = false }
        return pane.fittingSize.height
    }

    public init(
        settings: FOSSettings = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.settings = settings
        self.notificationCenter = notificationCenter
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        if let settingsObserver {
            notificationCenter.removeObserver(settingsObserver)
        }
    }

    // MARK: - Lazy Window Lifecycle

    @discardableResult
    private func ensureUI() -> WindowUI {
        if let existing = ui, super.window != nil {
            return existing
        }
        materializeWindow()
        return ui!
    }

    private func materializeWindow() {
        guard !isTearingDown else { return }
        if ui != nil, super.window != nil { return }

        let initialTab = selectedTab
        let initialContentRect = NSRect(
            x: 0,
            y: 0,
            width: PreferencesTab.windowWidth,
            height: initialTab.preferredContentHeight
        )
        let newWindow = NSWindow(
            contentRect: initialContentRect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        newWindow.identifier = FOSWindowIdentifiers.preferencesWindow
        newWindow.title = initialTab.windowTitle
        newWindow.isReleasedWhenClosed = false
        newWindow.contentMinSize = NSSize(width: PreferencesTab.windowWidth, height: 320)
        newWindow.contentMaxSize = NSSize(width: PreferencesTab.windowWidth, height: 720)
        newWindow.delegate = self

        let newUI = WindowUI()
        self.ui = newUI
        super.window = newWindow

        configureToolbar(for: newWindow)
        if let rootView = newWindow.contentView {
            newUI.contentContainer.wantsLayer = true
            newUI.contentContainer.layer?.masksToBounds = true
            newUI.contentContainer.translatesAutoresizingMaskIntoConstraints = false
            rootView.addSubview(newUI.contentContainer)
            pin(newUI.contentContainer, to: rootView)
        }

        observeSettings()
        selectTab(initialTab, animated: false)
        syncAllControlsFromSettings()
    }

    private func teardownWindow() {
        guard !isTearingDown else { return }
        isTearingDown = true
        defer { isTearingDown = false }

        removeSettingsObserver()
        ui?.hotkeyRecorderButton.stopRecording()
        ui?.favoritesTableView.delegate = nil
        ui?.favoritesTableView.dataSource = nil
        ui?.tabViews.removeAll(keepingCapacity: false)
        ui?.fileManagerRows.removeAll(keepingCapacity: false)
        ui?.activeTabView = nil

        if let existingWindow = super.window {
            existingWindow.delegate = nil
            existingWindow.toolbar = nil
            existingWindow.contentView = nil
            existingWindow.orderOut(nil)
            super.window = nil
        }

        ui = nil
        hasCenteredWindow = false
        malloc_zone_pressure_relief(nil, 0)
    }

    @discardableResult
    private func ensureTabView(for tab: PreferencesTab, in ui: WindowUI) -> NSView {
        if let existing = ui.tabViews[tab] {
            return existing
        }
        let built: NSView
        switch tab {
        case .general:
            built = buildGeneralTabView(ui: ui)
        case .fileManagers:
            built = buildFileManagersTabView(ui: ui)
        case .favorites:
            built = buildFavoritesTabView(ui: ui)
        case .about:
            built = buildAboutTabView()
        }
        ui.tabViews[tab] = built
        syncControls(for: tab, in: ui)
        return built
    }

    // MARK: - PreferencesControlling

    public func showPreferences() {
        _ = ensureUI()
        syncAllControlsFromSettings()
        if !hasCenteredWindow {
            super.window?.center()
            hasCenteredWindow = true
        }
        NSApp.activate(ignoringOtherApps: true)
        super.window?.makeKeyAndOrderFront(nil)
    }

    public func closePreferences() {
        guard ui != nil || super.window != nil else { return }
        ui?.hotkeyRecorderButton.stopRecording()
        super.window?.close()
        // If closing a never-ordered window did not fire `windowWillClose`, reclaim immediately.
        if ui != nil || super.window != nil {
            teardownWindow()
        }
    }

    public func updateAccessibilityStatus(isTrusted: Bool) {
        isAccessibilityTrusted = isTrusted
        guard let ui, ui.tabViews[.fileManagers] != nil else { return }
        updateAccessibilityStatusUI(in: ui)
    }

    public func updateProviderStatuses(_ statuses: [ProviderStatusSummary]) {
        providerStatuses = statuses
        guard let ui, ui.tabViews[.fileManagers] != nil else { return }
        updateProviderRowsUI(in: ui)
    }

    // MARK: - Public Tab & Testable Favorites Helpers

    public func selectTab(_ tab: PreferencesTab, animated: Bool = false) {
        let ui = ensureUI()
        ui.hotkeyRecorderButton.stopRecording()
        selectedTab = tab

        if let window = super.window {
            window.title = tab.windowTitle
            window.toolbar?.selectedItemIdentifier = tab.toolbarItemIdentifier
        }

        let targetView = ensureTabView(for: tab, in: ui)
        if targetView !== ui.activeTabView {
            ui.activeTabView?.removeFromSuperview()
            targetView.translatesAutoresizingMaskIntoConstraints = false
            ui.contentContainer.addSubview(targetView)
            pin(targetView, to: ui.contentContainer)
            ui.activeTabView = targetView
        }

        if tab == .favorites {
            updateFavoritesEmptyState(in: ui)
            updateFavoritesToolbarButtons(in: ui)
        }

        resizeWindowForTab(tab, animated: animated)
    }

    public func addFavoritePath(_ path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        settings.addFavorite(url)
        if let ui, ui.tabViews[.favorites] != nil {
            reloadFavoritesTable(selectingPath: FolderEntry.normalizePath(path), in: ui)
        }
    }

    public func removeSelectedFavorite() {
        guard let ui, ui.tabViews[.favorites] != nil else { return }
        let row = ui.favoritesTableView.selectedRow
        var paths = settings.favoritePaths
        guard row >= 0, row < paths.count else { return }
        paths.remove(at: row)
        settings.favoritePaths = paths
        reloadFavoritesTable(selectingRow: min(row, paths.count - 1), in: ui)
    }

    public func moveSelectedFavoriteUp() {
        guard let ui, ui.tabViews[.favorites] != nil else { return }
        let row = ui.favoritesTableView.selectedRow
        var paths = settings.favoritePaths
        guard row > 0, row < paths.count else { return }
        paths.swapAt(row, row - 1)
        settings.favoritePaths = paths
        reloadFavoritesTable(selectingRow: row - 1, in: ui)
    }

    public func moveSelectedFavoriteDown() {
        guard let ui, ui.tabViews[.favorites] != nil else { return }
        let row = ui.favoritesTableView.selectedRow
        var paths = settings.favoritePaths
        guard row >= 0, row < paths.count - 1 else { return }
        paths.swapAt(row, row + 1)
        settings.favoritePaths = paths
        reloadFavoritesTable(selectingRow: row + 1, in: ui)
    }

    /// Selects a specific favorite row by index (for UI coordination and unit tests).
    public func selectFavoriteRow(_ row: Int) {
        let ui = ensureUI()
        _ = ensureTabView(for: .favorites, in: ui)
        let count = settings.favoritePaths.count
        guard row >= 0, row < count else {
            ui.favoritesTableView.deselectAll(nil)
            updateFavoritesToolbarButtons(in: ui)
            return
        }
        ui.favoritesTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        updateFavoritesToolbarButtons(in: ui)
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        ui?.hotkeyRecorderButton.stopRecording()
        teardownWindow()
        onWindowDidClose?()
    }

    // MARK: - Toolbar & Window Framing

    private func configureToolbar(for window: NSWindow) {
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("FOSPreferencesToolbar"))
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar
        window.toolbarStyle = .preference
    }

    private func resizeWindowForTab(_ tab: PreferencesTab, animated: Bool) {
        guard let window = super.window else { return }

        let targetContentSize = NSSize(
            width: PreferencesTab.windowWidth,
            height: tab.preferredContentHeight
        )
        let currentFrame = window.frame
        let newFrameSize = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: targetContentSize)
        ).size

        // Top-anchor the frame transition so the toolbar never jumps vertically.
        let targetFrame = NSRect(
            x: currentFrame.origin.x,
            y: currentFrame.maxY - newFrameSize.height,
            width: newFrameSize.width,
            height: newFrameSize.height
        )

        let shouldAnimate = animated && window.isVisible && !FOSTheme.prefersReducedMotion
        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = FOSTheme.Motion.windowResizeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(targetFrame, display: true)
            }
        } else {
            window.setFrame(targetFrame, display: true, animate: false)
        }
    }

    // MARK: - Window & Tab Construction

    /// Vertically stacks form blocks (section headers, group boxes, footnotes) on the System Settings rhythm.
    /// The last block is bottom-pinned at `defaultHigh` so `fittingSize` reports the pane's natural height.
    private func layoutFormPane(_ container: NSView, blocks: [(view: NSView, spacingBefore: CGFloat, inset: CGFloat)]) {
        var constraints: [NSLayoutConstraint] = []
        var previousBottom = container.topAnchor
        for block in blocks {
            let view = block.view
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
            constraints += [
                view.topAnchor.constraint(equalTo: previousBottom, constant: block.spacingBefore),
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: block.inset),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -block.inset)
            ]
            previousBottom = view.bottomAnchor
        }
        let bottom = previousBottom.constraint(equalTo: container.bottomAnchor, constant: -PrefsStyle.paneBottomInset)
        bottom.priority = .defaultHigh
        constraints.append(bottom)
        NSLayoutConstraint.activate(constraints)
    }

    private var groupInset: CGFloat { PrefsStyle.contentInset }
    private var headerInset: CGFloat { PrefsStyle.contentInset + PrefsStyle.headerLeadingInset }

    // MARK: Tab 1 — General

    private func buildGeneralTabView(ui: WindowUI) -> NSView {
        let container = NSView()

        configureSwitch(ui.isEnabledSwitch, label: "启用 FOS 悬浮筛选栏", action: #selector(handleIsEnabledChanged))
        let enableRow = PreferencesSettingRowView(
            symbolName: "bolt.fill",
            symbolTint: .systemBlue,
            title: "启用悬浮筛选栏",
            subtitle: "打开或存储对话框出现时自动附着",
            control: ui.isEnabledSwitch
        )

        configureSwitch(ui.launchAtLoginSwitch, label: "登录时自动启动", action: #selector(handleLaunchAtLoginChanged))
        let launchControls = makeTrailingStack([ui.launchAtLoginStatusBadge, ui.launchAtLoginSwitch], spacing: 8)
        let launchRow = PreferencesSettingRowView(
            symbolName: "power",
            symbolTint: .systemGreen,
            title: "登录时打开",
            subtitle: "登录 Mac 后在后台静默运行",
            control: launchControls
        )

        configureSwitch(ui.hotkeyEnabledSwitch, label: "启用唤起快捷键", action: #selector(handleHotkeyEnabledChanged))
        ui.hotkeyRecorderButton.onHotkeyRecorded = { [weak self] newHotkey in
            self?.settings.activationHotkey = newHotkey
        }
        ui.resetHotkeyButton.toolTip = "恢复默认快捷键（⌃⌥G）"
        ui.resetHotkeyButton.target = self
        ui.resetHotkeyButton.action = #selector(handleResetHotkey)
        let hotkeyControls = makeTrailingStack([ui.resetHotkeyButton, ui.hotkeyRecorderButton, ui.hotkeyEnabledSwitch], spacing: 8)
        hotkeyControls.setCustomSpacing(4, after: ui.resetHotkeyButton)
        hotkeyControls.setCustomSpacing(12, after: ui.hotkeyRecorderButton)
        let hotkeyRow = PreferencesSettingRowView(
            symbolName: "command",
            symbolTint: .systemIndigo,
            title: "唤起快捷键",
            subtitle: "在对话框中聚焦筛选栏的搜索框",
            control: hotkeyControls
        )

        let basicGroup = PrefsGroupBoxView()
        basicGroup.setRows([enableRow, launchRow, hotkeyRow])

        ui.barWidthModePopUp.removeAllItems()
        ui.barWidthModePopUp.addItems(withTitles: [
            "匹配对话框",
            "紧凑（460 pt）",
            "宽屏（640 pt）"
        ])
        ui.barWidthModePopUp.controlSize = .small
        ui.barWidthModePopUp.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        ui.barWidthModePopUp.target = self
        ui.barWidthModePopUp.action = #selector(handleBarWidthModeChanged)
        ui.barWidthModePopUp.setAccessibilityLabel("悬浮栏宽度")
        let widthRow = PreferencesSettingRowView(
            symbolName: "arrow.left.and.right",
            symbolTint: .systemBlue,
            title: "宽度",
            subtitle: "跟随对话框宽度（420–880 pt）或使用固定宽度",
            control: ui.barWidthModePopUp
        )

        ui.verticalOffsetSlider.minValue = 0
        ui.verticalOffsetSlider.maxValue = 40
        ui.verticalOffsetSlider.isContinuous = true
        ui.verticalOffsetSlider.controlSize = .small
        ui.verticalOffsetSlider.target = self
        ui.verticalOffsetSlider.action = #selector(handleVerticalOffsetChanged)
        ui.verticalOffsetSlider.setAccessibilityLabel("与对话框的间距")
        ui.verticalOffsetSlider.translatesAutoresizingMaskIntoConstraints = false
        ui.verticalOffsetSlider.widthAnchor.constraint(equalToConstant: 128).isActive = true

        configureValueLabel(ui.verticalOffsetValueLabel, width: 36)
        let offsetControls = makeTrailingStack([ui.verticalOffsetSlider, ui.verticalOffsetValueLabel], spacing: 8)
        let offsetRow = PreferencesSettingRowView(
            symbolName: "arrow.up.and.down",
            symbolTint: .systemTeal,
            title: "与对话框的间距",
            subtitle: "悬浮栏与对话框边缘之间的距离",
            control: offsetControls
        )

        ui.maxRowsStepper.minValue = 3
        ui.maxRowsStepper.maxValue = 20
        ui.maxRowsStepper.increment = 1
        ui.maxRowsStepper.valueWraps = false
        ui.maxRowsStepper.controlSize = .small
        ui.maxRowsStepper.target = self
        ui.maxRowsStepper.action = #selector(handleMaxVisibleRowsChanged)
        ui.maxRowsStepper.setAccessibilityLabel("最多显示行数")

        configureValueLabel(ui.maxRowsValueLabel, width: 40)
        let rowsControls = makeTrailingStack([ui.maxRowsValueLabel, ui.maxRowsStepper], spacing: 4)
        let maxRowsRow = PreferencesSettingRowView(
            symbolName: "list.bullet",
            symbolTint: .systemOrange,
            title: "最多显示行数",
            subtitle: "超出部分可滚动查看（3–20 行）",
            control: rowsControls
        )

        configureSwitch(ui.showFavoritesSwitch, label: "显示常用收藏夹", action: #selector(handleShowFavoritesChanged))
        let favoritesRow = PreferencesSettingRowView(
            symbolName: "star.fill",
            symbolTint: .systemYellow,
            title: "显示常用收藏夹",
            subtitle: "在筛选列表中固定显示收藏的文件夹",
            control: ui.showFavoritesSwitch
        )

        let layoutGroup = PrefsGroupBoxView()
        layoutGroup.setRows([widthRow, offsetRow, maxRowsRow, favoritesRow])

        // Quiet, chrome-free secondary action: present but never competing with the form above it.
        let resetAllButton = NSButton(title: "恢复默认设置…", target: self, action: #selector(handleResetAllDefaults))
        resetAllButton.isBordered = false
        resetAllButton.bezelStyle = .inline
        resetAllButton.attributedTitle = NSAttributedString(
            string: "恢复默认设置…",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        resetAllButton.setAccessibilityLabel("恢复所有默认设置")
        let resetRow = NSView()
        resetRow.translatesAutoresizingMaskIntoConstraints = false
        resetAllButton.translatesAutoresizingMaskIntoConstraints = false
        resetRow.addSubview(resetAllButton)
        NSLayoutConstraint.activate([
            resetAllButton.topAnchor.constraint(equalTo: resetRow.topAnchor),
            resetAllButton.bottomAnchor.constraint(equalTo: resetRow.bottomAnchor),
            resetAllButton.trailingAnchor.constraint(equalTo: resetRow.trailingAnchor)
        ])

        layoutFormPane(container, blocks: [
            (PrefsStyle.makeSectionHeader("行为"), PrefsStyle.paneTopInset, headerInset),
            (basicGroup, PrefsStyle.headerToGroupSpacing, groupInset),
            (PrefsStyle.makeSectionHeader("悬浮栏布局"), PrefsStyle.sectionSpacing, headerInset),
            (layoutGroup, PrefsStyle.headerToGroupSpacing, groupInset),
            (resetRow, 14, groupInset)
        ])
        return container
    }

    // MARK: Tab 2 — File Managers

    private func buildFileManagersTabView(ui: WindowUI) -> NSView {
        let container = NSView()

        var rows: [NSView] = []
        for kind in FileManagerKind.fileManagerApps {
            let row = FileManagerPreferenceRowView(kind: kind)
            row.onToggleChanged = { [weak self] enabled in
                self?.settings.setSource(kind, enabled: enabled)
            }
            ui.fileManagerRows[kind] = row
            rows.append(row)
        }
        let managersGroup = PrefsGroupBoxView()
        managersGroup.setRows(rows, separatorInset: FileManagerPreferenceRowView.textColumnInset)

        configurePushButton(ui.requestAXButton, label: "请求辅助功能权限", action: #selector(handleRequestAccessibilityPrompt))
        configurePushButton(ui.openAXSettingsButton, label: "打开辅助功能系统设置", action: #selector(handleOpenAccessibilitySettings))
        let axControls = makeTrailingStack([ui.accessibilityStatusBadge, ui.requestAXButton, ui.openAXSettingsButton], spacing: 10)
        axControls.detachesHiddenViews = true
        let axRow = PreferencesSettingRowView(
            symbolName: "accessibility",
            symbolTint: .systemBlue,
            title: "辅助功能",
            subtitle: "用于识别对话框并执行跳转",
            control: axControls
        )

        let openAutomationButton = NSButton(title: "打开系统设置", target: nil, action: nil)
        configurePushButton(openAutomationButton, label: "打开自动化系统设置", action: #selector(handleOpenAutomationSettings))
        let automationRow = PreferencesSettingRowView(
            symbolName: "gearshape.2.fill",
            symbolTint: .systemGray,
            title: "自动化",
            subtitle: "读取 Finder、Bloom、QSpace 当前打开的文件夹",
            control: openAutomationButton
        )

        let permissionsGroup = PrefsGroupBoxView()
        permissionsGroup.setRows([axRow, automationRow])

        let footnote = PrefsStyle.makeFootnote("FOS 仅读取已在运行的文件管理器，绝不会自动启动它们。")

        layoutFormPane(container, blocks: [
            (PrefsStyle.makeSectionHeader("数据源"), PrefsStyle.paneTopInset, headerInset),
            (managersGroup, PrefsStyle.headerToGroupSpacing, groupInset),
            (PrefsStyle.makeSectionHeader("权限"), PrefsStyle.sectionSpacing, headerInset),
            (permissionsGroup, PrefsStyle.headerToGroupSpacing, groupInset),
            (footnote, 8, headerInset)
        ])
        return container
    }

    // MARK: Tab 3 — Favorites

    private static let favoritesVisibleRows: CGFloat = 5
    private static let favoritesListPadding: CGFloat = 6
    private static let favoritesBarHeight: CGFloat = 32

    private func buildFavoritesTabView(ui: WindowUI) -> NSView {
        let container = NSView()

        let listGroup = PrefsGroupBoxView()
        let surface = listGroup.contentView

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("FOSFavoriteColumn"))
        column.resizingMask = .autoresizingMask
        ui.favoritesTableView.addTableColumn(column)
        ui.favoritesTableView.style = .plain
        ui.favoritesTableView.headerView = nil
        ui.favoritesTableView.rowHeight = FavoriteFolderRowView.rowHeight
        ui.favoritesTableView.intercellSpacing = .zero
        ui.favoritesTableView.backgroundColor = .clear
        ui.favoritesTableView.gridStyleMask = []
        ui.favoritesTableView.selectionHighlightStyle = .regular
        ui.favoritesTableView.allowsMultipleSelection = false
        ui.favoritesTableView.allowsEmptySelection = true
        ui.favoritesTableView.focusRingType = .none
        ui.favoritesTableView.delegate = self
        ui.favoritesTableView.dataSource = self
        ui.favoritesTableView.target = self
        ui.favoritesTableView.doubleAction = #selector(handleFavoriteDoubleClicked)
        ui.favoritesTableView.setAccessibilityLabel("常用收藏夹列表")

        ui.favoritesScrollView.documentView = ui.favoritesTableView
        ui.favoritesScrollView.drawsBackground = false
        ui.favoritesScrollView.borderType = .noBorder
        ui.favoritesScrollView.hasVerticalScroller = true
        ui.favoritesScrollView.autohidesScrollers = true
        ui.favoritesScrollView.automaticallyAdjustsContentInsets = false
        ui.favoritesScrollView.contentInsets = NSEdgeInsets(
            top: Self.favoritesListPadding, left: 0, bottom: Self.favoritesListPadding, right: 0
        )
        ui.favoritesScrollView.translatesAutoresizingMaskIntoConstraints = false

        configureFavoritesEmptyState(in: ui)

        let barSeparator = PrefsSeparatorView()

        configureSegmentedControl(
            ui.favoritesAddRemoveControl,
            symbols: [("plus", "添加常用文件夹"), ("minus", "移除选中的收藏夹")],
            action: #selector(handleAddRemoveSegment(_:))
        )
        configureSegmentedControl(
            ui.favoritesReorderControl,
            symbols: [("chevron.up", "上移选中的收藏夹"), ("chevron.down", "下移选中的收藏夹")],
            action: #selector(handleReorderSegment(_:))
        )

        ui.favoritesCountLabel.font = PrefsStyle.subtitleFont
        ui.favoritesCountLabel.textColor = .tertiaryLabelColor
        ui.favoritesCountLabel.translatesAutoresizingMaskIntoConstraints = false

        surface.addSubview(ui.favoritesScrollView)
        surface.addSubview(ui.favoritesEmptyStateView)
        surface.addSubview(barSeparator)
        surface.addSubview(ui.favoritesAddRemoveControl)
        surface.addSubview(ui.favoritesReorderControl)
        surface.addSubview(ui.favoritesCountLabel)

        let listHeight = Self.favoritesVisibleRows * FavoriteFolderRowView.rowHeight + Self.favoritesListPadding * 2
        NSLayoutConstraint.activate([
            ui.favoritesScrollView.topAnchor.constraint(equalTo: surface.topAnchor),
            ui.favoritesScrollView.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            ui.favoritesScrollView.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            ui.favoritesScrollView.heightAnchor.constraint(equalToConstant: listHeight),

            ui.favoritesEmptyStateView.topAnchor.constraint(equalTo: ui.favoritesScrollView.topAnchor),
            ui.favoritesEmptyStateView.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            ui.favoritesEmptyStateView.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            ui.favoritesEmptyStateView.bottomAnchor.constraint(equalTo: ui.favoritesScrollView.bottomAnchor),

            barSeparator.topAnchor.constraint(equalTo: ui.favoritesScrollView.bottomAnchor),
            barSeparator.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            barSeparator.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            barSeparator.heightAnchor.constraint(equalToConstant: 1),

            ui.favoritesAddRemoveControl.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 8),
            ui.favoritesAddRemoveControl.centerYAnchor.constraint(equalTo: barSeparator.bottomAnchor, constant: Self.favoritesBarHeight / 2),

            ui.favoritesReorderControl.leadingAnchor.constraint(equalTo: ui.favoritesAddRemoveControl.trailingAnchor, constant: 8),
            ui.favoritesReorderControl.centerYAnchor.constraint(equalTo: ui.favoritesAddRemoveControl.centerYAnchor),

            ui.favoritesCountLabel.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -PrefsStyle.rowTrailingInset),
            ui.favoritesCountLabel.centerYAnchor.constraint(equalTo: ui.favoritesAddRemoveControl.centerYAnchor),

            surface.bottomAnchor.constraint(equalTo: barSeparator.bottomAnchor, constant: Self.favoritesBarHeight)
        ])

        let footnote = PrefsStyle.makeFootnote("收藏的文件夹会固定显示在悬浮筛选栏中，即使没有在文件管理器中打开也能一键直达。")

        layoutFormPane(container, blocks: [
            (listGroup, PrefsStyle.paneTopInset, groupInset),
            (footnote, 8, headerInset)
        ])
        return container
    }

    private func configureFavoritesEmptyState(in ui: WindowUI) {
        ui.favoritesEmptyStateView.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 26, weight: .light))
        iconView.contentTintColor = .tertiaryLabelColor
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = PrefsStyle.makeLabel("还没有常用收藏夹", font: NSFont.systemFont(ofSize: 13, weight: .medium), color: .secondaryLabelColor)
        titleLabel.alignment = .center
        let subtitleLabel = PrefsStyle.makeLabel("点按下方的 + 添加文件夹", font: PrefsStyle.subtitleFont, color: .tertiaryLabelColor)
        subtitleLabel.alignment = .center

        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.setCustomSpacing(8, after: iconView)
        stack.translatesAutoresizingMaskIntoConstraints = false

        ui.favoritesEmptyStateView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: ui.favoritesEmptyStateView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: ui.favoritesEmptyStateView.centerYAnchor)
        ])
    }

    // MARK: Tab 4 — About

    private func buildAboutTabView() -> NSView {
        let container = NSView()

        let iconHaloView = AboutIconHaloView(iconSize: 96)

        let titleLabel = PrefsStyle.makeLabel("FOS", font: NSFont.systemFont(ofSize: 22, weight: .bold))
        titleLabel.alignment = .center
        let subtitleLabel = PrefsStyle.makeLabel("Fast Open Save", font: NSFont.systemFont(ofSize: 13), color: .secondaryLabelColor)
        subtitleLabel.alignment = .center

        let mainBundle = Bundle.main
        let shortVersion = (mainBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.1.3"
        let buildNumber = (mainBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "5"
        let bundleID = mainBundle.bundleIdentifier ?? "net.lesir.fos"

        let versionBadge = PrefsStatusBadgeView(text: "版本 \(shortVersion) (\(buildNumber))", tone: .neutral)
        versionBadge.hidesIndicator = true

        let infoGroup = PrefsGroupBoxView()
        infoGroup.setRows([
            makeAboutInfoRow(key: "应用标识符", value: bundleID, monospaced: true),
            makeAboutInfoRow(key: "架构", value: "Apple 芯片（arm64）"),
            makeAboutInfoRow(key: "系统要求", value: "macOS 14 或更高版本"),
            makeAboutInfoRow(key: "技术", value: "Swift · AppKit")
        ], separatorInset: PrefsStyle.rowLeadingInset + 2)

        let taglineLabel = NSTextField(wrappingLabelWithString: "为打开与存储对话框带来极速的文件夹跳转。\n原生支持 Finder、Bloom 与 QSpace。")
        taglineLabel.font = PrefsStyle.footnoteFont
        taglineLabel.textColor = .tertiaryLabelColor
        taglineLabel.alignment = .center
        taglineLabel.translatesAutoresizingMaskIntoConstraints = false

        let centered: [NSView] = [iconHaloView, titleLabel, subtitleLabel, versionBadge]
        for view in centered + [infoGroup, taglineLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }

        let infoInset: CGFloat = 56
        let bottom = taglineLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -PrefsStyle.paneBottomInset)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconHaloView.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
            iconHaloView.centerXAnchor.constraint(equalTo: container.centerXAnchor),

            titleLabel.topAnchor.constraint(equalTo: iconHaloView.bottomAnchor, constant: 14),
            titleLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            subtitleLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),

            versionBadge.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 10),
            versionBadge.centerXAnchor.constraint(equalTo: container.centerXAnchor),

            infoGroup.topAnchor.constraint(equalTo: versionBadge.bottomAnchor, constant: 22),
            infoGroup.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: infoInset),
            infoGroup.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -infoInset),

            taglineLabel.topAnchor.constraint(equalTo: infoGroup.bottomAnchor, constant: 14),
            taglineLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: infoInset),
            taglineLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -infoInset),
            bottom
        ])
        return container
    }

    // MARK: - Layout Builders

    private func makeAboutInfoRow(key: String, value: String, monospaced: Bool = false) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let keyLabel = PrefsStyle.makeLabel(key, font: NSFont.systemFont(ofSize: 12), color: .secondaryLabelColor)
        let valueLabel = PrefsStyle.makeLabel(
            value,
            font: monospaced ? NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular) : NSFont.systemFont(ofSize: 12),
            color: .labelColor
        )
        valueLabel.alignment = .right
        valueLabel.isSelectable = true
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        row.addSubview(keyLabel)
        row.addSubview(valueLabel)
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel("\(key)：\(value)")

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 30),
            keyLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: PrefsStyle.rowLeadingInset + 2),
            keyLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: keyLabel.trailingAnchor, constant: 12),
            valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -PrefsStyle.rowTrailingInset),
            valueLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    private func configureSwitch(_ toggle: NSSwitch, label: String, action: Selector) {
        toggle.controlSize = .small
        toggle.target = self
        toggle.action = action
        toggle.setAccessibilityLabel(label)
        toggle.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configurePushButton(_ button: NSButton, label: String, action: Selector) {
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        button.target = self
        button.action = action
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureValueLabel(_ label: NSTextField, width: CGFloat) {
        label.font = PrefsStyle.valueFont
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func configureSegmentedControl(
        _ control: NSSegmentedControl,
        symbols: [(name: String, label: String)],
        action: Selector
    ) {
        control.segmentCount = symbols.count
        control.trackingMode = .momentary
        control.segmentStyle = .separated
        control.controlSize = .small
        control.target = self
        control.action = action
        control.translatesAutoresizingMaskIntoConstraints = false
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        for (index, symbol) in symbols.enumerated() {
            control.setImage(
                NSImage(systemSymbolName: symbol.name, accessibilityDescription: symbol.label)?.withSymbolConfiguration(config),
                forSegment: index
            )
            control.setWidth(26, forSegment: index)
            control.setToolTip(symbol.label, forSegment: index)
        }
        control.setAccessibilityLabel(symbols.map(\.label).joined(separator: "，"))
    }

    private func makeTrailingStack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        stack.setHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.defaultLow, for: .vertical)
        return stack
    }

    private func pin(_ child: NSView, to parent: NSView) {
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }

    // MARK: - Settings Sync

    private func observeSettings() {
        removeSettingsObserver()
        settingsObserver = notificationCenter.addObserver(
            forName: .fosSettingsDidChange,
            object: settings,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncAllControlsFromSettings()
            }
        }
    }

    private func removeSettingsObserver() {
        if let settingsObserver {
            notificationCenter.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
    }

    public func syncAllControlsFromSettings() {
        guard let ui else { return }
        for tab in ui.tabViews.keys {
            syncControls(for: tab, in: ui)
        }
    }

    private func syncControls(for tab: PreferencesTab, in ui: WindowUI) {
        switch tab {
        case .general:
            ui.isEnabledSwitch.state = settings.isEnabled ? .on : .off
            ui.launchAtLoginSwitch.state = settings.launchAtLogin ? .on : .off
            updateLaunchAtLoginStatusBadge(in: ui)

            let hotkey = settings.activationHotkey
            ui.hotkeyEnabledSwitch.state = hotkey.isEnabled ? .on : .off
            ui.hotkeyRecorderButton.hotkey = hotkey
            ui.hotkeyRecorderButton.isEnabled = true
            ui.resetHotkeyButton.isHidden = (hotkey.keyCode == ActivationHotkey.default.keyCode
                && hotkey.modifierFlagsRawValue == ActivationHotkey.default.modifierFlagsRawValue)

            switch settings.barWidthMode {
            case .matchDialog: ui.barWidthModePopUp.selectItem(at: 0)
            case .compact: ui.barWidthModePopUp.selectItem(at: 1)
            case .wide: ui.barWidthModePopUp.selectItem(at: 2)
            }

            let offset = settings.barVerticalOffset
            ui.verticalOffsetSlider.doubleValue = Double(offset)
            ui.verticalOffsetValueLabel.stringValue = "\(Int(offset.rounded())) pt"
            ui.verticalOffsetSlider.setAccessibilityValue("\(Int(offset.rounded())) pt")

            let maxRows = settings.maxVisibleRows
            ui.maxRowsStepper.integerValue = maxRows
            ui.maxRowsValueLabel.stringValue = "\(maxRows) 行"
            ui.maxRowsStepper.setAccessibilityValue("\(maxRows) 行")

            ui.showFavoritesSwitch.state = settings.showFavorites ? .on : .off

        case .fileManagers:
            updateProviderRowsUI(in: ui)
            updateAccessibilityStatusUI(in: ui)

        case .favorites:
            reloadFavoritesTable(selectingRow: ui.favoritesTableView.selectedRow, in: ui)

        case .about:
            break
        }
    }

    /// The switch already states on/off; the badge only appears when macOS needs the user's attention.
    private func updateLaunchAtLoginStatusBadge(in ui: WindowUI) {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            ui.launchAtLoginStatusBadge.isHidden = true
            return
        }

        switch SMAppService.mainApp.status {
        case .requiresApproval:
            ui.launchAtLoginStatusBadge.update(text: "需在系统设置中允许", tone: .warning)
            ui.launchAtLoginStatusBadge.isHidden = false
        case .enabled where !settings.launchAtLogin:
            ui.launchAtLoginStatusBadge.update(text: "系统中仍已开启", tone: .neutral)
            ui.launchAtLoginStatusBadge.isHidden = false
        case .notRegistered where settings.launchAtLogin, .notFound where settings.launchAtLogin:
            ui.launchAtLoginStatusBadge.update(text: "未生效", tone: .warning)
            ui.launchAtLoginStatusBadge.isHidden = false
        default:
            ui.launchAtLoginStatusBadge.isHidden = true
        }
    }

    private func updateAccessibilityStatusUI(in ui: WindowUI) {
        if isAccessibilityTrusted {
            ui.accessibilityStatusBadge.update(text: "已授权", tone: .success)
            ui.requestAXButton.isHidden = true
            ui.openAXSettingsButton.isHidden = false
        } else {
            ui.accessibilityStatusBadge.update(text: "未授权", tone: .warning)
            ui.requestAXButton.isHidden = false
            ui.openAXSettingsButton.isHidden = true
        }
    }

    private func updateProviderRowsUI(in ui: WindowUI) {
        let statusByKind = Dictionary(uniqueKeysWithValues: providerStatuses.map { ($0.kind, $0) })
        let enabledSet = settings.enabledFileManagers

        for kind in FileManagerKind.fileManagerApps {
            guard let row = ui.fileManagerRows[kind] else { continue }
            if let summary = statusByKind[kind] {
                row.update(status: ProviderStatusSummary(
                    kind: summary.kind,
                    isInstalled: summary.isInstalled,
                    isRunning: summary.isRunning,
                    isEnabled: enabledSet.contains(kind),
                    openFolderCount: summary.openFolderCount
                ))
            } else {
                let installed = kind.bundleIdentifiers.contains {
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
                }
                let running = kind.bundleIdentifiers.contains {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
                }
                row.update(status: ProviderStatusSummary(
                    kind: kind,
                    isInstalled: installed,
                    isRunning: running,
                    isEnabled: enabledSet.contains(kind),
                    openFolderCount: 0
                ))
            }
        }
    }

    private func reloadFavoritesTable(selectingPath: String, in ui: WindowUI) {
        ui.favoritesTableView.reloadData()
        if let idx = settings.favoritePaths.firstIndex(of: selectingPath) {
            ui.favoritesTableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            ui.favoritesTableView.scrollRowToVisible(idx)
        }
        updateFavoritesEmptyState(in: ui)
        updateFavoritesToolbarButtons(in: ui)
    }

    private func reloadFavoritesTable(selectingRow: Int, in ui: WindowUI) {
        ui.favoritesTableView.reloadData()
        let count = settings.favoritePaths.count
        if count > 0, selectingRow >= 0, selectingRow < count {
            ui.favoritesTableView.selectRowIndexes(IndexSet(integer: selectingRow), byExtendingSelection: false)
        }
        updateFavoritesEmptyState(in: ui)
        updateFavoritesToolbarButtons(in: ui)
    }

    private func updateFavoritesEmptyState(in ui: WindowUI) {
        let isEmpty = settings.favoritePaths.isEmpty
        ui.favoritesEmptyStateView.isHidden = !isEmpty
        ui.favoritesScrollView.isHidden = isEmpty
    }

    private func updateFavoritesToolbarButtons(in ui: WindowUI) {
        let count = settings.favoritePaths.count
        let selectedRow = ui.favoritesTableView.selectedRow
        let hasSelection = selectedRow >= 0 && selectedRow < count

        ui.favoritesAddRemoveControl.setEnabled(true, forSegment: AddRemoveSegment.add.rawValue)
        ui.favoritesAddRemoveControl.setEnabled(hasSelection, forSegment: AddRemoveSegment.remove.rawValue)
        ui.favoritesReorderControl.setEnabled(hasSelection && selectedRow > 0, forSegment: ReorderSegment.up.rawValue)
        ui.favoritesReorderControl.setEnabled(hasSelection && selectedRow < count - 1, forSegment: ReorderSegment.down.rawValue)
        ui.favoritesCountLabel.stringValue = count == 0 ? "" : "\(count) 个文件夹"

        ui.favoritesTableView.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? FavoriteFolderRowView)?.selectionDidChange()
        }
    }

    private func removeFavoritePath(_ path: String) {
        var paths = settings.favoritePaths
        guard let index = paths.firstIndex(of: path) else { return }
        paths.remove(at: index)
        settings.favoritePaths = paths
        if let ui, ui.tabViews[.favorites] != nil {
            reloadFavoritesTable(selectingRow: min(index, paths.count - 1), in: ui)
        }
    }

    // MARK: - Actions

    @objc private func handleToolbarItemSelected(_ sender: NSToolbarItem) {
        guard let tab = PreferencesTab.from(toolbarItemIdentifier: sender.itemIdentifier) else {
            return
        }
        selectTab(tab, animated: true)
    }

    @objc private func handleIsEnabledChanged() {
        guard let ui else { return }
        settings.isEnabled = (ui.isEnabledSwitch.state == .on)
    }

    @objc private func handleLaunchAtLoginChanged() {
        guard let ui else { return }
        settings.launchAtLogin = (ui.launchAtLoginSwitch.state == .on)
        updateLaunchAtLoginStatusBadge(in: ui)
    }

    @objc private func handleHotkeyEnabledChanged() {
        guard let ui else { return }
        let current = settings.activationHotkey
        settings.activationHotkey = ActivationHotkey(
            keyCode: current.keyCode,
            modifierFlagsRawValue: current.modifierFlagsRawValue,
            isEnabled: ui.hotkeyEnabledSwitch.state == .on
        )
    }

    @objc private func handleResetHotkey() {
        ui?.hotkeyRecorderButton.stopRecording()
        let current = settings.activationHotkey
        settings.activationHotkey = ActivationHotkey(
            keyCode: ActivationHotkey.default.keyCode,
            modifierFlagsRawValue: ActivationHotkey.default.modifierFlagsRawValue,
            isEnabled: current.isEnabled
        )
    }

    @objc private func handleBarWidthModeChanged() {
        guard let ui else { return }
        switch ui.barWidthModePopUp.indexOfSelectedItem {
        case 1: settings.barWidthMode = .compact
        case 2: settings.barWidthMode = .wide
        default: settings.barWidthMode = .matchDialog
        }
    }

    @objc private func handleVerticalOffsetChanged() {
        guard let ui else { return }
        let rounded = CGFloat(ui.verticalOffsetSlider.doubleValue.rounded())
        ui.verticalOffsetValueLabel.stringValue = "\(Int(rounded)) pt"
        ui.verticalOffsetSlider.setAccessibilityValue("\(Int(rounded)) pt")
        settings.barVerticalOffset = rounded
    }

    @objc private func handleMaxVisibleRowsChanged() {
        guard let ui else { return }
        let value = ui.maxRowsStepper.integerValue
        ui.maxRowsValueLabel.stringValue = "\(value) 行"
        ui.maxRowsStepper.setAccessibilityValue("\(value) 行")
        settings.maxVisibleRows = value
    }

    @objc private func handleShowFavoritesChanged() {
        guard let ui else { return }
        settings.showFavorites = (ui.showFavoritesSwitch.state == .on)
    }

    @objc private func handleResetAllDefaults() {
        ui?.hotkeyRecorderButton.stopRecording()
        settings.resetToDefaults()
    }

    @objc private func handleRequestAccessibilityPrompt() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        updateAccessibilityStatus(isTrusted: trusted)
    }

    @objc private func handleOpenAccessibilitySettings() {
        FOSTheme.openAccessibilitySettings()
    }

    @objc private func handleOpenAutomationSettings() {
        FOSTheme.openAutomationSettings()
    }

    @objc private func handleAddRemoveSegment(_ sender: NSSegmentedControl) {
        switch AddRemoveSegment(rawValue: sender.selectedSegment) {
        case .add: handleAddFavoriteClicked()
        case .remove: removeSelectedFavorite()
        case nil: break
        }
    }

    @objc private func handleReorderSegment(_ sender: NSSegmentedControl) {
        switch ReorderSegment(rawValue: sender.selectedSegment) {
        case .up: moveSelectedFavoriteUp()
        case .down: moveSelectedFavoriteDown()
        case nil: break
        }
    }

    private func handleAddFavoriteClicked() {
        TestDialogHelper.shared.presentFolderPicker(sheetWindow: super.window) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            var paths = self.settings.favoritePaths
            var lastAdded: String?
            for url in urls {
                let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
                if !paths.contains(normalized) {
                    paths.append(normalized)
                    lastAdded = normalized
                }
            }
            self.settings.favoritePaths = paths
            if let lastAdded, let ui = self.ui, ui.tabViews[.favorites] != nil {
                self.reloadFavoritesTable(selectingPath: lastAdded, in: ui)
            }
        }
    }

    @objc private func handleFavoriteDoubleClicked() {
        guard let ui else { return }
        let row = ui.favoritesTableView.clickedRow
        let paths = settings.favoritePaths
        guard row >= 0, row < paths.count else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: paths[row])
    }
}

// MARK: - NSToolbarDelegate

extension PreferencesWindowController: NSToolbarDelegate {
    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.toolbarItemIdentifier)
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.toolbarItemIdentifier)
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.toolbarItemIdentifier)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = PreferencesTab.from(toolbarItemIdentifier: itemIdentifier) else {
            return nil
        }

        // Plain image + label item: no custom view, no border — the system draws the selection.
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = tab.title
        item.paletteLabel = tab.title
        item.toolTip = tab.title
        item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)
        item.isBordered = false
        item.target = self
        item.action = #selector(handleToolbarItemSelected(_:))
        return item
    }
}

// MARK: - Favorites Table DataSource & Delegate

extension PreferencesWindowController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        settings.favoritePaths.count
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        PrefsInsetTableRowView()
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let paths = settings.favoritePaths
        guard row >= 0, row < paths.count else { return nil }
        let path = paths[row]

        let cell: FavoriteFolderRowView
        if let reused = tableView.makeView(withIdentifier: FavoriteFolderRowView.reuseIdentifier, owner: self) as? FavoriteFolderRowView {
            cell = reused
        } else {
            cell = FavoriteFolderRowView()
        }

        cell.configure(path: path, isLastRow: row == paths.count - 1)
        cell.onRevealInFinder = {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        }
        cell.onRemove = { [weak self] in
            self?.removeFavoritePath(path)
        }
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        if let ui {
            updateFavoritesToolbarButtons(in: ui)
        }
    }
}
