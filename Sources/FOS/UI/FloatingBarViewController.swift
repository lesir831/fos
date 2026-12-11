import AppKit
import Foundation
import QuartzCore

// MARK: - Floating Bar View Controller

/// Ultra-lean pure-AppKit coordinator composing FOS's floating quick-jump bar:
///
/// `FOSFloatingSurfaceView` (`NSVisualEffectView(.popover)` vibrancy, ZERO `NSGlassEffectView`)
/// -> `FloatingBarHeaderView` (52pt) -> `FloatingBarFilterStripView` (32pt) -> `CALayer` hairline
/// -> collapsible slim `FOSInlineNoticeView` (permission, 30pt)
/// -> `QuickJumpListView` (pooled manual-layout rows, ZERO `NSTableView`/`NSScrollView`) / calm empty state
/// -> `CALayer` hairline -> persistent `34pt` `FloatingBarFooterView` (dialog context, hints, in-place toasts).
///
/// Uses 100% manual frame layout (zero Auto Layout constraints) and pure-CoreGraphics vector glyphs
/// (zero SF Symbols / CoreSVG / CoreGlyphs) so resident daemon footprint stays strictly within 10–20 MB.
@MainActor
public final class FloatingBarViewController: NSViewController {
    // MARK: Callbacks

    public var onQueryChanged: ((String) -> Void)?
    public var onSelectSourceFilter: ((SourceFilter) -> Void)?
    public var onEntryActivated: ((FolderEntry) -> Void)?
    public var onSelectionChanged: ((Int) -> Void)?
    public var onRefreshRequested: (() -> Void)?
    public var onToggleFavorite: ((URL) -> Void)?
    public var onPreferencesRequested: (() -> Void)?
    public var onClearQueryRequested: (() -> Void)?
    public var onOpenAccessibilitySettings: (() -> Void)?
    public var onPreferredHeightChanged: (() -> Void)?

    // MARK: State

    public private(set) var displayedEntries: [ScoredFolderEntry] = []
    public private(set) var favoritePaths: Set<String> = []
    public private(set) var activeSourceFilter: SourceFilter = .all
    public private(set) var isLoading: Bool = false
    public private(set) var isPermissionBannerVisible: Bool = false
    public private(set) var statusMessage: String?
    public private(set) var statusIsError: Bool = false
    public private(set) var maxVisibleRows: Int = 8

    private var currentQueryText: String = ""

    // MARK: Exposed Views & Subcomponents

    public var searchField: NSTextField { headerView.searchField }
    public var resultsListView: QuickJumpListView { listView }

    let surfaceView = FOSFloatingSurfaceView(
        cornerRadius: FOSTheme.Metrics.panelCornerRadius,
        preferLiquidGlass: false
    )
    let headerView = FloatingBarHeaderView()
    let filterStripView = FloatingBarFilterStripView()
    let footerView = FloatingBarFooterView()
    let permissionNoticeView = FOSInlineNoticeView(
        symbolName: "lock.shield.fill",
        message: "未授予辅助功能权限，跳转可能无法完成",
        actionTitle: "授权"
    )

    private let chromeDividerLayer = CALayer()
    private let noticeDividerLayer = CALayer()
    private let footerDividerLayer = CALayer()
    private let permissionBannerContainer = NSView()

    private let listView = QuickJumpListView()

    let emptyStateView = NSView()
    private let emptyIconView = LayerIconView()
    let emptyTitleLabel = NSTextField(labelWithString: "")
    let emptyActionButton = FOSHoverPillButton(
        style: .textLink(.controlAccentColor),
        tracksOutsideKeyWindow: true
    )

    private static let dividerThickness: CGFloat = 0.5

    // MARK: Lifecycle

    public override func loadView() {
        surfaceView.frame = NSRect(x: 0, y: 0, width: 600, height: 280)
        self.view = surfaceView
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        bindChildCallbacks()
        surfaceView.onEffectiveAppearanceChanged = { [weak self] in
            self?.applyDynamicColors()
        }
        surfaceView.onLayout = { [weak self] in
            self?.layoutSubviews()
        }
        applyDynamicColors()
        layoutSubviews()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        layoutSubviews()
    }

    // MARK: Public API

    public func setMaxVisibleRows(_ rows: Int) {
        let clamped = max(1, min(rows, QuickJumpListView.maxPoolCapacity))
        guard clamped != maxVisibleRows else { return }
        maxVisibleRows = clamped
        listView.setMaxVisibleRows(clamped)
    }

    public func setQueryText(_ query: String) {
        currentQueryText = query
        headerView.setQueryText(query)
        updateEmptyStateCopy()
    }

    public func focusSearchField() {
        headerView.focusSearchField()
    }

    public func updateDialogContext(_ dialog: OpenSaveDialogInfo?) {
        footerView.updateDialogContext(dialog)
    }

    public func updateEntries(
        displayed: [ScoredFolderEntry],
        allEntries: [ScoredFolderEntry],
        selectedIndex: Int
    ) {
        displayedEntries = displayed

        filterStripView.updateCounts(from: allEntries, favoritePaths: favoritePaths)

        let isEmpty = displayed.isEmpty
        listView.isHidden = isEmpty
        emptyStateView.isHidden = !isEmpty
        footerView.setHasEntries(!isEmpty)

        listView.update(
            entries: displayed,
            favoritePaths: favoritePaths,
            selectedRow: selectedIndex,
            maxVisibleRows: maxVisibleRows
        )

        if isEmpty {
            updateEmptyStateCopy()
            layoutEmptyStateSubviews()
        }
    }

    public func setSelectedRow(_ index: Int, scrollToVisible: Bool) {
        listView.setSelectedRow(index, scrollToVisible: scrollToVisible)
    }

    func setHoveredRowForTesting(_ row: Int) {
        listView.setHoveredRow(row, animated: false)
    }

    public func updateFavoritePaths(_ paths: Set<String>, allEntries: [ScoredFolderEntry]? = nil) {
        let preservedRow = listView.selectedRow
        favoritePaths = paths
        if let allEntries {
            filterStripView.updateCounts(from: allEntries, favoritePaths: favoritePaths)
        }
        listView.update(
            entries: displayedEntries,
            favoritePaths: favoritePaths,
            selectedRow: preservedRow,
            maxVisibleRows: maxVisibleRows
        )
    }

    public func setActiveSourceFilter(_ filter: SourceFilter) {
        activeSourceFilter = filter
        filterStripView.setActiveFilter(filter)
        updateEmptyStateCopy()
    }

    public func setLoading(_ loading: Bool) {
        isLoading = loading
        headerView.setLoading(loading)
    }

    public func setPermissionBannerVisible(_ visible: Bool) {
        guard isPermissionBannerVisible != visible else { return }
        isPermissionBannerVisible = visible
        permissionBannerContainer.isHidden = !visible
        noticeDividerLayer.isHidden = !visible
        layoutSubviews()
        onPreferredHeightChanged?()
    }

    public func setStatusMessage(_ message: String?, isError: Bool) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMessage = (trimmed?.isEmpty == false) ? trimmed : nil

        let wasVisible = statusMessage != nil
        statusMessage = resolvedMessage
        statusIsError = resolvedMessage != nil ? isError : false

        footerView.setStatusMessage(resolvedMessage, isError: statusIsError)

        // Toasts cross-fade inside the persistent footer (statusToastHeight == 0): zero height jitter.
        if FOSTheme.statusToastHeight > 0, wasVisible != (resolvedMessage != nil) {
            onPreferredHeightChanged?()
        }
    }

    /// Calculates the exact preferred bar height for the current entries, chrome, notice, and footer.
    public func preferredBarHeight(maxVisibleRows: Int) -> CGFloat {
        var total: CGFloat =
            FOSTheme.searchHeaderHeight +
            FOSTheme.filterStripHeight +
            Self.dividerThickness

        if isPermissionBannerVisible {
            total += FOSTheme.permissionBannerHeight
        }

        if displayedEntries.isEmpty {
            total += FOSTheme.emptyStateHeight
        } else {
            let visibleCount = min(displayedEntries.count, max(1, maxVisibleRows))
            let rowsHeight = CGFloat(visibleCount) * (FOSTheme.rowHeight + FOSTheme.rowVerticalSpacing)
            total += rowsHeight + (FOSTheme.listVerticalPadding * 2)
        }

        total += Self.dividerThickness + FOSTheme.footerBarHeight

        if statusMessage != nil {
            total += FOSTheme.statusToastHeight
        }

        return total
    }

    // MARK: Manual Layout

    public func layoutSubviews() {
        let w = surfaceView.bounds.width
        let h = surfaceView.bounds.height
        guard w > 0, h > 0 else { return }

        let dividerH = Self.dividerThickness
        let headerH = FOSTheme.searchHeaderHeight
        let filterH = FOSTheme.filterStripHeight
        let permH = isPermissionBannerVisible ? FOSTheme.permissionBannerHeight : 0
        let footerH = FOSTheme.footerBarHeight

        // Bottom-up AppKit coordinates inside surfaceView:
        footerView.frame = NSRect(x: 0, y: 0, width: w, height: footerH)
        footerView.layout()

        let footerDividerY = footerH
        let headerY = h - headerH
        let filterY = headerY - filterH
        let chromeDividerY = filterY - dividerH
        let permY = chromeDividerY - permH

        headerView.frame = NSRect(x: 0, y: headerY, width: w, height: headerH)
        headerView.layout()

        filterStripView.frame = NSRect(x: 0, y: filterY, width: w, height: filterH)
        filterStripView.layout()

        permissionBannerContainer.frame = NSRect(x: 0, y: permY, width: w, height: permH)
        if isPermissionBannerVisible {
            permissionNoticeView.frame = NSRect(x: 0, y: dividerH, width: w, height: max(0, permH - dividerH))
            permissionNoticeView.layout()
        }

        let contentBottomY = footerDividerY + dividerH
        let contentHeight = max(0, permY - contentBottomY)
        let contentFrame = NSRect(x: 0, y: contentBottomY, width: w, height: contentHeight)
        listView.frame = contentFrame
        listView.layout()

        emptyStateView.frame = contentFrame
        layoutEmptyStateSubviews()

        let inset = FOSTheme.Metrics.floatingContentInset
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chromeDividerLayer.frame = CGRect(x: 0, y: chromeDividerY, width: w, height: dividerH)
        noticeDividerLayer.frame = CGRect(x: inset, y: permY, width: max(0, w - inset * 2), height: dividerH)
        footerDividerLayer.frame = CGRect(x: 0, y: footerDividerY, width: w, height: dividerH)
        CATransaction.commit()
    }

    private func layoutEmptyStateSubviews() {
        let w = emptyStateView.bounds.width
        let h = emptyStateView.bounds.height
        guard w > 0, h > 0 else { return }

        let iconSide: CGFloat = 26
        let titleSize = emptyTitleLabel.intrinsicContentSize
        let titleW = min(max(0, w - 40), ceil(titleSize.width))
        let titleH = max(17, ceil(titleSize.height))
        let btnW = min(max(0, w - 40), ceil(emptyActionButton.intrinsicContentSize.width))
        let btnH: CGFloat = 22

        let gapIconToTitle: CGFloat = 8
        let gapTitleToBtn: CGFloat = 4
        let totalH = iconSide + gapIconToTitle + titleH + gapTitleToBtn + btnH
        let bottomY = ((h - totalH) / 2.0 - 1.0).rounded()

        // Bottom-up AppKit coordinates: button at bottom, title above it, icon on top.
        emptyActionButton.frame = NSRect(
            x: ((w - btnW) / 2.0).rounded(),
            y: bottomY,
            width: btnW,
            height: btnH
        )
        let titleY = bottomY + btnH + gapTitleToBtn
        emptyTitleLabel.frame = NSRect(
            x: ((w - titleW) / 2.0).rounded(),
            y: titleY,
            width: titleW,
            height: titleH
        )
        let iconY = titleY + titleH + gapIconToTitle
        emptyIconView.frame = NSRect(
            x: ((w - iconSide) / 2.0).rounded(),
            y: iconY,
            width: iconSide,
            height: iconSide
        )
    }

    // MARK: UI Construction

    private func buildUI() {
        permissionBannerContainer.wantsLayer = true
        permissionBannerContainer.layer?.masksToBounds = true
        permissionBannerContainer.isHidden = true
        permissionNoticeView.onAction = { [weak self] in
            self?.onOpenAccessibilitySettings?()
        }
        permissionNoticeView.actionButton.toolTip = "打开 系统设置 › 隐私与安全性 › 辅助功能"
        permissionBannerContainer.addSubview(permissionNoticeView)

        listView.onRowClicked = { [weak self] row in
            guard let self, row >= 0, row < self.displayedEntries.count else { return }
            self.onSelectionChanged?(row)
            self.onEntryActivated?(self.displayedEntries[row].entry)
        }
        listView.onToggleFavorite = { [weak self] url in
            self?.onToggleFavorite?(url)
        }

        buildEmptyStateView()

        surfaceView.addSubview(headerView)
        surfaceView.addSubview(filterStripView)
        surfaceView.addSubview(permissionBannerContainer)
        surfaceView.addSubview(listView)
        surfaceView.addSubview(emptyStateView)
        surfaceView.addSubview(footerView)

        noticeDividerLayer.isHidden = true
        for divider in [chromeDividerLayer, noticeDividerLayer, footerDividerLayer] {
            divider.zPosition = 20
            surfaceView.layer?.addSublayer(divider)
        }
    }

    private func buildEmptyStateView() {
        emptyStateView.wantsLayer = true
        emptyStateView.layer?.masksToBounds = true
        emptyStateView.isHidden = true

        emptyIconView.setAccessibilityElement(false)

        emptyTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        emptyTitleLabel.textColor = .secondaryLabelColor
        emptyTitleLabel.alignment = .center
        emptyTitleLabel.lineBreakMode = .byTruncatingTail

        emptyActionButton.pillCornerRadius = 6
        emptyActionButton.target = self
        emptyActionButton.action = #selector(handleEmptyActionClicked)

        emptyStateView.addSubview(emptyIconView)
        emptyStateView.addSubview(emptyTitleLabel)
        emptyStateView.addSubview(emptyActionButton)

        updateEmptyStateCopy()
    }

    private func bindChildCallbacks() {
        headerView.onQueryChanged = { [weak self] text in
            guard let self else { return }
            self.currentQueryText = text
            self.updateEmptyStateCopy()
            self.onQueryChanged?(text)
        }
        headerView.onClearQuery = { [weak self] in
            self?.onClearQueryRequested?()
        }
        headerView.onRefresh = { [weak self] in
            self?.onRefreshRequested?()
        }
        headerView.onPreferences = { [weak self] in
            self?.onPreferencesRequested?()
        }
        filterStripView.onSelectFilter = { [weak self] filter in
            self?.onSelectSourceFilter?(filter)
        }
    }

    // MARK: Appearance & Visual Helpers

    private func applyDynamicColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let dividerColor = FOSTheme.floatingDividerColor.cgColor
            chromeDividerLayer.backgroundColor = dividerColor
            noticeDividerLayer.backgroundColor = dividerColor
            footerDividerLayer.backgroundColor = dividerColor
        }
        CATransaction.commit()

        headerView.refreshAppearance()
        footerView.refreshAppearance()
        permissionNoticeView.viewDidChangeEffectiveAppearance()
        updateEmptyStateCopy()
        listView.refreshAppearance()
    }

    private func updateEmptyStateCopy() {
        let trimmedQuery = currentQueryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let glyph: FOSVectorGlyph
        if !trimmedQuery.isEmpty {
            glyph = .magnifyingGlass
            emptyTitleLabel.stringValue = "没有匹配「\(trimmedQuery)」的文件夹"
            emptyActionButton.setPillTitle("清除搜索")
        } else if activeSourceFilter != .all {
            glyph = .filterCircle
            emptyTitleLabel.stringValue = "「\(activeSourceFilter.title)」中没有已打开的文件夹"
            emptyActionButton.setPillTitle("显示全部")
        } else {
            glyph = .folderOutline
            emptyTitleLabel.stringValue = "未发现已打开的文件夹"
            emptyActionButton.setPillTitle("添加常用文件夹…")
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            emptyIconView.cgImage = glyph.cgImage(size: 26, tintColor: .tertiaryLabelColor)
        }
        if !emptyStateView.isHidden {
            layoutEmptyStateSubviews()
        }
    }

    // MARK: Actions

    @objc private func handleEmptyActionClicked() {
        if !currentQueryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onClearQueryRequested?()
        } else if activeSourceFilter != .all {
            onSelectSourceFilter?(.all)
        } else {
            onPreferencesRequested?()
        }
    }
}
