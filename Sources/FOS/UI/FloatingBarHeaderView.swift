import AppKit
import Foundation
import QuartzCore

// MARK: - Lightweight CoreAnimation Arc Spinner (Zero NSProgressIndicator / CoreUI)

/// Ultra-lightweight `14×14pt` rotating arc spinner backed by a single `CAShapeLayer`
/// (zero `NSProgressIndicator` CoreUI assets or AppKit timer churn).
@MainActor
private final class LeanSpinnerView: NSView {
    private let arcLayer = CAShapeLayer()
    private var isAnimating = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        arcLayer.fillColor = NSColor.clear.cgColor
        arcLayer.lineWidth = 1.6
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0.0
        arcLayer.strokeEnd = 0.72
        layer?.addSublayer(arcLayer)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arcLayer.frame = bounds
        let insetRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        if insetRect.width > 0 && insetRect.height > 0 {
            arcLayer.path = CGPath(ellipseIn: insetRect, transform: nil)
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            arcLayer.strokeColor = NSColor.secondaryLabelColor.cgColor
        }
        CATransaction.commit()
    }

    func startAnimating() {
        guard !isAnimating else { return }
        isAnimating = true
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0.0
        spin.toValue = -CGFloat.pi * 2.0
        spin.duration = 0.85
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        arcLayer.add(spin, forKey: "fosSpinnerRotation")
    }

    func stopAnimating() {
        guard isAnimating else { return }
        isAnimating = false
        arcLayer.removeAnimation(forKey: "fosSpinnerRotation")
    }
}

// MARK: - Borderless Transparent Search Field

/// Borderless search field accepting first-mouse clicks cleanly in a non-activating floating panel,
/// paired with `FloatingBarPanel`'s lazy `TransparentFieldEditor` for defense-in-depth zero-box rendering.
@MainActor
final class QuickJumpSearchField: NSTextField {
    var onFocusStateChanged: ((Bool) -> Void)?
    /// Prevents AppKit from auto-focusing the search field (and eagerly allocating
    /// `TransparentFieldEditor` / TextKit 2) during passive non-activating `orderFrontRegardless()`.
    /// Enabled automatically on user click (`mouseDown`) or explicit `focusSearchField()`.
    var allowsAutomaticFirstResponder: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureDefenseInDepth()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var acceptsFirstResponder: Bool {
        allowsAutomaticFirstResponder && super.acceptsFirstResponder
    }

    override var needsPanelToBecomeKey: Bool {
        true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        allowsAutomaticFirstResponder = true
        if let window, !window.isKeyWindow {
            window.makeKey()
        }
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let didBecome = super.becomeFirstResponder()
        if didBecome {
            enforceTransparentEditor()
            onFocusStateChanged?(true)
        }
        return didBecome
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusStateChanged?(false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configureDefenseInDepth()
        enforceTransparentEditor()
    }

    private func configureDefenseInDepth() {
        identifier = NSUserInterfaceItemIdentifier("FOSQuickJumpSearchField")
        isBordered = false
        isBezeled = false
        drawsBackground = false
        backgroundColor = .clear
        focusRingType = .none
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    func enforceTransparentEditor() {
        if let transparentEditor = currentEditor() as? TransparentFieldEditor {
            transparentEditor.configureTransparency()
            transparentEditor.clearEnclosingClipViews()
        } else if let editor = currentEditor() as? NSTextView {
            editor.drawsBackground = false
            editor.backgroundColor = .clear
            editor.insertionPointColor = .controlAccentColor
            if let clipView = editor.superview as? NSClipView {
                clipView.drawsBackground = false
                clipView.backgroundColor = .clear
            }
        }
    }
}

// MARK: - Floating Bar Header View

/// Top `52pt` search header for the ultra-lean floating quick-jump bar (manual frame layout,
/// zero Auto Layout constraints, zero `NSStackView`, zero SF Symbols / CoreSVG).
@MainActor
public final class FloatingBarHeaderView: NSView {
    // MARK: Callbacks

    public var onQueryChanged: ((String) -> Void)?
    public var onClearQuery: (() -> Void)?
    public var onRefresh: (() -> Void)?
    public var onPreferences: (() -> Void)?

    // MARK: Public State & Exposed Control

    public var searchField: NSTextField { quickSearchField }
    public private(set) var isLoading: Bool = false
    public private(set) var currentQuery: String = ""

    static let placeholderText = "搜索已打开的文件夹"

    var isClearButtonHidden: Bool { clearQueryButton.isHidden }
    /// The magnifier steps up from tertiary to secondary ink while focused or holding a query.
    var isSearchIconAccented: Bool { isSearchFocused || !currentQuery.isEmpty }
    var searchIconImageView: NSImageView { searchIconView }
    var refreshControl: FOSHoverPillButton { refreshButton }
    var preferencesControl: FOSHoverPillButton { preferencesButton }

    /// Visual icon bounds of the preferences gear glyph converted into `self`'s coordinate space.
    var preferencesGlyphFrameInHeader: NSRect {
        if let buttonCell = preferencesButton.cell as? NSButtonCell {
            let imageRect = buttonCell.imageRect(forBounds: preferencesButton.bounds)
            if !imageRect.isEmpty {
                return convert(imageRect, from: preferencesButton)
            }
        }
        return preferencesButton.frame.insetBy(dx: 6, dy: 6)
    }

    // MARK: Subviews

    private let searchIconView = NSImageView()
    private let loadingSpinner = LeanSpinnerView()
    private let quickSearchField = QuickJumpSearchField()
    private let clearQueryButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)
    private let refreshButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)
    private let preferencesButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)

    private var isSearchFocused: Bool = false

    // MARK: Init

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: FOSTheme.searchHeaderHeight)
    }

    // MARK: Public API

    public func setQueryText(_ query: String) {
        currentQuery = query
        if quickSearchField.stringValue != query {
            quickSearchField.stringValue = query
        }
        let shouldHideClear = query.isEmpty
        if clearQueryButton.isHidden != shouldHideClear {
            clearQueryButton.isHidden = shouldHideClear
            needsLayout = true
        }
        updateSearchIconTint()
    }

    public func setLoading(_ loading: Bool) {
        isLoading = loading
        if loading {
            searchIconView.isHidden = true
            loadingSpinner.isHidden = false
            loadingSpinner.startAnimating()
        } else {
            loadingSpinner.stopAnimating()
            loadingSpinner.isHidden = true
            searchIconView.isHidden = false
        }
        refreshButton.isEnabled = !loading
    }

    public func focusSearchField() {
        quickSearchField.allowsAutomaticFirstResponder = true
        window?.makeFirstResponder(quickSearchField)
        quickSearchField.enforceTransparentEditor()
        if let editor = quickSearchField.currentEditor() {
            editor.selectedRange = NSRange(location: quickSearchField.stringValue.utf16.count, length: 0)
        }
        isSearchFocused = (window?.firstResponder === quickSearchField.currentEditor()) || (window?.firstResponder === quickSearchField)
        updateSearchIconTint()
    }

    public func disarmAutomaticSearchFocus() {
        quickSearchField.allowsAutomaticFirstResponder = false
        isSearchFocused = false
        updateSearchIconTint()
    }

    public func refreshAppearance() {
        applyAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    // MARK: Manual Frame Layout

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let inset = FOSTheme.Metrics.floatingContentInset
        let iconCenterX = FOSTheme.Metrics.floatingIconColumnCenterX
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading

        // Magnifier (16×16pt, centerX = 28pt)
        let iconSide: CGFloat = 16
        searchIconView.frame = NSRect(
            x: (iconCenterX - iconSide / 2.0).rounded(),
            y: ((h - iconSide) / 2.0).rounded(),
            width: iconSide,
            height: iconSide
        )

        let spinnerSide: CGFloat = 14
        loadingSpinner.frame = NSRect(
            x: (iconCenterX - spinnerSide / 2.0).rounded(),
            y: ((h - spinnerSide) / 2.0).rounded(),
            width: spinnerSide,
            height: spinnerSide
        )

        // Trailing action buttons: 28pt button has 6pt internal hover margin around its 16pt gear glyph
        // -> visual gear glyph maxX = width - 16pt.
        let actionSide: CGFloat = 28
        let actionY = ((h - actionSide) / 2.0).rounded()
        let prefsX = w - (inset - 6) - actionSide
        preferencesButton.frame = NSRect(x: prefsX, y: actionY, width: actionSide, height: actionSide)

        let refreshX = prefsX - 2 - actionSide
        refreshButton.frame = NSRect(x: refreshX, y: actionY, width: actionSide, height: actionSide)

        let trailingLeftEdge: CGFloat
        if !clearQueryButton.isHidden {
            let clearSide: CGFloat = 22
            let clearX = refreshX - 6 - clearSide
            clearQueryButton.frame = NSRect(
                x: clearX,
                y: ((h - clearSide) / 2.0).rounded(),
                width: clearSide,
                height: clearSide
            )
            trailingLeftEdge = clearX
        } else {
            trailingLeftEdge = refreshX
        }

        // Search text visual leading (X = 48pt) accounts for NSTextField's 2pt alignmentRectInsets.left.
        let leftInset = quickSearchField.alignmentRectInsets.left
        let fieldHeight = min(h - 8, max(24, ceil(quickSearchField.intrinsicContentSize.height)))
        let fieldX = textLeading - leftInset
        let fieldRight = max(fieldX + 40, trailingLeftEdge - 8)
        quickSearchField.frame = NSRect(
            x: fieldX,
            y: ((h - fieldHeight) / 2.0).rounded(),
            width: fieldRight - fieldX,
            height: fieldHeight
        )
    }

    // MARK: Setup

    private func setupView() {
        searchIconView.imageScaling = .scaleProportionallyDown
        searchIconView.setAccessibilityElement(false)

        loadingSpinner.isHidden = true
        loadingSpinner.setAccessibilityLabel("正在刷新文件夹列表")

        quickSearchField.font = FOSTheme.searchFieldFont
        quickSearchField.textColor = .labelColor
        quickSearchField.placeholderString = Self.placeholderText
        quickSearchField.lineBreakMode = .byTruncatingTail
        quickSearchField.cell?.usesSingleLineMode = true
        quickSearchField.cell?.isScrollable = true
        quickSearchField.delegate = self
        quickSearchField.setAccessibilityLabel("搜索已打开的文件夹")
        quickSearchField.onFocusStateChanged = { [weak self] focused in
            guard let self else { return }
            self.isSearchFocused = focused
            self.updateSearchIconTint()
        }

        clearQueryButton.pillCornerRadius = 11
        clearQueryButton.configureVectorIcon(
            .xmarkCircleFill,
            pointSize: 13,
            tintColor: .tertiaryLabelColor,
            accessibilityLabel: "清除搜索关键词"
        )
        clearQueryButton.toolTip = "清除搜索 (Esc)"
        clearQueryButton.target = self
        clearQueryButton.action = #selector(handleClearClicked)
        clearQueryButton.isHidden = true

        refreshButton.pillCornerRadius = 7
        refreshButton.quietIdleTint = true
        refreshButton.configureVectorIcon(.refreshArrows, pointSize: 13, accessibilityLabel: "刷新已打开的文件夹")
        refreshButton.toolTip = "刷新 (⌘R)"
        refreshButton.target = self
        refreshButton.action = #selector(handleRefreshClicked)

        preferencesButton.pillCornerRadius = 7
        preferencesButton.quietIdleTint = true
        preferencesButton.configureVectorIcon(.gear, pointSize: 14, accessibilityLabel: "打开偏好设置")
        preferencesButton.toolTip = "偏好设置 (⌘,)"
        preferencesButton.target = self
        preferencesButton.action = #selector(handlePreferencesClicked)

        addSubview(searchIconView)
        addSubview(loadingSpinner)
        addSubview(quickSearchField)
        addSubview(clearQueryButton)
        addSubview(refreshButton)
        addSubview(preferencesButton)

        applyAppearance()
    }

    private func applyAppearance() {
        loadingSpinner.applyAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            updateSearchIconTint()
            quickSearchField.placeholderAttributedString = NSAttributedString(
                string: Self.placeholderText,
                attributes: [
                    .font: FOSTheme.searchFieldFont,
                    .foregroundColor: NSColor.tertiaryLabelColor
                ]
            )
        }
    }

    private func updateSearchIconTint() {
        let tint: NSColor = isSearchIconAccented ? .secondaryLabelColor : .tertiaryLabelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            searchIconView.image = FOSVectorGlyph.magnifyingGlass.nsImage(size: 16, tintColor: tint)
        }
    }

    // MARK: Actions

    @objc private func handleClearClicked() {
        onClearQuery?()
    }

    @objc private func handleRefreshClicked() {
        onRefresh?()
    }

    @objc private func handlePreferencesClicked() {
        onPreferences?()
    }
}

// MARK: - NSTextFieldDelegate

extension FloatingBarHeaderView: NSTextFieldDelegate {
    public func controlTextDidChange(_ obj: Notification) {
        let text = quickSearchField.stringValue
        currentQuery = text
        let shouldHideClear = text.isEmpty
        if clearQueryButton.isHidden != shouldHideClear {
            clearQueryButton.isHidden = shouldHideClear
            needsLayout = true
        }
        updateSearchIconTint()
        onQueryChanged?(text)
    }
}
