import AppKit
import Foundation
import QuartzCore

// MARK: - Pure CALayer Row Accessories (Zero Child NSViews / Zero _NSViewLayoutAux per Row)

/// Pure `CALayer` source-app icon cluster hosted directly on `FolderCellView.layer` (eliminates
/// 8–12 `FOSSourceIconStackView` `NSView`s and their layout aux/constraints from the row pool).
@MainActor
final class RowSourceIconsLayerGroup {
    let containerLayer = CALayer()
    private(set) var kinds: [FileManagerKind] = []
    let iconSide: CGFloat = FOSTheme.Metrics.sourceAppIconSize
    let overlap: CGFloat = FOSTheme.Metrics.sourceAppIconOverlap

    private var iconLayers: [CALayer] = []
    private var configGeneration: UInt64 = 0

    var isHidden: Bool {
        get { containerLayer.isHidden }
        set { containerLayer.isHidden = newValue }
    }

    var frame: NSRect {
        get { containerLayer.frame }
        set {
            containerLayer.frame = newValue
            layoutIconLayers()
        }
    }

    var intrinsicWidth: CGFloat {
        guard !kinds.isEmpty else { return 0 }
        let step = iconSide - overlap
        return iconSide + CGFloat(kinds.count - 1) * step
    }

    var intrinsicContentSize: NSSize {
        NSSize(width: intrinsicWidth, height: iconSide)
    }

    var primaryIconRectInRow: NSRect {
        let local = iconRect(at: 0)
        return NSRect(
            x: containerLayer.frame.origin.x + local.origin.x,
            y: containerLayer.frame.origin.y + local.origin.y,
            width: local.width,
            height: local.height
        )
    }

    init() {
        containerLayer.masksToBounds = false
    }

    func iconRect(at index: Int) -> NSRect {
        guard kinds.indices.contains(index) else { return .zero }
        let step = iconSide - overlap
        let totalWidth = containerLayer.bounds.width > 0 ? containerLayer.bounds.width : intrinsicWidth
        let originX = totalWidth - iconSide - CGFloat(index) * step
        let originY = ((containerLayer.bounds.height > 0 ? containerLayer.bounds.height : iconSide) - iconSide) / 2.0
        return NSRect(x: originX, y: originY.rounded(), width: iconSide, height: iconSide)
    }

    func configure(kinds newKinds: [FileManagerKind]) {
        kinds = newKinds
        configGeneration &+= 1
        let generation = configGeneration

        while iconLayers.count < newKinds.count {
            let sub = CALayer()
            sub.contentsGravity = .resizeAspect
            sub.contentsScale = 2.0
            containerLayer.addSublayer(sub)
            iconLayers.append(sub)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, sublayer) in iconLayers.enumerated() {
            if i < newKinds.count {
                let kind = newKinds[i]
                sublayer.isHidden = false
                sublayer.zPosition = CGFloat(newKinds.count - i)
                if let cached = AppIconCache.shared.cachedSourceIconCGImage(for: kind, side: iconSide) {
                    sublayer.contents = cached
                } else {
                    sublayer.contents = AppIconCache.shared.placeholderSourceIconCGImage(for: kind, side: iconSide)
                    AppIconCache.shared.resolveSourceIconAsync(for: kind, side: iconSide) { [weak self, weak sublayer] resolvedCG in
                        guard let self, let sublayer, self.configGeneration == generation else { return }
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        sublayer.contents = resolvedCG
                        CATransaction.commit()
                    }
                }
            } else {
                sublayer.isHidden = true
                sublayer.contents = nil
            }
        }
        layoutIconLayers()
        CATransaction.commit()
    }

    func layoutIconLayers() {
        for index in 0..<kinds.count where index < iconLayers.count {
            iconLayers[index].frame = iconRect(at: index)
        }
    }

    func purgeTransientBackings() {
        kinds = []
        configGeneration &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sub in iconLayers {
            sub.contents = nil
            sub.isHidden = true
        }
        containerLayer.isHidden = true
        CATransaction.commit()
    }
}

/// Pure `CALayer` + `CATextLayer` mini shortcut keycap hosted directly on `FolderCellView.layer`
/// (eliminates 8–12 `FOSKeycapView` `NSView`s and their layout aux/constraints from the row pool).
@MainActor
final class RowKeycapLayerGroup {
    let capLayer = CALayer()
    private let textLayer = CATextLayer()

    private(set) var text: String = ""
    private(set) var isEmphasized: Bool = false
    var look: FOSKeycapView.Look = .ghost

    private var cachedTextWidth: CGFloat = 0
    private static let keycapHeight: CGFloat = FOSKeycapView.Size.mini.height
    private static let keycapFont: NSFont = FOSKeycapView.Size.mini.font
    private static let lineHeight: CGFloat = max(
        10,
        ceil(keycapFont.ascender - keycapFont.descender + keycapFont.leading)
    )

    var isHidden: Bool {
        get { capLayer.isHidden }
        set { capLayer.isHidden = newValue }
    }

    var frame: NSRect {
        get { capLayer.frame }
        set {
            capLayer.frame = newValue
            let clampedH = min(newValue.height, Self.lineHeight)
            textLayer.frame = CGRect(
                x: 0,
                y: ((newValue.height - clampedH) / 2.0).rounded(),
                width: newValue.width,
                height: clampedH
            )
        }
    }

    var labelFrameInRow: NSRect {
        NSRect(
            x: capLayer.frame.origin.x + textLayer.frame.origin.x,
            y: capLayer.frame.origin.y + textLayer.frame.origin.y,
            width: textLayer.frame.width,
            height: textLayer.frame.height
        )
    }

    var intrinsicContentSize: NSSize {
        NSSize(
            width: max(FOSKeycapView.Size.mini.minWidth, ceil(cachedTextWidth) + FOSKeycapView.Size.mini.horizontalPadding * 2),
            height: Self.keycapHeight
        )
    }

    init() {
        capLayer.cornerRadius = FOSKeycapView.Size.mini.cornerRadius
        capLayer.cornerCurve = .continuous
        capLayer.masksToBounds = true
        capLayer.borderWidth = 0

        textLayer.contentsScale = 2.0
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .none
        textLayer.isWrapped = false
        textLayer.font = Self.keycapFont
        textLayer.fontSize = Self.keycapFont.pointSize
        capLayer.addSublayer(textLayer)
    }

    func setText(_ newText: String, isEmphasized: Bool, appearance: NSAppearance) {
        let changed = (self.text != newText)
        self.text = newText
        self.isEmphasized = isEmphasized
        if changed {
            cachedTextWidth = newText.isEmpty ? 0 : ceil(FOSTheme.measureTextWidth(newText, font: Self.keycapFont))
        }
        applyAppearance(appearance)
    }

    func applyAppearance(_ appearance: NSAppearance) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        appearance.performAsCurrentDrawingAppearance {
            let fill: NSColor
            if look == .ghost {
                fill = .clear
            } else {
                fill = isEmphasized ? FOSTheme.flatKeycapOnSelectionFillColor : FOSTheme.flatKeycapFillColor
            }
            let textColor: NSColor = (look == .ghost) ? .tertiaryLabelColor : .secondaryLabelColor
            capLayer.backgroundColor = fill.cgColor
            textLayer.string = text
            textLayer.foregroundColor = textColor.cgColor
            if !text.isEmpty {
                textLayer.setNeedsDisplay()
            }
        }
        CATransaction.commit()
    }

    func purgeTransientBacking() {
        text = ""
        isEmphasized = false
        cachedTextWidth = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.string = nil
        textLayer.contents = nil
        capLayer.backgroundColor = NSColor.clear.cgColor
        CATransaction.commit()
    }
}

// MARK: - Pooled Lean Folder Row View (Manual Layout, Pure CALayer Accessories, Zero Auto Layout, Zero SF Symbols)

/// Alias highlighting the ultra-lean pooled row architecture used by `QuickJumpListView`.
public typealias LeanFolderRowView = FolderCellView

/// Quiet `44pt` pooled folder row view (pure manual frame layout, zero Auto Layout constraints,
/// zero `NSTableRowView` wrapper, zero SF Symbols, zero synchronous IconServices XPC):
/// - Inset continuous-curve `CALayer` capsule (`8pt` horizontal inset, `9pt` radius, no border)
/// - `24pt` folder icon via `CALayer.contents = CGImage`
/// - `13pt` title + `11.5pt` secondary middle-truncated path via tight `CATextLayer`s
/// - Pure-`CALayer` source-app icon cluster (Finder / Bloom / QSpace), overlapped leftward
/// - Pure-CoreGraphics vector favorite star `FOSLayerButton` (amber when favorited; faint outline on hover only)
/// - Pure-`CALayer` `⌘N` shortcut keycap: ghost at rest, flat fill on selected/hovered row (zero layout shift)
@MainActor
public final class FolderCellView: NSView {
    public static let reuseIdentifier = NSUserInterfaceItemIdentifier("FOSFolderCellView")

    public var onToggleFavorite: ((URL) -> Void)?
    public var onActivateEntry: ((FolderEntry) -> Void)?

    public private(set) var isSelected: Bool = false
    public private(set) var isHovered: Bool = false
    public private(set) var isPressed: Bool = false

    private let capsuleLayer = CALayer()
    private let iconLayer = CALayer()
    private let titleLayer = CATextLayer()
    private let pathLayer = CATextLayer()
    private let sourceIcons = RowSourceIconsLayerGroup()
    private let favoriteButton = FOSLayerButton(style: .iconOnly, tracksHover: false)
    private let shortcutKeycap = RowKeycapLayerGroup()

    private var currentScoredEntry: ScoredFolderEntry?
    private var currentEntryPath: String?
    private var currentRowIndex: Int = -1
    private var isFavoriteEntry: Bool = false
    private var lastRenderedStarFavoriteState: Bool?
    private var iconLoadGeneration: UInt64 = 0
    private var cachedFolderIconCGImage: CGImage?
    private var renderedTitleStorage: NSAttributedString?
    private var renderedPathStorage: NSAttributedString?
    private var hasRenderedText: Bool = false
    private var measuredTitleWidth: CGFloat = 0
    private var measuredPathWidth: CGFloat = 0

    private static let titleLineHeight: CGFloat = max(
        16,
        ceil(FOSTheme.rowTitleFont.ascender - FOSTheme.rowTitleFont.descender + FOSTheme.rowTitleFont.leading)
    )
    private static let pathLineHeight: CGFloat = max(
        14,
        ceil(FOSTheme.rowPathFont.ascender - FOSTheme.rowPathFont.descender + FOSTheme.rowPathFont.leading)
    )

    // Internal test accessors
    var folderIconFrame: NSRect { iconLayer.frame }
    var titleFrame: NSRect { titleLayer.frame }
    var pathFrame: NSRect { pathLayer.frame }
    var titleLayerForTesting: CATextLayer { titleLayer }
    var pathLayerForTesting: CATextLayer { pathLayer }
    var favoriteStarButton: FOSLayerButton { favoriteButton }
    var renderedTitleAttributedString: NSAttributedString {
        if let attr = renderedTitleStorage { return attr }
        guard let entry = currentScoredEntry?.entry else { return NSAttributedString() }
        return NSAttributedString(string: entry.displayName, attributes: [.font: FOSTheme.rowTitleFont])
    }
    var renderedPathAttributedString: NSAttributedString {
        if let attr = renderedPathStorage { return attr }
        guard let entry = currentScoredEntry?.entry else { return NSAttributedString() }
        return NSAttributedString(string: entry.abbreviatedPath, attributes: [.font: FOSTheme.rowPathFont])
    }
    var favoriteButtonAlpha: CGFloat { favoriteButton.alphaValue }
    var favoriteButtonAccessibilityLabel: String? { favoriteButton.accessibilityLabel() }
    var sourceIconsView: RowSourceIconsLayerGroup { sourceIcons }
    var shortcutKeycapView: RowKeycapLayerGroup { shortcutKeycap }
    var capsuleCornerRadius: CGFloat { capsuleLayer.cornerRadius }
    var capsuleCornerCurve: CALayerCornerCurve { capsuleLayer.cornerCurve }
    var capsuleBorderWidth: CGFloat { capsuleLayer.borderWidth }
    var capsuleFrame: NSRect { capsuleLayer.frame }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        let localPoint = convert(point, from: superview)
        if !favoriteButton.isHidden && favoriteButton.alphaValue > 0.01,
           let favHit = favoriteButton.hitTest(localPoint) {
            return favHit
        }
        return self
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        currentScoredEntry = nil
        currentEntryPath = nil
        currentRowIndex = -1
        isFavoriteEntry = false
        isSelected = false
        isHovered = false
        isPressed = false
        hasRenderedText = false
        measuredTitleWidth = 0
        measuredPathWidth = 0
        renderedTitleStorage = nil
        renderedPathStorage = nil
        cachedFolderIconCGImage = nil
        iconLoadGeneration &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contents = nil
        titleLayer.string = nil
        titleLayer.contents = nil
        pathLayer.string = nil
        pathLayer.contents = nil
        CATransaction.commit()
        sourceIcons.purgeTransientBackings()
        shortcutKeycap.purgeTransientBacking()
        updateCapsuleAppearance(animated: false)
    }

    private func setupView() {
        identifier = Self.reuseIdentifier
        wantsLayer = true
        layer?.masksToBounds = false

        capsuleLayer.cornerRadius = FOSTheme.Metrics.rowCornerRadius
        capsuleLayer.cornerCurve = .continuous
        capsuleLayer.masksToBounds = true
        capsuleLayer.borderWidth = 0
        capsuleLayer.borderColor = NSColor.clear.cgColor
        capsuleLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(capsuleLayer)

        iconLayer.contentsGravity = .resizeAspect
        iconLayer.contentsScale = 2.0
        layer?.addSublayer(iconLayer)

        titleLayer.contentsScale = 2.0
        titleLayer.isWrapped = false
        titleLayer.truncationMode = .end
        layer?.addSublayer(titleLayer)

        pathLayer.contentsScale = 2.0
        pathLayer.isWrapped = false
        pathLayer.truncationMode = .middle
        layer?.addSublayer(pathLayer)

        favoriteButton.pillCornerRadius = 6
        favoriteButton.onAction = { [weak self] in
            self?.handleFavoriteButtonClicked()
        }
        favoriteButton.toolTip = "收藏 / 取消收藏 (⌘D)"

        shortcutKeycap.look = .ghost
        layer?.addSublayer(sourceIcons.containerLayer)
        layer?.addSublayer(shortcutKeycap.capLayer)

        addSubview(favoriteButton)
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let inset = FOSTheme.Metrics.floatingContentInset
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading
        let iconSide = FOSTheme.Metrics.rowFolderIconSize
        let starSide = FOSTheme.Metrics.rowStarSlotSize
        let keycapWidth = FOSTheme.Metrics.rowKeycapWidth

        // Trailing shortcut column: fixed 28pt ending at width - 16pt
        let keycapHeight = FOSKeycapView.Size.mini.height
        let keycapX = w - inset - keycapWidth

        // Source app icons stack anchored 10pt left of shortcut column
        let iconsWidth = sourceIcons.isHidden ? 0 : ceil(sourceIcons.intrinsicWidth)
        let iconsHeight = FOSTheme.Metrics.sourceAppIconSize
        let iconsX = keycapX - 10 - iconsWidth

        // Favorite star slot: 8pt left of source icons (or directly left of shortcut gap when no source icons)
        let favGap: CGFloat = sourceIcons.isHidden ? 0 : 8
        let favX = iconsX - favGap - starSide
        favoriteButton.frame = NSRect(
            x: favX,
            y: ((h - starSide) / 2.0).rounded(),
            width: starSide,
            height: starSide
        )
        favoriteButton.layout()

        // Title + Path stacked vertically with 1pt gap, visual leading strictly at 48pt (zero alignmentRectInsets).
        // Clamp each CATextLayer width tightly to its measured text width so CoreAnimation never allocates
        // full-row ~110 KB @2x backing bitmaps for empty trailing whitespace.
        let titleH = Self.titleLineHeight
        let pathH = Self.pathLineHeight
        let totalTextH = titleH + 1 + pathH
        let blockMinY = ((h - totalTextH) / 2.0).rounded()
        let textMaxVisualX = max(textLeading + 40, favX - 10)
        let maxTextWidth = max(0, textMaxVisualX - textLeading)
        let titleW = measuredTitleWidth > 0 ? min(maxTextWidth, ceil(measuredTitleWidth) + 4) : maxTextWidth
        let pathW = measuredPathWidth > 0 ? min(maxTextWidth, ceil(measuredPathWidth) + 4) : maxTextWidth

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let insetRect = bounds.insetBy(dx: FOSTheme.Metrics.rowHorizontalInset, dy: 1)
        capsuleLayer.frame = (insetRect.width > 0 && insetRect.height > 0) ? insetRect : .zero
        iconLayer.frame = CGRect(
            x: inset,
            y: ((h - iconSide) / 2.0).rounded(),
            width: iconSide,
            height: iconSide
        )
        shortcutKeycap.frame = NSRect(
            x: keycapX,
            y: ((h - keycapHeight) / 2.0).rounded(),
            width: keycapWidth,
            height: keycapHeight
        )
        sourceIcons.frame = NSRect(
            x: iconsX,
            y: ((h - iconsHeight) / 2.0).rounded(),
            width: iconsWidth,
            height: iconsHeight
        )
        titleLayer.frame = CGRect(x: textLeading, y: blockMinY + pathH + 1, width: titleW, height: titleH)
        pathLayer.frame = CGRect(x: textLeading, y: blockMinY, width: pathW, height: pathH)
        CATransaction.commit()
    }

    public func configure(
        with scoredEntry: ScoredFolderEntry,
        rowIndex: Int,
        isFavorite: Bool,
        isSelected: Bool,
        isHovered: Bool
    ) {
        let previousEntry = currentScoredEntry
        currentScoredEntry = scoredEntry
        currentRowIndex = rowIndex
        isFavoriteEntry = isFavorite
        self.isSelected = isSelected
        self.isHovered = isHovered
        self.isPressed = false

        let entry = scoredEntry.entry
        let pathChanged = (currentEntryPath != entry.path)
        currentEntryPath = entry.path

        // Zero-blocking folder icon: hit RAM cache synchronously or show pre-baked placeholder
        // immediately (<0.05ms) and resolve custom NSWorkspace icon off the main thread.
        if pathChanged || cachedFolderIconCGImage == nil {
            iconLoadGeneration &+= 1
            let generation = iconLoadGeneration
            let iconSide = FOSTheme.Metrics.rowFolderIconSize
            let iconSize = NSSize(width: iconSide, height: iconSide)
            if let cachedCG = FolderIconCache.shared.cachedIconCGImage(forPath: entry.path, size: iconSize) {
                setFolderIconCGImage(cachedCG)
            } else {
                setFolderIconCGImage(FolderIconCache.shared.placeholderFolderCGImage(size: iconSize))
                let targetPath = entry.path
                FolderIconCache.shared.resolveIconAsync(forPath: targetPath, size: iconSize) { [weak self] resolvedCG in
                    guard let self,
                          self.iconLoadGeneration == generation,
                          self.currentEntryPath == targetPath else {
                        return
                    }
                    self.setFolderIconCGImage(resolvedCG)
                }
            }
        }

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

        let sourcesChanged = (sourceIcons.kinds != displaySources) || (sourceIcons.isHidden != displaySources.isEmpty)
        if sourcesChanged {
            sourceIcons.configure(kinds: displaySources)
            sourceIcons.isHidden = displaySources.isEmpty
            needsLayout = true
        }

        if rowIndex >= 0 && rowIndex < 9 {
            shortcutKeycap.isHidden = false
            let shortcutText = "⌘\(rowIndex + 1)"
            if shortcutKeycap.text != shortcutText || shortcutKeycap.isEmphasized != isSelected {
                shortcutKeycap.setText(shortcutText, isEmphasized: isSelected, appearance: effectiveAppearance)
            }
        } else {
            shortcutKeycap.isHidden = true
            if !shortcutKeycap.text.isEmpty {
                shortcutKeycap.setText("", isEmphasized: false, appearance: effectiveAppearance)
            }
        }

        let textChanged = (previousEntry != scoredEntry)
        if textChanged || !hasRenderedText {
            renderHighlightedText()
        }
        updateDynamicStyling(animated: false, forceStarIconRefresh: false)
        updateCapsuleAppearance(animated: false)
        updateAccessibilitySummary()
    }

    public func setRowInteractiveState(
        isSelected: Bool,
        isHovered: Bool,
        isPressed: Bool? = nil,
        animated: Bool = false
    ) {
        self.isSelected = isSelected
        self.isHovered = isHovered
        if let isPressed {
            self.isPressed = isPressed
        }
        updateDynamicStyling(animated: animated, forceStarIconRefresh: false)
        updateCapsuleAppearance(animated: animated)
    }

    public func setPressed(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        updateCapsuleAppearance(animated: false)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderHighlightedText()
        updateDynamicStyling(animated: false, forceStarIconRefresh: true)
        updateCapsuleAppearance(animated: false)
    }

    func updateCapsuleAppearance(animated: Bool) {
        let duration = animated ? FOSTheme.Motion.duration(FOSTheme.Motion.hoverDuration) : 0

        let applyColors = {
            self.effectiveAppearance.performAsCurrentDrawingAppearance {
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
                self.capsuleLayer.backgroundColor = fill.cgColor
                self.capsuleLayer.borderColor = NSColor.clear.cgColor
                self.capsuleLayer.borderWidth = 0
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

    private func setFolderIconCGImage(_ cgImage: CGImage?) {
        cachedFolderIconCGImage = cgImage
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contents = cgImage
        CATransaction.commit()
    }

    private func renderHighlightedText() {
        guard let scoredEntry = currentScoredEntry else {
            renderedTitleStorage = nil
            renderedPathStorage = nil
            hasRenderedText = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            titleLayer.string = nil
            pathLayer.string = nil
            CATransaction.commit()
            return
        }

        let entry = scoredEntry.entry
        hasRenderedText = true
        measuredTitleWidth = FOSTheme.measureTextWidth(
            entry.displayName,
            font: scoredEntry.displayNameMatchedRanges.isEmpty ? FOSTheme.rowTitleFont : FOSTheme.rowTitleHighlightFont
        )
        measuredPathWidth = FOSTheme.measureTextWidth(
            entry.abbreviatedPath,
            font: scoredEntry.abbreviatedPathMatchedRanges.isEmpty ? FOSTheme.rowPathFont : FOSTheme.rowPathHighlightFont
        )
        needsLayout = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolvedLabelColor = NSColor(cgColor: NSColor.labelColor.cgColor) ?? .labelColor
            let resolvedSecondaryColor = NSColor(cgColor: NSColor.secondaryLabelColor.cgColor) ?? .secondaryLabelColor

            if scoredEntry.displayNameMatchedRanges.isEmpty {
                renderedTitleStorage = nil
                titleLayer.font = FOSTheme.rowTitleFont
                titleLayer.fontSize = FOSTheme.rowTitleFont.pointSize
                titleLayer.foregroundColor = resolvedLabelColor.cgColor
                titleLayer.string = entry.displayName
            } else {
                let resolvedMatchColor = NSColor(cgColor: FOSTheme.matchEmphasisColor.cgColor) ?? FOSTheme.matchEmphasisColor
                let titleAttr = FOSTheme.highlightedAttributedString(
                    text: entry.displayName,
                    matchedRanges: scoredEntry.displayNameMatchedRanges,
                    baseFont: FOSTheme.rowTitleFont,
                    highlightFont: FOSTheme.rowTitleHighlightFont,
                    baseColor: resolvedLabelColor,
                    highlightColor: resolvedMatchColor,
                    highlightBackground: nil,
                    underlineMatches: false,
                    lineBreakMode: .byTruncatingTail
                )
                renderedTitleStorage = titleAttr
                titleLayer.string = titleAttr
            }

            if scoredEntry.abbreviatedPathMatchedRanges.isEmpty {
                renderedPathStorage = nil
                pathLayer.font = FOSTheme.rowPathFont
                pathLayer.fontSize = FOSTheme.rowPathFont.pointSize
                pathLayer.foregroundColor = resolvedSecondaryColor.cgColor
                pathLayer.string = entry.abbreviatedPath
            } else {
                let resolvedMatchColor = NSColor(cgColor: FOSTheme.matchEmphasisColor.cgColor) ?? FOSTheme.matchEmphasisColor
                let pathAttr = FOSTheme.highlightedAttributedString(
                    text: entry.abbreviatedPath,
                    matchedRanges: scoredEntry.abbreviatedPathMatchedRanges,
                    baseFont: FOSTheme.rowPathFont,
                    highlightFont: FOSTheme.rowPathHighlightFont,
                    baseColor: resolvedSecondaryColor,
                    highlightColor: resolvedMatchColor,
                    highlightBackground: nil,
                    underlineMatches: false,
                    lineBreakMode: .byTruncatingMiddle
                )
                renderedPathStorage = pathAttr
                pathLayer.string = pathAttr
            }
            titleLayer.setNeedsDisplay()
            pathLayer.setNeedsDisplay()
        }
        CATransaction.commit()
    }

    private func updateDynamicStyling(animated: Bool, forceStarIconRefresh: Bool) {
        if !shortcutKeycap.isHidden {
            let isActiveRow = isSelected || isHovered
            let targetLook: FOSKeycapView.Look = isActiveRow ? .flat : .ghost
            let needsKeycapRefresh = forceStarIconRefresh || (shortcutKeycap.look != targetLook) || (shortcutKeycap.isEmphasized != isSelected)
            if needsKeycapRefresh {
                shortcutKeycap.look = targetLook
                shortcutKeycap.setText(shortcutKeycap.text, isEmphasized: isSelected, appearance: effectiveAppearance)
            }
        }

        let needsStarRefresh = forceStarIconRefresh || (lastRenderedStarFavoriteState != isFavoriteEntry)
        if needsStarRefresh {
            lastRenderedStarFavoriteState = isFavoriteEntry
            if isFavoriteEntry {
                favoriteButton.configureVectorIcon(
                    .starFilled,
                    pointSize: 11,
                    tintColor: FOSTheme.favoriteStarColor,
                    accessibilityLabel: "取消收藏"
                )
            } else {
                favoriteButton.configureVectorIcon(
                    .starOutline,
                    pointSize: 11,
                    tintColor: .tertiaryLabelColor,
                    accessibilityLabel: "添加收藏"
                )
            }
        }

        let targetAlpha: CGFloat = isFavoriteEntry ? 1.0 : (isHovered ? 1.0 : 0.0)
        let duration = animated ? FOSTheme.Motion.duration(FOSTheme.Motion.hoverDuration) : 0
        if duration > 0 && abs(favoriteButton.alphaValue - targetAlpha) > 0.01 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                favoriteButton.animator().alphaValue = targetAlpha
            }
        } else if abs(favoriteButton.alphaValue - targetAlpha) > 0.001 {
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

// MARK: - Pooled Virtual-Scrolling List Container (Zero NSTableView / Zero NSScrollView)

/// Ultra-lean pooled virtual-scrolling list view managing a fixed bounded pool of `LeanFolderRowView`
/// slots (`<= maxVisibleRows`, capped at `12`) laid out via direct arithmetic in `layout()`.
///
/// Eliminates `NSTableView`, `NSScrollView`, `NSClipView`, `NSTableRowView`, and Auto Layout solver
/// overhead while supporting smooth wheel/trackpad scrolling, keyboard scroll-to-visible, pointer
/// hover, embedded favorite-star hit-testing, and a lightweight `3pt` `CALayer` scrollbar indicator.
@MainActor
public final class QuickJumpListView: NSView {
    public static let maxPoolCapacity: Int = 12

    public var onHoverRowChanged: ((Int) -> Void)?
    public var onRowClicked: ((Int) -> Void)?
    public var onToggleFavorite: ((URL) -> Void)?

    public private(set) var entries: [ScoredFolderEntry] = []
    public private(set) var favoritePaths: Set<String> = []
    public private(set) var selectedRow: Int = -1
    public private(set) var hoveredRow: Int = -1
    public private(set) var scrollOffset: Int = 0
    public private(set) var maxVisibleRows: Int = 8

    /// Number of pooled `FolderCellView` instances currently allocated (strictly `<= maxPoolCapacity`).
    public var pooledRowViewCount: Int { rowPool.count }

    /// Number of row slots currently visible for the active entry count and `maxVisibleRows`.
    public var visibleSlotCount: Int {
        min(entries.count, max(1, min(maxVisibleRows, Self.maxPoolCapacity)))
    }

    /// Maximum valid `scrollOffset` for the current `entries` and `visibleSlotCount`.
    public var maxScrollOffset: Int {
        max(0, entries.count - visibleSlotCount)
    }

    private var rowPool: [FolderCellView] = []
    private let scrollbarLayer = CALayer()
    private var hoverTrackingArea: NSTrackingArea?
    private var accumulatedWheelDelta: CGFloat = 0

    private static var rowStride: CGFloat {
        FOSTheme.rowHeight + FOSTheme.rowVerticalSpacing
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var isFlipped: Bool { true }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    private func setupView() {
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityLabel("文件夹搜索结果")

        scrollbarLayer.cornerRadius = 1.5
        scrollbarLayer.zPosition = 50
        scrollbarLayer.isHidden = true
        layer?.addSublayer(scrollbarLayer)
        applyScrollbarAppearance()
    }

    // MARK: Public Data & Selection API

    public func prewarmPool(count: Int) {
        let clamped = max(1, min(count, Self.maxPoolCapacity))
        maxVisibleRows = clamped
        ensurePoolCapacity(clamped)
    }

    public func update(
        entries newEntries: [ScoredFolderEntry],
        favoritePaths newFavoritePaths: Set<String>,
        selectedRow newSelectedRow: Int,
        maxVisibleRows newMaxVisibleRows: Int
    ) {
        entries = newEntries
        favoritePaths = newFavoritePaths
        maxVisibleRows = max(1, min(newMaxVisibleRows, Self.maxPoolCapacity))
        hoveredRow = -1
        accumulatedWheelDelta = 0

        if newEntries.isEmpty {
            selectedRow = -1
            scrollOffset = 0
        } else {
            selectedRow = (newSelectedRow >= 0 && newSelectedRow < newEntries.count) ? newSelectedRow : -1
            scrollOffset = min(max(0, scrollOffset), maxScrollOffset)
            if selectedRow >= 0 {
                adjustScrollOffsetToReveal(selectedRow)
            }
        }

        ensurePoolCapacity(visibleSlotCount)
        bindVisibleSlots()
        layoutSlotsAndScrollbar()
    }

    public func setMaxVisibleRows(_ newMax: Int) {
        let clamped = max(1, min(newMax, Self.maxPoolCapacity))
        guard clamped != maxVisibleRows else { return }
        maxVisibleRows = clamped
        scrollOffset = min(max(0, scrollOffset), maxScrollOffset)
        if selectedRow >= 0 {
            adjustScrollOffsetToReveal(selectedRow)
        }
        ensurePoolCapacity(visibleSlotCount)
        bindVisibleSlots()
        layoutSlotsAndScrollbar()
    }

    public func setSelectedRow(_ index: Int, scrollToVisible: Bool) {
        guard !entries.isEmpty, index >= 0, index < entries.count else {
            selectedRow = -1
            refreshVisibleRowStates(animated: false)
            return
        }

        let previousOffset = scrollOffset
        selectedRow = index
        if scrollToVisible {
            adjustScrollOffsetToReveal(index)
        }

        if scrollOffset != previousOffset {
            bindVisibleSlots()
            layoutSlotsAndScrollbar()
        } else {
            refreshVisibleRowStates(animated: false)
        }
    }

    public func setHoveredRow(_ index: Int, animated: Bool = true) {
        let clamped = (index >= 0 && index < entries.count) ? index : -1
        guard clamped != hoveredRow else { return }
        let oldHover = hoveredRow
        hoveredRow = clamped

        if let oldView = visibleRowView(forEntryIndex: oldHover) {
            oldView.setRowInteractiveState(
                isSelected: oldHover == selectedRow,
                isHovered: false,
                animated: animated
            )
        }
        if let newView = visibleRowView(forEntryIndex: clamped) {
            newView.setRowInteractiveState(
                isSelected: clamped == selectedRow,
                isHovered: true,
                animated: animated
            )
        }
        onHoverRowChanged?(clamped)
    }

    public func clearHover() {
        setHoveredRow(-1, animated: false)
    }

    /// Releases cached CoreAnimation backing bitmaps from pooled rows during idle maintenance
    /// while keeping the row views allocated for instant ~2–5 ms re-show.
    func purgeTransientBackings() {
        for rowView in rowPool {
            rowView.prepareForReuse()
            rowView.isHidden = true
        }
    }

    public func setScrollOffset(_ newOffset: Int) {
        let clamped = min(max(0, newOffset), maxScrollOffset)
        guard clamped != scrollOffset else { return }
        scrollOffset = clamped
        bindVisibleSlots()
        layoutSlotsAndScrollbar()
    }

    /// Returns the pooled `FolderCellView` currently bound to `entryIndex`, or `nil` if scrolled out of view.
    public func visibleRowView(forEntryIndex entryIndex: Int) -> FolderCellView? {
        guard entryIndex >= 0, entryIndex < entries.count else { return nil }
        let slot = entryIndex - scrollOffset
        guard slot >= 0, slot < visibleSlotCount, slot < rowPool.count else { return nil }
        let view = rowPool[slot]
        return view.isHidden ? nil : view
    }

    /// Returns the frame (in `self`'s flipped coordinates) of a currently visible entry, or `nil` if offscreen.
    public func rectForVisibleEntry(at entryIndex: Int) -> NSRect? {
        visibleRowView(forEntryIndex: entryIndex)?.frame
    }

    public func refreshAppearance() {
        applyScrollbarAppearance()
        for slot in rowPool where !slot.isHidden {
            slot.viewDidChangeEffectiveAppearance()
        }
    }

    public func refreshVisibleRowStates(animated: Bool = false) {
        let count = visibleSlotCount
        for slot in 0..<count where slot < rowPool.count {
            let entryIndex = scrollOffset + slot
            guard entryIndex < entries.count else { continue }
            rowPool[slot].setRowInteractiveState(
                isSelected: entryIndex == selectedRow,
                isHovered: entryIndex == hoveredRow,
                animated: animated
            )
        }
    }

    // MARK: Layout & Tracking

    public override func layout() {
        super.layout()
        layoutSlotsAndScrollbar()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    public override func updateTrackingAreas() {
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

    public override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let rowIndex = entryIndex(at: point)
        setHoveredRow(rowIndex, animated: true)
        for rowView in rowPool where !rowView.isHidden {
            let localPt = rowView.convert(event.locationInWindow, from: nil)
            let isOverStar = rowView.favoriteStarButton.alphaValue > 0.01 && rowView.favoriteStarButton.frame.contains(localPt)
            rowView.favoriteStarButton.setExternalHovered(isOverStar)
        }
        super.mouseMoved(with: event)
    }

    public override func mouseExited(with event: NSEvent) {
        setHoveredRow(-1, animated: true)
        for rowView in rowPool {
            rowView.favoriteStarButton.setExternalHovered(false)
        }
        super.mouseExited(with: event)
    }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let superviewPoint = superview?.convert(event.locationInWindow, from: nil) ?? point
        if let hitView = hitTest(superviewPoint), isInsideEmbeddedControl(hitView) {
            super.mouseDown(with: event)
            return
        }

        let targetIndex = entryIndex(at: point)
        guard targetIndex >= 0, targetIndex < entries.count else {
            super.mouseDown(with: event)
            return
        }

        setSelectedRow(targetIndex, scrollToVisible: false)
        if let rowView = visibleRowView(forEntryIndex: targetIndex) {
            rowView.setPressed(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + FOSTheme.Motion.fastDuration) { [weak rowView] in
                rowView?.setPressed(false)
            }
        }
        onRowClicked?(targetIndex)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard entries.count > visibleSlotCount else {
            super.scrollWheel(with: event)
            return
        }

        let rawDelta = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY
            : (event.scrollingDeltaY * 18.0)
        guard rawDelta != 0 else { return }

        // Reset accumulator on direction reversal for responsive trackpad feel.
        if (accumulatedWheelDelta > 0 && rawDelta < 0) || (accumulatedWheelDelta < 0 && rawDelta > 0) {
            accumulatedWheelDelta = 0
        }
        accumulatedWheelDelta += rawDelta

        let stepThreshold = Self.rowStride * 0.55
        var deltaRows = 0
        while accumulatedWheelDelta <= -stepThreshold {
            deltaRows += 1
            accumulatedWheelDelta += stepThreshold
        }
        while accumulatedWheelDelta >= stepThreshold {
            deltaRows -= 1
            accumulatedWheelDelta -= stepThreshold
        }

        if deltaRows != 0 {
            setScrollOffset(scrollOffset + deltaRows)
            if let window {
                let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if bounds.contains(pt) {
                    setHoveredRow(entryIndex(at: pt), animated: false)
                }
            }
        }
    }

    func isInsideEmbeddedControl(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let node = current, node !== self {
            if let textField = node as? NSTextField, !textField.isEditable && !textField.isSelectable {
                current = node.superview
                continue
            }
            if node is NSControl || node is FOSLayerButton {
                return true
            }
            current = node.superview
        }
        return false
    }

    func entryIndex(at point: NSPoint) -> Int {
        guard !entries.isEmpty, bounds.contains(point) else { return -1 }
        let yInList = point.y - FOSTheme.listVerticalPadding
        guard yInList >= 0 else { return -1 }
        let stride = Self.rowStride
        let slot = Int(floor(yInList / stride))
        let offsetInSlot = yInList - CGFloat(slot) * stride
        guard slot >= 0, slot < visibleSlotCount, offsetInSlot <= FOSTheme.rowHeight else {
            return -1
        }
        let index = scrollOffset + slot
        return (index >= 0 && index < entries.count) ? index : -1
    }

    // MARK: Internal Pool Management

    private func ensurePoolCapacity(_ needed: Int) {
        let target = min(needed, Self.maxPoolCapacity)
        while rowPool.count < target {
            let rowView = FolderCellView(frame: .zero)
            rowView.isHidden = true
            rowView.onToggleFavorite = { [weak self] url in
                self?.onToggleFavorite?(url)
            }
            rowView.onActivateEntry = { [weak self] entry in
                guard let self, let idx = self.entries.firstIndex(where: { $0.entry.id == entry.id }) else {
                    return
                }
                self.setSelectedRow(idx, scrollToVisible: false)
                self.onRowClicked?(idx)
            }
            addSubview(rowView)
            rowPool.append(rowView)
        }
    }

    private func bindVisibleSlots() {
        let count = visibleSlotCount
        for slot in 0..<rowPool.count {
            let rowView = rowPool[slot]
            let entryIndex = scrollOffset + slot
            if slot < count, entryIndex < entries.count {
                let scored = entries[entryIndex]
                let isFav = favoritePaths.contains(scored.entry.path) || scored.entry.source == .favorite
                rowView.isHidden = false
                rowView.configure(
                    with: scored,
                    rowIndex: entryIndex,
                    isFavorite: isFav,
                    isSelected: entryIndex == selectedRow,
                    isHovered: entryIndex == hoveredRow
                )
            } else {
                if !rowView.isHidden {
                    rowView.prepareForReuse()
                    rowView.isHidden = true
                }
            }
        }
    }

    private func layoutSlotsAndScrollbar() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0 else { return }

        let count = visibleSlotCount
        let stride = Self.rowStride
        let topPad = FOSTheme.listVerticalPadding
        for slot in 0..<count where slot < rowPool.count {
            let y = topPad + CGFloat(slot) * stride
            let frame = NSRect(x: 0, y: y, width: w, height: FOSTheme.rowHeight)
            let rowView = rowPool[slot]
            let frameChanged = (rowView.frame != frame)
            if frameChanged {
                rowView.frame = frame
            }
            if frameChanged || rowView.needsLayout {
                rowView.layout()
                rowView.needsLayout = false
            }
        }

        // Lightweight 3pt virtual scrollbar CALayer when entries exceed visible window.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let total = entries.count
        if total > count && count > 0 && h > 16 {
            scrollbarLayer.isHidden = false
            let trackInset: CGFloat = 6
            let trackHeight = max(16, h - trackInset * 2)
            let fraction = CGFloat(count) / CGFloat(total)
            let thumbHeight = max(20, (trackHeight * fraction).rounded())
            let maxOffset = max(1, total - count)
            let progress = CGFloat(scrollOffset) / CGFloat(maxOffset)
            let thumbY = trackInset + progress * (trackHeight - thumbHeight)
            scrollbarLayer.frame = CGRect(
                x: w - 5,
                y: thumbY.rounded(),
                width: 3,
                height: thumbHeight
            )
        } else {
            scrollbarLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func adjustScrollOffsetToReveal(_ index: Int) {
        let count = max(1, visibleSlotCount)
        if index < scrollOffset {
            scrollOffset = index
        } else if index >= scrollOffset + count {
            scrollOffset = index - count + 1
        }
        scrollOffset = min(max(0, scrollOffset), maxScrollOffset)
    }

    private func applyScrollbarAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
            scrollbarLayer.backgroundColor = isDark
                ? NSColor.white.withAlphaComponent(0.24).cgColor
                : NSColor.black.withAlphaComponent(0.20).cgColor
        }
        CATransaction.commit()
    }
}
