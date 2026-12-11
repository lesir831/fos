import AppKit
import Darwin
import Foundation

/// Runs ephemeral out-of-process UI helpers invoked via CLI flags on the single `FOS` executable
/// (`--helper-open-dialog`, `--helper-save-dialog`, `--helper-pick-folder`, `--helper-preferences`,
/// `--helper-floating-bar`).
///
/// Every helper exits cleanly once its UI closes (or immediately on parent stdin EOF / `SIGTERM`),
/// returning 100% of `NSOpenPanel` / `openAndSavePanelService` / `NSToolbar` / `NSGlassEffectView` /
/// CoreUI / SwiftUI / AttributeGraph memory to macOS.
@MainActor
public enum HelperModeRunner {
    /// Idle grace period before `--helper-floating-bar` exits after hiding (seconds).
    /// Short enough that closing a dialog leaves zero lingering helper processes within ~2s,
    /// yet long enough for instant 0ms warm reuse across rapid dialog/sheet transitions.
    public static let floatingBarIdleExitDelay: TimeInterval = 2.0

    /// Checks `arguments` for a `FOSHelperMode` flag. If present, runs that helper's AppKit
    /// event loop and terminates the process (`Never` returns). Returns `false` for normal daemon launch.
    public static func runIfHelperMode(arguments: [String] = CommandLine.arguments) -> Bool {
        guard let mode = FOSHelperMode.parse(arguments: arguments) else {
            return false
        }

        signal(SIGPIPE, SIG_IGN)
        let sigTermSource = installSigTermExitHandler()
        defer { sigTermSource.cancel() }

        switch mode {
        case .openDialog:
            runTestDialogHelper(kind: .open)
        case .saveDialog:
            runTestDialogHelper(kind: .save)
        case .pickFolder:
            runFolderPickerHelper()
        case .preferences:
            runPreferencesHelper()
        case .floatingBar:
            runFloatingBarHelper()
        case .statusMenu:
            runStatusMenuHelper()
        }
        return true
    }

    // MARK: - Signal & Stdin Helpers

    private static func installSigTermExitHandler() -> DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Darwin.exit(0)
        }
        source.resume()
        return source
    }

    /// Reads newline-delimited frames from `STDIN_FILENO` on a background queue and invokes
    /// `onLine` on `@MainActor`. Calls `onEOF` on `@MainActor` when the parent closes stdin or dies.
    private static func startStdinLineReader(
        onLine: (@MainActor (Data) -> Void)?,
        onEOF: @escaping @MainActor () -> Void
    ) {
        let queue = DispatchQueue(label: "net.lesir.fos.helper.stdin", qos: .userInteractive)
        let lineBuffer = JSONLineBuffer()
        queue.async {
            var readBuf = [UInt8](repeating: 0, count: 16_384)
            while true {
                let count = Darwin.read(STDIN_FILENO, &readBuf, readBuf.count)
                if count > 0 {
                    if let onLine {
                        let chunk = Data(readBuf[0..<count])
                        let lines = lineBuffer.append(chunk)
                        if !lines.isEmpty {
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    for line in lines {
                                        onLine(line)
                                    }
                                }
                            }
                        }
                    }
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    if let onLine, let remainder = lineBuffer.flushRemainder() {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                onLine(remainder)
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            onEOF()
                        }
                    }
                    break
                }
            }
        }
    }

    nonisolated private static func emitJSONLine<T: Encodable>(_ value: T) {
        guard let data = FOSJSONLineCodec.encodeLine(value) else { return }
        POSIXPipeWriter.writeAll(data, to: STDOUT_FILENO)
    }

    // MARK: - 1 & 2. Out-of-Process Test Open / Save Dialog Helper

    @MainActor
    private final class TestDialogAppDelegate: NSObject, NSApplicationDelegate {
        let kind: DialogKind
        private var panel: NSSavePanel?
        private var observers: [NSObjectProtocol] = []
        private var visibilityObservation: NSKeyValueObservation?
        private var didComplete = false

        init(kind: DialogKind) {
            self.kind = kind
            super.init()
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)
            NSApp.mainMenu = AppDelegate.buildMainMenu()

            HelperModeRunner.startStdinLineReader(onLine: nil) { [weak self] in
                self?.cancelAndExit()
            }

            let panel: NSSavePanel
            if kind == .open {
                let openPanel = NSOpenPanel()
                openPanel.identifier = FOSWindowIdentifiers.testOpenPanel
                openPanel.title = "FOS 测试打开对话框"
                openPanel.message = "此对话框用于测试 FOS 悬浮筛选栏自动附着与快速跳转（不会修改文件）"
                openPanel.prompt = "选择"
                openPanel.canChooseFiles = true
                openPanel.canChooseDirectories = true
                openPanel.allowsMultipleSelection = false
                openPanel.canCreateDirectories = false
                openPanel.resolvesAliases = true
                panel = openPanel
            } else {
                let savePanel = NSSavePanel()
                savePanel.identifier = FOSWindowIdentifiers.testSavePanel
                savePanel.title = "FOS 测试保存对话框"
                savePanel.message = "此保存对话框用于测试 FOS 悬浮筛选栏跳转及文件名保留（仅测试，不会写入磁盘）"
                savePanel.prompt = "完成测试"
                savePanel.nameFieldStringValue = "FOS-Test-Document.txt"
                savePanel.canCreateDirectories = true
                panel = savePanel
            }

            self.panel = panel
            installObservers(for: panel)
            NSApp.activate(ignoringOtherApps: true)

            panel.begin { [weak self] response in
                Task { @MainActor [weak self] in
                    guard let self, !self.didComplete else { return }
                    self.didComplete = true
                    let selectedPath = (response == .OK) ? panel.url?.path(percentEncoded: false) : nil
                    HelperModeRunner.emitJSONLine(TestDialogHelperEvent.panelStateChanged(dialog: nil))
                    HelperModeRunner.emitJSONLine(TestDialogHelperEvent.completed(selectedPath: selectedPath))
                    Darwin.exit(0)
                }
            }

            emitPanelState()
            DispatchQueue.main.async { [weak self] in
                self?.emitPanelState()
            }
        }

        private func installObservers(for panel: NSSavePanel) {
            visibilityObservation = panel.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.emitPanelState()
                }
            }

            let windowEvents: [Notification.Name] = [
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.willCloseNotification
            ]
            for name in windowEvents {
                let token = NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.emitPanelState()
                    }
                }
                observers.append(token)
            }

            let appEvents: [Notification.Name] = [
                NSApplication.didBecomeActiveNotification,
                NSApplication.didResignActiveNotification,
                NSApplication.didHideNotification,
                NSApplication.didUnhideNotification
            ]
            for name in appEvents {
                let token = NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.emitPanelState()
                    }
                }
                observers.append(token)
            }
        }

        private func emitPanelState() {
            guard !didComplete,
                  let panel,
                  NSApp.isActive,
                  !NSApp.isHidden,
                  panel.isVisible,
                  !panel.isMiniaturized,
                  (panel.windowNumber <= 0 || panel.isOnActiveSpace) else {
                HelperModeRunner.emitJSONLine(TestDialogHelperEvent.panelStateChanged(dialog: nil))
                return
            }

            let frame = panel.frame
            guard frame.width >= DialogDetector.minimumDialogSize.width,
                  frame.height >= DialogDetector.minimumDialogSize.height else {
                HelperModeRunner.emitJSONLine(TestDialogHelperEvent.panelStateChanged(dialog: nil))
                return
            }

            let winNum: CGWindowID? = panel.windowNumber > 0 ? CGWindowID(panel.windowNumber) : nil
            let info = OpenSaveDialogInfo(
                pid: ProcessInfo.processInfo.processIdentifier,
                hostAppPID: nil,
                appBundleID: Bundle.main.bundleIdentifier ?? "net.lesir.fos",
                appName: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "FOS",
                dialogKind: kind,
                frame: frame,
                windowNumber: winNum,
                title: panel.title.isEmpty ? nil : panel.title,
                isSheet: panel.isSheet,
                isPowerboxPanel: panel.className.contains("VB")
            )
            HelperModeRunner.emitJSONLine(TestDialogHelperEvent.panelStateChanged(dialog: IPCDialogInfo(info)))
        }

        private func cancelAndExit() {
            guard !didComplete else { return }
            didComplete = true
            panel?.cancel(nil)
            Darwin.exit(0)
        }
    }

    private static func runTestDialogHelper(kind: DialogKind) {
        let app = NSApplication.shared
        let delegate = TestDialogAppDelegate(kind: kind)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    // MARK: - 3. Out-of-Process Folder Picker Helper (Favorites +)

    @MainActor
    private final class FolderPickerAppDelegate: NSObject, NSApplicationDelegate {
        private var panel: NSOpenPanel?

        func applicationDidFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)
            NSApp.mainMenu = AppDelegate.buildMainMenu()

            HelperModeRunner.startStdinLineReader(onLine: nil) { [weak self] in
                self?.panel?.cancel(nil)
                Darwin.exit(0)
            }

            let panel = NSOpenPanel()
            panel.title = "选择要收藏的文件夹"
            panel.prompt = "添加"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = true
            panel.canCreateDirectories = true
            self.panel = panel

            NSApp.activate(ignoringOtherApps: true)
            panel.begin { response in
                Task { @MainActor in
                    let paths: [String]
                    if response == .OK {
                        paths = panel.urls.map {
                            FolderEntry.normalizePath($0.standardizedFileURL.path(percentEncoded: false))
                        }
                    } else {
                        paths = []
                    }
                    HelperModeRunner.emitJSONLine(FolderPickerHelperResult(selectedPaths: paths))
                    Darwin.exit(0)
                }
            }
        }
    }

    private static func runFolderPickerHelper() {
        let app = NSApplication.shared
        let delegate = FolderPickerAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    // MARK: - 4. Out-of-Process Preferences Window Helper

    @MainActor
    private final class PreferencesHelperAppDelegate: NSObject, NSApplicationDelegate {
        private var controller: PreferencesWindowController?
        private var settingsObserver: NSObjectProtocol?

        func applicationDidFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)
            NSApp.mainMenu = AppDelegate.buildMainMenu()

            let settings = FOSSettings.shared
            let prefs = PreferencesWindowController(settings: settings)
            prefs.onWindowDidClose = {
                HelperModeRunner.emitJSONLine(PreferencesHelperEvent.windowDidClose)
                Darwin.exit(0)
            }
            self.controller = prefs

            settingsObserver = NotificationCenter.default.addObserver(
                forName: .fosSettingsDidChange,
                object: settings,
                queue: .main
            ) { notification in
                let rawKey = notification.userInfo?[FOSSettings.changedKeyUserInfoKey] as? String
                UserDefaults.standard.synchronize()
                HelperModeRunner.emitJSONLine(PreferencesHelperEvent.settingsDidChange(rawKey: rawKey))
            }

            HelperModeRunner.startStdinLineReader(
                onLine: { [weak self] line in
                    self?.handleCommandLine(line)
                },
                onEOF: {
                    Darwin.exit(0)
                }
            )

            HelperModeRunner.emitJSONLine(PreferencesHelperEvent.ready)
        }

        private func handleCommandLine(_ line: Data) {
            guard let command = FOSJSONLineCodec.decodeLine(PreferencesHostCommand.self, from: line),
                  let controller else {
                return
            }

            switch command {
            case let .show(isAccessibilityTrusted, providerStatuses):
                controller.updateAccessibilityStatus(isTrusted: isAccessibilityTrusted)
                controller.updateProviderStatuses(providerStatuses.map { $0.toDomain() })
                controller.showPreferences()

            case let .updateAccessibilityStatus(isTrusted):
                controller.updateAccessibilityStatus(isTrusted: isTrusted)

            case let .updateProviderStatuses(statuses):
                controller.updateProviderStatuses(statuses.map { $0.toDomain() })

            case .close:
                controller.closePreferences()
                Darwin.exit(0)
            }
        }
    }

    private static func runPreferencesHelper() {
        let app = NSApplication.shared
        let delegate = PreferencesHelperAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    // MARK: - 5. Out-of-Process Floating Quick-Jump Bar Helper

    @MainActor
    private final class FloatingBarHelperAppDelegate: NSObject, NSApplicationDelegate, QuickJumpBarDelegate {
        private let ephemeralSuiteName = "net.lesir.fos.floatingbar.helper.\(ProcessInfo.processInfo.processIdentifier)"
        private var ephemeralDefaults: UserDefaults?
        private var isolatedSettings: FOSSettings?
        private var controller: QuickJumpBarController?
        private var isAccessibilityTrusted: Bool = true
        private var panelFocusObservers: [NSObjectProtocol] = []
        private var observedPanelID: ObjectIdentifier?
        private var idleExitTimer: Timer?

        func applicationDidFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)
            NSApp.mainMenu = AppDelegate.buildMainMenu()

            let defaults = UserDefaults(suiteName: ephemeralSuiteName) ?? .standard
            self.ephemeralDefaults = defaults
            let settings = FOSSettings(
                userDefaults: defaults,
                notificationCenter: NotificationCenter(),
                syncLaunchAtLoginWithSystem: false
            )
            self.isolatedSettings = settings

            let controller = QuickJumpBarController(
                settings: settings,
                accessibilityTrustProvider: { [weak self] in
                    self?.isAccessibilityTrusted ?? true
                },
                idleReclaimDelay: 0
            )
            controller.delegate = self
            self.controller = controller

            HelperModeRunner.startStdinLineReader(
                onLine: { [weak self] line in
                    self?.handleCommandLine(line)
                },
                onEOF: { [weak self] in
                    self?.cleanupAndExit()
                }
            )

            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.ready)
        }

        private func handleCommandLine(_ line: Data) {
            guard let command = FOSJSONLineCodec.decodeLine(FloatingBarHostCommand.self, from: line),
                  let controller else {
                return
            }

            switch command {
            case let .show(
                dialog,
                entries,
                query,
                favoritePaths,
                isLoading,
                statusMessage,
                statusIsError,
                isAccessibilityTrusted,
                layout
            ):
                cancelIdleExitTimer()
                self.isAccessibilityTrusted = isAccessibilityTrusted
                applyLayoutSnapshot(layout)
                controller.updateFavoritePaths(Set(favoritePaths))
                controller.setLoading(isLoading)
                controller.setStatusMessage(statusMessage, isError: statusIsError)
                controller.show(
                    attachedTo: dialog.toDomain(),
                    entries: entries.map { $0.toDomain() },
                    query: query
                )
                installPanelFocusObserversIfNeeded(for: controller.panel)

            case let .updatePosition(dialog, layout):
                applyLayoutSnapshot(layout)
                controller.updatePosition(for: dialog.toDomain())

            case let .updateEntries(entries):
                controller.updateEntries(entries.map { $0.toDomain() })

            case let .updateFavoritePaths(favoritePaths):
                controller.updateFavoritePaths(Set(favoritePaths))

            case let .setLoading(isLoading):
                controller.setLoading(isLoading)

            case let .setStatusMessage(message, isError):
                controller.setStatusMessage(message, isError: isError)

            case .focusSearchField:
                cancelIdleExitTimer()
                controller.focusSearchField()
                HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.keyFocusChanged(isKey: true))

            case let .relinquishKeyFocus(yieldingToHostPID):
                _ = LiveHostAppActivator.relinquishFloatingBarKeyFocusIfNeeded(in: NSApp)
                if let hostPID = yieldingToHostPID,
                   let hostApp = NSRunningApplication(processIdentifier: hostPID),
                   !hostApp.isTerminated {
                    NSApp.yieldActivation(to: hostApp)
                    hostApp.activate()
                }
                HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.keyFocusChanged(isKey: false))

            case .hide:
                controller.hide()
                HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.keyFocusChanged(isKey: false))
                scheduleIdleExitTimer()

            case .terminate:
                cleanupAndExit()
            }
        }

        private func applyLayoutSnapshot(_ layout: FloatingBarLayoutSnapshot) {
            guard let isolatedSettings else { return }
            if isolatedSettings.barWidthMode != layout.barWidthMode {
                isolatedSettings.barWidthMode = layout.barWidthMode
            }
            let offset = CGFloat(layout.barVerticalOffset)
            if abs(isolatedSettings.barVerticalOffset - offset) > 0.01 {
                isolatedSettings.barVerticalOffset = offset
            }
            if isolatedSettings.maxVisibleRows != layout.maxVisibleRows {
                isolatedSettings.maxVisibleRows = layout.maxVisibleRows
            }
        }

        private func installPanelFocusObserversIfNeeded(for panel: FloatingBarPanel) {
            let panelID = ObjectIdentifier(panel)
            guard observedPanelID != panelID else { return }
            clearPanelFocusObservers()
            observedPanelID = panelID

            let becomeToken = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: panel,
                queue: .main
            ) { _ in
                HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.keyFocusChanged(isKey: true))
            }
            let resignToken = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: panel,
                queue: .main
            ) { _ in
                HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.keyFocusChanged(isKey: false))
            }
            panelFocusObservers = [becomeToken, resignToken]
        }

        private func clearPanelFocusObservers() {
            for token in panelFocusObservers {
                NotificationCenter.default.removeObserver(token)
            }
            panelFocusObservers.removeAll()
            observedPanelID = nil
        }

        private func scheduleIdleExitTimer() {
            idleExitTimer?.invalidate()
            let delay = max(0.35, HelperModeRunner.floatingBarIdleExitDelay)
            let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let controller = self.controller, !controller.isVisible else { return }
                    self.cleanupAndExit()
                }
            }
            timer.tolerance = 0.2
            idleExitTimer = timer
        }

        private func cancelIdleExitTimer() {
            idleExitTimer?.invalidate()
            idleExitTimer = nil
        }

        private func cleanupAndExit() {
            idleExitTimer?.invalidate()
            idleExitTimer = nil
            clearPanelFocusObservers()
            if ephemeralDefaults !== UserDefaults.standard {
                ephemeralDefaults?.removePersistentDomain(forName: ephemeralSuiteName)
            }
            Darwin.exit(0)
        }

        // MARK: QuickJumpBarDelegate -> stdout JSON events

        func quickJumpBar(_ bar: any QuickJumpBarControlling, didChangeQuery query: String) {
            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.didChangeQuery(query: query))
        }

        func quickJumpBar(_ bar: any QuickJumpBarControlling, didSelectEntry entry: FolderEntry) {
            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.didSelectEntry(entry: IPCFolderEntry(entry)))
        }

        func quickJumpBarDidRequestDismiss(_ bar: any QuickJumpBarControlling) {
            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.didRequestDismiss)
            scheduleIdleExitTimer()
        }

        func quickJumpBarDidRequestRefresh(_ bar: any QuickJumpBarControlling) {
            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.didRequestRefresh)
        }

        func quickJumpBar(_ bar: any QuickJumpBarControlling, didToggleFavorite url: URL) {
            let normalized = FolderEntry.normalizePath(url.standardizedFileURL.path(percentEncoded: false))
            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.didToggleFavorite(path: normalized))
        }

        func quickJumpBarDidRequestPreferences(_ bar: any QuickJumpBarControlling) {
            HelperModeRunner.emitJSONLine(FloatingBarHelperEvent.didRequestPreferences)
        }
    }

    private static func runFloatingBarHelper() {
        let app = NSApplication.shared
        let delegate = FloatingBarHelperAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    // MARK: - 6. Out-of-Process Status Menu Helper

    @MainActor
    private final class StatusMenuHelperAppDelegate: NSObject, NSApplicationDelegate, StatusBarDelegate {
        private let ephemeralSuiteName = "net.lesir.fos.statusmenu.helper.\(ProcessInfo.processInfo.processIdentifier)"
        private var ephemeralDefaults: UserDefaults?
        private var isolatedSettings: FOSSettings?
        private var statusController: StatusBarController?
        private var didEmitAction: Bool = false
        private var didPresentMenu: Bool = false

        func applicationDidFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)

            HelperModeRunner.startStdinLineReader(
                onLine: { [weak self] line in
                    self?.handlePayloadLine(line)
                },
                onEOF: { [weak self] in
                    self?.cleanupAndExit()
                }
            )
        }

        private func handlePayloadLine(_ line: Data) {
            guard !didPresentMenu,
                  let payload = FOSJSONLineCodec.decodeLine(StatusMenuHostPayload.self, from: line) else {
                return
            }
            didPresentMenu = true

            let defaults = UserDefaults(suiteName: ephemeralSuiteName) ?? .standard
            self.ephemeralDefaults = defaults
            let settings = FOSSettings(
                userDefaults: defaults,
                notificationCenter: NotificationCenter(),
                syncLaunchAtLoginWithSystem: false
            )
            settings.isEnabled = payload.isEnabled
            settings.favoritePaths = payload.favoritePaths
            settings.recentPaths = payload.recentPaths
            self.isolatedSettings = settings

            let controller = StatusBarController(settings: settings)
            controller.delegate = self
            controller.onTestOpenPanel = { [weak self] in
                self?.emitAction(.testOpenPanel)
            }
            controller.onTestSavePanel = { [weak self] in
                self?.emitAction(.testSavePanel)
            }
            controller.onRevealFolder = { [weak self] path in
                self?.emitAction(.revealFolder(path: path))
            }
            controller.onCopyFolderPath = { [weak self] path in
                self?.emitAction(.copyFolderPath(path: path))
            }
            controller.update(
                isEnabled: payload.isEnabled,
                isAccessibilityTrusted: payload.isAccessibilityTrusted,
                activeDialog: payload.activeDialog?.toDomain(),
                providerStatuses: payload.providerStatuses.map { $0.toDomain() }
            )
            controller.updateOpenFolders(payload.openFolders.map { $0.toDomain() })
            self.statusController = controller

            let menu = controller.menu
            let anchor = NSPoint(x: payload.anchorX, y: payload.anchorY)

            NSApp.activate(ignoringOtherApps: true)
            _ = menu.popUp(positioning: nil, at: anchor, in: nil)

            // Wait one run loop turn so any deferred menu-item action executes and flushes stdout before exiting.
            DispatchQueue.main.async { [weak self] in
                guard let self else { Darwin.exit(0) }
                if !self.didEmitAction {
                    self.emitAction(.dismissed)
                }
                self.cleanupAndExit()
            }
        }

        private func emitAction(_ action: StatusMenuHelperAction) {
            guard !didEmitAction else { return }
            didEmitAction = true
            HelperModeRunner.emitJSONLine(action)
        }

        private func cleanupAndExit() {
            if ephemeralDefaults !== UserDefaults.standard {
                ephemeralDefaults?.removePersistentDomain(forName: ephemeralSuiteName)
            }
            Darwin.exit(0)
        }

        // MARK: StatusBarDelegate -> stdout JSON action

        func statusBarDidToggleEnabled(_ controller: any StatusBarControlling) {
            emitAction(.toggleEnabled)
        }

        func statusBarDidRequestAccessibilityPermission(_ controller: any StatusBarControlling) {
            emitAction(.requestAccessibilityPermission)
        }

        func statusBarDidRequestOpenPreferences(_ controller: any StatusBarControlling) {
            emitAction(.openPreferences)
        }

        func statusBarDidRequestRefreshFolders(_ controller: any StatusBarControlling) {
            emitAction(.refreshFolders)
        }

        func statusBarDidRequestQuit(_ controller: any StatusBarControlling) {
            emitAction(.quit)
        }
    }

    private static func runStatusMenuHelper() {
        let app = NSApplication.shared
        let delegate = StatusMenuHelperAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
