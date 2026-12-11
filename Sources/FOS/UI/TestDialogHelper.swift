import AppKit
import Darwin
import Foundation

public extension Notification.Name {
    /// Posted immediately on `NotificationCenter.default` whenever FOS presents, focuses, moves,
    /// minimizes, hides, or dismisses a Test Open/Save panel so `DialogMonitor` reacts without
    /// waiting for any polling timer.
    static let fosTestDialogVisibilityDidChange = Notification.Name("net.lesir.fos.testDialogVisibilityDidChange")
}

/// Presents real, non-blocking macOS `NSOpenPanel` / `NSSavePanel` dialogs in a **short-lived
/// ephemeral helper subprocess** (`FOS --helper-open-dialog`, `--helper-save-dialog`, `--helper-pick-folder`)
/// so `FinderKit` / `ViewBridge` / `QuickLook` / `com.apple.appkit.xpc.openAndSavePanelService`
/// **NEVER** enter the resident `FOS` daemon's address space and are 100% reclaimed by macOS
/// the instant the user clicks Open/Save/Cancel.
///
/// Falls back transparently to in-process AppKit panels only when running inside `xctest` where
/// no standalone `FOS` binary is available.
@MainActor
public final class TestDialogHelper {
    public static let shared = TestDialogHelper()

    @MainActor
    private final class SubprocessHandle {
        let token = UUID()
        let mode: FOSHelperMode
        let process: Process
        let stdinPipe: Pipe
        let stdoutPipe: Pipe
        var onSingleURLComplete: ((URL?) -> Void)?
        var onMultiURLComplete: (([URL]) -> Void)?
        var completed: Bool = false

        init(
            mode: FOSHelperMode,
            process: Process,
            stdinPipe: Pipe,
            stdoutPipe: Pipe,
            onSingleURLComplete: ((URL?) -> Void)? = nil,
            onMultiURLComplete: (([URL]) -> Void)? = nil
        ) {
            self.mode = mode
            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.onSingleURLComplete = onSingleURLComplete
            self.onMultiURLComplete = onMultiURLComplete
        }

        func finishSingle(_ url: URL?) {
            guard !completed else { return }
            completed = true
            let callback = onSingleURLComplete
            onSingleURLComplete = nil
            callback?(url)
        }

        func finishMulti(_ urls: [URL]) {
            guard !completed else { return }
            completed = true
            let callback = onMultiURLComplete
            onMultiURLComplete = nil
            callback?(urls)
        }

        func terminateCleanly() {
            try? stdinPipe.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
            }
        }
    }

    private let executableURLProvider: () -> URL?
    private var openHandle: SubprocessHandle?
    private var saveHandle: SubprocessHandle?
    private var pickerHandle: SubprocessHandle?

    /// Latest live dialog frame reported over stdout by an active out-of-process Test Open/Save helper.
    /// Used as an untrusted-Accessibility fallback; when Accessibility IS granted, `DialogMonitor`
    /// detects the helper's panel through the exact same foreign-app `DialogDetector` + `AXObserver`
    /// pipeline used for real apps (TextEdit, Safari, Chrome, VS Code).
    public private(set) var activeOutOfProcessDialog: OpenSaveDialogInfo?

    /// Process IDs of any currently active out-of-process Test Open/Save helper subprocesses.
    public var activeHelperPIDs: Set<pid_t> {
        var pids: Set<pid_t> = []
        if let openHandle, openHandle.process.isRunning {
            pids.insert(openHandle.process.processIdentifier)
        }
        if let saveHandle, saveHandle.process.isRunning {
            pids.insert(saveHandle.process.processIdentifier)
        }
        return pids
    }

    // Fallback in-process panels (used only under `xctest` where no standalone executable exists).
    private var activeFallbackOpenPanel: NSOpenPanel?
    private var activeFallbackSavePanel: NSSavePanel?

    public init(executableURLProvider: @escaping () -> URL? = FOSHelperExecutable.resolveExecutableURL) {
        self.executableURLProvider = executableURLProvider
    }

    /// Presents a real non-blocking `NSOpenPanel` in an ephemeral helper subprocess without mutating any files.
    public func presentTestOpenPanel(onComplete: ((URL?) -> Void)? = nil) {
        if let existing = openHandle, existing.process.isRunning {
            activateHelperProcess(pid: existing.process.processIdentifier)
            return
        }

        guard let executableURL = executableURLProvider() else {
            presentFallbackInProcessOpenPanel(onComplete: onComplete)
            return
        }

        spawnTestDialogHelper(executableURL: executableURL, mode: .openDialog, onComplete: onComplete)
    }

    /// Presents a real non-blocking `NSSavePanel` in an ephemeral helper subprocess (never writes to disk).
    public func presentTestSavePanel(onComplete: ((URL?) -> Void)? = nil) {
        if let existing = saveHandle, existing.process.isRunning {
            activateHelperProcess(pid: existing.process.processIdentifier)
            return
        }

        guard let executableURL = executableURLProvider() else {
            presentFallbackInProcessSavePanel(onComplete: onComplete)
            return
        }

        spawnTestDialogHelper(executableURL: executableURL, mode: .saveDialog, onComplete: onComplete)
    }

    /// Presents a multi-select folder picker `NSOpenPanel` in an ephemeral helper subprocess
    /// (used by Preferences Favorites `+` button so `NSOpenPanel` never bloats Preferences or FOS).
    public func presentFolderPicker(
        sheetWindow: NSWindow? = nil,
        onComplete: @escaping @MainActor ([URL]) -> Void
    ) {
        if let existing = pickerHandle, existing.process.isRunning {
            activateHelperProcess(pid: existing.process.processIdentifier)
            return
        }

        guard let executableURL = executableURLProvider() else {
            presentFallbackInProcessFolderPicker(sheetWindow: sheetWindow, onComplete: onComplete)
            return
        }

        spawnFolderPickerHelper(executableURL: executableURL, onComplete: onComplete)
    }

    /// Terminates any currently open test dialogs or folder picker helpers.
    public func dismissActivePanels() {
        let hadActive = (openHandle != nil || saveHandle != nil || pickerHandle != nil || activeFallbackOpenPanel != nil || activeFallbackSavePanel != nil)

        openHandle?.terminateCleanly()
        openHandle?.finishSingle(nil)
        openHandle = nil

        saveHandle?.terminateCleanly()
        saveHandle?.finishSingle(nil)
        saveHandle = nil

        pickerHandle?.terminateCleanly()
        pickerHandle?.finishMulti([])
        pickerHandle = nil

        activeOutOfProcessDialog = nil

        if let openPanel = activeFallbackOpenPanel {
            openPanel.cancel(nil)
            activeFallbackOpenPanel = nil
        }
        if let savePanel = activeFallbackSavePanel {
            savePanel.cancel(nil)
            activeFallbackSavePanel = nil
        }

        if hadActive {
            notifyTestDialogVisibilityChanged()
        }
    }

    // MARK: - Subprocess Spawning

    private func handleMatching(token: UUID) -> SubprocessHandle? {
        if openHandle?.token == token { return openHandle }
        if saveHandle?.token == token { return saveHandle }
        if pickerHandle?.token == token { return pickerHandle }
        return nil
    }

    private func spawnTestDialogHelper(
        executableURL: URL,
        mode: FOSHelperMode,
        onComplete: ((URL?) -> Void)?
    ) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [mode.rawValue]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let handle = SubprocessHandle(
            mode: mode,
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            onSingleURLComplete: onComplete
        )
        let token = handle.token
        if mode == .openDialog {
            openHandle = handle
        } else {
            saveHandle = handle
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let lineBuffer = JSONLineBuffer()

        process.terminationHandler = { [weak self] terminated in
            let terminatedPID = terminated.processIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                let matched = self.handleMatching(token: token)
                if self.openHandle?.token == token { self.openHandle = nil }
                if self.saveHandle?.token == token { self.saveHandle = nil }
                matched?.finishSingle(nil)
                if self.activeOutOfProcessDialog?.pid == terminatedPID {
                    self.activeOutOfProcessDialog = nil
                }
                self.notifyTestDialogVisibilityChanged()
            }
        }

        do {
            try process.run()
            FOSLogger.ui.info("Spawned out-of-process \(mode.rawValue) helper (pid=\(process.processIdentifier))")
        } catch {
            FOSLogger.ui.error("Failed to launch \(mode.rawValue) helper: \(error.localizedDescription)")
            if mode == .openDialog, openHandle?.token == token { openHandle = nil }
            if mode == .saveDialog, saveHandle?.token == token { saveHandle = nil }
            handle.finishSingle(nil)
            return
        }

        let childPID = process.processIdentifier
        let ioQueue = DispatchQueue(label: "net.lesir.fos.testdialog.stdout.\(childPID)", qos: .userInitiated)
        ioQueue.async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    let lines = lineBuffer.append(Data(buf[0..<n]))
                    for line in lines {
                        guard let event = FOSJSONLineCodec.decodeLine(TestDialogHelperEvent.self, from: line) else {
                            continue
                        }
                        Task { @MainActor [weak self] in
                            self?.handleTestDialogEvent(event, token: token, childPID: childPID)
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

    private func handleTestDialogEvent(
        _ event: TestDialogHelperEvent,
        token: UUID,
        childPID: pid_t
    ) {
        switch event {
        case let .panelStateChanged(dialogDTO):
            if let dto = dialogDTO {
                activeOutOfProcessDialog = dto.toDomain()
            } else if activeOutOfProcessDialog?.pid == childPID {
                activeOutOfProcessDialog = nil
            }
            notifyTestDialogVisibilityChanged()

        case let .completed(selectedPath):
            let url = selectedPath.map { URL(fileURLWithPath: $0) }
            if let selectedPath {
                FOSLogger.ui.info("Out-of-process test dialog selected: \(selectedPath)")
            } else {
                FOSLogger.ui.debug("Out-of-process test dialog cancelled")
            }
            handleMatching(token: token)?.finishSingle(url)
            if activeOutOfProcessDialog?.pid == childPID {
                activeOutOfProcessDialog = nil
            }
            notifyTestDialogVisibilityChanged()
        }
    }

    private func spawnFolderPickerHelper(
        executableURL: URL,
        onComplete: @escaping @MainActor ([URL]) -> Void
    ) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [FOSHelperMode.pickFolder.rawValue]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let handle = SubprocessHandle(
            mode: .pickFolder,
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            onMultiURLComplete: onComplete
        )
        let token = handle.token
        pickerHandle = handle

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let lineBuffer = JSONLineBuffer()

        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let matched = self.handleMatching(token: token)
                if self.pickerHandle?.token == token {
                    self.pickerHandle = nil
                }
                matched?.finishMulti([])
            }
        }

        do {
            try process.run()
            FOSLogger.ui.info("Spawned out-of-process folder picker helper (pid=\(process.processIdentifier))")
        } catch {
            FOSLogger.ui.error("Failed to launch folder picker helper: \(error.localizedDescription)")
            if pickerHandle?.token == token { pickerHandle = nil }
            handle.finishMulti([])
            return
        }

        let childPID = process.processIdentifier
        let ioQueue = DispatchQueue(label: "net.lesir.fos.picker.stdout.\(childPID)", qos: .userInitiated)
        ioQueue.async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            var resultPaths: [String] = []
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    for line in lineBuffer.append(Data(buf[0..<n])) {
                        if let decoded = FOSJSONLineCodec.decodeLine(FolderPickerHelperResult.self, from: line) {
                            resultPaths = decoded.selectedPaths
                        }
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    if let remainder = lineBuffer.flushRemainder(),
                       let decoded = FOSJSONLineCodec.decodeLine(FolderPickerHelperResult.self, from: remainder) {
                        resultPaths = decoded.selectedPaths
                    }
                    break
                }
            }
            let finalURLs = resultPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let matched = self.handleMatching(token: token)
                if self.pickerHandle?.token == token {
                    self.pickerHandle = nil
                }
                matched?.finishMulti(finalURLs)
            }
        }
    }

    private func activateHelperProcess(pid: pid_t) {
        if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            app.activate()
        }
    }

    private func notifyTestDialogVisibilityChanged() {
        NotificationCenter.default.post(name: .fosTestDialogVisibilityDidChange, object: self)
    }

    // MARK: - Test-Harness In-Process Fallback

    private func presentFallbackInProcessOpenPanel(onComplete: ((URL?) -> Void)?) {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = activeFallbackOpenPanel, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.identifier = FOSWindowIdentifiers.testOpenPanel
        panel.title = "FOS 测试打开对话框"
        panel.message = "此对话框用于测试 FOS 悬浮筛选栏自动附着与快速跳转（不会修改文件）"
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        activeFallbackOpenPanel = panel
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let chosen = (response == .OK) ? panel.url : nil
                if self.activeFallbackOpenPanel === panel { self.activeFallbackOpenPanel = nil }
                self.notifyTestDialogVisibilityChanged()
                onComplete?(chosen)
            }
        }
        notifyTestDialogVisibilityChanged()
    }

    private func presentFallbackInProcessSavePanel(onComplete: ((URL?) -> Void)?) {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = activeFallbackSavePanel, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSSavePanel()
        panel.identifier = FOSWindowIdentifiers.testSavePanel
        panel.title = "FOS 测试保存对话框"
        panel.message = "此保存对话框用于测试 FOS 悬浮筛选栏跳转及文件名保留（仅测试，不会写入磁盘）"
        panel.prompt = "完成测试"
        panel.nameFieldStringValue = "FOS-Test-Document.txt"
        panel.canCreateDirectories = true
        activeFallbackSavePanel = panel
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let chosen = (response == .OK) ? panel.url : nil
                if self.activeFallbackSavePanel === panel { self.activeFallbackSavePanel = nil }
                self.notifyTestDialogVisibilityChanged()
                onComplete?(chosen)
            }
        }
        notifyTestDialogVisibilityChanged()
    }

    private func presentFallbackInProcessFolderPicker(
        sheetWindow: NSWindow?,
        onComplete: @escaping @MainActor ([URL]) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = "选择要收藏的文件夹"
        panel.prompt = "添加"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            Task { @MainActor in
                onComplete(response == .OK ? panel.urls : [])
            }
        }
        if let sheetWindow {
            panel.beginSheetModal(for: sheetWindow, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}
