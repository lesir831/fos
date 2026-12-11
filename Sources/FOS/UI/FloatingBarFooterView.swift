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

// MARK: - Pure CALayer Hint Item (Zero NSView, Zero NSTextField, Zero _NSViewLayoutAux)

@MainActor
private final class FooterHintLayerItem {
    let containerLayer = CALayer()
    private let capLayer = CALayer()
    private let keyTextLayer = CATextLayer()
    private let captionTextLayer = CATextLayer()

    let keyText: String
    let caption: String
    let capWidth: CGFloat
    let capHeight: CGFloat = 17
    let captionWidth: CGFloat
    let captionHeight: CGFloat
    let totalWidth: CGFloat
    private static let spacing: CGFloat = 5
    private static let keyHeight: CGFloat = 12

    var isHidden: Bool {
        get { containerLayer.isHidden }
        set { containerLayer.isHidden = newValue }
    }

    init(keyText: String, caption: String) {
        self.keyText = keyText
        self.caption = caption

        let keyFont = FOSKeycapView.Size.mini.font
        let keyW = ceil(FOSTheme.measureTextWidth(keyText, font: keyFont))
        self.capWidth = max(18, keyW + 9)

        let capFont = FOSTheme.footerHintFont
        self.captionWidth = ceil(FOSTheme.measureTextWidth(caption, font: capFont))
        self.captionHeight = max(13, ceil(capFont.ascender - capFont.descender + capFont.leading))
        self.totalWidth = capWidth + Self.spacing + captionWidth

        capLayer.cornerRadius = 4.5
        capLayer.cornerCurve = .continuous
        capLayer.masksToBounds = true
        containerLayer.addSublayer(capLayer)

        keyTextLayer.contentsScale = 2.0
        keyTextLayer.alignmentMode = .center
        keyTextLayer.isWrapped = false
        keyTextLayer.font = keyFont
        keyTextLayer.fontSize = keyFont.pointSize
        keyTextLayer.string = keyText
        capLayer.addSublayer(keyTextLayer)

        captionTextLayer.contentsScale = 2.0
        captionTextLayer.alignmentMode = .left
        captionTextLayer.isWrapped = false
        captionTextLayer.font = capFont
        captionTextLayer.fontSize = capFont.pointSize
        captionTextLayer.string = caption
        containerLayer.addSublayer(captionTextLayer)
    }

    func layout(originX: CGFloat, containerHeight: CGFloat) {
        containerLayer.frame = CGRect(x: originX, y: 0, width: totalWidth, height: containerHeight)
        let capY = ((containerHeight - capHeight) / 2.0).rounded()
        capLayer.frame = CGRect(x: 0, y: capY, width: capWidth, height: capHeight)
        keyTextLayer.frame = CGRect(
            x: 0,
            y: ((capHeight - Self.keyHeight) / 2.0).rounded(),
            width: capWidth,
            height: Self.keyHeight
        )
        captionTextLayer.frame = CGRect(
            x: capWidth + Self.spacing,
            y: ((containerHeight - captionHeight) / 2.0).rounded(),
            width: captionWidth,
            height: captionHeight
        )
    }

    func applyAppearance() {
        capLayer.backgroundColor = FOSTheme.flatKeycapFillColor.cgColor
        keyTextLayer.foregroundColor = NSColor.secondaryLabelColor.cgColor
        captionTextLayer.foregroundColor = NSColor.tertiaryLabelColor.cgColor
    }
}

// MARK: - Floating Bar Footer View

/// Persistent `34pt` footer built strictly with `CALayer` + `CATextLayer` (zero `NSTextField`,
/// zero Auto Layout constraints, zero SF Symbols, zero synchronous IconServices XPC on dialog appear).
@MainActor
public final class FloatingBarFooterView: NSView {
    public private(set) var statusMessage: String?
    public private(set) var statusIsError: Bool = false
    public private(set) var dialogContextText: String = ""

    public var isShowingStatusToast: Bool {
        statusMessage != nil
    }

    var isHintsContainerHidden: Bool { restingLayer.isHidden }
    var isToastContainerHidden: Bool { toastLayer.isHidden }
    var toastText: String { statusMessage ?? "" }
    var toastTone: FOSStatusChipView.Tone { statusMessage == nil ? .neutral : (statusIsError ? .error : .accent) }
    var isContextIconVisible: Bool { !contextIconLayer.isHidden && cachedContextIconCGImage != nil }
    var isFavoriteHintHidden: Bool { favoriteHintItem.isHidden }
    var isEnterHintHidden: Bool { enterHintItem.isHidden }
    var hostIconFrameInFooter: NSRect { contextIconLayer.frame }
    var contextLabelFrameInFooter: NSRect { contextTextLayer.frame }
    var trailingHintsFrameInFooter: NSRect { hintsLayer.frame }

    private let restingLayer = CALayer()
    private let contextIconLayer = CALayer()
    private var cachedContextIconCGImage: CGImage?
    private let contextTextLayer = CATextLayer()
    private let hintsLayer = CALayer()
    private let enterHintItem: FooterHintLayerItem
    private let favoriteHintItem: FooterHintLayerItem
    private let escHintItem: FooterHintLayerItem
    private var hasEntries: Bool = true

    private let toastLayer = CALayer()
    private let toastIconLayer = CALayer()
    private let toastTextLayer = CATextLayer()

    private var currentDialog: OpenSaveDialogInfo?
    private var hostIconGeneration: UInt64 = 0
    private var transitionGeneration: UInt64 = 0

    public override init(frame frameRect: NSRect) {
        self.enterHintItem = FooterHintLayerItem(keyText: "↵", caption: "跳转")
        self.favoriteHintItem = FooterHintLayerItem(keyText: "⌘D", caption: "收藏")
        self.escHintItem = FooterHintLayerItem(keyText: "esc", caption: "关闭")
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
            cachedContextIconCGImage = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contextTextLayer.string = ""
            contextIconLayer.contents = nil
            contextIconLayer.isHidden = true
            CATransaction.commit()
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

        let iconSide = FOSTheme.Metrics.footerContextIconSize
        let resolvedPID = dialog.hostAppPID ?? dialog.pid
        let initialCG: CGImage?
        var shouldResolveAsync = false
        if let cached = AppIconCache.shared.cachedHostIconCGImage(
            bundleID: dialog.appBundleID,
            pid: resolvedPID,
            side: iconSide
        ) {
            initialCG = cached
        } else {
            // Instant frame-0 monogram placeholder (<0.05ms, zero IconServices XPC),
            // upgraded asynchronously once the real app icon is rasterized off-main.
            initialCG = AppIconCache.shared.placeholderHostIconCGImage(
                appName: dialog.appName,
                side: iconSide
            )
            shouldResolveAsync = true
        }

        cachedContextIconCGImage = initialCG
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contextTextLayer.string = dialogContextText
        contextTextLayer.setNeedsDisplay()
        contextIconLayer.contents = initialCG
        contextIconLayer.isHidden = (initialCG == nil)
        CATransaction.commit()

        if shouldResolveAsync {
            AppIconCache.shared.resolveHostIconAsync(
                bundleID: dialog.appBundleID,
                pid: resolvedPID,
                side: iconSide
            ) { [weak self] resolvedCG in
                guard let self, self.hostIconGeneration == generation else { return }
                if let resolvedCG {
                    self.cachedContextIconCGImage = resolvedCG
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.contextIconLayer.contents = resolvedCG
                    self.contextIconLayer.isHidden = false
                    CATransaction.commit()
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        enterHintItem.isHidden = !hasEntries
        CATransaction.commit()
        needsLayout = true
    }

    public func setStatusMessage(_ message: String?, isError: Bool) {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMessage = (trimmed?.isEmpty == false) ? trimmed : nil

        let wasShowingToast = (statusMessage != nil)
        statusMessage = resolvedMessage
        statusIsError = resolvedMessage != nil ? isError : false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toastTextLayer.string = resolvedMessage ?? ""
        if resolvedMessage != nil {
            toastTextLayer.setNeedsDisplay()
        }
        CATransaction.commit()
        if let resolvedMessage {
            setAccessibilityLabel(resolvedMessage)
        } else if !dialogContextText.isEmpty {
            setAccessibilityLabel("当前对话框：\(dialogContextText)")
        } else {
            setAccessibilityLabel("快捷键提示")
        }
        applyAppearance()

        let shouldShowToast = (resolvedMessage != nil)
        guard wasShowingToast != shouldShowToast else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            restingLayer.isHidden = shouldShowToast
            restingLayer.opacity = shouldShowToast ? 0.0 : 1.0
            toastLayer.isHidden = !shouldShowToast
            toastLayer.opacity = shouldShowToast ? 1.0 : 0.0
            CATransaction.commit()
            return
        }

        transitionToToastVisible(shouldShowToast)
    }

    public func refreshAppearance() {
        applyAppearance()
    }

    func purgeTransientBackings() {
        cachedContextIconCGImage = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contextIconLayer.contents = nil
        contextTextLayer.string = nil
        contextTextLayer.contents = nil
        toastIconLayer.contents = nil
        toastTextLayer.string = nil
        toastTextLayer.contents = nil
        CATransaction.commit()
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let inset = FOSTheme.Metrics.floatingContentInset
        let iconSide = FOSTheme.Metrics.footerContextIconSize
        let iconCenterX = FOSTheme.Metrics.floatingIconColumnCenterX
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading
        // Shift vertical center +1pt upward in bottom-up AppKit coordinates inside 34pt footer
        // (matching legacy Auto Layout `-1` top-down offset; keeps minY >= 8pt above 16pt corners).
        let centerY = h / 2.0 + 1.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        restingLayer.frame = bounds
        toastLayer.frame = bounds

        // Tuck away the lowest-priority hint on narrow bars or when empty.
        let hideFavoriteHint = w < 440 || !hasEntries
        if favoriteHintItem.isHidden != hideFavoriteHint {
            favoriteHintItem.isHidden = hideFavoriteHint
        }
        enterHintItem.isHidden = !hasEntries

        // Layout visible trailing hints left-to-right inside hintsLayer.
        let visibleHints = [enterHintItem, favoriteHintItem, escHintItem].filter { !$0.isHidden }
        let hintSpacing: CGFloat = 12
        var totalHintsWidth: CGFloat = 0
        let maxHintHeight: CGFloat = 17
        for (idx, item) in visibleHints.enumerated() {
            totalHintsWidth += item.totalWidth
            if idx < visibleHints.count - 1 {
                totalHintsWidth += hintSpacing
            }
        }
        let hintsOriginY = max(7.0, (centerY - maxHintHeight / 2.0).rounded())
        let hintsOriginX = max(textLeading + 40, w - inset - totalHintsWidth)
        hintsLayer.frame = CGRect(
            x: hintsOriginX,
            y: hintsOriginY,
            width: totalHintsWidth,
            height: maxHintHeight
        )
        var cursorX: CGFloat = 0
        for item in visibleHints {
            item.layout(originX: cursorX, containerHeight: maxHintHeight)
            cursorX += item.totalWidth + hintSpacing
        }

        // Host app icon (16×16pt, centerX = 28pt)
        contextIconLayer.frame = CGRect(
            x: (iconCenterX - iconSide / 2.0).rounded(),
            y: max(7.0, (centerY - iconSide / 2.0).rounded()),
            width: iconSide,
            height: iconSide
        )

        // Context label (visual leading X = 48pt directly, clamped tightly to measured width)
        let captionFont = FOSTheme.Typography.quietCaption
        let ctxHeight = max(14, ceil(captionFont.ascender - captionFont.descender + captionFont.leading))
        let ctxMaxW = max(20, hintsLayer.frame.minX - 12 - textLeading)
        let ctxMeasuredW = ceil(FOSTheme.measureTextWidth(dialogContextText, font: captionFont)) + 4
        contextTextLayer.frame = CGRect(
            x: textLeading,
            y: max(7.0, (centerY - ctxHeight / 2.0).rounded()),
            width: dialogContextText.isEmpty ? 0 : min(ctxMaxW, ctxMeasuredW),
            height: ctxHeight
        )

        // Toast container layers (0 width when hidden/empty so zero backing bitmap is allocated)
        let toastIconSide: CGFloat = 14
        toastIconLayer.frame = CGRect(
            x: (iconCenterX - toastIconSide / 2.0).rounded(),
            y: max(7.0, (centerY - toastIconSide / 2.0).rounded()),
            width: toastIconSide,
            height: toastIconSide
        )
        let toastMaxW = max(20, w - inset - textLeading)
        let activeToast = statusMessage ?? ""
        let toastMeasuredW = activeToast.isEmpty ? 0 : (ceil(FOSTheme.measureTextWidth(activeToast, font: captionFont)) + 4)
        toastTextLayer.frame = CGRect(
            x: textLeading,
            y: max(7.0, (centerY - ctxHeight / 2.0).rounded()),
            width: min(toastMaxW, toastMeasuredW),
            height: ctxHeight
        )

        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    // MARK: Setup

    private func setupView() {
        wantsLayer = true
        setAccessibilityRole(.group)
        setAccessibilityLabel("快捷键提示")

        toastLayer.isHidden = true
        toastLayer.opacity = 0.0

        contextIconLayer.contentsGravity = .resizeAspect
        contextIconLayer.contentsScale = 2.0
        contextIconLayer.isHidden = true
        restingLayer.addSublayer(contextIconLayer)

        let captionFont = FOSTheme.Typography.quietCaption
        contextTextLayer.contentsScale = 2.0
        contextTextLayer.isWrapped = false
        contextTextLayer.truncationMode = .end
        contextTextLayer.font = captionFont
        contextTextLayer.fontSize = captionFont.pointSize
        restingLayer.addSublayer(contextTextLayer)

        hintsLayer.addSublayer(enterHintItem.containerLayer)
        hintsLayer.addSublayer(favoriteHintItem.containerLayer)
        hintsLayer.addSublayer(escHintItem.containerLayer)
        restingLayer.addSublayer(hintsLayer)

        toastIconLayer.contentsGravity = .resizeAspect
        toastIconLayer.contentsScale = 2.0
        toastLayer.addSublayer(toastIconLayer)

        toastTextLayer.contentsScale = 2.0
        toastTextLayer.isWrapped = false
        toastTextLayer.truncationMode = .end
        toastTextLayer.font = captionFont
        toastTextLayer.fontSize = captionFont.pointSize
        toastLayer.addSublayer(toastTextLayer)

        layer?.addSublayer(restingLayer)
        layer?.addSublayer(toastLayer)

        applyAppearance()
    }

    private func transitionToToastVisible(_ showToast: Bool) {
        transitionGeneration &+= 1
        let generation = transitionGeneration
        let duration = FOSTheme.Motion.duration(FOSTheme.Motion.toastTransitionDuration)

        if duration <= 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            restingLayer.isHidden = showToast
            restingLayer.opacity = showToast ? 0.0 : 1.0
            toastLayer.isHidden = !showToast
            toastLayer.opacity = showToast ? 1.0 : 0.0
            CATransaction.commit()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        restingLayer.isHidden = false
        toastLayer.isHidden = false
        CATransaction.commit()

        crossFade(restingLayer, to: showToast ? 0.0 : 1.0, duration: duration)
        crossFade(toastLayer, to: showToast ? 1.0 : 0.0, duration: duration)

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transitionGeneration == generation else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.restingLayer.isHidden = showToast
                self.toastLayer.isHidden = !showToast
                CATransaction.commit()
            }
        }
    }

    private func crossFade(_ targetLayer: CALayer, to target: Float, duration: TimeInterval) {
        let from = targetLayer.presentation()?.opacity ?? targetLayer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.opacity = target
        CATransaction.commit()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = target
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        targetLayer.add(fade, forKey: "fosFooterCrossFade")
    }

    private func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            contextTextLayer.foregroundColor = NSColor.secondaryLabelColor.cgColor
            enterHintItem.applyAppearance()
            favoriteHintItem.applyAppearance()
            escHintItem.applyAppearance()
            if statusIsError {
                toastIconLayer.contents = FOSVectorGlyph.warningTriangle.cgImage(
                    size: 14,
                    tintColor: FOSTheme.errorAccentColor
                )
                toastTextLayer.foregroundColor = NSColor.labelColor.cgColor
            } else {
                toastIconLayer.contents = FOSVectorGlyph.arrowForwardCircle.cgImage(
                    size: 14,
                    tintColor: FOSTheme.matchEmphasisColor
                )
                toastTextLayer.foregroundColor = NSColor.secondaryLabelColor.cgColor
            }
        }
        CATransaction.commit()
    }
}
