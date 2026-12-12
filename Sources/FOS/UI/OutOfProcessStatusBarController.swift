import AppKit
import Darwin
import Foundation

/// Ultra-lean menu bar controller for the resident `FOS` daemon.
///
/// Hosts ONLY the 18-point template `NSStatusItem` button in the main daemon and spawns a
/// short-lived ephemeral `FOS --helper-status-menu` subprocess whenever the user clicks the icon.
/// Because macOS 26/27 AppKit initializes `SwiftUI` + `AttributeGraph` + `AGXMetal` + `CoreSVG` +
/// `CoreUI` (~11–12 MB permanent footprint) on the first `NSMenu` open inside a process, running
/// the dropdown menu out-of-process guarantees 100% of that memory is reclaimed the instant the
/// menu closes — keeping the resident `FOS` daemon permanently around ~12–14 MB.
@MainActor
public final class OutOfProcessStatusBarController: NSObject, StatusBarControlling {
    public weak var delegate: (any StatusBarDelegate)? {
        didSet {
            fallbackController?.delegate = delegate
        }
    }

    public private(set) var statusItem: NSStatusItem?
    public private(set) var isEnabled: Bool
    public private(set) var isAccessibilityTrusted: Bool = false
    public private(set) var activeDialog: OpenSaveDialogInfo?
    public private(set) var providerStatuses: [ProviderStatusSummary] = []
    public private(set) var openFolders: [FolderEntry] = []

    /// PID of the currently open `--helper-status-menu` subprocess, if any.
    public var activeHelperPID: pid_t? {
        guard let process = activeProcess, process.isRunning else { return nil }
        return process.processIdentifier
    }

    private let settings: FOSSettings
    private let testDialogHelper: TestDialogHelper
    private let executableURLProvider: () -> URL?
    private let folderSnapshotProvider: (@MainActor () async -> (folders: [FolderEntry], statuses: [ProviderStatusSummary]))?

    private var activeProcess: Process?
    private var activeStdinPipe: Pipe?
    private var activeToken: UUID?
    private var pendingLaunchTask: Task<Void, Never>?
    private var handledActionForToken: Set<UUID> = []
    private var fallbackController: StatusBarController?
    private let wink = IconWink()

    public init(
        settings: FOSSettings = .shared,
        testDialogHelper: TestDialogHelper = .shared,
        folderSnapshotProvider: (@MainActor () async -> (folders: [FolderEntry], statuses: [ProviderStatusSummary]))? = nil,
        executableURLProvider: @escaping () -> URL? = FOSHelperExecutable.resolveExecutableURL
    ) {
        self.settings = settings
        self.isEnabled = settings.isEnabled
        self.testDialogHelper = testDialogHelper
        self.folderSnapshotProvider = folderSnapshotProvider
        self.executableURLProvider = executableURLProvider
        super.init()
    }

    // MARK: - StatusBarControlling

    public func setup() {
        if executableURLProvider() == nil {
            let fallback = fallbackController ?? StatusBarController(
                settings: settings,
                testDialogHelper: testDialogHelper
            )
            fallback.delegate = delegate
            fallback.update(
                isEnabled: isEnabled,
                isAccessibilityTrusted: isAccessibilityTrusted,
                activeDialog: activeDialog,
                providerStatuses: providerStatuses
            )
            fallback.updateOpenFolders(openFolders)
            fallback.setup()
            fallbackController = fallback
            statusItem = fallback.statusItem
            return
        }

        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = FOSTheme.menuBarIconImage()
                button.imagePosition = .imageOnly
                button.toolTip = "FOS · Fast Open Save"
                button.setAccessibilityLabel("FOS Fast Open Save")
                button.target = self
                button.action = #selector(handleStatusButtonClick(_:))
                button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            }
            statusItem = item
        }

        updateStatusButtonAppearance()
    }

    public func update(
        isEnabled: Bool,
        isAccessibilityTrusted: Bool,
        activeDialog: OpenSaveDialogInfo?,
        providerStatuses: [ProviderStatusSummary]
    ) {
        self.isEnabled = isEnabled
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.activeDialog = activeDialog
        self.providerStatuses = providerStatuses

        if let fallbackController {
            fallbackController.update(
                isEnabled: isEnabled,
                isAccessibilityTrusted: isAccessibilityTrusted,
                activeDialog: activeDialog,
                providerStatuses: providerStatuses
            )
            return
        }

        updateStatusButtonAppearance()
    }

    public func updateOpenFolders(_ folders: [FolderEntry]) {
        self.openFolders = folders
        fallbackController?.updateOpenFolders(folders)
    }

    public func dismissMenuIfOpen() {
        pendingLaunchTask?.cancel()
        pendingLaunchTask = nil
        activeToken = nil
        try? activeStdinPipe?.fileHandleForWriting.close()
        activeStdinPipe = nil
        if let process = activeProcess, process.isRunning {
            process.terminate()
        }
        activeProcess = nil
        statusItem?.button?.highlight(false)
    }

    public func teardown() {
        wink.stop()
        dismissMenuIfOpen()
        if let fallbackController {
            fallbackController.teardown()
            self.fallbackController = nil
            self.statusItem = nil
            return
        }
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    // MARK: - Button Appearance & Click Handling

    private func updateStatusButtonAppearance() {
        guard let button = statusItem?.button else { return }
        button.appearsDisabled = !isEnabled
        let statusSuffix = isEnabled ? "运行中" : "已暂停"
        button.toolTip = "FOS · Fast Open Save (\(statusSuffix))"
    }

    @objc private func handleStatusButtonClick(_ sender: Any?) {
        wink.play(on: statusItem?.button)
        if let process = activeProcess, process.isRunning {
            dismissMenuIfOpen()
            return
        }

        guard let executableURL = executableURLProvider() else {
            return
        }

        let anchor = resolveMenuAnchorPoint()
        // Spawn `--helper-status-menu` immediately so dyld + AppKit boot runs in parallel with
        // a fast bounded live folder refresh (~25–60ms, capped at 220ms), guaranteeing fresh
        // QSpace/Finder counts even on the very first click right after screen unlock with ~0ms extra delay.
        spawnMenuHelper(executableURL: executableURL, anchor: anchor)
    }

    private func resolveMenuAnchorPoint() -> NSPoint {
        if let buttonWindow = statusItem?.button?.window {
            let frame = buttonWindow.frame
            // Position the top-left of the Liquid Glass menu cleanly flush below the menu bar.
            return NSPoint(x: frame.minX, y: frame.minY - 5)
        }
        let mouse = NSEvent.mouseLocation
        return NSPoint(x: mouse.x, y: mouse.y - 5)
    }

    private func makeCurrentPayload(anchor: NSPoint) -> StatusMenuHostPayload {
        StatusMenuHostPayload(
            anchorX: Double(anchor.x),
            anchorY: Double(anchor.y),
            isEnabled: isEnabled,
            isAccessibilityTrusted: isAccessibilityTrusted,
            activeDialog: activeDialog.map(IPCDialogInfo.init),
            providerStatuses: providerStatuses.map(IPCProviderStatus.init),
            openFolders: openFolders.map(IPCFolderEntry.init),
            favoritePaths: settings.favoritePaths,
            recentPaths: settings.recentPaths
        )
    }

    private func spawnMenuHelper(executableURL: URL, anchor: NSPoint) {
        pendingLaunchTask?.cancel()
        pendingLaunchTask = nil

        let process = Process()
        process.executableURL = executableURL
        process.arguments = [FOSHelperMode.statusMenu.rawValue]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let token = UUID()
        activeProcess = process
        activeStdinPipe = stdinPipe
        activeToken = token
        handledActionForToken.remove(token)

        statusItem?.button?.highlight(true)

        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeToken == token {
                    self.pendingLaunchTask?.cancel()
                    self.pendingLaunchTask = nil
                    self.activeToken = nil
                    self.activeProcess = nil
                    try? self.activeStdinPipe?.fileHandleForWriting.close()
                    self.activeStdinPipe = nil
                    self.statusItem?.button?.highlight(false)
                }
                self.handledActionForToken.remove(token)
            }
        }

        do {
            try process.run()
            FOSLogger.ui.debug("Spawned out-of-process status menu helper (pid=\(process.processIdentifier))")
        } catch {
            FOSLogger.ui.error("Failed to launch status menu helper: \(error.localizedDescription)")
            activeToken = nil
            activeProcess = nil
            activeStdinPipe = nil
            statusItem?.button?.highlight(false)
            return
        }

        let writeFD = stdinPipe.fileHandleForWriting.fileDescriptor
        if let folderSnapshotProvider {
            pendingLaunchTask = Task { @MainActor [weak self] in
                let refreshed = await Self.fetchFreshSnapshotWithTimeout(
                    timeoutNanoseconds: 220_000_000,
                    provider: folderSnapshotProvider
                )
                guard let self, !Task.isCancelled, self.activeToken == token else { return }
                self.pendingLaunchTask = nil
                if let refreshed {
                    self.openFolders = refreshed.folders
                    self.providerStatuses = refreshed.statuses
                }
                let payload = self.makeCurrentPayload(anchor: anchor)
                if let data = FOSJSONLineCodec.encodeLine(payload) {
                    _ = POSIXPipeWriter.writeAll(data, to: writeFD)
                }
            }
        } else {
            let payload = makeCurrentPayload(anchor: anchor)
            if let data = FOSJSONLineCodec.encodeLine(payload) {
                _ = POSIXPipeWriter.writeAll(data, to: writeFD)
            }
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let lineBuffer = JSONLineBuffer()
        let childPID = process.processIdentifier
        let ioQueue = DispatchQueue(label: "net.lesir.fos.statusmenu.stdout.\(childPID)", qos: .userInteractive)
        ioQueue.async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    for line in lineBuffer.append(Data(buf[0..<n])) {
                        if let action = FOSJSONLineCodec.decodeLine(StatusMenuHelperAction.self, from: line) {
                            Task { @MainActor [weak self] in
                                self?.handleMenuHelperAction(action, token: token)
                            }
                        }
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    if let remainder = lineBuffer.flushRemainder(),
                       let action = FOSJSONLineCodec.decodeLine(StatusMenuHelperAction.self, from: remainder) {
                        Task { @MainActor [weak self] in
                            self?.handleMenuHelperAction(action, token: token)
                        }
                    }
                    break
                }
            }
        }
    }

    private func handleMenuHelperAction(_ action: StatusMenuHelperAction, token: UUID) {
        guard handledActionForToken.insert(token).inserted else { return }

        if activeToken == token {
            statusItem?.button?.highlight(false)
        }

        switch action {
        case .toggleEnabled:
            delegate?.statusBarDidToggleEnabled(self)

        case .requestAccessibilityPermission:
            delegate?.statusBarDidRequestAccessibilityPermission(self)

        case .refreshFolders:
            delegate?.statusBarDidRequestRefreshFolders(self)

        case .testOpenPanel:
            testDialogHelper.presentTestOpenPanel()

        case .testSavePanel:
            testDialogHelper.presentTestSavePanel()

        case .openPreferences:
            delegate?.statusBarDidRequestOpenPreferences(self)

        case .quit:
            delegate?.statusBarDidRequestQuit(self)

        case let .revealFolder(path):
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)

        case let .copyFolderPath(path):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(path, forType: .string)
            FOSLogger.ui.info("Copied folder path to clipboard: \(path)")

        case .dismissed:
            break
        }
    }

    private static func fetchFreshSnapshotWithTimeout(
        timeoutNanoseconds: UInt64,
        provider: @escaping @MainActor () async -> (folders: [FolderEntry], statuses: [ProviderStatusSummary])
    ) async -> (folders: [FolderEntry], statuses: [ProviderStatusSummary])? {
        await withTaskGroup(of: (folders: [FolderEntry], statuses: [ProviderStatusSummary])?.self) { group in
            group.addTask {
                await provider()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
