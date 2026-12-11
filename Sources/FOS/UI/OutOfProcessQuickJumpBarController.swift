import AppKit
import Darwin
import Foundation

public extension Notification.Name {
    /// Posted on `NotificationCenter.default` whenever the out-of-process `FOS --helper-floating-bar`
    /// panel gains or loses key window focus (or exits) so `DialogMonitor` reacts in 0ms.
    static let fosExternalFloatingBarFocusDidChange = Notification.Name("net.lesir.fos.externalFloatingBarFocusDidChange")
}

/// Out-of-process `QuickJumpBarControlling` host that renders `FloatingBarPanel` (including macOS 26+
/// Liquid Glass `NSGlassEffectView`, real folder icons, and fuzzy highlighting) inside an ephemeral
/// `FOS --helper-floating-bar` subprocess.
///
/// Memory lifecycle:
/// - **Idle (no dialog)**: zero helper process running -> **0 B** floating-bar/Liquid-Glass/CoreUI/SwiftUI
///   overhead in the resident `FOS` daemon.
/// - **Active dialog**: helper renders the full native v3/v4 UI and exchanges sub-millisecond
///   newline-delimited JSON events over stdin/stdout pipes.
/// - **Dialog dismissed**: helper fades out cleanly and exits after ~2s of idle, returning 100% of
///   its CoreUI / Metal / SwiftUI / AttributeGraph / malloc pages to macOS.
@MainActor
public final class OutOfProcessQuickJumpBarController: QuickJumpBarControlling {
    public weak var delegate: (any QuickJumpBarDelegate)?

    public private(set) var isVisible: Bool = false
    public private(set) var currentQuery: String = ""
    public private(set) var isFloatingBarKeyWindow: Bool = false

    /// PID of the currently running `--helper-floating-bar` subprocess, or `nil` when idle.
    public var activeHelperPID: pid_t? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    private let settings: FOSSettings
    private let accessibilityTrustProvider: () -> Bool
    private let executableURLProvider: () -> URL?

    private var favoritePaths: Set<String> = []
    private var isLoading: Bool = false
    private var statusMessage: String?
    private var statusIsError: Bool = false

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var fallbackController: QuickJumpBarController?

    public init(
        settings: FOSSettings = .shared,
        accessibilityTrustProvider: @escaping () -> Bool = { AccessibilityHelper.isProcessTrusted },
        executableURLProvider: @escaping () -> URL? = FOSHelperExecutable.resolveExecutableURL
    ) {
        self.settings = settings
        self.accessibilityTrustProvider = accessibilityTrustProvider
        self.executableURLProvider = executableURLProvider
    }

    deinit {
        if let stdinPipe {
            try? stdinPipe.fileHandleForWriting.close()
        }
        if let process, process.isRunning {
            process.terminate()
        }
    }

    // MARK: - QuickJumpBarControlling

    public func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
        currentQuery = query
        isVisible = true

        guard let executableURL = executableURLProvider() else {
            let fallback = ensureFallbackController()
            fallback.updateFavoritePaths(favoritePaths)
            fallback.setLoading(isLoading)
            fallback.setStatusMessage(statusMessage, isError: statusIsError)
            fallback.show(attachedTo: dialog, entries: entries, query: query)
            return
        }

        if process == nil || process?.isRunning == false {
            spawnHelper(executableURL: executableURL)
        }

        sendCommand(.show(
            dialog: IPCDialogInfo(dialog),
            entries: entries.map(IPCScoredFolderEntry.init),
            query: query,
            favoritePaths: Array(favoritePaths),
            isLoading: isLoading,
            statusMessage: statusMessage,
            statusIsError: statusIsError,
            isAccessibilityTrusted: accessibilityTrustProvider(),
            layout: FloatingBarLayoutSnapshot(settings: settings)
        ))
    }

    public func updatePosition(for dialog: OpenSaveDialogInfo) {
        if let fallbackController {
            fallbackController.updatePosition(for: dialog)
            return
        }
        guard isVisible, process?.isRunning == true else { return }
        sendCommand(.updatePosition(
            dialog: IPCDialogInfo(dialog),
            layout: FloatingBarLayoutSnapshot(settings: settings)
        ))
    }

    public func updateEntries(_ entries: [ScoredFolderEntry]) {
        if let fallbackController {
            fallbackController.updateEntries(entries)
            return
        }
        guard isVisible, process?.isRunning == true else { return }
        sendCommand(.updateEntries(entries: entries.map(IPCScoredFolderEntry.init)))
    }

    public func updateFavoritePaths(_ favoritePaths: Set<String>) {
        self.favoritePaths = favoritePaths
        if let fallbackController {
            fallbackController.updateFavoritePaths(favoritePaths)
            return
        }
        guard process?.isRunning == true else { return }
        sendCommand(.updateFavoritePaths(favoritePaths: Array(favoritePaths)))
    }

    public func setLoading(_ isLoading: Bool) {
        self.isLoading = isLoading
        if let fallbackController {
            fallbackController.setLoading(isLoading)
            return
        }
        guard process?.isRunning == true else { return }
        sendCommand(.setLoading(isLoading: isLoading))
    }

    public func setStatusMessage(_ message: String?, isError: Bool) {
        self.statusMessage = message
        self.statusIsError = isError
        if let fallbackController {
            fallbackController.setStatusMessage(message, isError: isError)
            return
        }
        guard process?.isRunning == true else { return }
        sendCommand(.setStatusMessage(message: message, isError: isError))
    }

    public func focusSearchField() {
        if let fallbackController {
            fallbackController.focusSearchField()
            return
        }
        guard isVisible, process?.isRunning == true else { return }
        sendCommand(.focusSearchField)
    }

    public func hide() {
        isVisible = false
        updateKeyFocusState(false)
        if let fallbackController {
            fallbackController.hide()
            return
        }
        guard process?.isRunning == true else { return }
        sendCommand(.hide)
    }

    // MARK: - Focus & Lifecycle Coordination

    /// Instructs the floating-bar helper to relinquish WindowServer key focus and cooperatively
    /// yield activation back to `hostPID` before `DialogNavigator` sends `Cmd+Shift+G`.
    public func relinquishKeyFocus(yieldingToHostPID hostPID: pid_t?) {
        if let fallbackController, fallbackController.isPanelLoaded {
            _ = LiveHostAppActivator.relinquishFloatingBarKeyFocus(fallbackController.panel)
        }
        updateKeyFocusState(false)
        guard process?.isRunning == true else { return }
        sendCommand(.relinquishKeyFocus(yieldingToHostPID: hostPID))
    }

    /// Terminates any idle or active helper subprocess immediately (called on app quit or system sleep).
    public func terminateHelperImmediately() {
        isVisible = false
        updateKeyFocusState(false)
        fallbackController?.reclaimIdleResources()
        if process?.isRunning == true {
            sendCommand(.terminate)
        }
        cleanupProcess(terminate: true)
    }

    /// Reclaims helper subprocess immediately if currently hidden (called on system/screen sleep).
    public func reclaimIdleResources() {
        guard !isVisible else { return }
        terminateHelperImmediately()
    }

    // MARK: - Subprocess Lifecycle & IPC

    private func spawnHelper(executableURL: URL) {
        cleanupProcess(terminate: true)

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = [FOSHelperMode.floatingBar.rawValue]

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe

        let readFD = outPipe.fileHandleForReading.fileDescriptor
        let lineBuffer = JSONLineBuffer()

        proc.terminationHandler = { [weak self, weak proc] _ in
            Task { @MainActor [weak self, weak proc] in
                guard let self, let proc, self.process === proc else { return }
                self.cleanupProcess(terminate: false)
                self.updateKeyFocusState(false)
                if self.isVisible {
                    self.isVisible = false
                }
                FOSLogger.ui.debug("Out-of-process floating bar helper exited cleanly (pid=\(proc.processIdentifier))")
            }
        }

        do {
            try proc.run()
            FOSLogger.ui.info("Spawned out-of-process floating bar helper (pid=\(proc.processIdentifier))")
        } catch {
            FOSLogger.ui.error("Failed to spawn floating bar helper: \(error.localizedDescription)")
            cleanupProcess(terminate: false)
            return
        }

        let ioQueue = DispatchQueue(label: "net.lesir.fos.floatingbar.stdout.\(proc.processIdentifier)", qos: .userInteractive)
        ioQueue.async { [weak self, weak proc] in
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    for line in lineBuffer.append(Data(buf[0..<n])) {
                        guard let event = FOSJSONLineCodec.decodeLine(FloatingBarHelperEvent.self, from: line) else {
                            continue
                        }
                        Task { @MainActor [weak self, weak proc] in
                            guard let self, let proc, self.process === proc else { return }
                            self.handleEvent(event)
                        }
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private func handleEvent(_ event: FloatingBarHelperEvent) {
        switch event {
        case .ready:
            break

        case let .keyFocusChanged(isKey):
            updateKeyFocusState(isKey)

        case let .didChangeQuery(query):
            currentQuery = query
            delegate?.quickJumpBar(self, didChangeQuery: query)

        case let .didSelectEntry(entryDTO):
            delegate?.quickJumpBar(self, didSelectEntry: entryDTO.toDomain())

        case .didRequestDismiss:
            isVisible = false
            updateKeyFocusState(false)
            delegate?.quickJumpBarDidRequestDismiss(self)

        case .didRequestRefresh:
            delegate?.quickJumpBarDidRequestRefresh(self)

        case let .didToggleFavorite(path):
            delegate?.quickJumpBar(self, didToggleFavorite: URL(fileURLWithPath: path, isDirectory: true))

        case .didRequestPreferences:
            delegate?.quickJumpBarDidRequestPreferences(self)
        }
    }

    private func updateKeyFocusState(_ isKey: Bool) {
        guard isFloatingBarKeyWindow != isKey else { return }
        isFloatingBarKeyWindow = isKey
        NotificationCenter.default.post(name: .fosExternalFloatingBarFocusDidChange, object: self)
    }

    private func sendCommand(_ command: FloatingBarHostCommand) {
        guard let stdinPipe, let process, process.isRunning,
              let data = FOSJSONLineCodec.encodeLine(command) else {
            return
        }
        let fd = stdinPipe.fileHandleForWriting.fileDescriptor
        _ = POSIXPipeWriter.writeAll(data, to: fd)
    }

    private func cleanupProcess(terminate: Bool) {
        if let stdinPipe {
            try? stdinPipe.fileHandleForWriting.close()
        }
        if terminate, let process, process.isRunning {
            process.terminate()
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
    }

    private func ensureFallbackController() -> QuickJumpBarController {
        if let fallbackController {
            fallbackController.delegate = delegate
            return fallbackController
        }
        let controller = QuickJumpBarController(
            settings: settings,
            accessibilityTrustProvider: accessibilityTrustProvider
        )
        controller.delegate = delegate
        fallbackController = controller
        return controller
    }
}
