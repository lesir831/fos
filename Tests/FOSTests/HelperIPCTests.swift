import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import FOS

final class HelperIPCTests: XCTestCase {
    func testHelperModeParsingCoversAllSixEphemeralModes() {
        XCTAssertNil(FOSHelperMode.parse(arguments: ["/Applications/FOS.app/Contents/MacOS/FOS"]))
        XCTAssertNil(FOSHelperMode.parse(arguments: ["FOS", "--unknown-flag"]))
        XCTAssertEqual(FOSHelperMode.parse(arguments: ["FOS", "--helper-open-dialog"]), .openDialog)
        XCTAssertEqual(FOSHelperMode.parse(arguments: ["FOS", "--helper-save-dialog"]), .saveDialog)
        XCTAssertEqual(FOSHelperMode.parse(arguments: ["FOS", "--helper-pick-folder"]), .pickFolder)
        XCTAssertEqual(FOSHelperMode.parse(arguments: ["FOS", "--helper-preferences"]), .preferences)
        XCTAssertEqual(FOSHelperMode.parse(arguments: ["FOS", "--helper-floating-bar"]), .floatingBar)
        XCTAssertEqual(FOSHelperMode.parse(arguments: ["FOS", "--helper-status-menu"]), .statusMenu)
    }

    func testScoredFolderEntryIPCRoundTripPreservesASCIIAndCJKMatchRanges() throws {
        let matcher = FuzzyMatcher()
        let entry = FolderEntry(
            url: URL(fileURLWithPath: "/Users/test/Documents/设计文档_FOS项目", isDirectory: true),
            source: .qspace,
            sourceBundleID: "com.jinghaoshe.qspace.pro",
            windowTitle: "设计文档_FOS项目",
            isActive: true,
            rank: 0,
            secondarySources: [.finder, .favorite]
        )

        let scored = try XCTUnwrap(matcher.score(entry: entry, query: "设计 fos"))
        XCTAssertFalse(scored.displayNameMatchedRanges.isEmpty)
        XCTAssertFalse(scored.abbreviatedPathMatchedRanges.isEmpty)

        let dto = IPCScoredFolderEntry(scored)
        let encoded = try XCTUnwrap(FOSJSONLineCodec.encodeLine(dto))
        let decodedDTO = try XCTUnwrap(FOSJSONLineCodec.decodeLine(IPCScoredFolderEntry.self, from: encoded))
        let roundTripped = decodedDTO.toDomain()

        XCTAssertEqual(roundTripped.entry.id, scored.entry.id)
        XCTAssertEqual(roundTripped.entry.path, scored.entry.path)
        XCTAssertEqual(roundTripped.entry.displayName, scored.entry.displayName)
        XCTAssertEqual(roundTripped.entry.source, scored.entry.source)
        XCTAssertEqual(roundTripped.entry.secondarySources, scored.entry.secondarySources)
        XCTAssertEqual(roundTripped.entry.isActive, scored.entry.isActive)
        XCTAssertEqual(roundTripped.score, scored.score)

        let origNameSlices = scored.displayNameMatchedRanges.map { String(scored.entry.displayName[$0]) }
        let roundNameSlices = roundTripped.displayNameMatchedRanges.map { String(roundTripped.entry.displayName[$0]) }
        XCTAssertEqual(roundNameSlices, origNameSlices)

        let origPathSlices = scored.abbreviatedPathMatchedRanges.map { String(scored.entry.abbreviatedPath[$0]) }
        let roundPathSlices = roundTripped.abbreviatedPathMatchedRanges.map { String(roundTripped.entry.abbreviatedPath[$0]) }
        XCTAssertEqual(roundPathSlices, origPathSlices)
    }

    func testFloatingBarAndPreferencesIPCCommandsRoundTripCleanly() throws {
        let dialog = OpenSaveDialogInfo(
            pid: 9001,
            hostAppPID: 9000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            frame: CGRect(x: 240, y: 310, width: 780, height: 460),
            windowNumber: 555,
            title: "Save As",
            isSheet: true,
            isPowerboxPanel: true
        )
        let entry = FolderEntry(url: URL(fileURLWithPath: "/Users/test/Downloads", isDirectory: true), source: .finder, isActive: true)
        let scored = ScoredFolderEntry(entry: entry, score: 1234)
        let layout = FloatingBarLayoutSnapshot(barWidthMode: .wide, barVerticalOffset: 10, maxVisibleRows: 6)

        let showCmd = FloatingBarHostCommand.show(
            dialog: IPCDialogInfo(dialog),
            entries: [IPCScoredFolderEntry(scored)],
            query: "down",
            favoritePaths: ["/Users/test/Downloads"],
            isLoading: false,
            statusMessage: "正在跳转…",
            statusIsError: false,
            isAccessibilityTrusted: true,
            layout: layout
        )
        let showData = try XCTUnwrap(FOSJSONLineCodec.encodeLine(showCmd))
        let decodedShow = try XCTUnwrap(FOSJSONLineCodec.decodeLine(FloatingBarHostCommand.self, from: showData))
        XCTAssertEqual(decodedShow, showCmd)

        let event = FloatingBarHelperEvent.didSelectEntry(entry: IPCFolderEntry(entry))
        let eventData = try XCTUnwrap(FOSJSONLineCodec.encodeLine(event))
        let decodedEvent = try XCTUnwrap(FOSJSONLineCodec.decodeLine(FloatingBarHelperEvent.self, from: eventData))
        XCTAssertEqual(decodedEvent, event)

        let prefsCmd = PreferencesHostCommand.show(
            isAccessibilityTrusted: true,
            providerStatuses: [
                IPCProviderStatus(ProviderStatusSummary(
                    kind: .qspace,
                    isInstalled: true,
                    isRunning: true,
                    isEnabled: true,
                    openFolderCount: 5
                ))
            ]
        )
        let prefsData = try XCTUnwrap(FOSJSONLineCodec.encodeLine(prefsCmd))
        let decodedPrefs = try XCTUnwrap(FOSJSONLineCodec.decodeLine(PreferencesHostCommand.self, from: prefsData))
        XCTAssertEqual(decodedPrefs, prefsCmd)

        let pickerResult = FolderPickerHelperResult(selectedPaths: ["/Users/test/A", "/Users/test/B"])
        let pickerData = try XCTUnwrap(FOSJSONLineCodec.encodeLine(pickerResult))
        let decodedPicker = try XCTUnwrap(FOSJSONLineCodec.decodeLine(FolderPickerHelperResult.self, from: pickerData))
        XCTAssertEqual(decodedPicker, pickerResult)

        let menuPayload = StatusMenuHostPayload(
            anchorX: 1620,
            anchorY: 1045,
            isEnabled: true,
            isAccessibilityTrusted: true,
            activeDialog: IPCDialogInfo(dialog),
            providerStatuses: [
                IPCProviderStatus(ProviderStatusSummary(
                    kind: .finder,
                    isInstalled: true,
                    isRunning: true,
                    isEnabled: true,
                    openFolderCount: 2
                ))
            ],
            openFolders: [IPCFolderEntry(entry)],
            favoritePaths: ["/Users/test/Downloads"],
            recentPaths: ["/Users/test/Documents"]
        )
        let menuPayloadData = try XCTUnwrap(FOSJSONLineCodec.encodeLine(menuPayload))
        let decodedMenuPayload = try XCTUnwrap(FOSJSONLineCodec.decodeLine(StatusMenuHostPayload.self, from: menuPayloadData))
        XCTAssertEqual(decodedMenuPayload, menuPayload)

        let menuAction = StatusMenuHelperAction.copyFolderPath(path: "/Users/test/Downloads")
        let menuActionData = try XCTUnwrap(FOSJSONLineCodec.encodeLine(menuAction))
        let decodedMenuAction = try XCTUnwrap(FOSJSONLineCodec.decodeLine(StatusMenuHelperAction.self, from: menuActionData))
        XCTAssertEqual(decodedMenuAction, menuAction)
    }

    func testJSONLineBufferHandlesSplitAndCoalescedPipeChunks() {
        let buffer = JSONLineBuffer()
        let full = "{\"a\":1}\n{\"b\":2}\r\n{\"c\":3}"
        let bytes = Array(full.utf8)

        // Feed in tiny 4-byte fragments to simulate arbitrary POSIX pipe reads.
        var extracted: [String] = []
        var idx = 0
        while idx < bytes.count {
            let end = min(idx + 4, bytes.count)
            let chunk = Data(bytes[idx..<end])
            for line in buffer.append(chunk) {
                extracted.append(String(decoding: line, as: UTF8.self))
            }
            idx = end
        }
        XCTAssertEqual(extracted, ["{\"a\":1}", "{\"b\":2}"])

        let remainder = buffer.flushRemainder().map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(remainder, "{\"c\":3}")
        XCTAssertNil(buffer.flushRemainder())
    }

    func testAccessibilityVisibilityIgnoresOutOfProcessFloatingBarHelperPID() {
        let ownPID: pid_t = 100
        let floatingBarHelperPID: pid_t = 200
        let dialogPID: pid_t = 300
        let dialogBounds = CGRect(x: 200, y: 200, width: 700, height: 420)

        let helperWindow: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: floatingBarHelperPID),
            kCGWindowNumber as String: NSNumber(value: 901),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowOwnerName as String: "FOS",
            kCGWindowBounds as String: dialogBounds.dictionaryRepresentation
        ]
        let dialogWindow: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: dialogPID),
            kCGWindowNumber as String: NSNumber(value: 902),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowOwnerName as String: "TextEdit",
            kCGWindowBounds as String: dialogBounds.dictionaryRepresentation
        ]

        // Without ignoring floatingBarHelperPID, an overlapping window at index 0 occludes the dialog.
        XCTAssertFalse(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [helperWindow, dialogWindow],
                windowNumber: 902,
                ownerPID: dialogPID,
                hostAppPID: nil,
                axFrame: dialogBounds,
                ownPID: ownPID
            )
        )

        // When floatingBarHelperPID is passed in ignoredPIDs, the dialog stays visible.
        XCTAssertTrue(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [helperWindow, dialogWindow],
                windowNumber: 902,
                ownerPID: dialogPID,
                hostAppPID: nil,
                axFrame: dialogBounds,
                ownPID: ownPID,
                ignoredPIDs: [floatingBarHelperPID]
            )
        )
    }

    func testAccessibilityVisibilityIgnoresInactiveAccessoryOverlayBelowModalLayerWhilePreservingRegularAndModalOccluders() {
        let ownPID: pid_t = 100
        let overlayPID: pid_t = 1801
        let regularAppPID: pid_t = 2200
        let modalAlertPID: pid_t = 5949
        let dialogPID: pid_t = 32307

        let fullScreenBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let dialogBounds = CGRect(x: 520, y: 163, width: 880, height: 448)

        let cuaOverlayWindow: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: overlayPID),
            kCGWindowNumber as String: NSNumber(value: 7675),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowOwnerName as String: "Cua Driver",
            kCGWindowBounds as String: fullScreenBounds.dictionaryRepresentation
        ]
        let dialogWindow: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: dialogPID),
            kCGWindowNumber as String: NSNumber(value: 7704),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowOwnerName as String: "FOS",
            kCGWindowBounds as String: dialogBounds.dictionaryRepresentation
        ]
        let regularCoveringWindow: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: regularAppPID),
            kCGWindowNumber as String: NSNumber(value: 8001),
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowOwnerName as String: "Safari",
            kCGWindowBounds as String: fullScreenBounds.dictionaryRepresentation
        ]
        let modalAlertWindow: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: modalAlertPID),
            kCGWindowNumber as String: NSNumber(value: 8002),
            kCGWindowLayer as String: NSNumber(value: Int(CGWindowLevelForKey(.modalPanelWindow))),
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowOwnerName as String: "UserNotificationCenter",
            kCGWindowBounds as String: fullScreenBounds.dictionaryRepresentation
        ]

        // 1. Inactive .accessory full-screen transparent overlay (layer 0 < modalPanelWindow) MUST NOT occlude the dialog.
        XCTAssertTrue(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [cuaOverlayWindow, dialogWindow],
                windowNumber: 7704,
                ownerPID: dialogPID,
                hostAppPID: nil,
                axFrame: dialogBounds,
                ownPID: ownPID,
                inactiveNonRegularPIDs: [overlayPID]
            )
        )

        // 2. Normal .regular app window (not in inactiveNonRegularPIDs) MUST STILL occlude a buried dialog.
        XCTAssertFalse(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [regularCoveringWindow, dialogWindow],
                windowNumber: 7704,
                ownerPID: dialogPID,
                hostAppPID: nil,
                axFrame: dialogBounds,
                ownPID: ownPID,
                inactiveNonRegularPIDs: [overlayPID]
            )
        )

        // 3. System modal alert at .modalPanelWindow layer MUST STILL count as an occluder even if non-regular & inactive.
        XCTAssertFalse(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [modalAlertWindow, dialogWindow],
                windowNumber: 7704,
                ownerPID: dialogPID,
                hostAppPID: nil,
                axFrame: dialogBounds,
                ownPID: ownPID,
                inactiveNonRegularPIDs: [overlayPID, modalAlertPID]
            )
        )
    }

    @MainActor
    func testAppDependenciesMakeDefaultOutOfProcessWiring() {
        let suiteName = "net.lesir.fos.tests.oop.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = FOSSettings(userDefaults: defaults, syncLaunchAtLoginWithSystem: false)
        let deps = AppDependencies.makeDefault(settings: settings, useOutOfProcessUI: true)

        XCTAssertTrue(deps.dialogTracker is DialogMonitor)
        XCTAssertTrue(deps.dialogNavigator is DialogNavigator)
        XCTAssertTrue(deps.folderAggregator is ProviderAggregator)
        // Floating bar runs in-process via the ultra-lean pure-AppKit controller for ~2-5ms popup latency,
        // while heavyweight rare surfaces (Status Menu & Preferences) stay isolated out-of-process.
        XCTAssertTrue(deps.quickJumpBar is QuickJumpBarController)
        XCTAssertTrue(deps.statusBar is OutOfProcessStatusBarController)
        XCTAssertTrue(deps.preferences is OutOfProcessPreferencesController)

        // Verify live DialogMonitor environment keeps floatingBarHelperPID == nil (in-process bar)
        // and leaves NSApp.mainMenu nil in production out-of-process-chrome daemon mode.
        let liveEnv = LiveDialogMonitoringEnvironment()
        XCTAssertNil(liveEnv.floatingBarHelperPID)

        let savedMainMenu = NSApp.mainMenu
        NSApp.mainMenu = nil
        defer { NSApp.mainMenu = savedMainMenu }

        let mockDeps = AppDependencies(
            settings: settings,
            matcher: FuzzyMatcher(),
            dialogTracker: PlaceholderDialogTracker(),
            dialogNavigator: PlaceholderDialogNavigator(),
            folderAggregator: PlaceholderFolderAggregator(),
            quickJumpBar: QuickJumpBarController(settings: settings),
            statusBar: OutOfProcessStatusBarController(settings: settings, executableURLProvider: { URL(fileURLWithPath: "/usr/bin/true") }),
            preferences: OutOfProcessPreferencesController(settings: settings, executableURLProvider: { URL(fileURLWithPath: "/usr/bin/true") })
        )
        let appDelegate = AppDelegate(dependencies: mockDeps, liveRefreshInterval: 0, screenLockChecker: { true })
        appDelegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer { appDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }

        XCTAssertNil(NSApp.mainMenu, "Daemon mode with out-of-process Status Menu & Preferences must keep NSApp.mainMenu == nil")
    }

    @MainActor
    func testDialogMonitorTracksForeignDialogWhileOutOfProcessFloatingBarHelperHoldsFocus() {
        final class FakeEnv: DialogMonitoringEnvironment {
            var ownPID: pid_t = 100
            var floatingBarHelperPID: pid_t? = 200
            var isAccessibilityTrusted: Bool = true
            var isOwnApplicationActive: Bool = false
            var isOwnFloatingBarFocused: Bool = false
            var isOwnNonDialogWindowFocused: Bool = false

            var frontmost: RunningAppSnapshot?
            var appsByPID: [pid_t: RunningAppSnapshot] = [:]
            var dialogByPID: [pid_t: OpenSaveDialogInfo] = [:]
            var onScreenDialogs: Set<String> = []
            var eventHandler: (@MainActor (DialogEnvironmentEvent) -> Void)?

            func requestAccessibilityPermission() -> Bool { true }
            func openAccessibilitySettings() -> Bool { true }
            func isScreenLocked() -> Bool { false }
            func frontmostApplication() -> RunningAppSnapshot? { frontmost }
            func applicationInfo(for pid: pid_t) -> RunningAppSnapshot? { appsByPID[pid] }

            func detectDialog(
                in app: RunningAppSnapshot,
                allowBackgroundWindowFallback: Bool,
                isIdleSafetyTick: Bool
            ) -> (info: OpenSaveDialogInfo, axElement: AXUIElement?)? {
                guard let info = dialogByPID[app.pid] else { return nil }
                return (info, nil)
            }

            func detectOwnAppKitDialog() -> OpenSaveDialogInfo? { nil }
            func isDialogWindowOnScreen(_ dialog: OpenSaveDialogInfo) -> Bool {
                onScreenDialogs.contains(dialog.dialogIdentifier)
            }
            func invalidateIdleInspectionCache() {}
            func startWorkspaceObserver(onEvent: @escaping @MainActor (DialogEnvironmentEvent) -> Void) {
                eventHandler = onEvent
            }
            func stopWorkspaceObserver() { eventHandler = nil }
            func updateAXObservers(
                foreignPID: pid_t?,
                dialogElement: AXUIElement?,
                dialogIsSheet: Bool,
                onEvent: @escaping @MainActor () -> Void
            ) {}
            func stopAXObservers() {}
        }

        final class SpyDelegate: DialogTrackingDelegate {
            var appeared: [OpenSaveDialogInfo] = []
            var disappeared: [OpenSaveDialogInfo] = []
            func dialogTracker(_ tracker: any DialogTracking, dialogDidAppear info: OpenSaveDialogInfo) {
                appeared.append(info)
            }
            func dialogTracker(_ tracker: any DialogTracking, dialogDidMoveOrResize info: OpenSaveDialogInfo) {}
            func dialogTracker(_ tracker: any DialogTracking, dialogDidDisappear info: OpenSaveDialogInfo) {
                disappeared.append(info)
            }
        }

        let env = FakeEnv()
        let textEdit = RunningAppSnapshot(pid: 500, bundleIdentifier: "com.apple.TextEdit", localizedName: "TextEdit")
        let helperApp = RunningAppSnapshot(pid: 200, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        let safari = RunningAppSnapshot(pid: 600, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
        let dialog = OpenSaveDialogInfo(
            pid: 500,
            hostAppPID: nil,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 200, y: 300, width: 700, height: 420),
            windowNumber: 77
        )

        env.appsByPID = [500: textEdit, 200: helperApp, 600: safari]
        env.dialogByPID = [500: dialog]
        env.onScreenDialogs = [dialog.dialogIdentifier]
        env.frontmost = textEdit

        let spy = SpyDelegate()
        let monitor = DialogMonitor(environment: env)
        monitor.delegate = spy
        monitor.start()
        defer { monitor.stop() }

        XCTAssertEqual(monitor.activeDialog?.dialogIdentifier, dialog.dialogIdentifier)
        XCTAssertEqual(spy.appeared.count, 1)
        XCTAssertEqual(spy.disappeared.count, 0)

        // User clicks into out-of-process floating bar search box -> helper becomes frontmost & focused.
        env.frontmost = helperApp
        env.isOwnFloatingBarFocused = true
        env.eventHandler?(.applicationActivated(helperApp))
        XCTAssertEqual(monitor.activeDialog?.dialogIdentifier, dialog.dialogIdentifier)
        XCTAssertEqual(spy.disappeared.count, 0)

        // User switches away to Safari -> dialog immediately disappears.
        env.frontmost = safari
        env.isOwnFloatingBarFocused = false
        env.eventHandler?(.applicationActivated(safari))
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(spy.disappeared.count, 1)
    }
}
