import AppKit
import Foundation
import QuartzCore

// MARK: - Quick Jump Results Table View

/// `NSTableView` subclass with first-mouse activation, zero default blue highlight chrome,
/// ancestor-safe embedded control hit-testing, and live pointer hover row tracking.
@MainActor
final class QuickJumpTableView: NSTableView {
    var onHoverRowChanged: ((Int) -> Void)?
    var onRowClicked: ((Int) -> Void)?

    private var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityLabel("文件夹搜索结果")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateHoveredRow(row(at: point))
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        updateHoveredRow(-1)
        super.mouseExited(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let targetRow = row(at: point)

        // Walk the ancestor chain up to `self` so embedded NSControls (e.g. favorite star FOSHoverPillButton)
        // receive their own click cleanly without activating the row.
        if let hitView = hitTest(point), isInsideEmbeddedControl(hitView) {
            super.mouseDown(with: event)
            return
        }

        guard targetRow >= 0, targetRow < numberOfRows else {
            super.mouseDown(with: event)
            return
        }

        selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
        if let rowView = rowView(atRow: targetRow, makeIfNecessary: false) as? FolderTableRowView {
            rowView.isPressed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + FOSTheme.Motion.fastDuration) { [weak rowView] in
                rowView?.isPressed = false
            }
        }
        onRowClicked?(targetRow)
    }

    func clearHover() {
        updateHoveredRow(-1)
    }

    func isInsideEmbeddedControl(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let node = current, node !== self {
            if node is NSControl {
                return true
            }
            current = node.superview
        }
        return false
    }

    private func updateHoveredRow(_ newRow: Int) {
        guard newRow != hoveredRow else { return }
        let oldRow = hoveredRow
        hoveredRow = newRow

        if oldRow >= 0, oldRow < numberOfRows,
           let oldRowView = rowView(atRow: oldRow, makeIfNecessary: false) as? FolderTableRowView {
            oldRowView.isHovered = false
            (oldRowView.view(atColumn: 0) as? FolderCellView)?.setRowInteractiveState(
                isSelected: isRowSelected(oldRow),
                isHovered: false,
                animated: true
            )
        }

        if newRow >= 0, newRow < numberOfRows,
           let newRowView = rowView(atRow: newRow, makeIfNecessary: false) as? FolderTableRowView {
            newRowView.isHovered = true
            (newRowView.view(atColumn: 0) as? FolderCellView)?.setRowInteractiveState(
                isSelected: isRowSelected(newRow),
                isHovered: true,
                animated: true
            )
        }

        onHoverRowChanged?(newRow)
    }
}

// MARK: - Custom Row View (Soft Inset Continuous Capsule)

/// Non-interactive continuous-curve backdrop view backing `FolderTableRowView`.
@MainActor
private final class RowCapsuleBackdropView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Custom `NSTableRowView` rendering a soft inset rounded capsule (`8pt` horizontal inset,
/// `9pt` `.continuous` corner radius, never a border) with smooth hover, pressed,
/// and accent-tinted selection states reactive to effective appearance changes.
@MainActor
public final class FolderTableRowView: NSTableRowView {
    public var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                updateCapsuleAppearance(animated: true)
            }
        }
    }

    public var isPressed: Bool = false {
        didSet {
            if oldValue != isPressed {
                updateCapsuleAppearance(animated: false)
            }
        }
    }

    public override var isSelected: Bool {
        didSet {
            if oldValue != isSelected {
                updateCapsuleAppearance(animated: false)
            }
        }
    }

    public override var isEmphasized: Bool {
        get { false }
        set {}
    }

    private let capsuleView = RowCapsuleBackdropView()
    private var isOrderingBackdrop = false

    var capsuleCornerRadius: CGFloat { capsuleView.layer?.cornerRadius ?? 0 }
    var capsuleCornerCurve: CALayerCornerCurve? { capsuleView.layer?.cornerCurve }
    var capsuleBorderWidth: CGFloat { capsuleView.layer?.borderWidth ?? 0 }
    var capsuleFrame: NSRect { capsuleView.frame }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupCapsule()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard !isOrderingBackdrop, subview !== capsuleView else { return }
        isOrderingBackdrop = true
        addSubview(capsuleView, positioned: .below, relativeTo: nil)
        isOrderingBackdrop = false
    }

    public override func layout() {
        super.layout()
        let insetRect = bounds.insetBy(dx: FOSTheme.Metrics.rowHorizontalInset, dy: 1)
        capsuleView.frame = (insetRect.width > 0 && insetRect.height > 0) ? insetRect : .zero
    }

    public override func drawSelection(in dirtyRect: NSRect) {
        // Rendered cleanly via `capsuleView` continuous-curve layer.
    }

    public override func drawBackground(in dirtyRect: NSRect) {
        // Rendered cleanly via `capsuleView` continuous-curve layer.
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCapsuleAppearance(animated: false)
    }

    public override func accessibilityPerformPress() -> Bool {
        (view(atColumn: 0) as? FolderCellView)?.accessibilityPerformPress() ?? false
    }

    public override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(NSAccessibilityButton.accessibilityPerformPress) {
            return true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    private func setupCapsule() {
        capsuleView.wantsLayer = true
        capsuleView.layer?.cornerRadius = FOSTheme.Metrics.rowCornerRadius
        capsuleView.layer?.cornerCurve = .continuous
        capsuleView.layer?.masksToBounds = true
        capsuleView.setAccessibilityElement(false)

        isOrderingBackdrop = true
        addSubview(capsuleView, positioned: .below, relativeTo: nil)
        isOrderingBackdrop = false

        updateCapsuleAppearance(animated: false)
    }

    func updateCapsuleAppearance(animated: Bool) {
        let duration = animated ? FOSTheme.Motion.duration(FOSTheme.Motion.hoverDuration) : 0

        let applyColors = {
            self.effectiveAppearance.performAsCurrentDrawingAppearance {
                // v3: soft accent-tinted selection, neutral hover wash, never a border.
                let fill: NSColor
                if self.isPressed {
                    fill = FOSTheme.rowPressedFillColor
                } else if self.isSelected {
                    fill = FOSTheme.quietSelectionFillColor
                } else if self.isHovered {
                    fill = FOSTheme.quietHoverFillColor
                } else {
                    fill = .clear
                }
                self.capsuleView.layer?.backgroundColor = fill.cgColor
                self.capsuleView.layer?.borderColor = NSColor.clear.cgColor
                self.capsuleView.layer?.borderWidth = 0
            }
        }

        if duration > 0 {
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            applyColors()
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            applyColors()
            CATransaction.commit()
        }
    }
}

// MARK: - Folder Row Cell View

/// Quiet `44pt` folder row cell (v3):
/// - `24pt` real folder icon
/// - `13pt` medium title + `11.5pt` secondary middle-truncated path; fuzzy matches are accent-coloured
///   semibold glyphs (no background box, no underline) on both selected and unselected rows
/// - real source-app icons (Finder / Bloom / QSpace), overlapped when open in several managers
/// - amber star when favorited; a faint outline star appears only on hover
/// - `⌘N` shortcut: ghost text at rest, filled flat keycap on the selected / hovered row (zero layout shift)
@MainActor
public final class FolderCellView: NSTableCellView {
    public static let reuseIdentifier = NSUserInterfaceItemIdentifier("FOSFolderCellView")

    public var onToggleFavorite: ((URL) -> Void)?
    public var onActivateEntry: ((FolderEntry) -> Void)?

    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let pathField = NSTextField(labelWithString: "")
    private let sourceIcons = FOSSourceIconStackView()
    private let favoriteButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)
    private let shortcutKeycap = FOSKeycapView(text: "⌘1", size: .mini)
    private var favoriteToIconsConstraint: NSLayoutConstraint?

    private var currentScoredEntry: ScoredFolderEntry?
    private var currentRowIndex: Int = -1
    private var isFavoriteEntry: Bool = false
    private var isRowSelected: Bool = false
    private var isRowHovered: Bool = false

    // Internal test accessors
    var folderIconView: NSImageView { iconView }
    var titleTextField: NSTextField { titleField }
    var pathTextField: NSTextField { pathField }
    var favoriteStarButton: FOSHoverPillButton { favoriteButton }
    var renderedTitleAttributedString: NSAttributedString { titleField.attributedStringValue }
    var renderedPathAttributedString: NSAttributedString { pathField.attributedStringValue }
    var favoriteButtonAlpha: CGFloat { favoriteButton.alphaValue }
    var favoriteButtonAccessibilityLabel: String? { favoriteButton.accessibilityLabel() }
    var sourceIconsView: FOSSourceIconStackView { sourceIcons }
    var shortcutKeycapView: FOSKeycapView { shortcutKeycap }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        currentScoredEntry = nil
        currentRowIndex = -1
        isFavoriteEntry = false
        isRowSelected = false
        isRowHovered = false
    }

    private func setupLayout() {
        identifier = Self.reuseIdentifier

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.maximumNumberOfLines = 1
        titleField.lineBreakMode = .byTruncatingTail
        titleField.allowsDefaultTighteningForTruncation = true
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false

        pathField.maximumNumberOfLines = 1
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.allowsDefaultTighteningForTruncation = true
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleField, pathField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setHuggingPriority(.required, for: .vertical)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textStack.translatesAutoresizingMaskIntoConstraints = false

        favoriteButton.pillCornerRadius = 6
        favoriteButton.target = self
        favoriteButton.action = #selector(handleFavoriteButtonClicked)
        favoriteButton.toolTip = "收藏 / 取消收藏 (⌘D)"

        shortcutKeycap.look = .ghost

        addSubview(iconView)
        addSubview(textStack)
        addSubview(favoriteButton)
        addSubview(sourceIcons)
        addSubview(shortcutKeycap)

        let iconSide = FOSTheme.Metrics.rowFolderIconSize
        let inset = FOSTheme.Metrics.floatingContentInset
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading
        let starSide = FOSTheme.Metrics.rowStarSlotSize
        let keycapWidth = FOSTheme.Metrics.rowKeycapWidth

        let favTrailing = favoriteButton.trailingAnchor.constraint(equalTo: sourceIcons.leadingAnchor, constant: -8)
        favoriteToIconsConstraint = favTrailing

        NSLayoutConstraint.activate([
            // Left icon column: minX = 16, centerX = 28 (8pt inner padding inside x=8 selection capsule)
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: iconSide),
            iconView.heightAnchor.constraint(equalToConstant: iconSide),

            // Left text column: leading = 48pt across header, rows, and footer
            textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textLeading),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: favoriteButton.leadingAnchor, constant: -10),

            // Trailing columns (left-to-right): [Favorite Star 20x20] --8pt-- [Source App Icons] --10pt-- [⌘N 28pt]
            favoriteButton.widthAnchor.constraint(equalToConstant: starSide),
            favoriteButton.heightAnchor.constraint(equalToConstant: starSide),
            favoriteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            favTrailing,

            sourceIcons.trailingAnchor.constraint(equalTo: shortcutKeycap.leadingAnchor, constant: -10),
            sourceIcons.centerYAnchor.constraint(equalTo: centerYAnchor),

            // Fixed 28pt shortcut column ending at width - 16pt (symmetric 8pt inner padding inside selection capsule)
            shortcutKeycap.widthAnchor.constraint(equalToConstant: keycapWidth),
            shortcutKeycap.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            shortcutKeycap.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    public func configure(
        with scoredEntry: ScoredFolderEntry,
        rowIndex: Int,
        isFavorite: Bool,
        isSelected: Bool,
        isHovered: Bool
    ) {
        currentScoredEntry = scoredEntry
        currentRowIndex = rowIndex
        isFavoriteEntry = isFavorite
        isRowSelected = isSelected
        isRowHovered = isHovered

        let entry = scoredEntry.entry
        let iconSide = FOSTheme.Metrics.rowFolderIconSize
        iconView.image = FolderIconCache.shared.icon(forPath: entry.path, size: NSSize(width: iconSide, height: iconSide))

        // Never show `.recent` when an entry has any live file manager or `.favorite` source,
        // and never duplicate `.favorite` in the app-icon stack (the dedicated star slot shows it).
        let allSources = entry.allSources
        let liveManagerSources = allSources.filter(\.isExternalFileManager)
        let displaySources: [FileManagerKind]
        if !liveManagerSources.isEmpty {
            displaySources = liveManagerSources
        } else if allSources.contains(.favorite) || isFavorite {
            displaySources = []
        } else if allSources.contains(.recent) {
            displaySources = [.recent]
        } else {
            displaySources = []
        }
        sourceIcons.configure(kinds: displaySources)
        sourceIcons.isHidden = displaySources.isEmpty
        favoriteToIconsConstraint?.constant = displaySources.isEmpty ? 0 : -8

        if rowIndex >= 0 && rowIndex < 9 {
            shortcutKeycap.isHidden = false
            shortcutKeycap.setText("⌘\(rowIndex + 1)", isEmphasized: isSelected)
        } else {
            shortcutKeycap.isHidden = true
            shortcutKeycap.setText("", isEmphasized: false)
        }

        renderHighlightedText()
        updateDynamicStyling(animated: false)
        updateAccessibilitySummary()
    }

    public func setRowInteractiveState(isSelected: Bool, isHovered: Bool, animated: Bool = false) {
        let selectionChanged = (isRowSelected != isSelected)
        isRowSelected = isSelected
        isRowHovered = isHovered
        if selectionChanged {
            renderHighlightedText()
        }
        updateDynamicStyling(animated: animated)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderHighlightedText()
        updateDynamicStyling(animated: false)
    }

    private func renderHighlightedText() {
        guard let scoredEntry = currentScoredEntry else {
            titleField.stringValue = ""
            pathField.stringValue = ""
            return
        }

        let entry = scoredEntry.entry
        effectiveAppearance.performAsCurrentDrawingAppearance {
            titleField.attributedStringValue = FOSTheme.highlightedAttributedString(
                text: entry.displayName,
                matchedRanges: scoredEntry.displayNameMatchedRanges,
                baseFont: FOSTheme.rowTitleFont,
                highlightFont: FOSTheme.rowTitleHighlightFont,
                baseColor: .labelColor,
                highlightColor: FOSTheme.matchEmphasisColor,
                highlightBackground: nil,
                underlineMatches: false,
                lineBreakMode: .byTruncatingTail
            )

            pathField.attributedStringValue = FOSTheme.highlightedAttributedString(
                text: entry.abbreviatedPath,
                matchedRanges: scoredEntry.abbreviatedPathMatchedRanges,
                baseFont: FOSTheme.rowPathFont,
                highlightFont: FOSTheme.rowPathHighlightFont,
                baseColor: .secondaryLabelColor,
                highlightColor: FOSTheme.matchEmphasisColor,
                highlightBackground: nil,
                underlineMatches: false,
                lineBreakMode: .byTruncatingMiddle
            )
        }
    }

    private func updateDynamicStyling(animated: Bool) {
        // Shortcut: ghost hint at rest, filled flat keycap when the row is selected or hovered.
        if !shortcutKeycap.isHidden {
            let isActiveRow = isRowSelected || isRowHovered
            shortcutKeycap.look = isActiveRow ? .flat : .ghost
            if shortcutKeycap.isEmphasized != isRowSelected {
                shortcutKeycap.setText(shortcutKeycap.text, isEmphasized: isRowSelected)
            }
        }

        let targetAlpha: CGFloat
        if isFavoriteEntry {
            favoriteButton.configureIcon(
                "star.fill",
                pointSize: 11,
                weight: .semibold,
                tintColor: FOSTheme.favoriteStarColor,
                accessibilityLabel: "取消收藏"
            )
            targetAlpha = 1.0
        } else {
            favoriteButton.configureIcon(
                "star",
                pointSize: 11,
                weight: .regular,
                tintColor: .tertiaryLabelColor,
                accessibilityLabel: "添加收藏"
            )
            targetAlpha = isRowHovered ? 1.0 : 0.0
        }

        let duration = animated ? FOSTheme.Motion.duration(FOSTheme.Motion.hoverDuration) : 0
        if duration > 0 && abs(favoriteButton.alphaValue - targetAlpha) > 0.01 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                favoriteButton.animator().alphaValue = targetAlpha
            }
        } else {
            favoriteButton.alphaValue = targetAlpha
        }
    }

    private func updateAccessibilitySummary() {
        guard let entry = currentScoredEntry?.entry else {
            setAccessibilityLabel(nil)
            return
        }
        let sourcesText = entry.allSources.map { kind -> String in
            switch kind {
            case .favorite: return "收藏"
            case .recent: return "最近"
            default: return kind.displayName
            }
        }.joined(separator: "、")

        var parts = [entry.displayName, entry.abbreviatedPath, "来源 \(sourcesText)"]
        if entry.isActive {
            parts.append("当前活动窗口")
        }
        if isFavoriteEntry {
            parts.append("已收藏")
        }
        if currentRowIndex >= 0 && currentRowIndex < 9 {
            parts.append("快捷键 Command \(currentRowIndex + 1)")
        }
        setAccessibilityLabel(parts.joined(separator: "，"))
    }

    @objc private func handleFavoriteButtonClicked() {
        guard let url = currentScoredEntry?.entry.url else { return }
        onToggleFavorite?(url)
    }

    public override func accessibilityPerformPress() -> Bool {
        guard let entry = currentScoredEntry?.entry, let onActivateEntry else {
            return false
        }
        if currentRowIndex >= 0,
           let table = enclosingScrollView?.documentView as? NSTableView,
           currentRowIndex < table.numberOfRows {
            table.selectRowIndexes(IndexSet(integer: currentRowIndex), byExtendingSelection: false)
        }
        onActivateEntry(entry)
        return true
    }

    public override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(NSAccessibilityButton.accessibilityPerformPress) {
            return true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }
}
