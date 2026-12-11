import AppKit
import Carbon.HIToolbox
import Foundation

private final class HotKeyCallbackBox: @unchecked Sendable {
    weak var manager: GlobalHotkeyManager?

    init(manager: GlobalHotkeyManager) {
        self.manager = manager
    }
}

private struct SendableMonitorBox: @unchecked Sendable {
    let monitor: Any
}

/// Registers a native Carbon `EventHotKey` + AppKit local monitor for `ActivationHotkey`.
///
/// Using Carbon `RegisterEventHotKey` when an Open/Save dialog is active ensures:
/// - The shortcut reliably activates FOS even while keyboard focus is inside Powerbox XPC panels.
/// - The keystroke is cleanly consumed and never leaks into Save panel filename text fields.
/// - Unregistering when no dialog is active prevents conflicts with other apps and with
///   Preferences' `HotkeyRecorderButton`.
@MainActor
public final class GlobalHotkeyManager {
    private static let hotKeySignature: OSType = 0x464F5348 // "FOSH"
    private static let hotKeyIdentifier: UInt32 = 1

    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private nonisolated(unsafe) var hotKeyRef: EventHotKeyRef?
    private nonisolated(unsafe) var localMonitor: Any?
    private nonisolated(unsafe) var callbackBox: HotKeyCallbackBox?

    private var registeredHotkey: ActivationHotkey?
    private var onTrigger: (@MainActor () -> Void)?

    public init() {}

    deinit {
        callbackBox?.manager = nil

        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let localMonitor {
            let boxed = SendableMonitorBox(monitor: localMonitor)
            self.localMonitor = nil
            if Thread.isMainThread {
                NSEvent.removeMonitor(boxed.monitor)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(boxed.monitor)
                }
            }
        }
        callbackBox = nil
    }

    /// Whether a Carbon global hotkey is currently registered with the OS.
    public var isGlobalHotKeyRegistered: Bool {
        hotKeyRef != nil
    }

    /// Registers (or updates) the activation hotkey. Pass `nil` or disabled hotkey to unregister.
    public func register(hotkey: ActivationHotkey?, onTrigger: @escaping @MainActor () -> Void) {
        unregister()

        guard let hotkey, hotkey.isEnabled else { return }

        self.onTrigger = onTrigger
        self.registeredHotkey = hotkey

        installCarbonHotKey(hotkey)
        installLocalMonitor(hotkey)
    }

    /// Unregisters both the Carbon global hotkey and local monitor.
    public func unregister() {
        callbackBox?.manager = nil

        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        callbackBox = nil
        registeredHotkey = nil
        onTrigger = nil
    }

    // MARK: - Carbon EventHotKey

    private func installCarbonHotKey(_ hotkey: ActivationHotkey) {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let box = HotKeyCallbackBox(manager: self)
        self.callbackBox = box

        let userData = Unmanaged.passUnretained(box).toOpaque()
        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            carbonHotKeyCallback,
            1,
            &eventType,
            userData,
            &handlerRef
        )

        guard installStatus == noErr, let handlerRef else {
            FOSLogger.app.warning("InstallEventHandler failed with OSStatus \(installStatus)")
            self.callbackBox = nil
            return
        }
        self.eventHandlerRef = handlerRef

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyIdentifier)
        let carbonModifiers = Self.carbonModifierFlags(from: hotkey.modifierFlags)

        var newHotKeyRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(hotkey.keyCode),
            carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newHotKeyRef
        )

        if registerStatus == noErr, let newHotKeyRef {
            self.hotKeyRef = newHotKeyRef
            FOSLogger.app.debug("Registered global hotkey \(hotkey.displayString)")
        } else {
            FOSLogger.app.warning("RegisterEventHotKey failed for \(hotkey.displayString) with OSStatus \(registerStatus)")
            RemoveEventHandler(handlerRef)
            self.eventHandlerRef = nil
            self.callbackBox = nil
        }
    }

    private func installLocalMonitor(_ hotkey: ActivationHotkey) {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Never intercept keystrokes while Preferences is focused (so HotkeyRecorderButton works).
            if NSApp.keyWindow?.identifier == FOSWindowIdentifiers.preferencesWindow {
                return event
            }
            let normalizedFlags = event.modifierFlags.intersection(ActivationHotkey.supportedModifierMask)
            if event.keyCode == hotkey.keyCode && normalizedFlags == hotkey.modifierFlags {
                self.handleHotKeyTriggered()
                return nil
            }
            return event
        }
    }

    fileprivate func handleHotKeyTriggered() {
        // Ignore if Preferences window is currently key (e.g. user is recording a new shortcut).
        if NSApp.keyWindow?.identifier == FOSWindowIdentifiers.preferencesWindow {
            return
        }
        onTrigger?()
    }

    /// Converts AppKit `NSEvent.ModifierFlags` to Carbon hotkey modifier bitmask.
    public static func carbonModifierFlags(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }
}

private func carbonHotKeyCallback(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userData else { return OSStatus(eventNotHandledErr) }
    let box = Unmanaged<HotKeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            box.manager?.handleHotKeyTriggered()
        }
    }
    return noErr
}
