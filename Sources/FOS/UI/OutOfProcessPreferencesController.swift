import AppKit
import Darwin
import Foundation

/// Out-of-process `PreferencesControlling` host that spawns the single `FOS` executable in
/// `--helper-preferences` mode on demand and reclaims 100% of Preferences `NSWindow` / `NSToolbar` /
/// `CoreUI Image Data` (~26 MB) the instant the user closes the window.
///
/// Settings mutations performed inside the helper are flushed to shared `UserDefaults.standard`
/// (`net.lesir.fos`) and echoed back over stdout JSON so the main daemon updates live in < 2ms.
@MainActor
public final class OutOfProcessPreferencesController: PreferencesControlling {
    private let settings: FOSSettings
    private let notificationCenter: NotificationCenter
    private let executableURLProvider: () -> URL?

    public private(set) var isAccessibilityTrusted: Bool = AccessibilityHelper.isProcessTrusted
    public private(set) var providerStatuses: [ProviderStatusSummary] = []

    /// Active helper PID while Preferences is open, or `nil` when closed (0 B resident overhead).
    public var activeHelperPID: pid_t? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var fallbackController: PreferencesWindowController?

    public init(
        settings: FOSSettings = .shared,
        notificationCenter: NotificationCenter = .default,
        executableURLProvider: @escaping () -> URL? = FOSHelperExecutable.resolveExecutableURL
    ) {
        self.settings = settings
        self.notificationCenter = notificationCenter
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

    // MARK: - PreferencesControlling

    public func showPreferences() {
        if let process, process.isRunning {
            sendCommand(.show(
                isAccessibilityTrusted: isAccessibilityTrusted,
                providerStatuses: providerStatuses.map(IPCProviderStatus.init)
            ))
            if let app = NSRunningApplication(processIdentifier: process.processIdentifier), !app.isTerminated {
                app.activate()
            }
            return
        }

        guard let executableURL = executableURLProvider() else {
            let fallback = fallbackController ?? PreferencesWindowController(
                settings: settings,
                notificationCenter: notificationCenter
            )
            fallbackController = fallback
            fallback.updateAccessibilityStatus(isTrusted: isAccessibilityTrusted)
            fallback.updateProviderStatuses(providerStatuses)
            fallback.showPreferences()
            return
        }

        spawnHelper(executableURL: executableURL)
        sendCommand(.show(
            isAccessibilityTrusted: isAccessibilityTrusted,
            providerStatuses: providerStatuses.map(IPCProviderStatus.init)
        ))
    }

    public func closePreferences() {
        fallbackController?.closePreferences()
        fallbackController = nil

        guard let process else { return }
        if process.isRunning {
            sendCommand(.close)
        }
        cleanupProcess(terminate: true)
    }

    public func updateAccessibilityStatus(isTrusted: Bool) {
        isAccessibilityTrusted = isTrusted
        fallbackController?.updateAccessibilityStatus(isTrusted: isTrusted)
        if let process, process.isRunning {
            sendCommand(.updateAccessibilityStatus(isTrusted: isTrusted))
        }
    }

    public func updateProviderStatuses(_ statuses: [ProviderStatusSummary]) {
        providerStatuses = statuses
        fallbackController?.updateProviderStatuses(statuses)
        if let process, process.isRunning {
            sendCommand(.updateProviderStatuses(statuses: statuses.map(IPCProviderStatus.init)))
        }
    }

    // MARK: - Subprocess Lifecycle & IPC

    private func spawnHelper(executableURL: URL) {
        cleanupProcess(terminate: true)

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = [FOSHelperMode.preferences.rawValue]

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
                FOSLogger.ui.debug("Out-of-process Preferences helper exited cleanly (pid=\(proc.processIdentifier))")
            }
        }

        do {
            try proc.run()
            FOSLogger.ui.info("Spawned out-of-process Preferences helper (pid=\(proc.processIdentifier))")
        } catch {
            FOSLogger.ui.error("Failed to spawn Preferences helper: \(error.localizedDescription)")
            cleanupProcess(terminate: false)
            return
        }

        let ioQueue = DispatchQueue(label: "net.lesir.fos.prefs.stdout.\(proc.processIdentifier)", qos: .userInitiated)
        ioQueue.async { [weak self, weak proc] in
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    for line in lineBuffer.append(Data(buf[0..<n])) {
                        guard let event = FOSJSONLineCodec.decodeLine(PreferencesHelperEvent.self, from: line) else {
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

    private func handleEvent(_ event: PreferencesHelperEvent) {
        switch event {
        case .ready:
            break

        case let .settingsDidChange(rawKey):
            UserDefaults.standard.synchronize()
            var userInfo: [AnyHashable: Any] = [:]
            if let rawKey {
                userInfo[FOSSettings.changedKeyUserInfoKey] = rawKey
            }
            notificationCenter.post(name: .fosSettingsDidChange, object: settings, userInfo: userInfo)

        case .windowDidClose:
            cleanupProcess(terminate: false)
        }
    }

    private func sendCommand(_ command: PreferencesHostCommand) {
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
}
