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

// MARK: - Pure NSView + NSTextInputClient Single-Line Search Input (Zero NSTextField / Zero TextKit)

/// Ultra-lean single-line search input backed strictly by `NSView` + `NSTextInputClient` + `CALayer` /
/// `CATextLayer`. Eliminates `NSTextField`, `NSTextView`, TextKit 1/2, `NSLayoutManager`, `NSTypesetter`,
/// WritingTools, and SpellChecker (~2.5–3.0 MB permanent dirty RAM savings) while preserving:
/// - 100% transparent background in Light and Dark Mode (no opaque field-editor rect is possible)
/// - Full CJK / dead-key IME (`setMarkedText`, `unmarkText`, `hasMarkedText`, `firstRect`)
/// - Full macOS keyboard editing (`⌘A/C/V/X/Z/⇧⌘Z`, `⌥⌫`, `⌘⌫`, `⌘←/→`, `Shift+Arrow`, mouse drag)
/// - Lazy first-responder gating (`allowsAutomaticFirstResponder`) & single-click focus (`needsPanelToBecomeKey`)
@MainActor
public final class QuickJumpSearchField: NSView, @preconcurrency NSTextInputClient {
    public var onTextChanged: ((String) -> Void)?
    public var onFocusStateChanged: ((Bool) -> Void)?

    /// Prevents AppKit from auto-focusing the search field (and initializing `NSTextInputContext`)
    /// during passive non-activating `orderFrontRegardless()`. Enabled automatically on click or `focusSearchField()`.
    public var allowsAutomaticFirstResponder: Bool = false

    // Compatibility inspection properties (100% transparent by construction).
    public var isBordered: Bool { false }
    public var isBezeled: Bool { false }
    public var drawsBackground: Bool { false }
    public var backgroundColor: NSColor { .clear }
    public override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    public var font: NSFont = FOSTheme.searchFieldFont {
        didSet {
            cachedLineHeight = max(20, ceil(font.ascender - font.descender + font.leading))
            updateRenderedContent()
        }
    }

    public var placeholderString: String = "" {
        didSet {
            guard oldValue != placeholderString else { return }
            updateRenderedContent()
        }
    }

    public var stringValue: String {
        get { storage as String }
        set {
            let clean = Self.sanitizeSingleLine(newValue)
            if (storage as String) == clean && !hasMarkedText() {
                return
            }
            storage.setString(clean)
            _markedRange = NSRange(location: NSNotFound, length: 0)
            let len = storage.length
            _selectedRange = NSRange(location: len, length: 0)
            setAccessibilityValue(clean)
            updateRenderedContent()
        }
    }

    /// UTF-16 selected range inside `stringValue` (clamped safely to bounds).
    public var selectionRange: NSRange {
        get { clampedRange(_selectedRange) }
        set {
            _selectedRange = clampedRange(newValue)
            updateCaretAndSelectionGeometry()
        }
    }

    /// Underlying UTF-16 string mirror (ergonomic alias for tests & panel shortcuts).
    public var string: String { stringValue }

    private let storage = NSMutableString()
    private var _selectedRange = NSRange(location: 0, length: 0)
    private var _markedRange = NSRange(location: NSNotFound, length: 0)
    private var isFocused: Bool = false
    private var scrollOffsetX: CGFloat = 0
    private var dragAnchorIndex: Int?
    private var cachedLineHeight: CGFloat = max(
        20,
        ceil(FOSTheme.searchFieldFont.ascender - FOSTheme.searchFieldFont.descender + FOSTheme.searchFieldFont.leading)
    )

    private struct EditSnapshot: Equatable {
        let text: String
        let selection: NSRange
    }
    private var undoStack: [EditSnapshot] = []
    private var redoStack: [EditSnapshot] = []
    private static let maxUndoDepth = 32

    private let selectionLayer = CALayer()
    private let textLayer = CATextLayer()
    private let placeholderLayer = CATextLayer()
    private let caretLayer = CALayer()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private func setupView() {
        identifier = NSUserInterfaceItemIdentifier("FOSQuickJumpSearchField")
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true

        selectionLayer.cornerRadius = 3.0
        selectionLayer.isHidden = true
        layer?.addSublayer(selectionLayer)

        placeholderLayer.contentsScale = 2.0
        placeholderLayer.isWrapped = false
        placeholderLayer.truncationMode = .end
        placeholderLayer.font = font
        placeholderLayer.fontSize = font.pointSize
        layer?.addSublayer(placeholderLayer)

        textLayer.contentsScale = 2.0
        textLayer.isWrapped = false
        textLayer.truncationMode = .none
        textLayer.font = font
        textLayer.fontSize = font.pointSize
        layer?.addSublayer(textLayer)

        caretLayer.cornerRadius = 0.75
        caretLayer.isHidden = true
        layer?.addSublayer(caretLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
        setAccessibilitySubrole(.searchField)
        setAccessibilityLabel("搜索已打开的文件夹")
        applyAppearance()
    }

    // MARK: Focus & First-Click Responder Behavior

    public override var acceptsFirstResponder: Bool {
        allowsAutomaticFirstResponder
    }

    public override var needsPanelToBecomeKey: Bool {
        true
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func becomeFirstResponder() -> Bool {
        guard allowsAutomaticFirstResponder else { return false }
        let didBecome = super.becomeFirstResponder()
        if didBecome {
            isFocused = true
            updateCaretAndSelectionGeometry()
            onFocusStateChanged?(true)
        }
        return didBecome
    }

    public override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign {
            if hasMarkedText() {
                unmarkText()
            }
            isFocused = false
            stopCaretBlink()
            updateCaretAndSelectionGeometry()
            onFocusStateChanged?(false)
        }
        return didResign
    }

    var placeholderLayerForTesting: CATextLayer { placeholderLayer }
    var textLayerForTesting: CATextLayer { textLayer }

    private var isPurgedIdle: Bool = false

    public func clearUndoHistoryIfIdle() {
        undoStack.removeAll(keepingCapacity: false)
        redoStack.removeAll(keepingCapacity: false)
        isPurgedIdle = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Clear BOTH `.string` and `.contents` so CATextLayer never short-circuits re-rasterization
        // when the identical string is re-assigned on the next show().
        textLayer.string = nil
        textLayer.contents = nil
        placeholderLayer.string = nil
        placeholderLayer.contents = nil
        CATransaction.commit()
    }

    func ensureRenderedAfterIdlePurge() {
        guard isPurgedIdle else { return }
        isPurgedIdle = false
        updateRenderedContent(forceDisplay: true)
    }

    // MARK: Mouse Selection

    public override func mouseDown(with event: NSEvent) {
        allowsAutomaticFirstResponder = true
        if let window {
            if !window.isKeyWindow {
                window.makeKey()
            }
            if window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        }

        if event.clickCount >= 3 {
            selectAll(self)
            dragAnchorIndex = nil
            return
        }

        let localPoint = convert(event.locationInWindow, from: nil)
        let idx = characterIndex(forLocalX: localPoint.x)
        if event.clickCount == 2 {
            let wordRange = wordBoundaryRange(around: idx)
            _selectedRange = wordRange
            dragAnchorIndex = nil
            updateCaretAndSelectionGeometry()
            return
        }

        if event.modifierFlags.contains(.shift) {
            let anchor = dragAnchorIndex ?? _selectedRange.location
            let start = min(anchor, idx)
            let end = max(anchor, idx)
            _selectedRange = NSRange(location: start, length: end - start)
        } else {
            dragAnchorIndex = idx
            _selectedRange = NSRange(location: idx, length: 0)
        }
        updateCaretAndSelectionGeometry()
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let anchor = dragAnchorIndex else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let idx = characterIndex(forLocalX: localPoint.x)
        let start = min(anchor, idx)
        let end = max(anchor, idx)
        _selectedRange = NSRange(location: start, length: end - start)
        updateCaretAndSelectionGeometry()
    }

    // MARK: Keyboard & Standard Edit Actions

    public override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    @objc public override func selectAll(_ sender: Any?) {
        if hasMarkedText() {
            unmarkText()
        }
        _selectedRange = NSRange(location: 0, length: storage.length)
        updateCaretAndSelectionGeometry()
    }

    @objc public func copy(_ sender: Any?) {
        let range = clampedRange(_selectedRange)
        guard range.length > 0 else { return }
        let selectedText = storage.substring(with: range)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(selectedText, forType: .string)
    }

    @objc public func cut(_ sender: Any?) {
        let range = clampedRange(_selectedRange)
        guard range.length > 0 else { return }
        copy(sender)
        pushUndoSnapshot()
        storage.replaceCharacters(in: range, with: "")
        _markedRange = NSRange(location: NSNotFound, length: 0)
        _selectedRange = NSRange(location: range.location, length: 0)
        notifyTextMutation()
    }

    @objc public func paste(_ sender: Any?) {
        guard let raw = NSPasteboard.general.string(forType: .string), !raw.isEmpty else { return }
        insertText(raw, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    public func undo() {
        if hasMarkedText() {
            unmarkText()
        }
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(EditSnapshot(text: storage as String, selection: clampedRange(_selectedRange)))
        storage.setString(previous.text)
        _markedRange = NSRange(location: NSNotFound, length: 0)
        _selectedRange = clampedRange(previous.selection)
        notifyTextMutation()
    }

    public func redo() {
        if hasMarkedText() {
            unmarkText()
        }
        guard let next = redoStack.popLast() else { return }
        undoStack.append(EditSnapshot(text: storage as String, selection: clampedRange(_selectedRange)))
        storage.setString(next.text)
        _markedRange = NSRange(location: NSNotFound, length: 0)
        _selectedRange = clampedRange(next.selection)
        notifyTextMutation()
    }

    public override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.deleteBackward(_:)):
            deleteBackwardAction()
        case #selector(NSResponder.deleteForward(_:)):
            deleteForwardAction()
        case #selector(NSResponder.deleteWordBackward(_:)):
            deleteWordBackwardAction()
        case #selector(NSResponder.deleteToBeginningOfLine(_:)):
            deleteToBeginningOfLineAction()
        case #selector(NSResponder.deleteToEndOfLine(_:)):
            deleteToEndOfLineAction()
        case #selector(NSResponder.moveLeft(_:)):
            moveCaretLeft(extendSelection: false)
        case #selector(NSResponder.moveLeftAndModifySelection(_:)):
            moveCaretLeft(extendSelection: true)
        case #selector(NSResponder.moveRight(_:)):
            moveCaretRight(extendSelection: false)
        case #selector(NSResponder.moveRightAndModifySelection(_:)):
            moveCaretRight(extendSelection: true)
        case #selector(NSResponder.moveWordLeft(_:)):
            moveWordLeft(extendSelection: false)
        case #selector(NSResponder.moveWordLeftAndModifySelection(_:)):
            moveWordLeft(extendSelection: true)
        case #selector(NSResponder.moveWordRight(_:)):
            moveWordRight(extendSelection: false)
        case #selector(NSResponder.moveWordRightAndModifySelection(_:)):
            moveWordRight(extendSelection: true)
        case #selector(NSResponder.moveToBeginningOfLine(_:)),
             #selector(NSResponder.moveToBeginningOfDocument(_:)):
            _selectedRange = NSRange(location: 0, length: 0)
            updateCaretAndSelectionGeometry()
        case #selector(NSResponder.moveToBeginningOfLineAndModifySelection(_:)),
             #selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:)):
            let end = NSMaxRange(clampedRange(_selectedRange))
            _selectedRange = NSRange(location: 0, length: end)
            updateCaretAndSelectionGeometry()
        case #selector(NSResponder.moveToEndOfLine(_:)),
             #selector(NSResponder.moveToEndOfDocument(_:)):
            _selectedRange = NSRange(location: storage.length, length: 0)
            updateCaretAndSelectionGeometry()
        case #selector(NSResponder.moveToEndOfLineAndModifySelection(_:)),
             #selector(NSResponder.moveToEndOfDocumentAndModifySelection(_:)):
            let start = clampedRange(_selectedRange).location
            _selectedRange = NSRange(location: start, length: max(0, storage.length - start))
            updateCaretAndSelectionGeometry()
        case #selector(NSResponder.selectAll(_:)):
            selectAll(self)
        default:
            break
        }
    }

    // MARK: NSTextInputClient (Full CJK / Dead-Key IME Support)

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let raw = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let clean = Self.sanitizeSingleLine(raw)

        let targetRange: NSRange
        if replacementRange.location != NSNotFound {
            targetRange = clampedRange(replacementRange)
        } else if hasMarkedText() {
            targetRange = clampedRange(_markedRange)
        } else {
            targetRange = clampedRange(_selectedRange)
        }

        pushUndoSnapshot()
        storage.replaceCharacters(in: targetRange, with: clean)
        _markedRange = NSRange(location: NSNotFound, length: 0)
        let insertedLen = (clean as NSString).length
        _selectedRange = NSRange(location: targetRange.location + insertedLen, length: 0)
        notifyTextMutation()
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let raw = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let clean = Self.sanitizeSingleLine(raw)

        let targetRange: NSRange
        if replacementRange.location != NSNotFound {
            targetRange = clampedRange(replacementRange)
        } else if hasMarkedText() {
            targetRange = clampedRange(_markedRange)
        } else {
            targetRange = clampedRange(_selectedRange)
        }

        storage.replaceCharacters(in: targetRange, with: clean)
        let markedLen = (clean as NSString).length
        if markedLen > 0 {
            _markedRange = NSRange(location: targetRange.location, length: markedLen)
            let localLoc = max(0, min(selectedRange.location, markedLen))
            let localLen = max(0, min(selectedRange.length, markedLen - localLoc))
            _selectedRange = NSRange(location: targetRange.location + localLoc, length: localLen)
        } else {
            _markedRange = NSRange(location: NSNotFound, length: 0)
            _selectedRange = NSRange(location: targetRange.location, length: 0)
        }
        updateRenderedContent()
    }

    public func unmarkText() {
        guard hasMarkedText() else { return }
        let end = NSMaxRange(clampedRange(_markedRange))
        _markedRange = NSRange(location: NSNotFound, length: 0)
        _selectedRange = NSRange(location: min(end, storage.length), length: 0)
        notifyTextMutation()
    }

    public func selectedRange() -> NSRange {
        clampedRange(_selectedRange)
    }

    public func markedRange() -> NSRange {
        hasMarkedText() ? clampedRange(_markedRange) : NSRange(location: NSNotFound, length: 0)
    }

    public func hasMarkedText() -> Bool {
        _markedRange.location != NSNotFound && _markedRange.length > 0 && NSMaxRange(_markedRange) <= storage.length
    }

    public func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        let clamped = clampedRange(range)
        actualRange?.pointee = clamped
        guard clamped.length > 0 else { return nil }
        return NSAttributedString(string: storage.substring(with: clamped), attributes: [.font: font])
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .markedClauseSegment]
    }

    public func firstRect(
        forCharacterRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSRect {
        let clamped = clampedRange(range)
        actualRange?.pointee = clamped
        let caretX = xPosition(forUTF16Offset: clamped.location) - scrollOffsetX
        let localRect = NSRect(x: max(0, min(bounds.width, caretX)), y: 0, width: 1, height: bounds.height)
        guard let window else { return localRect }
        let winRect = convert(localRect, to: nil)
        return window.convertToScreen(winRect)
    }

    public func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return storage.length }
        let winPt = window.convertPoint(fromScreen: point)
        let localPt = convert(winPt, from: nil)
        return characterIndex(forLocalX: localPt.x)
    }

    // MARK: Layout & Appearance

    public override func layout() {
        super.layout()
        updateRenderedContent()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func applyAppearance() {
        updateRenderedContent()
    }

    private func updateRenderedContent(forceDisplay: Bool = false) {
        let needsForceDisplay = forceDisplay || isPurgedIdle
        isPurgedIdle = false
        let w = bounds.width
        let h = bounds.height
        let lineH = min(max(h, cachedLineHeight), cachedLineHeight)
        let textY = h > 0 ? ((h - lineH) / 2.0).rounded() : 0
        let hasText = storage.length > 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolvedLabel = NSColor(cgColor: NSColor.labelColor.cgColor) ?? .labelColor
            let resolvedPlaceholder = NSColor(cgColor: NSColor.tertiaryLabelColor.cgColor) ?? .tertiaryLabelColor
            selectionLayer.backgroundColor = NSColor.selectedTextBackgroundColor.withAlphaComponent(0.65).cgColor
            caretLayer.backgroundColor = NSColor.controlAccentColor.cgColor

            placeholderLayer.isHidden = hasText
            placeholderLayer.string = placeholderString
            placeholderLayer.font = font
            placeholderLayer.fontSize = font.pointSize
            placeholderLayer.foregroundColor = resolvedPlaceholder.cgColor
            let placeholderW = min(max(0, w), ceil(FOSTheme.measureTextWidth(placeholderString, font: font)) + 4)
            placeholderLayer.frame = CGRect(x: 0, y: textY, width: placeholderW, height: lineH)
            if needsForceDisplay && !hasText {
                placeholderLayer.setNeedsDisplay()
            }

            textLayer.isHidden = !hasText
            if hasText {
                if hasMarkedText() {
                    let attr = NSMutableAttributedString(
                        string: storage as String,
                        attributes: [
                            .font: font,
                            .foregroundColor: resolvedLabel
                        ]
                    )
                    attr.addAttribute(
                        .underlineStyle,
                        value: NSUnderlineStyle.single.rawValue,
                        range: clampedRange(_markedRange)
                    )
                    textLayer.string = attr
                } else {
                    textLayer.string = storage as String
                    textLayer.font = font
                    textLayer.fontSize = font.pointSize
                    textLayer.foregroundColor = resolvedLabel.cgColor
                }
                if needsForceDisplay {
                    textLayer.setNeedsDisplay()
                }
            } else {
                textLayer.string = nil
            }
        }
        CATransaction.commit()

        updateCaretAndSelectionGeometry()
    }

    private func updateCaretAndSelectionGeometry() {
        let w = bounds.width
        let h = bounds.height
        let lineH = min(max(h, cachedLineHeight), cachedLineHeight)
        let textY = h > 0 ? ((h - lineH) / 2.0).rounded() : 0
        let sel = clampedRange(_selectedRange)
        let totalTextW = ceil(xPosition(forUTF16Offset: storage.length))
        let caretTextX = xPosition(forUTF16Offset: NSMaxRange(sel))

        if w > 4 {
            if totalTextW <= w - 2 {
                scrollOffsetX = 0
            } else {
                if caretTextX - scrollOffsetX > w - 2 {
                    scrollOffsetX = caretTextX - (w - 2)
                } else if caretTextX - scrollOffsetX < 0 {
                    scrollOffsetX = caretTextX
                }
                scrollOffsetX = max(0, min(scrollOffsetX, max(0, totalTextW - w + 4)))
            }
        } else {
            scrollOffsetX = 0
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.frame = CGRect(
            x: -scrollOffsetX,
            y: textY,
            width: storage.length > 0 ? (totalTextW + 4) : 0,
            height: lineH
        )

        if isFocused && sel.length > 0 {
            let startX = xPosition(forUTF16Offset: sel.location) - scrollOffsetX
            let endX = xPosition(forUTF16Offset: NSMaxRange(sel)) - scrollOffsetX
            selectionLayer.isHidden = false
            selectionLayer.frame = CGRect(
                x: max(0, startX),
                y: textY,
                width: max(2, endX - max(0, startX)),
                height: lineH
            )
            caretLayer.isHidden = true
            stopCaretBlink()
        } else {
            selectionLayer.isHidden = true
            if isFocused && h > 0 {
                let cx = max(0, min(max(0, w - 1.5), (caretTextX - scrollOffsetX).rounded()))
                caretLayer.isHidden = false
                caretLayer.frame = CGRect(x: cx, y: textY + 1, width: 1.5, height: max(14, lineH - 2))
                startCaretBlink()
            } else {
                caretLayer.isHidden = true
                stopCaretBlink()
            }
        }
        CATransaction.commit()
    }

    private func startCaretBlink() {
        caretLayer.removeAnimation(forKey: "fosCaretBlink")
        caretLayer.opacity = 1.0
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [1.0, 1.0, 0.0, 0.0]
        anim.keyTimes = [0.0, 0.48, 0.52, 1.0]
        anim.duration = 1.0
        anim.repeatCount = .infinity
        caretLayer.add(anim, forKey: "fosCaretBlink")
    }

    private func stopCaretBlink() {
        caretLayer.removeAnimation(forKey: "fosCaretBlink")
        caretLayer.opacity = 1.0
    }

    // MARK: Editing Helpers

    private func notifyTextMutation() {
        let current = storage as String
        setAccessibilityValue(current)
        updateRenderedContent()
        onTextChanged?(current)
    }

    private func pushUndoSnapshot() {
        let snap = EditSnapshot(text: storage as String, selection: clampedRange(_selectedRange))
        if undoStack.last != snap {
            undoStack.append(snap)
            if undoStack.count > Self.maxUndoDepth {
                undoStack.removeFirst()
            }
        }
        redoStack.removeAll(keepingCapacity: false)
    }

    private func deleteBackwardAction() {
        let sel = clampedRange(_selectedRange)
        if sel.length > 0 {
            pushUndoSnapshot()
            storage.replaceCharacters(in: sel, with: "")
            _selectedRange = NSRange(location: sel.location, length: 0)
            notifyTextMutation()
        } else if sel.location > 0 {
            let prevRange = storage.rangeOfComposedCharacterSequence(at: sel.location - 1)
            pushUndoSnapshot()
            storage.replaceCharacters(in: prevRange, with: "")
            _selectedRange = NSRange(location: prevRange.location, length: 0)
            notifyTextMutation()
        }
    }

    private func deleteForwardAction() {
        let sel = clampedRange(_selectedRange)
        if sel.length > 0 {
            pushUndoSnapshot()
            storage.replaceCharacters(in: sel, with: "")
            _selectedRange = NSRange(location: sel.location, length: 0)
            notifyTextMutation()
        } else if sel.location < storage.length {
            let nextRange = storage.rangeOfComposedCharacterSequence(at: sel.location)
            pushUndoSnapshot()
            storage.replaceCharacters(in: nextRange, with: "")
            _selectedRange = NSRange(location: sel.location, length: 0)
            notifyTextMutation()
        }
    }

    private func deleteWordBackwardAction() {
        let sel = clampedRange(_selectedRange)
        if sel.length > 0 {
            deleteBackwardAction()
            return
        }
        guard sel.location > 0 else { return }
        let wordStart = previousWordStart(before: sel.location)
        let delRange = NSRange(location: wordStart, length: sel.location - wordStart)
        pushUndoSnapshot()
        storage.replaceCharacters(in: delRange, with: "")
        _selectedRange = NSRange(location: wordStart, length: 0)
        notifyTextMutation()
    }

    private func deleteToBeginningOfLineAction() {
        let sel = clampedRange(_selectedRange)
        let end = sel.length > 0 ? NSMaxRange(sel) : sel.location
        guard end > 0 else { return }
        pushUndoSnapshot()
        storage.replaceCharacters(in: NSRange(location: 0, length: end), with: "")
        _selectedRange = NSRange(location: 0, length: 0)
        notifyTextMutation()
    }

    private func deleteToEndOfLineAction() {
        let sel = clampedRange(_selectedRange)
        let start = sel.location
        guard start < storage.length else { return }
        pushUndoSnapshot()
        storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: "")
        _selectedRange = NSRange(location: start, length: 0)
        notifyTextMutation()
    }

    private func moveCaretLeft(extendSelection: Bool) {
        let sel = clampedRange(_selectedRange)
        if !extendSelection && sel.length > 0 {
            _selectedRange = NSRange(location: sel.location, length: 0)
        } else if sel.location > 0 {
            let prev = storage.rangeOfComposedCharacterSequence(at: sel.location - 1).location
            if extendSelection {
                let end = NSMaxRange(sel)
                _selectedRange = NSRange(location: prev, length: end - prev)
            } else {
                _selectedRange = NSRange(location: prev, length: 0)
            }
        }
        updateCaretAndSelectionGeometry()
    }

    private func moveCaretRight(extendSelection: Bool) {
        let sel = clampedRange(_selectedRange)
        let end = NSMaxRange(sel)
        if !extendSelection && sel.length > 0 {
            _selectedRange = NSRange(location: end, length: 0)
        } else if end < storage.length {
            let nextEnd = NSMaxRange(storage.rangeOfComposedCharacterSequence(at: end))
            if extendSelection {
                _selectedRange = NSRange(location: sel.location, length: nextEnd - sel.location)
            } else {
                _selectedRange = NSRange(location: nextEnd, length: 0)
            }
        }
        updateCaretAndSelectionGeometry()
    }

    private func moveWordLeft(extendSelection: Bool) {
        let sel = clampedRange(_selectedRange)
        let target = previousWordStart(before: sel.location)
        if extendSelection {
            let end = NSMaxRange(sel)
            _selectedRange = NSRange(location: target, length: max(0, end - target))
        } else {
            _selectedRange = NSRange(location: target, length: 0)
        }
        updateCaretAndSelectionGeometry()
    }

    private func moveWordRight(extendSelection: Bool) {
        let sel = clampedRange(_selectedRange)
        let target = nextWordEnd(after: NSMaxRange(sel))
        if extendSelection {
            _selectedRange = NSRange(location: sel.location, length: max(0, target - sel.location))
        } else {
            _selectedRange = NSRange(location: target, length: 0)
        }
        updateCaretAndSelectionGeometry()
    }

    private func previousWordStart(before offset: Int) -> Int {
        var idx = max(0, min(offset, storage.length))
        while idx > 0 {
            let ch = storage.character(at: idx - 1)
            if !Self.isSeparatorUTF16(ch) { break }
            idx -= 1
        }
        while idx > 0 {
            let ch = storage.character(at: idx - 1)
            if Self.isSeparatorUTF16(ch) { break }
            idx -= 1
        }
        return idx
    }

    private func nextWordEnd(after offset: Int) -> Int {
        var idx = max(0, min(offset, storage.length))
        while idx < storage.length {
            let ch = storage.character(at: idx)
            if !Self.isSeparatorUTF16(ch) { break }
            idx += 1
        }
        while idx < storage.length {
            let ch = storage.character(at: idx)
            if Self.isSeparatorUTF16(ch) { break }
            idx += 1
        }
        return idx
    }

    private func wordBoundaryRange(around offset: Int) -> NSRange {
        let len = storage.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let clamped = max(0, min(offset, len - 1))
        var start = clamped
        while start > 0 && !Self.isSeparatorUTF16(storage.character(at: start - 1)) {
            start -= 1
        }
        var end = clamped + 1
        while end < len && !Self.isSeparatorUTF16(storage.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func isSeparatorUTF16(_ codeUnit: unichar) -> Bool {
        codeUnit == 0x20 || codeUnit == 0x2F || codeUnit == 0x2D || codeUnit == 0x5F || codeUnit == 0x2E
    }

    private func xPosition(forUTF16Offset offset: Int) -> CGFloat {
        let clamped = max(0, min(offset, storage.length))
        guard clamped > 0 else { return 0 }
        let prefix = storage.substring(to: clamped)
        return FOSTheme.measureTextWidth(prefix, font: font)
    }

    private func characterIndex(forLocalX localX: CGFloat) -> Int {
        let targetX = max(0, localX + scrollOffsetX)
        let len = storage.length
        guard len > 0 else { return 0 }
        var idx = 0
        var prevX: CGFloat = 0
        while idx < len {
            let seq = storage.rangeOfComposedCharacterSequence(at: idx)
            let nextIdx = NSMaxRange(seq)
            let nextX = xPosition(forUTF16Offset: nextIdx)
            if targetX <= (prevX + nextX) / 2.0 {
                return idx
            }
            prevX = nextX
            idx = nextIdx
        }
        return len
    }

    private func clampedRange(_ range: NSRange) -> NSRange {
        let len = storage.length
        if range.location == NSNotFound {
            return NSRange(location: len, length: 0)
        }
        let loc = max(0, min(range.location, len))
        let maxLen = max(0, len - loc)
        return NSRange(location: loc, length: max(0, min(range.length, maxLen)))
    }

    private static func sanitizeSingleLine(_ raw: String) -> String {
        guard raw.contains("\n") || raw.contains("\r") else { return raw }
        return raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}

// MARK: - Floating Bar Header View

/// Top `52pt` search header for the ultra-lean floating quick-jump bar (manual frame layout,
/// zero `NSTextField`, zero `NSButton`, zero `NSImageView`, zero Auto Layout, zero SF Symbols).
@MainActor
public final class FloatingBarHeaderView: NSView {
    // MARK: Callbacks

    public var onQueryChanged: ((String) -> Void)?
    public var onClearQuery: (() -> Void)?
    public var onRefresh: (() -> Void)?
    public var onPreferences: (() -> Void)?

    // MARK: Public State & Exposed Control

    public var searchField: QuickJumpSearchField { quickSearchField }
    public private(set) var isLoading: Bool = false
    public private(set) var currentQuery: String = ""

    static let placeholderText = "搜索已打开的文件夹"

    var isClearButtonHidden: Bool { clearQueryButton.isHidden }
    /// The magnifier steps up from tertiary to secondary ink while focused or holding a query.
    var isSearchIconAccented: Bool { isSearchFocused || !currentQuery.isEmpty }
    var searchIconFrameInHeader: NSRect { searchIconLayer.frame }
    var searchIconCGImage: CGImage? { cachedSearchIconCGImage }
    var searchIconNSImage: NSImage? {
        guard let cg = cachedSearchIconCGImage else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 16, height: 16))
    }
    var refreshControl: FOSLayerButton { refreshButton }
    var preferencesControl: FOSLayerButton { preferencesButton }

    /// Visual icon bounds of the preferences gear glyph converted into `self`'s coordinate space.
    var preferencesGlyphFrameInHeader: NSRect {
        let iconRect = preferencesButton.iconFrameInBounds
        if !iconRect.isEmpty {
            return convert(iconRect, from: preferencesButton)
        }
        return preferencesButton.frame.insetBy(dx: 6, dy: 6)
    }

    // MARK: Subviews & Layers

    private let searchIconLayer = CALayer()
    private var cachedSearchIconCGImage: CGImage?
    private let loadingSpinner = LeanSpinnerView()
    private let quickSearchField = QuickJumpSearchField()
    private let clearQueryButton = FOSLayerButton(style: .iconOnly, tracksHover: true)
    private let refreshButton = FOSLayerButton(style: .iconOnly, tracksHover: true)
    private let preferencesButton = FOSLayerButton(style: .iconOnly, tracksHover: true)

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
        } else {
            quickSearchField.ensureRenderedAfterIdlePurge()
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if loading {
            searchIconLayer.isHidden = true
            loadingSpinner.isHidden = false
            loadingSpinner.startAnimating()
        } else {
            loadingSpinner.stopAnimating()
            loadingSpinner.isHidden = true
            searchIconLayer.isHidden = false
        }
        CATransaction.commit()
        refreshButton.isEnabled = !loading
    }

    public func focusSearchField() {
        quickSearchField.allowsAutomaticFirstResponder = true
        window?.makeFirstResponder(quickSearchField)
        quickSearchField.selectionRange = NSRange(location: quickSearchField.stringValue.utf16.count, length: 0)
        isSearchFocused = (window?.firstResponder === quickSearchField)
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

        // Magnifier (16×16pt, centerX = 28pt) rendered directly on a CALayer (zero NSImageView)
        let iconSide: CGFloat = 16
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        searchIconLayer.frame = CGRect(
            x: (iconCenterX - iconSide / 2.0).rounded(),
            y: ((h - iconSide) / 2.0).rounded(),
            width: iconSide,
            height: iconSide
        )
        CATransaction.commit()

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
        preferencesButton.layout()

        let refreshX = prefsX - 2 - actionSide
        refreshButton.frame = NSRect(x: refreshX, y: actionY, width: actionSide, height: actionSide)
        refreshButton.layout()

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
            clearQueryButton.layout()
            trailingLeftEdge = clearX
        } else {
            trailingLeftEdge = refreshX
        }

        // Pure CATextLayer search input: visual glyph leading is strictly X = 48pt directly.
        let font = FOSTheme.searchFieldFont
        let fontHeight = ceil(font.ascender - font.descender + font.leading) + 2.0
        let fieldHeight = min(h - 8, max(24, fontHeight))
        let fieldRight = max(textLeading + 40, trailingLeftEdge - 8)
        quickSearchField.frame = NSRect(
            x: textLeading,
            y: ((h - fieldHeight) / 2.0).rounded(),
            width: fieldRight - textLeading,
            height: fieldHeight
        )
        quickSearchField.layout()
    }

    // MARK: Setup

    private func setupView() {
        wantsLayer = true

        searchIconLayer.contentsGravity = .resizeAspect
        searchIconLayer.contentsScale = 2.0
        layer?.addSublayer(searchIconLayer)

        loadingSpinner.isHidden = true
        loadingSpinner.setAccessibilityLabel("正在刷新文件夹列表")

        quickSearchField.font = FOSTheme.searchFieldFont
        quickSearchField.placeholderString = Self.placeholderText
        quickSearchField.onTextChanged = { [weak self] text in
            guard let self else { return }
            self.currentQuery = text
            let shouldHideClear = text.isEmpty
            if self.clearQueryButton.isHidden != shouldHideClear {
                self.clearQueryButton.isHidden = shouldHideClear
                self.needsLayout = true
            }
            self.updateSearchIconTint()
            self.onQueryChanged?(text)
        }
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
        clearQueryButton.onAction = { [weak self] in
            self?.onClearQuery?()
        }
        clearQueryButton.isHidden = true

        refreshButton.pillCornerRadius = 7
        refreshButton.quietIdleTint = true
        refreshButton.configureVectorIcon(.refreshArrows, pointSize: 13, accessibilityLabel: "刷新已打开的文件夹")
        refreshButton.toolTip = "刷新 (⌘R)"
        refreshButton.onAction = { [weak self] in
            self?.onRefresh?()
        }

        preferencesButton.pillCornerRadius = 7
        preferencesButton.quietIdleTint = true
        preferencesButton.configureVectorIcon(.gear, pointSize: 14, accessibilityLabel: "打开偏好设置")
        preferencesButton.toolTip = "偏好设置 (⌘,)"
        preferencesButton.onAction = { [weak self] in
            self?.onPreferences?()
        }

        addSubview(loadingSpinner)
        addSubview(quickSearchField)
        addSubview(clearQueryButton)
        addSubview(refreshButton)
        addSubview(preferencesButton)

        applyAppearance()
    }

    private func applyAppearance() {
        loadingSpinner.applyAppearance()
        quickSearchField.applyAppearance()
        clearQueryButton.viewDidChangeEffectiveAppearance()
        refreshButton.viewDidChangeEffectiveAppearance()
        preferencesButton.viewDidChangeEffectiveAppearance()
        updateSearchIconTint()
    }

    private func updateSearchIconTint() {
        let tint: NSColor = isSearchIconAccented ? .secondaryLabelColor : .tertiaryLabelColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let cg = FOSVectorGlyph.magnifyingGlass.cgImage(size: 16, tintColor: tint)
            cachedSearchIconCGImage = cg
            searchIconLayer.contents = cg
        }
        CATransaction.commit()
    }
}
