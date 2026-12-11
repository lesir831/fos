import AppKit
import Foundation
import QuartzCore

// MARK: - Internal Passthrough Helper

/// Non-interactive backing or chrome overlay view that never intercepts mouse events.
@MainActor
private final class FOSPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - Internal Tone Color Resolution

@MainActor
private struct FOSToneResolvedColors {
    let accent: NSColor
    let foreground: NSColor
    let chipFill: NSColor
    let chipBorder: NSColor
    let bannerFill: NSColor
    let bannerBorder: NSColor
    let bannerText: NSColor
}

@MainActor
private func resolveToneColors(
    _ tone: FOSStatusChipView.Tone,
    isDark: Bool
) -> FOSToneResolvedColors {
    switch tone {
    case .neutral:
        let accent = isDark
            ? NSColor.white.withAlphaComponent(0.55)
            : NSColor.black.withAlphaComponent(0.45)
        return FOSToneResolvedColors(
            accent: accent,
            foreground: .secondaryLabelColor,
            chipFill: isDark
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.black.withAlphaComponent(0.055),
            chipBorder: isDark
                ? NSColor.white.withAlphaComponent(0.13)
                : NSColor.black.withAlphaComponent(0.09),
            bannerFill: isDark
                ? NSColor.white.withAlphaComponent(0.065)
                : NSColor.black.withAlphaComponent(0.045),
            bannerBorder: isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.10),
            bannerText: .labelColor
        )

    case .accent:
        let accent = NSColor.controlAccentColor
        let fg = isDark
            ? NSColor(srgbRed: 0.52, green: 0.80, blue: 1.0, alpha: 1.0)
            : NSColor(srgbRed: 0.04, green: 0.36, blue: 0.78, alpha: 1.0)
        return FOSToneResolvedColors(
            accent: accent,
            foreground: fg,
            chipFill: accent.withAlphaComponent(isDark ? 0.22 : 0.12),
            chipBorder: accent.withAlphaComponent(isDark ? 0.32 : 0.22),
            bannerFill: accent.withAlphaComponent(isDark ? 0.16 : 0.10),
            bannerBorder: accent.withAlphaComponent(isDark ? 0.34 : 0.24),
            bannerText: fg
        )

    case .success:
        let accent = FOSTheme.successAccentColor
        let fg = isDark
            ? NSColor(srgbRed: 0.38, green: 0.88, blue: 0.52, alpha: 1.0)
            : NSColor(srgbRed: 0.08, green: 0.50, blue: 0.20, alpha: 1.0)
        return FOSToneResolvedColors(
            accent: accent,
            foreground: fg,
            chipFill: accent.withAlphaComponent(isDark ? 0.20 : 0.12),
            chipBorder: accent.withAlphaComponent(isDark ? 0.32 : 0.22),
            bannerFill: accent.withAlphaComponent(isDark ? 0.16 : 0.10),
            bannerBorder: accent.withAlphaComponent(isDark ? 0.34 : 0.24),
            bannerText: fg
        )

    case .warning:
        let accent = FOSTheme.warningAccentColor
        let fg = isDark
            ? NSColor(srgbRed: 1.0, green: 0.81, blue: 0.36, alpha: 1.0)
            : NSColor(srgbRed: 0.64, green: 0.38, blue: 0.02, alpha: 1.0)
        return FOSToneResolvedColors(
            accent: accent,
            foreground: fg,
            chipFill: accent.withAlphaComponent(isDark ? 0.22 : 0.13),
            chipBorder: accent.withAlphaComponent(isDark ? 0.34 : 0.25),
            bannerFill: accent.withAlphaComponent(isDark ? 0.15 : 0.10),
            bannerBorder: accent.withAlphaComponent(isDark ? 0.34 : 0.26),
            bannerText: fg
        )

    case .error:
        let accent = FOSTheme.errorAccentColor
        let fg = isDark
            ? NSColor(srgbRed: 1.0, green: 0.52, blue: 0.49, alpha: 1.0)
            : NSColor(srgbRed: 0.72, green: 0.14, blue: 0.14, alpha: 1.0)
        return FOSToneResolvedColors(
            accent: accent,
            foreground: fg,
            chipFill: accent.withAlphaComponent(isDark ? 0.22 : 0.12),
            chipBorder: accent.withAlphaComponent(isDark ? 0.34 : 0.24),
            bannerFill: accent.withAlphaComponent(isDark ? 0.16 : 0.10),
            bannerBorder: accent.withAlphaComponent(isDark ? 0.36 : 0.26),
            bannerText: fg
        )

    case .custom(let color):
        return FOSToneResolvedColors(
            accent: color,
            foreground: color,
            chipFill: color.withAlphaComponent(isDark ? 0.22 : 0.12),
            chipBorder: color.withAlphaComponent(isDark ? 0.32 : 0.24),
            bannerFill: color.withAlphaComponent(isDark ? 0.16 : 0.10),
            bannerBorder: color.withAlphaComponent(isDark ? 0.34 : 0.25),
            bannerText: color
        )
    }
}

@MainActor
private func liftedDarkActionForeground(for tint: NSColor) -> NSColor {
    if tint == NSColor.controlAccentColor {
        return resolveToneColors(.accent, isDark: true).foreground
    }
    guard let srgb = tint.usingColorSpace(.sRGB) else {
        return tint
    }
    let luminance = 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent
    if luminance < 0.62 {
        return srgb.blended(withFraction: 0.42, of: .white) ?? srgb
    }
    return srgb
}

@MainActor
private func scaledForEnabledState(_ color: NSColor, isEnabled: Bool) -> NSColor {
    guard !isEnabled else { return color }
    return color.withAlphaComponent(color.alphaComponent * 0.45)
}

// MARK: - 1. FOSGlassSurfaceView

/// Floating macOS frosted glass container combining `.popover` vibrancy, an adaptive luminous glaze,
/// a crisp `1pt` top specular glass rim, a `1pt` adaptive outer hairline border, and continuous corners.
@MainActor
public final class FOSGlassSurfaceView: NSVisualEffectView {
    /// Invoked whenever macOS switches Light/Dark appearance so hosted view controllers can refresh child colors.
    public var onEffectiveAppearanceChanged: (() -> Void)?

    public var cornerRadius: CGFloat {
        didSet {
            guard oldValue != cornerRadius else { return }
            applyCornerGeometry()
        }
    }

    private let glazeView = FOSPassthroughView()
    private let chromeOverlayView = FOSPassthroughView()
    private let topSpecularView = FOSPassthroughView()
    private let topSpecularGradient = CAGradientLayer()
    private var isAdjustingChromeOrder = false

    public init(
        cornerRadius: CGFloat = FOSTheme.panelCornerRadius,
        material: NSVisualEffectView.Material = .popover
    ) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        self.material = material
        self.blendingMode = .behindWindow
        self.state = .active
        setupSurface()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupSurface() {
        wantsLayer = true
        layer?.masksToBounds = true

        glazeView.wantsLayer = true
        glazeView.translatesAutoresizingMaskIntoConstraints = false

        chromeOverlayView.wantsLayer = true
        chromeOverlayView.layer?.borderWidth = 1.0
        chromeOverlayView.layer?.masksToBounds = true
        chromeOverlayView.translatesAutoresizingMaskIntoConstraints = false

        topSpecularView.wantsLayer = true
        topSpecularView.translatesAutoresizingMaskIntoConstraints = false
        topSpecularGradient.startPoint = CGPoint(x: 0.0, y: 0.5)
        topSpecularGradient.endPoint = CGPoint(x: 1.0, y: 0.5)
        topSpecularGradient.locations = [0.0, 0.04, 0.96, 1.0]
        topSpecularView.layer?.addSublayer(topSpecularGradient)
        chromeOverlayView.addSubview(topSpecularView)

        isAdjustingChromeOrder = true
        addSubview(glazeView)
        addSubview(chromeOverlayView)
        isAdjustingChromeOrder = false

        NSLayoutConstraint.activate([
            glazeView.topAnchor.constraint(equalTo: topAnchor),
            glazeView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glazeView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glazeView.bottomAnchor.constraint(equalTo: bottomAnchor),

            chromeOverlayView.topAnchor.constraint(equalTo: topAnchor),
            chromeOverlayView.leadingAnchor.constraint(equalTo: leadingAnchor),
            chromeOverlayView.trailingAnchor.constraint(equalTo: trailingAnchor),
            chromeOverlayView.bottomAnchor.constraint(equalTo: bottomAnchor),

            topSpecularView.topAnchor.constraint(equalTo: chromeOverlayView.topAnchor, constant: 1),
            topSpecularView.leadingAnchor.constraint(equalTo: chromeOverlayView.leadingAnchor, constant: 1),
            topSpecularView.trailingAnchor.constraint(equalTo: chromeOverlayView.trailingAnchor, constant: -1),
            topSpecularView.heightAnchor.constraint(equalToConstant: 1)
        ])

        applyCornerGeometry()
        applyAppearance()
    }

    public override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard !isAdjustingChromeOrder else { return }
        guard subview !== glazeView, subview !== chromeOverlayView else { return }

        // Keep luminous glaze behind content subviews and outer hairline/specular rim crisp on top.
        isAdjustingChromeOrder = true
        addSubview(glazeView, positioned: .below, relativeTo: nil)
        addSubview(chromeOverlayView, positioned: .above, relativeTo: nil)
        isAdjustingChromeOrder = false
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyCornerGeometry()
        topSpecularGradient.frame = topSpecularView.bounds
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        onEffectiveAppearanceChanged?()
    }

    private func applyCornerGeometry() {
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        chromeOverlayView.layer?.cornerRadius = cornerRadius
        chromeOverlayView.layer?.cornerCurve = .continuous
    }

    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glazeView.layer?.backgroundColor = FOSTheme.panelGlazeColor.cgColor
            let specular = FOSTheme.panelTopSpecularColor
            let clearSpecular = specular.withAlphaComponent(0)
            topSpecularGradient.colors = [
                clearSpecular.cgColor,
                specular.cgColor,
                specular.cgColor,
                clearSpecular.cgColor
            ]
            chromeOverlayView.layer?.borderColor = FOSTheme.panelBorderColor.cgColor
        }
    }
}

// MARK: - 2. FOSHairlineDivider

/// Adaptive `0.5pt`/`1pt` hairline divider that refreshes its backing layer on Light/Dark switches.
@MainActor
public final class FOSHairlineDivider: NSView {
    private let thickness: CGFloat
    private let colorProvider: @MainActor () -> NSColor

    public init(
        thickness: CGFloat = 1,
        colorProvider: @escaping @MainActor () -> NSColor = { FOSTheme.subtleDividerColor }
    ) {
        self.thickness = max(0.5, thickness)
        self.colorProvider = colorProvider
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: thickness)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = colorProvider().cgColor
        }
    }
}

// MARK: - 3. FOSHoverPillButton

/// First-mouse, appearance-reactive pill button supporting icon-only controls, segmented glass filter pills
/// (with muted tabular badge counts), and compact tinted action buttons.
@MainActor
public final class FOSHoverPillButton: NSButton {
    public enum PillStyle {
        case iconOnly
        case filterSegment
        case tintedAction(NSColor)
        /// v3 quiet text segment: plain secondary text, subtle neutral filled capsule only when selected.
        case quietSegment
        /// v3 borderless text button in `tint` (no fill until hovered).
        case textLink(NSColor)
    }

    /// When `true`, `.iconOnly` buttons rest at tertiary ink and only brighten (with a pill) on hover.
    public var quietIdleTint: Bool = false {
        didSet {
            guard oldValue != quietIdleTint else { return }
            applyVisualState(animated: false)
        }
    }

    /// When `true`, an idle `.quietSegment` renders at tertiary ink (e.g. a source with zero folders).
    public var isDimmed: Bool = false {
        didSet {
            guard oldValue != isDimmed else { return }
            applyVisualState(animated: false)
        }
    }

    public var pillStyle: PillStyle {
        didSet {
            updateAccessibilityRoleAndState()
            invalidateIntrinsicContentSize()
            applyVisualState(animated: false)
        }
    }

    public var isSelectedPill: Bool = false {
        didSet {
            guard oldValue != isSelectedPill else { return }
            updateAccessibilityRoleAndState()
            applyVisualState(animated: !FOSTheme.prefersReducedMotion)
        }
    }

    public var pillCornerRadius: CGFloat {
        didSet {
            layer?.cornerRadius = pillCornerRadius
        }
    }

    public var tracksOutsideKeyWindow: Bool {
        didSet {
            guard oldValue != tracksOutsideKeyWindow else { return }
            updateTrackingAreas()
        }
    }

    public var selectedTintColor: NSColor? {
        didSet {
            applyVisualState(animated: false)
        }
    }

    /// Optional foreground text override when `isSelectedPill == true` (defaults to `selectedTintColor`).
    public var selectedTextColor: NSColor? {
        didSet {
            applyVisualState(animated: false)
        }
    }

    public override var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                isHovered = false
                isPressed = false
            }
            applyVisualState(animated: false)
        }
    }

    private var isHovered: Bool = false
    private var isPressed: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    private var iconSymbolName: String?
    private var iconVectorGlyph: FOSVectorGlyph?
    private var iconPointSize: CGFloat = 13
    private var iconWeight: NSFont.Weight = .medium
    private var iconCustomTintColor: NSColor?

    private var pillTitleText: String?
    private var pillBadgeCount: Int?

    public init(style: PillStyle = .iconOnly, tracksOutsideKeyWindow: Bool = true) {
        self.pillStyle = style
        self.tracksOutsideKeyWindow = tracksOutsideKeyWindow
        self.pillCornerRadius = FOSTheme.pillCornerRadius
        super.init(frame: .zero)
        setupButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupButton() {
        isBordered = false
        bezelStyle = .inline
        setButtonType(.momentaryChange)
        imageScaling = .scaleProportionallyDown
        imagePosition = .imageOnly
        focusRingType = .exterior
        wantsLayer = true
        layer?.cornerRadius = pillCornerRadius
        layer?.cornerCurve = .continuous

        updateAccessibilityRoleAndState()
        applyVisualState(animated: false)
    }

    public func configureVectorIcon(
        _ glyph: FOSVectorGlyph,
        pointSize: CGFloat = 13,
        tintColor: NSColor? = nil,
        accessibilityLabel: String? = nil
    ) {
        iconVectorGlyph = glyph
        iconSymbolName = nil
        iconPointSize = pointSize
        iconCustomTintColor = tintColor
        if pillTitleText == nil {
            imagePosition = .imageOnly
        } else {
            imagePosition = .imageLeading
        }
        if let accessibilityLabel {
            setAccessibilityLabel(accessibilityLabel)
        }
        applyVisualState(animated: false)
    }

    public func configureIcon(
        _ symbolName: String,
        pointSize: CGFloat = 13,
        weight: NSFont.Weight = .medium,
        tintColor: NSColor? = nil,
        accessibilityLabel: String? = nil
    ) {
        if let mapped = FOSVectorGlyph.fromSymbolName(symbolName) {
            configureVectorIcon(
                mapped,
                pointSize: pointSize,
                tintColor: tintColor,
                accessibilityLabel: accessibilityLabel
            )
            return
        }
        iconVectorGlyph = nil
        iconSymbolName = symbolName
        iconPointSize = pointSize
        iconWeight = weight
        iconCustomTintColor = tintColor
        if pillTitleText == nil {
            imagePosition = .imageOnly
        } else {
            imagePosition = .imageLeading
        }
        if let accessibilityLabel {
            setAccessibilityLabel(accessibilityLabel)
        }
        applyVisualState(animated: false)
    }

    public func setPillTitle(_ text: String, badgeCount: Int? = nil) {
        if pillTitleText == text && pillBadgeCount == badgeCount {
            return
        }
        pillTitleText = text
        pillBadgeCount = badgeCount
        title = text
        imagePosition = (iconVectorGlyph == nil && iconSymbolName == nil) ? .noImage : .imageLeading

        if let badgeCount {
            setAccessibilityLabel("\(text)，\(badgeCount)")
        } else {
            setAccessibilityLabel(text)
        }

        invalidateIntrinsicContentSize()
        applyVisualState(animated: false)
    }

    public override var intrinsicContentSize: NSSize {
        if let title = pillTitleText, !title.isEmpty {
            let textSize: NSSize
            if case .quietSegment = pillStyle {
                // Reserve the selected (.medium) width so selection never shifts the strip horizontally.
                textSize = buildAttributedPillTitle(
                    text: title,
                    count: pillBadgeCount,
                    textColor: .labelColor,
                    countColor: .labelColor,
                    forceSelectedWeight: true
                ).size()
            } else {
                textSize = attributedTitle.size()
            }
            let horizontalPadding: CGFloat
            let minHeight: CGFloat
            switch pillStyle {
            case .filterSegment:
                horizontalPadding = 16
                minHeight = 24
            case .tintedAction:
                horizontalPadding = 18
                minHeight = 22
            case .iconOnly:
                horizontalPadding = 12
                minHeight = 24
            case .quietSegment:
                horizontalPadding = 20
                minHeight = 22
            case .textLink:
                horizontalPadding = 12
                minHeight = 20
            }
            let extraIconWidth: CGFloat = (iconVectorGlyph == nil && iconSymbolName == nil) ? 0 : (iconPointSize + 5)
            return NSSize(
                width: ceil(textSize.width + extraIconWidth + horizontalPadding),
                height: max(minHeight, ceil(textSize.height + 6))
            )
        }

        let base = super.intrinsicContentSize
        if case .iconOnly = pillStyle {
            return NSSize(width: max(24, base.width), height: max(24, base.height))
        }
        return base
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .inVisibleRect]
        options.insert(tracksOutsideKeyWindow ? .activeAlways : .activeInKeyWindow)
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHovered else { return }
        isHovered = true
        applyVisualState(animated: !FOSTheme.prefersReducedMotion)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovered else { return }
        isHovered = false
        applyVisualState(animated: !FOSTheme.prefersReducedMotion)
    }

    public override func mouseDown(with event: NSEvent) {
        guard isEnabled else {
            super.mouseDown(with: event)
            return
        }
        isPressed = true
        applyVisualState(animated: false)
        super.mouseDown(with: event)
        isPressed = false
        if let window {
            let pointInSelf = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            isHovered = bounds.contains(pointInSelf)
        } else {
            isHovered = false
        }
        applyVisualState(animated: !FOSTheme.prefersReducedMotion)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualState(animated: false)
    }

    private func updateAccessibilityRoleAndState() {
        switch pillStyle {
        case .filterSegment, .quietSegment:
            setAccessibilityRole(.radioButton)
            setAccessibilityValue(isSelectedPill ? 1 : 0)
        case .iconOnly, .tintedAction, .textLink:
            setAccessibilityRole(.button)
        }
    }

    private func applyVisualState(animated: Bool) {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)

        let updateBlock = {
            self.effectiveAppearance.performAsCurrentDrawingAppearance {
                let bgColor: NSColor
                let borderColor: NSColor
                let borderWidth: CGFloat
                let resolvedTextColor: NSColor
                let resolvedCountColor: NSColor
                let resolvedIconTint: NSColor

                switch self.pillStyle {
                case .iconOnly:
                    if self.isPressed {
                        bgColor = FOSTheme.pillPressedFillColor
                        borderColor = .clear
                        borderWidth = 0
                    } else if self.isSelectedPill {
                        if let tint = self.selectedTintColor {
                            bgColor = tint.withAlphaComponent(isDark ? 0.24 : 0.14)
                            borderColor = tint.withAlphaComponent(isDark ? 0.36 : 0.24)
                            borderWidth = 0.5
                        } else {
                            bgColor = FOSTheme.pillSelectedGlassFillColor
                            borderColor = FOSTheme.pillSelectedGlassBorderColor
                            borderWidth = 0.5
                        }
                    } else if self.isHovered {
                        bgColor = FOSTheme.pillInactiveFillColor
                        borderColor = .clear
                        borderWidth = 0
                    } else {
                        bgColor = .clear
                        borderColor = .clear
                        borderWidth = 0
                    }
                    resolvedTextColor = (self.isHovered || self.isSelectedPill) ? .labelColor : .secondaryLabelColor
                    resolvedCountColor = .tertiaryLabelColor
                    if let custom = self.iconCustomTintColor {
                        resolvedIconTint = custom
                    } else if self.isSelectedPill, let tint = self.selectedTintColor {
                        resolvedIconTint = tint
                    } else if self.isHovered || self.isPressed || self.isSelectedPill {
                        resolvedIconTint = self.quietIdleTint ? .secondaryLabelColor : .labelColor
                    } else {
                        resolvedIconTint = self.quietIdleTint ? .tertiaryLabelColor : .secondaryLabelColor
                    }

                case .quietSegment:
                    borderColor = .clear
                    borderWidth = 0
                    if self.isSelectedPill {
                        bgColor = FOSTheme.quietSegmentSelectedFillColor
                        resolvedTextColor = .labelColor
                        resolvedCountColor = .secondaryLabelColor
                    } else if self.isPressed {
                        bgColor = FOSTheme.pillPressedFillColor
                        resolvedTextColor = .labelColor
                        resolvedCountColor = .tertiaryLabelColor
                    } else if self.isHovered {
                        bgColor = FOSTheme.quietControlHoverFillColor
                        resolvedTextColor = .labelColor
                        resolvedCountColor = .tertiaryLabelColor
                    } else {
                        bgColor = .clear
                        resolvedTextColor = self.isDimmed ? .tertiaryLabelColor : .secondaryLabelColor
                        resolvedCountColor = self.isDimmed ? .quaternaryLabelColor : .tertiaryLabelColor
                    }
                    resolvedIconTint = self.iconCustomTintColor ?? resolvedTextColor

                case .textLink(let tint):
                    let foregroundTint = isDark ? liftedDarkActionForeground(for: tint) : tint
                    if self.isPressed {
                        bgColor = tint.withAlphaComponent(isDark ? 0.22 : 0.14)
                    } else if self.isHovered {
                        bgColor = tint.withAlphaComponent(isDark ? 0.14 : 0.09)
                    } else {
                        bgColor = .clear
                    }
                    borderColor = .clear
                    borderWidth = 0
                    resolvedTextColor = foregroundTint
                    resolvedCountColor = foregroundTint.withAlphaComponent(0.78)
                    resolvedIconTint = self.iconCustomTintColor ?? foregroundTint

                case .filterSegment:
                    if self.isSelectedPill {
                        if let tint = self.selectedTintColor {
                            let fgTint = self.selectedTextColor ?? tint
                            bgColor = tint.withAlphaComponent(isDark ? 0.22 : 0.13)
                            borderColor = tint.withAlphaComponent(isDark ? 0.34 : 0.24)
                            borderWidth = 0.5
                            resolvedTextColor = fgTint
                            resolvedCountColor = fgTint.withAlphaComponent(isDark ? 0.80 : 0.72)
                        } else {
                            bgColor = FOSTheme.pillSelectedGlassFillColor
                            borderColor = FOSTheme.pillSelectedGlassBorderColor
                            borderWidth = 0.5
                            resolvedTextColor = .labelColor
                            resolvedCountColor = .secondaryLabelColor
                        }
                    } else if self.isPressed {
                        bgColor = FOSTheme.pillPressedFillColor
                        borderColor = .clear
                        borderWidth = 0
                        resolvedTextColor = .labelColor
                        resolvedCountColor = .secondaryLabelColor
                    } else if self.isHovered {
                        bgColor = FOSTheme.pillInactiveFillColor
                        borderColor = .clear
                        borderWidth = 0
                        resolvedTextColor = .labelColor
                        resolvedCountColor = .secondaryLabelColor
                    } else {
                        bgColor = .clear
                        borderColor = .clear
                        borderWidth = 0
                        resolvedTextColor = .secondaryLabelColor
                        resolvedCountColor = .tertiaryLabelColor
                    }
                    resolvedIconTint = self.iconCustomTintColor ?? resolvedTextColor

                case .tintedAction(let tint):
                    let fillAlpha: CGFloat
                    let borderAlpha: CGFloat
                    if self.isPressed {
                        fillAlpha = isDark ? 0.34 : 0.24
                        borderAlpha = isDark ? 0.44 : 0.34
                    } else if self.isHovered {
                        fillAlpha = isDark ? 0.28 : 0.19
                        borderAlpha = isDark ? 0.38 : 0.29
                    } else {
                        fillAlpha = isDark ? 0.20 : 0.13
                        borderAlpha = isDark ? 0.32 : 0.24
                    }
                    let foregroundTint = isDark ? liftedDarkActionForeground(for: tint) : tint
                    bgColor = tint.withAlphaComponent(fillAlpha)
                    borderColor = foregroundTint.withAlphaComponent(borderAlpha)
                    borderWidth = 0.5
                    resolvedTextColor = foregroundTint
                    resolvedCountColor = foregroundTint.withAlphaComponent(0.78)
                    resolvedIconTint = self.iconCustomTintColor ?? foregroundTint
                }

                let enabled = self.isEnabled
                let finalBg = scaledForEnabledState(bgColor, isEnabled: enabled)
                let finalBorder = scaledForEnabledState(borderColor, isEnabled: enabled)
                let finalText = scaledForEnabledState(resolvedTextColor, isEnabled: enabled)
                let finalCount = scaledForEnabledState(resolvedCountColor, isEnabled: enabled)
                let finalIconTint = scaledForEnabledState(resolvedIconTint, isEnabled: enabled)

                self.layer?.backgroundColor = finalBg.cgColor
                self.layer?.borderColor = finalBorder.cgColor
                self.layer?.borderWidth = borderWidth

                if let glyph = self.iconVectorGlyph {
                    self.image = glyph.nsImage(size: self.iconPointSize + 2, tintColor: finalIconTint)
                } else if let symbolName = self.iconSymbolName {
                    self.image = FOSTheme.symbolImage(
                        symbolName,
                        pointSize: self.iconPointSize,
                        weight: self.iconWeight,
                        tintColor: finalIconTint
                    )
                }

                if let titleText = self.pillTitleText {
                    self.attributedTitle = self.buildAttributedPillTitle(
                        text: titleText,
                        count: self.pillBadgeCount,
                        textColor: finalText,
                        countColor: finalCount
                    )
                }
            }
        }

        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(FOSTheme.Motion.hoverDuration)
            updateBlock()
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateBlock()
            CATransaction.commit()
        }
    }

    private func buildAttributedPillTitle(
        text: String,
        count: Int?,
        textColor: NSColor,
        countColor: NSColor,
        forceSelectedWeight: Bool = false
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping

        let mainFont: NSFont
        switch pillStyle {
        case .filterSegment:
            mainFont = isSelectedPill
                ? NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                : FOSTheme.filterPillFont
        case .tintedAction:
            mainFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        case .iconOnly:
            mainFont = FOSTheme.filterPillFont
        case .quietSegment:
            mainFont = (isSelectedPill || forceSelectedWeight)
                ? FOSTheme.Typography.quietSegmentSelected
                : FOSTheme.Typography.quietSegment
        case .textLink:
            mainFont = FOSTheme.Typography.quietSegmentSelected
        }

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: mainFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph
            ]
        )

        if let count {
            let countString = NSAttributedString(
                string: " \(count)",
                attributes: [
                    .font: FOSTheme.countBadgeFont,
                    .foregroundColor: countColor,
                    .paragraphStyle: paragraph
                ]
            )
            attributed.append(countString)
        }

        return attributed
    }
}

// MARK: - 4. FOSKeycapView

/// Authentic tactile macOS keycap pill (`.mini` / `.compact`, `.regular`, `.prominent`)
/// featuring continuous corners, subtle border, inner top highlight, and rounded/monospaced semibold glyph.
@MainActor
public final class FOSKeycapView: NSView {
    public enum Size: Equatable, Sendable {
        case mini
        case regular
        case prominent

        /// Compatibility alias for `.mini`.
        public static let compact: Size = .mini

        var height: CGFloat {
            switch self {
            case .mini: return 17
            case .regular: return 20
            case .prominent: return 24
            }
        }

        var minWidth: CGFloat {
            switch self {
            case .mini: return 18
            case .regular: return 22
            case .prominent: return 26
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .mini: return 4.5
            case .regular: return 6
            case .prominent: return 8
            }
        }

        var cornerRadius: CGFloat {
            switch self {
            case .mini: return 4.5
            case .regular: return FOSTheme.Metrics.keycapCornerRadius
            case .prominent: return 6
            }
        }

        @MainActor
        private static let miniFont: NSFont = makeFont(pointSize: 9.5)
        @MainActor
        private static let regularFont: NSFont = makeFont(pointSize: 10.5)
        @MainActor
        private static let prominentFont: NSFont = makeFont(pointSize: 12.0)

        @MainActor
        private static func makeFont(pointSize: CGFloat) -> NSFont {
            // Consolidate strictly onto the primary system `.semibold` font (zero `SF-Pro-Rounded`
            // or `monospacedDigitSystemFont` extra CoreText/HVF font tables).
            NSFont.systemFont(ofSize: pointSize, weight: .semibold)
        }

        @MainActor
        var font: NSFont {
            switch self {
            case .mini: return Self.miniFont
            case .regular: return Self.regularFont
            case .prominent: return Self.prominentFont
            }
        }
    }

    public private(set) var text: String
    public private(set) var isEmphasized: Bool = false
    public let size: Size

    /// Visual treatment. `.tactile` (default) is the bordered, highlighted physical keycap;
    /// `.flat` is a borderless, shadowless soft fill; `.ghost` is text only (no fill) so a
    /// shortcut can be hinted without adding chrome and later "fill in" with zero layout shift.
    public enum Look: Equatable, Sendable {
        case tactile
        case flat
        case ghost
    }

    public var look: Look = .tactile {
        didSet {
            guard oldValue != look else { return }
            applyAppearance()
        }
    }

    private let capLayer = CALayer()
    private let topHighlightLayer = CALayer()
    private let textLayer = CATextLayer()
    private var cachedTextWidth: CGFloat = 0
    private var cachedLineHeight: CGFloat = 12

    /// Visual text layer frame in `self`'s bounds (zero `NSTextField` overhead).
    var labelFrame: NSRect { textLayer.frame }

    public init(text: String = "", size: Size = .regular) {
        self.text = text
        self.size = size
        super.init(frame: .zero)
        setupView()
        setText(text, isEmphasized: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupView() {
        wantsLayer = true
        layer?.masksToBounds = false

        capLayer.cornerRadius = size.cornerRadius
        capLayer.cornerCurve = .continuous
        capLayer.borderWidth = 0.75
        capLayer.masksToBounds = true
        layer?.addSublayer(capLayer)
        capLayer.addSublayer(topHighlightLayer)

        textLayer.contentsScale = 2.0
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .none
        textLayer.isWrapped = false
        textLayer.font = size.font
        textLayer.fontSize = size.font.pointSize
        cachedLineHeight = max(10, ceil(size.font.ascender - size.font.descender + size.font.leading))
        capLayer.addSublayer(textLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        applyAppearance()
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(
            width: max(size.minWidth, ceil(cachedTextWidth) + size.horizontalPadding * 2),
            height: size.height
        )
    }

    public func setText(_ text: String, isEmphasized: Bool = false) {
        let textChanged = (self.text != text)
        self.text = text
        self.isEmphasized = isEmphasized
        if textChanged {
            cachedTextWidth = text.isEmpty ? 0 : ceil(FOSTheme.measureTextWidth(text, font: size.font))
            setAccessibilityLabel(text)
            needsLayout = true
        }
        applyAppearance()
    }

    func purgeTransientBacking() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.contents = nil
        textLayer.string = nil
        CATransaction.commit()
        text = ""
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        capLayer.frame = bounds
        topHighlightLayer.frame = CGRect(
            x: 1,
            y: max(0, bounds.height - 1.5),
            width: max(0, bounds.width - 2),
            height: 0.75
        )
        if !bounds.isEmpty && look == .tactile {
            let clampedRadius = min(size.cornerRadius, bounds.width / 2.0, bounds.height / 2.0)
            layer?.shadowPath = CGPath(
                roundedRect: bounds,
                cornerWidth: max(0, clampedRadius),
                cornerHeight: max(0, clampedRadius),
                transform: nil
            )
        } else {
            layer?.shadowPath = nil
        }

        let clampedHeight = min(bounds.height, cachedLineHeight)
        let originY = ((bounds.height - clampedHeight) / 2.0).rounded()
        textLayer.frame = CGRect(x: 0, y: originY, width: bounds.width, height: clampedHeight)
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolvedTextColor: NSColor
            switch look {
            case .flat, .ghost:
                let fill: NSColor
                if look == .ghost {
                    fill = .clear
                } else {
                    fill = isEmphasized ? FOSTheme.flatKeycapOnSelectionFillColor : FOSTheme.flatKeycapFillColor
                }
                capLayer.backgroundColor = fill.cgColor
                capLayer.borderColor = NSColor.clear.cgColor
                capLayer.borderWidth = 0
                topHighlightLayer.backgroundColor = NSColor.clear.cgColor
                layer?.shadowOpacity = 0
                resolvedTextColor = look == .ghost ? .tertiaryLabelColor : .secondaryLabelColor
            case .tactile:
                capLayer.borderWidth = 0.75
                let fill = isEmphasized ? FOSTheme.keycapEmphasizedFillColor : FOSTheme.keycapFillColor
                let border = isEmphasized ? FOSTheme.keycapEmphasizedBorderColor : FOSTheme.keycapBorderColor

                capLayer.backgroundColor = fill.cgColor
                capLayer.borderColor = border.cgColor
                topHighlightLayer.backgroundColor = FOSTheme.keycapTopHighlightColor.cgColor

                layer?.shadowColor = FOSTheme.keycapBottomShadowColor.cgColor
                layer?.shadowOpacity = 1.0
                layer?.shadowRadius = 0.5
                layer?.shadowOffset = CGSize(width: 0, height: -0.75)

                if isEmphasized {
                    resolvedTextColor = isDark
                        ? NSColor.white.withAlphaComponent(0.95)
                        : NSColor(srgbRed: 0.04, green: 0.34, blue: 0.76, alpha: 1.0)
                } else {
                    resolvedTextColor = .secondaryLabelColor
                }
            }

            textLayer.string = text
            textLayer.foregroundColor = resolvedTextColor.cgColor
            textLayer.setNeedsDisplay()
        }
        CATransaction.commit()
    }
}

// MARK: - 5. FOSSourceBadgeView

/// Low-noise tinted glass micro-badge representing a folder's source (Finder, Bloom, QSpace, Favorite, Recent)
/// with an optional active indicator dot. Pre-allocates all subviews for zero churn during table reuse.
@MainActor
public final class FOSSourceBadgeView: NSView {
    public private(set) var kind: FileManagerKind
    public private(set) var isActive: Bool
    public private(set) var isOnSelectedRow: Bool = false

    private let dotView = NSView()
    private let label = NSTextField(labelWithString: "")
    private let stack = NSStackView()

    public init(kind: FileManagerKind = .finder, isActive: Bool = false) {
        self.kind = kind
        self.isActive = isActive
        super.init(frame: .zero)
        setupView()
        configure(kind: kind, isActive: isActive, isOnSelectedRow: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = FOSTheme.badgeCornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = FOSTheme.Metrics.hairlineBorderWidth
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 2.5
        dotView.translatesAutoresizingMaskIntoConstraints = false

        label.font = FOSTheme.badgeFont
        label.lineBreakMode = .byClipping
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.detachesHiddenViews = true
        stack.setHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.defaultHigh, for: .vertical)
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        stack.setContentCompressionResistancePriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(dotView)
        stack.addArrangedSubview(label)
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            dotView.widthAnchor.constraint(equalToConstant: 5),
            dotView.heightAnchor.constraint(equalToConstant: 5),

            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    public func configure(
        kind: FileManagerKind,
        isActive: Bool = false,
        isOnSelectedRow: Bool = false
    ) {
        self.kind = kind
        self.isActive = isActive
        self.isOnSelectedRow = isOnSelectedRow

        let badgeText = Self.localizedBadgeText(for: kind)
        label.stringValue = badgeText
        dotView.isHidden = !isActive
        setAccessibilityLabel(isActive ? "\(badgeText)（当前活动）" : badgeText)

        applyAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let baseAccent = FOSTheme.sourceAccentColor(for: kind)
            if isOnSelectedRow {
                let fill = isDark
                    ? baseAccent.withAlphaComponent(0.28)
                    : baseAccent.withAlphaComponent(0.16)
                let border = isDark
                    ? baseAccent.withAlphaComponent(0.42)
                    : baseAccent.withAlphaComponent(0.28)
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
            } else {
                layer?.backgroundColor = FOSTheme.sourceBadgeFillColor(for: kind).cgColor
                layer?.borderColor = FOSTheme.sourceBadgeBorderColor(for: kind).cgColor
            }
            label.textColor = FOSTheme.sourceBadgeTextColor(for: kind)
            dotView.layer?.backgroundColor = baseAccent.cgColor
        }
    }

    private static func localizedBadgeText(for kind: FileManagerKind) -> String {
        switch kind {
        case .favorite: return "收藏"
        case .recent: return "最近"
        default: return kind.shortBadgeText
        }
    }
}

// MARK: - 6. FOSStatusChipView

/// Compact `20pt` adaptive tinted capsule chip with an optional leading dot or SF Symbol.
/// Ideal for live provider status badges, permission indicators, version chips, and context pills.
@MainActor
public final class FOSStatusChipView: NSView {
    public enum Tone: Equatable {
        case neutral
        case accent
        case success
        case warning
        case error
        case custom(NSColor)
    }

    public private(set) var text: String
    public private(set) var tone: Tone

    private var symbolName: String?
    private var showDot: Bool

    private let dotView = NSView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let stack = NSStackView()

    public init(
        text: String = "",
        tone: Tone = .neutral,
        symbolName: String? = nil,
        showDot: Bool = false
    ) {
        self.text = text
        self.tone = tone
        self.symbolName = symbolName
        self.showDot = showDot
        super.init(frame: .zero)
        setupView()
        update(text: text, tone: tone, symbolName: symbolName, showDot: showDot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = FOSTheme.Metrics.hairlineBorderWidth
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4.5
        stack.detachesHiddenViews = true
        stack.setHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.defaultHigh, for: .vertical)
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        stack.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(dotView)
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(label)
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),
            iconView.widthAnchor.constraint(equalToConstant: 11),
            iconView.heightAnchor.constraint(equalToConstant: 11),

            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7.5),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7.5),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    public func update(
        text: String,
        tone: Tone,
        symbolName: String? = nil,
        showDot: Bool = false
    ) {
        self.text = text
        self.tone = tone
        self.symbolName = symbolName
        self.showDot = showDot

        label.stringValue = text
        dotView.isHidden = !showDot || symbolName != nil
        iconView.isHidden = symbolName == nil
        setAccessibilityLabel(text)

        applyAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolved = resolveToneColors(tone, isDark: isDark)
            layer?.backgroundColor = resolved.chipFill.cgColor
            layer?.borderColor = resolved.chipBorder.cgColor
            label.textColor = resolved.foreground
            dotView.layer?.backgroundColor = resolved.accent.cgColor

            if let symbolName {
                iconView.image = FOSTheme.symbolImage(
                    symbolName,
                    pointSize: 10.5,
                    weight: .semibold,
                    tintColor: resolved.foreground
                )
            } else {
                iconView.image = nil
            }
        }
    }
}

// MARK: - 7. FOSSettingsCardView

/// macOS System Settings grouped inset card with continuous corners, subtle Light Mode elevation shadow
/// (pure `CALayer`, zero `NSShadow` conflict), hairline outer border, and automatic inset row dividers.
@MainActor
public final class FOSSettingsCardView: NSView {
    /// Clipped inner surface container hosting grouped rows or custom card content.
    public let contentView = NSView()

    private let cornerRadius: CGFloat
    private let rowsContainer = NSView()

    public init(cornerRadius: CGFloat = FOSTheme.cardCornerRadius) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        setupCard()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupCard() {
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        contentView.wantsLayer = true
        contentView.layer?.cornerRadius = cornerRadius
        contentView.layer?.cornerCurve = .continuous
        contentView.layer?.borderWidth = 1.0
        contentView.layer?.masksToBounds = true
        contentView.translatesAutoresizingMaskIntoConstraints = false

        rowsContainer.translatesAutoresizingMaskIntoConstraints = false

        addSubview(contentView)
        contentView.addSubview(rowsContainer)

        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: topAnchor),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor),

            rowsContainer.topAnchor.constraint(equalTo: contentView.topAnchor),
            rowsContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rowsContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rowsContainer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        applyAppearance()
    }

    /// Replaces the card's vertical row list, automatically inserting `FOSHairlineDivider` separators
    /// inset on the leading edge by `dividerLeadingInset`.
    public func setRows(_ rows: [NSView], dividerLeadingInset: CGFloat = 14) {
        for subview in rowsContainer.subviews {
            subview.removeFromSuperview()
        }

        guard !rows.isEmpty else { return }

        var previousAnchor = rowsContainer.topAnchor
        var constraints: [NSLayoutConstraint] = []

        for (index, row) in rows.enumerated() {
            row.translatesAutoresizingMaskIntoConstraints = false
            rowsContainer.addSubview(row)
            constraints.append(contentsOf: [
                row.topAnchor.constraint(equalTo: previousAnchor),
                row.leadingAnchor.constraint(equalTo: rowsContainer.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: rowsContainer.trailingAnchor)
            ])
            previousAnchor = row.bottomAnchor

            if index < rows.count - 1 {
                let divider = FOSHairlineDivider()
                rowsContainer.addSubview(divider)
                constraints.append(contentsOf: [
                    divider.topAnchor.constraint(equalTo: previousAnchor),
                    divider.leadingAnchor.constraint(equalTo: rowsContainer.leadingAnchor, constant: max(0, dividerLeadingInset)),
                    divider.trailingAnchor.constraint(equalTo: rowsContainer.trailingAnchor),
                    divider.heightAnchor.constraint(equalToConstant: FOSTheme.Metrics.dividerThickness)
                ])
                previousAnchor = divider.bottomAnchor
            }
        }

        constraints.append(previousAnchor.constraint(equalTo: rowsContainer.bottomAnchor))
        NSLayoutConstraint.activate(constraints)
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !bounds.isEmpty {
            let clampedRadius = min(cornerRadius, bounds.width / 2.0, bounds.height / 2.0)
            layer?.shadowPath = CGPath(
                roundedRect: bounds,
                cornerWidth: max(0, clampedRadius),
                cornerHeight: max(0, clampedRadius),
                transform: nil
            )
        }
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            contentView.layer?.backgroundColor = FOSTheme.cardBackgroundColor.cgColor
            contentView.layer?.borderColor = FOSTheme.cardBorderColor.cgColor

            if isDark {
                layer?.shadowOpacity = 0
                layer?.shadowColor = NSColor.clear.cgColor
            } else {
                layer?.shadowColor = FOSTheme.cardShadowColor.cgColor
                layer?.shadowOpacity = 1.0
                layer?.shadowRadius = 4.0
                layer?.shadowOffset = CGSize(width: 0, height: -1.0)
            }
        }
    }
}

// MARK: - 8. FOSSymbolSquircleView

/// macOS System Settings colored squircle icon badge (`size × size`) with subtle top-to-bottom tint gradient,
/// delicate inner rim, and a crisp centered white SF Symbol.
@MainActor
public final class FOSSymbolSquircleView: NSView {
    private let badgeSize: CGFloat
    private let symbolPointSize: CGFloat

    private var symbolName: String
    private var tintColor: NSColor

    private let gradientLayer = CAGradientLayer()
    private let iconView = NSImageView()

    public init(
        symbolName: String,
        tintColor: NSColor,
        size: CGFloat = FOSTheme.Metrics.squircleDefaultSize,
        symbolPointSize: CGFloat = 13
    ) {
        self.symbolName = symbolName
        self.tintColor = tintColor
        self.badgeSize = max(16, size)
        self.symbolPointSize = symbolPointSize
        super.init(frame: .zero)
        setupView()
        configure(symbolName: symbolName, tintColor: tintColor)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: badgeSize, height: badgeSize)
    }

    private func setupView() {
        wantsLayer = true
        let cornerRadius = (badgeSize * 0.24).rounded()
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = FOSTheme.Metrics.hairlineBorderWidth
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        gradientLayer.cornerRadius = cornerRadius
        gradientLayer.cornerCurve = .continuous
        layer?.insertSublayer(gradientLayer, at: 0)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: badgeSize),
            heightAnchor.constraint(equalToConstant: badgeSize),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setAccessibilityElement(false)
    }

    public func configure(symbolName: String, tintColor: NSColor) {
        self.symbolName = symbolName
        self.tintColor = tintColor
        applyAppearance()
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = tintColor.usingColorSpace(.sRGB) ?? tintColor
            let topColor = base.blended(withFraction: 0.16, of: .white) ?? base
            let bottomColor = base.blended(withFraction: 0.14, of: .black) ?? base
            gradientLayer.colors = [topColor.cgColor, bottomColor.cgColor]

            layer?.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.16 : 0.22).cgColor
            iconView.image = FOSTheme.symbolImage(
                symbolName,
                pointSize: symbolPointSize,
                weight: .semibold,
                tintColor: .white
            )
        }
    }
}

// MARK: - 9. FOSCalloutBannerView

/// Refined translucent inset callout card (e.g. Accessibility permission notice) replacing muddy full-width strips.
@MainActor
public final class FOSCalloutBannerView: NSView {
    public var onAction: (() -> Void)?

    private var tone: FOSStatusChipView.Tone
    private var symbolName: String
    private var message: String
    private var actionTitle: String?

    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let actionButton: FOSHoverPillButton
    private var messageToActionConstraint: NSLayoutConstraint?
    private var messageToEdgeConstraint: NSLayoutConstraint?

    public init(
        tone: FOSStatusChipView.Tone = .warning,
        symbolName: String,
        message: String,
        actionTitle: String? = nil
    ) {
        self.tone = tone
        self.symbolName = symbolName
        self.message = message
        self.actionTitle = actionTitle
        self.actionButton = FOSHoverPillButton(
            style: .tintedAction(FOSTheme.warningAccentColor),
            tracksOutsideKeyWindow: true
        )
        super.init(frame: .zero)
        setupView()
        update(message: message, actionTitle: actionTitle, tone: tone, symbolName: symbolName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = FOSTheme.calloutCornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        actionButton.pillCornerRadius = 6
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.target = self
        actionButton.action = #selector(handleActionClicked)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(messageLabel)
        addSubview(actionButton)
        setAccessibilityRole(.group)

        let toAction = messageLabel.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -10)
        let toEdge = messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        messageToActionConstraint = toAction
        messageToEdgeConstraint = toEdge

        let preferredHeight = heightAnchor.constraint(equalToConstant: 34)
        preferredHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            preferredHeight,

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionButton.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 4),
            actionButton.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4),

            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            toAction
        ])
    }

    public func update(
        message: String,
        actionTitle: String? = nil,
        tone: FOSStatusChipView.Tone,
        symbolName: String? = nil
    ) {
        self.message = message
        self.actionTitle = actionTitle
        self.tone = tone
        if let symbolName {
            self.symbolName = symbolName
        }

        messageLabel.stringValue = message

        if let title = actionTitle, !title.isEmpty {
            actionButton.isHidden = false
            actionButton.setPillTitle(title)
            messageToEdgeConstraint?.isActive = false
            messageToActionConstraint?.isActive = true
        } else {
            actionButton.isHidden = true
            messageToActionConstraint?.isActive = false
            messageToEdgeConstraint?.isActive = true
        }

        applyAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    @objc private func handleActionClicked() {
        onAction?()
    }

    private func applyAppearance() {
        let isDark = FOSTheme.isDarkAppearance(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolved = resolveToneColors(tone, isDark: isDark)
            layer?.backgroundColor = resolved.bannerFill.cgColor
            layer?.borderColor = resolved.bannerBorder.cgColor

            iconView.image = FOSTheme.symbolImage(
                symbolName,
                pointSize: 13,
                weight: .semibold,
                tintColor: resolved.accent
            )
            messageLabel.textColor = resolved.bannerText
            actionButton.pillStyle = .tintedAction(resolved.foreground)
        }
    }
}

// MARK: - 10. FOSFloatingSurfaceView (v3)

/// Root surface for FOS's floating quick-jump bar.
///
/// - macOS 26+: system Liquid Glass (`NSGlassEffectView`, `.regular` style).
/// - macOS 14–15: `NSVisualEffectView` (`.popover`, behind-window) with a continuous-corner mask image.
///
/// A tuned glaze (`FOSTheme.floatingGlazeColor`) sits above the backdrop so the bar reads near-white /
/// deep graphite regardless of what is behind it, and a single hairline edge sits above all content.
/// Content subviews added by clients are automatically kept between the glaze and the edge.
@MainActor
public final class FOSFloatingSurfaceView: NSView {
    /// Invoked whenever Light/Dark appearance changes so the hosting controller can refresh child colors.
    public var onEffectiveAppearanceChanged: (() -> Void)?

    /// Invoked during `layout()` so the hosting controller lays out children with zero Auto Layout constraints.
    public var onLayout: (() -> Void)?

    public var cornerRadius: CGFloat {
        didSet {
            guard oldValue != cornerRadius else { return }
            applyCornerGeometry()
        }
    }

    /// `true` when the backdrop is the macOS 26+ Liquid Glass view.
    public let usesLiquidGlass: Bool

    private let backdropView: NSView
    private let glazeLayer = CALayer()
    private let edgeLayer = CALayer()
    private var isAdjustingChromeOrder = false

    var edgeBorderWidth: CGFloat { edgeLayer.borderWidth }
    var edgeBorderColor: CGColor? { edgeLayer.borderColor }
    var glazeBackgroundColor: CGColor? { glazeLayer.backgroundColor }

    public init(cornerRadius: CGFloat = FOSTheme.panelCornerRadius, preferLiquidGlass: Bool = true) {
        self.cornerRadius = cornerRadius
        if #available(macOS 26, *), preferLiquidGlass {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            self.backdropView = glass
            self.usesLiquidGlass = true
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            self.backdropView = effect
            self.usesLiquidGlass = false
        }
        super.init(frame: .zero)
        setupSurface()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupSurface() {
        wantsLayer = true
        layer?.masksToBounds = true

        backdropView.setAccessibilityElement(false)
        backdropView.wantsLayer = true

        glazeLayer.zPosition = -1
        edgeLayer.zPosition = 1000
        edgeLayer.borderWidth = FOSTheme.Metrics.hairlineBorderWidth
        edgeLayer.backgroundColor = NSColor.clear.cgColor

        isAdjustingChromeOrder = true
        addSubview(backdropView)
        backdropView.layer?.addSublayer(glazeLayer)
        layer?.addSublayer(edgeLayer)
        isAdjustingChromeOrder = false

        applyCornerGeometry()
        applyAppearance()
    }

    public override func layout() {
        super.layout()
        backdropView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glazeLayer.frame = backdropView.bounds
        edgeLayer.frame = bounds
        CATransaction.commit()
        onLayout?()
    }

    public override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard !isAdjustingChromeOrder else { return }
        guard subview !== backdropView else { return }

        // Keep backdrop beneath client content; `edgeLayer` floats above all subviews via `zPosition = 1000`.
        isAdjustingChromeOrder = true
        addSubview(backdropView, positioned: .below, relativeTo: nil)
        isAdjustingChromeOrder = false
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        onEffectiveAppearanceChanged?()
    }

    /// Suspends/resumes `NSVisualEffectView` backdrop activity when the hosting panel is detached
    /// during idle compaction so WindowServer releases behind-window blur surfaces.
    public func setBackdropActive(_ active: Bool) {
        if let effect = backdropView as? NSVisualEffectView {
            effect.state = active ? .active : .inactive
        }
    }

    private func applyCornerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        glazeLayer.cornerRadius = cornerRadius
        glazeLayer.cornerCurve = .continuous
        edgeLayer.cornerRadius = cornerRadius
        edgeLayer.cornerCurve = .continuous
        if #available(macOS 26, *), let glass = backdropView as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
        } else if let effect = backdropView as? NSVisualEffectView {
            // macOS 14+ behind-window NSVisualEffectView honors CALayer continuous corner clipping
            // natively without allocating a separate `maskImage` alpha surface (~0.4–0.6 MB saved).
            effect.maskImage = nil
            effect.wantsLayer = true
            effect.layer?.cornerRadius = cornerRadius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
        }
        CATransaction.commit()
    }

    private func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glazeLayer.backgroundColor = FOSTheme.floatingGlazeColor.cgColor
            edgeLayer.borderColor = FOSTheme.floatingEdgeColor.cgColor
        }
        CATransaction.commit()
    }
}

// MARK: - 11. FOSSourceIconStackView (v3 — Pure CALayer, Zero draw(_:), Async Icon Loading)

/// Compact cluster of real source-app icons (Finder / Bloom / QSpace, generated fallback when an app is
/// not installed). Uses lightweight `CALayer` sublayers (ZERO custom `draw(_:)` backing store!) and
/// renders cached/placeholder icons in <0.05 ms while upgrading to real app icons asynchronously.
@MainActor
public final class FOSSourceIconStackView: NSView {
    public private(set) var kinds: [FileManagerKind] = []
    public let iconSide: CGFloat
    public let overlap: CGFloat

    private var iconLayers: [CALayer] = []
    private var configGeneration: UInt64 = 0

    public init(
        iconSide: CGFloat = FOSTheme.Metrics.sourceAppIconSize,
        overlap: CGFloat = FOSTheme.Metrics.sourceAppIconOverlap
    ) {
        self.iconSide = iconSide
        self.overlap = overlap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override var isFlipped: Bool { true }

    public override var intrinsicContentSize: NSSize {
        guard !kinds.isEmpty else { return NSSize(width: 0, height: iconSide) }
        let step = iconSide - overlap
        return NSSize(width: iconSide + CGFloat(kinds.count - 1) * step, height: iconSide)
    }

    /// Returns the drawn icon frame (in `self`'s local coordinates) for `kinds[index]`.
    /// `index == 0` (primary source) is anchored flush with `bounds.maxX` so multi-icon stacks grow leftward.
    public func iconRect(at index: Int) -> NSRect {
        guard kinds.indices.contains(index) else { return .zero }
        let step = iconSide - overlap
        let totalWidth = bounds.width > 0 ? bounds.width : intrinsicContentSize.width
        let originX = totalWidth - iconSide - CGFloat(index) * step
        let originY = ((bounds.height > 0 ? bounds.height : iconSide) - iconSide) / 2.0
        return NSRect(x: originX, y: originY.rounded(), width: iconSide, height: iconSide)
    }

    /// Drawn frame of the primary (rightmost, top-layered) source icon in `self`'s local coordinates.
    public var primaryIconRect: NSRect {
        iconRect(at: 0)
    }

    public func configure(kinds newKinds: [FileManagerKind]) {
        let changed = newKinds != kinds
        kinds = newKinds
        configGeneration &+= 1
        let generation = configGeneration

        let names = newKinds.map(\.displayName)
        let description = names.isEmpty ? nil : "已在 \(names.joined(separator: "、")) 中打开"
        setAccessibilityLabel(description)
        toolTip = names.isEmpty ? nil : names.joined(separator: " · ")

        ensureLayerPool(count: newKinds.count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, sublayer) in iconLayers.enumerated() {
            if i < newKinds.count {
                let kind = newKinds[i]
                sublayer.isHidden = false
                // Primary source (index 0) sits on top (highest zPosition).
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

        if changed {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutIconLayers()
        CATransaction.commit()
    }

    private func ensureLayerPool(count: Int) {
        while iconLayers.count < count {
            let sub = CALayer()
            sub.contentsGravity = .resizeAspect
            sub.contentsScale = 2.0
            layer?.addSublayer(sub)
            iconLayers.append(sub)
        }
    }

    private func layoutIconLayers() {
        for index in 0..<kinds.count where index < iconLayers.count {
            iconLayers[index].frame = iconRect(at: index)
        }
    }

    func purgeTransientBackings() {
        kinds = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sub in iconLayers {
            sub.contents = nil
            sub.isHidden = true
        }
        CATransaction.commit()
    }
}

// MARK: - 12. FOSLayerButton (Ultra-Lean Pure CALayer + CATextLayer Button, Zero NSButton / Zero _NSViewLayoutAux)

/// Ultra-lightweight interactive button built strictly from `NSView` + `CALayer` + `CATextLayer`
/// (zero `NSButton`, zero `NSButtonCell`, zero `NSTextField`, zero `_NSViewLayoutAux` layout engine).
/// Designed for the in-process floating bar where every `NSControl` costs kilobytes of dirty malloc.
@MainActor
public final class FOSLayerButton: NSView {
    public enum Style {
        case iconOnly
        case quietSegment
        case textLink(NSColor)
    }

    public let style: Style
    public var onAction: (() -> Void)?
    public var tagValue: Int = 0

    public var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            applyVisualState(animated: false)
        }
    }

    public var pillCornerRadius: CGFloat = FOSTheme.pillCornerRadius {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.cornerRadius = pillCornerRadius
            CATransaction.commit()
        }
    }

    public var quietIdleTint: Bool = false {
        didSet {
            guard oldValue != quietIdleTint else { return }
            applyVisualState(animated: false)
        }
    }

    public var isSelectedPill: Bool = false {
        didSet {
            guard oldValue != isSelectedPill else { return }
            updateAccessibilityRoleAndState()
            applyVisualState(animated: false)
        }
    }

    public var isDimmed: Bool = false {
        didSet {
            guard oldValue != isDimmed else { return }
            applyVisualState(animated: false)
        }
    }

    public private(set) var isHovered: Bool = false
    public private(set) var isPressed: Bool = false
    public private(set) var titleText: String = ""
    public private(set) var badgeCount: Int?
    public private(set) var renderedAttributedTitle = NSAttributedString()

    private let tracksOwnHover: Bool
    private var hoverTrackingArea: NSTrackingArea?
    private let iconLayer = CALayer()
    private let textLayer = CATextLayer()
    private var iconVectorGlyph: FOSVectorGlyph?
    private var iconPointSize: CGFloat = 13
    private var iconCustomTintColor: NSColor?
    private var cachedIconCGImage: CGImage?
    private var cachedIntrinsicWidth: CGFloat = 24
    private var cachedLineHeight: CGFloat = 15

    var iconCGImage: CGImage? { cachedIconCGImage }
    var iconFrameInBounds: NSRect { iconLayer.frame }

    /// Lightweight `NSImage` wrapper over the cached pure-CG bitmap (primarily for test assertions).
    var iconNSImage: NSImage? {
        guard let cg = cachedIconCGImage else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: iconPointSize, height: iconPointSize))
    }

    public init(style: Style, tracksHover: Bool = true) {
        self.style = style
        self.tracksOwnHover = tracksHover
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = pillCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        iconLayer.contentsGravity = .resizeAspect
        iconLayer.contentsScale = 2.0
        iconLayer.isHidden = true
        layer?.addSublayer(iconLayer)

        textLayer.contentsScale = 2.0
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .none
        textLayer.isWrapped = false
        textLayer.isHidden = true
        layer?.addSublayer(textLayer)

        setAccessibilityElement(true)
        updateAccessibilityRoleAndState()
        applyVisualState(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override var intrinsicContentSize: NSSize {
        switch style {
        case .iconOnly:
            return NSSize(width: max(22, ceil(iconPointSize + 10)), height: max(22, ceil(iconPointSize + 10)))
        case .quietSegment:
            return NSSize(width: cachedIntrinsicWidth, height: 22)
        case .textLink:
            return NSSize(width: cachedIntrinsicWidth, height: 22)
        }
    }

    public func configureVectorIcon(
        _ glyph: FOSVectorGlyph,
        pointSize: CGFloat = 13,
        tintColor: NSColor? = nil,
        accessibilityLabel: String? = nil
    ) {
        iconVectorGlyph = glyph
        iconPointSize = pointSize
        iconCustomTintColor = tintColor
        iconLayer.isHidden = false
        if let accessibilityLabel {
            setAccessibilityLabel(accessibilityLabel)
        }
        needsLayout = true
        applyVisualState(animated: false)
    }

    public func setPillTitle(_ text: String, badgeCount: Int? = nil) {
        let unchanged = (titleText == text && self.badgeCount == badgeCount)
        titleText = text
        self.badgeCount = badgeCount
        textLayer.isHidden = text.isEmpty
        if let badgeCount {
            setAccessibilityLabel("\(text)，\(badgeCount)项")
        } else {
            setAccessibilityLabel(text)
        }
        if !unchanged || cachedIntrinsicWidth <= 0 {
            recomputeIntrinsicWidth()
            needsLayout = true
        }
        applyVisualState(animated: false)
    }

    /// Allows a parent container (such as `FloatingBarFilterStripView`) with one shared
    /// `NSTrackingArea` to drive hover states without per-button tracking areas.
    public func setExternalHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        applyVisualState(animated: true)
    }

    public func performClick() {
        guard isEnabled else { return }
        onAction?()
    }

    public override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onAction?()
        return true
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracksOwnHover else { return }
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHovered else { return }
        isHovered = true
        applyVisualState(animated: true)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovered || isPressed else { return }
        isHovered = false
        isPressed = false
        applyVisualState(animated: true)
    }

    public override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        applyVisualState(animated: false)
    }

    public override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let localPoint = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(localPoint)
        isHovered = inside
        applyVisualState(animated: false)
        if wasPressed && inside && isEnabled {
            onAction?()
        }
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !iconLayer.isHidden {
            let side = iconPointSize
            iconLayer.frame = CGRect(
                x: ((w - side) / 2.0).rounded(),
                y: ((h - side) / 2.0).rounded(),
                width: side,
                height: side
            )
        }
        if !textLayer.isHidden {
            let lineH = min(h, cachedLineHeight)
            textLayer.frame = CGRect(
                x: 0,
                y: ((h - lineH) / 2.0).rounded(),
                width: w,
                height: lineH
            )
        }
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualState(animated: false)
    }

    private func updateAccessibilityRoleAndState() {
        switch style {
        case .quietSegment:
            setAccessibilityRole(.radioButton)
            setAccessibilityValue(isSelectedPill ? 1 : 0)
        case .iconOnly, .textLink:
            setAccessibilityRole(.button)
            setAccessibilityValue(nil)
        }
    }

    private func recomputeIntrinsicWidth() {
        guard !titleText.isEmpty else {
            cachedIntrinsicWidth = 24
            return
        }
        let measureFont: NSFont
        let horizontalPadding: CGFloat
        switch style {
        case .quietSegment:
            // Reserve selected (.semibold) width so selecting a segment never shifts siblings horizontally.
            measureFont = FOSTheme.Typography.quietSegmentSelected
            horizontalPadding = 8
        case .textLink:
            measureFont = FOSTheme.Typography.quietSegmentSelected
            horizontalPadding = 6
        case .iconOnly:
            measureFont = FOSTheme.Typography.quietSegment
            horizontalPadding = 6
        }
        cachedLineHeight = max(14, ceil(measureFont.ascender - measureFont.descender + measureFont.leading))
        var width = ceil(FOSTheme.measureTextWidth(titleText, font: measureFont))
        if let badgeCount {
            width += ceil(FOSTheme.measureTextWidth(" \(badgeCount)", font: FOSTheme.countBadgeFont))
        }
        cachedIntrinsicWidth = max(24, width + horizontalPadding * 2)
    }

    private func applyVisualState(animated: Bool) {
        let duration = animated ? FOSTheme.Motion.duration(FOSTheme.Motion.hoverDuration) : 0
        let applyBlock = {
            self.effectiveAppearance.performAsCurrentDrawingAppearance {
                let isDark = FOSTheme.isDarkAppearance(self.effectiveAppearance)
                let bgColor: NSColor
                switch self.style {
                case .iconOnly:
                    if self.isPressed {
                        bgColor = FOSTheme.pillPressedFillColor
                    } else if self.isHovered {
                        bgColor = FOSTheme.quietControlHoverFillColor
                    } else {
                        bgColor = .clear
                    }
                case .quietSegment:
                    if self.isSelectedPill {
                        bgColor = self.isPressed
                            ? FOSTheme.pillPressedFillColor
                            : FOSTheme.quietSegmentSelectedFillColor
                    } else if self.isPressed {
                        bgColor = FOSTheme.pillPressedFillColor
                    } else if self.isHovered {
                        bgColor = FOSTheme.quietHoverFillColor
                    } else {
                        bgColor = .clear
                    }
                case .textLink:
                    if self.isPressed {
                        bgColor = FOSTheme.pillPressedFillColor
                    } else if self.isHovered {
                        bgColor = FOSTheme.quietHoverFillColor
                    } else {
                        bgColor = .clear
                    }
                }
                self.layer?.backgroundColor = bgColor.cgColor

                if let glyph = self.iconVectorGlyph {
                    let tint: NSColor
                    if !self.isEnabled {
                        tint = .quaternaryLabelColor
                    } else if let custom = self.iconCustomTintColor {
                        tint = custom
                    } else if self.quietIdleTint && !self.isHovered && !self.isPressed {
                        tint = .tertiaryLabelColor
                    } else {
                        tint = (self.isHovered || self.isPressed) ? .labelColor : .secondaryLabelColor
                    }
                    let cg = glyph.cgImage(size: self.iconPointSize, tintColor: tint)
                    self.cachedIconCGImage = cg
                    self.iconLayer.contents = cg
                }

                if !self.titleText.isEmpty {
                    let mainFont: NSFont
                    let textColor: NSColor
                    let countColor: NSColor
                    switch self.style {
                    case .quietSegment:
                        mainFont = self.isSelectedPill
                            ? FOSTheme.Typography.quietSegmentSelected
                            : FOSTheme.Typography.quietSegment
                        if self.isSelectedPill {
                            textColor = .labelColor
                            countColor = .secondaryLabelColor
                        } else if self.isDimmed {
                            textColor = .tertiaryLabelColor.withAlphaComponent(isDark ? 0.50 : 0.48)
                            countColor = .tertiaryLabelColor.withAlphaComponent(isDark ? 0.42 : 0.40)
                        } else if self.isHovered {
                            textColor = .labelColor
                            countColor = .secondaryLabelColor
                        } else {
                            textColor = .secondaryLabelColor
                            countColor = .tertiaryLabelColor
                        }
                    case .textLink(let accent):
                        mainFont = FOSTheme.Typography.quietSegmentSelected
                        textColor = self.isEnabled ? accent : .tertiaryLabelColor
                        countColor = .tertiaryLabelColor
                    case .iconOnly:
                        mainFont = FOSTheme.Typography.quietSegment
                        textColor = .secondaryLabelColor
                        countColor = .tertiaryLabelColor
                    }

                    let resolvedText = NSColor(cgColor: textColor.cgColor) ?? textColor
                    if let count = self.badgeCount {
                        let resolvedCount = NSColor(cgColor: countColor.cgColor) ?? countColor
                        let attributed = NSMutableAttributedString(
                            string: self.titleText,
                            attributes: [
                                .font: mainFont,
                                .foregroundColor: resolvedText
                            ]
                        )
                        attributed.append(NSAttributedString(
                            string: " \(count)",
                            attributes: [
                                .font: FOSTheme.countBadgeFont,
                                .foregroundColor: resolvedCount
                            ]
                        ))
                        self.renderedAttributedTitle = attributed
                        self.textLayer.string = attributed
                    } else {
                        self.renderedAttributedTitle = NSAttributedString()
                        self.textLayer.font = mainFont
                        self.textLayer.fontSize = mainFont.pointSize
                        self.textLayer.foregroundColor = resolvedText.cgColor
                        self.textLayer.string = self.titleText
                    }
                }
            }
        }

        if duration > 0 {
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            applyBlock()
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            applyBlock()
            CATransaction.commit()
        }
    }
}

// MARK: - 13. FOSInlineNoticeView (v4 — Pure CALayer + CATextLayer, Zero NSTextField / NSButton)

/// Slim, quiet inline notice row: small vector glyph + `CATextLayer` message + optional `FOSLayerButton`.
/// Zero `NSTextField`, zero `NSButton`, zero Auto Layout constraints, zero SF Symbols.
@MainActor
public final class FOSInlineNoticeView: NSView {
    public var onAction: (() -> Void)?

    public private(set) var message: String
    public private(set) var actionTitle: String?

    private let symbolName: String
    private let horizontalInset: CGFloat
    private let glyphColorProvider: @MainActor () -> NSColor
    private let iconLayer = CALayer()
    private let messageLayer = CATextLayer()
    let actionButton = FOSLayerButton(style: .textLink(.controlAccentColor), tracksHover: true)

    var messageText: String { message }
    var isActionHidden: Bool { actionButton.isHidden }

    public init(
        symbolName: String,
        message: String,
        actionTitle: String? = nil,
        horizontalInset: CGFloat = FOSTheme.Metrics.floatingContentInset,
        glyphColor: @escaping @MainActor () -> NSColor = { FOSTheme.favoriteStarColor }
    ) {
        self.symbolName = symbolName
        self.message = message
        self.actionTitle = actionTitle
        self.horizontalInset = horizontalInset
        self.glyphColorProvider = glyphColor
        super.init(frame: .zero)
        setupView()
        update(message: message, actionTitle: actionTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupView() {
        wantsLayer = true
        setAccessibilityRole(.group)

        iconLayer.contentsGravity = .resizeAspect
        iconLayer.contentsScale = 2.0
        layer?.addSublayer(iconLayer)

        messageLayer.contentsScale = 2.0
        messageLayer.isWrapped = false
        messageLayer.truncationMode = .end
        messageLayer.font = FOSTheme.Typography.quietCaption
        messageLayer.fontSize = FOSTheme.Typography.quietCaption.pointSize
        layer?.addSublayer(messageLayer)

        actionButton.pillCornerRadius = 6
        actionButton.onAction = { [weak self] in
            self?.onAction?()
        }
        addSubview(actionButton)
    }

    public func update(message: String, actionTitle: String? = nil) {
        self.message = message
        self.actionTitle = actionTitle
        setAccessibilityLabel(message)

        if let title = actionTitle, !title.isEmpty {
            actionButton.isHidden = false
            actionButton.setPillTitle(title)
            actionButton.setAccessibilityLabel(title)
        } else {
            actionButton.isHidden = true
        }
        needsLayout = true
        applyAppearance()
    }

    public override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let iconSide: CGFloat = 14
        let iconCenterOffset = horizontalInset + (FOSTheme.Metrics.rowFolderIconSize / 2.0)

        let textLeadingOffset = horizontalInset + FOSTheme.Metrics.rowFolderIconSize + 8
        let rightLimit: CGFloat
        if !actionButton.isHidden {
            let btnWidth = ceil(actionButton.intrinsicContentSize.width)
            let btnHeight: CGFloat = 22
            let btnX = max(textLeadingOffset + 16, w - (horizontalInset - 6) - btnWidth)
            let btnY = ((h - btnHeight) / 2.0).rounded()
            actionButton.frame = NSRect(x: btnX, y: btnY, width: btnWidth, height: btnHeight)
            rightLimit = btnX - 8
        } else {
            rightLimit = w - horizontalInset
        }

        let font = FOSTheme.Typography.quietCaption
        let labelHeight = max(14, ceil(font.ascender - font.descender + font.leading))
        let labelWidth = max(0, rightLimit - textLeadingOffset)
        let labelY = ((h - labelHeight) / 2.0).rounded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.frame = CGRect(
            x: (iconCenterOffset - iconSide / 2.0).rounded(),
            y: ((h - iconSide) / 2.0).rounded(),
            width: iconSide,
            height: iconSide
        )
        messageLayer.frame = CGRect(x: textLeadingOffset, y: labelY, width: labelWidth, height: labelHeight)
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let glyph = FOSVectorGlyph.fromSymbolName(symbolName) ?? .lockShield
            iconLayer.contents = glyph.cgImage(size: 13.5, tintColor: glyphColorProvider())
            messageLayer.string = message
            messageLayer.foregroundColor = NSColor.secondaryLabelColor.cgColor
        }
        CATransaction.commit()
    }
}
