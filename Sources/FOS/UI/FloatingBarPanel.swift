import AppKit
import Carbon.HIToolbox
import Foundation

// MARK: - Transparent Field Editor

/// Dedicated field editor for `QuickJumpSearchField` that guarantees a 100% transparent background
/// in both Light Mode and Dark Mode (eliminating AppKit's opaque dark rect behind typed search text).
@MainActor
final class TransparentFieldEditor: NSTextView {
    override var drawsBackground: Bool {
        get { false }
        set { super.drawsBackground = false }
    }

    override var backgroundColor: NSColor {
        get { .clear }
        set { super.backgroundColor = .clear }
    }

    override func drawBackground(in rect: NSRect) {
        // Intentionally no-op so AppKit never paints an opaque box behind search glyphs.
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        clearEnclosingClipViews()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clearEnclosingClipViews()
    }

    override func layout() {
        super.layout()
        clearEnclosingClipViews()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configureTransparency()
        clearEnclosingClipViews()
    }

    func configureTransparency() {
        isFieldEditor = true
        super.drawsBackground = false
        super.backgroundColor = .clear
        insertionPointColor = .controlAccentColor
        if wantsLayer {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    func clearEnclosingClipViews() {
        var ancestor = superview
        var depth = 0
        while let current = ancestor, depth < 4 {
            if let clipView = current as? NSClipView {
                if clipView.drawsBackground {
                    clipView.drawsBackground = false
                }
                if clipView.backgroundColor != .clear {
                    clipView.backgroundColor = .clear
                }
                if clipView.wantsLayer {
                    clipView.layer?.backgroundColor = NSColor.clear.cgColor
                }
            } else if let scrollView = current as? NSScrollView {
                if scrollView.drawsBackground {
                    scrollView.drawsBackground = false
                }
                if scrollView.backgroundColor != .clear {
                    scrollView.backgroundColor = .clear
                }
            }
            if current is QuickJumpSearchField {
                break
            }
            ancestor = current.superview
            depth += 1
        }
    }
}

// MARK: - Floating Bar Panel

/// Borderless, non-activating floating `NSPanel` anchored below active Open/Save dialogs.
///
/// Configured at `preferredWindowLevel` (`modalPanel + 1`, level 9) — the lowest level that stays
/// cleanly above both normal (`0`) and modal (`8`) `NSOpenPanel`/`NSSavePanel` dialogs without
/// floating over the Dock (`20`), Menu Bar (`24`), Control Center / Status Bar (`25`), or system
/// pop-up menus (`101`). Never steals focus unless the user interacts with the search field or
/// invokes the activation hotkey.
@MainActor
public final class FloatingBarPanel: NSPanel {
    /// Lowest window level that stays cleanly above both normal (`0`) and modal (`8`)
    /// `NSOpenPanel`/`NSSavePanel` panels while remaining below the Dock, Menu Bar,
    /// Control Center, and system pop-up menus.
    public static let preferredWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)

    /// Intercepts `keyDown` events before dispatch (returning `true` marks the event handled).
    public var onKeyDown: ((NSEvent) -> Bool)?

    private var searchFieldEditor: TransparentFieldEditor?

    public init(contentRect: CGRect = CGRect(x: 0, y: 0, width: 600, height: 280)) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        identifier = FOSWindowIdentifiers.floatingBarPanel
        isFloatingPanel = true
        level = Self.preferredWindowLevel
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        worksWhenModal = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        autorecalculatesKeyViewLoop = false
        initialFirstResponder = nil
    }

    public override var canBecomeKey: Bool {
        true
    }

    public override var canBecomeMain: Bool {
        false
    }

    public override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        if object is QuickJumpSearchField {
            if searchFieldEditor == nil {
                guard createFlag else { return nil }
                let editor = TransparentFieldEditor(frame: .zero)
                editor.configureTransparency()
                searchFieldEditor = editor
            }
            searchFieldEditor?.configureTransparency()
            return searchFieldEditor
        }
        return super.fieldEditor(createFlag, for: object)
    }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            armSearchFieldForMouseDown(atWindowLocation: event.locationInWindow)
        }
        if event.type == .keyDown {
            if shouldInterceptNavigationKey(event), onKeyDown?(event) == true {
                return
            }
            if handleStandardTextEditShortcut(event) {
                return
            }
        }
        super.sendEvent(event)
    }

    /// Arms `QuickJumpSearchField.allowsAutomaticFirstResponder` when a left-mouse-down targets
    /// the search field so AppKit's `NSPanel.sendEvent` (`becomesKeyOnlyIfNeeded` -> `makeKey`)
    /// focuses the field cleanly on the very first click while keeping passive `show()` lazy.
    @discardableResult
    func armSearchFieldForMouseDown(atWindowLocation locationInWindow: NSPoint) -> Bool {
        guard let contentView else { return false }
        let point = contentView.superview?.convert(locationInWindow, from: nil) ?? locationInWindow
        var node = contentView.hitTest(point)
        while let current = node {
            if let searchField = current as? QuickJumpSearchField {
                searchField.allowsAutomaticFirstResponder = true
                return true
            }
            node = current.superview
        }
        return false
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            if shouldInterceptNavigationKey(event), onKeyDown?(event) == true {
                return true
            }
            if handleStandardTextEditShortcut(event) {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Key Routing Helpers

    /// Respects active CJK / dead-key IME composition before intercepting non-Command navigation keys.
    func shouldInterceptNavigationKey(_ event: NSEvent) -> Bool {
        let isComposingIME = (firstResponder as? NSTextView)?.hasMarkedText() ?? false
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isCommandShortcut = flags.contains(.command)
        return !isComposingIME || isCommandShortcut
    }

    /// Handles standard text editing shortcuts (`⌘A/C/V/X/Z` and `⇧⌘Z`) when the search field editor
    /// is focused inside this non-activating panel (where `NSApp.mainMenu` may not intercept equivalents).
    private func handleStandardTextEditShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let textResponder = firstResponder as? NSText else {
            return false
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        let keyCode = Int(event.keyCode)

        if flags == .command {
            if key == "a" || keyCode == kVK_ANSI_A {
                if !NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self) {
                    textResponder.selectAll(self)
                }
                return true
            }
            if key == "c" || keyCode == kVK_ANSI_C {
                if !NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) {
                    textResponder.copy(self)
                }
                return true
            }
            if key == "v" || keyCode == kVK_ANSI_V {
                if !NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) {
                    textResponder.paste(self)
                }
                return true
            }
            if key == "x" || keyCode == kVK_ANSI_X {
                if !NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) {
                    textResponder.cut(self)
                }
                return true
            }
            if key == "z" || keyCode == kVK_ANSI_Z {
                if !NSApp.sendAction(Selector(("undo:")), to: nil, from: self) {
                    (textResponder as? NSTextView)?.undoManager?.undo()
                }
                return true
            }
        } else if flags == [.command, .shift] && (key == "z" || keyCode == kVK_ANSI_Z) {
            if !NSApp.sendAction(Selector(("redo:")), to: nil, from: self) {
                (textResponder as? NSTextView)?.undoManager?.redo()
            }
            return true
        }

        return false
    }
}
