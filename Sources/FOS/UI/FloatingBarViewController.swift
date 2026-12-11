import AppKit
import Foundation

// MARK: - Floating Bar View Controller

/// Pure AppKit coordinator composing FOS's quiet floating quick-jump bar (v3):
///
/// `FOSFloatingSurfaceView` (Liquid Glass on macOS 26+, vibrancy on 14–15)
/// -> `FloatingBarHeaderView` (52pt) -> `FloatingBarFilterStripView` (32pt) -> hairline
/// -> collapsible slim `FOSInlineNoticeView` (permission, 30pt)
/// -> `QuickJumpTableView` / calm empty state
/// -> hairline -> persistent `30pt` `FloatingBarFooterView` (dialog context, hints, in-place toasts).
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

    private var hoveredRow: Int = -1
    private var currentQueryText: String = ""

    // MARK: Exposed Views & Subcomponents

    public var searchField: NSTextField { headerView.searchField }
    public var resultsTableView: NSTableView { tableView }
    public var resultsScrollView: NSScrollView { scrollView }

    let surfaceView = FOSFloatingSurfaceView(cornerRadius: FOSTheme.Metrics.panelCornerRadius)
    let headerView = FloatingBarHeaderView()
    let filterStripView = FloatingBarFilterStripView()
    let footerView = FloatingBarFooterView()
    let permissionNoticeView = FOSInlineNoticeView(
        symbolName: "lock.shield.fill",
        message: "未授予辅助功能权限，跳转可能无法完成",
        actionTitle: "授权"
    )

    private let chromeDivider = FOSHairlineDivider(thickness: 0.5) { FOSTheme.floatingDividerColor }
    private let noticeDivider = FOSHairlineDivider(thickness: 0.5) { FOSTheme.floatingDividerColor }
    private let footerDivider = FOSHairlineDivider(thickness: 0.5) { FOSTheme.floatingDividerColor }

    private let permissionBannerContainer = NSView()
    private var permissionBannerHeightConstraint: NSLayoutConstraint?

    private let scrollView = NSScrollView()
    private let tableView = QuickJumpTableView()

    let emptyStateView = NSView()
    private let emptyIconView = NSImageView()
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
        applyDynamicColors()
    }

    // MARK: Public API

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

        tableView.clearHover()
        hoveredRow = -1
        tableView.reloadData()

        let isEmpty = displayed.isEmpty
        scrollView.isHidden = isEmpty
        emptyStateView.isHidden = !isEmpty
        footerView.setHasEntries(!isEmpty)
        updateEmptyStateCopy()

        setSelectedRow(selectedIndex, scrollToVisible: false)
    }

    public func setSelectedRow(_ index: Int, scrollToVisible: Bool) {
        guard !displayedEntries.isEmpty, index >= 0, index < displayedEntries.count else {
            tableView.deselectAll(nil)
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        if scrollToVisible {
            tableView.scrollRowToVisible(index)
        }
        refreshVisibleRowStates()
    }

    func setHoveredRowForTesting(_ row: Int) {
        hoveredRow = row
        refreshVisibleRowStates()
    }

    public func updateFavoritePaths(_ paths: Set<String>, allEntries: [ScoredFolderEntry]? = nil) {
        let preservedRow = tableView.selectedRow
        favoritePaths = paths
        if let allEntries {
            filterStripView.updateCounts(from: allEntries, favoritePaths: favoritePaths)
        }
        tableView.reloadData()
        if preservedRow >= 0, preservedRow < displayedEntries.count {
            tableView.selectRowIndexes(IndexSet(integer: preservedRow), byExtendingSelection: false)
        }
        refreshVisibleRowStates()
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
        permissionBannerHeightConstraint?.constant = visible ? FOSTheme.permissionBannerHeight : 0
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

    // MARK: UI Construction

    private func buildUI() {
        buildPermissionNoticeSlot()
        buildResultsArea()
        buildEmptyStateView()

        surfaceView.addSubview(headerView)
        surfaceView.addSubview(filterStripView)
        surfaceView.addSubview(chromeDivider)
        surfaceView.addSubview(permissionBannerContainer)
        surfaceView.addSubview(scrollView)
        surfaceView.addSubview(emptyStateView)
        surfaceView.addSubview(footerDivider)
        surfaceView.addSubview(footerView)

        let permHeight = permissionBannerContainer.heightAnchor.constraint(equalToConstant: 0)
        permissionBannerHeightConstraint = permHeight

        NSLayoutConstraint.activate([
            // Search header (52pt)
            headerView.topAnchor.constraint(equalTo: surfaceView.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),

            // Quiet source filter strip (32pt), grouped with the search field (no divider between)
            filterStripView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            filterStripView.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            filterStripView.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),

            // Single hairline under the query chrome
            chromeDivider.topAnchor.constraint(equalTo: filterStripView.bottomAnchor),
            chromeDivider.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            chromeDivider.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
            chromeDivider.heightAnchor.constraint(equalToConstant: Self.dividerThickness),

            // Collapsible slim permission notice (0pt or 30pt)
            permissionBannerContainer.topAnchor.constraint(equalTo: chromeDivider.bottomAnchor),
            permissionBannerContainer.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            permissionBannerContainer.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
            permHeight,

            // Results
            scrollView.topAnchor.constraint(equalTo: permissionBannerContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            emptyStateView.topAnchor.constraint(equalTo: permissionBannerContainer.bottomAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footerView.topAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: Self.dividerThickness),

            // Persistent footer (30pt)
            footerView.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            footerView.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
            footerView.bottomAnchor.constraint(equalTo: surfaceView.bottomAnchor)
        ])
    }

    private func buildPermissionNoticeSlot() {
        permissionBannerContainer.wantsLayer = true
        permissionBannerContainer.layer?.masksToBounds = true
        permissionBannerContainer.isHidden = true
        permissionBannerContainer.translatesAutoresizingMaskIntoConstraints = false

        permissionNoticeView.onAction = { [weak self] in
            self?.onOpenAccessibilitySettings?()
        }
        permissionNoticeView.actionButton.toolTip = "打开 系统设置 › 隐私与安全性 › 辅助功能"
        permissionBannerContainer.addSubview(permissionNoticeView)
        permissionBannerContainer.addSubview(noticeDivider)

        // Pin top + fixed height (never the bottom) so collapsing the slot to 0pt is conflict-free.
        let inset = FOSTheme.Metrics.floatingContentInset
        NSLayoutConstraint.activate([
            permissionNoticeView.leadingAnchor.constraint(equalTo: permissionBannerContainer.leadingAnchor),
            permissionNoticeView.trailingAnchor.constraint(equalTo: permissionBannerContainer.trailingAnchor),
            permissionNoticeView.topAnchor.constraint(equalTo: permissionBannerContainer.topAnchor),
            permissionNoticeView.heightAnchor.constraint(equalToConstant: FOSTheme.permissionBannerHeight - Self.dividerThickness),

            noticeDivider.topAnchor.constraint(equalTo: permissionNoticeView.bottomAnchor),
            noticeDivider.leadingAnchor.constraint(equalTo: permissionBannerContainer.leadingAnchor, constant: inset),
            noticeDivider.trailingAnchor.constraint(equalTo: permissionBannerContainer.trailingAnchor, constant: -inset),
            noticeDivider.heightAnchor.constraint(equalToConstant: Self.dividerThickness)
        ])
    }

    private func buildResultsArea() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("FOSFolderColumn"))
        column.resizingMask = .autoresizingMask

        tableView.addTableColumn(column)
        tableView.style = .plain
        tableView.headerView = nil
        tableView.rowHeight = FOSTheme.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: FOSTheme.rowVerticalSpacing)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.delegate = self
        tableView.dataSource = self
        tableView.onHoverRowChanged = { [weak self] row in
            self?.hoveredRow = row
        }
        tableView.onRowClicked = { [weak self] row in
            guard let self, row >= 0, row < self.displayedEntries.count else { return }
            self.onSelectionChanged?(row)
            self.onEntryActivated?(self.displayedEntries[row].entry)
        }

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(
            top: FOSTheme.listVerticalPadding,
            left: 0,
            bottom: FOSTheme.listVerticalPadding,
            right: 0
        )
        scrollView.translatesAutoresizingMaskIntoConstraints = false
    }

    private func buildEmptyStateView() {
        emptyStateView.wantsLayer = true
        emptyStateView.layer?.masksToBounds = true
        emptyStateView.isHidden = true
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false

        emptyIconView.imageScaling = .scaleProportionallyDown
        emptyIconView.setAccessibilityElement(false)
        emptyIconView.translatesAutoresizingMaskIntoConstraints = false

        emptyTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        emptyTitleLabel.textColor = .secondaryLabelColor
        emptyTitleLabel.alignment = .center
        emptyTitleLabel.lineBreakMode = .byTruncatingTail
        emptyTitleLabel.setContentHuggingPriority(.required, for: .vertical)
        emptyTitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        emptyTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        emptyActionButton.pillCornerRadius = 6
        emptyActionButton.target = self
        emptyActionButton.action = #selector(handleEmptyActionClicked)
        emptyActionButton.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let emptyStack = NSStackView(views: [emptyIconView, emptyTitleLabel, emptyActionButton])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 8
        emptyStack.setCustomSpacing(4, after: emptyTitleLabel)
        emptyStack.setHuggingPriority(.required, for: .vertical)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.addSubview(emptyStack)

        NSLayoutConstraint.activate([
            emptyIconView.widthAnchor.constraint(equalToConstant: 26),
            emptyIconView.heightAnchor.constraint(equalToConstant: 26),

            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor, constant: 20),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor, constant: -20),
            emptyStack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor, constant: -1)
        ])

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
        headerView.refreshAppearance()
        footerView.refreshAppearance()
        updateEmptyStateCopy()
        refreshVisibleRowStates()
    }

    private func updateEmptyStateCopy() {
        let trimmedQuery = currentQueryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let symbolName: String
        if !trimmedQuery.isEmpty {
            symbolName = "magnifyingglass"
            emptyTitleLabel.stringValue = "没有匹配「\(trimmedQuery)」的文件夹"
            emptyActionButton.setPillTitle("清除搜索")
        } else if activeSourceFilter != .all {
            symbolName = "line.3.horizontal.decrease.circle"
            emptyTitleLabel.stringValue = "「\(activeSourceFilter.title)」中没有已打开的文件夹"
            emptyActionButton.setPillTitle("显示全部")
        } else {
            symbolName = "folder"
            emptyTitleLabel.stringValue = "未发现已打开的文件夹"
            emptyActionButton.setPillTitle("添加常用文件夹…")
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            emptyIconView.image = FOSTheme.symbolImage(
                symbolName,
                pointSize: 22,
                weight: .light,
                tintColor: .tertiaryLabelColor
            )
        }
    }

    private func refreshVisibleRowStates() {
        let selectedRow = tableView.selectedRow
        tableView.enumerateAvailableRowViews { [weak self] rowView, row in
            guard let self else { return }
            let isSelected = (row == selectedRow)
            let isHovered = (row == self.hoveredRow)
            if let folderRow = rowView as? FolderTableRowView {
                folderRow.isHovered = isHovered
                folderRow.updateCapsuleAppearance(animated: false)
            }
            if let cell = rowView.view(atColumn: 0) as? FolderCellView {
                cell.setRowInteractiveState(isSelected: isSelected, isHovered: isHovered, animated: false)
            }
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

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension FloatingBarViewController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        displayedEntries.count
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        FolderTableRowView()
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < displayedEntries.count else { return nil }
        let scored = displayedEntries[row]

        let cell: FolderCellView
        if let reused = tableView.makeView(withIdentifier: FolderCellView.reuseIdentifier, owner: self) as? FolderCellView {
            cell = reused
        } else {
            cell = FolderCellView()
        }

        let isFav = favoritePaths.contains(scored.entry.path) || scored.entry.source == .favorite
        let isSelected = (row == tableView.selectedRow)
        let isHovered = (row == hoveredRow)

        cell.configure(
            with: scored,
            rowIndex: row,
            isFavorite: isFav,
            isSelected: isSelected,
            isHovered: isHovered
        )
        cell.onToggleFavorite = { [weak self] url in
            self?.onToggleFavorite?(url)
        }
        cell.onActivateEntry = { [weak self] entry in
            self?.onEntryActivated?(entry)
        }
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        refreshVisibleRowStates()
        if tableView.selectedRow >= 0 {
            onSelectionChanged?(tableView.selectedRow)
        }
    }
}
