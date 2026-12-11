import AppKit
import Foundation

// MARK: - Borderless Transparent Search Field

/// Borderless search field accepting first-mouse clicks cleanly in a non-activating floating panel,
/// paired with `FloatingBarPanel`'s `TransparentFieldEditor` for defense-in-depth zero-box rendering.
@MainActor
final class QuickJumpSearchField: NSTextField {
    var onFocusStateChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureDefenseInDepth()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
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

/// Top `52pt` search header for the floating quick-jump bar (v3).
///
/// Large, light `18pt` search text behind a quiet tertiary magnifier (swapped for a small spinner while
/// refreshing), a query-conditional clear glyph, and faint refresh / settings icon buttons that only
/// show a pill on hover. No count chip — the list itself is the count.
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
    private let loadingIndicator = NSProgressIndicator()
    private let quickSearchField = QuickJumpSearchField()
    private let clearQueryButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)
    private let refreshButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)
    private let preferencesButton = FOSHoverPillButton(style: .iconOnly, tracksOutsideKeyWindow: true)
    private let trailingStack = NSStackView()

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
        clearQueryButton.isHidden = query.isEmpty
        updateSearchIconTint()
    }

    public func setLoading(_ loading: Bool) {
        isLoading = loading
        if loading {
            searchIconView.isHidden = true
            loadingIndicator.isHidden = false
            loadingIndicator.startAnimation(nil)
        } else {
            loadingIndicator.stopAnimation(nil)
            loadingIndicator.isHidden = true
            searchIconView.isHidden = false
        }
        refreshButton.isEnabled = !loading
    }

    public func focusSearchField() {
        window?.makeFirstResponder(quickSearchField)
        quickSearchField.enforceTransparentEditor()
        if let editor = quickSearchField.currentEditor() {
            editor.selectedRange = NSRange(location: quickSearchField.stringValue.utf16.count, length: 0)
        }
        isSearchFocused = (window?.firstResponder === quickSearchField.currentEditor()) || (window?.firstResponder === quickSearchField)
        updateSearchIconTint()
    }

    public func refreshAppearance() {
        applyAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    // MARK: Setup

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false

        searchIconView.imageScaling = .scaleProportionallyDown
        searchIconView.setAccessibilityElement(false)
        searchIconView.translatesAutoresizingMaskIntoConstraints = false

        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isDisplayedWhenStopped = false
        loadingIndicator.isHidden = true
        loadingIndicator.setAccessibilityLabel("正在刷新文件夹列表")
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false

        quickSearchField.font = FOSTheme.searchFieldFont
        quickSearchField.textColor = .labelColor
        quickSearchField.placeholderString = Self.placeholderText
        quickSearchField.lineBreakMode = .byTruncatingTail
        quickSearchField.cell?.usesSingleLineMode = true
        quickSearchField.cell?.isScrollable = true
        quickSearchField.delegate = self
        quickSearchField.setAccessibilityLabel("搜索已打开的文件夹")
        quickSearchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        quickSearchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        quickSearchField.translatesAutoresizingMaskIntoConstraints = false
        quickSearchField.onFocusStateChanged = { [weak self] focused in
            guard let self else { return }
            self.isSearchFocused = focused
            self.updateSearchIconTint()
        }

        clearQueryButton.pillCornerRadius = 11
        clearQueryButton.configureIcon(
            "xmark.circle.fill",
            pointSize: 14,
            weight: .regular,
            tintColor: .tertiaryLabelColor,
            accessibilityLabel: "清除搜索关键词"
        )
        clearQueryButton.toolTip = "清除搜索 (Esc)"
        clearQueryButton.target = self
        clearQueryButton.action = #selector(handleClearClicked)
        clearQueryButton.isHidden = true

        for (button, symbol, label, tip, selector) in [
            (refreshButton, "arrow.clockwise", "刷新已打开的文件夹", "刷新 (⌘R)", #selector(handleRefreshClicked)),
            (preferencesButton, "gearshape", "打开偏好设置", "偏好设置 (⌘,)", #selector(handlePreferencesClicked))
        ] {
            button.pillCornerRadius = 7
            button.quietIdleTint = true
            button.configureIcon(symbol, pointSize: 13, weight: .regular, accessibilityLabel: label)
            button.toolTip = tip
            button.target = self
            button.action = selector
        }

        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 2
        trailingStack.detachesHiddenViews = true
        trailingStack.setHuggingPriority(.required, for: .horizontal)
        trailingStack.setHuggingPriority(.defaultHigh, for: .vertical)
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.addArrangedSubview(clearQueryButton)
        trailingStack.addArrangedSubview(refreshButton)
        trailingStack.addArrangedSubview(preferencesButton)
        trailingStack.setCustomSpacing(6, after: clearQueryButton)

        addSubview(searchIconView)
        addSubview(loadingIndicator)
        addSubview(quickSearchField)
        addSubview(trailingStack)

        let inset = FOSTheme.Metrics.floatingContentInset
        let iconCenterX = FOSTheme.Metrics.floatingIconColumnCenterX
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FOSTheme.searchHeaderHeight),

            // Magnifier (16x16pt, minX = 20, centerX = 28) centers dead-on over 24pt folder icons & 16pt footer icon.
            searchIconView.centerXAnchor.constraint(equalTo: leadingAnchor, constant: iconCenterX),
            searchIconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            searchIconView.widthAnchor.constraint(equalToConstant: 16),
            searchIconView.heightAnchor.constraint(equalToConstant: 16),

            loadingIndicator.centerXAnchor.constraint(equalTo: searchIconView.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: searchIconView.centerYAnchor),
            loadingIndicator.widthAnchor.constraint(equalToConstant: 14),
            loadingIndicator.heightAnchor.constraint(equalToConstant: 14),

            // Search text leading (X = 48pt) aligns vertically with row title/path and footer context label.
            quickSearchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textLeading),
            quickSearchField.centerYAnchor.constraint(equalTo: centerYAnchor),
            quickSearchField.trailingAnchor.constraint(equalTo: trailingStack.leadingAnchor, constant: -8),

            clearQueryButton.widthAnchor.constraint(equalToConstant: 22),
            clearQueryButton.heightAnchor.constraint(equalToConstant: 22),

            refreshButton.widthAnchor.constraint(equalToConstant: 28),
            refreshButton.heightAnchor.constraint(equalToConstant: 28),

            preferencesButton.widthAnchor.constraint(equalToConstant: 28),
            preferencesButton.heightAnchor.constraint(equalToConstant: 28),

            // 28pt button has 6pt internal hover margin around its 16pt gear glyph -> visual glyph maxX = width - 16pt.
            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(inset - 6)),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        applyAppearance()
    }

    private func applyAppearance() {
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
            searchIconView.image = FOSTheme.symbolImage(
                "magnifyingglass",
                pointSize: 15,
                weight: .regular,
                tintColor: tint
            )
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
        clearQueryButton.isHidden = text.isEmpty
        updateSearchIconTint()
        onQueryChanged?(text)
    }
}
