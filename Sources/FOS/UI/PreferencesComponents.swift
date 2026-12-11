import AppKit
import Foundation
import QuartzCore

// MARK: - Preferences Design Tokens

/// Preferences-only layout + colour tokens mirroring the macOS Tahoe System Settings grouped-form rhythm.
///
/// Kept separate from the floating bar's `FOSTheme` so the Settings window can match first-party
/// proportions (13pt rows, 22pt icon tiles, hairline separators aligned to the text column) independently.
@MainActor
enum PrefsStyle {
    // Window rhythm
    static let contentInset: CGFloat = 20
    static let paneTopInset: CGFloat = 20
    static let paneBottomInset: CGFloat = 20
    static let sectionSpacing: CGFloat = 20
    static let headerToGroupSpacing: CGFloat = 7
    static let headerLeadingInset: CGFloat = 8

    // Group box
    static let groupCornerRadius: CGFloat = 12

    // Rows
    static let rowHeight: CGFloat = 44
    static let compactRowHeight: CGFloat = 36
    static let rowLeadingInset: CGFloat = 10
    static let rowTrailingInset: CGFloat = 12
    static let iconTileSize: CGFloat = 22
    static let iconToTextSpacing: CGFloat = 10
    /// Leading edge of the text column for rows with a leading icon tile (separators align here).
    static var textColumnInset: CGFloat { rowLeadingInset + iconTileSize + iconToTextSpacing }

    // Typography
    static let titleFont = NSFont.systemFont(ofSize: 13, weight: .regular)
    static let subtitleFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    static let sectionHeaderFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let footnoteFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    static let monoFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    static let badgeFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantDark, .vibrantLight]).map {
            $0 == .darkAqua || $0 == .vibrantDark
        } ?? false
    }

    /// Group box fill: a whisper of the label colour over the window background (SwiftUI grouped `Form`).
    static func groupFill(dark: Bool) -> NSColor {
        dark ? NSColor.white.withAlphaComponent(0.050) : NSColor.black.withAlphaComponent(0.030)
    }

    static func groupBorder(dark: Bool) -> NSColor {
        dark ? NSColor.white.withAlphaComponent(0.075) : NSColor.black.withAlphaComponent(0.055)
    }

    static func separator(dark: Bool) -> NSColor {
        dark ? NSColor.white.withAlphaComponent(0.085) : NSColor.black.withAlphaComponent(0.085)
    }

    static func makeLabel(
        _ text: String,
        font: NSFont = PrefsStyle.titleFont,
        color: NSColor = .labelColor
    ) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    static func makeSectionHeader(_ text: String) -> NSTextField {
        let label = makeLabel(text, font: sectionHeaderFont, color: .labelColor)
        label.setAccessibilityRole(.staticText)
        return label
    }

    static func makeFootnote(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = footnoteFont
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }
}

// MARK: - Hairline Separator

/// One-device-pixel separator line that stays crisp at any backing scale and adapts to Light/Dark.
@MainActor
final class PrefsSeparatorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 1)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let scale = window?.backingScaleFactor ?? 2
        let thickness = 1.0 / scale
        PrefsStyle.separator(dark: PrefsStyle.isDark(effectiveAppearance)).setFill()
        NSRect(x: 0, y: bounds.maxY - thickness, width: bounds.width, height: thickness).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
}

// MARK: - Grouped Form Box

/// System Settings grouped-form box: continuous 12pt corners, translucent label-tinted fill, hairline rim,
/// no drop shadow, and separators automatically inset to the rows' text column.
@MainActor
final class PrefsGroupBoxView: NSView {
    /// Clipped surface hosting rows or custom content (e.g. the Favorites table).
    let contentView = NSView()
    private(set) var rows: [NSView] = []
    private(set) var separators: [PrefsSeparatorView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = PrefsStyle.groupCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: topAnchor),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// Stacks `rows` vertically, inserting hairline separators inset by `separatorInset` from the leading edge
    /// and `PrefsStyle.rowTrailingInset` from the trailing edge.
    func setRows(_ newRows: [NSView], separatorInset: CGFloat = PrefsStyle.textColumnInset) {
        (rows + separators).forEach { $0.removeFromSuperview() }
        rows = newRows
        separators = []
        guard !newRows.isEmpty else { return }

        var constraints: [NSLayoutConstraint] = []
        var previousBottom = contentView.topAnchor
        for (index, row) in newRows.enumerated() {
            row.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(row)
            constraints += [
                row.topAnchor.constraint(equalTo: previousBottom),
                row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
            ]
            previousBottom = row.bottomAnchor

            if index < newRows.count - 1 {
                let separator = PrefsSeparatorView()
                contentView.addSubview(separator)
                separators.append(separator)
                constraints += [
                    separator.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                    separator.heightAnchor.constraint(equalToConstant: 1),
                    separator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: separatorInset),
                    separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -PrefsStyle.rowTrailingInset)
                ]
            }
        }
        constraints.append(previousBottom.constraint(equalTo: contentView.bottomAnchor))
        NSLayoutConstraint.activate(constraints)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = PrefsStyle.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = PrefsStyle.groupFill(dark: dark).cgColor
            layer?.borderColor = PrefsStyle.groupBorder(dark: dark).cgColor
            layer?.borderWidth = 0.5
        }
    }
}

// MARK: - Icon Tile

/// 22pt System Settings icon tile: continuous-corner squircle, gentle vertical gradient with calmed
/// saturation, and a centred white SF Symbol.
@MainActor
final class PrefsIconTileView: NSView {
    private(set) var symbolName: String
    private(set) var tint: NSColor
    private let tileSize: CGFloat
    private let gradientLayer = CAGradientLayer()
    private let imageView = NSImageView()

    init(symbolName: String, tint: NSColor, size: CGFloat = PrefsStyle.iconTileSize) {
        self.symbolName = symbolName
        self.tint = tint
        self.tileSize = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = (size * 0.2266).rounded(.toNearestOrAwayFromZero)
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(gradientLayer)

        imageView.imageScaling = .scaleNone
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(false)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: tileSize, height: tileSize)
    }

    func configure(symbolName: String, tint: NSColor) {
        self.symbolName = symbolName
        self.tint = tint
        applyAppearance()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = tint.usingColorSpace(.sRGB) ?? tint
            // Calm the saturation slightly so tiles sit level with 13pt text instead of shouting.
            let calmed = base.blended(withFraction: 0.08, of: NSColor(white: 0.55, alpha: 1)) ?? base
            let top = calmed.blended(withFraction: 0.12, of: .white) ?? calmed
            let bottom = calmed.blended(withFraction: 0.06, of: .black) ?? calmed
            gradientLayer.colors = [top.cgColor, bottom.cgColor]

            let pointSize = (tileSize * 0.55).rounded()
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            imageView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }
    }
}

// MARK: - Status Badge

/// Compact 18pt status capsule (dot or SF Symbol + 10.5pt label) used for live provider and permission states.
@MainActor
final class PrefsStatusBadgeView: NSView {
    enum Tone: Equatable {
        case neutral
        case success
        case warning
        case accent
    }

    private(set) var text: String
    private(set) var tone: Tone
    private(set) var symbolName: String?

    /// Hides the leading dot / symbol (e.g. for a plain version capsule).
    var hidesIndicator: Bool = false {
        didSet { update(text: text, tone: tone, symbolName: symbolName) }
    }

    private let dotView = NSView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let stack = NSStackView()

    init(text: String, tone: Tone = .neutral, symbolName: String? = nil) {
        self.text = text
        self.tone = tone
        self.symbolName = symbolName
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleNone
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = PrefsStyle.badgeFont
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setViews([dotView, iconView, label], in: .leading)
        addSubview(stack)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update(text: text, tone: tone, symbolName: symbolName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func update(text: String, tone: Tone, symbolName: String? = nil) {
        self.text = text
        self.tone = tone
        self.symbolName = symbolName
        label.stringValue = text
        dotView.isHidden = hidesIndicator || symbolName != nil
        iconView.isHidden = hidesIndicator || symbolName == nil
        setAccessibilityLabel(text)
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = PrefsStyle.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent: NSColor
            let foreground: NSColor
            let fill: NSColor
            switch tone {
            case .neutral:
                accent = .tertiaryLabelColor
                foreground = .secondaryLabelColor
                fill = dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.05)
            case .success:
                accent = .systemGreen
                foreground = dark
                    ? NSColor(srgbRed: 0.42, green: 0.86, blue: 0.52, alpha: 1)
                    : NSColor(srgbRed: 0.10, green: 0.50, blue: 0.20, alpha: 1)
                fill = NSColor.systemGreen.withAlphaComponent(dark ? 0.16 : 0.11)
            case .warning:
                accent = .systemOrange
                foreground = dark
                    ? NSColor(srgbRed: 1.0, green: 0.72, blue: 0.36, alpha: 1)
                    : NSColor(srgbRed: 0.68, green: 0.36, blue: 0.0, alpha: 1)
                fill = NSColor.systemOrange.withAlphaComponent(dark ? 0.17 : 0.12)
            case .accent:
                accent = .controlAccentColor
                foreground = .secondaryLabelColor
                fill = dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.05)
            }
            layer?.backgroundColor = fill.cgColor
            label.textColor = foreground
            dotView.layer?.backgroundColor = accent.cgColor
            if let symbolName {
                let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [foreground]))
                iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)
            } else {
                iconView.image = nil
            }
        }
    }
}

// MARK: - Neutral Keycap

/// Quiet neutral keycap glyph (no tint) used inside the hotkey recorder capsule.
@MainActor
final class PrefsKeycapView: NSView {
    private(set) var text: String
    private let label = NSTextField(labelWithString: "")

    init(text: String) {
        self.text = text
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous

        label.stringValue = text
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(label)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 17),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(false)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// Square for single glyphs, padded capsule for words (e.g. "esc").
    override var intrinsicContentSize: NSSize {
        let labelWidth = ceil(label.intrinsicContentSize.width)
        return NSSize(width: max(17, labelWidth + 2), height: 17)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = PrefsStyle.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (dark
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.black.withAlphaComponent(0.06)).cgColor
            label.textColor = .labelColor
        }
    }
}

// MARK: - Inline Icon Button

/// Borderless SF Symbol button for inline row actions (hover-revealed favorites actions, hotkey reset).
@MainActor
final class PrefsInlineIconButton: NSButton {
    private let symbolName: String
    private let pointSize: CGFloat
    var symbolTint: NSColor = .secondaryLabelColor {
        didSet { contentTintColor = symbolTint }
    }

    init(symbolName: String, pointSize: CGFloat = 12, accessibilityLabel: String) {
        self.symbolName = symbolName
        self.pointSize = pointSize
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?
            .withSymbolConfiguration(config)
        contentTintColor = symbolTint
        toolTip = accessibilityLabel
        setAccessibilityLabel(accessibilityLabel)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}

// MARK: - Inset Selection Row View

/// Table row view drawing an inset, continuous-corner selection (accent when focused, quiet grey otherwise)
/// instead of AppKit's full-bleed selection bar.
@MainActor
final class PrefsInsetTableRowView: NSTableRowView {
    static let horizontalInset: CGFloat = 6

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none, isSelected else { return }
        let rect = bounds.insetBy(dx: Self.horizontalInset, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        if isEmphasized {
            NSColor.selectedContentBackgroundColor.setFill()
        } else {
            let dark = PrefsStyle.isDark(effectiveAppearance)
            (dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.07)).setFill()
        }
        path.fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {}

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        (isSelected && isEmphasized) ? .emphasized : .normal
    }
}
