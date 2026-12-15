import AppKit
import Carbon.HIToolbox
import Foundation
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Preferences Tabs

public enum PreferencesTab: Int, CaseIterable, Equatable, Hashable, Sendable {
    case general
    case fileManagers
    case favorites
    case about

    /// Fixed content width shared across all Preferences tabs.
    public static let windowWidth: CGFloat = 540

    public var title: String {
        switch self {
        case .general: return "常规"
        case .fileManagers: return "文件管理器"
        case .favorites: return "常用收藏夹"
        case .about: return "关于"
        }
    }

    public var windowTitle: String {
        switch self {
        case .general: return "常规"
        case .fileManagers: return "文件管理器"
        case .favorites: return "常用收藏夹"
        case .about: return "关于 FOS"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .fileManagers: return "macwindow.on.rectangle"
        case .favorites: return "star"
        case .about: return "info.circle"
        }
    }

    public var toolbarItemIdentifier: NSToolbarItem.Identifier {
        switch self {
        case .general: return NSToolbarItem.Identifier("FOSPreferencesTab.general")
        case .fileManagers: return NSToolbarItem.Identifier("FOSPreferencesTab.fileManagers")
        case .favorites: return NSToolbarItem.Identifier("FOSPreferencesTab.favorites")
        case .about: return NSToolbarItem.Identifier("FOSPreferencesTab.about")
        }
    }

    /// Content height per tab, measured from each pane's grouped-form layout so no pane leaves a void.
    public var preferredContentHeight: CGFloat {
        switch self {
        case .general: return 443
        case .fileManagers: return 366
        case .favorites: return 327
        case .about: return 413
        }
    }

    public static func from(toolbarItemIdentifier: NSToolbarItem.Identifier) -> PreferencesTab? {
        allCases.first { $0.toolbarItemIdentifier == toolbarItemIdentifier }
    }
}

// MARK: - Responder-Based Hotkey Recorder

/// Quiet pure-AppKit shortcut recorder: a neutral capsule holding untinted keycaps; an accent ring appears
/// only while recording. Responder-chain based (zero global event monitors).
@MainActor
final class HotkeyRecorderButton: NSButton {
    static let controlHeight: CGFloat = 22

    var hotkey: ActivationHotkey = .default {
        didSet { rebuildContentsAndAppearance(animated: false) }
    }

    var onHotkeyRecorded: ((ActivationHotkey) -> Void)?

    private(set) var isRecording: Bool = false {
        didSet {
            guard oldValue != isRecording else { return }
            rebuildContentsAndAppearance(animated: !FOSTheme.prefersReducedMotion)
        }
    }

    /// Exposed for unit testing keycap tokenization.
    var displayedKeycapTexts: [String] {
        keycapTokens(for: hotkey)
    }

    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    private let contentStack = NSStackView()
    private let recordingLabel = NSTextField(labelWithString: "按下快捷键…")
    private let escapeKeycap = PrefsKeycapView(text: "esc")

    private static let modifierOnlyKeyCodes: Set<Int> = [
        kVK_Command, kVK_RightCommand,
        kVK_Shift, kVK_RightShift,
        kVK_Option, kVK_RightOption,
        kVK_Control, kVK_RightControl,
        kVK_CapsLock, kVK_Function
    ]

    private static let supportedKeyCodes: Set<Int> = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
        kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
        kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z,
        kVK_Space, kVK_Return, kVK_Tab
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupButton()
        rebuildContentsAndAppearance(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupButton() {
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        title = ""
        focusRingType = .none
        target = self
        action = #selector(toggleRecording)
        wantsLayer = true
        layer?.cornerRadius = Self.controlHeight / 2
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.spacing = 3
        contentStack.setHuggingPriority(.required, for: .horizontal)
        contentStack.setHuggingPriority(.defaultLow, for: .vertical)
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        recordingLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        recordingLabel.lineBreakMode = .byClipping
        recordingLabel.setContentHuggingPriority(.required, for: .horizontal)
        recordingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        recordingLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(contentStack)

        // Hug the keycaps tightly (2.5pt optical inset matches the keycap-to-capsule vertical gap) but never
        // shrink below a comfortable click target.
        let tightWidth = widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: 10)
        tightWidth.priority = NSLayoutConstraint.Priority(749)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.controlHeight),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            contentStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            contentStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 5),
            contentStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -5),
            tightWidth
        ])

        setAccessibilityRole(.button)
        setAccessibilityLabel("唤起快捷键")
        setAccessibilityHelp("点击后按下组合键录制快捷键，按 Esc 取消")
    }

    /// Disable `NSButton`'s empty-title intrinsic width so Auto Layout sizes strictly from `contentStack`.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.controlHeight)
    }

    /// Route clicks anywhere inside the capsule (including over embedded keycaps) directly to the button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isEnabled else { return nil }
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            isRecording = false
        }
        return super.resignFirstResponder()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHovered else { return }
        isHovered = true
        applyAppearance(animated: !FOSTheme.prefersReducedMotion)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovered else { return }
        isHovered = false
        applyAppearance(animated: !FOSTheme.prefersReducedMotion)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(animated: false)
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        let keyCode = Int(event.keyCode)
        if keyCode == kVK_Escape {
            stopRecording()
            return
        }

        // Ignore bare modifier keys silently.
        if Self.modifierOnlyKeyCodes.contains(keyCode) {
            return
        }

        let modifiers = event.modifierFlags.intersection(ActivationHotkey.supportedModifierMask)
        let hasPrimaryModifier = modifiers.contains(.control) || modifiers.contains(.option) || modifiers.contains(.command)
        guard hasPrimaryModifier, Self.supportedKeyCodes.contains(keyCode) else {
            NSSound.beep()
            return
        }

        let recorded = ActivationHotkey(
            keyCode: event.keyCode,
            modifierFlags: modifiers,
            isEnabled: hotkey.isEnabled
        )
        hotkey = recorded
        stopRecording()
        onHotkeyRecorded?(recorded)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    func beginRecording() {
        isRecording = true
        window?.makeFirstResponder(self)
    }

    func stopRecording() {
        isRecording = false
    }

    @objc private func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            beginRecording()
        }
    }

    private func rebuildContentsAndAppearance(animated: Bool) {
        for view in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if isRecording {
            contentStack.spacing = 6
            contentStack.addArrangedSubview(recordingLabel)
            contentStack.addArrangedSubview(escapeKeycap)
            contentStack.alphaValue = 1.0
            setAccessibilityValue("正在录制，按下快捷键或按 Esc 取消")
            toolTip = "按下组合键以设置快捷键，按 Esc 取消"
        } else {
            contentStack.spacing = 3
            for token in keycapTokens(for: hotkey) {
                contentStack.addArrangedSubview(PrefsKeycapView(text: token))
            }
            contentStack.alphaValue = hotkey.isEnabled ? 1.0 : 0.4
            let valueText = hotkey.isEnabled ? hotkey.displayString : "已禁用（\(hotkey.displayString)）"
            setAccessibilityValue(valueText)
            toolTip = hotkey.isEnabled
                ? "当前快捷键：\(hotkey.displayString)（点击重新录制）"
                : "快捷键已禁用（点击录制新快捷键）"
        }

        invalidateIntrinsicContentSize()
        applyAppearance(animated: animated)
    }

    private func applyAppearance(animated: Bool) {
        let dark = PrefsStyle.isDark(effectiveAppearance)

        let update = {
            self.effectiveAppearance.performAsCurrentDrawingAppearance {
                if self.isRecording {
                    let accent = NSColor.controlAccentColor
                    self.layer?.backgroundColor = accent.withAlphaComponent(dark ? 0.16 : 0.08).cgColor
                    self.layer?.borderColor = accent.cgColor
                    self.layer?.borderWidth = 1.5
                    self.recordingLabel.textColor = .secondaryLabelColor
                } else {
                    let fill: NSColor
                    if dark {
                        fill = NSColor.white.withAlphaComponent(self.isHovered ? 0.11 : 0.07)
                    } else {
                        fill = self.isHovered
                            ? NSColor(white: 0.985, alpha: 1)
                            : NSColor.white
                    }
                    self.layer?.backgroundColor = fill.cgColor
                    self.layer?.borderColor = (dark
                        ? NSColor.white.withAlphaComponent(0.10)
                        : NSColor.black.withAlphaComponent(0.11)).cgColor
                    self.layer?.borderWidth = 0.5
                }
            }
        }

        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(FOSTheme.Motion.fastDuration)
        } else {
            CATransaction.setDisableActions(true)
        }
        update()
        CATransaction.commit()
    }

    private func keycapTokens(for hotkey: ActivationHotkey) -> [String] {
        var tokens: [String] = []
        let flags = hotkey.modifierFlags
        var modifierPrefix = ""
        if flags.contains(.control) {
            tokens.append("⌃")
            modifierPrefix += "⌃"
        }
        if flags.contains(.option) {
            tokens.append("⌥")
            modifierPrefix += "⌥"
        }
        if flags.contains(.shift) {
            tokens.append("⇧")
            modifierPrefix += "⇧"
        }
        if flags.contains(.command) {
            tokens.append("⌘")
            modifierPrefix += "⌘"
        }

        let display = hotkey.displayString
        let keyPart: String
        if display.hasPrefix(modifierPrefix) {
            keyPart = String(display.dropFirst(modifierPrefix.count))
        } else {
            keyPart = display
        }
        if !keyPart.isEmpty {
            tokens.append(keyPart)
        }
        return tokens
    }
}

// MARK: - Grouped Form Row

/// System Settings form row: optional 22pt icon tile, 13pt title + optional 11pt secondary subtitle,
/// and a trailing control, on a 44pt rhythm (36pt when there is no subtitle).
@MainActor
final class PreferencesSettingRowView: NSView {
    let iconTile: PrefsIconTileView?
    let titleLabel: NSTextField
    let subtitleLabel: NSTextField?
    let controlView: NSView

    init(
        symbolName: String? = nil,
        symbolTint: NSColor? = nil,
        title: String,
        subtitle: String? = nil,
        control: NSView,
        height: CGFloat? = nil
    ) {
        if let symbolName, let symbolTint {
            self.iconTile = PrefsIconTileView(symbolName: symbolName, tint: symbolTint)
        } else {
            self.iconTile = nil
        }

        self.titleLabel = PrefsStyle.makeLabel(title)
        if let subtitle, !subtitle.isEmpty {
            self.subtitleLabel = PrefsStyle.makeLabel(subtitle, font: PrefsStyle.subtitleFont, color: .secondaryLabelColor)
        } else {
            self.subtitleLabel = nil
        }
        self.controlView = control

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let resolvedHeight = height ?? (subtitleLabel == nil ? PrefsStyle.compactRowHeight : PrefsStyle.rowHeight)
        setupLayout(title: title, height: resolvedHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupLayout(title: String, height: CGFloat) {
        var textViews: [NSView] = [titleLabel]
        if let subtitleLabel {
            textViews.append(subtitleLabel)
        }

        let textStack = NSStackView(views: textViews)
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setHuggingPriority(.required, for: .vertical)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.translatesAutoresizingMaskIntoConstraints = false

        controlView.translatesAutoresizingMaskIntoConstraints = false
        controlView.setContentHuggingPriority(.required, for: .horizontal)
        controlView.setContentCompressionResistancePriority(.required, for: .horizontal)

        if !(controlView is NSStackView), (controlView.accessibilityLabel()?.isEmpty ?? true) {
            controlView.setAccessibilityLabel(title)
        }

        addSubview(textStack)
        addSubview(controlView)

        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: height),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: controlView.leadingAnchor, constant: -12),
            controlView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PrefsStyle.rowTrailingInset),
            controlView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ]

        if let iconTile {
            addSubview(iconTile)
            constraints += [
                iconTile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PrefsStyle.rowLeadingInset),
                iconTile.centerYAnchor.constraint(equalTo: centerYAnchor),
                textStack.leadingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: PrefsStyle.iconToTextSpacing)
            ]
        } else {
            constraints.append(textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PrefsStyle.rowLeadingInset))
        }

        NSLayoutConstraint.activate(constraints)
    }
}

// MARK: - File Manager Preference Row

/// File Managers row: real 28pt app icon, name + compact live status badge, a cleanly truncated monospaced
/// bundle identifier, and a trailing switch.
@MainActor
final class FileManagerPreferenceRowView: NSView {
    static let iconSize: CGFloat = 28
    static let rowHeight: CGFloat = 50
    /// Leading edge of the text column (separators align here).
    static var textColumnInset: CGFloat { PrefsStyle.rowLeadingInset + iconSize + PrefsStyle.iconToTextSpacing }

    let kind: FileManagerKind
    var onToggleChanged: ((Bool) -> Void)?

    private let iconView = NSImageView()
    private let nameLabel = PrefsStyle.makeLabel("")
    let statusChip = PrefsStatusBadgeView(text: "未安装", tone: .neutral)
    private let bundleIDLabel = PrefsStyle.makeLabel("", font: PrefsStyle.monoFont, color: .tertiaryLabelColor)
    let toggleSwitch = NSSwitch()

    private var lastStatus: ProviderStatusSummary?

    init(kind: FileManagerKind) {
        self.kind = kind
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupLayout() {
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        refreshIcon(isInstalled: true)

        nameLabel.stringValue = kind.displayName
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let identifiers = kind.bundleIdentifiers
        bundleIDLabel.stringValue = identifiers.first ?? ""
        bundleIDLabel.toolTip = identifiers.joined(separator: "\n")
        bundleIDLabel.lineBreakMode = .byTruncatingMiddle
        bundleIDLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bundleIDLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        toggleSwitch.controlSize = .small
        toggleSwitch.target = self
        toggleSwitch.action = #selector(handleSwitchToggled)
        toggleSwitch.setAccessibilityLabel("启用 \(kind.displayName)")
        toggleSwitch.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(nameLabel)
        addSubview(statusChip)
        addSubview(bundleIDLabel)
        addSubview(toggleSwitch)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.rowHeight),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PrefsStyle.rowLeadingInset),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSize),

            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: PrefsStyle.iconToTextSpacing),
            nameLabel.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),

            statusChip.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 7),
            statusChip.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            statusChip.trailingAnchor.constraint(lessThanOrEqualTo: toggleSwitch.leadingAnchor, constant: -12),

            bundleIDLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            bundleIDLabel.topAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            bundleIDLabel.trailingAnchor.constraint(lessThanOrEqualTo: toggleSwitch.leadingAnchor, constant: -16),

            toggleSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PrefsStyle.rowTrailingInset),
            toggleSwitch.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func update(status: ProviderStatusSummary) {
        lastStatus = status
        toggleSwitch.state = status.isEnabled ? .on : .off

        if !status.isInstalled {
            statusChip.update(text: "未安装", tone: .neutral)
        } else if status.isRunning {
            let text = status.openFolderCount > 0
                ? "运行中 · \(status.openFolderCount) 个文件夹"
                : "运行中"
            statusChip.update(text: text, tone: .success)
        } else {
            statusChip.update(text: "未运行", tone: .neutral)
        }

        nameLabel.textColor = status.isInstalled ? .labelColor : .secondaryLabelColor
        refreshIcon(isInstalled: status.isInstalled)
        toggleSwitch.setAccessibilityValue(status.isEnabled ? 1 : 0)
        setAccessibilityLabel("\(kind.displayName)，\(statusChip.text)")
    }

    private func refreshIcon(isInstalled: Bool) {
        let size = NSSize(width: Self.iconSize, height: Self.iconSize)
        if let url = kind.bundleIdentifiers.lazy.compactMap({
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }).first {
            let icon = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
            icon.size = size
            iconView.image = icon
            iconView.alphaValue = 1
        } else {
            // Not installed: a dimmed generic application icon keeps the column calm and native.
            let generic = NSWorkspace.shared.icon(for: .applicationBundle)
            generic.size = size
            iconView.image = generic
            iconView.alphaValue = isInstalled ? 1 : 0.55
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let lastStatus {
            update(status: lastStatus)
        }
    }

    @objc private func handleSwitchToggled() {
        onToggleChanged?(toggleSwitch.state == .on)
    }
}

// MARK: - Favorite Folder Table Cell View

/// Favorites list cell (44pt): real Finder folder icon, name + abbreviated path, and hover-revealed
/// inline actions (reveal in Finder, remove). Selection is drawn inset by `PrefsInsetTableRowView`.
@MainActor
final class FavoriteFolderRowView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FOSFavoriteFolderRow")
    static let rowHeight: CGFloat = 44

    var onRevealInFinder: (() -> Void)?
    var onRemove: (() -> Void)?
    private(set) var currentPath: String = ""

    private let folderIconView = NSImageView()
    private let nameLabel = PrefsStyle.makeLabel("")
    private let pathLabel = PrefsStyle.makeLabel("", font: PrefsStyle.subtitleFont, color: .secondaryLabelColor)
    private let revealButton = PrefsInlineIconButton(symbolName: "magnifyingglass", pointSize: 11.5, accessibilityLabel: "在 Finder 中显示")
    private let removeButton = PrefsInlineIconButton(symbolName: "xmark.circle.fill", pointSize: 12.5, accessibilityLabel: "移除收藏夹")
    private let actionsStack = NSStackView()

    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    /// True when the inline row actions are currently revealed (hover or selection).
    var areActionsVisible: Bool { actionsStack.alphaValue > 0.5 }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            guard oldValue != backgroundStyle else { return }
            updateInteractiveState(animated: false)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupLayout() {
        folderIconView.imageScaling = .scaleProportionallyUpOrDown
        folderIconView.setAccessibilityElement(false)
        folderIconView.translatesAutoresizingMaskIntoConstraints = false

        pathLabel.lineBreakMode = .byTruncatingMiddle

        let textStack = NSStackView(views: [nameLabel, pathLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setHuggingPriority(.required, for: .vertical)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textStack.translatesAutoresizingMaskIntoConstraints = false

        revealButton.target = self
        revealButton.action = #selector(handleRevealClicked)
        removeButton.target = self
        removeButton.action = #selector(handleRemoveClicked)
        removeButton.symbolTint = .tertiaryLabelColor

        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 2
        actionsStack.setHuggingPriority(.required, for: .horizontal)
        actionsStack.setHuggingPriority(.defaultLow, for: .vertical)
        actionsStack.alphaValue = 0
        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        actionsStack.addArrangedSubview(revealButton)
        actionsStack.addArrangedSubview(removeButton)

        imageView = folderIconView
        textField = nameLabel

        addSubview(folderIconView)
        addSubview(textStack)
        addSubview(actionsStack)

        let contentInset = PrefsInsetTableRowView.horizontalInset + 8
        NSLayoutConstraint.activate([
            folderIconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentInset),
            folderIconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            folderIconView.widthAnchor.constraint(equalToConstant: 26),
            folderIconView.heightAnchor.constraint(equalToConstant: 26),

            textStack.leadingAnchor.constraint(equalTo: folderIconView.trailingAnchor, constant: 9),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: actionsStack.leadingAnchor, constant: -8),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            actionsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(contentInset - 4)),
            actionsStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(path: String, isLastRow: Bool) {
        currentPath = path
        let name = path == "/" ? "/" : URL(fileURLWithPath: path).lastPathComponent
        let abbreviated = FolderEntry.abbreviatePath(path)

        folderIconView.image = FolderIconCache.shared.icon(forPath: path, size: NSSize(width: 26, height: 26))
        nameLabel.stringValue = name
        pathLabel.stringValue = abbreviated
        toolTip = path

        revealButton.setAccessibilityLabel("在 Finder 中显示 \(name)")
        removeButton.setAccessibilityLabel("移除收藏夹 \(name)")
        setAccessibilityLabel("\(name)，\(abbreviated)")

        updateInteractiveState(animated: false)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        onRevealInFinder = nil
        onRemove = nil
        updateInteractiveState(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHovered else { return }
        isHovered = true
        updateInteractiveState(animated: !FOSTheme.prefersReducedMotion)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovered else { return }
        isHovered = false
        updateInteractiveState(animated: !FOSTheme.prefersReducedMotion)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateInteractiveState(animated: false)
    }

    private var isRowSelected: Bool {
        (superview as? NSTableRowView)?.isSelected ?? false
    }

    private func updateInteractiveState(animated: Bool) {
        let isEmphasized = (backgroundStyle == .emphasized)
        let shouldShowActions = isHovered || isRowSelected || isEmphasized

        nameLabel.textColor = isEmphasized ? .alternateSelectedControlTextColor : .labelColor
        pathLabel.textColor = isEmphasized
            ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8)
            : .secondaryLabelColor
        revealButton.symbolTint = isEmphasized
            ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.9)
            : .secondaryLabelColor
        removeButton.symbolTint = isEmphasized
            ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.9)
            : .tertiaryLabelColor

        let targetAlpha: CGFloat = shouldShowActions ? 1.0 : 0.0
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = FOSTheme.Motion.hoverDuration
                actionsStack.animator().alphaValue = targetAlpha
            }
        } else {
            actionsStack.alphaValue = targetAlpha
        }
    }

    /// Re-evaluates action visibility when the hosting row's selection changes.
    func selectionDidChange() {
        updateInteractiveState(animated: false)
    }

    @objc private func handleRevealClicked() {
        onRevealInFinder?()
    }

    @objc private func handleRemoveClicked() {
        onRemove?()
    }
}

// MARK: - About Hero Icon with Soft Glow

/// Renders the FOS app icon over a soft adaptive radial glow (pure `CALayer`, no `NSShadow` mixing)
/// with a gentle contact shadow under the icon.
@MainActor
final class AboutIconHaloView: NSView {
    private let iconSize: CGFloat
    private let haloLayer = CAGradientLayer()
    private let iconButton = NSButton()
    private let wink = IconWink()

    init(iconSize: CGFloat = 96) {
        self.iconSize = iconSize
        super.init(frame: .zero)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: iconSize, height: iconSize)
    }

    private func setupView() {
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        haloLayer.type = .radial
        haloLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        haloLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        haloLayer.locations = [0.0, 0.45, 1.0]
        layer?.addSublayer(haloLayer)

        iconButton.isBordered = false
        iconButton.imagePosition = .imageOnly
        iconButton.imageScaling = .scaleProportionallyUpOrDown
        (iconButton.cell as? NSButtonCell)?.highlightsBy = []
        iconButton.target = self
        iconButton.action = #selector(playWink)
        iconButton.wantsLayer = true
        iconButton.layer?.masksToBounds = false
        iconButton.setAccessibilityLabel("FOS 应用图标")
        iconButton.setAccessibilityHelp("点击眨眼")
        iconButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconButton)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: iconSize),
            heightAnchor.constraint(equalToConstant: iconSize),

            iconButton.topAnchor.constraint(equalTo: topAnchor),
            iconButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            iconButton.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        applyAppearance()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let spread = iconSize * 0.42
        haloLayer.frame = bounds.insetBy(dx: -spread, dy: -spread)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    @objc private func playWink() {
        guard let original = iconButton.image else { return }
        wink.play { [weak iconButton] openness in
            iconButton?.image = Self.winkFrame(from: original, openness: openness)
        }
    }

    static func winkFrame(from original: NSImage, openness: CGFloat) -> NSImage {
        // The About icon is rasterized at 256px. Borrow a clean strip of the pane next to
        // the wink and the left eye's color so the animation follows the system artwork.
        // The face moved up by 1/64 of the 206px tile, rounded to the nearest pixel.
        let paneStrip = CGRect(x: 155, y: 101, width: 8, height: 32)
        guard openness > 0, let source = original.representations.first as? NSBitmapImageRep,
              source.pixelsWide == 256, source.pixelsHigh == 256,
              let eyeColor = source.colorAt(x: 111, y: 117),
              let pane = source.cgImage?.cropping(to: paneStrip),
              let frame = source.copy() as? NSBitmapImageRep,
              let context = NSGraphicsContext(bitmapImageRep: frame)?.cgContext else { return original }

        context.scaleBy(x: original.size.width / 256, y: original.size.height / 256)
        context.draw(pane, in: CGRect(x: 128, y: 256 - paneStrip.maxY, width: 28, height: paneStrip.height))
        // Map the menu glyph's eye center to the app icon. The open oval is slightly
        // lower and taller here to match the 18 × 25 pixel left eye.
        context.translateBy(x: 142, y: 256 - (114 + 2 * openness))
        context.scaleBy(x: 6 + 0.65 * openness, y: -5.8 - 0.8 * openness)
        context.translateBy(x: -11.15, y: -7.3)
        context.setFillColor(eyeColor.cgColor)
        IconWink.addEye(to: context, openness: openness)
        context.fillPath()

        let image = NSImage(size: original.size)
        image.addRepresentation(frame)
        return image
    }

    private func applyAppearance() {
        wink.stop()
        let dark = PrefsStyle.isDark(effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let glowBase = NSColor(srgbRed: 0.20, green: 0.50, blue: 1.0, alpha: 1.0)
            iconButton.image = FOSTheme.appIconImage()
            haloLayer.colors = [
                glowBase.withAlphaComponent(dark ? 0.26 : 0.16).cgColor,
                glowBase.withAlphaComponent(dark ? 0.09 : 0.05).cgColor,
                glowBase.withAlphaComponent(0.0).cgColor
            ]

            iconButton.layer?.shadowColor = NSColor.black.cgColor
            iconButton.layer?.shadowOpacity = dark ? 0.38 : 0.16
            iconButton.layer?.shadowRadius = 8
            iconButton.layer?.shadowOffset = CGSize(width: 0, height: -3)
        }
    }
}
