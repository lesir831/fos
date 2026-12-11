import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import FOS

final class CoreModelsTests: XCTestCase {
    // MARK: - FileManagerKind

    func testFileManagerKindBundleIdentifiersAndMetadata() {
        XCTAssertEqual(FileManagerKind.finder.bundleIdentifiers, ["com.apple.finder"])
        XCTAssertEqual(FileManagerKind.bloom.bundleIdentifiers, ["com.asiafu.Bloom"])
        XCTAssertEqual(
            FileManagerKind.qspace.bundleIdentifiers,
            ["com.jinghaoshe.qspace.pro", "com.jinghaoshe.qspace"]
        )
        XCTAssertTrue(FileManagerKind.favorite.bundleIdentifiers.isEmpty)
        XCTAssertTrue(FileManagerKind.recent.bundleIdentifiers.isEmpty)

        XCTAssertEqual(FileManagerKind.from(bundleIdentifier: "com.apple.finder"), .finder)
        XCTAssertEqual(FileManagerKind.from(bundleIdentifier: "com.asiafu.bloom"), .bloom)
        XCTAssertEqual(FileManagerKind.from(bundleIdentifier: "com.jinghaoshe.qspace.pro"), .qspace)
        XCTAssertEqual(FileManagerKind.from(bundleIdentifier: "com.jinghaoshe.qspace"), .qspace)
        XCTAssertNil(FileManagerKind.from(bundleIdentifier: "com.unknown.app"))

        XCTAssertTrue(FileManagerKind.finder.isExternalFileManager)
        XCTAssertTrue(FileManagerKind.bloom.isExternalFileManager)
        XCTAssertTrue(FileManagerKind.qspace.isExternalFileManager)
        XCTAssertFalse(FileManagerKind.favorite.isExternalFileManager)
        XCTAssertFalse(FileManagerKind.recent.isExternalFileManager)
    }

    func testFileManagerKindCodableRoundTrip() throws {
        let encoded = try JSONEncoder().encode(FileManagerKind.allCases)
        let decoded = try JSONDecoder().decode([FileManagerKind].self, from: encoded)
        XCTAssertEqual(decoded, FileManagerKind.allCases)
    }

    // MARK: - FolderEntry

    func testFolderEntryNormalizationAndAbbreviation() {
        let trailingSlashURL = URL(fileURLWithPath: "/Users/alice/Projects/FOS///")
        let entry = FolderEntry(url: trailingSlashURL, source: .finder, isActive: true, rank: 0)

        XCTAssertEqual(entry.path, "/Users/alice/Projects/FOS")
        XCTAssertEqual(entry.displayName, "FOS")
        XCTAssertEqual(entry.sourceBundleID, "com.apple.finder")
        XCTAssertEqual(entry.id, "finder::/Users/alice/Projects/FOS")
        XCTAssertTrue(entry.isActive)

        let rootEntry = FolderEntry(url: URL(fileURLWithPath: "/"), source: .qspace)
        XCTAssertEqual(rootEntry.path, "/")
        XCTAssertEqual(rootEntry.displayName, "/")

        XCTAssertEqual(
            FolderEntry.abbreviatePath("/Users/alice/Projects/FOS", homeDirectory: "/Users/alice"),
            "~/Projects/FOS"
        )
        XCTAssertEqual(
            FolderEntry.abbreviatePath("/Users/alice", homeDirectory: "/Users/alice"),
            "~"
        )
        XCTAssertEqual(
            FolderEntry.abbreviatePath("/Users/alice2/Projects", homeDirectory: "/Users/alice"),
            "/Users/alice2/Projects"
        )
    }

    func testFolderEntryMergingSecondarySources() {
        let base = FolderEntry(url: URL(fileURLWithPath: "/tmp/work"), source: .finder, isActive: false, rank: 1)
        let merged = base
            .merging(secondarySource: .qspace, isActive: true)
            .merging(secondarySource: .qspace)
            .merging(secondarySource: .finder)

        XCTAssertEqual(merged.source, .finder)
        XCTAssertEqual(merged.secondarySources, [.qspace])
        XCTAssertEqual(merged.allSources, [.finder, .qspace])
        XCTAssertTrue(merged.isActive)
    }

    // MARK: - OpenSaveDialogInfo & Coordinate Conversion

    func testCoordinateConversionSingleAndMultiMonitor() {
        let primaryHeight: CGFloat = 982

        // Primary display dialog at top-left (100, 120), size (800, 500)
        // Bottom edge in AX = 620 -> bottom edge in AppKit = 982 - 620 = 362
        let axPrimary = CGRect(x: 100, y: 120, width: 800, height: 500)
        let appKitPrimary = ScreenCoordinateConverter.axToAppKit(axPrimary, primaryScreenHeight: primaryHeight)
        XCTAssertEqual(appKitPrimary, CGRect(x: 100, y: 362, width: 800, height: 500))
        XCTAssertEqual(
            ScreenCoordinateConverter.appKitToAX(appKitPrimary, primaryScreenHeight: primaryHeight),
            axPrimary
        )

        // Secondary display stacked ABOVE primary (height 1440, AX y in -1440...0)
        // Dialog at AX (200, -1000, 600, 400): bottom in AX = -600 -> AppKit y = 982 - (-600) = 1582
        let axAbove = CGRect(x: 200, y: -1000, width: 600, height: 400)
        let appKitAbove = ScreenCoordinateConverter.axToAppKit(axAbove, primaryScreenHeight: primaryHeight)
        XCTAssertEqual(appKitAbove, CGRect(x: 200, y: 1582, width: 600, height: 400))
        XCTAssertEqual(
            ScreenCoordinateConverter.appKitToAX(appKitAbove, primaryScreenHeight: primaryHeight),
            axAbove
        )

        // Secondary display stacked BELOW primary (AX y >= 982)
        // Dialog at AX (50, 1100, 700, 450): bottom in AX = 1550 -> AppKit y = 982 - 1550 = -568
        let axBelow = CGRect(x: 50, y: 1100, width: 700, height: 450)
        let appKitBelow = ScreenCoordinateConverter.axToAppKit(axBelow, primaryScreenHeight: primaryHeight)
        XCTAssertEqual(appKitBelow, CGRect(x: 50, y: -568, width: 700, height: 450))
        XCTAssertEqual(
            ScreenCoordinateConverter.appKitToAX(appKitBelow, primaryScreenHeight: primaryHeight),
            axBelow
        )
    }

    func testOpenSaveDialogInfoFactoryAndIdentity() {
        let info = OpenSaveDialogInfo.fromAXFrame(
            pid: 1234,
            hostAppPID: 1234,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            axFrame: CGRect(x: 100, y: 200, width: 600, height: 400),
            primaryScreenHeight: 1000,
            windowNumber: 9876,
            title: "存储",
            isSheet: true,
            isPowerboxPanel: true
        )

        XCTAssertEqual(info.frame, CGRect(x: 100, y: 400, width: 600, height: 400))
        XCTAssertEqual(info.axFrame(primaryScreenHeight: 1000), CGRect(x: 100, y: 200, width: 600, height: 400))
        XCTAssertEqual(info.dialogIdentifier, "pid:1234:win:9876")
        XCTAssertTrue(info.isSheet)
        XCTAssertTrue(info.isPowerboxPanel)
    }

    // MARK: - FOSSettings

    func testFOSSettingsDefaultsPersistenceAndNotifications() {
        let suiteName = "net.lesir.fos.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let settings = FOSSettings(
            userDefaults: defaults,
            notificationCenter: center,
            syncLaunchAtLoginWithSystem: false
        )

        // Check defaults
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(settings.enabledFileManagers, FileManagerKind.defaultEnabled)
        XCTAssertEqual(settings.barWidthMode, .matchDialog)
        XCTAssertEqual(settings.barVerticalOffset, 6.0)
        XCTAssertEqual(settings.maxVisibleRows, 8)
        XCTAssertTrue(settings.showFavorites)
        XCTAssertTrue(settings.favoritePaths.isEmpty)
        XCTAssertFalse(settings.launchAtLogin)
        XCTAssertEqual(settings.activationHotkey, .default)
        XCTAssertEqual(settings.activationHotkey.displayString, "⌃⌥G")

        // Observe change broadcasts (Sendable-safe box for Swift 6 strict concurrency)
        final class KeyRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var keys: [String] = []
            func append(_ key: String) { lock.withLock { keys.append(key) } }
            func snapshot() -> [String] { lock.withLock { keys } }
        }
        let recorder = KeyRecorder()
        let observer = center.addObserver(forName: .fosSettingsDidChange, object: settings, queue: nil) { note in
            if let key = note.userInfo?[FOSSettings.changedKeyUserInfoKey] as? String {
                recorder.append(key)
            }
        }
        defer { center.removeObserver(observer) }

        settings.isEnabled = false
        settings.barWidthMode = .wide
        settings.barVerticalOffset = 12
        settings.maxVisibleRows = 50 // clamped to 20
        settings.setSource(.bloom, enabled: false)
        settings.addFavorite(URL(fileURLWithPath: "/Users/test/Docs/"))
        settings.recordRecent(URL(fileURLWithPath: "/Users/test/Downloads"))
        settings.recordRecent(URL(fileURLWithPath: "/Users/test/Desktop"))
        settings.recordRecent(URL(fileURLWithPath: "/Users/test/Downloads/")) // moves to front

        XCTAssertFalse(settings.isEnabled)
        XCTAssertEqual(settings.barWidthMode, .wide)
        XCTAssertEqual(settings.barVerticalOffset, 12)
        XCTAssertEqual(settings.maxVisibleRows, 20)
        XCTAssertFalse(settings.enabledFileManagers.contains(.bloom))
        XCTAssertEqual(settings.favoritePaths, ["/Users/test/Docs"])
        XCTAssertTrue(settings.isFavorite(URL(fileURLWithPath: "/Users/test/Docs")))
        XCTAssertEqual(settings.recentPaths, ["/Users/test/Downloads", "/Users/test/Desktop"])
        let changedKeys = recorder.snapshot()
        XCTAssertTrue(changedKeys.contains(FOSSettings.SettingKey.isEnabled.rawValue))
        XCTAssertTrue(changedKeys.contains(FOSSettings.SettingKey.favoritePaths.rawValue))

        // Verify persistence across new FOSSettings instance using same UserDefaults suite
        let reloaded = FOSSettings(
            userDefaults: defaults,
            notificationCenter: center,
            syncLaunchAtLoginWithSystem: false
        )
        XCTAssertFalse(reloaded.isEnabled)
        XCTAssertEqual(reloaded.barWidthMode, .wide)
        XCTAssertEqual(reloaded.maxVisibleRows, 20)
        XCTAssertEqual(reloaded.favoritePaths, ["/Users/test/Docs"])

        // Toggle favorite removes it
        XCTAssertFalse(settings.toggleFavorite(URL(fileURLWithPath: "/Users/test/Docs")))
        XCTAssertTrue(settings.favoritePaths.isEmpty)

        // Reset restores defaults
        settings.resetToDefaults()
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(settings.barWidthMode, .matchDialog)
        XCTAssertEqual(settings.maxVisibleRows, 8)
    }

    func testBarWidthModeResolution() {
        XCTAssertEqual(BarWidthMode.matchDialog.resolvedWidth(forDialogWidth: 620), 620)
        XCTAssertEqual(BarWidthMode.matchDialog.resolvedWidth(forDialogWidth: 200), 400)
        XCTAssertEqual(BarWidthMode.matchDialog.resolvedWidth(forDialogWidth: 1200), 860)
        XCTAssertEqual(BarWidthMode.compact.resolvedWidth(forDialogWidth: 700), 460)
        XCTAssertEqual(BarWidthMode.wide.resolvedWidth(forDialogWidth: 400), 640)
    }

    func testPlaceholderFolderAggregatorReturnsFavoritesAndRecents() async {
        let aggregator = PlaceholderFolderAggregator()
        let fav = URL(fileURLWithPath: "/tmp/fav")
        let recent = URL(fileURLWithPath: "/tmp/recent")

        let entries = await aggregator.fetchAllFolders(
            enabledKinds: [.favorite, .recent],
            favorites: [fav],
            recents: [fav, recent]
        )

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].source, .favorite)
        XCTAssertEqual(entries[0].path, "/tmp/fav")
        XCTAssertEqual(entries[1].source, .recent)
        XCTAssertEqual(entries[1].path, "/tmp/recent")
    }

    @MainActor
    func testAppDependenciesMakeDefaultWiresConcreteModules() {
        let suiteName = "net.lesir.fos.tests.wiring.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let deps = AppDependencies.makeDefault(settings: settings)

        XCTAssertTrue(deps.dialogTracker is DialogMonitor)
        XCTAssertTrue(deps.dialogNavigator is DialogNavigator)
        XCTAssertTrue(deps.folderAggregator is ProviderAggregator)
        XCTAssertTrue(deps.quickJumpBar is QuickJumpBarController)
        XCTAssertTrue(deps.statusBar is StatusBarController)
        XCTAssertTrue(deps.preferences is PreferencesWindowController)
        XCTAssertEqual(deps.folderAggregator.providers.map(\.kind), [.finder, .bloom, .qspace])
    }

    @MainActor
    func testGlobalHotkeyManagerCarbonModifierConversion() {
        let flags = GlobalHotkeyManager.carbonModifierFlags(from: [.control, .option, .command, .shift])
        XCTAssertNotEqual(flags, 0)
        XCTAssertEqual(GlobalHotkeyManager.carbonModifierFlags(from: []), 0)
    }

    @MainActor
    func testGlobalHotkeyManagerRegisterAndDeinitCleansUpSafely() {
        weak var weakManager: GlobalHotkeyManager?
        autoreleasepool {
            let manager = GlobalHotkeyManager()
            weakManager = manager
            manager.register(hotkey: .default) {}
            // Leaving scope without manual unregister() exercises deinit teardown.
        }
        XCTAssertNil(weakManager)
    }

    @MainActor
    func testAppDelegateBuildMainMenuHasEditAndWindowShortcuts() {
        let menu = AppDelegate.buildMainMenu()
        XCTAssertEqual(menu.items.count, 3)

        let editMenu = menu.items[1].submenu
        XCTAssertEqual(editMenu?.title, "Edit")
        let editShortcuts = Set((editMenu?.items ?? []).map { "\($0.keyEquivalent)|\($0.keyEquivalentModifierMask.rawValue)" })
        XCTAssertTrue((editMenu?.items ?? []).contains { $0.keyEquivalent == "a" && $0.action == #selector(NSText.selectAll(_:)) })
        XCTAssertTrue((editMenu?.items ?? []).contains { $0.keyEquivalent == "c" && $0.action == #selector(NSText.copy(_:)) })
        XCTAssertTrue((editMenu?.items ?? []).contains { $0.keyEquivalent == "v" && $0.action == #selector(NSText.paste(_:)) })
        XCTAssertTrue((editMenu?.items ?? []).contains { $0.keyEquivalent == "x" && $0.action == #selector(NSText.cut(_:)) })
        XCTAssertTrue((editMenu?.items ?? []).contains { $0.keyEquivalent == "z" && $0.action == Selector(("undo:")) })
        XCTAssertTrue((editMenu?.items ?? []).contains {
            $0.keyEquivalent == "z"
                && $0.keyEquivalentModifierMask.contains([.command, .shift])
                && $0.action == Selector(("redo:"))
        })
        XCTAssertFalse(editShortcuts.isEmpty)

        let windowMenu = menu.items[2].submenu
        XCTAssertEqual(windowMenu?.title, "Window")
        XCTAssertTrue((windowMenu?.items ?? []).contains { $0.keyEquivalent == "w" && $0.action == #selector(NSWindow.performClose(_:)) })
    }

    @MainActor
    func testAppDelegateRejectsReentrantRapidClicksAndPreventsCancellationErrorToast() async {
        final class ControlledTracker: DialogTracking {
            weak var delegate: (any DialogTrackingDelegate)?
            var activeDialog: OpenSaveDialogInfo?
            var isRunning: Bool = false
            var isAccessibilityTrusted: Bool = true
            @discardableResult func requestAccessibilityPermission() -> Bool { true }
            func start() { isRunning = true }
            func stop() { isRunning = false }
            func refreshNow() {}
        }

        final class RecordingBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            var statusMessages: [(message: String?, isError: Bool)] = []
            var hideCallCount: Int = 0
            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) {}
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) {}
            func setStatusMessage(_ message: String?, isError: Bool) {
                statusMessages.append((message, isError))
            }
            func focusSearchField() {}
            func hide() {
                isVisible = false
                hideCallCount += 1
            }
        }

        final class GatedNavigator: DialogNavigating, @unchecked Sendable {
            private let lock = NSLock()
            private var callURLs: [URL] = []
            private var continuation: CheckedContinuation<Void, Error>?

            var recordedURLs: [URL] { lock.withLock { callURLs } }

            func navigate(dialog: OpenSaveDialogInfo, to url: URL) async throws {
                lock.withLock { callURLs.append(url) }
                try await withCheckedThrowingContinuation { cont in
                    lock.withLock { continuation = cont }
                }
            }

            func finish(with result: Result<Void, Error>) {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let c = continuation
                    continuation = nil
                    return c
                }
                switch result {
                case .success: cont?.resume()
                case .failure(let error): cont?.resume(throwing: error)
                }
            }
        }

        let suiteName = "net.lesir.fos.tests.reentrancy.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let tracker = ControlledTracker()
        let bar = RecordingBar()
        let navigator = GatedNavigator()

        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: navigator,
            folderAggregator: PlaceholderFolderAggregator(),
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(dependencies: deps)

        let dialog = OpenSaveDialogInfo(
            pid: 4242,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 480)
        )
        tracker.activeDialog = dialog
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        XCTAssertTrue(bar.isVisible)

        let entryA = FolderEntry(url: URL(fileURLWithPath: "/tmp/folderA"), source: .finder)
        let entryB = FolderEntry(url: URL(fileURLWithPath: "/tmp/folderB"), source: .finder)

        // Rapid double click / re-entrant selection while navigation A is still in flight
        appDelegate.quickJumpBar(bar, didSelectEntry: entryA)
        appDelegate.quickJumpBar(bar, didSelectEntry: entryB)

        // Let the first Task enter navigator.navigate
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(navigator.recordedURLs.map(\.path), ["/tmp/folderA"])
        XCTAssertFalse(bar.statusMessages.contains { $0.isError })

        // Complete first navigation cleanly
        navigator.finish(with: .success(()))
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(bar.statusMessages.contains { $0.isError })
        XCTAssertTrue(bar.isVisible)

        // Subsequent click after completion is accepted
        appDelegate.quickJumpBar(bar, didSelectEntry: entryB)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(navigator.recordedURLs.map(\.path), ["/tmp/folderA", "/tmp/folderB"])
        navigator.finish(with: .success(()))
        try? await Task.sleep(nanoseconds: 30_000_000)
    }

    @MainActor
    func testAppDelegateHidesOrphanFloatingBarWhenDialogClosesDuringNavigation() async {
        final class ControlledTracker: DialogTracking {
            weak var delegate: (any DialogTrackingDelegate)?
            var activeDialog: OpenSaveDialogInfo?
            var isRunning: Bool = false
            var isAccessibilityTrusted: Bool = true
            var refreshNowCallCount: Int = 0
            @discardableResult func requestAccessibilityPermission() -> Bool { true }
            func start() { isRunning = true }
            func stop() { isRunning = false }
            func refreshNow() { refreshNowCallCount += 1 }
        }

        final class RecordingBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) {}
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) {}
            func setStatusMessage(_ message: String?, isError: Bool) {}
            func focusSearchField() {}
            func hide() { isVisible = false }
        }

        final class GatedNavigator: DialogNavigating, @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?

            func navigate(dialog: OpenSaveDialogInfo, to url: URL) async throws {
                try await withCheckedThrowingContinuation { cont in
                    lock.withLock { continuation = cont }
                }
            }

            func finish(with result: Result<Void, Error>) {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let c = continuation
                    continuation = nil
                    return c
                }
                switch result {
                case .success: cont?.resume()
                case .failure(let error): cont?.resume(throwing: error)
                }
            }
        }

        let suiteName = "net.lesir.fos.tests.orphan.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let tracker = ControlledTracker()
        let bar = RecordingBar()
        let navigator = GatedNavigator()

        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: navigator,
            folderAggregator: PlaceholderFolderAggregator(),
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(dependencies: deps)

        let dialog = OpenSaveDialogInfo(
            pid: 5151,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            frame: CGRect(x: 100, y: 200, width: 700, height: 480)
        )
        tracker.activeDialog = dialog
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        XCTAssertTrue(bar.isVisible)

        // Start navigation
        let entry = FolderEntry(url: URL(fileURLWithPath: "/tmp/target"), source: .finder)
        appDelegate.quickJumpBar(bar, didSelectEntry: entry)
        try? await Task.sleep(nanoseconds: 25_000_000)

        // Simulate dialog closing while navigation is in progress:
        // DialogMonitor clears activeDialog and notifies dialogDidDisappear (suppressed during navigation).
        tracker.activeDialog = nil
        appDelegate.dialogTracker(tracker, dialogDidDisappear: dialog)
        XCTAssertTrue(bar.isVisible, "Transient disappear is suppressed while navigating")

        // Now navigation completes (test error case too on second cycle)
        navigator.finish(with: .success(()))
        try? await Task.sleep(nanoseconds: 35_000_000)

        XCTAssertGreaterThanOrEqual(tracker.refreshNowCallCount, 1)
        XCTAssertFalse(bar.isVisible, "Floating bar must hide after navigation succeeds when dialog is already gone")

        // Verify error path also cleans up orphan bar when dialog closed during navigation
        tracker.activeDialog = dialog
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        XCTAssertTrue(bar.isVisible)

        appDelegate.quickJumpBar(bar, didSelectEntry: entry)
        try? await Task.sleep(nanoseconds: 25_000_000)
        tracker.activeDialog = nil
        appDelegate.dialogTracker(tracker, dialogDidDisappear: dialog)
        navigator.finish(with: .failure(DialogNavigationError.dialogNoLongerActive))
        try? await Task.sleep(nanoseconds: 35_000_000)

        XCTAssertFalse(bar.isVisible, "Floating bar must hide after navigation fails when dialog is already gone")
    }

    @MainActor
    func testAppDelegateRefreshesFoldersWhenAutomationPermissionResolves() async {
        _ = NSApplication.shared

        final class DynamicAggregator: FolderAggregating, @unchecked Sendable {
            let providers: [any FileManagerProvider] = []
            private let lock = NSLock()
            private var entriesToReturn: [FolderEntry] = []
            private var fetchCount: Int = 0

            func setEntries(_ entries: [FolderEntry]) {
                lock.withLock { entriesToReturn = entries }
            }

            var totalFetchCount: Int {
                lock.withLock { fetchCount }
            }

            func fetchAllFolders(
                enabledKinds: Set<FileManagerKind>,
                favorites: [URL],
                recents: [URL]
            ) async -> [FolderEntry] {
                lock.withLock {
                    fetchCount += 1
                    return entriesToReturn
                }
            }
        }

        final class CapturingBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            var lastUpdatedEntries: [ScoredFolderEntry] = []
            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
                lastUpdatedEntries = entries
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) { lastUpdatedEntries = entries }
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) {}
            func setStatusMessage(_ message: String?, isError: Bool) {}
            func focusSearchField() {}
            func hide() { isVisible = false }
        }

        let suiteName = "net.lesir.fos.tests.automation.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let tracker = PlaceholderDialogTracker()
        let aggregator = DynamicAggregator()
        let bar = CapturingBar()
        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: PlaceholderDialogNavigator(),
            folderAggregator: aggregator,
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(dependencies: deps)
        let launchNote = Notification(name: NSApplication.didFinishLaunchingNotification)
        appDelegate.applicationDidFinishLaunching(launchNote)
        defer { appDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        try? await Task.sleep(nanoseconds: 50_000_000)
        let initialFetches = aggregator.totalFetchCount
        XCTAssertGreaterThanOrEqual(initialFetches, 1)
        XCTAssertTrue(bar.lastUpdatedEntries.isEmpty)

        // Simulate macOS Automation TCC consent completing with noErr
        let finderEntry = FolderEntry(url: URL(fileURLWithPath: "/tmp/resolved-finder", isDirectory: true), source: .finder)
        aggregator.setEntries([finderEntry])
        NotificationCenter.default.post(
            name: .fosAutomationPermissionDidResolve,
            object: nil,
            userInfo: [
                AppleScriptExecutor.consentBundleIdentifierUserInfoKey: "com.apple.finder",
                AppleScriptExecutor.consentStatusUserInfoKey: 0
            ]
        )

        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertGreaterThan(aggregator.totalFetchCount, initialFetches)
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/resolved-finder"])
    }

    @MainActor
    func testAppDelegateDialogAppearForceRefreshesBypassingLongAggregatorCache() async {
        final class MutableProvider: FileManagerProvider, @unchecked Sendable {
            let kind: FileManagerKind
            let isInstalled = true
            let isRunning = true
            private let lock = NSLock()
            private var _entries: [FolderEntry]
            private var _fetchCount = 0

            init(kind: FileManagerKind, entries: [FolderEntry]) {
                self.kind = kind
                self._entries = entries
            }

            func setEntries(_ entries: [FolderEntry]) {
                lock.withLock { _entries = entries }
            }

            var fetchCount: Int { lock.withLock { _fetchCount } }

            func fetchOpenFolders() async -> [FolderEntry] {
                lock.withLock {
                    _fetchCount += 1
                    return _entries
                }
            }
        }

        final class CapturingBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            var lastUpdatedEntries: [ScoredFolderEntry] = []
            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
                lastUpdatedEntries = entries
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) { lastUpdatedEntries = entries }
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) {}
            func setStatusMessage(_ message: String?, isError: Bool) {}
            func focusSearchField() {}
            func hide() { isVisible = false }
        }

        let suiteName = "net.lesir.fos.tests.forcerefresh.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let finder = MutableProvider(
            kind: .finder,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/tmp/stale-finder", isDirectory: true), source: .finder, isActive: true)]
        )
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1_700_000_000)
            func now() -> Date { lock.withLock { value } }
            func advance(by seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
        }
        let clock = ClockBox()

        // Intentionally long 30s TTL cache with 1.0s smart freshness window:
        // verifies Seam A (`dialogDidAppear` uses `forceRefresh: false`, manual refresh uses `forceRefresh: true`).
        let aggregator = ProviderAggregator(
            providers: [finder],
            cacheTTL: 30.0,
            freshRefreshWindow: 1.0,
            now: { clock.now() },
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: nil,
            distributedNotificationCenter: nil
        )
        _ = await aggregator.fetchAllFolders(enabledKinds: settings.effectiveEnabledSources, favorites: [], recents: [])
        XCTAssertEqual(finder.fetchCount, 1)

        let tracker = PlaceholderDialogTracker()
        let bar = CapturingBar()
        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: PlaceholderDialogNavigator(),
            folderAggregator: aggregator,
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(
            dependencies: deps,
            liveRefreshInterval: 10.0,
            screenLockChecker: { false }
        )
        defer { appDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let dialog = OpenSaveDialogInfo(
            pid: 7001,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 480)
        )

        // 1. Clean & < 1.0s fresh: dialogDidAppear skips redundant live AE burst cleanly (0 extra fetches).
        clock.advance(by: 0.3)
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(finder.fetchCount, 1, "Clean & <1.0s fresh provider must skip redundant live AE on dialogDidAppear")
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/stale-finder"])

        // 2. Dirty within < 1.0s & 30s TTL: dialogDidAppear queries live immediately.
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/dirty-finder", isDirectory: true), source: .finder, isActive: true)
        ])
        aggregator.markDirty(.finder)
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(finder.fetchCount, 2, "Dirty provider must refresh live on dialogDidAppear bypassing 30s TTL")
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/dirty-finder"])

        // 3. Clean & >= 1.0s stale (still well inside 30s TTL): dialogDidAppear bypasses 30s TTL and refreshes live.
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/fresh-finder", isDirectory: true), source: .finder, isActive: true)
        ])
        clock.advance(by: 1.2)
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(finder.fetchCount, 3, "Stale (>=1.0s) provider must bypass 30s TTL cache on dialogDidAppear")
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/fresh-finder"])

        // 4. Manual refresh while clean & < 1.0s fresh: forceRefresh: true ALWAYS queries live.
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/manual-finder", isDirectory: true), source: .finder, isActive: true)
        ])
        clock.advance(by: 0.1)
        appDelegate.quickJumpBarDidRequestRefresh(bar)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(finder.fetchCount, 4, "Manual refresh must pass forceRefresh: true and query live even when <1.0s fresh")
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/manual-finder"])
    }

    @MainActor
    func testAppDelegatePreservesNavigationErrorToastWhenDialogReconcilesAfterFailure() async {
        final class ReEmittingTracker: DialogTracking {
            weak var delegate: (any DialogTrackingDelegate)?
            var activeDialog: OpenSaveDialogInfo?
            var isRunning: Bool = true
            var isAccessibilityTrusted: Bool = true
            var dialogToReEmit: OpenSaveDialogInfo?

            func requestAccessibilityPermission() -> Bool { true }
            func start() { isRunning = true }
            func stop() { isRunning = false }
            func refreshNow() {
                if let dialog = dialogToReEmit {
                    activeDialog = dialog
                    delegate?.dialogTracker(self, dialogDidAppear: dialog)
                }
            }
        }

        struct FailingNavigator: DialogNavigating {
            func navigate(dialog: OpenSaveDialogInfo, to url: URL) async throws {
                throw DialogNavigationError.goToSheetDidNotAppear
            }
        }

        final class ToastSpyBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            var lastStatusMessage: String?
            var lastStatusIsError: Bool = false

            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) {}
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) {}
            func setStatusMessage(_ message: String?, isError: Bool) {
                lastStatusMessage = message
                lastStatusIsError = isError
            }
            func focusSearchField() {}
            func hide() { isVisible = false }
        }

        let suiteName = "net.lesir.fos.tests.naverr.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let tracker = ReEmittingTracker()
        let bar = ToastSpyBar()
        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: FailingNavigator(),
            folderAggregator: PlaceholderFolderAggregator(),
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(dependencies: deps, liveRefreshInterval: 0, screenLockChecker: { false })
        tracker.delegate = appDelegate
        defer { appDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let dialog = OpenSaveDialogInfo(
            pid: 7002,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 480)
        )
        tracker.activeDialog = dialog
        tracker.dialogToReEmit = dialog
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)

        let entry = FolderEntry(url: URL(fileURLWithPath: "/tmp", isDirectory: true), source: .finder)
        appDelegate.quickJumpBar(bar, didSelectEntry: entry)
        try? await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertTrue(bar.lastStatusIsError, "Error toast must not be wiped out by dialog reconciliation after failure")
        XCTAssertNotNil(bar.lastStatusMessage)
    }

    @MainActor
    func testAppDelegateRealTimeLivePollingWorkspaceTriggersDiffNoFlickerAndLifecycle() async {
        final class MutableProvider: FileManagerProvider, @unchecked Sendable {
            let kind: FileManagerKind
            let isInstalled = true
            let isRunning = true
            private let lock = NSLock()
            private var _entries: [FolderEntry]
            private var _fetchCount = 0

            init(kind: FileManagerKind, entries: [FolderEntry]) {
                self.kind = kind
                self._entries = entries
            }

            func setEntries(_ entries: [FolderEntry]) {
                lock.withLock { _entries = entries }
            }

            var fetchCount: Int { lock.withLock { _fetchCount } }

            func fetchOpenFolders() async -> [FolderEntry] {
                lock.withLock {
                    _fetchCount += 1
                    return _entries
                }
            }
        }

        final class CountingBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            var lastUpdatedEntries: [ScoredFolderEntry] = []
            var updateEntriesCount: Int = 0
            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
                lastUpdatedEntries = entries
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) {
                updateEntriesCount += 1
                lastUpdatedEntries = entries
            }
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) {}
            func setStatusMessage(_ message: String?, isError: Bool) {}
            func focusSearchField() {}
            func hide() { isVisible = false }
        }

        final class GatedNavigator: DialogNavigating, @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            func navigate(dialog: OpenSaveDialogInfo, to url: URL) async throws {
                try await withCheckedThrowingContinuation { cont in
                    lock.withLock { continuation = cont }
                }
            }
            func finish() {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume()
            }
        }

        let suiteName = "net.lesir.fos.tests.realtime.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let finder = MutableProvider(
            kind: .finder,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/tmp/alpha-one", isDirectory: true), source: .finder, isActive: true, timestamp: Date())]
        )
        let qspace = MutableProvider(
            kind: .qspace,
            entries: []
        )
        let aggregator = ProviderAggregator(providers: [finder, qspace], cacheTTL: 30.0)
        let tracker = PlaceholderDialogTracker()
        let bar = CountingBar()
        let navigator = GatedNavigator()

        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: navigator,
            folderAggregator: aggregator,
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(
            dependencies: deps,
            liveRefreshInterval: 0.06,
            screenLockChecker: { false }
        )
        defer { appDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let dialog = OpenSaveDialogInfo(
            pid: 8001,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 480)
        )

        // 1. Dialog appears -> live polling loop starts and initial Finder folder loads automatically
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        XCTAssertTrue(appDelegate.isLiveFolderRefreshLoopActive)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/alpha-one"])

        // 2. Unchanged live poll ticks (even with newer timestamps) must NOT trigger redundant UI updates
        let updatesAfterInitial = bar.updateEntriesCount
        let fetchesAfterInitial = finder.fetchCount
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/alpha-one", isDirectory: true), source: .finder, isActive: true, timestamp: Date().addingTimeInterval(5))
        ])
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertGreaterThan(finder.fetchCount, fetchesAfterInitial, "Live polling must keep fetching while bar is visible")
        XCTAssertEqual(bar.updateEntriesCount, updatesAfterInitial, "Identical folder snapshots must not flicker/reload UI")

        // 3. While user has an active search query, Finder + QSpace open new folders -> bar updates automatically preserving query!
        appDelegate.quickJumpBar(bar, didChangeQuery: "alpha")
        XCTAssertEqual(bar.lastUpdatedEntries.map(\.entry.path), ["/tmp/alpha-one"])

        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/alpha-one", isDirectory: true), source: .finder, isActive: true),
            FolderEntry(url: URL(fileURLWithPath: "/tmp/alpha-two", isDirectory: true), source: .finder, isActive: false)
        ])
        qspace.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/alpha-qspace", isDirectory: true), source: .qspace, isActive: true)
        ])

        try? await Task.sleep(nanoseconds: 130_000_000)
        XCTAssertEqual(
            Set(bar.lastUpdatedEntries.map(\.entry.path)),
            Set(["/tmp/alpha-one", "/tmp/alpha-two", "/tmp/alpha-qspace"]),
            "Live polling must push newly opened Finder & QSpace folders automatically while preserving query"
        )

        // 4. Switching away from Finder or back to host app triggers an immediate force-refresh
        appDelegate.quickJumpBar(bar, didChangeQuery: "")
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/switched-finder", isDirectory: true), source: .finder, isActive: true)
        ])
        appDelegate.handleWorkspaceApplicationDeactivated(bundleIdentifier: FinderProvider.bundleIdentifier)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(bar.lastUpdatedEntries.map(\.entry.path).contains("/tmp/switched-finder"))

        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/tmp/reactivated-host", isDirectory: true), source: .finder, isActive: true)
        ])
        appDelegate.handleWorkspaceApplicationActivated(bundleIdentifier: "com.apple.TextEdit", processIdentifier: dialog.pid)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(bar.lastUpdatedEntries.map(\.entry.path).contains("/tmp/reactivated-host"))

        // 5. While navigation is in progress, live polling pauses completely
        let entry = FolderEntry(url: URL(fileURLWithPath: "/tmp/reactivated-host", isDirectory: true), source: .finder)
        appDelegate.quickJumpBar(bar, didSelectEntry: entry)
        try? await Task.sleep(nanoseconds: 25_000_000)
        let fetchesDuringNavStart = finder.fetchCount
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(finder.fetchCount, fetchesDuringNavStart, "Live polling must pause while navigation is in progress")
        navigator.finish()
        try? await Task.sleep(nanoseconds: 35_000_000)

        // 6. Hiding/disappearing stops the live polling loop cleanly (zero background polling when hidden)
        appDelegate.dialogTracker(tracker, dialogDidDisappear: dialog)
        XCTAssertFalse(appDelegate.isLiveFolderRefreshLoopActive)
        let fetchesAfterHide = finder.fetchCount
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(finder.fetchCount, fetchesAfterHide, "Polling must stop completely when floating bar is hidden")
    }

    @MainActor
    func testAppDelegateZeroSpinnerPrewarmedDisplayAndCoalescedActivationWithoutCancellation() async {
        final class DelayedCountingProvider: FileManagerProvider, @unchecked Sendable {
            let kind: FileManagerKind
            let isInstalled = true
            let isRunning = true
            private let delayNanoseconds: UInt64
            private let lock = NSLock()
            private var _entries: [FolderEntry]
            private var _fetchCount = 0
            private var _cancelledCount = 0

            init(kind: FileManagerKind, delayNanoseconds: UInt64, entries: [FolderEntry]) {
                self.kind = kind
                self.delayNanoseconds = delayNanoseconds
                self._entries = entries
            }

            var fetchCount: Int { lock.withLock { _fetchCount } }
            var cancelledCount: Int { lock.withLock { _cancelledCount } }

            func fetchOpenFolders() async -> [FolderEntry] {
                lock.withLock { _fetchCount += 1 }
                if delayNanoseconds > 0 {
                    do {
                        try await Task.sleep(nanoseconds: delayNanoseconds)
                    } catch {
                        lock.withLock { _cancelledCount += 1 }
                        return []
                    }
                }
                if Task.isCancelled {
                    lock.withLock { _cancelledCount += 1 }
                    return []
                }
                return lock.withLock { _entries }
            }
        }

        final class LoadingSpyBar: QuickJumpBarControlling {
            weak var delegate: (any QuickJumpBarDelegate)?
            var isVisible: Bool = false
            var currentQuery: String = ""
            var shownEntriesOnAppear: [ScoredFolderEntry] = []
            var loadingHistory: [Bool] = []

            func show(attachedTo dialog: OpenSaveDialogInfo, entries: [ScoredFolderEntry], query: String) {
                isVisible = true
                currentQuery = query
                shownEntriesOnAppear = entries
            }
            func updatePosition(for dialog: OpenSaveDialogInfo) {}
            func updateEntries(_ entries: [ScoredFolderEntry]) { shownEntriesOnAppear = entries }
            func updateFavoritePaths(_ favoritePaths: Set<String>) {}
            func setLoading(_ isLoading: Bool) { loadingHistory.append(isLoading) }
            func setStatusMessage(_ message: String?, isError: Bool) {}
            func focusSearchField() {}
            func hide() { isVisible = false }
        }

        let suiteName = "net.lesir.fos.tests.prewarmed.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let finder = DelayedCountingProvider(
            kind: .finder,
            delayNanoseconds: 40_000_000,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/tmp/prewarmed-finder", isDirectory: true), source: .finder, isActive: true)]
        )
        let qspace = DelayedCountingProvider(
            kind: .qspace,
            delayNanoseconds: 40_000_000,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/tmp/prewarmed-qspace", isDirectory: true), source: .qspace, isActive: true)]
        )
        let aggregator = ProviderAggregator(providers: [finder, qspace], cacheTTL: 10.0)

        // Warm aggregator once (simulates launch / proactive background FileManagerAXWatcher warm store)
        _ = await aggregator.refreshAllFolders(enabledKinds: settings.effectiveEnabledSources, favorites: [], recents: [])
        XCTAssertEqual(finder.fetchCount, 1)
        XCTAssertEqual(qspace.fetchCount, 1)

        let tracker = PlaceholderDialogTracker()
        let bar = LoadingSpyBar()
        let deps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: tracker,
            dialogNavigator: PlaceholderDialogNavigator(),
            folderAggregator: aggregator,
            quickJumpBar: bar,
            statusBar: PlaceholderStatusBarController(),
            preferences: PlaceholderPreferencesController()
        )
        let appDelegate = AppDelegate(
            dependencies: deps,
            liveRefreshInterval: 0,
            screenLockChecker: { false }
        )
        defer { appDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        let dialog = OpenSaveDialogInfo(
            pid: ProcessInfo.processInfo.processIdentifier,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 480)
        )

        // Measure synchronous dialogDidAppear latency: must render BOTH Finder & QSpace folders in < 5ms with ZERO loading spinner!
        let t0 = CFAbsoluteTimeGetCurrent()
        appDelegate.dialogTracker(tracker, dialogDidAppear: dialog)
        let appearMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        XCTAssertLessThan(appearMs, 5.0, "dialogDidAppear must display pre-warmed folders instantaneously (< 5ms)")
        XCTAssertEqual(
            Set(bar.shownEntriesOnAppear.map(\.entry.path)),
            Set(["/tmp/prewarmed-finder", "/tmp/prewarmed-qspace"]),
            "Both Finder and QSpace folders must be present immediately on frame 0 without awaiting async IPC"
        )
        XCTAssertFalse(bar.loadingHistory.contains(true), "Pre-warmed display must never flash setLoading(true)")

        // Simulate immediate app-activation & file-manager-deactivation burst right after dialog opens:
        // must coalesce cleanly WITHOUT cancelling the in-flight verification refresh!
        appDelegate.handleWorkspaceApplicationActivated(
            bundleIdentifier: "net.lesir.fos",
            processIdentifier: ProcessInfo.processInfo.processIdentifier
        )
        appDelegate.handleWorkspaceApplicationDeactivated(bundleIdentifier: FinderProvider.bundleIdentifier)

        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(finder.cancelledCount, 0, "Activation bursts must coalesce without cancelling in-flight provider fetches")
        XCTAssertEqual(qspace.cancelledCount, 0, "Activation bursts must coalesce without cancelling in-flight provider fetches")
    }

    func testDialogNavigatorRoutesOwnPIDGoToInspectionToMainThreadAndBlocksOffMainSelfAX() async throws {
        let ownPID = ProcessInfo.processInfo.processIdentifier

        // 1. Off-main-thread AccessibilityHelper calls against `ownPID` must refuse safely instead of
        //    entering HIServices in-process `_os_nospin_lock` off `@MainActor`.
        let offMainResult = await Task.detached { () -> (Bool, AXError, AXError) in
            let selfApp = AccessibilityHelper.applicationElement(pid: ownPID)
            let copiedIsNil = (AccessibilityHelper.copyAttribute(selfApp, AXAttributeName.windows) == nil)
            let setErr = AccessibilityHelper.setBoolAttribute(selfApp, AXAttributeName.main, value: true)
            let actErr = AccessibilityHelper.performAction(selfApp, AXActionName.raise)
            return (copiedIsNil, setErr, actErr)
        }.value

        XCTAssertTrue(offMainResult.0, "Off-main-thread self-PID copyAttribute must short-circuit to nil")
        XCTAssertEqual(offMainResult.1, .cannotComplete, "Off-main-thread self-PID setBoolAttribute must return .cannotComplete")
        XCTAssertEqual(offMainResult.2, .cannotComplete, "Off-main-thread self-PID performAction must return .cannotComplete")

        // 2. DialogNavigator targeting `hostPID == ownPID` must dispatch every `GoToUIInspecting` call on the main thread.
        final class ThreadCheckingInspector: GoToUIInspecting, @unchecked Sendable {
            private let lock = NSLock()
            private var mainThreadFlags: [Bool] = []
            private var inspectCall = 0

            var allRanOnMainThread: Bool {
                lock.withLock { !mainThreadFlags.isEmpty && mainThreadFlags.allSatisfy { $0 } }
            }

            func inspect(hostPID: pid_t, dialog: OpenSaveDialogInfo) -> GoToUIState {
                let onMain = Thread.isMainThread
                let idx = lock.withLock { () -> Int in
                    mainThreadFlags.append(onMain)
                    inspectCall += 1
                    return inspectCall
                }
                // 1st inspect: closed -> 2nd inspect (after Cmd+Shift+G): open -> 3rd inspect (after Return): closed
                if idx == 2 {
                    return .open(hasPathField: true)
                }
                return .closed
            }

            func focusPathTextField(hostPID: pid_t, dialog: OpenSaveDialogInfo) -> Bool {
                lock.withLock { mainThreadFlags.append(Thread.isMainThread) }
                return true
            }

            func raiseDialog(hostPID: pid_t, dialog: OpenSaveDialogInfo) -> Bool {
                lock.withLock { mainThreadFlags.append(Thread.isMainThread) }
                return true
            }
        }

        struct NoOpKeyPoster: KeyEventPosting {
            func postKeyChord(_ chord: SyntheticKeyChord) throws {}
        }
        struct InstantSleeper: NavigationSleeper {
            func sleep(for duration: Duration) async throws {}
        }
        struct AlwaysActiveActivator: HostAppActivating {
            @MainActor func activateHostApplication(pid: pid_t) -> Bool { true }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fos-selfnav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pbName = NSPasteboard.Name("net.lesir.fos.test.selfnav.\(UUID().uuidString)")
        let inspector = ThreadCheckingInspector()
        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: NoOpKeyPoster(),
            pasteboard: AppKitPasteboardController(pasteboardName: pbName),
            goToInspector: inspector,
            hostActivator: AlwaysActiveActivator(),
            sleeper: InstantSleeper()
        )

        let ownDialog = OpenSaveDialogInfo(
            pid: ownPID,
            hostAppPID: ownPID,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 100, width: 800, height: 450),
            isPowerboxPanel: true
        )

        try await navigator.navigate(dialog: ownDialog, to: tempDir)
        XCTAssertTrue(inspector.allRanOnMainThread, "Every GoToUIInspecting call for ownPID must execute on @MainActor")
    }

    @MainActor
    func testFolderCellViewAccessibilityPerformPressActivatesEntry() {
        let cell = FolderCellView(frame: NSRect(x: 0, y: 0, width: 520, height: 44))
        let entry = FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/code/fos"), source: .qspace, isActive: true)
        cell.configure(
            with: ScoredFolderEntry(entry: entry, score: 100),
            rowIndex: 0,
            isFavorite: false,
            isSelected: false,
            isHovered: false
        )

        var activatedPath: String?
        cell.onActivateEntry = { selected in
            activatedPath = selected.path
        }

        XCTAssertTrue(cell.accessibilityPerformPress())
        XCTAssertEqual(activatedPath, "/Users/lesir/code/fos")
    }
}
