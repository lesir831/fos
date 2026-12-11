import AppKit
import Foundation
import QuartzCore

// MARK: - Pure CALayer Icon View (Zero draw(_:) Backing Store)

/// Ultra-lightweight icon host backed directly by `CALayer.contents = CGImage` so AppKit never
/// allocates a raster `draw(_:)` backing store for small `16×16pt` icons.
@MainActor
final class LayerIconView: NSView {
    var cgImage: CGImage? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = cgImage
            CATransaction.commit()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.contentsScale = 2.0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}

// MARK: - Lightweight Manual-Layout Hint Item

@MainActor
private final class FooterHintItemView: NSView {
    let keycap: FOSKeycapView
    let captionLabel: NSTextField
    private static let spacing: CGFloat = 5

    init(keyText: String, caption: String) {
        self.keycap = FOSKeycapView(text: keyText, size: .mini)
        self.keycap.look = .flat
        self.captionLabel = NSTextField(labelWithString: caption)
        super.init(frame: .zero)

        captionLabel.font = FOSTheme.footerHintFont
        captionLabel.textColor = .tertiaryLabelColor
        captionLabel.lineBreakMode = .byClipping

        addSubview(keycap)
        addSubview(captionLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: NSSize {
        let capSize = keycap.intrinsicContentSize
        let lblSize = captionLabel.intrinsicContentSize
        let lblW = lblSize.width == NSView.noIntrinsicMetric ? 0 : ceil(lblSize.width)
        let lblH = lblSize.height == NSView.noIntrinsicMetric ? 14 : ceil(lblSize.height)
        return NSSize(
            width: ceil(capSize.width) + Self.spacing + lblW,
            height: max(capSize.height, lblH)
        )
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let capSize = keycap.intrinsicContentSize
        keycap.frame = NSRect(
            x: 0,
            y: ((h - capSize.height) / 2.0).rounded(),
            width: ceil(capSize.width),
            height: capSize.height
        )
        let lblSize = captionLabel.intrinsicContentSize
        let lblW = ceil(lblSize.width)
        let lblH = ceil(lblSize.height)
        captionLabel.frame = NSRect(
            x: keycap.frame.maxX + Self.spacing,
            y: ((h - lblH) / 2.0).rounded(),
            width: lblW,
            height: lblH
        )
    }
}

// MARK: - Floating Bar Footer View

/// Persistent `34pt` footer (manual frame layout, zero Auto Layout constraints, zero SF Symbols,
/// zero synchronous IconServices XPC on dialog appear).
@MainActor
public final class FloatingBarFooterView: NSView {
    public private(set) var statusMessage: String?
    public private(set) var statusIsError: Bool = false
    public private(set) var dialogContextText: String = ""

    public var isShowingStatusToast: Bool {
        statusMessage != nil
    }

    var isHintsContainerHidden: Bool { restingContainer.isHidden }
    var isToastContainerHidden: Bool { toastContainer.isHidden }
    var toastText: String { toastLabel.stringValue }
    var toastTone: FOSStatusChipView.Tone { statusMessage == nil ? .neutral : (statusIsError ? .error : .accent) }
    var isContextIconVisible: Bool { !contextIconView.isHidden && contextIconView.cgImage != nil }
    var isFavoriteHintHidden: Bool { favoriteHintView.isHidden }
    var isEnterHintHidden: Bool { enterHintView.isHidden }
    var hostIconView: NSView { contextIconView }
    var contextTextField: NSTextField { contextLabel }
    var trailingHintsStack: NSView { hintsContainer }

    private let restingContainer = NSView()
    private let contextIconView = LayerIconView()
    private let contextLabel = NSTextField(labelWithString: "")
    private let hintsContainer = NSView()
    private let enterHintView: FooterHintItemView
    private let favoriteHintView: FooterHintItemView
    private let escHintView: FooterHintItemView
    private var hasEntries: Bool = true

    private let toastContainer = NSView()
    private let toastIconView = LayerIconView()
    private let toastLabel = NSTextField(labelWithString: "")

    private var currentDialog: OpenSaveDialogInfo?
    private var hostIconGeneration: UInt64 = 0
    private var transitionGeneration: UInt64 = 0

    public override init(frame frameRect: NSRect) {
        self.enterHintView = FooterHintItemView(keyText: "↵", caption: "跳转")
        self.favoriteHintView = FooterHintItemView(keyText: "⌘D", caption: "收藏")
        self.escHintView = FooterHintItemView(keyText: "esc", caption: "关闭")
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: FOSTheme.footerBarHeight)
    }

    // MARK: Public API

    public func updateDialogContext(_ dialog: OpenSaveDialogInfo?) {
        currentDialog = dialog
        hostIconGeneration &+= 1
        let generation = hostIconGeneration

        guard let dialog else {
            dialogContextText = ""
            contextLabel.stringValue = ""
            contextIconView.cgImage = nil
            contextIconView.isHidden = true
            setAccessibilityLabel("快捷键提示")
            return
        }

        let kindText: String
        switch dialog.dialogKind {
        case .open: kindText = "打开"
        case .save: kindText = "保存"
        case .unknown: kindText = "对话框"
        }
        if let appName = dialog.appName, !appName.isEmpty {
            dialogContextText = "\(kindText) · \(appName)"
        } else {
            dialogContextText = kindText
        }
        contextLabel.stringValue = dialogContextText

        let iconSide = FOSTheme.Metrics.footerContextIconSize
        let resolvedPID = dialog.hostAppPID ?? dialog.pid
        if let cached = AppIconCache.shared.cachedHostIconCGImage(
            bundleID: dialog.appBundleID,
            pid: resolvedPID,
            side: iconSide
        ) {
            contextIconView.cgImage = cached
            contextIconView.isHidden = false
        } else {
            // Instant frame-0 monogram placeholder (<0.05ms, zero IconServices XPC),
            // upgraded asynchronously once the real app icon is rasterized off-main.
            contextIconView.cgImage = AppIconCache.shared.placeholderHostIconCGImage(
                appName: dialog.appName,
                side: iconSide
            )
            contextIconView.isHidden = (contextIconView.cgImage == nil)

            AppIconCache.shared.resolveHostIconAsync(
                bundleID: dialog.appBundleID,
                pid: resolvedPID,
                side: iconSide
            ) { [weak self] resolvedCG in
                guard let self, self.hostIconGeneration == generation else { return }
                if let resolvedCG {
                    self.contextIconView.cgImage = resolvedCG
                    self.contextIconView.isHidden = false
                }
            }
        }
        setAccessibilityLabel("当前对话框：\(dialogContextText)")
        needsLayout = true
    }

    /// Row-dependent hints (`↵ 跳转`, `⌘D 收藏`) only make sense when there is something to act on.
    public func setHasEntries(_ hasEntries: Bool) {
        guard self.hasEntries != hasEntries else { return }
        self.hasEntries = hasEntries
        enterHintView.isHidden = !hasEntries
        needsLayout = true
    }

    public func setStatusMessage(_ message: String?, isError: Bool) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMessage = (trimmed?.isEmpty == false) ? trimmed : nil

        let wasShowingToast = (statusMessage != nil)
        statusMessage = resolvedMessage
        statusIsError = resolvedMessage != nil ? isError : false

        toastLabel.stringValue = resolvedMessage ?? ""
        toastContainer.setAccessibilityLabel(resolvedMessage)
        applyAppearance()

        let shouldShowToast = (resolvedMessage != nil)
        guard wasShowingToast != shouldShowToast else {
            restingContainer.isHidden = shouldShowToast
            restingContainer.alphaValue = shouldShowToast ? 0.0 : 1.0
            toastContainer.isHidden = !shouldShowToast
            toastContainer.alphaValue = shouldShowToast ? 1.0 : 0.0
            return
        }

        transitionToToastVisible(shouldShowToast)
    }

    public func refreshAppearance() {
        applyAppearance()
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        restingContainer.frame = bounds
        toastContainer.frame = bounds

        let inset = FOSTheme.Metrics.floatingContentInset
        let iconSide = FOSTheme.Metrics.footerContextIconSize
        let iconCenterX = FOSTheme.Metrics.floatingIconColumnCenterX
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading
        // Shift vertical center -1pt upward inside 34pt footer (minY >= 7pt above 16pt corners).
        let centerY = h / 2.0 - 1.0

        // Tuck away the lowest-priority hint on narrow bars or when empty.
        let hideFavoriteHint = w < 440 || !hasEntries
        if favoriteHintView.isHidden != hideFavoriteHint {
            favoriteHintView.isHidden = hideFavoriteHint
        }
        enterHintView.isHidden = !hasEntries

        // Layout visible trailing hints right-to-left inside hintsContainer.
        let visibleHints = [enterHintView, favoriteHintView, escHintView].filter { !$0.isHidden }
        let hintSpacing: CGFloat = 12
        var totalHintsWidth: CGFloat = 0
        var maxHintHeight: CGFloat = 17
        for (idx, item) in visibleHints.enumerated() {
            let sz = item.intrinsicContentSize
            totalHintsWidth += sz.width
            if idx < visibleHints.count - 1 {
                totalHintsWidth += hintSpacing
            }
            maxHintHeight = max(maxHintHeight, sz.height)
        }
        let hintsOriginY = max(7.0, (centerY - maxHintHeight / 2.0).rounded())
        let hintsOriginX = max(textLeading + 40, w - inset - totalHintsWidth)
        hintsContainer.frame = NSRect(
            x: hintsOriginX,
            y: hintsOriginY,
            width: totalHintsWidth,
            height: maxHintHeight
        )
        var cursorX: CGFloat = 0
        for item in visibleHints {
            let sz = item.intrinsicContentSize
            item.frame = NSRect(
                x: cursorX,
                y: ((maxHintHeight - sz.height) / 2.0).rounded(),
                width: sz.width,
                height: sz.height
            )
            cursorX += sz.width + hintSpacing
        }

        // Host app icon (16×16pt, centerX = 28pt)
        contextIconView.frame = NSRect(
            x: (iconCenterX - iconSide / 2.0).rounded(),
            y: max(7.0, (centerY - iconSide / 2.0).rounded()),
            width: iconSide,
            height: iconSide
        )

        // Context label (visual leading X = 48pt)
        let leftInset = contextLabel.alignmentRectInsets.left
        let ctxHeight = ceil(contextLabel.intrinsicContentSize.height)
        let ctxX = textLeading - leftInset
        let ctxMaxX = max(ctxX + 20, hintsContainer.frame.minX - 12 + contextLabel.alignmentRectInsets.right)
        contextLabel.frame = NSRect(
            x: ctxX,
            y: max(7.0, (centerY - ctxHeight / 2.0).rounded()),
            width: ctxMaxX - ctxX,
            height: ctxHeight
        )

        // Toast container subviews
        let toastIconSide: CGFloat = 14
        toastIconView.frame = NSRect(
            x: (iconCenterX - toastIconSide / 2.0).rounded(),
            y: max(7.0, (centerY - toastIconSide / 2.0).rounded()),
            width: toastIconSide,
            height: toastIconSide
        )
        let toastLeftInset = toastLabel.alignmentRectInsets.left
        let toastHeight = ceil(toastLabel.intrinsicContentSize.height)
        let toastX = textLeading - toastLeftInset
        let toastMaxX = max(toastX + 20, w - inset + toastLabel.alignmentRectInsets.right)
        toastLabel.frame = NSRect(
            x: toastX,
            y: max(7.0, (centerY - toastHeight / 2.0).rounded()),
            width: toastMaxX - toastX,
            height: toastHeight
        )
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    // MARK: Setup

    private func setupView() {
        setAccessibilityRole(.group)
        setAccessibilityLabel("快捷键提示")

        toastContainer.isHidden = true
        toastContainer.alphaValue = 0.0
        toastContainer.setAccessibilityElement(true)
        toastContainer.setAccessibilityRole(.staticText)

        contextIconView.isHidden = true
        contextIconView.setAccessibilityElement(false)

        contextLabel.font = FOSTheme.Typography.quietCaption
        contextLabel.lineBreakMode = .byTruncatingTail

        hintsContainer.addSubview(enterHintView)
        hintsContainer.addSubview(favoriteHintView)
        hintsContainer.addSubview(escHintView)

        restingContainer.addSubview(contextIconView)
        restingContainer.addSubview(contextLabel)
        restingContainer.addSubview(hintsContainer)

        toastIconView.setAccessibilityElement(false)

        toastLabel.font = FOSTheme.Typography.quietCaption
        toastLabel.lineBreakMode = .byTruncatingTail

        toastContainer.addSubview(toastIconView)
        toastContainer.addSubview(toastLabel)

        addSubview(restingContainer)
        addSubview(toastContainer)

        applyAppearance()
    }

    private func transitionToToastVisible(_ showToast: Bool) {
        transitionGeneration &+= 1
        let generation = transitionGeneration
        let duration = FOSTheme.Motion.duration(FOSTheme.Motion.toastTransitionDuration)

        if duration <= 0 {
            restingContainer.isHidden = showToast
            restingContainer.alphaValue = showToast ? 0.0 : 1.0
            toastContainer.isHidden = !showToast
            toastContainer.alphaValue = showToast ? 1.0 : 0.0
            return
        }

        restingContainer.isHidden = false
        toastContainer.isHidden = false

        crossFade(restingContainer, to: showToast ? 0.0 : 1.0, duration: duration)
        crossFade(toastContainer, to: showToast ? 1.0 : 0.0, duration: duration)

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transitionGeneration == generation else { return }
                self.restingContainer.isHidden = showToast
                self.toastContainer.isHidden = !showToast
            }
        }
    }

    private func crossFade(_ view: NSView, to target: CGFloat, duration: TimeInterval) {
        view.wantsLayer = true
        let from = view.layer?.presentation()?.opacity ?? Float(view.alphaValue)
        view.alphaValue = target
        guard let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = Float(target)
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "fosFooterCrossFade")
    }

    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            contextLabel.textColor = .secondaryLabelColor
            if statusIsError {
                toastIconView.cgImage = FOSVectorGlyph.warningTriangle.cgImage(
                    size: 14,
                    tintColor: FOSTheme.errorAccentColor
                )
                toastLabel.textColor = .labelColor
            } else {
                toastIconView.cgImage = FOSVectorGlyph.arrowForwardCircle.cgImage(
                    size: 14,
                    tintColor: FOSTheme.matchEmphasisColor
                )
                toastLabel.textColor = .secondaryLabelColor
            }
        }
    }
}
