import AppKit
import Foundation
import QuartzCore

// MARK: - Drawn Icon View

/// Minimal image view that draws its image synchronously in `draw(_:)`. Layered macOS 26+ app icons
/// (Icon Composer) can come up blank in `NSImageView` until asynchronously rasterized; drawing
/// directly renders them crisply on first display (and in offscreen captures).
@MainActor
final class DrawnIconView: NSView {
    var image: NSImage? {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        image?.draw(
            in: bounds,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high.rawValue]
        )
    }
}

// MARK: - Floating Bar Footer View

/// Persistent `30pt` footer (v3).
///
/// - Leading: dialog context — host app icon + `打开 · Xcode`.
/// - Trailing: a few quiet flat keycap hints (`↵ 跳转` · `⌘D 收藏` · `esc 关闭`).
/// - Status / error toasts cross-fade in place over the whole footer (glyph + one line of text, no
///   chip), so the panel height never changes (`FOSTheme.statusToastHeight == 0`).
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
    var isContextIconVisible: Bool { !contextIconView.isHidden && contextIconView.image != nil }
    var isFavoriteHintHidden: Bool { favoriteHintView.isHidden }
    var isEnterHintHidden: Bool { enterHintView.isHidden }
    var hostIconView: NSView { contextIconView }
    var contextTextField: NSTextField { contextLabel }
    var trailingHintsStack: NSStackView { hintsStack }

    private let restingContainer = NSView()
    private let contextIconView = DrawnIconView()
    private let contextLabel = NSTextField(labelWithString: "")
    private let hintsStack = NSStackView()
    private let favoriteHintView: NSView
    private let enterHintView: NSView
    private var hasEntries: Bool = true

    private let toastContainer = NSView()
    private let toastIconView = NSImageView()
    private let toastLabel = NSTextField(labelWithString: "")

    private var currentDialog: OpenSaveDialogInfo?
    private var transitionGeneration: UInt64 = 0

    public override init(frame frameRect: NSRect) {
        self.favoriteHintView = Self.makeHintItem(keyText: "⌘D", caption: "收藏")
        self.enterHintView = Self.makeHintItem(keyText: "↵", caption: "跳转")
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
        guard let dialog else {
            dialogContextText = ""
            contextLabel.stringValue = ""
            contextIconView.image = nil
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

        if let icon = FOSTheme.hostAppIcon(for: dialog) {
            contextIconView.image = icon
            contextIconView.isHidden = false
        } else {
            contextIconView.image = nil
            contextIconView.isHidden = true
        }
        setAccessibilityLabel("当前对话框：\(dialogContextText)")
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
        // Tuck away the lowest-priority hint on narrow bars so the dialog context never truncates early.
        if bounds.width > 0 {
            let hideFavoriteHint = bounds.width < 440 || !hasEntries
            if favoriteHintView.isHidden != hideFavoriteHint {
                favoriteHintView.isHidden = hideFavoriteHint
            }
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    // MARK: Setup

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.group)
        setAccessibilityLabel("快捷键提示")

        restingContainer.translatesAutoresizingMaskIntoConstraints = false
        toastContainer.translatesAutoresizingMaskIntoConstraints = false
        toastContainer.isHidden = true
        toastContainer.alphaValue = 0.0
        toastContainer.setAccessibilityElement(true)
        toastContainer.setAccessibilityRole(.staticText)

        contextIconView.isHidden = true
        contextIconView.setAccessibilityElement(false)
        contextIconView.translatesAutoresizingMaskIntoConstraints = false

        contextLabel.font = FOSTheme.Typography.quietCaption
        contextLabel.lineBreakMode = .byTruncatingTail
        contextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contextLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        contextLabel.translatesAutoresizingMaskIntoConstraints = false

        hintsStack.orientation = .horizontal
        hintsStack.alignment = .centerY
        hintsStack.spacing = 12
        hintsStack.detachesHiddenViews = true
        hintsStack.setHuggingPriority(.required, for: .horizontal)
        hintsStack.setHuggingPriority(.defaultHigh, for: .vertical)
        hintsStack.setContentHuggingPriority(.required, for: .horizontal)
        hintsStack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        hintsStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        hintsStack.translatesAutoresizingMaskIntoConstraints = false
        hintsStack.addArrangedSubview(enterHintView)
        hintsStack.addArrangedSubview(favoriteHintView)
        hintsStack.addArrangedSubview(Self.makeHintItem(keyText: "esc", caption: "关闭"))

        restingContainer.addSubview(contextIconView)
        restingContainer.addSubview(contextLabel)
        restingContainer.addSubview(hintsStack)

        toastIconView.imageScaling = .scaleProportionallyDown
        toastIconView.setAccessibilityElement(false)
        toastIconView.translatesAutoresizingMaskIntoConstraints = false

        toastLabel.font = FOSTheme.Typography.quietCaption
        toastLabel.lineBreakMode = .byTruncatingTail
        toastLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toastLabel.translatesAutoresizingMaskIntoConstraints = false

        toastContainer.addSubview(toastIconView)
        toastContainer.addSubview(toastLabel)

        addSubview(restingContainer)
        addSubview(toastContainer)

        let inset = FOSTheme.Metrics.floatingContentInset
        let iconSide = FOSTheme.Metrics.footerContextIconSize
        let iconCenterX = FOSTheme.Metrics.floatingIconColumnCenterX
        let textLeading = FOSTheme.Metrics.floatingTextColumnLeading
        // Shift vertical center -1pt upward inside the 34pt footer for balanced optical clearance above 16pt corners.
        let opticalVerticalOffset: CGFloat = -1

        let contextToHints = contextLabel.trailingAnchor.constraint(
            lessThanOrEqualTo: hintsStack.leadingAnchor,
            constant: -12
        )

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FOSTheme.footerBarHeight),

            restingContainer.topAnchor.constraint(equalTo: topAnchor),
            restingContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            restingContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            restingContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            // Host app icon (16x16pt, minX = 20, centerX = 28) centered on the left icon axis.
            contextIconView.centerXAnchor.constraint(equalTo: restingContainer.leadingAnchor, constant: iconCenterX),
            contextIconView.centerYAnchor.constraint(equalTo: restingContainer.centerYAnchor, constant: opticalVerticalOffset),
            contextIconView.widthAnchor.constraint(equalToConstant: iconSide),
            contextIconView.heightAnchor.constraint(equalToConstant: iconSide),

            contextLabel.leadingAnchor.constraint(equalTo: restingContainer.leadingAnchor, constant: textLeading),
            contextLabel.centerYAnchor.constraint(equalTo: restingContainer.centerYAnchor, constant: opticalVerticalOffset),
            contextToHints,

            hintsStack.trailingAnchor.constraint(equalTo: restingContainer.trailingAnchor, constant: -inset),
            hintsStack.centerYAnchor.constraint(equalTo: restingContainer.centerYAnchor, constant: opticalVerticalOffset),

            toastContainer.topAnchor.constraint(equalTo: topAnchor),
            toastContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            toastContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            toastContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            toastIconView.centerXAnchor.constraint(equalTo: contextIconView.centerXAnchor),
            toastIconView.centerYAnchor.constraint(equalTo: toastContainer.centerYAnchor, constant: opticalVerticalOffset),
            toastIconView.widthAnchor.constraint(equalToConstant: 14),
            toastIconView.heightAnchor.constraint(equalToConstant: 14),

            toastLabel.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor, constant: textLeading),
            toastLabel.trailingAnchor.constraint(lessThanOrEqualTo: toastContainer.trailingAnchor, constant: -inset),
            toastLabel.centerYAnchor.constraint(equalTo: toastContainer.centerYAnchor, constant: opticalVerticalOffset)
        ])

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

        // Model values flip immediately (so state is always final and testable); a Core Animation
        // opacity cross-fade renders the transition without depending on AppKit animator timing.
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
                toastIconView.image = FOSTheme.symbolImage(
                    "exclamationmark.triangle.fill",
                    pointSize: 11.5,
                    weight: .semibold,
                    tintColor: FOSTheme.errorAccentColor
                )
                toastLabel.textColor = .labelColor
            } else {
                // Palette (white arrow on an accent disc) stays crisp on both light and dark glass.
                let base = NSImage(systemSymbolName: "arrow.forward.circle.fill", accessibilityDescription: nil)
                toastIconView.image = base?.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                        .applying(NSImage.SymbolConfiguration(paletteColors: [.white, FOSTheme.matchEmphasisColor]))
                )
                toastLabel.textColor = .secondaryLabelColor
            }
        }
    }

    private static func makeHintItem(keyText: String, caption: String) -> NSView {
        let keycap = FOSKeycapView(text: keyText, size: .mini)
        keycap.look = .flat

        let label = NSTextField(labelWithString: caption)
        label.font = FOSTheme.footerHintFont
        label.textColor = .tertiaryLabelColor
        label.lineBreakMode = .byClipping
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [keycap, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.setHuggingPriority(.required, for: .horizontal)
        stack.setHuggingPriority(.defaultHigh, for: .vertical)
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentHuggingPriority(.defaultHigh, for: .vertical)
        stack.setContentCompressionResistancePriority(.required, for: .horizontal)
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }
}
